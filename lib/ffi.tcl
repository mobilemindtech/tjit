# ffi.tcl -- calling C functions of other libraries (design.md §44-46)
#
#   tjit::ffi::lib NAME PATHS      load a shared library (the first of PATHS
#                                  that loads) under NAME
#   tjit::ffi::func LIB CNAME PARAMS ?RET?
#   tjit::ffi::func LIB {CNAME TCLNAME} PARAMS ?RET?
#                                  declare a C function of LIB: a command
#                                  TCLNAME (default CNAME) in the current
#                                  namespace, and a direct C call from
#                                  tjit::procs
#   tjit::ffi::struct NAME FIELDS  declare a C struct: a command NAME (new,
#                                  free, get, set, size)
#   tjit::ffi::union NAME FIELDS   declare a C union (the same command)
#   tjit::ffi::callback NAME PARAMS ?RET? ?DEFAULT?
#                                  declare a callback type: a parameter
#                                  callback.NAME takes a command prefix
#   tjit::ffi::pointer register|unregister|registered PTR ?TAG?
#   tjit::net::fd CHAN ?read|write?
#                                  the file descriptor of a Tcl channel
#
# A parameter is name:type with annotations name:type:ann...:
#   out     the caller passes a variable name; the variable gets the value
#   inout   the same, and the variable's value goes in
#   dispose (pointer) the pointer is unregistered after the call
#   nullok  (pointer.TAG) NULL is accepted
#   byval   (struct.NAME) the struct is passed by value
#   retlen  (bytes[LEN]:out) the buffer comes back cut to the function's
#           result (an integer: bytes written, as recv/read return; a
#           negative result gives an empty buffer)
#   into    (bytes[LEN], T[LEN] of numbers) the caller passes the name of a
#           variable holding a typed vector; the function writes into its
#           memory, in place when the variable holds the only reference
# A parameter name:offset.P is not passed to C: an integer (bytes for
# bytes, elements for T[]) added to the address of parameter P, a bytes or
# T[] input or an into parameter, checked with P's length against the
# value's size.
# The last parameter may be "...": a variadic function; the extra arguments
# are pairs TYPE VALUE.
#
# Types: int uint long ulong int8 uint8 int16 uint16 int32 uint32 int64
# uint64 size_t intptr (integers, range-checked), float double, string
# (const char *), bytes (a byte array, in), bytes[LEN] (a byte buffer,
# out/inout/into; an input of at least LEN bytes), T[] T[LEN] (arrays of numbers, strings or pointers, as lists),
# pointer, pointer.TAG ("0xADDR^TAG"), struct.NAME and union.NAME (a pointer
# to a struct, as a dict; by value with byval, and as a result),
# struct.NAME[] (an array of structs, as a list of dicts), callback.NAME,
# void (result).  Struct fields: name:type, name:type:BITS (a bit field).
# LEN: a number or the name of another (integer) parameter.

namespace eval ::tjit::ffi {
    variable libs {}      ;# name -> handle
    variable funcs {}     ;# id -> dict {lib cname addr params ret variadic}
    variable byName {}    ;# fq command (and ::tjit::ffi::f<id>) -> id
    variable structs {}   ;# name -> dict {size align fields cdecl}
    variable callbacks {} ;# name -> dict {params ret default}
    variable cbcache {}   ;# {type cmd} -> address
    variable vcache {}    ;# {id types} -> tjit::proc
    variable seq 0
    variable codes {I8 1 U8 2 I16 3 U16 4 I32 5 U32 6 I64 7 U64 8 F32 9 F64 10 STR 11 PTR 12 STRUCT 13 CHARS 14}
}

# scalar type -> {C type, kind, element code}
proc ::tjit::ffi::Scalars {} {
    set long [expr {$::tcl_platform(wordSize) == 8 ? "I64" : "I32"}]
    set ulong [expr {$::tcl_platform(wordSize) == 8 ? "U64" : "U32"}]
    dict create \
        int {int int I32} uint {{unsigned int} int U32} \
        long [list long int $long] ulong [list {unsigned long} int $ulong] \
        int8 {{signed char} int I8} uint8 {{unsigned char} int U8} \
        int16 {short int I16} uint16 {{unsigned short} int U16} \
        int32 {int int I32} uint32 {{unsigned int} int U32} \
        int64 {{long long} int I64} uint64 {{unsigned long long} int U64} \
        size_t {size_t int U64} intptr {ptrdiff_t int I64} \
        float {float double F32} double {double double F64} \
        string {{const char *} string STR} bytes {{const unsigned char *} bytes ""} \
        pointer {{void *} pointer PTR} void {void void ""}
}

# type -> dict {kind ctype code tag len elem sname cbname}
proc ::tjit::ffi::Type {t what} {
    variable codes; variable structs; variable callbacks
    set d [dict create kind "" ctype "" code 0 tag "" len "" elem {} sname "" cbname "" target ""]
    if {[regexp {^offset\.(\w+)$} $t -> on]} {
        return [dict merge $d [dict create kind offset target $on]]
    }
    if {[regexp {^(.+)\[(\w*)\]$} $t -> et len]} {
        if {$et eq "bytes"} {
            if {$len eq ""} { Fail TYPE "bytes\[\] for $what: a buffer needs a length, bytes\[LEN\]" }
            return [dict merge $d [dict create kind buf ctype {unsigned char *} len $len]]
        }
        set e [Type $et "an element of $what"]
        if {[dict get $e kind] ni {int double string pointer struct}} { Fail TYPE "arrays of $et are not supported ($what)" }
        return [dict merge $d [dict create kind array ctype "[dict get $e ctype] *" len $len elem $e]]
    }
    if {[regexp {^pointer\.(\w+)$} $t -> tag]} {
        return [dict merge $d [dict create kind pointer ctype {void *} code [dict get $codes PTR] tag $tag]]
    }
    if {[regexp {^(struct|union)\.(\w+)$} $t -> sk sn]} {
        if {![dict exists $structs $sn] || [dict get $structs $sn union] != ($sk eq "union")} {
            Fail TYPE "unknown $sk \"$sn\" for $what (tjit::ffi::$sk)"
        }
        return [dict merge $d [dict create kind struct ctype "jts_$sn" sname $sn]]
    }
    if {[regexp {^callback\.(\w+)$} $t -> cn]} {
        if {![dict exists $callbacks $cn]} { Fail TYPE "unknown callback type \"$cn\" for $what (tjit::ffi::callback)" }
        return [dict merge $d [dict create kind callback ctype {void *} cbname $cn]]
    }
    set sc [Scalars]
    if {![dict exists $sc $t]} { Fail TYPE "unknown C type \"$t\" for $what" }
    lassign [dict get $sc $t] ctype kind code
    dict merge $d [dict create kind $kind ctype $ctype code [expr {$code eq "" ? 0 : [dict get $codes $code]}]]
}

proc ::tjit::ffi::Fail {code msg} {
    return -code error -level 2 -errorcode [list TJIT FFI $code] $msg
}

# PARAMS -> {list of param dicts, variadic}
proc ::tjit::ffi::Params {params what {callback 0}} {
    set ps {}; set variadic 0
    set i 0
    foreach p $params {
        incr i
        if {$p eq "..."} {
            if {$i != [llength $params] || $callback} { Fail PARAM "\"...\" must be the last parameter of $what" }
            set variadic 1
            break
        }
        set parts [split $p :]
        set pn [lindex $parts 0]; set pt [lindex $parts 1]
        set anns [lrange $parts 2 end]
        if {[llength $parts] < 2 || $pn eq "" || $pt eq ""} {
            Fail PARAM "bad parameter \"$p\" of $what: name:type, name:type:out ..."
        }
        set d [Type $pt "parameter $pn of $what"]
        set dir in
        dict set d dispose 0; dict set d nullok 0; dict set d byval 0; dict set d retlen 0
        foreach a $anns {
            switch -- $a {
                out - inout - into { set dir $a }
                byval { dict set d byval 1 }
                dispose { dict set d dispose 1 }
                nullok { dict set d nullok 1 }
                retlen { dict set d retlen 1 }
                default { Fail PARAM "unknown annotation \"$a\" of parameter $pn of $what" }
            }
        }
        set k [dict get $d kind]
        if {$k eq "void"} { Fail TYPE "parameter $pn of $what cannot be void" }
        if {$k eq "offset" && ($callback || $dir ne "in" || [llength $anns])} { Fail PARAM "offset $pn of $what is a plain input, name:offset.PARAM" }
        if {$dir ne "in" && $k ni {int double pointer array buf struct}} {
            Fail TYPE "$dir parameter $pn of $what must be a number, pointer, array, buffer or struct"
        }
        if {$dir ne "in" && $callback} { Fail TYPE "callback parameters cannot be $dir ($pn of $what)" }
        if {$k eq "buf" && $dir eq "in"} {
            if {$callback} { Fail TYPE "buffer $pn of $what is an output: bytes\[LEN\]:out or :inout (bytes is the input)" }
            # an input of at least LEN bytes
            dict set d kind bytes; dict set d ctype {const unsigned char *}
            set k bytes
        }
        if {$dir eq "into" && ($k ni {buf array} || ($k eq "array" && [dict get $d elem kind] ni {int double}))} {
            Fail TYPE "into parameter $pn of $what must be bytes\[LEN\] or an array of numbers, T\[LEN\]"
        }
        if {$k eq "array" && $dir ne "in" && [dict get $d len] eq ""} { Fail TYPE "$dir array $pn of $what needs a length, T\[LEN\]" }
        if {([dict get $d dispose] || [dict get $d nullok]) && $k ne "pointer"} { Fail PARAM "dispose and nullok are for pointers ($pn of $what)" }
        if {$k eq "callback" && $callback} { Fail TYPE "callbacks cannot take callbacks ($pn of $what)" }
        if {$k eq "struct" && $callback} { Fail TYPE "callbacks cannot take structs ($pn of $what)" }
        if {[dict get $d byval] && ($k ne "struct" || $dir ne "in")} { Fail PARAM "byval is for struct inputs ($pn of $what)" }
        if {[dict get $d retlen] && ($k ne "buf" || $dir eq "into" || $callback)} { Fail PARAM "retlen is for output buffers, bytes\[LEN\]:out ($pn of $what)" }
        dict set d name $pn
        dict set d dir $dir
        dict set d out [expr {$dir ne "in"}]
        dict set d offidx -1
        lappend ps $d
    }
    # offsets: of a bytes or numeric T[] input, or of an into parameter
    set names [lmap p $ps {dict get $p name}]
    set j 0
    foreach p $ps {
        if {[dict get $p kind] eq "offset"} {
            set tn [dict get $p target]
            set t [lsearch -exact $names $tn]
            if {$t < 0} { Fail PARAM "offset [dict get $p name] of $what: no parameter $tn" }
            set tp [lindex $ps $t]
            set tk [dict get $tp kind]
            if {!(([dict get $tp dir] eq "in" && ($tk eq "bytes" || ($tk eq "array" && [dict get $tp elem kind] in {int double})))
                  || [dict get $tp dir] eq "into")} {
                Fail PARAM "offset [dict get $p name] of $what: $tn must be a bytes or numeric T\[\] input, or an into parameter"
            }
            if {[dict get $tp offidx] >= 0} { Fail PARAM "$tn of $what has two offsets" }
            lset ps $t [dict replace $tp offidx $j]
        }
        incr j
    }
    # lengths: a number, or an integer parameter (an input, for outputs)
    set names [lmap p $ps {dict get $p name}]
    set ps [lmap p $ps {
        set len [dict get $p len]
        if {$len ne "" && ![string is integer -strict $len]} {
            set j [lsearch -exact $names $len]
            if {$j < 0 || [dict get [lindex $ps $j] kind] ne "int"} {
                Fail PARAM "the length $len of [dict get $p name] ($what) must be a number or an integer parameter"
            }
            if {[dict get $p dir] ne "in" && [dict get [lindex $ps $j] dir] eq "out"} {
                Fail PARAM "the length $len of [dict get $p name] ($what) must be an input (in or inout)"
            }
            dict set p lenidx $j
        } else {
            dict set p lenidx -1
        }
        set p
    }]
    list $ps $variadic
}

# tjit::net::fd CHAN ?read|write?: the OS handle (file descriptor) of a Tcl
# channel, for C functions such as sendfile, splice or recv
namespace eval ::tjit::net {}
proc ::tjit::net::fd {chan args} {
    if {[info commands ::jtmir::chanfd] eq ""} {
        return -code error -errorcode {TJIT NET BACKEND} "tjit::net::fd needs libjtmir (native/)"
    }
    tailcall ::jtmir::chanfd $chan {*}$args
}

proc ::tjit::ffi::lib {name paths} {
    variable ::tjit::ffi::libs
    if {[info commands ::jtmir::dlopen] eq ""} {
        return -code error -errorcode {TJIT FFI BACKEND} "tjit::ffi::lib needs libjtmir (native/)"
    }
    set errs {}
    foreach p $paths {
        if {![catch {::jtmir::dlopen $p} h]} {
            dict set libs $name $h
            return $p
        }
        lappend errs $h
    }
    return -code error -errorcode {TJIT FFI LOAD} "tjit::ffi::lib $name: [join $errs {; }]"
}

proc ::tjit::ffi::func {lib names params {ret void}} {
    variable ::tjit::ffi::libs; variable ::tjit::ffi::funcs
    variable ::tjit::ffi::byName; variable ::tjit::ffi::seq
    if {![dict exists $libs $lib]} {
        return -code error -errorcode {TJIT FFI LIB} "unknown C library \"$lib\" (tjit::ffi::lib)"
    }
    lassign $names cname tclname
    if {$tclname eq ""} { set tclname $cname }
    lassign [::tjit::ffi::Params $params $cname] ps variadic
    set rd [::tjit::ffi::Type $ret "the result of $cname"]
    if {[dict get $rd kind] in {bytes buf array callback}} {
        return -code error -errorcode {TJIT FFI TYPE} "the result of $cname cannot be [dict get $rd kind]"
    }
    if {[dict get $rd kind] ne "int" && [lsearch -exact [lmap p $ps {dict get $p retlen}] 1] >= 0} {
        return -code error -errorcode {TJIT FFI PARAM} "retlen needs an integer result ($cname)"
    }
    set addr [::jtmir::dlsym [dict get $libs $lib] $cname]
    set id [incr seq]
    dict set funcs $id [dict create lib $lib cname $cname addr $addr params $ps ret $rd variadic $variadic]
    set ns [uplevel 1 {namespace current}]
    set fq [expr {[string match ::* $tclname] ? $tclname : ($ns eq "::" ? "::$tclname" : "${ns}::$tclname")}]
    dict set byName $fq $id
    dict set byName ::tjit::ffi::f$id $id
    if {$variadic} {
        # the extra arguments' types are known only at the call: a compiled
        # wrapper per combination of types (VCall)
        ::proc $fq args "tailcall ::tjit::ffi::VCall $id [list $fq] {*}\$args"
        return $fq
    }
    # the command, in the caller's namespace: a tjit::proc whose body is the
    # direct call (its entry converts the arguments)
    lassign [::tjit::ffi::Wrapper $id {}] wparams wret body
    ::tjit::Define $ns $fq $wparams {*}$wret $body
    ::tjit::Native $fq
    return $fq
}

# the tjit::proc of a C function's command: {params ?ret? body}; extra: the
# types of variadic arguments
proc ::tjit::ffi::Wrapper {id extra} {
    variable funcs
    set f [dict get $funcs $id]
    set wparams {}; set call [list ::tjit::ffi::f$id]; set pre ""; set postset ""; set restore ""
    foreach p [dict get $f params] {
        set pn [dict get $p name]
        if {[dict get $p out]} {
            lappend wparams $pn
            append pre "upvar 1 \$$pn __out_$pn\n"
            if {[dict get $p dir] eq "inout"} { append pre "set __tmp_$pn \$__out_$pn\n" }
            if {[dict get $p dir] eq "into"} {
                # the vector only in __tmp_$pn during the call, so that it is
                # changed in place; given back on an error
                append pre "if \{!\[info exists __out_$pn\]\} \{ return -code error -errorcode \{TCL READ VARNAME\} \"can't read \\\"\$$pn\\\": no such variable\" \}\n"
                append pre "set __tmp_$pn \$__out_$pn\nset __out_$pn {}\n"
                append restore "set __out_$pn \$__tmp_$pn\n"
            }
            lappend call __tmp_$pn
            append postset "set __out_$pn \$__tmp_$pn\n"
        } else {
            # bytes: untyped, so a typed vector arrives as it is (§53)
            set tt [dict getdef {int int offset int double double string string} [dict get $p kind] ""]
            lappend wparams [expr {$tt eq "" ? $pn : "$pn:$tt"}]
            lappend call "\$$pn"
        }
    }
    set k 0
    foreach t $extra {
        set d [Type $t "a variadic argument of [dict get $f cname]"]
        if {[dict get $d kind] ni {int double string pointer}} {
            return -code error -errorcode {TJIT FFI TYPE} "variadic arguments are numbers, strings or pointers, not $t"
        }
        set tt [dict getdef {int int double double string string} [dict get $d kind] ""]
        lappend wparams [expr {$tt eq "" ? "__v$k" : "__v$k:$tt"}]
        lappend call $t "\$__v$k"
        incr k
    }
    set body "$pre"
    if {$postset eq ""} {
        append body [join $call " "]
    } elseif {$restore ne ""} {
        append body "if \{\[catch \{set __r \[[join $call " "]\]\} __e __o\]\} \{\n$restore" "return -options \$__o \$__e\n\}\n$postset" "return \$__r"
    } else {
        append body "set __r \[[join $call " "]\]\n$postset" "return \$__r"
    }
    # (a result through catch is untyped; tjit::procs call the function
    # itself, not this command)
    set wret [expr {$restore ne "" ? "" : [dict getdef {int int double double} [dict get $f ret kind] ""]}]
    list $wparams [expr {$wret eq "" ? "" : [list $wret]}] $body
}

# a variadic function called from Tcl: FIXED... TYPE VALUE ...
proc ::tjit::ffi::VCall {id fq args} {
    variable funcs; variable vcache
    set f [dict get $funcs $id]
    set ps [dict get $f params]
    set n [llength $ps]
    set extra [lrange $args $n end]
    if {[llength $args] < $n || [llength $extra] % 2} {
        return -code error -errorcode {TJIT FFI ARGS} \
            "wrong # args: should be \"$fq [join [lmap p $ps {dict get $p name}]] ?type value ...?\""
    }
    set types [lmap {t v} $extra {set t}]
    set key [list $id $types]
    if {![dict exists $vcache $key]} {
        set name ::tjit::ffi::v${id}_[dict size $vcache]
        lassign [Wrapper $id $types] wp wret body
        ::tjit::Define ::tjit::ffi $name $wp {*}$wret $body
        ::tjit::Native $name
        dict set vcache $key $name
    }
    tailcall [dict get $vcache $key] {*}[lrange $args 0 $n-1] {*}[lmap {t v} $extra {set v}]
}

# structs: the layout by the C rules (natural alignment), checked against
# the C compiler's in generated code (static assertion).  Bit fields follow
# the platform's rules: those of the System V ABI (gcc, clang), or of MSVC
# on Windows (where mingw's gcc follows them too).
proc ::tjit::ffi::struct {name fields} {
    ::tjit::ffi::Layout $name $fields 0 [uplevel 1 {namespace current}]
}

# a union: every field at offset 0
proc ::tjit::ffi::union {name fields} {
    ::tjit::ffi::Layout $name $fields 1 [uplevel 1 {namespace current}]
}

proc ::tjit::ffi::Layout {name fields isunion ns} {
    variable structs; variable codes
    set what [expr {$isunion ? "union" : "struct"}]
    if {![regexp {^\w+$} $name]} { Fail STRUCT "bad $what name \"$name\"" }
    set ms [expr {$::tcl_platform(platform) eq "windows"}]
    # bpos: the next free bit; run: the bit field unit being filled (MSVC)
    set bpos 0; set size 0; set align 1; set desc {}; set cdecl {}; set fl {}
    set run {}
    # for the C declaration of a struct with bit fields: members {off size
    # align decl kind} and the bytes of the bit fields
    set mem {}; set bitbytes {}
    foreach fd $fields {
        set parts [split $fd :]
        lassign $parts fn ft bits
        if {$fn eq "" || $ft eq "" || [llength $parts] > 3} { Fail FIELD "bad field \"$fd\" of $what $name: name:type or name:type:BITS" }
        if {$fn in $fl} { Fail FIELD "duplicate field $fn of $what $name" }
        if {$isunion} { set bpos 0; set run {} }
        set count 1; set tag ""; set sub ""
        if {$bits ne ""} {
            # a bit field
            if {![string is integer -strict $bits] || $bits < 0} { Fail FIELD "bad width \"$bits\" of bit field $fn of $what $name" }
            set d [Type $ft "bit field $fn of $what $name"]
            if {[dict get $d kind] ne "int" || $ft in {size_t intptr}} { Fail FIELD "bit field $fn of $what $name: an integer type (int, uint, int8 ... uint64)" }
            set code [dict get $d code]; set sz [Size $code]
            if {$bits > $sz * 8} { Fail FIELD "bit field $fn of $what $name: $bits bits in a $ft" }
            if {$ms} {
                if {$bits == 0} {
                    # after a bit field: the next field at an alignment of
                    # this type
                    if {[llength $run]} {
                        set bpos [expr {[Align [expr {[lindex $run 0] + [lindex $run 1]}] $sz] * 8}]
                        set run {}
                    }
                    continue
                }
                if {[llength $run] && [lindex $run 1] == $sz && [lindex $run 2] + $bits <= $sz * 8} {
                    lassign $run o - used
                    set shift $used
                    lset run 2 [expr {$used + $bits}]
                } else {
                    set start [expr {[llength $run] ? [lindex $run 0] + [lindex $run 1] : ($bpos + 7) / 8}]
                    set o [Align $start $sz]
                    set shift 0
                    set run [list $o $sz $bits]
                }
                set bpos [expr {([lindex $run 0] + [lindex $run 1]) * 8}]
            } else {
                set ub [expr {$sz * 8}]
                if {$bits == 0} { set bpos [expr {($bpos + $ub - 1) / $ub * $ub}]; continue }
                if {$bpos / $ub != ($bpos + $bits - 1) / $ub} { set bpos [expr {($bpos + $ub - 1) / $ub * $ub}] }
                set o [expr {$bpos / $ub * $sz}]
                set shift [expr {$bpos - $o * 8}]
                incr bpos $bits
            }
            set align [expr {max($align, $sz)}]
            set size [expr {max($size, ($bpos + 7) / 8)}]
            lappend desc $fn $o $code 1 "" "" $shift $bits
            lappend cdecl "[dict get $d ctype] $fn : $bits;"
            for {set k [expr {$o + $shift / 8}]} {$k <= $o + ($shift + $bits - 1) / 8} {incr k} { dict set bitbytes $k 1 }
            lappend fl $fn
            continue
        }
        if {[llength $run]} { set bpos [expr {([lindex $run 0] + [lindex $run 1]) * 8}]; set run {} }
        set off [expr {($bpos + 7) / 8}]
        if {[regexp {^([\w.]+)\[(\d+)\]$} $ft -> et count]} {
            if {$count < 1} { Fail FIELD "field $fn of $what $name: an array of at least one element" }
            if {$et eq "char"} {
                set o [Align $off 1]
                lappend desc $fn $o [dict get $codes CHARS] $count "" "" 0 0
                lappend cdecl "char $fn\[$count\];"
                lappend mem [list $o $count 1 [lindex $cdecl end] int]
                set bpos [expr {($o + $count) * 8}]
                set size [expr {max($size, $o + $count)}]
                lappend fl $fn
                continue
            }
            set ft $et
        }
        set d [Type $ft "field $fn of $what $name"]
        switch -- [dict get $d kind] {
            int - double - string - pointer {
                if {$isunion && [dict get $d kind] eq "string"} { Fail FIELD "field $fn of union $name: a string in a union could be read as any other member; use pointer or char\[N\]" }
                set code [dict get $d code]
                set sz [Size $code]; set al $sz
                set tag [dict get $d tag]
                set ct [dict get $d ctype]
            }
            struct {
                set sub [dict get $d sname]
                set code [dict get $codes STRUCT]
                set sz [dict get $structs $sub size]; set al [dict get $structs $sub align]
                set ct "jts_$sub"
            }
            default { Fail FIELD "field $fn of $what $name: type $ft is not supported in a $what" }
        }
        set o [Align $off $al]
        lappend desc $fn $o $code $count $tag $sub 0 0
        lappend cdecl [expr {$count > 1 ? "$ct $fn\[$count\];" : "$ct $fn;"}]
        lappend mem [list $o [expr {$sz * $count}] $al [lindex $cdecl end] [expr {$code in {9 10} ? "float" : "int"}]]
        set bpos [expr {($o + $sz * $count) * 8}]
        set size [expr {max($size, $o + $sz * $count)}]
        set align [expr {max($align, $al)}]
        lappend fl $fn
    }
    set size [Align $size $align]
    if {[dict size $bitbytes]} {
        # C compilers differ on bit fields (c2mir among them): the C type
        # has their bytes as byte arrays, at the offsets computed here
        set cdecl [BitDecl $mem [lsort -integer [dict keys $bitbytes]] $isunion $size $align]
        set what [lindex $cdecl 0]; set cdecl [lindex $cdecl 1]
    }
    ::jtmir::ffistruct define $name $size $desc $isunion
    dict set structs $name [dict create size $size align $align fields $fl union $isunion \
        cdecl "typedef $what jts_$name \{ [join $cdecl { }] \} jts_$name;\ntypedef char jts_${name}_size\[(sizeof(jts_$name) == $size) ? 1 : -1\];"]
    # the command NAME: new ?dict?, free ptr, get ptr, set ptr dict, size
    set fq [expr {$ns eq "::" ? "::$name" : "${ns}::$name"}]
    ::proc $fq {sub args} [string map [list %N $name %S $size] {
        switch -- $sub {
            new - get - set { ::jtmir::ffistruct $sub %N {*}$args }
            free { ::jtmir::ffistruct free {*}$args }
            size { return %S }
            fields { return [dict get $::tjit::ffi::structs %N fields] }
            default { return -code error "bad subcommand \"$sub\": must be new, free, get, set, size or fields" }
        }
    }]
    return $fq
}

# the members of the C type of a struct or union with bit fields: the other
# members, and the bit fields' bytes as byte arrays -> {struct|union decls}.
# A union with an integer (or floating, when the first bytes are floating)
# member gives the alignment of the bit fields' types.
proc ::tjit::ffi::BitDecl {mem bytes isunion size align} {
    set out {}; set ma 1; set k 0
    if {$isunion} {
        foreach m $mem { lappend out [lindex $m 3]; set ma [expr {max($ma, [lindex $m 2])}] }
        lappend out "unsigned char _bf\[[expr {[lindex $bytes end] + 1}]\];"
    } else {
        # the bit field bytes as runs [start, end)
        set runs {}
        foreach b $bytes {
            if {[llength $runs] && [lindex $runs end 1] == $b} { lset runs end 1 [expr {$b + 1}] } else { lappend runs [list $b [expr {$b + 1}]] }
        }
        set items {}
        foreach m $mem { lappend items [list [lindex $m 0] [lindex $m 1] [lindex $m 2] [lindex $m 3]] }
        foreach r $runs { lappend items [list [lindex $r 0] [expr {[lindex $r 1] - [lindex $r 0]}] 1 ""] }
        set cur 0
        foreach it [lsort -integer -index 0 $items] {
            lassign $it o sz al decl
            if {$o > $cur} { lappend out "unsigned char _p$k\[[expr {$o - $cur}]\];"; incr k }
            lappend out [expr {$decl eq "" ? "unsigned char _bf$k\[$sz\];" : $decl}]
            if {$decl eq ""} { incr k }
            set ma [expr {max($ma, $al)}]
            set cur [expr {$o + $sz}]
        }
    }
    if {$align > $ma} {
        set fl 1
        foreach m $mem { if {[lindex $m 0] < $align && [lindex $m 4] ne "float"} { set fl 0 } }
        if {![llength $mem] || [lindex [lsort -integer -index 0 $mem] 0 0] != 0 || [lindex $bytes 0] < $align} { set fl 0 }
        set at [dict get {1 {unsigned char} 2 short 4 int 8 {long long}} $align]
        if {$fl} { set at [dict get {4 float 8 double} $align] }
        if {$isunion} { return [list union [linsert $out end "$at _al;"]] }
        return [list union [list "struct \{ [join $out { }] \} _m;" "$at _al;"]]
    }
    list [expr {$isunion ? "union" : "struct"}] $out
}

proc ::tjit::ffi::Align {o a} { expr {($o + $a - 1) / $a * $a} }
proc ::tjit::ffi::Size {code} {
    dict get {1 1 2 1 3 2 4 2 5 4 6 4 7 8 8 8 9 4 10 8 11 8 12 8} $code
}

proc ::tjit::ffi::callback {name params {ret void} {default ""}} {
    variable ::tjit::ffi::callbacks
    lassign [::tjit::ffi::Params $params "callback $name" 1] ps
    set rd [::tjit::ffi::Type $ret "the result of callback $name"]
    if {[dict get $rd kind] ni {void int double pointer}} {
        return -code error -errorcode {TJIT FFI TYPE} "a callback returns void, a number or a pointer"
    }
    if {$default eq ""} { set default [expr {[dict get $rd kind] eq "pointer" ? "NULL" : 0}] }
    dict set callbacks $name [dict create params $ps ret $rd default $default]
    return $name
}

# the C function pointer for command cmd as a callback of type type:
# a trampoline compiled once per type and command.  A command that is a
# compiled tjit::proc whose parameters take the callback's arguments is
# called directly, without Tcl objects for its numbers (Direct).
proc ::tjit::ffi::CallbackAddr {type cmd} {
    variable callbacks; variable cbcache
    set key [list $type $cmd]
    if {[dict exists $cbcache $key]} {
        lassign [dict get $cbcache $key] a fq proc cd
        # a direct trampoline whose procedure was recompiled: a new one
        if {$fq eq "" || [catch {::jtmir::cmdsym $fq} cur] || $cur eq [list $proc $cd]} { return $a }
    }
    if {![dict exists $callbacks $type]} { return -code error "unknown callback type \"$type\"" }
    set cb [dict get $callbacks $type]
    set ps [dict get $cb params]; set rd [dict get $cb ret]
    set direct [Direct $cmd $ps $rd]
    set cparams {}; set box {}; set i 0
    foreach p $ps {
        lappend cparams "[dict get $p ctype] a$i"
        switch -- [dict get $p kind] {
            int { lappend box "Tcl_NewWideIntObj((Tcl_WideInt)a$i)" }
            double { lappend box "Tcl_NewDoubleObj((double)a$i)" }
            string { lappend box "jt_ffi_str(a$i)" }
            pointer { lappend box "jt_ffi_ptrobj(a$i, [CStr [dict get $p tag]], 1)" }
            array {
                set li [dict get $p lenidx]
                set n [expr {$li >= 0 ? "(Tcl_WideInt)a$li" : [dict get $p len]}]
                if {$n eq ""} { return -code error "array parameter [dict get $p name] of callback $type needs a length" }
                set es [dict get $p elem sname]
                lappend box [expr {$es eq "" ? "jt_ffi_arr_out(a$i, $n, [dict get $p elem code])" : "jt_ffi_sarr_out(a$i, $n, [CStr $es])"}]
            }
        }
        incr i
    }
    set n [llength $box]
    set rk [dict get $rd kind]; set rct [dict get $rd ctype]
    set def [dict get $cb default]
    set defc [expr {$rk eq "pointer" ? "NULL" : $def}]
    set ret [expr {$rk eq "void" ? "return;" : "return ($rct)$defc;"}]
    set c "[::tjit::RuntimeText]\n"
    append c "static Tcl_Obj *jcb_cmd;\n"
    append c "$rct jcb([expr {[llength $cparams] ? [join $cparams {, }] : "void"}]) \{\n"
    append c "  Tcl_Interp *interp = (Tcl_Interp *)(ptrdiff_t)[::jtmir::interp]LL;\n"
    append c "  Tcl_Obj *_a\[[expr {max($n,1)}]\], *_r = NULL;\n"
    set name [expr {[llength $direct] ? [lindex $direct 0] : $cmd}]
    append c "  if (!jcb_cmd) \{ jcb_cmd = Tcl_NewStringObj([CStr $name], -1); Tcl_IncrRefCount(jcb_cmd); \}\n"
    if {[llength $direct]} {
        lassign $direct fq proc cd sym pts prt
        # the typed function: int f(interp, ?RT *rv?, PT p0, ...)
        set ft [list "Tcl_Interp *"]
        set rt [::tjit::analyze::vtype $prt]
        if {$prt ne "void"} { lappend ft "[::tjit::codegen::ctype $rt] *" }
        set args [list interp]
        if {$prt ne "void"} { lappend args &_x }
        set pre ""; set drop ""; set i 0
        foreach p $ps pt $pts {
            switch -- [::tjit::analyze::vtype $pt] {
                int { lappend ft Tcl_WideInt; lappend args "(Tcl_WideInt)a$i" }
                double { lappend ft double; lappend args "(double)a$i" }
                default {
                    lappend ft "Tcl_Obj *"; lappend args "_a\[$i\]"
                    append pre "    _a\[$i\] = [lindex $box $i]; Tcl_IncrRefCount(_a\[$i\]);\n"
                    append drop " Tcl_DecrRefCount(_a\[$i\]);"
                }
            }
            incr i
        }
        append c "  if (jt_cb_direct(interp, jcb_cmd, (void *)(ptrdiff_t)${proc}LL, (void *)(ptrdiff_t)${cd}LL)) \{\n"
        append c "    int (*_f)([join $ft {, }]) = (int (*)([join $ft {, }]))(ptrdiff_t)${sym}LL;\n"
        if {$prt ne "void"} { append c "    [::tjit::codegen::ctype $rt] _x[expr {$rt eq "obj" ? " = NULL" : ""}];\n" }
        append c "    int _rc;\n$pre"
        append c "    _rc = _f([join $args {, }]);$drop\n"
        append c "    if (_rc == TCL_ERROR) \{ jt_cb_fail(interp); $ret \}\n"
        # the result: the number itself, or as Tcl would give it
        set fast [expr {($rk eq "int" && $prt in {int bool}) || ($rk eq "double" && $prt in {int double})}]
        append c "    if (_rc == TCL_OK) \{\n"
        if {$rk eq "void"} {
            append c "      [expr {$rt eq "obj" ? "if (_x) Tcl_DecrRefCount(_x); " : ""}]return;\n"
        } elseif {$fast} {
            append c "      return ($rct)_x;\n"
        } else {
            append c "      _r = [dict get {int Tcl_NewWideIntObj(_x) double Tcl_NewDoubleObj(_x) obj _x void Tcl_NewObj()} [expr {$prt eq "void" ? "void" : $rt}]];\n"
            if {$rt ne "obj" || $prt eq "void"} { append c "      Tcl_IncrRefCount(_r);\n" }
        }
        append c "    \} else \{ _r = Tcl_GetObjResult(interp); Tcl_IncrRefCount(_r); \}\n"
        append c "    goto conv;\n  \}\n"
    }
    set j 0
    foreach b $box { append c "  _a\[$j\] = $b;\n"; incr j }
    append c "  if (jt_cb_invoke(interp, jcb_cmd, $n, _a, &_r) != TCL_OK) $ret\n"
    if {[llength $direct]} { append c " conv:\n" }
    switch -- $rk {
        void { append c "  Tcl_DecrRefCount(_r);\n  return;\n" }
        int {
            append c "  \{ Tcl_WideInt _w; if (Tcl_GetWideIntFromObj(interp, _r, &_w) != TCL_OK) \{ jt_cb_fail(interp); _w = $defc; \} Tcl_DecrRefCount(_r); return ($rct)_w; \}\n"
        }
        double {
            append c "  \{ double _d; if (Tcl_GetDoubleFromObj(interp, _r, &_d) != TCL_OK) \{ jt_cb_fail(interp); _d = $defc; \} Tcl_DecrRefCount(_r); return ($rct)_d; \}\n"
        }
        pointer {
            append c "  \{ void *_p; if (jt_ffi_ptr(interp, _r, \"\", 0, &_p) != TCL_OK) \{ jt_cb_fail(interp); _p = NULL; \} Tcl_DecrRefCount(_r); return _p; \}\n"
        }
    }
    append c "\}\n"
    set h [::jtmir::compile $c -lazy 0]
    set a [::jtmir::addr $h jcb]
    dict set cbcache $key [list $a {*}[lrange $direct 0 2]]
    return $a
}

# a callback command that is a compiled tjit::proc, called directly:
# {fq proc clientdata typedfn paramtypes rettype}, or {} through Tcl.  Its
# parameters must take the callback's arguments as Tcl would: an integer
# for an int parameter, a number for a double one, any for the others (the
# value as Tcl would pass it); bool and char parameters go through Tcl.
proc ::tjit::ffi::Direct {cmd ps rd} {
    if {[catch {llength $cmd} n] || $n != 1} { return {} }
    set fq [namespace eval :: [list ::namespace which -command [lindex $cmd 0]]]
    if {$fq eq "" || ![dict exists $::tjit::registry $fq]} { return {} }
    set R [dict get $::tjit::registry $fq]
    set m [dict get $R module]
    if {[dict get $::tjit::modules $m state] ne "compiled" && [catch {::tjit::CompileModule $m}]} { return {} }
    if {[dict get $::tjit::modules $m state] ne "compiled"} { return {} }
    set sps [dict get $R sig params]
    if {[llength $sps] != [llength $ps] || [dict get $R sig variadic]} { return {} }
    set pts {}
    foreach p $ps sp $sps {
        set t [dict get $sp type]
        set k [dict get $p kind]
        if {$t in {bool char}} { return {} }
        if {[::tjit::analyze::vtype $t] eq "int" && $k ne "int"} { return {} }
        if {[::tjit::analyze::vtype $t] eq "double" && $k ni {int double}} { return {} }
        lappend pts $t
    }
    set idx [dict get $::tjit::modules $m procs_ir $fq idx]
    set prt [dict get $::tjit::modules $m infos $fq ret]
    if {$prt eq "char" || [::tjit::analyze::vtype $prt] ni {int double obj void}} { return {} }
    if {[catch {::jtmir::cmdsym $fq JTX$idx} r]} { return {} }
    list $fq {*}$r $pts $prt
}

proc ::tjit::ffi::CStr {s} { ::tjit::codegen::cstr $s }

proc ::tjit::ffi::pointer {sub ptr {tag ""}} {
    switch -- $sub {
        register - unregister - registered {
            ::jtmir::ffiptr $sub $ptr {*}[expr {$tag eq "" ? "" : [list $tag]}]
        }
        default { return -code error "bad subcommand \"$sub\": must be register, unregister or registered" }
    }
}

# C symbol of a declared function in generated code
proc ::tjit::ffi::Sym {id} { return jtf_$id }

# -externs for jtmir::compile: every declared function's address
proc ::tjit::ffi::Externs {} {
    variable funcs
    set e {}
    dict for {id f} $funcs { dict set e jtf_$id [dict get $f addr] }
    return $e
}

# what the compile cache must see change: the declarations, without the
# addresses (they change with every process)
proc ::tjit::ffi::Signature {} {
    variable funcs; variable byName; variable structs
    set s {}
    dict for {id f} $funcs { dict set s $id [dict remove $f addr] }
    list $s $byName $structs
}

# the C prototype of a declared function, for the generated code
proc ::tjit::ffi::Proto {id} {
    variable funcs
    set f [dict get $funcs $id]
    set args [lmap p [dict get $f params] {
        set k [dict get $p kind]
        if {$k eq "offset"} continue
        expr {$k eq "struct" ? ([dict get $p byval] ? "jts_[dict get $p sname]" : "jts_[dict get $p sname] *")
              : $k in {array buf} ? [dict get $p ctype]
              : [dict get $p out] ? "[dict get $p ctype] *" : [dict get $p ctype]}
    }]
    if {[dict get $f variadic]} { lappend args ... }
    if {![llength $args]} { set args void }
    return "extern [dict get $f ret ctype] jtf_$id\([join $args {, }]);"
}

# the C definitions of the structs a module uses (and those they contain)
proc ::tjit::ffi::StructDecls {names} {
    variable structs
    set done {}; set out ""
    proc ::tjit::ffi::_Emit {n} {
        upvar 1 done done out out
        variable structs
        if {[dict exists $done $n]} return
        dict set done $n 1
        foreach sub [regexp -all -inline {jts_(\w+) \w+[\[;]} [dict get $structs $n cdecl]] {
            if {![string match jts_* $sub] && [dict exists $structs $sub]} { _Emit $sub }
        }
        append out [dict get $structs $n cdecl] "\n"
    }
    foreach n $names { _Emit $n }
    return $out
}
