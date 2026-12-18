# codegen.tcl -- C generation for a module (phases 1-2)
#
# Each tjit::proc gets two entry points:
#   static int JT<i>(Tcl_Interp*, RT *rv, PT p0, ...)   typed, used by other tjit::procs
#   int JTC<i>(void*, Tcl_Interp*, int, Tcl_Obj *const[]) Tcl_ObjCmdProc, bound with jtmir::bind
#
# Value representation in C:
#   int, char (codepoint, -1 = "")  Tcl_WideInt      double  double
#   obj (strings/lists)             Tcl_Obj*
# Operand stack slots are scalar C variables named by depth and kind
# (s0i, s1d, s2c, s3o).  The analyser guarantees a given depth has the same
# kind on every path into a merge, so merges need no copies.
#
# Reference counting (obj):
#   - locals and *owned* slots hold one reference each, or NULL;
#   - a *borrowed* stack value has no slot: it is an alias of a local
#     (attr src) or of a literal in jt_lit[] (attr text).  Loading an obj
#     variable therefore costs nothing;
#   - a borrowed value is materialized into its owned slot when the local
#     it aliases is about to change, or on a control-flow edge into a merge
#     where the value is owned;
#   - every exit (normal or error) drops all locals and slots.
#
# Unicode cache: a local used by string index/length/range/is/first gets
# companion variables v<N>u / v<N>n, refreshed after every store to it and
# after every operation that may change an object's internal representation
# (list operations, numeric/boolean conversion, calls).

namespace eval ::tjit::codegen {
    variable inlineMode {}   ;# proc index -> always|hint|never|auto (InlineModes)
    variable float1C {sqrt sqrt exp exp log log log10 log10 sin sin cos cos tan tan
        asin asin acos acos atan atan sinh sinh cosh cosh tanh tanh floor floor ceil ceil}
    variable float2C {pow pow atan2 atan2 fmod fmod hypot hypot}
    variable classCode {alnum 0 alpha 1 ascii 2 control 3 digit 4 graph 5 lower 6
        print 7 punct 8 space 9 upper 10 wordchar 11 word 11 xdigit 12}
    variable lits {}      ;# module literal table: text -> index
    variable ulits {}     ;# constant unicode arrays: text -> index
    variable recs {}      ;# record definitions of the module (§60): name -> index
}

namespace eval ::tjit::codegen {
    namespace import ::tjit::analyze::K ::tjit::analyze::A ::tjit::analyze::HasA
}

proc ::tjit::codegen::ctype {t} {
    switch -- $t {
        int - bool - char { return Tcl_WideInt }
        tag { return int }
        double { return double }
        obj - string - list - dict { return "Tcl_Obj *" }
    }
    if {[string match ::* $t]} { return "Tcl_Obj *" }    ;# a record (§60)
    error "no C type for $t"
}
proc ::tjit::codegen::vk {t} { ::tjit::analyze::vtype $t }

proc ::tjit::codegen::clit {t v} {
    if {$t eq "int"} {
        set v [expr {$v + 0}]
        if {$v == -9223372036854775808} { return JT_WMIN }
        return "${v}LL"
    }
    set v [expr {double($v)}]
    if {$v == Inf}  { return INFINITY }
    if {$v == -Inf} { return (-INFINITY) }
    set s [format %.17g $v]
    if {![regexp {[.eEn]} $s]} { append s .0 }
    return "($s)"
}

# C string literal for arbitrary text (UTF-8, octal escapes)
# the bytes of a string as Tcl holds it: UTF-8, with U+0000 as C0 80 (a NUL
# byte inside a Tcl string corrupts it)
proc ::tjit::codegen::TclUtf {s} {
    string map [list \x00 \xC0\x80] [encoding convertto utf-8 $s]
}
proc ::tjit::codegen::cstr {s} {
    set b [TclUtf $s]
    set r "\""
    foreach ch [split $b ""] {
        scan $ch %c c
        if {$c >= 32 && $c < 127 && $ch ni {\" \\ ?}} { append r $ch } else { append r [format "\\%03o" $c] }
    }
    return "$r\""
}

proc ::tjit::codegen::lit {text} {
    variable lits
    if {![dict exists $lits $text]} { dict set lits $text [dict size $lits] }
    return "jt_lit\[[dict get $lits $text]\]"
}

# the definition (JtRecDef *) of a record type (§60)
proc ::tjit::codegen::rd {name} {
    variable recs
    if {![dict exists $recs $name]} { dict set recs $name [dict size $recs] }
    return "jt_rd\[[dict get $recs $name]\]"
}

# static Tcl_UniChar array for a constant string: {name length}
proc ::tjit::codegen::ulit {text} {
    variable ulits
    if {![dict exists $ulits $text]} { dict set ulits $text [dict size $ulits] }
    list "jt_u[dict get $ulits $text]" [string length $text]
}

proc ::tjit::codegen::coerce {e from to} {
    if {$from eq $to} { return $e }
    switch -- $from/$to {
        int/double    { return "((double)($e))" }
        int/bool      { return "(($e) != 0)" }
        double/bool   { return "(($e) != 0.0)" }
    }
    error "cannot coerce $from to $to"
}

# ---------------------------------------------------------------- slots
proc ::tjit::codegen::slot {d t} {
    variable used
    set suffix [dict get {int i double d char c obj o} $t]
    set n "s$d$suffix"
    dict set used $n $t
    return $n
}
# Inside a catch range (curCatch: its index), error exits go to the range's
# handler instead of the function's: E_out -> E_out_c<i>, E_ovf -> E_ovf_c<i>...
# Within a command of the body (curCmd), an error exit is the command's own
# label, <exit>_k<cmd>, which logs the command and its line in errorInfo as
# Tcl's bytecode does (§39) and goes on to the exit.
proc ::tjit::codegen::label {name} {
    variable labels; variable curCatch; variable curCmd; variable errk
    if {$name in {E_out E_ovf E_div0 E_dom E_nshift E_zpow}} {
        if {[info exists curCatch] && $curCatch ne ""} { set name ${name}_c$curCatch }
        if {[info exists curCmd] && $curCmd ne ""} {
            set k ${name}_k$curCmd
            dict set errk $k [list $name $curCmd]
            dict set labels $k 1
            return $k
        }
    }
    dict set labels $name 1
    return $name
}

proc ::tjit::codegen::borrowed {v} {
    expr {[K $v] eq "obj" && ([HasA $v src] || [HasA $v text])}
}
proc ::tjit::codegen::owned {v} {
    expr {[K $v] eq "obj" && ![HasA $v src] && ![HasA $v text]}
}

# C expression of the value at stack depth k
proc ::tjit::codegen::E {k v} {
    switch -- [K $v] {
        int - double - char { return [slot $k [K $v]] }
        obj {
            if {[HasA $v src]} { return "v[A $v src]" }
            if {[HasA $v text]} { return [lit [A $v text]] }
            return [slot $k obj]
        }
    }
    error "codegen: no single C expression for a value of kind [K $v] at depth $k"
}

# "v<i>_ok = 1;" after assigning a numeric local that may be unset
proc ::tjit::codegen::SetOk {v} {
    variable nullable
    if {[info exists nullable] && [dict exists $nullable $v]} { return " v${v}_ok = 1;" }
    return ""
}

# ---- dynamic numbers: a num is {tag int double}; at stack depth k they are
# s<k>t, s<k>i, s<k>d (the int and double slots of that depth)
proc ::tjit::codegen::NumSlot {k} {
    variable used
    dict set used s${k}t tag
    list s${k}t [slot $k int] [slot $k double]
}
# {pre t i d}: a numeric view of any value; strings are converted with
# Tcl's operand rules (side "left "/"right "/"", op as in expr)
proc ::tjit::codegen::NumOf {k v side op} {
    switch -- [K $v] {
        int    { return [list "" 0 [E $k $v] 0.0] }
        double { return [list "" 1 0 [E $k $v]] }
        num    { return [list "" {*}[NumSlot $k]] }
        obj - char {
            lassign [Obj $k $v] p1 o p2
            set pre "${p1}[ProfKind conv $o]int _t$k; Tcl_WideInt _i$k; double _d$k; if (jt_num(interp, $o, [cstr $side], [cstr $op], &_t$k, &_i$k, &_d$k) != TCL_OK) {$p2 goto [label E_out]; }$p2 "
            return [list $pre _t$k _i$k _d$k]
        }
    }
    error "codegen: no number for kind [K $v]"
}
# {pre expr}: an integer operand of an integer-only operator
proc ::tjit::codegen::IntOf {k v side op} {
    switch -- [K $v] {
        int { return [list "" [E $k $v]] }
        num {
            lassign [NumSlot $k] t i d
            return [list "if ($t) { jt_err_operand_d(interp, $d, [cstr $side], [cstr $op]); goto [label E_out]; } " $i]
        }
        obj - char {
            lassign [Obj $k $v] p1 o p2
            return [list "${p1}[ProfKind conv $o]Tcl_WideInt _i$k; if (jt_int(interp, $o, [cstr $side], [cstr $op], &_i$k) != TCL_OK) {$p2 goto [label E_out]; }$p2 " _i$k]
        }
    }
    error "codegen: no integer for kind [K $v]"
}
proc ::tjit::codegen::AsDouble {t i d} {
    if {$t eq "0"} { return "((double)($i))" }
    if {$t eq "1"} { return $d }
    return "($t ? $d : (double)($i))"
}

# Tcl_Obj* view of a value: {pre expr post}
proc ::tjit::codegen::Obj {k v} {
    switch -- [K $v] {
        obj { return [list "" [E $k $v] ""] }
        char {
            set t "_b$k"
            return [list "Tcl_Obj *$t = jt_box_char([E $k $v]); Tcl_IncrRefCount($t); " $t " Tcl_DecrRefCount($t);"]
        }
        num {
            set t "_b$k"
            lassign [NumSlot $k] nt ni nd
            return [list "Tcl_Obj *$t = jt_box_num($nt, $ni, $nd); Tcl_IncrRefCount($t); " $t " Tcl_DecrRefCount($t);"]
        }
        int - double {
            set t "_b$k"
            if {[HasA $v text]} { return [list "" [lit [A $v text]] ""] }
            set mk [expr {[K $v] eq "int" ? "Tcl_NewWideIntObj" : "Tcl_NewDoubleObj"}]
            return [list "Tcl_Obj *$t = $mk\([E $k $v]); Tcl_IncrRefCount($t); " $t " Tcl_DecrRefCount($t);"]
        }
    }
    error "codegen: no object for kind [K $v]"
}

# unicode view of a value: {pre u n post}
# bytesOk: the caller also takes the byte view of a bytes variable (5th
# element 1: u is unsigned char *); otherwise such a variable is read as
# Unicode, which changes its representation: its byte view is refreshed
proc ::tjit::codegen::Uni {k v {bytesOk 0}} {
    variable ucache; variable bytesv
    if {[K $v] eq "obj" && [HasA $v src] && [dict exists $bytesv [A $v src]]} {
        set s [A $v src]
        if {$bytesOk && [dict exists $ucache $s]} {
            return [list "JT_BFRESH(interp, v$s, v${s}u, v${s}n, v${s}d, goto [label E_out]); " "v${s}u" "v${s}n" "" 1]
        }
        return [list "Tcl_Size _n$k; const Tcl_UniChar *_u$k = Tcl_GetUnicodeFromObj(v$s, &_n$k); " "_u$k" "_n$k" \
                    [expr {[dict exists $ucache $s] ? " v${s}d = 1;" : ""}] 0]
    }
    if {[K $v] eq "obj" && [HasA $v src] && [dict exists $ucache [A $v src]]} {
        set s [A $v src]
        return [list "JT_UFRESH(v$s, v${s}u, v${s}n, v${s}d); " "v${s}u" "v${s}n" ""]
    }
    if {[K $v] eq "char"} {
        set c [E $k $v]
        return [list "Tcl_UniChar _u${k}\[1\]; Tcl_Size _n$k = ($c) < 0 ? 0 : 1; _u${k}\[0\] = (Tcl_UniChar)($c); " "_u$k" "_n$k" ""]
    }
    if {[K $v] eq "obj" && ![HasA $v src] && [HasA $v text]} {
        lassign [ulit [A $v text]] name len
        return [list "" $name "((Tcl_Size)$len)" ""]
    }
    lassign [Obj $k $v] pre o post
    return [list "${pre}Tcl_Size _n$k; const Tcl_UniChar *_u$k = Tcl_GetUnicodeFromObj($o, &_n$k); " "_u$k" "_n$k" $post]
}

# drop the owned values among stack positions (dict k -> value)
proc ::tjit::codegen::Drops {pairs} {
    set c ""
    foreach {k v} $pairs {
        if {[owned $v]} { append c " JT_DROP([slot $k obj]);" }
        if {[K $v] eq "junk"} { append c " JT_DROP([slot $k obj]);" }
    }
    return $c
}

# the last n entries of stack as a k v ... list
proc ::tjit::codegen::Top {stack n} {
    set r {}
    set base [expr {[llength $stack] - $n}]
    for {set k $base} {$k < [llength $stack]} {incr k} { lappend r $k [lindex $stack $k] }
    return $r
}

# code materializing borrowed values where the next state wants them owned
proc ::tjit::codegen::Materialize {from to} {
    set c ""
    set n [expr {min([llength $from], [llength $to])}]
    for {set k 0} {$k < $n} {incr k} {
        set f [lindex $from $k]; set t [lindex $to $k]
        if {[borrowed $f] && [owned $t]} {
            set s [slot $k obj]
            append c "  $s = [E $k $f]; Tcl_IncrRefCount($s);\n"
        }
        if {[owned $t] && [K $f] in {int double num char}} {
            set s [slot $k obj]
            lassign [Obj $k $f] p1 o p2
            if {$p1 eq ""} { append c "  $s = $o; Tcl_IncrRefCount($s);\n" } \
            else { append c "  \{ $p1$s = $o; Tcl_IncrRefCount($s);$p2 \}\n" }
        }
        if {[K $t] eq "num" && [K $f] in {int double}} {
            append c "  [lindex [NumSlot $k] 0] = [expr {[K $f] eq "int" ? 0 : 1}];\n"
        }
    }
    return $c
}

proc ::tjit::codegen::Edge {out target} {
    variable states
    Materialize $out [lindex [dict get $states $target] 0]
}

# jump to target with edge fix-ups
proc ::tjit::codegen::Goto {out target} {
    set e [Edge $out $target]
    if {$e eq ""} { return "goto L$target;" }
    return "{\n$e  goto L$target; }"
}

# Hazard handling.  An operation that may change an object's internal
# representation (list ops, numeric/boolean parsing, calls) can only change
# its own operands, and cached variables always hold String objects with a
# unicode rep.  So after such an operation only the caches whose object IS
# one of the operands are refreshed (a pointer comparison at run time).
# Hz captures the operand pointers before the operation (owned operands may
# be dropped by it); RefreshFor emits the comparisons afterwards.
proc ::tjit::codegen::Hz {pc exprs} {
    variable ucache; variable hz
    set hz {}
    if {![dict size $ucache]} { return "" }
    set c ""; set j 0
    foreach e $exprs {
        if {$e eq ""} continue
        if {[regexp {^v(\d+)$} $e -> w] && [dict exists $ucache $w]} {
            # the operand is a cached variable itself: refresh it directly
            lappend hz [list var $w]; continue
        }
        if {[string match jt_lit* $e]} continue
        set name "_hz${pc}_$j"; incr j
        append c "  Tcl_Obj *$name = $e;\n"
        lappend hz [list ptr $name]
    }
    return $c
}
proc ::tjit::codegen::RefreshFor {} {
    variable ucache; variable hz
    set c ""
    set ptrs {}
    foreach h $hz {
        lassign $h kind x
        if {$kind eq "var"} { append c "  v${x}d = 1;\n" } else { lappend ptrs $x }
    }
    if {[llength $ptrs]} {
        foreach v [dict keys $ucache] {
            set cond [::join [lmap p $ptrs {set _ "v$v == $p"}] " || "]
            append c "  if (v$v && ($cond)) v${v}d = 1;\n"
        }
    }
    set hz {}
    return $c
}
# After anything that may run Tcl code (calls out, calls, linked variables:
# traces), any object Tcl can see may have changed representation -- and the
# objects of cached locals can be visible (parameters, values stored into or
# loaded from Tcl variables).  Every cache is marked stale (vNd): it is
# refreshed when next used (JT_UFRESH), not here -- Tcl_GetUnicodeFromObj
# costs about a microsecond even when the representation is there, and a
# byte array (binary scan $data) would be converted back to Unicode.
proc ::tjit::codegen::RefreshAll {} {
    variable ucache; variable hz
    set hz {}
    set c ""
    foreach v [dict keys $ucache] { append c "  v${v}d = 1;\n" }
    return $c
}
# operand pointer expression of a stack value ("" if it is not an object)
proc ::tjit::codegen::OE {k v} {
    if {[K $v] eq "obj"} { return [E $k $v] }
    return ""
}
proc ::tjit::codegen::RefreshVar {v} {
    variable ucache
    if {[dict exists $ucache $v]} { return "  v${v}d = 1;\n" }
    return ""
}

# index expression for an index operand: int value or constant spec
# C expression of an index operand for a sequence of n elements.  Dynamic
# ones (strings that are not constant indexes, nums) evaluate to JT_WMIN
# after an error: see IndexCheck.
proc ::tjit::codegen::Index {k v n} {
    if {[K $v] eq "int" && ![HasA $v text]} { return [E $k $v] }
    if {[K $v] eq "num"} {
        lassign [NumSlot $k] nt ni nd
        return "($nt ? jt_index_d(interp, $nd, $n) : $ni)"
    }
    set spec [expr {[HasA $v text] ? [::tjit::analyze::parseIndex [A $v text]] : ""}]
    if {$spec eq ""} { return "jt_index(interp, [E $k $v], $n)" }
    lassign $spec kind x
    if {$kind eq "abs"} { return "((Tcl_WideInt)$x)" }
    return "((Tcl_WideInt)($n) - 1 + ($x))"
}
# "if (var == JT_WMIN) ..." when the index expression can fail
proc ::tjit::codegen::IndexCheck {expr var post} {
    if {[string match *jt_index* $expr]} { return " if ($var == JT_WMIN) {$post goto [label E_out]; }" }
    return ""
}
proc ::tjit::codegen::IndexSpec {spec n} {
    lassign [::tjit::analyze::parseIndex $spec] kind x
    if {$kind eq "abs"} { return "((Tcl_WideInt)$x)" }
    return "((Tcl_WideInt)($n) - 1 + ($x))"
}

proc ::tjit::codegen::typedParams {P ret} {
    set ps [list "Tcl_Interp *interp"]
    if {$ret ne "void"} { lappend ps "[ctype [vk $ret]] *rv" }
    set k 0
    foreach p [dict get $P sig params] {
        lappend ps "[ctype [vk [dict get $p type]]] p$k"; incr k
    }
    return $ps
}
proc ::tjit::codegen::typedProto {i P ret} {
    variable inlineMode
    set spec [dict get {
        always "static inline __attribute__((always_inline)) int"
        hint "static inline int" auto "static int" never "static int"
    } [dict getdef $inlineMode $i auto]]
    return "$spec JT$i\([::join [typedParams $P $ret] {, }])"
}

# Inlining (-inline / -noinline), per proc index: MIR inlines a call to a
# function of up to 50 instructions, up to 200 if it is declared inline, and
# always if it is always_inline.  It never inlines a call through a pointer.
#   always  -inline: always_inline
#   hint    -inline on a proc in a cycle of direct calls (recursion): only
#           inline, since always_inline would expand without end
#   never   -noinline: other procs call it through a volatile pointer
#   auto    MIR decides (the default)
proc ::tjit::codegen::InlineModes {procs infos} {
    set edges {}
    dict for {fq P} $procs {
        set out {}
        dict for {pc res} [dict get $infos $fq calls] {
            if {[lindex $res 0] eq "call"} { lappend out [lindex $res 1] }
        }
        dict set edges $fq [lsort -unique $out]
    }
    set modes {}
    dict for {fq P} $procs {
        set m [dict getdef [dict get $P sig options] inline auto]
        if {$m eq "always"} {
            # reachable from itself through direct calls?
            set seen {}; set todo [dict get $edges $fq]; set cyc 0
            while {[llength $todo]} {
                set todo [lassign $todo x]
                if {$x eq $fq} { set cyc 1; break }
                if {[dict exists $seen $x] || ![dict exists $edges $x]} continue
                dict set seen $x 1
                lappend todo {*}[dict get $edges $x]
            }
            if {$cyc} { set m hint }
        }
        dict set modes [dict get $P idx] $m
    }
    return $modes
}

# ---------------------------------------------------------------- one proc
proc ::tjit::codegen::proc1 {i P info infos procs} {
    variable used {}; variable labels {}; variable ucache; variable states; variable hz {}
    variable curCatch ""
    variable curPc ""
    variable curFq [dict get $P fq]
    variable abn
    variable tailObj {}; set tailSelf 0; set tailDefer 0
    variable curCmd ""; variable errk {}
    # the commands of the body, for errorInfo: index -> {line text}
    set cmdl [dict get $P bc cmds]
    set catchBase {}        ;# catch index -> stack depth at its beginCatch
    set bc [dict get $P bc]
    set lits_ [dict get $bc lits]
    set ret [dict get $info ret]
    set rk [vk $ret]
    variable curRk $rk
    variable curRet $ret
    set abn [dict get $info abn]
    set localT [dict get $info localT]
    variable curLocalT $localT
    variable bsOperands {}
    variable narrs [NativeArrays $P $localT [dict get $info calls] [dict get $info mirrors]]
    set states [dict get $info states]
    set outs [dict get $info outs]
    set targets [dict get $info targets]
    set calls [dict get $info calls]
    set ucache [dict get $info ucache]
    # bytes parameters: their indexed view is the byte array (Uni)
    variable bytesv {}
    set k 0
    foreach p [dict get $P sig params] {
        if {[dict get $p type] eq "bytes" && [dict get $localT $k] eq "obj"} { dict set bytesv $k 1 }
        incr k
    }
    set fe [dict get $info fe]
    # locals that may be unset: obj ones use NULL, numeric ones a flag v<i>_ok
    variable nullable [dict get $info nullable]
    variable unlinked [dict get $info unlinked]
    set iters [dict get $info iters]
    set checks [dict get $info checks]
    set stepOf {}
    dict for {spc d} $fe { dict set stepOf [dict get $d stepPc] $spc }
    set body ""
    set lastConst {}

    set pcs {}
    foreach {pc op a} [dict get $bc ins] { lappend pcs $pc }
    set nextOf {}
    foreach p $pcs q [lrange $pcs 1 end] { if {$q ne ""} { dict set nextOf $p $q } }

    variable wrapPcs [Modular $bc $states $outs $targets $localT $calls [dict get $info mirrors]]
    variable curWrap 0
    # names computed at run time somewhere in the proc (_jtdyn): a value form
    # that sets a variable which is no local of the proc keeps it there
    variable dynProc [expr {1 in [lmap mi [dict values [dict get $info mirrors]] {dict getdef $mi all 0}]}]
    foreach {pc op a} [dict get $bc ins] {
        if {![dict exists $states $pc]} continue      ;# unreachable
        set curWrap [dict exists $wrapPcs $pc]
        set konst $lastConst; set lastConst {}
        if {[dict exists $targets $pc]} { set konst {} }
        set stack [lindex [dict get $states $pc] 0]
        set out [dict get $outs $pc]
        set n [llength $stack]
        set T [lmap v $stack {K $v}]
        # \x01pc\x01: where the code of pc starts (Outline splits the body there)
        append body "\x01$pc\x01\n"
        # "L: ;" -- a declaration may follow, which only C23 allows after a label
        if {[dict exists $targets $pc]} { append body "L$pc: ;\n" }
        append body "  /* $pc: $op $a */\n"
        set nx [dict getdef $nextOf $pc ""]
        set top [lindex $stack end]; set k1 [expr {$n-1}]
        set sec [lindex $stack end-1]; set k2 [expr {$n-2}]

        # values that alias a variable about to change are materialized first
        set keep [expr {$n - [Pops $op $a $stack $fe $stepOf $pc $calls]}]
        if {$op ne "invokeStk" && [dict exists $calls $pc] && [lindex [dict get $calls $pc] 0] eq "builtin"} { set op fallback }
        if {$op ne "invokeStk" && [lindex [dict getdef $calls $pc {}] 0] eq "rec"} { set op recop }
        if {[lindex [dict getdef $calls $pc {}] 0] eq "lsetvar"} { set op lsetvar }
        set lv [::tjit::analyze::LinkVarOf $op $a]
        if {$op in {variable upvar nsupvar} || ($lv ne "" && [dict get $localT $lv] in {link larray})
                || [::tjit::analyze::IsStkAccess $op]} {
            set linkOp $op; set op linked
        }
        append body [Materialize [lrange $stack 0 $keep-1] [lrange $out 0 $keep-1]]

        set fall 1          ;# instruction falls through to the next one
        set curCatch [::tjit::analyze::CatchAt $bc $pc]
        set curPc $pc
        # the innermost command around pc
        set curCmd ""; set bl inf; set ci 0
        foreach cm $cmdl {
            lassign $cm cf ct
            if {$pc >= $cf && $pc <= $ct && $ct - $cf < $bl} { set curCmd $ci; set bl [expr {$ct - $cf}] }
            incr ci
        }
        set c ""
        switch -- $op {
            linked {
                if {[lindex [dict getdef $calls $pc {}] 0] eq "stkcmd"} {
                    append c [StkCmdC $linkOp $a $pc $stack $P $calls [dict get $info mirrors]]
                } else {
                    append c [LinkC $linkOp $a $pc $stack $P $calls]
                }
            }
            expandStart - expandStkTop { }
            recop { append c [RecC $pc [dict get $calls $pc] $a $stack] }
            regexp {
                append c [Hz $pc [list [OE $k2 $sec] [OE $k1 $top]]]
                lassign [Obj $k2 $sec] pre po post
                lassign [Obj $k1 $top] pre2 so post2
                append c "  \{ $pre${pre2}Tcl_WideInt _m; int _rc = jt_regexp(interp, $po, $so, [lindex $a 0], &_m);$post$post2 if (_rc != TCL_OK) goto [label E_out];[Drops [list $k2 $sec $k1 $top]] [slot $k2 int] = _m; \}\n"
                append c [RefreshFor]
            }
            lmap_collect {
                set f [lindex [lsearch -exact -index 0 -all $stack fe] end-1]
                set nl [llength [dict get $fe [::tjit::analyze::A [lindex $stack $f] spc] lists]]
                set ai [expr {$f - $nl - 1}]
                set acc [lindex $stack $ai]
                set s0 [slot $ai obj]
                lassign [Obj $k1 $top] pre o post
                append c "  \{ $pre"
                if {[borrowed $acc]} {
                    append c "$s0 = Tcl_DuplicateObj([E $ai $acc]); Tcl_IncrRefCount($s0); "
                } else {
                    append c "if (Tcl_IsShared($s0)) \{ Tcl_Obj *_d = Tcl_DuplicateObj($s0); Tcl_IncrRefCount(_d); Tcl_DecrRefCount($s0); $s0 = _d; \} "
                }
                append c "Tcl_ListObjAppendElement(NULL, $s0, $o);$post[Drops [list $k1 $top]] \}\n"
            }
            invokeExpanded {
                set xm [lindex [lsearch -exact -index 0 -all $stack xmark] end]
                set argv {}
                for {set kk [expr {$xm + 2}]} {$kk < $n} {incr kk} { lappend argv [list $kk [lindex $stack $kk]] }
                set cw [lindex $stack $xm+1]
                set res [dict get $calls $pc]
                append c [Hz $pc [lmap av $argv {OE {*}$av}]]
                if {[lindex $res 0] eq "tail"} {
                    # tailcall with {*}: the words after "tailcall" (§37)
                    set tailDefer 1
                    set argv [lrange $argv 1 end]
                    set cw [lindex $stack $xm+2]
                    append c [Escape {tail ""} $xm [list [expr {$xm + 2}] $cw] $argv [dict get $P ns] {} {} $P]
                    append c [Done $xm [::tjit::analyze::V obj] $rk]
                    set fall 0
                } else {
                append c [Escape $res $xm [list [expr {$xm + 1}] $cw] $argv [dict get $P ns] {} \
                    [dict getdef [dict get $info mirrors] $pc {}] $P]
                append c [RefreshAll]
                }
            }
            exprStk {
                append c [Escape [dict get $calls $pc] $k1 "" [list [list $k1 $top]] [dict get $P ns] {} \
                    [dict getdef [dict get $info mirrors] $pc {}] $P]
                append c [RefreshAll]
            }
            push {
                set l [lindex $lits_ [lindex $a 0]]
                set cv [::tjit::analyze::classify $l]
                if {[K $cv] in {int double}} {
                    append c "  [slot $n [K $cv]] = [clit [K $cv] $l];\n"
                    if {[K $cv] eq "int"} { set lastConst [list $n [expr {$l + 0}]] }
                }
            }
            loadScalar {
                set v [lindex $a 0]
                set t [dict get $localT $v]
                if {[dict exists $checks $pc]} {
                    set isset [expr {$t eq "obj" ? "v$v" : "v${v}_ok"}]
                    append c "  if (!$isset) { jt_err_novar(interp, [cstr [::tjit::analyze::VarName $P $v]], 0); goto [label E_out]; }\n"
                }
                if {$t eq "num"} {
                    lassign [NumSlot $n] nt ni nd
                    append c "  $nt = v${v}t; $ni = v${v}i; $nd = v${v}d;\n"
                } elseif {$t ne "obj"} { append c "  [slot $n $t] = v$v;\n" }
            }
            storeScalar {
                set v [lindex $a 0]
                set vt [dict get $localT $v]
                if {$vt eq "obj"} {
                    switch -- [K $top] {
                        char { append c "  JT_OSET(v$v, jt_box_char([E $k1 $top]));\n" }
                        int - double - num {
                            # a number into a string variable: formatted
                            lassign [Obj $k1 $top] pre o post
                            append c "  { ${pre}JT_OSET(v$v, $o);$post }\n"
                        }
                        default { append c "  JT_OSET(v$v, [E $k1 $top]);\n" }
                    }
                    append c [RefreshVar $v]
                } elseif {$vt eq "num"} {
                    lassign [NumOf $k1 $top "" ""] pre nt ni nd
                    append c "  v${v}t = $nt; v${v}i = $ni; v${v}d = $nd;[SetOk $v]\n"
                } else {
                    append c "  v$v = [E $k1 $top];[SetOk $v]\n"
                }
            }
            existScalar {
                # info exists on a local (a linked one goes through LinkC)
                set v [lindex $a 0]
                set t [dict get $localT $v]
                set e [expr {[dict exists [lindex [dict get $states $pc] 1] $v] ? 1
                             : $t eq "none" ? 0
                             : $t eq "obj" ? "(v$v != NULL)" : "v${v}_ok"}]
                append c "  [slot $n int] = $e;\n"
            }
            unsetScalar {
                set v [lindex $a 1]
                set t [dict get $localT $v]
                set name [cstr [::tjit::analyze::VarName $P $v]]
                set isset [expr {$t eq "obj" ? "v$v" : "v${v}_ok"}]
                if {[dict exists $iters $v]} {
                    # end of a dict for: the search is let go with the dict
                    append c "  if (v$v) \{ Tcl_DictObjDone(&ds$v); JT_DROP(v$v); \}\n"
                } else {
                    if {[lindex $a 0] & 1} {
                        append c "  if (!$isset) { jt_err_novar(interp, $name, 1); goto [label E_out]; }\n"
                    }
                    append c [expr {$t eq "obj" ? "  JT_DROP(v$v);\n" : "  v${v}_ok = 0;\n"}]
                }
            }
            incrScalarImm - incrScalar {
                set v [lindex $a 0]
                set vt [dict get $localT $v]
                if {$op eq "incrScalar"} { append c [Hz $pc [list [OE $k1 $top]]] }
                if {$op eq "incrScalarImm"} {
                    set amt [clit int [lindex $a 1]]; set dst $n; set pre ""; set post ""
                } else {
                    set dst $k1
                    if {[K $top] eq "obj"} {
                        set amt "_amt"
                        set pre "  [ProfKind conv [E $k1 $top]]Tcl_WideInt _amt; if (Tcl_GetWideIntFromObj(interp, [E $k1 $top], &_amt) != TCL_OK) goto [label E_out];\n"
                        set post "  [string trim [Drops [list $k1 $top]]]\n"
                    } elseif {[K $top] eq "num"} {
                        lassign [NumSlot $k1] nt ni nd
                        set amt "_amt"; set post ""
                        set pre "  Tcl_WideInt _amt; if (jt_num_int(interp, $nt, $ni, $nd, &_amt) != TCL_OK) goto [label E_out];\n"
                    } else { set amt [E $k1 $top]; set pre ""; set post "" }
                }
                append c "  {\n$pre"
                if {$vt eq "num"} {
                    if {[dict exists $info incrInit $pc]} {
                        append c "  Tcl_WideInt _w = 0; if (v${v}_ok && jt_num_int(interp, v${v}t, v${v}i, v${v}d, &_w) != TCL_OK) goto [label E_out];\n"
                    } else {
                        append c "  Tcl_WideInt _w; if (jt_num_int(interp, v${v}t, v${v}i, v${v}d, &_w) != TCL_OK) goto [label E_out];\n"
                    }
                    append c "  JT_ADD(_w, _w, $amt, [label E_ovf]);\n  v${v}t = 0; v${v}i = _w;[SetOk $v]\n$post  [slot $dst int] = _w;\n"
                } elseif {$vt eq "obj"} {
                    if {[dict exists $info incrInit $pc]} {
                        append c "  [expr {[Prof conv 3] ne "" ? "if (v$v) jt_prof\[$::tjit::codegen::profN - 3 + jt_profkind(v$v)\]++; " : ""}]Tcl_WideInt _w = 0; if (v$v && Tcl_GetWideIntFromObj(interp, v$v, &_w) != TCL_OK) goto [label E_out];\n"
                    } else {
                        append c "  [ProfKind conv v$v]Tcl_WideInt _w; if (Tcl_GetWideIntFromObj(interp, v$v, &_w) != TCL_OK) goto [label E_out];\n"
                    }
                    # in place when unshared, as Tcl (no view of it is cached)
                    if {![dict exists $ucache $v] && ![dict exists $bytesv $v]} {
                        append c "  JT_ADD(_w, _w, $amt, [label E_ovf]);\n  if (v$v && !Tcl_IsShared(v$v)) Tcl_SetWideIntObj(v$v, _w); else JT_OSET(v$v, Tcl_NewWideIntObj(_w));\n"
                    } else {
                        append c "  JT_ADD(_w, _w, $amt, [label E_ovf]);\n  JT_OSET(v$v, Tcl_NewWideIntObj(_w));\n"
                    }
                    append c [RefreshVar $v] $post "  [slot $dst int] = _w;\n"
                } else {
                    if {[dict exists $info incrInit $pc]} { append c "  if (!v${v}_ok) v$v = 0;\n" }
                    append c "  JT_ADD(v$v, v$v, $amt, [label E_ovf]);[SetOk $v]\n$post  [slot $dst int] = v$v;\n"
                }
                append c "  }\n"
                if {$op eq "incrScalar" && [K $top] eq "obj"} { append c [RefreshFor] }
            }
            appendScalar - lappendScalar - lappendList {
                set v [lindex $a 0]
                if {$op eq "lappendList"} { append c [Hz $pc [list [OE $k1 $top]]] }
                lassign [Obj $k1 $top] pre o post
                append c "  { ${pre}Tcl_Obj *_a = $o; Tcl_IncrRefCount(_a);\n"
                append c "    if (!v$v) { v$v = Tcl_NewObj(); Tcl_IncrRefCount(v$v); }\n"
                append c "    else if (Tcl_IsShared(v$v)) { Tcl_Obj *_d = Tcl_DuplicateObj(v$v); Tcl_IncrRefCount(_d); Tcl_DecrRefCount(v$v); v$v = _d; }\n"
                switch -- $op {
                    appendScalar  { append c "    Tcl_AppendObjToObj(v$v, _a);\n" }
                    lappendScalar { append c "    if (Tcl_ListObjAppendElement(interp, v$v, _a) != TCL_OK) { Tcl_DecrRefCount(_a);$post goto [label E_out]; }\n" }
                    lappendList   { append c "    if (Tcl_ListObjAppendList(interp, v$v, _a) != TCL_OK) { Tcl_DecrRefCount(_a);$post goto [label E_out]; }\n" }
                }
                append c "    Tcl_DecrRefCount(_a);$post[Drops [list $k1 $top]] }\n"
                append c [RefreshVar $v]
                if {$op eq "lappendList"} { append c [RefreshFor] }
            }
            lsetvar {
                # lset s i v; storeScalar s: in place (the list operand is s itself)
                set v [lindex [dict get $calls $pc] 1]
                set ki [expr {$n - 3}]; set iv [lindex $stack $ki]
                append c [Hz $pc [list [OE $ki $iv] [OE $k2 $sec]]]
                lassign [Obj $k2 $sec] pre o post
                append c "  \{ ${pre}Tcl_Obj *_a = $o; int _rc; Tcl_IncrRefCount(_a);\n"
                if {[K $iv] eq "int"} {
                    append c "    _rc = jt_lset_i(interp, &v$v, [E $ki $iv], _a);\n"
                } else {
                    lassign [Obj $ki $iv] pre2 io post2
                    append c "    \{ ${pre2}_rc = jt_lset_o(interp, &v$v, $io, _a);$post2 \}\n"
                }
                append c "    Tcl_DecrRefCount(_a);$post[Drops [list $ki $iv $k2 $sec]]\n    if (_rc != TCL_OK) goto [label E_out]; \}\n"
                append c [RefreshVar $v]
                append c [RefreshFor]
            }
            pop { append c "  [string trim [Drops [list $k1 $top]]]\n" }
            dup - over {
                set from [expr {$op eq "dup" ? $k1 : $n - 1 - [lindex $a 0]}]
                set v [lindex $stack $from]
                if {[owned $v]} {
                    append c "  [slot $n obj] = [slot $from obj]; Tcl_IncrRefCount([slot $n obj]);\n"
                } elseif {[K $v] eq "num"} {
                    lassign [NumSlot $from] ft fi fd
                    lassign [NumSlot $n] nt ni nd
                    append c "  $nt = $ft; $ni = $fi; $nd = $fd;\n"
                } elseif {[K $v] in {int double char}} {
                    append c "  [slot $n [K $v]] = [slot $from [K $v]];\n"
                }
            }
            reverse {
                set cnt [lindex $a 0]
                set base [expr {$n - $cnt}]
                append c "  {"
                for {set j 0} {$j < $cnt} {incr j} {
                    set kk [expr {$base + $j}]; set v [lindex $stack $kk]
                    if {[K $v] eq "num"} {
                        lassign [NumSlot $kk] ft fi fd
                        append c " int _rt$j = $ft; Tcl_WideInt _ri$j = $fi; double _rd$j = $fd;"
                    } elseif {[K $v] in {int double char} || [owned $v]} {
                        append c " [ctype [K $v]] _r$j = [slot $kk [K $v]];"
                        if {[owned $v]} { append c " [slot $kk obj] = NULL;" }
                    }
                }
                for {set j 0} {$j < $cnt} {incr j} {
                    set kk [expr {$base + $j}]; set v [lindex $stack $kk]
                    set dst [expr {$base + $cnt - 1 - $j}]
                    if {[K $v] eq "num"} {
                        lassign [NumSlot $dst] nt ni nd
                        append c " $nt = _rt$j; $ni = _ri$j; $nd = _rd$j;"
                    } elseif {[K $v] in {int double char} || [owned $v]} {
                        append c " [slot $dst [K $v]] = _r$j;"
                    }
                }
                append c " }\n"
            }
            nop - startCommand { }
            tryCvtToNumeric {
                if {[K $top] in {obj char} && [K [lindex $out end]] eq "obj" && ![HasA [lindex $out end] text]} {
                    append c [Hz $pc [list [OE $k1 $top]]]
                    lassign [Obj $k1 $top] pre o post
                    append c "  \{ ${pre}Tcl_Obj *_t = jt_trycvt(interp, $o);$post if (!_t) goto [label E_out];[Drops [list $k1 $top]] [slot $k1 obj] = _t; \}\n"
                    append c [RefreshFor]
                }
            }
            jump {
                append c "  [Goto $out [lindex $a 0]]\n"
                set fall 0
            }
            jumpTrue - jumpFalse {
                set target [lindex $a 0]
                switch -- [K $top] {
                    int    { set cond [expr {$op eq "jumpFalse" ? "[E $k1 $top] == 0" : "[E $k1 $top] != 0"}]; set op jumpTrue }
                    double { set cond [expr {$op eq "jumpFalse" ? "[E $k1 $top] == 0.0" : "[E $k1 $top] != 0.0"}]; set op jumpTrue }
                    num    { lassign [NumSlot $k1] nt ni nd; set cond "($nt ? $nd != 0.0 : $ni != 0)" }
                    obj {
                        append c [Hz $pc [list [OE $k1 $top]]]
                        append c "  [ProfKind cond [E $k1 $top]]int _b$pc; if (JT_GETBOOL(interp, [E $k1 $top], &_b$pc) != TCL_OK) goto [label E_out];\n"
                        append c "  [string trim [Drops [list $k1 $top]]]\n"
                        append c [RefreshFor]
                        set cond "_b$pc"
                    }
                }
                if {$op eq "jumpFalse"} { set cond "!($cond)" }
                set pb [Prof branch 2]
                if {$pb eq ""} {
                    append c "  if ($cond) [Goto $out $target]\n"
                } else {
                    # counters: not taken, taken
                    append c "  \{ int _pb = ($cond) != 0; jt_prof\[$pb + _pb\]++; if (_pb) [Goto $out $target] \}\n"
                }
            }
            jumpTable {
                set aux [lindex [dict get $bc aux] [lindex $a 0]]
                set mapping [dict get $aux mapping]
                append c [JumpTable $pc $k1 $top $mapping $out]
            }
            jumpTableNum {
                # Tcl 9.1: integer keys; a non-integer value is an error
                set mapping [dict get [lindex [dict get $bc aux] [lindex $a 0]] mapping]
                if {[K $top] eq "int"} {
                    set w [E $k1 $top]
                    append c "  \{\n"
                } else {
                    lassign [Obj $k1 $top] pre o post
                    set w _w$pc
                    append c "  \{ Tcl_WideInt $w; int _rc$pc; ${pre}_rc$pc = Tcl_GetWideIntFromObj(interp, $o, &$w);$post[Drops [list $k1 $top]]\n"
                    append c "    if (_rc$pc != TCL_OK) goto [label E_out];\n"
                }
                foreach {key off} $mapping {
                    append c "    if ($w == [clit int $key]) [Goto $out [expr {$pc + $off}]]\n"
                }
                append c "  \}\n"
            }
            done {
                append c [Done $k1 $top $rk]
                set fall 0
            }
            beginCatch {
                dict set catchBase [lindex $a 0] $n
                append c "  _jtcode = TCL_OK;\n"
            }
            endCatch { append c "  Tcl_ResetResult(interp);\n" }
            pushResult { append c "  [slot $n obj] = Tcl_GetObjResult(interp); Tcl_IncrRefCount([slot $n obj]);\n" }
            pushReturnCode { append c "  [slot $n int] = _jtcode;\n" }
            pushReturnOpts { append c "  [slot $n obj] = Tcl_GetReturnOptions(interp, _jtcode); Tcl_IncrRefCount([slot $n obj]);\n" }
            break - continue {
                # caught by the enclosing catch as code 3 / 4
                append c "  _jtcode = [expr {$op eq "break" ? 3 : 4}]; Tcl_ResetResult(interp); goto C_$curCatch;\n"
                set fall 0
            }
            syntax {
                lassign [Obj $k2 $sec] pre mo post
                lassign [Obj $k1 $top] pre2 oo post2
                append c "  { $pre$pre2 jt_return_opts(interp, $mo, $oo);$post$post2 }\n  goto [label E_out];\n"
                set fall 0
            }
            returnStk {
                # stack: options, value (top)
                lassign [Obj $k2 $sec] pre oo post
                lassign [Obj $k1 $top] pre2 vo post2
                # -code break/continue -level 0: to the innermost loop's
                # targets or catch (analysis returnStk)
                set rg [::tjit::analyze::RangeAt $bc $pc]
                append c "  \{ Tcl_Obj *_v = NULL; int _c; $pre${pre2}_c = jt_return_stk(interp, $oo, $vo, &_v, [expr {$rg ne ""}]);$post$post2[Drops [list $k1 $top $k2 $sec]]\n"
                append c "    if (_c == 1) goto [label E_out];\n"
                if {[lindex $rg 0] eq "loop"} {
                    set e [lindex [dict get $bc exceptions] [lindex $rg 1]]
                    # unwound to the loop's depth: the entries above dropped
                    set d [::tjit::analyze::LoopDepth $states $e $pc]
                    set pout [lrange $out 0 $d-1]
                    set dl {}
                    for {set kk $d} {$kk < $k2} {incr kk} { lappend dl $kk [lindex $out $kk] }
                    set dr [string trim [Drops $dl]]
                    append c "    if (_c == 3) \{ Tcl_DecrRefCount(_v); $dr [Goto $pout [dict get $e break]] \}\n"
                    append c "    if (_c == 4) \{ Tcl_DecrRefCount(_v); $dr [Goto $pout [dict get $e continue]] \}\n"
                } elseif {[lindex $rg 0] eq "catch"} {
                    append c "    if (_c == 3 || _c == 4) \{ _jtcode = _c; Tcl_SetObjResult(interp, _v); Tcl_DecrRefCount(_v); goto C_$curCatch; \}\n"
                }
                if {[string match ::* $ret]} {
                    append c "    if (_c == 2 && !JT_REC(_v, [rd $ret])) \{ Tcl_DecrRefCount(_v); goto [label E_out]; \}\n"
                }
                switch -- $rk {
                    obj { append c "    if (_c == 2) \{ *rv = _v; goto [label Q_ok]; \}\n" }
                    void { append c "    if (_c == 2) \{ Tcl_DecrRefCount(_v); goto [label Q_ok]; \}\n" }
                    default { append c "    if (_c == 2) \{ Tcl_DecrRefCount(_v); jt_err_retkind(interp); goto [label E_out]; \}\n" }
                }
                if {[::tjit::analyze::Rethrow $stack]} {
                    # a re-raise never goes on (analysis returnStk)
                    append c "    Tcl_DecrRefCount(_v); goto [label E_out]; \}\n"
                    set fall 0
                } else {
                    append c "    [slot $k2 obj] = _v; \}\n"
                }
            }
            dictUnset {
                append c [DictOpC $op $a $stack $P]
            }
            verifyDict {
                lassign [Obj $k1 $top] pre o post
                append c "  \{ Tcl_Size _n; int _rc; ${pre}_rc = Tcl_DictObjSize(interp, $o, &_n);$post if (_rc != TCL_OK) goto [label E_out];[Drops [list $k1 $top]] \}\n"
            }
            dictUpdateStart - dictUpdateEnd {
                append c [DictUpdateC $op $a $stack $P $bc]
            }
            dictExpand - dictRecombineImm {
                append c [DictWithC $op $a $stack $P $bc]
            }
            dictRecombineStk {
                append c [DictWithStkC $pc $stack $P $calls [dict get $info mirrors]]
            }
            dictSet {
                lassign $a nk v
                if {[dict get $localT $v] eq "link"} { append c [DictOpC $op $a $stack $P] } else {
                set base [expr {$n - $nk - 1}]
                set pre ""; set post ""; set keys {}
                for {set kk $base} {$kk < $n - 1} {incr kk} {
                    lassign [Obj $kk [lindex $stack $kk]] p1 o p2
                    append pre $p1; append post $p2; lappend keys $o
                }
                lassign [Obj $k1 $top] p1 vo p2
                append pre $p1; append post $p2
                append c "  \{ Tcl_Obj *_k\[$nk\]; int _rc; $pre"
                set j 0
                foreach o $keys { append c "_k\[$j\] = $o; "; incr j }
                append c "\n    if (!v$v) \{ v$v = Tcl_NewDictObj(); Tcl_IncrRefCount(v$v); \}\n"
                append c "    else if (Tcl_IsShared(v$v)) \{ Tcl_Obj *_d = Tcl_DuplicateObj(v$v); Tcl_IncrRefCount(_d); Tcl_DecrRefCount(v$v); v$v = _d; \}\n"
                append c "    _rc = Tcl_DictObjPutKeyList(interp, v$v, $nk, _k, $vo);$post if (_rc != TCL_OK) goto [label E_out];[Drops [Top $stack [expr {$nk + 1}]]] \}\n"
                append c [RefreshVar $v]
                }
            }
            dictFirst - dictNext {
                # the dict iterated is held in v (a reference), the search in
                # ds<v>; value and key get references of their own
                set v [lindex $a 0]
                if {$op eq "dictFirst"} {
                    lassign [Obj $k1 $top] pre o post
                    append c "  \{ Tcl_Obj *_k, *_v; int _done; ${pre}JT_OSET(v$v, $o);$post[Drops [list $k1 $top]]\n"
                    append c "    if (Tcl_DictObjFirst(interp, v$v, &ds$v, &_k, &_v, &_done) != TCL_OK) \{ JT_DROP(v$v); goto [label E_out]; \}\n"
                    set b $k1
                } else {
                    append c "  \{ Tcl_Obj *_k, *_v; int _done;\n    Tcl_DictObjNext(&ds$v, &_k, &_v, &_done);\n"
                    set b $n
                }
                append c "    if (_done) \{ _k = _v = jt_lit\[0\]; \} "
                append c "Tcl_IncrRefCount(_v); Tcl_IncrRefCount(_k); [slot $b obj] = _v; [slot [expr {$b+1}] obj] = _k; [slot [expr {$b+2}] int] = _done; \}\n"
                lit ""
            }
            dictIncrImm - dictLappend - dictAppend {
                # on the local v, in place when it holds the only reference
                set v [lindex $a end]
                if {[dict get $localT $v] eq "link"} { append c [DictOpC $op $a $stack $P] } else {
                set m [expr {$op eq "dictIncrImm" ? 1 : 2}]
                set r [expr {$n - $m}]
                lassign [Obj $r [lindex $stack $r]] pre ko post
                if {$m == 2} {
                    lassign [Obj $k1 $top] p2 vo q2
                    append pre $p2; append post $q2
                }
                set call [switch -- $op {
                    dictIncrImm { format {jt_dict_incr(interp, &v%s, %s, %s)} $v $ko [clit int [lindex $a 0]] }
                    dictLappend { format {jt_dict_lappend(interp, &v%s, %s, %s)} $v $ko $vo }
                    dictAppend  { format {jt_dict_append(interp, &v%s, %s, %s)} $v $ko $vo }
                }]
                append c "  \{ int _rc; ${pre}_rc = $call;$post if (_rc != TCL_OK) goto [label E_out];[Drops [Top $stack $m]] \}\n"
                append c [RefreshVar $v]
                }
            }
            tailcallList {
                lassign [Obj $k1 $top] pre o post
                label X_out; set tailDefer 1
                append c "  \{ ${pre}_jtx = jt_tailcall_list(interp, &jt_tail_cmd, $o);$post goto X_out; \}\n"
                set fall 0
            }
            tailcall {
                set cnt [lindex $a 0]
                set base [expr {$n - $cnt + 1}]   ;# the command word
                set argv {}
                for {set kk [expr {$base+1}]} {$kk < $n} {incr kk} {
                    lappend argv [list $kk [lindex $stack $kk]]
                }
                lassign [dict get $calls $pc] - kind tgt
                append c [Hz $pc [lmap av $argv {OE {*}$av}]]
                if {$kind eq "call" && [dict get $procs $tgt idx] == $i} {
                    # the procedure itself: a jump back to the start (§37)
                    append c [Call $tgt $argv $base $infos $procs self]
                    set tailSelf 1
                } else {
                    # any other: the words (command resolved in the procedure's
                    # namespace; a procedure of the module by its command) go
                    # to jt_tail_cmd, run after this procedure returns by the
                    # module's trampoline (jt_tramp), in the caller's frame
                    set ov {}; set pre ""; set post ""
                    if {$kind eq "call"} {
                        set ov [list [lit [lindex [split $tgt %] 0]]]
                        set ns NULL
                    } else {
                        set ns [lit [dict get $P ns]]
                    }
                    set first [expr {$kind eq "call" ? $base + 1 : $base}]
                    for {set kk $first} {$kk < $n} {incr kk} {
                        lassign [Obj $kk [lindex $stack $kk]] p1 o p2
                        append pre $p1; append post $p2; lappend ov $o
                    }
                    set m [llength $ov]
                    label X_out; set tailDefer 1
                    set j -1
                    append c "  \{ Tcl_Obj *_ov\[$m\]; $pre[::join [lmap o $ov {set _ "_ov\[[incr j]\] = $o;"}] { }] _jtx = jt_tailcall(interp, $ns, &jt_tail_cmd, $m, _ov);$post goto X_out; \}\n"
                }
                set fall 0
            }
            returnImm {
              if {[::tjit::analyze::NormReturn {*}$a] eq {0 1}} {
                # return value (-code ok -level 1): inside a catch it is caught
                # as code 2 (try re-raises it with returnStk); else it returns
                if {$curCatch ne ""} {
                    lassign [Obj $k2 $sec] pre mo post
                    append c "  \{ ${pre}Tcl_SetObjResult(interp, $mo); jt_set_return_opts(interp, TCL_OK, 1);$post \}\n"
                    append c "  _jtcode = TCL_RETURN; goto C_$curCatch;\n"
                } else {
                    append c [Done $k2 $sec $rk]
                }
                set fall 0
              } elseif {[::tjit::analyze::NormReturn {*}$a] ni {{1 1} {1 0}}} {
                # return -code C -level L (§35): Tcl's return options; the
                # caller gets the code (level 1) or TCL_RETURN
                lassign [Obj $k2 $sec] pre mo post
                lassign [Obj $k1 $top] pre2 oo post2
                set call "jt_return_imm(interp, $mo, $oo, [lindex $a 0], [lindex $a 1])"
                if {$curCatch ne ""} {
                    append c "  \{ $pre${pre2}_jtcode = $call;$post$post2 \}\n  goto C_$curCatch;\n"
                } else {
                    append c "  \{ int _rc; $pre${pre2}_rc = $call;$post$post2 [AbnOut _rc] \}\n"
                }
                set fall 0
              } else {
                lassign [Obj $k2 $sec] pre mo post
                if {[HasA $top text] && [A $top text] eq ""} {
                    append c "  { $pre Tcl_SetObjResult(interp, $mo);$post }\n"
                } else {
                    lassign [Obj $k1 $top] pre2 oo post2
                    append c "  { $pre$pre2 jt_return_opts(interp, $mo, $oo);$post$post2 }\n"
                }
                append c "  goto [label E_out];\n"
                set fall 0
              }
            }
            uminus - uplus {
                switch -- [K $top] {
                    int { if {$op eq "uminus"} { append c "  JT_NEG([E $k1 $top], [E $k1 $top], [label E_ovf]);\n" } }
                    double { if {$op eq "uminus"} { append c "  [E $k1 $top] = -[E $k1 $top];\n" } }
                    num - obj - char {
                        lassign [NumSlot $k1] nt ni nd
                        if {[K $top] ne "num"} {
                            append c [Hz $pc [list [OE $k1 $top]]]
                            lassign [NumOf $k1 $top "" [expr {$op eq "uminus" ? "-" : "+"}]] pre xt xi xd
                            append c "  { $pre$nt = $xt; $ni = $xi; $nd = $xd;[Drops [list $k1 $top]] }\n"
                            append c [RefreshFor]
                        }
                        if {$op eq "uminus"} {
                            append c "  if (!$nt) { JT_NEG($ni, $ni, [label E_ovf]); } else { $nd = -$nd; }\n"
                        }
                    }
                }
            }
            not {
                set d [slot $k1 int]
                switch -- [K $top] {
                    int    { append c "  $d = ![E $k1 $top];\n" }
                    double { append c "  $d = ([E $k1 $top] == 0.0);\n" }
                    num { lassign [NumSlot $k1] nt ni nd; append c "  $d = ($nt ? $nd == 0.0 : $ni == 0);\n" }
                    obj {
                        append c [Hz $pc [list [OE $k1 $top]]]
                        append c "  { int _b; if (JT_GETBOOL(interp, [E $k1 $top], &_b) != TCL_OK) goto [label E_out];[Drops [list $k1 $top]] $d = !_b; }\n"
                        append c [RefreshFor]
                    }
                }
            }
            bitnot {
                if {[K $top] eq "int"} { append c "  [E $k1 $top] = ~[E $k1 $top];\n" } else {
                    append c [Hz $pc [list [OE $k1 $top]]]
                    lassign [IntOf $k1 $top "" "~"] pre x
                    append c "  { ${pre}Tcl_WideInt _r = ~$x;[Drops [list $k1 $top]] [slot $k1 int] = _r; }\n"
                    append c [RefreshFor]
                }
            }
            streq - strneq - strcmp { append c [StrCompare $op $k2 $sec $k1 $top] }
            strmap {
                set k3 [expr {$n - 3}]; set third [lindex $stack $k3]
                append c [Hz $pc [list [OE $k3 $third] [OE $k2 $sec] [OE $k1 $top]]]
                lassign [Obj $k3 $third] p1 o1 q1
                lassign [Obj $k2 $sec] p2 o2 q2
                lassign [Obj $k1 $top] p3 o3 q3
                append c "  \{ $p1$p2${p3}Tcl_Obj *_r = jt_strmap($o1, $o2, $o3); Tcl_IncrRefCount(_r);$q1$q2$q3[Drops [list $k3 $third $k2 $sec $k1 $top]] [slot $k3 obj] = _r; \}\n"
                append c [RefreshFor]
            }
            errorPrefixEq {
                # Tcl 9.1, try ... trap: the first N words of two lists
                set d [slot $k2 int]
                lassign [Obj $k2 $sec] pre a1 post
                lassign [Obj $k1 $top] pre2 a2 post2
                append c "  { int _r; $pre${pre2}_r = jt_errprefix(interp, $a1, $a2, [lindex $a 0]);$post$post2 if (_r < 0) goto [label E_out];[Drops [list $k1 $top $k2 $sec]] $d = _r; }\n"
            }
            isEmpty {
                # Tcl 9.1: $x eq "" (numbers are never empty)
                set d [slot $k1 int]
                switch -- [K $top] {
                    char { append c "  $d = [E $k1 $top] < 0;\n" }
                    int - double - num { append c "  $d = 0;\n" }
                    default {
                        lassign [Obj $k1 $top] pre o post
                        append c "  { ${pre}int _r = ($o)->bytes ? ($o)->length == 0 : Tcl_GetCharLength($o) == 0;$post[Drops [list $k1 $top]] $d = _r; }\n"
                    }
                }
            }
            strlen {
                set d [slot $k1 int]
                if {[K $top] eq "char"} {
                    append c "  $d = [E $k1 $top] < 0 ? 0 : 1;\n"
                } elseif {[K $top] eq "obj" && [HasA $top src] && [dict exists $ucache [A $top src]]} {
                    # the cached view's length (a bytes variable's: its byte view)
                    lassign [Uni $k1 $top 1] pre u nn post
                    append c "  { $pre$d = $nn;$post }\n"
                } else {
                    lassign [Obj $k1 $top] pre o post
                    append c "  { ${pre}Tcl_WideInt _r = Tcl_GetCharLength($o);$post[Drops [list $k1 $top]] $d = _r; }\n"
                }
            }
            strindex {
                append c [Hz $pc [list [OE $k1 $top]]]
                lassign [Uni $k2 $sec 1] pre u nn post
                set ix [Index $k1 $top $nn]
                append c "  { ${pre}Tcl_WideInt _i = $ix;[IndexCheck $ix _i $post] Tcl_WideInt _r = (_i >= 0 && _i < $nn) ? (Tcl_WideInt)$u\[_i\] : -1;$post[Drops [list $k2 $sec $k1 $top]] [slot $k2 char] = _r; }\n"
                append c [RefreshFor]
            }
            strrange {
                set k3 [expr {$n-3}]; set third [lindex $stack end-2]
                append c [Hz $pc [list [OE $k2 $sec] [OE $k1 $top]]]
                lassign [Uni $k3 $third 1] pre u nn post b
                set f [Index $k2 $sec $nn]; set l [Index $k1 $top $nn]
                append c "  { ${pre}Tcl_WideInt _f = $f;[IndexCheck $f _f $post] Tcl_WideInt _l = $l;[IndexCheck $l _l $post]"
                append c " Tcl_Obj *_r = [expr {$b eq 1 ? "jt_brange" : "jt_range"}]($u, $nn, _f, _l); Tcl_IncrRefCount(_r);$post[Drops [list $k1 $top $k2 $sec $k3 $third]] [slot $k3 obj] = _r; }\n"
                append c [RefreshFor]
            }
            strrangeImm {
                lassign [Uni $k1 $top 1] pre u nn post b
                lassign $a fspec lspec
                append c "  { ${pre}Tcl_Obj *_r = [expr {$b eq 1 ? "jt_brange" : "jt_range"}]($u, $nn, [IndexSpec $fspec $nn], [IndexSpec $lspec $nn]); Tcl_IncrRefCount(_r);$post[Drops [list $k1 $top]] [slot $k1 obj] = _r; }\n"
            }
            strcat {
                set cnt [lindex $a 0]
                set base [expr {$n - $cnt}]
                if {[dict getdef $calls $pc ""] eq "binfmt"} {
                    # the format of a typed binary scan: read by BinScanC,
                    # which also takes (and drops) the position's slot
                    append c "  [slot $base obj] = NULL;\n"
                    variable bsOperands
                    dict set bsOperands $base [Top $stack $cnt]
                } else {
                append c "  { Tcl_Obj *_r = Tcl_NewObj();"
                foreach {kk v} [Top $stack $cnt] {
                    switch -- [K $v] {
                        obj    { append c " Tcl_AppendObjToObj(_r, [E $kk $v]);" }
                        char   { append c " jt_append_char(_r, [E $kk $v]);" }
                        num    { lassign [NumSlot $kk] nt ni nd; append c " jt_append_num(_r, $nt, $ni, $nd);" }
                        int    { append c [expr {[HasA $v text] ? " Tcl_AppendObjToObj(_r, [lit [A $v text]]);" : " jt_append_int(_r, [E $kk $v]);"}] }
                        double { append c [expr {[HasA $v text] ? " Tcl_AppendObjToObj(_r, [lit [A $v text]]);" : " jt_append_dbl(_r, [E $kk $v]);"}] }
                    }
                }
                append c " Tcl_IncrRefCount(_r);[Drops [Top $stack $cnt]] [slot $base obj] = _r; }\n"
                }
            }
            strclass {
                variable classCode
                set cls [dict get $classCode [string trimleft [lindex $a 0] =]]
                set d [slot $k1 int]
                if {[K $top] eq "char"} {
                    append c "  $d = [E $k1 $top] < 0 ? 1 : jt_isclass($cls, [E $k1 $top]);\n"
                } else {
                    lassign [Uni $k1 $top] pre u nn post
                    append c "  { ${pre}Tcl_WideInt _r = jt_isclass_s($cls, $u, $nn);$post[Drops [list $k1 $top]] $d = _r; }\n"
                }
            }
            strfind - strrfind {
                if {[K $sec] eq "char" && [HasA $top text] && ![HasA $top src]} {
                    set hay [A $top text]
                    set seen {}; set cases ""
                    set idxs [expr {$op eq "strfind" ? [lseq [string length $hay]] : [lreverse [lseq [string length $hay]]]}]
                    foreach ix $idxs {
                        set cp [scan [string index $hay $ix] %c]
                        if {[dict exists $seen $cp]} continue
                        dict set seen $cp 1
                        append cases " case $cp: _r = $ix; break;"
                    }
                    append c "  { Tcl_WideInt _r = -1; switch ([E $k2 $sec]) {$cases default: break; } [slot $k2 int] = _r; }\n"
                } else {
                    lassign [Uni $k2 $sec] pre1 u1 n1 post1
                    lassign [Uni $k1 $top] pre2 u2 n2 post2
                    set fn [expr {$op eq "strfind" ? "jt_find" : "jt_find_last"}]
                    append c "  { $pre1$pre2 Tcl_WideInt _r = $fn\($u1, $n1, $u2, $n2);$post1$post2[Drops [Top $stack 2]] [slot $k2 int] = _r; }\n"

                }
            }
            strmatch {
                lassign [Obj $k2 $sec] pre1 p post1
                lassign [Obj $k1 $top] pre2 s post2
                append c "  { $pre1$pre2 Tcl_WideInt _r = Tcl_StringCaseMatch(Tcl_GetStringFromObj($s, NULL), Tcl_GetStringFromObj($p, NULL), [lindex $a 0]);$post1$post2[Drops [Top $stack 2]] [slot $k2 int] = _r; }\n"
            }
            strcaseLower - strcaseUpper - strcaseTitle {
                set mode [dict get {strcaseLower 0 strcaseUpper 1 strcaseTitle 2} $op]
                lassign [Obj $k1 $top] pre o post
                append c "  { ${pre}Tcl_Obj *_r = jt_case($o, $mode); Tcl_IncrRefCount(_r);$post[Drops [list $k1 $top]] [slot $k1 obj] = _r; }\n"
            }
            list {
                set cnt [lindex $a 0]
                if {$cnt == 0} {
                    append c "  [slot $n obj] = Tcl_NewObj(); Tcl_IncrRefCount([slot $n obj]);\n"
                } else {
                    set base [expr {$n - $cnt}]
                    append c "  { Tcl_Obj *_v\[$cnt\]; Tcl_Obj *_r;"
                    set j 0; set posts ""
                    foreach {kk v} [Top $stack $cnt] {
                        lassign [Obj $kk $v] pre o post
                        append c " ${pre}_v\[$j\] = $o;"
                        append posts $post
                        incr j
                    }
                    append c " _r = Tcl_NewListObj($cnt, _v); Tcl_IncrRefCount(_r);$posts[Drops [Top $stack $cnt]] [slot $base obj] = _r; }\n"
                }
            }
            listLength {
                append c [Hz $pc [list [OE $k1 $top]]]
                lassign [Obj $k1 $top] pre o post
                append c "  { ${pre}Tcl_Size _n; int _rc = Tcl_ListObjLength(interp, $o, &_n);$post if (_rc != TCL_OK) goto [label E_out];[Drops [list $k1 $top]] [slot $k1 int] = _n; }\n"
                append c [RefreshFor]
            }
            listIndex - listIndexImm {
                if {$op eq "listIndex" && [K $top] eq "obj"
                        && !([HasA $top text] && [::tjit::analyze::parseIndex [A $top text]] ne "")} {
                    # the index is an index list in Tcl: jt_lindex
                    append c [Hz $pc [list [OE $k2 $sec] [OE $k1 $top]]]
                    lassign [Obj $k2 $sec] pre o post
                    append c "  \{ ${pre}Tcl_Obj *_r = jt_lindex(interp, $o, [E $k1 $top]);$post if (!_r) goto [label E_out];[Drops [Top $stack 2]] [slot $k2 obj] = _r; \}\n"
                    append c [RefreshFor]
                } else {
                if {$op eq "listIndex"} {
                    set lk $k2; set lv $sec; set ix [Index $k1 $top _n]; set dropped [Top $stack 2]
                    append c [Hz $pc [list [OE $lk $lv] [OE $k1 $top]]]
                } else {
                    set lk $k1; set lv $top; set ix [IndexSpec [lindex $a 0] _n]; set dropped [Top $stack 1]
                    append c [Hz $pc [list [OE $lk $lv]]]
                }
                lassign [Obj $lk $lv] pre o post
                append c "  { ${pre}Tcl_Size _n; Tcl_Obj **_e; Tcl_Obj *_r; int _rc = Tcl_ListObjGetElements(interp, $o, &_n, &_e);"
                append c " if (_rc != TCL_OK) {$post goto [label E_out]; }"
                append c " { Tcl_WideInt _i = $ix;[IndexCheck $ix _i $post] _r = (_i >= 0 && _i < _n) ? _e\[_i\] : jt_empty(); } Tcl_IncrRefCount(_r);$post[Drops $dropped] [slot $lk obj] = _r; }\n"
                append c [RefreshFor]
                }
            }
            listRangeImm {
                append c [Hz $pc [list [OE $k1 $top]]]
                lassign [Obj $k1 $top] pre o post
                lassign $a fspec lspec
                append c "  { ${pre}Tcl_Size _n; Tcl_Obj **_e; Tcl_Obj *_r; int _rc = Tcl_ListObjGetElements(interp, $o, &_n, &_e);"
                append c " if (_rc != TCL_OK) {$post goto [label E_out]; }"
                append c " { Tcl_WideInt _f = [IndexSpec $fspec _n], _l = [IndexSpec $lspec _n]; if (_f < 0) _f = 0; if (_l >= _n) _l = _n - 1;"
                append c " _r = (_f > _l) ? Tcl_NewObj() : Tcl_NewListObj((Tcl_Size)(_l - _f + 1), _e + _f); }"
                append c " Tcl_IncrRefCount(_r);$post[Drops [list $k1 $top]] [slot $k1 obj] = _r; }\n"
                append c [RefreshFor]
            }
            listIn - listNotIn {
                if {[HasA $top text] && ![HasA $top src] && [string is list [A $top text]]} {
                    set elems [A $top text]
                    set ca [CharLike $k2 $sec]
                    set terms {}
                    if {$ca ne ""} {
                        foreach e $elems {
                            if {[string length $e] <= 1} { lappend terms "($ca) == [expr {$e eq "" ? -1 : [scan $e %c]}]" }
                        }
                    } else {
                        lassign [Obj $k2 $sec] pre1 vo post1
                        foreach e $elems { lappend terms "jt_streq($vo, [lit $e])" }
                    }
                    if {![llength $terms]} { set terms 0 }
                    set e "([::join $terms { || }])"
                    if {$op eq "listNotIn"} { set e "!$e" }
                    if {$ca ne ""} {
                        append c "  { Tcl_WideInt _r = $e; [slot $k2 int] = _r; }\n"
                    } else {
                        append c "  { ${pre1}Tcl_WideInt _r = $e;$post1[Drops [list $k2 $sec]] [slot $k2 int] = _r; }\n"
                    }
                } else {
                    append c [Hz $pc [list [OE $k1 $top]]]
                    lassign [Obj $k2 $sec] pre1 vo post1
                    lassign [Obj $k1 $top] pre2 lo post2
                    set neg [expr {$op eq "listNotIn" ? "!" : ""}]
                    append c "  { $pre1$pre2 Tcl_WideInt _r; int _rc = jt_lin(interp, $vo, $lo, &_r);$post1$post2 if (_rc != TCL_OK) goto [label E_out];[Drops [Top $stack 2]] [slot $k2 int] = ${neg}_r; }\n"
                    append c [RefreshFor]

                }
            }
            foreach_start {
                set d [dict get $fe $pc]
                set lists [dict get $d lists]
                set nl [llength $lists]
                append c [Hz $pc [lmap {kk v} [Top $stack $nl] {OE $kk $v}]]
                append c "  fi$pc = 0; fm$pc = 0;\n"
                set j 0
                foreach {kk v} [Top $stack $nl] {
                    set nv [llength [lindex $lists $j]]
                    lassign [Obj $kk $v] pre o post
                    append c "  { ${pre}Tcl_Size _n; int _rc = Tcl_ListObjLength(interp, $o, &_n);$post if (_rc != TCL_OK) goto [label E_out];"
                    append c " if ((_n + $nv - 1) / $nv > fm$pc) fm$pc = (_n + $nv - 1) / $nv; }\n"
                    incr j
                }
                append c [RefreshFor]
                append c "  [Goto $out [dict get $d stepPc]]\n"
                set fall 0
            }
            foreach_step {
                set spc [dict get $stepOf $pc]
                set d [dict get $fe $spc]
                set lists [dict get $d lists]
                set nl [llength $lists]
                set base [expr {$n - 2 - $nl}]
                append c "  if (fi$spc < fm$spc) {\n"
                set j 0
                foreach vl $lists {
                    set kk [expr {$base + $j}]; set v [lindex $stack $kk]
                    lassign [Obj $kk $v] pre o post
                    set nv [llength $vl]
                    # a typed vector (§53): the elements read from its C
                    # array, into the variable's own number object when it can
                    append c "    { ${pre}if (JT_VEC_IS($o)) { const JtVec *_v = JT_VEC_P($o);\n"
                    set m 0
                    foreach var $vl {
                        append c "      { Tcl_WideInt _x = (Tcl_WideInt)fi$spc * $nv + $m; if (_x < _v->len) jt_vec_oset(&v$var, _v, (Tcl_Size)_x); else JT_OSET(v$var, jt_empty()); }\n"
                        incr m
                    }
                    append c "    } else { Tcl_Size _n; Tcl_Obj **_e; int _rc = Tcl_ListObjGetElements(interp, $o, &_n, &_e);"
                    append c " if (_rc != TCL_OK) {$post goto [label E_out]; }\n"
                    set m 0
                    foreach var $vl {
                        append c "      { Tcl_WideInt _x = (Tcl_WideInt)fi$spc * $nv + $m; JT_OSET(v$var, _x < _n ? _e\[_x\] : jt_empty()); }\n"
                        incr m
                    }
                    append c "    } $post }\n"
                    incr j
                }
                append c "    fi$spc++;\n[::join [lmap var [concat {*}$lists] {RefreshVar $var}] {}]    [Goto $out [dict get $d bodyPc]]\n  }\n"
            }
            foreach_end {
                set spc [dict get $stepOf [expr {$pc - 1}]]
                set nl [llength [dict get $fe $spc lists]]
                append c "  [string trim [Drops [Top $stack [expr {$nl + 2}]]]]\n"
            }
            uplevel {
                # Tcl 9.1: {level script} -> result, the uplevel command called out
                set base [expr {$n - 2}]
                set argv [list [list $base [lindex $stack $base]] [list $k1 $top]]
                append c [Hz $pc [lmap av $argv {OE {*}$av}]]
                append c [Escape [dict get $calls $pc] $base "" $argv [dict get $P ns] {} \
                    [dict getdef [dict get $info mirrors] $pc {}] $P]
                append c [RefreshAll]
            }
            invokeStk {
                set cnt [lindex $a 0]
                set base [expr {$n - $cnt}]
                set argv {}
                for {set kk [expr {$base+1}]} {$kk < $n} {incr kk} {
                    lappend argv [list $kk [lindex $stack $kk]]
                }
                set res [dict get $calls $pc]
                append c [Hz $pc [lmap av $argv {OE {*}$av}]]
                switch -- [lindex $res 0] {
                    mathfunc { append c [Mathfunc [lindex $res 1] $argv $base] }
                    vec { append c [VecC $res $argv $base $P] }
                    rec { append c [RecNewC $res $argv $base] }
                    net { append c [NetC $res $argv $base $P] }
                    ffi { append c [FfiC $res $argv $base] }
                    call { append c [Call [lindex $res 1] $argv $base $infos $procs "" [lindex $res 2]] }
                    xcall - escape {
                        if {[lindex $res 0] eq "escape" && [lindex $res 2 0] eq "cmd"} {
                            append c [VFormC $res $base [list $base [lindex $stack $base]] $argv [dict get $P ns] $P]
                        } else {
                            append c [Escape $res $base [list $base [lindex $stack $base]] $argv [dict get $P ns] {} \
                                [dict getdef [dict get $info mirrors] $pc {}] $P]
                        }
                    }
                    upvarStk { append c [UpvarStk $res $base $stack] }
                    builtin {
                        variable narrs
                        set nv [dict getdef [lindex $res 4] 0 ""]
                        if {$nv ne "" && [dict exists $narrs $nv] && [string match ::tcl::array::* [lindex $res 1]]} {
                            append c [NArrCmdC $res $base $argv [list $base [lindex $stack $base]] $nv]
                        } else {
                            append c [Escape $res $base "" $argv [dict get $P ns] [list $base [lindex $stack $base]]]
                        }
                    }
                }
                # binary scan runs no Tcl code: only its operands may have
                # changed representation (the data becomes a byte array)
                set noTcl [expr {[lindex $res 0] in {mathfunc ffi rec}
                    || ([lindex $res 0] eq "vec" && ([llength $res] < 3 || [dict get $localT [lindex $res 2]] ne "link"))
                    || ([lindex $res 0] eq "net" && [lindex $res 1] eq "recv" && [dict get $localT [lindex $res 3]] ne "link")
                    || ([lindex $res 0] eq "escape" && [lindex $res 2 0] eq "cmd" && [dict get [lindex $res 2] cmd] eq "binscan")}]
                append c [expr {$noTcl ? [RefreshFor] : [RefreshAll]}]
            }
            invokeReplace {
                # {word0 .. wordN-1 cmd}: the first M words are replaced by cmd
                lassign $a nw nr
                set base [expr {$n - 1 - $nw}]
                set argv {}; set extra {}
                for {set kk $base} {$kk < $n - 1} {incr kk} {
                    if {$kk < $base + $nr} { lappend extra $kk [lindex $stack $kk] } \
                    else { lappend argv [list $kk [lindex $stack $kk]] }
                }
                lappend extra $k1 $top
                append c [Hz $pc [lmap av $argv {OE {*}$av}]]
                append c [Escape [dict get $calls $pc] $base "" $argv [dict get $P ns] $extra \
                    [dict getdef [dict get $info mirrors] $pc {}] $P]
                append c [RefreshAll]
            }
            fallback {
                set res [dict get $calls $pc]
                set base [expr {$n - [lindex $res 3]}]
                set argv {}
                for {set kk $base} {$kk < $n} {incr kk} { lappend argv [list $kk [lindex $stack $kk]] }
                append c [Hz $pc [lmap av $argv {OE {*}$av}]]
                append c [Escape $res $base "" $argv [dict get $P ns]]
                append c [RefreshAll]
            }
            currentNamespace { }
            infoLevelArgs {
                # info level 0 (the builtin form goes through fallback)
                append c "  [slot $k1 obj] = _jtself; Tcl_IncrRefCount(_jtself);\n"
            }
            resolveCmd - originCmd {
                append c [Escape [dict get $calls $pc] $k1 "" [list [list $k1 $top]] [dict get $P ns]]
                append c [RefreshAll]
            }
            numericType {
                append c [Hz $pc [list [OE $k1 $top]]]
                lassign [Obj $k1 $top] pre o post
                append c "  { ${pre}Tcl_WideInt _t = jt_numtype($o);$post[Drops [list $k1 $top]] [slot $k1 int] = _t; }\n"
                append c [RefreshFor]
            }
            tryCvtToBoolean {
                lassign [Obj $k1 $top] pre o post
                append c "  { ${pre}[slot $n int] = jt_boolv($o) >= 0;$post }\n"
            }
            jtBoolOr {
                lassign [Obj $k1 $top] pre o post
                set else [dict get {eq "_n == 0" ne "_n != 0" 0 0 1 1} [lindex $a 0]]
                append c "  { ${pre}Tcl_Size _n; Tcl_WideInt _b = jt_boolv($o); (void)Tcl_GetStringFromObj($o, &_n);$post[Drops [list $k1 $top]]\n"
                append c "    [slot $k1 int] = _b >= 0 ? _b : ($else); }\n"
            }
            default {
                set kinds [list [K $sec] [K $top]]
                if {[dict getdef $calls $pc ""] eq "cmpdyn"} {
                    append c [DynCompare $pc $op $k2 $sec $k1 $top]
                } elseif {$op in {lt gt le ge eq neq} && ([K $top] in {char obj} || [K $sec] in {char obj})} {
                    append c [StrCompare $op $k2 $sec $k1 $top]
                } elseif {[llength [lsearch -all -inline -regexp $kinds {^(num|obj|char)$}]]} {
                    append c [NumBinary $pc $op $k2 $sec $k1 $top [K [lindex $out end]]]
                } else {
                    set bconst [expr {[llength $konst] && [lindex $konst 0] == $n-1 ? [lindex $konst 1] : ""}]
                    append c [Binary $op [E $k2 $sec] [K $sec] [E $k1 $top] [K $top] $k2 $bconst]
                }
            }
        }
        append body $c
        # fall-through edge into a merge point
        if {$fall && $nx ne "" && [dict exists $states $nx]} {
            append body [Edge $out $nx]
        }
    }

    # ---- assemble
    set np [llength [dict get $P sig params]]
    set cc "[typedProto $i $P $ret] {\n  JT_TEMPS;\n"
    set curPc ""
    if {[set pc0 [Prof call 1]] ne ""} { append cc "  jt_prof\[$pc0\]++;\n" }
    set declStart [string length $cc]
    # called with references (§48): taken at once, before any other call
    if {[llength [::tjit::analyze::MyRefParams $P]]} { append cc "  JtRef *_jtrf = jt_refs; jt_refs = NULL;\n" }
    set objvars {}
    if {"self" in [dict values $calls]} {
        append cc "  Tcl_Obj *_jtself = NULL;\n"; lappend objvars _jtself
    }
    if {[llength [lsearch -all -inline [lmap mi [dict values [dict get $info mirrors]] {dict getdef $mi all 0}] 1]]} {
        append cc "  Tcl_Obj *_jtdyn = NULL;\n"; lappend objvars _jtdyn
    }
    set larrays {}          ;# local arrays: private Tcl arrays, one per call (§23)
    set nlarrays {}         ;# native local arrays: a hash table of the call (§49)
    set linkvars {}
    if {[dict size $catchBase]} { append cc "  int _jtcode = TCL_OK;\n" }
    if {[dict exists $labels X_out]} { append cc "  int _jtx = TCL_OK;\n" }
    if {[dict size $errk]} { append cc "  int _jtl = 0;\n" }
    dict for {v t} $localT {
        if {$t eq "none"} continue
        if {$t eq "link"} {
            # vp: the variable, resolved on the first access (jt_tv_pget)
            append cc "  Tcl_Obj *v$v = NULL;\n  void *vp$v = NULL;\n"; lappend objvars v$v; lappend linkvars $v
            continue
        }
        if {$t eq "larray" && [dict exists $narrs $v]} { append cc "  void *na$v = NULL;\n"; lappend nlarrays $v; continue }
        if {$t eq "larray"} { append cc "  Tcl_Obj *v$v = NULL;\n"; lappend larrays $v; continue }
        if {$t ne "obj" && [dict exists $nullable $v]} { append cc "  int v${v}_ok = [expr {$v < $np}];\n" }
        if {$t eq "num"} { append cc "  int v${v}t = 0; Tcl_WideInt v${v}i = 0; double v${v}d = 0.0;\n"; continue }
        if {$t eq "obj"} {
            append cc "  Tcl_Obj *v$v = NULL;\n"; lappend objvars v$v
            if {[dict exists $iters $v]} { append cc "  Tcl_DictSearch ds$v;\n" }
            if {[dict exists $ucache $v]} {
                set ut [expr {[dict exists $bytesv $v] ? "unsigned char" : "Tcl_UniChar"}]
                append cc "  const $ut *v${v}u = NULL; Tcl_Size v${v}n = 0; int v${v}d = 1;\n"
            }
        } else {
            append cc "  [ctype $t] v$v;\n"
        }
    }
    dict for {spc d} $fe { append cc "  Tcl_Size fi$spc = 0, fm$spc = 0;\n" }
    if {$tailSelf} {
        foreach k [dict keys $tailObj] { append cc "  Tcl_Obj *_tco$k = NULL;\n" }
    }
    dict for {name t} $used {
        if {$t eq "obj"} { append cc "  Tcl_Obj *$name = NULL;\n"; lappend objvars $name } \
        else { append cc "  [ctype $t] $name;\n" }
    }
    set declEnd [string length $cc]
    if {$tailSelf} { append cc "T_top: ;\n" }
    for {set k 0} {$k < $np} {incr k} {
        if {[dict get $localT $k] eq "obj"} {
            # a typed parameter whose variable also holds strings: boxed
            set box [dict getdef {int "Tcl_NewWideIntObj(p%d)" bool "Tcl_NewWideIntObj(p%d)" double "Tcl_NewDoubleObj(p%d)"
                               char "jt_box_char(p%d)"} [dict get [lindex [dict get $P sig params] $k] type] "p%d"]
            append cc "  v$k = [format $box $k]; Tcl_IncrRefCount(v$k);\n"
            if {[dict get [lindex [dict get $P sig params] $k] type] eq "bytes"} {
                # a bytes parameter must hold bytes (characters up to \xFF)
                dict set labels E_out 1
                append cc "  if (!jt_isbytes(interp, v$k)) goto E_out;\n"
            }
            set pt [dict get [lindex [dict get $P sig params] $k] type]
            if {[string match ::* $pt]} {
                # a record parameter (§60): converted, whoever calls
                dict set labels E_out 1
                append cc "  if (!JT_REC(v$k, [rd $pt])) goto E_out;\n"
            }
            append cc [RefreshVar $k]
        } elseif {[dict get $localT $k] eq "num"} {
            set pt [vk [dict get [lindex [dict get $P sig params] $k] type]]
            append cc [expr {$pt eq "double" ? "  v${k}t = 1; v${k}d = p$k;\n" : "  v${k}t = 0; v${k}i = p$k;\n"}]
        } else {
            append cc "  v$k = p$k;\n"
        }
    }
    if {"self" in [dict values $calls]} {
        # info level 0: the words of this call (the proc's qualified name)
        append cc "  _jtself = Tcl_NewListObj(0, NULL); Tcl_IncrRefCount(_jtself); Tcl_ListObjAppendElement(NULL, _jtself, [lit [dict get $P fq]]);\n"
        set k 0
        foreach p [dict get $P sig params] {
            set t [dict get $p type]
            if {$k == $np - 1 && [dict get $P sig variadic]} {
                append cc "  Tcl_ListObjAppendList(NULL, _jtself, p$k);\n"
            } else {
                set box [dict getdef {int "Tcl_NewWideIntObj(p%d)" bool "Tcl_NewWideIntObj(p%d)" double "Tcl_NewDoubleObj(p%d)"
                                      char "jt_box_char(p%d)"} $t "p%d"]
                append cc "  Tcl_ListObjAppendElement(NULL, _jtself, [format $box $k]);\n"
            }
            incr k
        }
    }
    foreach v $larrays {
        append cc "  v$v = jt_larray_new([cstr [::tjit::analyze::VarName $P $v]]); Tcl_IncrRefCount(v$v);\n"
    }
    variable lastDefer $tailDefer
    if {$tailSelf} {
        # tailcall of itself: every local unset, as in a new call
        set reset [concat [lmap v $larrays {set _ "if (v$v) { jt_larray_free(interp, v$v); v$v = NULL; }"}] \
                          [lmap v $nlarrays {set _ "jt_na_free(na$v); na$v = NULL;"}] \
                          [lmap v $linkvars {set _ "jt_tv_unref(vp$v); vp$v = NULL;"}] \
                          [lmap v [dict keys $iters] {set _ "if (v$v) Tcl_DictObjDone(&ds$v);"}] \
                          [lmap o $objvars {set _ "JT_DROP($o);"}]]
        dict for {v t} $localT {
            if {$t in {none link larray}} continue
            if {$t ne "obj" && [dict exists $nullable $v]} { lappend reset "v${v}_ok = [expr {$v < $np}];" }
            if {$t eq "obj" && [dict exists $ucache $v]} { lappend reset "v${v}d = 1;" }
        }
        dict for {spc d} $fe { lappend reset "fi$spc = 0; fm$spc = 0;" }
        set body [string map [list @TAILRESET@ [::join $reset " "]] $body]
    }
    set bodyStart [string length $cc]
    append cc $body
    set bodyEnd [string length $cc]
    set cleanup [::join [concat [lmap v $larrays {set _ "if (v$v) jt_larray_free(interp, v$v);"}] \
                                [lmap v $nlarrays {set _ "jt_na_free(na$v);"}] \
                                [lmap k [dict keys $tailObj] {set _ "JT_DROP(_tco$k);"}] \
                                [lmap v $linkvars {set _ "jt_tv_unref(vp$v);"}] \
                                [lmap v [dict keys $iters] {set _ "if (v$v) Tcl_DictObjDone(&ds$v);"}] \
                                [lmap o $objvars {set _ "JT_DROP($o);"}]] " "]

    # per-command error exits: the error (for the specific exits), the
    # command logged, then the exit
    set curCmd ""
    set errfn {E_ovf jt_err_overflow E_div0 jt_err_divzero E_dom jt_err_domain
               E_nshift jt_err_negshift E_zpow jt_err_zeropow}
    dict for {k tc} $errk {
        lassign $tc target ci
        lassign [lindex $cmdl $ci] - - sfrom script
        set line [expr {[regexp -all \n [string range [dict get $bc body] 0 $sfrom-1]] + 1}]
        set exit [regsub {^E_\w+?(_c\d+)?$} $target {E_out\1}]
        regexp {^(E_[a-z0-9]+)} $target -> kind
        set call [expr {$kind ne "E_out" ? "[dict get $errfn $kind](interp); " : ""}]
        append cc "$k: ${call}_jtl = jt_logcmd(interp, [cstr [string range $script 0 149]], [string length [TclUtf $script]], $line); goto $exit;\n"
        dict set labels $exit 1
    }
    foreach {lab fn} {E_ovf jt_err_overflow E_div0 jt_err_divzero E_dom jt_err_domain
                      E_nshift jt_err_negshift E_zpow jt_err_zeropow} {
        if {[dict exists $labels $lab]} { append cc "$lab: $fn\(interp); goto E_out;\n"; dict set labels E_out 1 }
        foreach ci [dict keys $catchBase] {
            if {[dict exists $labels ${lab}_c$ci]} { append cc "${lab}_c$ci: $fn\(interp); goto E_out_c$ci;\n"; dict set labels E_out_c$ci 1 }
        }
    }
    # catch handlers: drop the owned values above the range's stack depth,
    # then go on at the catch target with the code in _jtcode
    set ex [dict get $bc exceptions]
    dict for {ci base} $catchBase {
        if {[dict exists $labels E_out_c$ci]} { append cc "E_out_c$ci: _jtcode = TCL_ERROR;\n" }
        append cc "C_$ci: ;"
        dict for {name t} $used {
            if {$t eq "obj" && [regexp {^s(\d+)o$} $name -> d] && $d >= $base} { append cc " JT_DROP($name);" }
        }
        append cc " goto L[dict get [lindex $ex $ci] catch];\n"
    }
    if {[dict exists $labels Q_ok]} { append cc "Q_ok: $cleanup return TCL_OK;\n" }
    if {[dict exists $labels X_out]} { append cc "X_out: $cleanup return _jtx;\n" }
    if {[dict exists $labels E_out]} {
        # Tcl names the procedure as it was called; a global one, mostly
        # without the ::
        set pn [dict get $P fq]
        if {[string match ::* $pn] && [string first :: [string range $pn 2 end]] < 0} { set pn [string range $pn 2 end] }
        append cc "E_out: jt_errinfo(interp, [cstr $pn], [expr {[dict size $errk] ? "_jtl" : 0}]); $cleanup return TCL_ERROR;\n"
    }
    append cc "}\n\n"
    set onames [concat $objvars [lmap v $larrays {set _ v$v}]]
    # cold paths to functions of their own (Outline)
    lassign [Outline $i [typedParams $P $ret] [string range $cc $declStart $declEnd-1] \
                 "[string range $cc 0 $bodyStart-1][string range $cc $bodyEnd end]" \
                 [string range $cc $bodyStart $bodyEnd-1] [Arms $bc $states $info] \
                 [dict getdef $info preds {}] $onames] obody before after
    set cc "$before[string range $cc 0 $bodyStart-1]$obody[string range $cc $bodyEnd end]$after"
    # Every Tcl_Obj* of the function lives in one array in memory, not in
    # variables: the error exits (E_out, reached from hundreds of checks)
    # release them all, and as SSA variables they made MIR build a phi with
    # hundreds of operands for each one (tcllib's MD5Hash: minutes of
    # codegen).  They are pointers passed to Tcl calls; a load is cheap.
    if {[llength $onames]} {
        set defs "  Tcl_Obj *_jo\[[llength $onames]\] = \{0\};\n"
        set undefs ""
        set j 0
        foreach o $onames {
            set cc [string map [list "  Tcl_Obj *$o = NULL;\n" ""] $cc]
            append defs "#define $o (_jo\[$j\])\n"
            append undefs "#undef $o\n"
            incr j
        }
        set cc [string map [list "  JT_TEMPS;\n" "  JT_TEMPS;\n$defs"] $cc]
        append cc $undefs
    }
    return $cc
}

# ---------------------------------------------------------------- profile
#
# Profiling (tjit::configure -profile 1, §59 phase A): counters in the
# compiled code, the static array jt_prof of the module, read by its
# function JTPROF (tjit::profile).  A site is {fq pc kind base n}: n
# counters from base; kinds: call (1: calls of the proc), branch (2: a
# conditional jump not taken, taken), conv, cond, cmp and arg (3: what a
# value held before it was converted to a number, to a boolean for a
# condition, compared (< > <= >= == !=), or passed to a typed parameter of
# a direct call: an integer, a double, anything else -- a string to parse).
variable ::tjit::codegen::profSites {}
variable ::tjit::codegen::profN 0

# a site of n counters at the current pc: its first index, "" when not profiling
proc ::tjit::codegen::Prof {kind n} {
    variable profSites; variable profN; variable curPc; variable curFq
    if {![dict get $::tjit::config -profile]} { return "" }
    set base $profN
    lappend profSites [list $curFq $curPc $kind $base $n]
    incr profN $n
    return $base
}
# the statement counting what o holds (a conv or cond site), or ""
proc ::tjit::codegen::ProfKind {kind o} {
    set b [Prof $kind 3]
    expr {$b eq "" ? "" : "jt_prof\[$b + jt_profkind($o)\]++; "}
}

# ---------------------------------------------------------------- cold paths
#
# Outlining (§59, item 1).  MIR generates the machine code of a function on
# its first call (jtmir's lazy generation), and that costs in proportion to
# the size of the function, the branches that never run included.  So the
# arms of conditional branches (if, switch...) that only leave through an
# error, or that are big, become static functions of their own: an arm that
# never runs is never generated, and the function that holds it is smaller.
#
# It works on the C text of the function, split at the pc markers
# (\x01pc\x01): a region is a run of whole pcs [a, e] entered only at a (no
# label inside it is named outside it).  Its function receives the
# function's parameters, the array _jo (the Tcl_Obj* locals, shared) and a
# struct with the other locals it names, copied in and back out.  Each label
# outside the region that it names becomes a return code, on which the
# caller jumps; 0 goes on after the call, where the region's code went on.
# Regions nest.
#
# Minimum lines of C of a region: one that leaves only through errors (cold),
# another arm, an arm run on every iteration of a loop; 0 turns one off.
variable ::tjit::codegen::outline {cold 8 arm 60 loop 0}

# pcs where an arm of a conditional branch begins: the instruction after the
# branch, and each target not also reached from the instruction before it
proc ::tjit::codegen::Arms {bc states info} {
    set preds [dict getdef $info preds {}]
    set order {}
    foreach {pc op a} [dict get $bc ins] { if {[dict exists $states $pc]} { lappend order $pc } }
    set prevOf {}; set nextOf {}
    foreach p [lrange $order 0 end-1] q [lrange $order 1 end] { dict set prevOf $q $p; dict set nextOf $p $q }
    set arms {}
    foreach {pc op a} [dict get $bc ins] {
        if {![dict exists $states $pc]} continue
        switch -- $op {
            jumpTrue - jumpFalse { set ts [list [lindex $a 0]] }
            jumpTable - jumpTableNum {
                set ts [lmap {key off} [dict get [lindex [dict get $bc aux] [lindex $a 0]] mapping] {expr {$pc + $off}}]
            }
            default continue
        }
        if {[dict exists $nextOf $pc]} { dict set arms [dict get $nextOf $pc] 1 }
        foreach t $ts {
            if {![dict exists $prevOf $t] || ![dict exists $preds $t [dict get $prevOf $t]]} { dict set arms $t 1 }
        }
    }
    return $arms
}

# C text without character and string literals and comments
proc ::tjit::codegen::OClean {t} {
    regsub -all {'(?:[^'\\\n]|\\.)+'} $t 0 t
    regsub -all {"(?:[^"\\\n]|\\.)*"} $t {""} t
    regsub -all {/\*.*?\*/} $t "" t
    return $t
}

# the variables declared at the top of a function: name -> C declarator
# format (%s: the name)
proc ::tjit::codegen::ODecls {text skip} {
    set vars {}
    foreach st [split [string map {\n " "} $text] ";"] {
        set parts [split $st ,]
        set re {^\s*((?:const\s+)?(?:unsigned\s+)?[A-Za-z_]\w*)(?:\s*(\*+)\s*|\s+)([A-Za-z_]\w*)\s*(?:=.*)?$}
        if {![regexp $re [lindex $parts 0] -> type stars name]} continue
        if {$type in {return goto if else case}} continue
        set decl [list [list $name "$type $stars"]]
        foreach p [lrange $parts 1 end] {
            if {[regexp {^\s*(\**)\s*([A-Za-z_]\w*)\s*(?:=.*)?$} $p -> s2 nm]} { lappend decl [list $nm "$type $s2"] }
        }
        foreach d $decl {
            lassign $d nm ty
            if {$nm in $skip || [string match _jt_* $nm] || $nm eq "_jo"} continue
            dict set vars $nm $ty
        }
    }
    return $vars
}

# The body of function JT<i>, its cold regions outlined: {body before after},
# before (the regions' structs and prototypes) and after (their functions)
# go around the function.  params: its parameters {"type name" ...}; decls:
# the text of its declarations; rest: the text of the function but its body;
# arms: pcs where an arm begins; preds: pc -> {pred 1 ...}; onames: the
# names of the Tcl_Obj* locals in _jo.
proc ::tjit::codegen::Outline {i params decls rest body arms preds onames} {
    variable outline; variable O
    # head pc text pc text...: each text begins with the marker's newline
    set parts [split $body \x01]
    set head [lindex $parts 0]
    set pcs {}; set texts {}
    foreach {pc t} [lrange $parts 1 end] { lappend pcs $pc; lappend texts [string range $t 1 end] }
    set n [llength $pcs]
    if {!$n || ![dict get $::tjit::config -outline] || ![tcl::mathfunc::max {*}[dict values $outline]]} {
        return [list "$head[::join $texts ""]" "" ""]
    }
    array unset O
    set O(i) $i; set O(n) $n; set O(seq) 0; set O(before) ""; set O(after) ""
    set O(defIdx) {}; set O(params) $params; set O(jo) [expr {[llength $onames] > 0}]
    set O(vars) [ODecls $decls $onames]
    set O(preds) $preds
    set restC [OClean $rest]
    set O(restDefs) [lmap {- x} [regexp -all -inline {(?:^|\n)\s*([A-Za-z_]\w*):} $restC] {set x}]
    set lrefs {}
    foreach x [lsort -unique [regexp -all -inline {\m(?:L\d+|E_\w+|Q_ok|X_out|C_\d+|T_top)\M} $restC]] {
        dict lappend lrefs $x -1
    }
    set k 0
    foreach pc $pcs t $texts {
        set O(pc,$k) $pc; set O(text,$k) $t
        set c [OClean $t]
        set O(def,$k) [expr {[regexp {(?:^|\n)(L\d+): ;} $c -> d] ? $d : ""}]
        if {$O(def,$k) ne ""} { dict set O(defIdx) $O(def,$k) $k }
        regsub {(^|\n)L\d+: ;} $c {\1} c
        set O(refs,$k) [lsort -unique [regexp -all -inline {\m(?:L\d+|E_\w+|Q_ok|X_out|C_\d+|T_top)\M} $c]]
        foreach x $O(refs,$k) { dict lappend lrefs $x $k }
        set O(clean,$k) $c
        set O(bad,$k) [regexp {\mreturn\M|\mT_top\M|@TAILRESET@} $c]
        set O(lines,$k) [regexp -all \n $t]
        set O(arm,$k) [dict exists $arms $pc]
        incr k
    }
    set O(lrefs) $lrefs
    # loops: a label named at or after the code it labels
    set O(spans) {}
    for {set k 0} {$k < $n} {incr k} {
        if {$O(def,$k) eq ""} continue
        set rs [dict getdef $lrefs $O(def,$k) {}]
        if {[llength $rs] && [tcl::mathfunc::max {*}$rs] >= $k} { lappend O(spans) [list $k [tcl::mathfunc::max {*}$rs]] }
    }
    set b [OEmit 0 [expr {$n - 1}] 0]
    set r [list "$head$b" $O(before) $O(after)]
    array unset O
    return $r
}

proc ::tjit::codegen::OEmit {lo hi inner} {
    variable O
    set out ""
    for {set k $lo} {$k <= $hi} {incr k} {
        if {!($inner && $k == $lo) && $O(arm,$k)} {
            lassign [OGrow $k $hi] e joins
            if {$e >= $k && [OQualifies $k $e $joins]} {
                append out [ORegion $k $e]
                set k $e
                continue
            }
        }
        append out $O(text,$k)
    }
    return $out
}

# {e joins}: e, the last pc of the biggest region that begins at k and ends
# by hi (-1: none); joins, whether the code after it is also reached from
# before k (an arm of an if, not the rest of the function after it)
proc ::tjit::codegen::OGrow {k hi} {
    variable O
    if {$O(bad,$k)} { return {-1 0} }
    set need $k; set best -1; set e $k; set joins 0
    while 1 {
        if {$need <= $e} { set best $e }
        set c [expr {$e + 1}]
        if {$c > $hi || $O(bad,$c)} break
        if {$O(def,$c) ne ""} {
            set rs [dict getdef $O(lrefs) $O(def,$c) {}]
            if {[llength $rs]} {
                if {[tcl::mathfunc::min {*}$rs] < $k} { set joins [expr {$best == $e}]; break }
                set need [tcl::mathfunc::max $need {*}$rs]
            }
        }
        set e $c
    }
    return [list $best $joins]
}

# labels named in [k, e] and not defined there
proc ::tjit::codegen::OExits {k e} {
    variable O
    set refs {}; set defs {}
    for {set c $k} {$c <= $e} {incr c} {
        foreach x $O(refs,$c) { dict set refs $x 1 }
        if {$O(def,$c) ne ""} { dict set defs $O(def,$c) 1 }
    }
    lmap x [dict keys $refs] { expr {[dict exists $defs $x] ? [continue] : $x} }
}

proc ::tjit::codegen::OQualifies {k e joins} {
    variable O; variable outline
    set lines 0
    for {set c $k} {$c <= $e} {incr c} { incr lines $O(lines,$c) }
    set exits [OExits $k $e]
    foreach x $exits {
        if {$x ni $O(restDefs) && ![dict exists $O(defIdx) $x]} { return 0 }
    }
    # cold: only errors leave it, and it does not go on into the next pc
    set falls [expr {$e + 1 < $O(n) && (![dict size $O(preds)] || [dict exists $O(preds) $O(pc,[expr {$e + 1}]) $O(pc,$e)])}]
    set cold [expr {!$falls && [llength $exits] && [llength [lsearch -all -not -regexp $exits {^E_}]] == 0}]
    set inloop 0
    foreach s $O(spans) {
        lassign $s q r
        if {$q <= $k && $k <= $r && !($q == $k && $r <= $e)} { set inloop 1; break }
    }
    # not cold: an arm, which ends where the code joins again
    if {!$cold && !$joins} { return 0 }
    set min [dict get $outline [expr {$cold ? "cold" : $inloop ? "loop" : "arm"}]]
    expr {$min > 0 && $lines >= $min}
}

# the region [k, e] as a function; returns the code that calls it
proc ::tjit::codegen::ORegion {k e} {
    variable O
    set s [incr O(seq)]
    set name "JT$O(i)_R$s"
    set body [OEmit $k $e 1]
    set ids {}
    for {set c $k} {$c <= $e} {incr c} { foreach x [regexp -all -inline {\m[A-Za-z_]\w*\M} $O(clean,$c)] { dict set ids $x 1 } }
    set vars [lmap v [dict keys $O(vars)] { expr {[dict exists $ids $v] ? $v : [continue]} }]
    set exits [OExits $k $e]
    set pnames [lmap p $O(params) { regexp -inline {[A-Za-z_]\w*$} $p }]
    set proto "static int $name\([::join [concat $O(params) [list "Tcl_Obj **_jo" "struct ${name}s *_rs"]] {, }])"
    set st "struct ${name}s \{"
    foreach v $vars { append st " [dict get $O(vars) $v]$v;" }
    if {![llength $vars]} { append st " char _u;" }
    append O(before) "$st \};\n$proto;\n"
    set f "/* cold path of JT$O(i): pcs $O(pc,$k)-$O(pc,$e) */\n$proto \{ JT_TEMPS;\n  int _rx = 0;\n"
    foreach v $vars { append f "  [dict get $O(vars) $v]$v = _rs->$v;\n" }
    append f $body "  goto R_out;\n"
    set j 0
    foreach x $exits { append f "$x: _rx = [incr j]; goto R_out;\n" }
    append f "R_out:"
    foreach v $vars { append f " _rs->$v = $v;" }
    append f " return _rx;\n\}\n\n"
    append O(after) $f
    # the call: the label of the first pc stays outside
    set c [expr {$O(def,$k) ne "" ? "$O(def,$k): ;\n" : ""}]
    append c "  \{ struct ${name}s _s$s; int _r$s;"
    foreach v $vars { append c " _s$s.$v = $v;" }
    append c "\n    _r$s = $name\([::join [concat $pnames [list [expr {$O(jo) ? "_jo" : "NULL"}] "&_s$s"]] {, }]);"
    foreach v $vars { append c " $v = _s$s.$v;" }
    if {[llength $exits]} {
        append c "\n    switch (_r$s) \{"
        set j 0
        foreach x $exits { append c " case [incr j]: goto $x;" }
        append c " \}"
    }
    append c " \}\n"
    return $c
}

# number of stack values consumed by an instruction (for materialization)
proc ::tjit::codegen::Pops {op a stack fe stepOf pc {calls {}}} {
    if {[dict exists $::tjit::analyze::access $op] && $op ni {loadScalar storeScalar incrScalarImm incrScalar appendScalar lappendScalar lappendList}} {
        return [lindex [::tjit::analyze::AccessShape $op] 0]
    }
    if {$op ne "invokeStk" && [dict exists $calls $pc] && [lindex [dict get $calls $pc] 0] eq "builtin"} {
        return [lindex [dict get $calls $pc] 3]
    }
    if {[lindex [dict getdef $calls $pc {}] 0] eq "lsetvar"} { return 3 }
    if {$op ne "invokeStk" && [lindex [dict getdef $calls $pc {}] 0] eq "rec"} { return [lindex [dict get $calls $pc] 2] }
    switch -- $op {
        tryCvtToBoolean - existScalar - unsetScalar - arrayExistsImm - arrayMakeImm
            - currentNamespace - beginCatch - endCatch - pushResult - pushReturnCode - infoLevelNumber
            - pushReturnOpts - break - continue { return 0 }
        syntax - returnStk { return 2 }
        exprStk { return 1 }
        expandStart - expandStkTop { return 0 }
        lmap_collect { return 1 }
        regexp { return 2 }
        invokeExpanded { return [expr {[llength $stack] - [lindex [lsearch -exact -index 0 -all $stack xmark] end]}] }
        dictSet { return [expr {[lindex $a 0] + 1}] }
        dictUnset { return [lindex $a 0] }
        verifyDict - dictUpdateEnd { return 1 }
        dictUpdateStart { return 0 }
        dictExpand - dictRecombineImm { return 2 }
        dictRecombineStk { return 3 }
        dictFirst - dictIncrImm { return 1 }
        dictNext { return 0 }
        dictLappend - dictAppend { return 2 }
        numericType - jtBoolOr - variable - upvar - nsupvar - loadArray - incrArrayImm - originCmd
            - resolveCmd - infoLevelArgs
            - existArray - unsetArray { return 1 }
        storeArray - incrArray - appendArray - lappendArray { return 2 }
        invokeReplace { return [expr {[lindex $a 0] + 1}] }
        push - loadScalar - storeScalar - incrScalarImm - dup - over - nop - startCommand
            - tryCvtToNumeric - uplus - jump - foreach_start - foreach_step { return 0 }
        reverse { return [lindex $a 0] }
        incrScalar - appendScalar - lappendScalar - lappendList - pop - jumpTrue - jumpFalse
            - jumpTable - jumpTableNum - isEmpty - done - uminus - not - bitnot - strlen - strrangeImm - strclass
            - strcaseLower - strcaseUpper - strcaseTitle - listLength - listIndexImm
            - listRangeImm { return 1 }
        uplevel - returnImm - errorPrefixEq - streq - strneq - strcmp - strindex - strfind - strrfind - strmatch
            - listIndex - listIn - listNotIn { return 2 }
        strrange - strmap { return 3 }
        strcat - list - invokeStk - tailcall { return [lindex $a 0] }
        tailcallList { return 1 }
        foreach_end {
            set spc [dict get $stepOf [expr {$pc - 1}]]
            return [expr {[llength [dict get $fe $spc lists]] + 2}]
        }
        default { return 2 }
    }
}

# tailcall of the procedure itself: the new arguments into p<k>, the
# frame reset (every local unset, as in a new call), and a jump back to
# the parameter copies (T_top).  Owned argument values are kept in _tco<k>
# (released at the next jump and at exit).
proc ::tjit::codegen::TailSelf {TP pre post cargs rk argv} {
    variable tailObj
    set cargs [lrange $cargs [expr {$rk eq "void" ? 1 : 2}] end]
    set c "  \{ $pre"
    set k 0
    set assign ""
    foreach p [dict get $TP sig params] e $cargs {
        set t [vk [dict get $p type]]
        if {$t eq "obj"} {
            append c "Tcl_Obj *_tc$k = $e; Tcl_IncrRefCount(_tc$k); "
            append assign "JT_DROP(_tco$k); _tco$k = _tc$k; p$k = _tc$k; "
            dict set tailObj $k 1
        } else {
            append c "[ctype $t] _tc$k = $e; "
            append assign "p$k = _tc$k; "
        }
        incr k
    }
    append c "$post\n    @TAILRESET@ $assign\n    goto T_top; \}\n"
    return $c
}

# info of a procedure that may end with a tailcall other than of itself
# (JT_TAILPEND)
proc ::tjit::codegen::HasTail {info idx procs} {
    foreach c [dict values [dict get $info calls]] {
        if {[lindex $c 0] ne "tail"} continue
        if {[lindex $c 1] eq "call" && [dict get $procs [lindex $c 2] idx] == $idx} continue
        return 1
    }
    return 0
}

# A call of a C function declared with tjit::ffi::func (§44-45).  Stages: the
# argument values (boxing, infallible), the scalar conversions, the arrays,
# buffers and structs (their lengths may be other arguments), the call, the
# outputs put in their locals, the frees.  A failed conversion goes to the
# call's own exit, which frees what was allocated.
proc ::tjit::codegen::FfiC {res argv base} {
    variable ffiUsed; variable ffiSeq
    lassign $res - id outs vtypes
    dict set ffiUsed $id 1
    set f [dict get $::tjit::ffi::funcs $id]
    set ps [dict get $f params]
    set fl _ff[incr ffiSeq]
    set E [label E_out]
    set decls ""; set box ""; set conv1 ""; set conv2 ""; set after ""; set frees ""; set post ""
    set cargs {}; set hascb 0
    set nfix [llength $ps]
    # the C value of an integer argument (a length), before and after the call
    set lenIn {}; set lenOut {}
    set j 0; set oi 0
    foreach p $ps {
        if {[dict get $p kind] eq "int"} {
            if {[dict get $p out]} {
                dict set lenIn $j "(Tcl_WideInt)_fo$j"; dict set lenOut $j "(Tcl_WideInt)_fo$j"
            } else {
                dict set lenIn $j "_fa$j"; dict set lenOut $j "_fa$j"
            }
        }
        incr j
    }
    proc LenOf {p which} {
        upvar 1 lenIn lenIn lenOut lenOut
        if {[dict get $p lenidx] >= 0} { return [dict get [set $which] [dict get $p lenidx]] }
        return [dict get $p len]
    }
    # the offset of a parameter (offset.NAME, converted in conv1), or 0
    proc OffOf {p} { expr {[dict get $p offidx] >= 0 ? "_fa[dict get $p offidx]" : 0} }
    set j 0
    foreach av [lrange $argv 0 $nfix-1] p $ps {
        lassign $av kk v
        set ct [dict get $p ctype]
        set k [dict get $p kind]
        if {[dict get $p out]} {
            set lv [lindex $outs $oi]; incr oi
            if {[dict get $p dir] eq "into"} {
                # the C function writes into the variable's vector (made its
                # own first), at the offset
                set code [expr {$k eq "buf" ? 0 : [dict get $p elem code]}]
                append decls "void *_fI$j = NULL; "
                append conv2 "if (jt_ffi_into(interp, &v$lv, [cstr [dict get $p name]], $code, [OffOf $p], [LenOf $p lenIn], &_fI$j) != TCL_OK) goto $fl; "
                lappend cargs "($ct)_fI$j"
                append after [RefreshVar $lv]
                incr j
                continue
            }
            set io [expr {[dict get $p dir] eq "inout"}]
            if {$io} {
                append decls "Tcl_Obj *_fi$j = v$lv; "
                append conv1 "if (!_fi$j) \{ jt_err_novar(interp, [cstr [dict get $p name]], 0); goto $fl; \} "
            }
            set set ""
            switch -- $k {
                int - double {
                    append decls "$ct _fo$j = 0; "
                    if {$io} {
                        if {$k eq "int"} {
                            set neg [expr {[string match unsigned* $ct] || $ct eq "size_t" ? "_w$j < 0 || " : ""}]
                            append conv1 "\{ Tcl_WideInt _w$j; if (Tcl_GetWideIntFromObj(interp, _fi$j, &_w$j) != TCL_OK) goto $fl; if (${neg}(Tcl_WideInt)($ct)_w$j != _w$j) \{ jt_ffi_range(interp, _w$j, [cstr $ct]); goto $fl; \} _fo$j = ($ct)_w$j; \} "
                        } else {
                            append conv1 "\{ double _d$j; if (Tcl_GetDoubleFromObj(interp, _fi$j, &_d$j) != TCL_OK) goto $fl; _fo$j = ($ct)_d$j; \} "
                        }
                    }
                    lappend cargs "&_fo$j"
                    set set [expr {$k eq "int" ? "Tcl_NewWideIntObj((Tcl_WideInt)_fo$j)" : "Tcl_NewDoubleObj((double)_fo$j)"}]
                }
                pointer {
                    append decls "void *_fo$j = NULL; "
                    if {$io} {
                        append conv1 "if (jt_ffi_ptr(interp, _fi$j, [cstr [dict get $p tag]], JT_P_NULLOK, &_fo$j) != TCL_OK) goto $fl; "
                    }
                    lappend cargs "&_fo$j"
                    set set "jt_ffi_ptrobj(_fo$j, [cstr [dict get $p tag]], 1)"
                }
                array {
                    # elements: numbers, strings, pointers, or structs (by name)
                    set es [dict get $p elem sname]
                    set code [expr {$es eq "" ? [dict get $p elem code] : [cstr $es]}]
                    set ain [expr {$es eq "" ? "jt_ffi_arr_in" : "jt_ffi_sarr_in"}]
                    set aout [expr {$es eq "" ? "jt_ffi_arr_out" : "jt_ffi_sarr_out"}]
                    append decls "void *_fA$j = NULL; Tcl_WideInt _fn$j = 0; "
                    append conv2 "_fn$j = [LenOf $p lenIn]; if (!(_fA$j = $ain\(interp, [expr {$io ? "_fi$j" : "NULL"}], $code, _fn$j))) goto $fl; "
                    lappend cargs "($ct)_fA$j"
                    append frees " jt_ffi_free(_fA$j);"
                    set set "$aout\(_fA$j, [LenOf $p lenOut] < _fn$j ? [LenOf $p lenOut] : _fn$j, $code)"
                }
                buf {
                    # the C function writes into a byte array object, handed
                    # to the variable as is (cut to the length: the result
                    # with retlen, an inout length parameter, else LEN)
                    set li [dict get $p lenidx]
                    set cut [expr {[dict get $p retlen] || ($li >= 0 && [dict get [lindex $ps $li] dir] eq "inout")}]
                    set lout [expr {[dict get $p retlen] ? "(Tcl_WideInt)_fr" : [LenOf $p lenOut]}]
                    append decls "Tcl_Obj *_fO$j = NULL; unsigned char *_fB$j = NULL; Tcl_WideInt _fn$j = 0; "
                    append conv2 "_fn$j = [LenOf $p lenIn]; if (!(_fO$j = jt_ffi_bufnew(interp, _fn$j, [expr {$io ? "_fi$j" : "NULL"}], [expr {!$cut}], &_fB$j))) goto $fl; "
                    lappend cargs "_fB$j"
                    append frees " jt_ffi_bufdrop(_fO$j);"
                    set set "jt_ffi_buftake(_fO$j, $lout, _fn$j)"
                }
                struct {
                    set sn [dict get $p sname]
                    append decls "void *_fS$j = NULL; "
                    append conv2 "if (!(_fS$j = jt_ffi_struct_new(interp, [cstr $sn], [expr {$io ? "_fi$j" : "NULL"}]))) goto $fl; "
                    lappend cargs "(jts_$sn *)_fS$j"
                    append frees " jt_ffi_free(_fS$j);"
                    set set "jt_ffi_struct_get([cstr $sn], _fS$j)"
                }
            }
            if {$lv >= 0} { append after " JT_OSET(v$lv, $set);[RefreshVar $lv]" }
            incr j
            continue
        }
        switch -- $k {
            int - double - offset {
                set dt [expr {$k eq "double" ? "double" : "int"}]
                set a [expr {$dt eq "int" ? "_fa$j" : "_fd$j"}]
                append decls "[expr {$dt eq "int" ? "Tcl_WideInt" : "double"}] $a = 0; "
                if {[K $v] eq "num"} {
                    lassign [NumSlot $kk] nt ni nd
                    if {$dt eq "int"} {
                        append conv1 "if (jt_num_int(interp, $nt, $ni, $nd, &$a) != TCL_OK) goto $fl; "
                    } else {
                        append conv1 "$a = [AsDouble $nt $ni $nd]; "
                    }
                } elseif {[K $v] in {obj char}} {
                    lassign [Obj $kk $v] p1 o p2
                    append box $p1; append post $p2
                    set get [expr {$dt eq "int" ? "Tcl_GetWideIntFromObj" : "Tcl_GetDoubleFromObj"}]
                    append conv1 "if ($get\(interp, $o, &$a) != TCL_OK) goto $fl; "
                } else {
                    append conv1 "$a = [coerce [E $kk $v] [K $v] $dt]; "
                }
                # an offset is checked with its parameter's length, not passed
                if {$k eq "offset"} { incr j; continue }
                if {$dt eq "int"} {
                    set neg [expr {[string match unsigned* $ct] || $ct eq "size_t" ? "$a < 0 || " : ""}]
                    append conv1 "if (${neg}(Tcl_WideInt)($ct)$a != $a) \{ jt_ffi_range(interp, $a, [cstr $ct]); goto $fl; \} "
                }
                lappend cargs "($ct)$a"
            }
            string {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                lappend cargs "Tcl_GetStringFromObj($o, NULL)"
            }
            bytes {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                if {[dict get $p offidx] >= 0 || [dict get $p len] ne ""} {
                    # at an offset, or of a length: checked against the size
                    set n [expr {[dict get $p len] eq "" ? -1 : [LenOf $p lenIn]}]
                    append decls "void *_fb$j = NULL; "
                    append conv2 "if (jt_ffi_at(interp, $o, [cstr [dict get $p name]], 0, [OffOf $p], $n, &_fb$j) != TCL_OK) goto $fl; "
                    lappend cargs "(const unsigned char *)_fb$j"
                } else {
                    append decls "const unsigned char *_fb$j = NULL; "
                    # a typed vector (§53): its memory
                    append conv1 "if (!(_fb$j = jt_ffi_bytes(interp, $o))) goto $fl; "
                    lappend cargs "_fb$j"
                }
            }
            pointer {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                append decls "void *_fp$j = NULL; "
                set flags [expr {[dict get $p nullok] ? "JT_P_NULLOK" : "0"}]
                append conv1 "if (jt_ffi_ptr(interp, $o, [cstr [dict get $p tag]], $flags, &_fp$j) != TCL_OK) goto $fl; "
                lappend cargs "_fp$j"
                if {[dict get $p dispose]} { append after " jt_ffi_unreg(_fp$j);" }
            }
            callback {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                append decls "void *_fc$j = NULL; "
                append conv1 "if (jt_ffi_cb(interp, [cstr [dict get $p cbname]], $o, &_fc$j) != TCL_OK) goto $fl; "
                lappend cargs "_fc$j"
                set hascb 1
            }
            array {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                append decls "void *_fA$j = NULL; "
                # a declared length bounds the list
                set cap [expr {[dict get $p len] eq "" ? -1 : [LenOf $p lenIn]}]
                set es [dict get $p elem sname]
                if {[dict get $p offidx] >= 0} {
                    # at an offset: a vector of the element type, its memory
                    append conv2 "if (jt_ffi_at(interp, $o, [cstr [dict get $p name]], [dict get $p elem code], [OffOf $p], $cap, &_fA$j) != TCL_OK) goto $fl; "
                } elseif {$es eq ""} {
                    # a typed vector of the element type (§53): its memory
                    set ec [dict get $p elem code]
                    append decls "void *_fV$j = NULL; "
                    append conv2 "if (!(_fA$j = _fV$j = jt_ffi_vecdata($o, $ec, $cap)) && !(_fA$j = jt_ffi_arr_in(interp, $o, $ec, $cap))) goto $fl; "
                    append frees " if (!_fV$j) jt_ffi_free(_fA$j);"
                } else {
                    append conv2 "if (!(_fA$j = jt_ffi_sarr_in(interp, $o, [cstr $es], $cap))) goto $fl; "
                    append frees " jt_ffi_free(_fA$j);"
                }
                lappend cargs "($ct)_fA$j"
            }
            struct {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                set sn [dict get $p sname]
                append decls "void *_fS$j = NULL; "
                append conv2 "if (!(_fS$j = jt_ffi_struct_new(interp, [cstr $sn], $o))) goto $fl; "
                lappend cargs [expr {[dict get $p byval] ? "*(jts_$sn *)_fS$j" : "(jts_$sn *)_fS$j"}]
                append frees " jt_ffi_free(_fS$j);"
            }
        }
        incr j
    }
    # variadic arguments: TYPE VALUE pairs (the C default promotions)
    set x 0
    foreach {tw av} [lrange $argv $nfix end] d $vtypes {
        lassign $av kk v
        set k [dict get $d kind]; set ct [dict get $d ctype]
        switch -- $k {
            int - double {
                set dt [expr {$k eq "int" ? "int" : "double"}]
                set a _fv$x
                append decls "[expr {$dt eq "int" ? "Tcl_WideInt" : "double"}] $a = 0; "
                if {[K $v] eq "num"} {
                    lassign [NumSlot $kk] nt ni nd
                    append conv1 [expr {$dt eq "int" ? "if (jt_num_int(interp, $nt, $ni, $nd, &$a) != TCL_OK) goto $fl; " : "$a = [AsDouble $nt $ni $nd]; "}]
                } elseif {[K $v] in {obj char}} {
                    lassign [Obj $kk $v] p1 o p2
                    append box $p1; append post $p2
                    append conv1 "if ([expr {$dt eq "int" ? "Tcl_GetWideIntFromObj" : "Tcl_GetDoubleFromObj"}](interp, $o, &$a) != TCL_OK) goto $fl; "
                } else {
                    append conv1 "$a = [coerce [E $kk $v] [K $v] $dt]; "
                }
                if {$dt eq "int"} {
                    set neg [expr {[string match unsigned* $ct] || $ct eq "size_t" ? "$a < 0 || " : ""}]
                    append conv1 "if (${neg}(Tcl_WideInt)($ct)$a != $a) \{ jt_ffi_range(interp, $a, [cstr $ct]); goto $fl; \} "
                    # narrower than int: passed as int
                    lappend cargs [expr {[dict get $d code] in {1 2 3 4} ? "(int)$a" : "($ct)$a"}]
                } else {
                    lappend cargs "(double)$a"
                }
            }
            string {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                lappend cargs "Tcl_GetStringFromObj($o, NULL)"
            }
            pointer {
                lassign [Obj $kk $v] p1 o p2
                append box $p1; append post $p2
                append decls "void *_fv$x = NULL; "
                append conv1 "if (jt_ffi_ptr(interp, $o, \"\", 0, &_fv$x) != TCL_OK) goto $fl; "
                lappend cargs "_fv$x"
            }
        }
        incr x
    }
    set call "jtf_$id\([::join $cargs {, }])"
    set rt [dict get $f ret]
    set dl {}
    foreach av $argv { lappend dl {*}$av }
    set c "  \{ $decls\n    $box\n    $conv1\n    $conv2\n"
    set rk [dict get $rt kind]
    switch -- $rk {
        void { append c "    $call;\n" }
        struct { append c "    jts_[dict get $rt sname] _fr = $call;\n" }
        default { append c "    [dict get $rt ctype] _fr = $call;\n" }
    }
    append c "   $after$frees$post\n"
    if {$hascb} { append c "    if (jt_cb_pending(interp)) goto $E;\n" }
    switch -- $rk {
        void { append c "   [Drops $dl]\n" }
        int {
            if {[string match unsigned* [dict get $rt ctype]] || [dict get $rt ctype] eq "size_t"} {
                # an unsigned 64-bit result above the largest Tcl_WideInt
                append c "    if ((unsigned long long)_fr > 9223372036854775807ULL) goto [label E_ovf];\n"
            }
            append c "   [Drops $dl] [slot $base int] = (Tcl_WideInt)_fr;\n"
        }
        double { append c "   [Drops $dl] [slot $base double] = (double)_fr;\n" }
        string { append c "    \{ Tcl_Obj *_z = jt_ffi_str(_fr); Tcl_IncrRefCount(_z);[Drops $dl] [slot $base obj] = _z; \}\n" }
        pointer { append c "    \{ Tcl_Obj *_z = jt_ffi_ptrobj(_fr, [cstr [dict get $rt tag]], 1); Tcl_IncrRefCount(_z);[Drops $dl] [slot $base obj] = _z; \}\n" }
        struct { append c "    \{ Tcl_Obj *_z = jt_ffi_struct_get([cstr [dict get $rt sname]], &_fr); Tcl_IncrRefCount(_z);[Drops $dl] [slot $base obj] = _z; \}\n" }
    }
    append c "    if (0) \{ $fl:$frees$post goto $E; \}\n  \}\n"
    return $c
}

# a code other than ok in rcv, out of any catch: what the procedure
# returns, as Tcl's procedure epilogue (TCL_RETURN: one level less; break
# and continue: an error)
proc ::tjit::codegen::AbnOut {rcv} {
    variable curRk
    set ok [expr {$curRk eq "obj" ? "*rv = Tcl_GetObjResult(interp); Tcl_IncrRefCount(*rv); " : ""}]
    label Q_ok; label X_out
    return "if ($rcv != TCL_ERROR) \{ _jtx = jt_callcode(interp, $rcv); if (_jtx == TCL_OK) \{ ${ok}goto Q_ok; \} if (_jtx != TCL_ERROR) goto X_out; \} goto [label E_out];"
}

proc ::tjit::codegen::Done {k v rk} {
    variable curRet
    if {[string match ::* $curRet] && [A $v rec] ne $curRet} {
        # declared to return a record (§60): converted
        lassign [Obj $k $v] pre o post
        set c "  \{ ${pre}int _ok = JT_REC($o, [rd $curRet]) != NULL;$post if (!_ok) goto [label E_out]; \}\n"
        return $c[Done1 $k $v $rk]
    }
    Done1 $k $v $rk
}
proc ::tjit::codegen::Done1 {k v rk} {
    if {$rk eq "void"} {
        label Q_ok
        return "  [string trim [Drops [list $k $v]]] goto Q_ok;\n"
    }
    label Q_ok
    switch -- $rk {
        obj {
            switch -- [K $v] {
                obj {
                    if {[owned $v]} { return "  *rv = [E $k $v]; [E $k $v] = NULL; goto Q_ok;\n" }
                    return "  *rv = [E $k $v]; Tcl_IncrRefCount(*rv); goto Q_ok;\n"
                }
                char { return "  *rv = jt_box_char([E $k $v]); Tcl_IncrRefCount(*rv); goto Q_ok;\n" }
                num {
                    lassign [NumSlot $k] nt ni nd
                    return "  *rv = jt_box_num($nt, $ni, $nd); Tcl_IncrRefCount(*rv); goto Q_ok;\n"
                }
                int - double {
                    lassign [Obj $k $v] pre o post
                    if {$pre eq ""} { return "  *rv = $o; Tcl_IncrRefCount(*rv); goto Q_ok;\n" }
                    set mk [expr {[K $v] eq "int" ? "Tcl_NewWideIntObj" : "Tcl_NewDoubleObj"}]
                    return "  *rv = $mk\([E $k $v]); Tcl_IncrRefCount(*rv); goto Q_ok;\n"
                }
            }
        }
        char { return "  *rv = [E $k $v]; goto Q_ok;\n" }
        default {
            if {[K $v] eq "num"} {
                lassign [NumSlot $k] nt ni nd
                if {$rk eq "double"} { return "  *rv = [AsDouble $nt $ni $nd]; goto Q_ok;\n" }
                return "  { Tcl_WideInt _w; if (jt_num_int(interp, $nt, $ni, $nd, &_w) != TCL_OK) goto [label E_out]; *rv = _w; goto Q_ok; }\n"
            }
            return "  *rv = [coerce [E $k $v] [K $v] $rk]; goto Q_ok;\n"
        }
    }
}

proc ::tjit::codegen::JumpTable {pc k v mapping out} {
    set c ""
    set cases {}
    switch -- [K $v] {
        char {
            append c "  switch ([E $k $v]) {\n"
            foreach {key off} $mapping {
                set t [expr {$pc + $off}]
                if {[string length $key] > 1} continue
                set cp [expr {$key eq "" ? -1 : [scan $key %c]}]
                append c "  case $cp: [Goto $out $t]\n"
            }
            append c "  }\n"
        }
        int {
            foreach {key off} $mapping {
                set t [expr {$pc + $off}]
                if {![string is wideinteger -strict $key] || $key ne [expr {$key + 0}]} continue
                append c "  if ([E $k $v] == [clit int $key]) [Goto $out $t]\n"
            }
        }
        default {
            lassign [::tjit::codegen::Obj $k $v] pre o post
            append c "  { int _j = -1; ${pre}"
            set j 0; set gotos ""
            foreach {key off} $mapping {
                set t [expr {$pc + $off}]
                append c "[expr {$j ? " else " : ""}]if (jt_streq($o, [lit $key])) _j = $j;"
                append gotos "    case $j: [Goto $out $t]\n"
                incr j
            }
            append c "$post[Drops [list $k $v]]\n    switch (_j) {\n$gotos    }\n  }\n"
        }
    }
    return $c
}

# eq/ne/lt/... and streq/strneq/strcmp on strings and chars
proc ::tjit::codegen::StrCompare {op ka a kb b} {
    set cmp [dict getdef {lt < gt > le <= ge >= eq == neq != streq == strneq !=} $op ""]
    set dst [slot $ka int]
    set drops [Drops [list $ka $a $kb $b]]
    # char vs char, char vs constant of at most one character
    set ca [CharLike $ka $a]; set cb [CharLike $kb $b]
    if {$ca ne "" && $cb ne ""} {
        if {$op eq "strcmp"} { return "  { Tcl_WideInt _x = $ca, _y = $cb;$drops $dst = (_x > _y) - (_x < _y); }\n" }
        return "  { Tcl_WideInt _r = ($ca $cmp $cb);$drops $dst = _r; }\n"
    }
    lassign [Obj $ka $a] pre1 oa post1
    lassign [Obj $kb $b] pre2 ob post2
    # profile: what an operand of a comparison that may be numeric holds
    if {$op in {lt gt le ge eq neq}} {
        if {[K $a] eq "obj"} { append pre1 [ProfKind cmp $oa] }
        if {[K $b] eq "obj"} { append pre2 [ProfKind cmp $ob] }
    }
    if {$op in {eq neq streq strneq}} {
        if {[K $a] eq "char" && [K $b] eq "obj"} { set e "jt_streq_c($ob, [E $ka $a])"; set pre1 ""; set post1 "" } \
        elseif {[K $b] eq "char" && [K $a] eq "obj"} { set e "jt_streq_c($oa, [E $kb $b])"; set pre2 ""; set post2 "" } \
        else { set e "jt_streq($oa, $ob)" }
        if {$cmp eq "!="} { set e "!$e" }
        return "  { $pre1$pre2 Tcl_WideInt _r = $e;$post1$post2$drops $dst = _r; }\n"
    }
    if {$op eq "strcmp"} {
        return "  { $pre1$pre2 Tcl_WideInt _r = jt_strcmp($oa, $ob);$post1$post2$drops $dst = _r; }\n"
    }
    return "  { $pre1$pre2 Tcl_WideInt _r = (jt_strcmp($oa, $ob) $cmp 0);$post1$post2$drops $dst = _r; }\n"
}

# C expression for a char-like value (char, or constant of <= 1 character), else ""
proc ::tjit::codegen::CharLike {k v} {
    if {[K $v] eq "char"} { return [E $k $v] }
    if {[HasA $v text] && [string length [A $v text]] <= 1} {
        set t [A $v text]
        return [expr {$t eq "" ? "-1" : [scan $t %c]}]
    }
    return ""
}

# k > 0 and a power of two -> log2(k), else -1
proc ::tjit::codegen::Log2 {k} {
    if {$k eq "" || $k <= 0 || ($k & ($k - 1)) != 0} { return -1 }
    set n 0; while {$k > 1} { set k [expr {$k >> 1}]; incr n }
    return $n
}

# Arithmetic with a dynamic operand (num, or a string used as a number).
# rk: the result kind the analysis gave (int, double or num)
proc ::tjit::codegen::NumBinary {pc op ka a kb b rk} {
    variable ::tjit::analyze::intOnly
    set opn [::tjit::analyze::OpName $op]
    set c [Hz $pc [list [OE $ka $a] [OE $kb $b]]]
    set drops [Drops [list $ka $a $kb $b]]
    if {$op in $intOnly} {
        lassign [IntOf $ka $a "left " $opn] p1 x
        lassign [IntOf $kb $b "right " $opn] p2 y
        append c "  \{ $p1$p2\n[Binary $op $x int $y int $ka]  $drops \}\n"
    } elseif {$op in {lt gt le ge eq neq}} {
        lassign [NumOf $ka $a "" ""] p1 ta ia da
        lassign [NumOf $kb $b "" ""] p2 tb ib db
        # both integers (an element of an integer vector against an int):
        # inline, no call
        append c "  \{ $p1${p2}int _c = (!($ta) && !($tb)) ? (($ia > $ib) - ($ia < $ib)) : jt_cmp_nn($ta, $ia, $da, $tb, $ib, $db);$drops [slot $ka int] = [CmpResult $op _c]; \}\n"
    } else {
        lassign [NumOf $ka $a "left " $opn] p1 ta ia da
        lassign [NumOf $kb $b "right " $opn] p2 tb ib db
        set A [AsDouble $ta $ia $da]; set B [AsDouble $tb $ib $db]
        append c "  \{ $p1$p2$drops\n"
        if {$rk eq "double"} {
            append c [Binary $op $A double $B double $ka]
        } else {
            set nt [lindex [NumSlot $ka] 0]
            append c "  if (!($ta) && !($tb)) \{\n[Binary $op $ia int $ib int $ka]  $nt = 0; \} else \{\n[Binary $op $A double $B double $ka]  $nt = 1; \}\n"
        }
        append c "  \}\n"
    }
    append c [RefreshFor]
    return $c
}
# C expression for a comparison result from a -1/0/1/2 (unordered) code
proc ::tjit::codegen::CmpResult {op c} {
    set cmp [dict get {lt < gt > le <= ge >= eq == neq !=} $op]
    return "($c == 2 ? [expr {$op eq "neq" ? 1 : 0}] : ($c $cmp 0))"
}
# A comparison Tcl decides at run time: numeric when both are numbers
proc ::tjit::codegen::DynCompare {pc op ka a kb b} {
    set c [Hz $pc [list [OE $ka $a] [OE $kb $b]]]
    set drops [Drops [list $ka $a $kb $b]]
    set sa [expr {[K $a] in {obj char}}]; set sb [expr {[K $b] in {obj char}}]
    if {$sa && $sb} {
        lassign [Obj $ka $a] p1 oa q1
        lassign [Obj $kb $b] p2 ob q2
        set e "jt_cmp_oo($oa, $ob)"
    } elseif {$sa} {
        lassign [Obj $ka $a] p1 oa q1
        lassign [NumOf $kb $b "" ""] p2 tb ib db; set q2 ""
        set e "jt_cmp_on($oa, $tb, $ib, $db)"
    } else {
        lassign [NumOf $ka $a "" ""] p1 ta ia da; set q1 ""
        lassign [Obj $kb $b] p2 ob q2
        set e "-jt_cmp_on($ob, $ta, $ia, $da)"
    }
    if {$sa && [K $a] eq "obj"} { append p1 [ProfKind cmp $oa] }
    if {$sb && [K $b] eq "obj"} { append p2 [ProfKind cmp $ob] }
    append c "  \{ $p1${p2}int _c = $e; if (_c == -2) _c = 2;$q1$q2$drops [slot $ka int] = [CmpResult $op _c]; \}\n"
    append c [RefreshFor]
    return $c
}

# Modular arithmetic.  The low k bits of a+b, a-b, a*b, a<<n, a|b, a^b, a&b,
# ~a and -a depend only on the low k bits of a and b; the low k bits of
# a>>n (n constant) on the low k+n bits of a.  So an add, sub, mult or lshift
# whose result is needed only to 64 bits or fewer can be computed modulo 2^64
# instead of raising "integer overflow": the bits that are used are the ones
# Tcl computes with bignums.  Typical: 32-bit hashes and rotations,
# ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF, also through local variables
# that are only ever used that way (tcllib's sha1: B is rotated left by 30
# and never masked, and Tcl 9's int() keeps every bit, so B grows past 64
# bits, but every use of B takes its low 32 bits).
#
# The bits demanded of a value: by `& c` (c a non-negative literal) the
# length of c; through the operators above, what their result is demanded;
# by anything else (a comparison, a store to a variable used otherwise, a
# call, a return, the right operand of a shift...) all of them.  Values are
# followed on straight-line stretches of the bytecode, and through local
# variables touched only by loadScalar/storeScalar and never mirrored
# (whatever their type: every use of such a variable is an
# operand that converts it to an integer).  Returns a dict whose keys are the pcs to compute with
# wraparound.
proc ::tjit::codegen::ModEdge {e edge} {
    upvar 1 edges edges
    if {[lindex $e 0] eq "n"} { dict lappend edges [lindex $e 1] $edge }
}
proc ::tjit::codegen::Modular {bc states outs targets localT calls mirrors} {
    set lits [dict get $bc lits]
    set INF 65
    set pass {add sub mult bitor bitxor bitand}
    set ovf {add sub mult lshift}
    # eligible variables
    set vok {}
    if {![llength [lsearch -all -inline [lmap m [dict values $mirrors] {dict getdef $m all 0}] 1]]} {
        dict for {v t} $localT { if {$t ni {link larray}} { dict set vok $v 1 } }
        foreach m [dict values $mirrors] { foreach v [dict getdef $m locals {}] { dict unset vok $v } }
        foreach {pc op a} [dict get $bc ins] {
            if {$op in {loadScalar storeScalar}} continue
            set lv [::tjit::analyze::LinkVarOf $op $a]
            if {$lv ne ""} { dict unset vok $lv }
        }
    }
    set edges {}                 ;# node -> list of {sink bits} | {pass node k} | {exact}
    set sim {}                   ;# per stack slot: {} | {n node} | {c value}
    set opOf {}
    set reset {
        foreach e $sim { ModEdge $e exact }
        set sim [lrepeat $depth {}]
    }
    foreach {pc op a} [dict get $bc ins] {
        dict set opOf $pc $op
        if {![dict exists $states $pc]} continue
        set depth [llength [lindex [dict get $states $pc] 0]]
        if {[dict exists $targets $pc] || [llength $sim] != $depth} { eval $reset }
        switch -- $op {
            startCommand - nop - tryCvtToNumeric - uplus { }
            push {
                set l [lindex $lits [lindex $a 0]]
                if {[string is entier -strict $l] && $l >= 0 && $l < 2**63} {
                    lappend sim [list c [expr {$l + 0}]]
                } else { lappend sim {} }
            }
            pop { ModEdge [lindex $sim end] {sink 0}; set sim [lrange $sim 0 end-1] }
            loadScalar {
                set v [lindex $a 0]
                lappend sim [expr {[dict exists $vok $v] ? [list n v$v] : {}}]
            }
            storeScalar {
                set v [lindex $a 0]
                if {[dict exists $vok $v]} {
                    ModEdge [lindex $sim end] [list pass v$v 0]
                    lset sim end [list n v$v]
                } else {
                    ModEdge [lindex $sim end] exact
                    lset sim end {}
                }
            }
            uminus - bitnot {
                ModEdge [lindex $sim end] [list pass $pc 0]
                lset sim end [list n $pc]
            }
            add - sub - mult - lshift - rshift - bitor - bitxor - bitand - div - mod - expon
            - lt - gt - le - ge - eq - neq {
                lassign [lrange $sim end-1 end] x y
                set sim [lrange $sim 0 end-2]
                set r [list n $pc]
                if {$op eq "bitand" && ([lindex $y 0] eq "c" || [lindex $x 0] eq "c")} {
                    set c [expr {[lindex $y 0] eq "c" ? [lindex $y 1] : [lindex $x 1]}]
                    set bits 0; while {$c >> $bits} { incr bits }
                    ModEdge $x [list sink $bits]; ModEdge $y [list sink $bits]
                    set r {}
                } elseif {$op in $pass} {
                    ModEdge $x [list pass $pc 0]; ModEdge $y [list pass $pc 0]
                } elseif {$op eq "lshift"} {
                    ModEdge $x [list pass $pc 0]; ModEdge $y exact
                } elseif {$op eq "rshift" && [lindex $y 0] eq "c" && [lindex $y 1] < 64} {
                    ModEdge $x [list pass $pc [lindex $y 1]]
                } else {
                    ModEdge $x exact; ModEdge $y exact; set r {}
                }
                lappend sim $r
            }
            invokeStk {
                # int(x) / wide(x) of an integer: x itself
                if {$a == 2 && [dict getdef $calls $pc {}] in {{mathfunc int} {mathfunc wide}}} {
                    ModEdge [lindex $sim end] [list pass $pc 0]
                    set sim [lrange $sim 0 end-2]
                    lappend sim [list n $pc]
                } else {
                    set depth [llength [dict get $outs $pc]]; eval $reset
                }
            }
            default { set depth [llength [dict get $outs $pc]]; eval $reset }
        }
    }
    foreach e $sim { ModEdge $e exact }
    # bits demanded of each node: least fixpoint, from 0 up
    set dem {}
    set changed 1
    while {$changed} {
        set changed 0
        dict for {n es} $edges {
            set d 0
            foreach e $es {
                switch -- [lindex $e 0] {
                    sink  { set x [lindex $e 1] }
                    pass  { set x [expr {min($INF, [dict getdef $dem [lindex $e 1] 0] + [lindex $e 2])}] }
                    exact { set x $INF }
                }
                if {$x > $d} { set d $x }
            }
            if {$d != [dict getdef $dem $n 0]} { dict set dem $n $d; set changed 1 }
        }
    }
    set wrap {}
    dict for {n d} $dem {
        if {$d < $INF && [string is integer -strict $n] && [dict get $opOf $n] in $ovf} { dict set wrap $n 1 }
    }
    return $wrap
}

# bconst: value of b when it is an int literal pushed just before, else ""
proc ::tjit::codegen::Binary {op a ta b tb d {bconst ""}} {
    variable curWrap
    set rint [expr {$ta eq "int" && $tb eq "int"}]
    if {$rint && $curWrap} {
        set dst [slot $d int]
        set U (Tcl_WideUInt)
        switch -- $op {
            add    { return "  $dst = (Tcl_WideInt)(${U}($a) + ${U}($b));
" }
            sub    { return "  $dst = (Tcl_WideInt)(${U}($a) - ${U}($b));
" }
            mult   { return "  $dst = (Tcl_WideInt)(${U}($a) * ${U}($b));
" }
            lshift { return "  _jt_b = ($b); if (_jt_b < 0) goto [label E_nshift]; $dst = _jt_b >= 64 ? 0 : (Tcl_WideInt)(${U}($a) << _jt_b);
" }
        }
    }
    if {$rint && $op in {div mod} && [set lg [Log2 $bconst]] >= 0} {
        set dst [slot $d int]
        if {$op eq "div"} { return "  $dst = $a >> $lg;\n" }
        return "  $dst = $a & [expr {$bconst - 1}]LL;\n"
    }
    set cmpop [dict getdef {lt < gt > le <= ge >= eq == neq !=} $op ""]
    if {$cmpop ne ""} {
        set dst [slot $d int]
        if {$ta eq $tb}      { return "  $dst = ($a $cmpop $b);\n" }
        if {$ta eq "int"}    { return "  $dst = (jt_cmp_id($a, $b) $cmpop 0);\n" }
        return "  $dst = (0 $cmpop jt_cmp_id($b, $a));\n"
    }
    if {$rint} {
        set dst [slot $d int]
        switch -- $op {
            add    { return "  JT_ADD($dst, $a, $b, [label E_ovf]);\n" }
            sub    { return "  JT_SUB($dst, $a, $b, [label E_ovf]);\n" }
            mult   { return "  JT_MUL($dst, $a, $b, [label E_ovf]);\n" }
            div    { return "  JT_IDIV($dst, $a, $b, [label E_div0], [label E_ovf]);\n" }
            mod    { return "  JT_IMOD($dst, $a, $b, [label E_div0]);\n" }
            expon  { return "  { int _st; Tcl_WideInt _r = jt_ipow($a, $b, &_st); if (_st == 1) goto [label E_ovf]; if (_st == 2) goto [label E_zpow]; $dst = _r; }\n" }
            bitand { return "  $dst = $a & $b;\n" }
            bitor  { return "  $dst = $a | $b;\n" }
            bitxor { return "  $dst = $a ^ $b;\n" }
            lshift { return "  JT_LSHIFT($dst, $a, $b, [label E_nshift], [label E_ovf]);\n" }
            rshift { return "  JT_RSHIFT($dst, $a, $b, [label E_nshift]);\n" }
        }
    }
    set dst [slot $d double]
    set A [coerce $a $ta double]; set B [coerce $b $tb double]
    switch -- $op {
        add   { return "  JT_DCHK($dst, $A + $B, [label E_dom]);\n" }
        sub   { return "  JT_DCHK($dst, $A - $B, [label E_dom]);\n" }
        mult  { return "  JT_DCHK($dst, $A * $B, [label E_dom]);\n" }
        div   { return "  JT_DCHK($dst, $A / $B, [label E_dom]);\n" }
        expon { return "  if ($A == 0.0 && $B < 0.0) goto [label E_zpow];\n  JT_DCHK($dst, pow($A, $B), [label E_dom]);\n" }
    }
    error "codegen: unhandled binary op $op ($ta, $tb)"
}

proc ::tjit::codegen::Mathfunc {fn argv base} {
    variable float1C; variable float2C
    lassign [lindex $argv 0] kx vx
    set tx [K $vx]
    if {$fn in {int double} && $tx in {obj char}} {
        lassign [Obj $kx $vx] pre o post
        set c "  \{ ${pre}int _ii; Tcl_WideInt _w = 0; double _d = 0.0; int _rc = jt_obj_num(interp, $o, &_ii, &_w, &_d);$post if (_rc != TCL_OK) goto [label E_out];[Drops [list $kx $vx]]"
        if {$fn eq "int"} {
            append c " if (!_ii) { if (!jt_d2w_ok(_d)) goto [label E_ovf]; _w = (Tcl_WideInt)trunc(_d); } [slot $base int] = _w; \}\n"
        } else {
            append c " [slot $base double] = _ii ? (double)_w : _d; \}\n"
        }
        return $c
    }
    set kinds [lmap av $argv {K [lindex $av 1]}]
    if {[llength [lsearch -all -inline -regexp $kinds {^(num|obj|char)$}]]
            || ($fn in {min max} && [llength [lsort -unique $kinds]] > 1)} {
        return [MathfuncNum $fn $argv $base]
    }
    set x [E $kx $vx]
    switch -- $fn {
        double { return "  [slot $base double] = [coerce $x $tx double];\n" }
        int - entier {
            set d [slot $base int]
            if {$tx eq "int"} { return "  $d = $x;\n" }
            return "  if (!jt_d2w_ok($x)) goto [label E_ovf];\n  $d = (Tcl_WideInt)trunc($x);\n"
        }
        wide {
            set d [slot $base int]
            if {$tx eq "int"} { return "  $d = $x;\n" }
            return "  $d = jt_wide_of($x);\n"
        }
        round {
            set d [slot $base int]
            if {$tx eq "int"} { return "  $d = $x;\n" }
            return "  { double _r = round($x); if (!jt_d2w_ok(_r)) goto [label E_ovf]; $d = (Tcl_WideInt)_r; }\n"
        }
        bool { return "  [slot $base int] = [coerce $x $tx bool];\n" }
        abs {
            set d [slot $base $tx]
            if {$tx eq "int"} { return "  if ($x == JT_WMIN) goto [label E_ovf];\n  $d = $x < 0 ? -$x : $x;\n" }
            return "  $d = fabs($x);\n"
        }
        min - max {
            set t $tx
            set d [slot $base $t]
            set op [expr {$fn eq "min" ? "<" : ">"}]
            set c "  { [ctype $t] _m = $x;"
            foreach av [lrange $argv 1 end] {
                lassign $av ky vy
                append c " if ([E $ky $vy] $op _m) _m = [E $ky $vy];"
            }
            return "$c $d = _m; }\n"
        }
    }
    if {[dict exists $float1C $fn]} {
        return "  JT_DCHK([slot $base double], [dict get $float1C $fn]([coerce $x $tx double]), [label E_dom]);\n"
    }
    if {[dict exists $float2C $fn]} {
        lassign [lindex $argv 1] ky vy
        return "  JT_DCHK([slot $base double], [dict get $float2C $fn]([coerce $x $tx double], [coerce [E $ky $vy] [K $vy] double]), [label E_dom]);\n"
    }
    error "codegen: math function $fn"
}

# math functions with dynamic arguments (num, or strings: Tcl's messages)
proc ::tjit::codegen::MathfuncNum {fn argv base} {
    variable float1C; variable float2C
    set E_out [label E_out]
    set c "  \{ "
    set nums {}
    set dl {}
    foreach av $argv {
        lassign $av k v
        lappend dl $k $v
        if {[dict exists $float1C $fn] || [dict exists $float2C $fn]} {
            switch -- [K $v] {
                obj - char {
                    lassign [Obj $k $v] p1 o p2
                    append c "${p1}double _x$k; int _r$k = Tcl_GetDoubleFromObj(interp, $o, &_x$k);$p2 if (_r$k != TCL_OK) goto $E_out; "
                    lappend nums _x$k
                }
                num { lassign [NumSlot $k] nt ni nd; lappend nums [AsDouble $nt $ni $nd] }
                default { lappend nums [coerce [E $k $v] [K $v] double] }
            }
            continue
        }
        switch -- [K $v] {
            obj - char {
                lassign [Obj $k $v] p1 o p2
                append c "${p1}int _ii$k; Tcl_WideInt _i$k = 0; double _d$k = 0.0; int _r$k = jt_obj_num(interp, $o, &_ii$k, &_i$k, &_d$k);$p2 if (_r$k != TCL_OK) goto $E_out; int _t$k = !_ii$k; "
                lappend nums [list _t$k _i$k _d$k]
            }
            num { lappend nums [NumSlot $k] }
            int { lappend nums [list 0 [E $k $v] 0.0] }
            double { lappend nums [list 1 0 [E $k $v]] }
        }
    }
    append c [Drops $dl]
    if {[dict exists $float1C $fn]} {
        return "$c JT_DCHK([slot $base double], [dict get $float1C $fn]([lindex $nums 0]), [label E_dom]); \}\n"
    }
    if {[dict exists $float2C $fn]} {
        return "$c JT_DCHK([slot $base double], [dict get $float2C $fn]([lindex $nums 0], [lindex $nums 1]), [label E_dom]); \}\n"
    }
    lassign [lindex $nums 0] t i d
    switch -- $fn {
        int - entier {
            append c "if ($t) { if (!jt_d2w_ok($d)) goto [label E_ovf]; [slot $base int] = (Tcl_WideInt)trunc($d); } else [slot $base int] = $i;"
        }
        wide { append c "[slot $base int] = $t ? jt_wide_of($d) : $i;" }
        round {
            append c "if ($t) { double _r = round($d); if (!jt_d2w_ok(_r)) goto [label E_ovf]; [slot $base int] = (Tcl_WideInt)_r; } else [slot $base int] = $i;"
        }
        double { append c "[slot $base double] = [AsDouble $t $i $d];" }
        bool { append c "[slot $base int] = $t ? $d != 0.0 : $i != 0;" }
        abs {
            lassign [NumSlot $base] nt ni nd
            append c "if ($t) { $nt = 1; $nd = fabs($d); } else { if ($i == JT_WMIN) goto [label E_ovf]; $nt = 0; $ni = $i < 0 ? -$i : $i; }"
        }
        min - max {
            set cmp [expr {$fn eq "min" ? "<" : ">"}]
            append c "int _mt = $t; Tcl_WideInt _mi = $i; double _md = $d;"
            foreach nv [lrange $nums 1 end] {
                lassign $nv t2 i2 d2
                append c " { int _c = jt_cmp_nn($t2, $i2, $d2, _mt, _mi, _md); if (_c != 2 && _c $cmp 0) { _mt = $t2; _mi = $i2; _md = $d2; } }"
            }
            lassign [NumSlot $base] nt ni nd
            append c " $nt = _mt; $ni = _mi; $nd = _md;"
        }
        default { error "codegen: math function $fn with dynamic arguments" }
    }
    return "$c \}\n"
}

proc ::tjit::codegen::Call {target argv base infos procs {mode ""} {refs {}}} {
    set TP [dict get $procs $target]
    set ti [dict get $TP idx]
    set ret [dict get $infos $target ret]
    set rk [vk $ret]
    set cargs [list interp]
    if {$rk ne "void"} { lappend cargs &_r }
    set pre ""; set post ""
    set k 0
    set params [dict get $TP sig params]
    if {[dict get $TP sig variadic]} {
        # pack the words for args into a list
        set fixed [expr {[llength $params] - 1}]
        set rest [lrange $argv $fixed end]
        set argv [lrange $argv 0 $fixed-1]
        set params [lrange $params 0 end-1]
        set m [llength $rest]
        set vpre "Tcl_Obj *_va; "
        if {$m} {
            append vpre "{ Tcl_Obj *_ve\[$m\]; "
            set j 0; set vfree ""
            foreach av $rest {
                lassign $av kk v
                lassign [Obj $kk $v] p1 o p2
                append vpre "${p1}_ve\[$j\] = $o; "
                append vfree $p2
                incr j
            }
            # the list holds its own references: boxed temporaries can go
            append vpre "_va = Tcl_NewListObj($m, _ve);$vfree } "
        } else {
            append vpre "_va = Tcl_NewObj(); "
        }
        append vpre "Tcl_IncrRefCount(_va); "
        set vargs $rest
    }
    foreach p $params {
        set pt [vk [dict get $p type]]
        if {$k < [llength $argv]} {
            lassign [lindex $argv $k] kk v
            switch -- $pt {
                obj {
                    lassign [Obj $kk $v] p1 o p2
                    append pre $p1; append post $p2
                    lappend cargs $o
                }
                char { lappend cargs [E $kk $v] }
                default {
                    set dt [expr {[dict get $p type] eq "bool" ? "bool" : $pt}]
                    if {[K $v] in {num obj char}} {
                        # checked at run time, as the Tcl entry would
                        set a _a$kk
                        if {[K $v] eq "num"} {
                            lassign [NumSlot $kk] nt ni nd
                            switch -- $dt {
                                int    { append pre "Tcl_WideInt $a; if (jt_num_int(interp, $nt, $ni, $nd, &$a) != TCL_OK) goto [label E_out]; " }
                                double { append pre "double $a = [AsDouble $nt $ni $nd]; " }
                                bool   { append pre "Tcl_WideInt $a = ($nt ? $nd != 0.0 : $ni != 0); " }
                            }
                        } else {
                            lassign [Obj $kk $v] p1 o p2
                            append p1 [ProfKind arg $o]
                            set get [dict get {int {Tcl_WideInt %s; int _r%s = Tcl_GetWideIntFromObj(interp, %s, &%s);}
                                               double {double %s; int _r%s = Tcl_GetDoubleFromObj(interp, %s, &%s);}
                                               bool {Tcl_WideInt %s; int _b%s, _r%s = JT_GETBOOL(interp, %s, &_b%s); %s = _b%s;}} $dt]
                            if {$dt eq "bool"} {
                                set get [format $get $a $kk $kk $o $kk $a $kk]
                            } else {
                                set get [format $get $a $kk $o $a]
                            }
                            append pre "$p1$get$p2 if (_r$kk != TCL_OK) goto [label E_out]; "
                        }
                        lappend cargs $a
                    } else {
                        lappend cargs [coerce [E $kk $v] [K $v] $dt]
                    }
                }
            }
        } else {
            lappend cargs [DefaultC $p]
        }
        incr k
    }
    if {[info exists vpre]} {
        append pre $vpre
        append post " Tcl_DecrRefCount(_va);"
        lappend cargs _va
        set argv [concat $argv $vargs]
    }
    if {$mode eq "self"} { return [TailSelf $TP $pre $post $cargs $rk $argv] }
    # variables passed by name to parameters the callee links (§48): where
    # each lives, in jt_refs for the callee to take on entry
    set setrefs ""; set refsync ""
    if {[dict size $refs]} {
        append pre "JtRef _jrf\[[llength [dict get $TP sig params]]\]; "
        dict for {k r} $refs {
            lassign $r kind v
            switch -- $kind {
                local { append pre "_jrf\[$k\].slot = &v$v; _jrf\[$k\].name = NULL; "; append refsync [RefreshVar $v] }
                link  { append pre "_jrf\[$k\].slot = JT_ISCREF(vp$v) ? JT_CREF_SLOT(vp$v) : NULL; _jrf\[$k\].name = v$v; " }
                arr   { append pre "_jrf\[$k\].slot = NULL; _jrf\[$k\].name = v$v; " }
                name  {
                    lassign [Obj {*}[lindex $argv $k]] p1 o p2
                    append pre "${p1}_jrf\[$k\].slot = NULL; _jrf\[$k\].name = $o; "; append post $p2
                }
                tmp {
                    append pre "Tcl_Obj *_jrt$k = NULL; _jrf\[$k\].slot = &_jrt$k; _jrf\[$k\].name = NULL; "
                    append post " JT_DROP(_jrt$k);"
                }
            }
        }
        set setrefs "jt_refs = _jrf; "
    }
    set c "  { int _rc;"
    if {$rk ne "void"} {
        append c " [ctype $rk] _r[expr {$rk eq "obj" ? " = NULL" : ""}];"
    }
    append c " $pre\n    if (++jt_depth > JT_MAX_DEPTH) { jt_depth--;$post jt_err_depth(interp); goto [label E_out]; }\n"
    variable inlineMode
    set fn [expr {[dict getdef $inlineMode $ti auto] eq "never" ? "JTp$ti" : "JT$ti"}]
    append c "    ${setrefs}_rc = $fn\([::join $cargs {, }]); jt_depth--;$post\n$refsync"
    variable abn; variable curPc
    if {[HasTail [dict get $infos $target] $ti $procs]} {
        # the callee ended with a tailcall: run it now, its result typed
        append c "    if (_rc == JT_TAILPEND) \{ _rc = jt_tramp(interp, 0);"
        switch -- $rk {
            void { }
            obj { append c " if (_rc == TCL_OK) \{ _r = Tcl_GetObjResult(interp); Tcl_IncrRefCount(_r); \}" }
            char { append c " if (_rc == TCL_OK) _rc = jt_get_char(interp, Tcl_GetObjResult(interp), &_r);" }
            double { append c " if (_rc == TCL_OK) _rc = Tcl_GetDoubleFromObj(interp, Tcl_GetObjResult(interp), &_r);" }
            default {
                if {$ret eq "bool"} {
                    append c " if (_rc == TCL_OK) \{ int _b; _rc = JT_GETBOOL(interp, Tcl_GetObjResult(interp), &_b); _r = _b; \}"
                } else {
                    append c " if (_rc == TCL_OK) _rc = Tcl_GetWideIntFromObj(interp, Tcl_GetObjResult(interp), &_r);"
                }
            }
        }
        append c " \}\n"
    }
    switch -- [dict getdef $abn $curPc ""] {
        catch {
            variable curCatch
            append c "    if (_rc != TCL_OK) \{ if (_rc == TCL_ERROR) goto [label E_out]; _jtcode = _rc; goto C_$curCatch; \}\n"
        }
        out { append c "    if (_rc != TCL_OK) \{ [AbnOut _rc] \}\n" }
        default { append c "    if (_rc != TCL_OK) goto [label E_out];\n" }
    }
    # drop owned argument values
    set dl {}
    foreach av $argv { lappend dl {*}$av }
    append c "   [Drops $dl]\n"
    switch -- $rk {
        void { }
        obj  { append c "    [slot $base obj] = _r;\n" }
        char { append c "    [slot $base char] = _r;\n" }
        default {
            set vt [expr {$ret eq "bool" ? "int" : $rk}]
            append c "    [slot $base $vt] = _r;\n"
        }
    }
    append c "  }\n"
    return $c
}

# ---------------------------------------------------------------- linked variables
# v<i> holds the variable's name; see runtime.h (jt_tv_*) and analyze Link.

# move the value at stack depth from to depth to
proc ::tjit::codegen::Move {from to v} {
    switch -- [K $v] {
        obj { if {[owned $v]} { return " [slot $to obj] = [slot $from obj]; [slot $from obj] = NULL;" } }
        int - double - char { return " [slot $to [K $v]] = [slot $from [K $v]];" }
    }
    return ""
}
# integer amount of incr: {pre cexpr}
proc ::tjit::codegen::Amount {k v} {
    if {[K $v] eq "num"} {
        lassign [NumSlot $k] nt ni nd
        return [list "Tcl_WideInt _amt; if (jt_num_int(interp, $nt, $ni, $nd, &_amt) != TCL_OK) goto [label E_out]; " _amt]
    }
    if {[K $v] eq "obj"} {
        return [list "[ProfKind conv [E $k $v]]Tcl_WideInt _amt; if (Tcl_GetWideIntFromObj(interp, [E $k $v], &_amt) != TCL_OK) goto [label E_out]; " _amt]
    }
    return [list "" [E $k $v]]
}

proc ::tjit::codegen::LinkC {op a pc stack P calls} {
    upvar 1 localT localT
    set n [llength $stack]; set k1 [expr {$n-1}]; set k2 [expr {$n-2}]
    set top [lindex $stack end]; set sec [lindex $stack end-1]
    set E_out [label E_out]
    if {$op in {variable upvar nsupvar}} {
        lassign [dict get $calls $pc] - v mode data refp
        # linked (again): the variable held for the previous link is let go
        set rl [expr {[dict get $localT $v] eq "link" ? "  jt_tv_unref(vp$v); vp$v = NULL;\n" : ""}]
        if {$mode eq "frame" && $refp ne ""} {
            # the parameter names a variable of a compiled caller (§48)
            lassign [Obj $k1 $top] pre o post
            return "$rl  \{ ${pre}[RefLink $v $refp $o]$post[Drops [list $k1 $top]] \}\n"
        }
        switch -- $mode {
            abs { return "$rl  JT_OSET(v$v, [lit $data]);\n" }
            rel {
                lassign [Obj $k1 $top] pre o post
                return "$rl  \{ ${pre}JT_OSET(v$v, jt_tv_rel([cstr $data], $o));$post[Drops [list $k1 $top]] \}\n"
            }
            global - frame - zero {
                lassign [Obj $k1 $top] pre o post
                set e [dict get [list global "jt_tv_abs($o)" frame $o zero "jt_tv_zero(interp, $o)"] $mode]
                if {$mode eq "zero"} {
                    return "$rl  \{ ${pre}Tcl_Obj *_z = $e;$post if (!_z) goto [label E_out]; JT_OSET(v$v, _z);[Drops [list $k1 $top]] \}\n"
                }
                return "$rl  { ${pre}JT_OSET(v$v, $e);$post[Drops [list $k1 $top]] }\n"
            }
            ns {
                lassign [Obj $k1 $top] pre o post
                lassign [Obj $k2 $sec] pre2 o2 post2
                return "$rl  { $pre${pre2}JT_OSET(v$v, jt_tv_ns([cstr [dict get $P ns]], $o2, $o));$post$post2[Drops [list $k1 $top]] }\n"
            }
        }
    }
    lassign [dict get $::tjit::analyze::access $op] kind stk key val
    lassign [::tjit::analyze::AccessShape $op] m rk
    variable narrs
    if {!$stk && [dict exists $narrs [::tjit::analyze::LinkVarOf $op $a]]} {
        return [NArrC $op $a $stack $P]
    }
    if {$stk} {
        set qn [lindex [dict get $calls $pc] 1]
        set N [lit $qn]
        set L [cstr [::tjit::analyze::A [lindex $stack $n-$m] text]]
    } else {
        set v [::tjit::analyze::LinkVarOf $op $a]
        set N v$v
        set L [cstr [::tjit::analyze::VarName $P $v]]
    }
    # operand positions: [name] [key] [value]; the result goes to r
    set r [expr {$n - $m}]
    set p $r
    if {$stk} { incr p }
    set ko NULL; set pre ""; set post ""
    if {$key} {
        set pk $p; incr p
        lassign [Obj $pk [lindex $stack $pk]] p1 ko p2
        append pre $p1; append post $p2
    }
    set pv $p
    set vv [lindex $stack $pv]
    set dl {}
    for {set k $r} {$k < $n} {incr k} {
        if {$kind eq "set" && $k == $pv} continue
        lappend dl $k [lindex $stack $k]
    }
    set imm [expr {$kind eq "incrImm" ? [clit int [lindex $a end]] : ""}]
    # a scalar of a link: through the variable held (jt_tv_pget)
    set ptr [expr {!$stk && !$key && [dict get $localT $v] eq "link"}]
    # an element of a link's array: the array held, the element looked up
    # in it (jt_tv_eget)
    set eptr [expr {!$stk && $key && [dict get $localT $v] eq "link"}]
    set c "  \{ "
    variable unlinked
    if {!$stk && [dict exists $unlinked $pc]} {
        # linked on some paths only: unlinked, an unset local (analysis)
        set u [switch -- $kind {
            get { format {jt_err_novar(interp, %s, 0); goto %s;} $L $E_out }
            unset {
                expr {[lindex $a 0] & 1 ? "jt_err_novar(interp, $L, 1); goto $E_out;" : "[Drops $dl]"}
            }
            exists - arrexists { format {%s = 0;%s} [slot $r int] [Drops $dl] }
            default { format {jt_err_unlinked(interp, %s); goto %s;} $L $E_out }
        }]
        set c "  if (!$N) \{ $u \} else \{ "
    }
    set crefClose ""
    if {!$stk && [dict get $localT $v] eq "link" && ($key || $kind in {arrexists arrmake})} {
        # a variable passed by a compiled caller is a scalar there (§48)
        if {$kind in {exists arrexists}} {
            append c "if (JT_ISCREF(vp$v)) \{ [slot $r int] = 0;[Drops $dl] \} else \{ "
            set crefClose " \}"
        } else {
            append c "if (JT_ISCREF(vp$v)) \{ jt_err_crefarr(interp, $L); goto $E_out; \} "
        }
    }
    switch -- $kind {
        get {
            set call [expr {$ptr ? "jt_tv_pget(interp, &vp$v, $N, $L)"
                          : $eptr ? "jt_tv_eget(interp, &vp$v, $N, $ko, $L)" : "jt_tv_get(interp, $N, $ko, $L)"}]
            append c "${pre}Tcl_Obj *_r = $call;$post if (!_r) goto $E_out;[Drops $dl] [slot $r obj] = _r;"
        }
        set {
            lassign [Obj $pv $vv] p1 o p2
            set call [expr {$ptr ? "jt_tv_pset(interp, &vp$v, $N, $o, 0, $L)"
                          : $eptr ? "jt_tv_eset(interp, &vp$v, $N, $ko, $o, 0, $L)" : "jt_tv_set(interp, $N, $ko, $o, 0, $L)"}]
            append c "$pre${p1}if (!$call) {$post$p2 goto $E_out; }$post$p2[Drops $dl][Move $pv $r $vv]"
        }
        incrImm - incr {
            if {$kind eq "incr"} { lassign [Amount $pv $vv] p1 amt } else { set p1 ""; set amt $imm }
            set call [expr {$ptr ? "jt_tv_pincr(interp, &vp$v, $N, $amt, &_w, $L)" : "jt_tv_incr(interp, $N, $ko, $amt, &_w, $L)"}]
            append c "$pre${p1}Tcl_WideInt _w; int _rc = $call;$post if (_rc != TCL_OK) goto $E_out;[Drops $dl] [slot $r int] = _w;"
        }
        append - lappend - lappendList {
            lassign [Obj $pv $vv] p1 o p2
            set call [switch -- $kind {
                append {
                    expr {$ptr ? "jt_tv_pset(interp, &vp$v, $N, $o, TCL_APPEND_VALUE, $L)"
                          : $eptr ? "jt_tv_eset(interp, &vp$v, $N, $ko, $o, TCL_APPEND_VALUE, $L)"
                               : "jt_tv_set(interp, $N, $ko, $o, TCL_APPEND_VALUE, $L)"}
                }
                lappend {
                    expr {$ptr ? "jt_tv_pset(interp, &vp$v, $N, $o, TCL_APPEND_VALUE | TCL_LIST_ELEMENT, $L)"
                          : $eptr ? "jt_tv_eset(interp, &vp$v, $N, $ko, $o, TCL_APPEND_VALUE | TCL_LIST_ELEMENT, $L)"
                               : "jt_tv_set(interp, $N, $ko, $o, TCL_APPEND_VALUE | TCL_LIST_ELEMENT, $L)"}
                }
                lappendList {
                    expr {$ptr ? "jt_tv_plappendlist(interp, &vp$v, $N, $o, $L)"
                               : [format {jt_tv_lappendlist(interp, %s, %s, %s, %s)} $N $ko $o $L]}
                }
            }]
            append c "$pre${p1}Tcl_Obj *_r = $call;$post$p2 if (!_r) goto $E_out; Tcl_IncrRefCount(_r);[Drops $dl] [slot $r obj] = _r;"
        }
        exists {
            set call [expr {$ptr ? "jt_tv_pexists(interp, &vp$v, $N)" : "jt_tv_exists(interp, $N, $ko)"}]
            append c "${pre}Tcl_WideInt _e = $call;$post[Drops $dl] [slot $r int] = _e;"
        }
        unset {
            set call [expr {$ptr ? "jt_tv_punset(interp, &vp$v, $N, [expr {[lindex $a 0] & 1}], $L)"
                                 : "jt_tv_unset(interp, $N, $ko, [expr {[lindex $a 0] & 1}], $L)"}]
            append c "${pre}int _rc = $call;$post if (_rc != TCL_OK) goto $E_out;[Drops $dl]"
        }
        arrexists { append c "[slot $r int] = jt_tv_arrexists(interp, $N);" }
        arrmake { append c "if (jt_tv_arrmake(interp, $N, $L) != TCL_OK) goto $E_out;" }
    }
    append c "$crefClose \}\n"
    append c [RefreshAll]
    return $c
}

# a linked local v named to a Tcl command: {pre expr post}, its name, or if
# it holds a compiled caller's slot (§48) a Tcl variable with the value
# during the call (the post-call code copies it back)
proc ::tjit::codegen::RefSpill {v} {
    variable curLocalT
    if {[dict get $curLocalT $v] ne "link"} { return [list "" v$v ""] }
    list "Tcl_Obj *_sp$v = NULL; " "(JT_ISCREF(vp$v) ? (_sp$v = jt_cref_spill(interp, vp$v)) : v$v)" \
        " if (_sp$v) jt_cref_unspill(interp, vp$v, _sp$v);"
}

# link local v to what a compiled caller passed for reference parameter p
# (_jtrf, JtRef): its slot, or a Tcl variable's name; called from Tcl
# (_jtrf NULL), the name o in the caller's frame, as upvar
proc ::tjit::codegen::RefLink {v p o} {
    return "if (_jtrf && _jtrf\[$p\].slot) \{ JT_OSET(v$v, $o); vp$v = JT_CREF(_jtrf\[$p\].slot); \} else JT_OSET(v$v, _jtrf ? _jtrf\[$p\].name : $o);"
}

# Local arrays kept in a hash table of the call (§49) instead of a private
# Tcl array: those never named to anything (a Tcl command, a procedure
# linking it), never used whole as a scalar, and whose array subcommands
# are size, exists, names, get, set and unset.  -> dict v -> 1
proc ::tjit::codegen::NativeArrays {P localT calls mirrors} {
    set r {}
    dict for {v t} $localT { if {$t eq "larray"} { dict set r $v 1 } }
    if {![dict size $r]} { return $r }
    dict for {pc mi} $mirrors {
        foreach v [dict getdef $mi links {}] { dict unset r $v }
    }
    dict for {pc res} $calls {
        switch -- [lindex $res 0] {
            call {
                dict for {k ref} [lindex $res 2] {
                    if {[lindex $ref 0] eq "arr"} { dict unset r [lindex $ref 1] }
                }
            }
            builtin {
                if {[string match ::tcl::array::* [lindex $res 1]]} {
                    set sub [namespace tail [lindex $res 1]]
                    foreach v [dict values [lindex $res 4]] {
                        if {$sub ni {size exists names get set unset}} { dict unset r $v }
                    }
                }
            }
        }
    }
    # the whole array as a scalar (set a 1, $a): a Tcl variable decides
    foreach {pc op a} [dict get $P bc ins] {
        if {![dict exists $::tjit::analyze::access $op]} continue
        lassign [dict get $::tjit::analyze::access $op] kind stk key
        if {$stk || $key} continue
        set v [::tjit::analyze::LinkVarOf $op $a]
        if {$v ne "" && $kind in {get set incrImm incr append lappend lappendList}} { dict unset r $v }
    }
    return $r
}
# an operation on a native local array (LinkC)
proc ::tjit::codegen::NArrC {op a stack P} {
    lassign [dict get $::tjit::analyze::access $op] kind stk key val
    lassign [::tjit::analyze::AccessShape $op] m rk
    set v [::tjit::analyze::LinkVarOf $op $a]
    set E_out [label E_out]
    set n [llength $stack]
    set L [cstr [::tjit::analyze::VarName $P $v]]
    set r [expr {$n - $m}]
    set p $r
    set pre ""; set post ""; set ko NULL; set ik ""
    if {$key} {
        set kv [lindex $stack $p]
        if {[K $kv] eq "int" && ![HasA $kv text]} {
            # an integer key: looked up without an object
            set ik [E $p $kv]
        } else {
            lassign [Obj $p $kv] p1 ko p2
            append pre $p1; append post $p2
        }
        incr p
    }
    set fn [expr {$ik ne "" ? "i" : ""}]
    set kx [expr {$ik ne "" ? $ik : $ko}]
    set pv $p
    set vv [lindex $stack $pv]
    set dl {}
    for {set k $r} {$k < $n} {incr k} {
        if {$kind eq "set" && $k == $pv} continue
        lappend dl $k [lindex $stack $k]
    }
    set c "  \{ "
    switch -- $kind {
        get {
            append c "${pre}Tcl_Obj *_r = jt_na_get$fn\(interp, na$v, $kx, $L);$post if (!_r) goto $E_out;[Drops $dl] [slot $r obj] = _r;"
        }
        set {
            lassign [Obj $pv $vv] p1 o p2
            append c "$pre${p1}if (!jt_na_set$fn\(interp, &na$v, $kx, $o, 0, $L)) \{$post$p2 goto $E_out; \}$post$p2[Drops $dl][Move $pv $r $vv]"
        }
        incrImm - incr {
            if {$kind eq "incr"} { lassign [Amount $pv $vv] p1 amt } else { set p1 ""; set amt [clit int [lindex $a end]] }
            append c "$pre${p1}Tcl_WideInt _w; int _rc = jt_na_incr$fn\(interp, &na$v, $kx, $amt, &_w, $L);$post if (_rc != TCL_OK) goto $E_out;[Drops $dl] [slot $r int] = _w;"
        }
        append - lappend {
            lassign [Obj $pv $vv] p1 o p2
            set fl [expr {$kind eq "append" ? "TCL_APPEND_VALUE" : "TCL_APPEND_VALUE | TCL_LIST_ELEMENT"}]
            append c "$pre${p1}Tcl_Obj *_r = jt_na_set$fn\(interp, &na$v, $kx, $o, $fl, $L);$post$p2 if (!_r) goto $E_out; Tcl_IncrRefCount(_r);[Drops $dl] [slot $r obj] = _r;"
        }
        lappendList {
            if {$ik ne ""} { lassign [Obj [expr {$pv - 1}] [lindex $stack $pv-1]] p0 ko p00; append pre $p0; append post $p00 }
            lassign [Obj $pv $vv] p1 o p2
            append c "$pre${p1}Tcl_Obj *_r = jt_na_lappendlist(interp, &na$v, $ko, $o, $L);$post$p2 if (!_r) goto $E_out; Tcl_IncrRefCount(_r);[Drops $dl] [slot $r obj] = _r;"
        }
        exists {
            set call [expr {$key ? "jt_na_exists$fn\(na$v, $kx)" : "jt_na_exists(na$v, NULL)"}]
            append c "${pre}Tcl_WideInt _e = $call;$post[Drops $dl] [slot $r int] = _e;"
        }
        unset {
            if {$key && $ik ne ""} { lassign [Obj [expr {$pv - 1}] [lindex $stack $pv-1]] p0 ko p00; append pre $p0; append post $p00 }
            append c "${pre}int _rc = jt_na_unset(interp, &na$v, [expr {$key ? $ko : "NULL"}], [expr {[lindex $a 0] & 1}], $L);$post if (_rc != TCL_OK) goto $E_out;[Drops $dl]"
        }
        arrexists { append c "[slot $r int] = na$v != NULL;" }
        arrmake { append c "jt_na_make(&na$v);" }
    }
    append c " \}\n"
    return $c
}
# array SUB name ?arg ...? on a native local array v (a builtin call)
proc ::tjit::codegen::NArrCmdC {res base argv extra v} {
    set sub [namespace tail [lindex $res 1]]
    set args [lrange $argv 1 end]
    set pre ""; set post ""; set ov {}
    foreach av $args {
        lassign [Obj {*}$av] p1 o p2
        append pre $p1; append post $p2
        lappend ov $o
    }
    set nargs [llength $ov]
    set c "  \{ Tcl_Obj *_av\[[expr {max($nargs, 1)}]\]; Tcl_Obj *_r; $pre"
    set j 0
    foreach o $ov { append c "_av\[$j\] = $o; "; incr j }
    append c "_r = jt_na_cmd(interp, &na$v, [cstr $sub], $nargs, _av);$post"
    set dl $extra
    foreach av $argv { lappend dl {*}$av }
    append c "[Drops $dl] if (!_r) goto [label E_out]; Tcl_IncrRefCount(_r); [slot $base obj] = _r; \}\n"
    return $c
}

# variable access by a computed name: the Tcl command (set, incr, append,
# lappend, info exists, unset) with every local mirrored into its frame
proc ::tjit::codegen::StkCmdC {op a pc stack P calls mirrors} {
    lassign [dict get $calls $pc] - kind x
    lassign [::tjit::analyze::AccessShape $op] m
    set n [llength $stack]
    set r [expr {$n - $m}]
    set name [list $r [lindex $stack $r]]
    set value [list [expr {$r + 1}] [lindex $stack $r+1]]
    proc LitArg {t} { list "" [list obj [dict create text $t]] }
    switch -- $kind {
        get     { set cmd ::set;     set argv [list $name] }
        set     { set cmd ::set;     set argv [list $name $value] }
        incrImm { set cmd ::incr;    set argv [list $name [LitArg $x]] }
        incr    { set cmd ::incr;    set argv [list $name $value] }
        append  { set cmd ::append;  set argv [list $name $value] }
        lappend { set cmd ::lappend; set argv [list $name $value] }
        exists  { set cmd ::info;    set argv [list [LitArg exists] $name] }
        unset   { set cmd ::unset;   set argv [expr {$x ? [list $name] : [list [LitArg -nocomplain] $name]}] }
    }
    set c [Escape [list escape $cmd] $r "" $argv [dict get $P ns] {} [dict getdef $mirrors $pc {}] $P]
    if {$kind eq "unset"} { append c "  JT_DROP([slot $r obj]);\n" }
    append c [RefreshAll]
    return $c
}

# upvar ?level? other my ... called as a command (no literal level)
proc ::tjit::codegen::UpvarStk {res base stack} {
    lassign $res - mode pairs refps
    set c ""
    foreach {off v} $pairs {
        set k [expr {$base + $off}]
        lassign [Obj $k [lindex $stack $k]] pre o post
        append c "  jt_tv_unref(vp$v); vp$v = NULL;\n"
        if {[dict exists $refps $off]} {
            append c "  \{ ${pre}[RefLink $v [dict get $refps $off] $o]$post \}\n"
            continue
        }
        if {$mode eq "zero"} {
            append c "  \{ ${pre}Tcl_Obj *_z = jt_tv_zero(interp, $o);$post if (!_z) goto [label E_out]; JT_OSET(v$v, _z); \}\n"
            continue
        }
        set e [expr {$mode eq "global" ? "jt_tv_abs($o)" : $o}]
        append c "  { ${pre}JT_OSET(v$v, $e);$post }\n"
    }
    set dl {}
    for {set k $base} {$k < [llength $stack]} {incr k} { lappend dl $k [lindex $stack $k] }
    append c "  [string trim [Drops $dl]]\n"
    return $c
}

# Call out to Tcl.  kinds:
#   escape   command named by a stack word (cmdkv = {k v}) or, from
#            invokeReplace, by name (cmdkv = "")
#   xcall    tjit::proc of another module, result converted to its type
#   builtin  runtime helper / Tcl command for an opcode without C code
# escape and xcall run through {::apply {args {{*}$args} NS}} (see runtime.h);
# builtins are called directly.  extra: more stack positions to drop.
proc ::tjit::codegen::Escape {res base cmdkv argv ns {extra {}} {mirror {}} {P {}}} {
    lassign $res kind name rt
    set pre ""; set post ""
    set ov {}
    set fast 0
    set locals [dict getdef $mirror locals {}]
    set links [dict getdef $mirror links {}]
    set mirrored [expr {[llength $locals] || [llength $links] || [dict getdef $mirror all 0]}]
    set dyn [dict getdef $mirror all 0]
    if {$kind eq "escape" && [lindex $res 3] ne "" && !$mirrored && $cmdkv ne ""} {
        # a command that uses only its arguments' values (analysis
        # Frameless): by its full name, directly, with no frame; the word
        # that named it is dropped with the others
        set kind builtin
        set name [lindex $res 3]
        lappend extra {*}$cmdkv
        set cmdkv ""
    }
    if {$mirrored && $dyn} {
        # names computed at run time: also the variables earlier such calls
        # created (not locals of the proc), kept in _jtdyn between calls.
        # The lambda's own variables are __jt_*: its `args` is moved out of
        # the way at once, a local of the proc may be called args.
        set lambda {{__jt_in __jt_out __jt_ln __jt_dyn args} {
            set __jt_cmd $args; unset args
            foreach {__jt_n __jt_t} $__jt_ln {
                upvar [expr {[string match ::* $__jt_t] ? "#0" : 1}] $__jt_t $__jt_n
            }
            foreach {__jt_n __jt_v} $__jt_dyn { set $__jt_n $__jt_v }
            foreach {__jt_n __jt_v} $__jt_in { set $__jt_n $__jt_v }
            set __jt_c [catch {{*}$__jt_cmd} __jt_r __jt_x]
            set __jt_o {}
            foreach __jt_n $__jt_out {
                if {[info exists $__jt_n]} { lappend __jt_o 1 [set $__jt_n] } else { lappend __jt_o 0 {} }
            }
            set __jt_d {}
            foreach __jt_n [info vars] {
                if {[string match __jt_* $__jt_n] || $__jt_n in $__jt_out
                    || $__jt_n in [dict keys $__jt_ln] || [array exists $__jt_n]} continue
                lappend __jt_d $__jt_n [set $__jt_n]
            }
            if {!$__jt_c} { return [list $__jt_r $__jt_o $__jt_d] }
            # error (or break, return...): the variables still come back
            set ::tjit::rt::mirrorOut [list $__jt_o $__jt_d]
            dict incr __jt_x -level
            return -options $__jt_x $__jt_r
        }}
        lappend lambda $ns
        set names [lmap v $locals {::tjit::analyze::VarName $P $v}]
        append pre "Tcl_Obj *_mi = Tcl_NewListObj(0, NULL), *_ml = Tcl_NewListObj(0, NULL); Tcl_IncrRefCount(_mi); Tcl_IncrRefCount(_ml); "
        foreach v $locals nm $names {
            append pre "if (v$v) { Tcl_ListObjAppendElement(NULL, _mi, [lit $nm]); Tcl_ListObjAppendElement(NULL, _mi, v$v); } "
        }
        # a link not linked on this path (analysis unlinked) is left out
        foreach v $links {
            lassign [RefSpill $v] sp e sq
            append pre "${sp}if (v$v) \{ Tcl_ListObjAppendElement(NULL, _ml, [lit [::tjit::analyze::VarName $P $v]]); Tcl_ListObjAppendElement(NULL, _ml, $e); \} "
            append post $sq
        }
        append pre "if (!_jtdyn) { _jtdyn = Tcl_NewObj(); Tcl_IncrRefCount(_jtdyn); } "
        append post " Tcl_DecrRefCount(_mi); Tcl_DecrRefCount(_ml);"
        lappend ov [lit ::apply] [lit $lambda] _mi [lit $names] _ml _jtdyn
    } elseif {$mirrored} {
        # the named variables live in the frame of a lambda of the proc's
        # namespace during the call (jt_call_ns): links are upvar'd (#0 for
        # absolute names, 1 = the tjit::proc's caller otherwise), locals are
        # set from their values and read back
        set fast 1
        set lam [lit [list __jt_p {::tjit::rt::here $__jt_p} $ns]]
        set nl [llength $locals]; set nk [llength $links]
        append pre "Tcl_Obj *_in\[[expr {2*$nl+1}]\], *_ln\[[expr {2*$nk+1}]\], *_out\[[expr {$nl+1}]\]; "
        set j 0
        foreach v $locals {
            # moved in (the frame variable holds the only reference, the
            # command can change the value in place) -- unless the value is
            # also an operand of the call, which must outlive the variable
            set operand 0
            foreach av $argv { if {[::tjit::analyze::A [lindex $av 1] src] eq $v} { set operand 1 } }
            set move [expr {$operand ? "if (v$v) Tcl_IncrRefCount(v$v);" : "v$v = NULL;"}]
            append pre "_in\[[expr {2*$j}]\] = [lit [::tjit::analyze::VarName $P $v]]; _in\[[expr {2*$j+1}]\] = v$v; $move "
            incr j
        }
        # links: those linked on this path (analysis unlinked), counted in _nk
        append pre "Tcl_Size _nk = 0; "
        foreach v $links {
            lassign [RefSpill $v] sp e sq
            append pre "${sp}if (v$v) \{ _ln\[2*_nk\] = [lit [::tjit::analyze::VarName $P $v]]; _ln\[2*_nk+1\] = $e; _nk++; \} "
            append post $sq
        }
        set nk _nk
    } elseif {$kind ni {builtin tail}} {
        # resolved in the proc's namespace, from a frame of its own (as in
        # a proc body; the tjit::proc itself pushes no frame)
        set fast 1
        set nl 0; set nk 0
        set lam [lit [list __jt_p {::tjit::rt::here $__jt_p} $ns]]
        append pre "Tcl_Obj **_in = NULL, **_ln = NULL, **_out = NULL; "
    }
    set expand [lrepeat [llength $ov] 0]     ;# {*}: words whose elements are the words
    if {$cmdkv eq "" && $name ne ""} {
        lappend ov [lit $name]; lappend expand 0
    } elseif {$cmdkv ne ""} {
        lassign [Obj {*}$cmdkv] p1 cmd p2
        append pre $p1; append post $p2
        lappend ov $cmd; lappend expand [::tjit::analyze::HasA [lindex $cmdkv 1] expand]
    }
    set subst [lindex $res 4]
    set j 0
    foreach av $argv {
        lassign $av kk v
        lappend expand [::tjit::analyze::HasA $v expand]
        if {[dict exists $subst $j]} {
            # a linked local named as an argument: pass the link's name
            lassign [RefSpill [dict get $subst $j]] sp e sq
            append pre $sp; append post $sq
            lappend ov $e
        } else {
            lassign [Obj $kk $v] p1 o p2
            append pre $p1; append post $p2
            # a borrowed value (a literal, or the value of a variable) gets a
            # reference for the call, as on Tcl's stack: with only the
            # variable's or the literal table's, the command would see it
            # unshared and change it in place (dict replace {} ..., linsert $l)
            if {[K $v] in {obj int double} && ([HasA $v src] || [HasA $v text])} {
                append pre "Tcl_IncrRefCount($o); "; append post " Tcl_DecrRefCount($o);"
            }
            lappend ov $o
        }
        incr j
    }
    set n [llength $ov]
    if {1 in $expand} {
        # {*}: the words are built at run time in a list
        set c "  \{ Tcl_Obj *_xl = Tcl_NewListObj(0, NULL), **_xv, *_r = NULL; Tcl_Size _xn; int _rc;\n    Tcl_IncrRefCount(_xl); $pre\n"
        foreach o $ov x $expand {
            if {$x} {
                append c "    if (Tcl_ListObjAppendList(interp, _xl, $o) != TCL_OK) \{$post Tcl_DecrRefCount(_xl); goto [label E_out]; \}\n"
            } else {
                append c "    Tcl_ListObjAppendElement(NULL, _xl, $o);\n"
            }
        }
        append c "    Tcl_ListObjGetElements(NULL, _xl, &_xn, &_xv);\n"
        if {$fast} {
            append c "    _rc = jt_call_ns(interp, $lam, $nl, _in, $nk, _ln, _xn, _xv, &_r, _out);$post Tcl_DecrRefCount(_xl);\n"
        } else {
            if {$kind eq "tail"} {
                append c "    _rc = jt_tailcall(interp, [lit $ns], &jt_tail_cmd, _xn, _xv);$post Tcl_DecrRefCount(_xl);\n"
            } else {
                append c "    _rc = jt_escape(interp, _xn, _xv, &_r);$post Tcl_DecrRefCount(_xl);\n"
            }
        }
    } else {
    set set ""
    set j 0
    foreach o $ov { append set " _ov\[$j\] = $o;"; incr j }
    # boxing (pre) declares the temporaries the vector refers to
    set c "  \{ Tcl_Obj *_ov\[$n\]; Tcl_Obj *_r = NULL; int _rc;\n    $pre\n   $set\n"
    if {$fast} {
        append c "    _rc = jt_call_ns(interp, $lam, $nl, _in, $nk, _ln, $n, _ov, &_r, _out);$post\n"
    } else {
        append c "    _rc = jt_escape(interp, $n, _ov, &_r);$post\n"
    }
    }
    if {$fast && $mirrored} {
        # the values come back (moved in, possibly changed), error or not
        set j 0
        foreach v $locals {
            append c "    JT_DROP(v$v); v$v = _out\[$j\];\n"
            append c [RefreshVar $v]
            incr j
        }
    }
    if {$kind eq "tail"} {
        # called from Tcl: the command runs after this one returns (§37)
        label X_out
        append c "    if (_rc == JT_TAILPEND) \{ _jtx = _rc; goto X_out; \}\n"
    }
    if {$mirrored && !$fast} {
        # the call failed: the variables as the lambda left them
        append c "    if (_rc != TCL_OK) \{ Tcl_Obj *_mo = jt_mirror_out(interp);\n"
        append c "      if (_mo) \{ Tcl_Size _mn, _on; Tcl_Obj **_me, **_oe;\n"
        append c "        if (Tcl_ListObjGetElements(NULL, _mo, &_mn, &_me) == TCL_OK && _mn == 2\n"
        append c "            && Tcl_ListObjGetElements(NULL, _me\[0\], &_on, &_oe) == TCL_OK && _on == [expr {2 * [llength $locals]}]) \{\n"
        set j 0
        foreach v $locals {
            append c "        if (Tcl_GetStringFromObj(_oe\[[expr {2*$j}]\], NULL)\[0\] == '1') JT_OSET(v$v, _oe\[[expr {2*$j+1}]\]); else JT_DROP(v$v);\n"
            append c [RefreshVar $v]
            incr j
        }
        if {$dyn} { append c "        JT_OSET(_jtdyn, _me\[1\]);\n" }
        append c "        \}\n        Tcl_DecrRefCount(_mo); \}\n    \}\n"
    }
    append c "    if (_rc != TCL_OK) goto [label E_out];\n"
    if {$fast && $mirrored} {
    } elseif {$mirrored} {
        # {result {set? value ...}}: write the locals back
        append c "    \{ Tcl_Size _mn, _on; Tcl_Obj **_me, **_oe, *_mr;\n"
        append c "      if (Tcl_ListObjGetElements(interp, _r, &_mn, &_me) != TCL_OK || _mn != [expr {$dyn ? 3 : 2}]\n"
        append c "          || Tcl_ListObjGetElements(interp, _me\[1\], &_on, &_oe) != TCL_OK || _on != [expr {2 * [llength $locals]}]) \{ Tcl_DecrRefCount(_r); goto [label E_out]; \}\n"
        set j 0
        foreach v $locals {
            append c "      if (Tcl_GetStringFromObj(_oe\[[expr {2*$j}]\], NULL)\[0\] == '1') JT_OSET(v$v, _oe\[[expr {2*$j+1}]\]); else JT_DROP(v$v);\n"
            append c [RefreshVar $v]
            incr j
        }
        if {$dyn} { append c "      JT_OSET(_jtdyn, _me\[2\]);\n" }
        append c "      _mr = _me\[0\]; Tcl_IncrRefCount(_mr); Tcl_DecrRefCount(_r); _r = _mr; \}\n"
    }
    set dl $cmdkv
    foreach av $argv { lappend dl {*}$av }
    lappend dl {*}$extra
    append c "   [Drops $dl]\n"
    # result: an object, or converted to the declared type
    switch -- $kind {
        xcall { set rt [dict get $::tjit::registry $name sig ret] }
        escape { set rt obj }
    }
    switch -- $rt {
        int - bool {
            append c "    { Tcl_WideInt _w; _rc = Tcl_GetWideIntFromObj(interp, _r, &_w); Tcl_DecrRefCount(_r); if (_rc != TCL_OK) goto [label E_out]; [slot $base int] = _w; }\n"
        }
        double {
            append c "    { double _d; _rc = Tcl_GetDoubleFromObj(interp, _r, &_d); Tcl_DecrRefCount(_r); if (_rc != TCL_OK) goto [label E_out]; [slot $base double] = _d; }\n"
        }
        char {
            append c "    { Tcl_WideInt _w; _rc = jt_get_char(interp, _r, &_w); Tcl_DecrRefCount(_r); if (_rc != TCL_OK) goto [label E_out]; [slot $base char] = _w; }\n"
        }
        default { append c "    [slot $base obj] = _r;\n" }
    }
    append c "  \}\n"
    return $c
}

# regexp/regsub in value form (analysis VForm): `regexp -inline ...` or
# `regsub ...` without the variable names, then the locals set from the
# result.  regexp: element k of the match list to the k-th name ("" or
# {-1 -1} past the subexpressions), nothing on no match; the result is 1/0.
# regsub: the string to its variable (the count is discarded).
proc ::tjit::codegen::VFormC {res base cmdkv argv ns P} {
    set vf [lindex $res 2]
    if {[dict get $vf cmd] eq "binscan"} { return [BinScanC $vf $base $cmdkv $argv] }
    set first [dict get $vf first]
    set keep [lrange $argv 0 $first-1]
    set names [lrange $argv $first end]
    set extra {}
    foreach av $names { lappend extra {*}$av }
    set regexp [expr {[dict get $vf cmd] eq "regexp"}]
    if {$regexp} { set keep [linsert $keep 0 [list -1 [::tjit::analyze::V obj text -inline]]] }
    # the builtin itself, called without a frame: the value forms use no
    # variables and resolve no names
    lappend extra {*}$cmdkv
    set c [Escape [list builtin ::[dict get $vf cmd] obj] $base "" $keep $ns $extra {} $P]
    set r [slot $base obj]; set i [slot $base int]
    if {$regexp} {
        set none [lit [expr {[dict get $vf indices] ? "-1 -1" : ""}]]
        append c "  \{ Tcl_Size _n; Tcl_Obj **_e; Tcl_ListObjGetElements(NULL, $r, &_n, &_e);
"
        append c "    if (_n > 0) \{"
        set k 0
        foreach v [dict get $vf vars] {
            if {$v >= 0} {
                append c " JT_OSET(v$v, $k < _n ? _e\[$k\] : $none);[string trim [RefreshVar $v]]"
            } else {
                set ds [DynSet [lindex $names $k] "$k < _n ? _e\[$k\] : $none"]
                if {$ds ne ""} { append c " $ds" }
            }
            incr k
        }
        append c " \}
    $i = _n > 0; JT_DROP($r); \}
"
    } else {
        set v [lindex [dict get $vf vars] 0]
        if {$v >= 0} { append c "  JT_OSET(v$v, $r);[string trim [RefreshVar $v]]
" } elseif {[set ds [DynSet [lindex $names 0] $r]] ne ""} { append c "  $ds\n" }
        append c "  JT_DROP($r); $i = 0;
"
    }
    return $c
}

# a value form setting a variable that is no local of the proc (the stack
# entry {k v} of its literal name): kept in _jtdyn if the proc names
# variables at run time (Escape: the next such call sees it), else let go
proc ::tjit::codegen::DynSet {av val} {
    variable dynProc
    if {!$dynProc} { return "" }
    return "jt_dyn_set(&_jtdyn, [lit [::tjit::analyze::A [lindex $av 1] text]], $val); "
}

# binary scan with a format known at compile time (analysis BinTyped): the
# fields read in C from the byte array, straight into the locals, in order
# (Tcl sets each variable as its field is scanned, and stops at the first
# field the data is too short for); the result is the count
proc ::tjit::codegen::BinScanTyped {vf base cmdkv argv} {
    variable curLocalT; set localT $curLocalT
    variable bsOperands
    # stack depth -> value of the operands strcat left for this scan
    variable bsPos [dict getdef $bsOperands [lindex $argv [dict get $vf first]-1 0] {}]
    set bt [dict get $vf typed]
    set first [dict get $vf first]
    set vars [dict get $vf vars]
    set done [label BS$base[incr ::tjit::codegen::bsSeq]]
    lassign [Obj {*}[lindex $argv $first-2]] p1 d q1
    set c "  \{ Tcl_Size _bl = 0, _bp = 0; Tcl_WideInt _bn = 0; int _rc = TCL_OK; const unsigned char *_bq;\n"
    append c "    ${p1}const unsigned char *_bb = Tcl_GetBytesFromObj(interp, $d, &_bl);$q1\n"
    append c "    if (!_bb) \{ _rc = TCL_ERROR; goto $done; \}\n"
    set little [expr {$::tcl_platform(byteOrder) eq "littleEndian"}]
    set k 0
    foreach f [dict get $bt fields] {
        lassign $f cmd uns count
        switch -- $cmd {
            @ {
                if {[llength $count] == 2} {
                    set v [lindex $count 1]
                    # the format word's operands, left on the stack by strcat
                    set fk [lindex $argv $first-1 0]
                    set pk [expr {$fk + [dict get $bt piece]}]
                    if {[dict get $localT $v] eq "int"} {
                        append c "    if (v$v < 0) \{ jt_err_bscount(interp); _rc = TCL_ERROR; goto $done; \}\n"
                        append c "    _bp = v$v > _bl ? _bl : (Tcl_Size)v$v;\n"
                    } else {
                        # a string: the count Tcl would read after @ (decimal)
                        variable bsPos
                        lassign [Obj $pk [dict get $bsPos $pk]] p3 o3 q3
                        append c "    \{ Tcl_WideInt _bw; ${p3}_rc = jt_bs_count(interp, $o3, &_bw);$q3 if (_rc != TCL_OK) goto $done;\n"
                        append c "      _bp = _bw > _bl ? _bl : (Tcl_Size)_bw; \}\n"
                    }
                } elseif {$count == -1} {
                    append c "    _bp = _bl;\n"
                } else {
                    append c "    _bp = ${count}LL > _bl ? _bl : (Tcl_Size)${count}LL;\n"
                }
                continue
            }
            x {
                if {$count == -2} { set count 1 }
                append c [expr {$count == -1 ? "    _bp = _bl;\n"
                    : "    if (${count}LL > _bl - _bp) _bp = _bl; else _bp += ${count}LL;\n"}]
                continue
            }
            X {
                if {$count == -2} { set count 1 }
                append c [expr {$count == -1 ? "    _bp = 0;\n"
                    : "    if (${count}LL > _bp) _bp = 0; else _bp -= ${count}LL;\n"}]
                continue
            }
            a - A - C {
                set cn [expr {$count == -2 ? 1 : $count}]
                if {$cn == -1} {
                    append c "    _bq = _bb + _bp; \{ Tcl_Size _bc = _bl - _bp;\n"
                } else {
                    append c "    if (${cn}LL > _bl - _bp) goto $done;\n    _bq = _bb + _bp; \{ Tcl_Size _bc = ${cn}LL;\n"
                }
                set val "jt_bs_str(_bq, _bc, '$cmd')"
                append c "    [BsSet [lindex $vars $k] [lindex $argv $first+$k] obj $val] _bp += _bc; \}\n"
            }
            default {
                set size [dict get {c 1 s 2 S 2 t 2 i 4 I 4 n 4 w 8 W 8 m 8 f 4 r 4 R 4 d 8 q 8 Q 8} $cmd]
                set le [switch -- $cmd {
                    s - i - w - r - q { expr 1 }
                    S - I - W - R - Q { expr 0 }
                    c { expr 0 }
                    default { set little }
                }]
                append c "    if (_bl - _bp < $size) goto $done;\n    _bq = _bb + _bp;\n"
                set bytes {}
                for {set b 0} {$b < $size} {incr b} {
                    set sh [expr {8 * ($le ? $b : $size - 1 - $b)}]
                    lappend bytes [expr {$sh ? "((Tcl_WideUInt)_bq\[$b\] << $sh)" : "(Tcl_WideUInt)_bq\[$b\]"}]
                }
                set u "([join $bytes { | }])"
                if {$cmd in {f r R d q Q}} {
                    set val "jt_bs_dbl($u, $size)"
                    set kind double
                } else {
                    set kind int
                    set val [expr {$size == 8 || $uns ? "(Tcl_WideInt)$u"
                        : "((Tcl_WideInt)($u ^ [expr {1 << (8*$size-1)}]ULL) - [expr {1 << (8*$size-1)}]LL)"}]
                }
                append c "    [BsSet [lindex $vars $k] [lindex $argv $first+$k] $kind $val] _bp += $size;\n"
            }
        }
        append c "    _bn++;\n"
        incr k
    }
    append c "  $done: ;\n"
    set dl $cmdkv
    foreach av $argv { lappend dl {*}$av }
    # the operands of the format's strcat (codegen strcat binfmt)
    variable bsPos
    dict for {pk pv} $bsPos { lappend dl $pk $pv }
    append c "   [Drops $dl]\n"
    append c "    if (_rc != TCL_OK) goto [label E_out];\n"
    append c "    [slot $base int] = _bn;\n  \}\n"
    return $c
}
# set local v (-1: no local; av its name on the stack) to a value of kind
# int, double or obj (a new object) computed by the C expression e
proc ::tjit::codegen::BsSet {v av kind e} {
    variable curLocalT; set localT $curLocalT
    if {$v < 0} {
        set box [dict get {int Tcl_NewWideIntObj double Tcl_NewDoubleObj obj ""} $kind]
        set ds [DynSet $av "_bv"]
        if {$ds eq ""} { return "" }
        return "\{ Tcl_Obj *_bv = $box\($e\); Tcl_IncrRefCount(_bv); $ds Tcl_DecrRefCount(_bv); \}"
    }
    set t [dict get $localT $v]
    switch -- $t {
        int - double { return "v$v = $e;[SetOk $v]" }
        num {
            if {$kind eq "int"} { return "v${v}t = 0; v${v}i = $e; v${v}d = 0.0;[SetOk $v]" }
            return "v${v}t = 1; v${v}i = 0; v${v}d = $e;[SetOk $v]"
        }
        default {
            set box [dict get {int Tcl_NewWideIntObj double Tcl_NewDoubleObj obj ""} $kind]
            return "JT_OSET(v$v, $box\($e\));[string trim [RefreshVar $v]]"
        }
    }
}

# binary scan DATA FORMAT name ... (analysis VForm): jt_binscan returns the
# values of the fields it scanned, set into the locals here in order (a
# name that is no local of the proc is let go); the result is their count
proc ::tjit::codegen::BinScanC {vf base cmdkv argv} {
    if {[dict exists $vf typed]} { return [BinScanTyped $vf $base $cmdkv $argv] }
    set first [dict get $vf first]
    set vars [dict get $vf vars]
    set nv [llength $vars]
    lassign [Obj {*}[lindex $argv $first-2]] p1 d q1
    lassign [Obj {*}[lindex $argv $first-1]] p2 f q2
    set c "  \{ Tcl_Obj *_bo\[[expr {max($nv, 1)}]\]; Tcl_WideInt _bn; int _rc;\n"
    append c "    $p1${p2}_rc = jt_binscan(interp, $d, $f, $nv, _bo, &_bn);$q1$q2\n"
    set k 0
    foreach v $vars {
        if {$v >= 0} {
            append c "    if (_bn > $k) \{ JT_DROP(v$v); v$v = _bo\[$k\];[string trim [RefreshVar $v]] \}\n"
        } else {
            append c "    if (_bn > $k) \{ [DynSet [lindex $argv $first+$k] _bo\[$k\]]Tcl_DecrRefCount(_bo\[$k\]); \}\n"
        }
        incr k
    }
    set dl $cmdkv
    foreach av $argv { lappend dl {*}$av }
    append c "   [Drops $dl]\n"
    append c "    if (_rc != TCL_OK) goto [label E_out];\n"
    append c "    [slot $base int] = _bn;\n  \}\n"
    return $c
}

proc ::tjit::codegen::DefaultC {p} {
    set d [dict get $p default]
    switch -- [vk [dict get $p type]] {
        int    { return [expr {[dict get $p type] eq "bool" ? ($d ? "1LL" : "0LL") : [clit int $d]}] }
        double { return [clit double $d] }
        char   { return [expr {$d eq "" ? "-1" : [scan $d %c]}] }
        obj    { return [lit $d] }
    }
}

# Tcl_ObjCmdProc wrapper
proc ::tjit::codegen::entry {i P ret} {
    set rk [vk $ret]
    set params [dict get $P sig params]
    set np [llength $params]
    set variadic [dict get $P sig variadic]
    set req 0; set usage {}
    foreach p $params {
        if {$variadic && [dict get $p name] eq "args"} { lappend usage "?arg ...?" } \
        elseif {[dict get $p hasDefault]} { lappend usage "?[dict get $p name]?" } else { incr req; lappend usage [dict get $p name] }
    }
    # a procedure with tailcalls (§37): an NR command, JTN<i>, that runs the
    # deferred command after the procedure returns (no C recursion: a
    # tailcall chain of any length); JTC<i> calls it for non-NR callers
    variable lastDefer
    set defer $lastDefer
    variable deferIdx
    if {$defer} { lappend deferIdx $i }
    set c "[expr {$defer ? "static " : ""}]int JT[expr {$defer ? "B" : "C"}]$i\(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv\[\]) {\n  (void)cd;\n"
    append c "  if (!jt_inited) jt_init();\n"
    set tooMany [expr {$variadic ? "" : " || objc > [expr {$np+1}]"}]
    append c "  if (objc < [expr {$req+1}]$tooMany) { Tcl_WrongNumArgs(interp, 1, objv, [cstr [::join $usage { }]]); return TCL_ERROR; }\n"
    set k 0; set cargs [list interp]
    if {$rk ne "void"} { append c "  [ctype $rk] r[expr {$rk eq "obj" ? " = NULL" : ""}];\n"; lappend cargs &r }
    foreach p $params {
        set t [dict get $p type]
        set o "objv\[[expr {$k+1}]\]"
        append c "  [ctype [vk $t]] a$k;\n"
        if {$variadic && $k == $np - 1} {
            # args: the remaining words as a fresh list (the typed function
            # takes its own reference)
            append c "  a$k = Tcl_NewListObj(objc > [expr {$k+1}] ? objc - [expr {$k+1}] : 0, objv + [expr {$k+1}]);\n"
            lappend cargs a$k
            incr k
            continue
        }
        set conv [switch -- $t {
            int    { format {if (Tcl_GetWideIntFromObj(interp, %s, &a%d) != TCL_OK) return TCL_ERROR;} $o $k }
            double { format {if (Tcl_GetDoubleFromObj(interp, %s, &a%d) != TCL_OK) return TCL_ERROR;} $o $k }
            bool   { format {{ int _b; if (JT_GETBOOL(interp, %s, &_b) != TCL_OK) return TCL_ERROR; a%d = _b; }} $o $k }
            char   { format {if (jt_get_char(interp, %s, &a%d) != TCL_OK) return TCL_ERROR;} $o $k }
            default { format {a%d = %s;} $k $o }
        }]
        if {[dict get $p hasDefault]} {
            append c "  if (objc > [expr {$k+1}]) { $conv } else { a$k = [DefaultC $p]; }\n"
        } else {
            append c "  $conv\n"
        }
        lappend cargs a$k
        incr k
    }
    if {$defer} {
        append c "  { int _rc = JT$i\([::join $cargs {, }]);\n"
        append c "    if (_rc == JT_TAILPEND) return _rc;\n"
        append c "    if (_rc != TCL_OK) return _rc; }\n"
    } else {
        append c "  { int _rc = JT$i\([::join $cargs {, }]); if (_rc != TCL_OK) return _rc; }\n"
    }
    switch -- $ret {
        void   { append c "  Tcl_ResetResult(interp);\n" }
        double { append c "  Tcl_SetObjResult(interp, Tcl_NewDoubleObj(r));\n" }
        bool   { append c "  Tcl_SetObjResult(interp, Tcl_NewWideIntObj(r != 0));\n" }
        char   { append c "  Tcl_SetObjResult(interp, jt_box_char(r));\n" }
        int    { append c "  Tcl_SetObjResult(interp, Tcl_NewWideIntObj(r));\n" }
        default { append c "  Tcl_SetObjResult(interp, r); Tcl_DecrRefCount(r);\n" }
    }
    append c "  return TCL_OK;\n}\n\n"
    # the typed function, exported for FFI callbacks that call this
    # procedure directly (::tjit::ffi::CallbackAddr): not with tailcall,
    # args, or upvar/uplevel into its caller (a callback runs at level #0)
    if {!$defer && !$variadic && ![::tjit::analyze::FrameRel [dict get $P sig body]]} {
        set tp [typedParams $P $ret]
        append c "int JTX$i\([::join $tp {, }]) {\n  if (!jt_inited) jt_init();\n"
        append c "  return JT$i\([::join [lmap x $tp {regexp -inline {\w+$} $x}] {, }]);\n}\n\n"
    }
    if {$defer} {
        append c "int JTN$i\(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv\[\]) {\n"
        append c "  int _rc = JTB$i\(cd, interp, objc, objv);\n  return _rc == JT_TAILPEND ? jt_tramp(interp, 1) : _rc;\n}\n\n"
        append c "int JTC$i\(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv\[\]) {\n"
        append c "  return Tcl_NRCallObjProc(interp, JTN$i, cd, objc, objv);\n}\n\n"
    }
    return $c
}

# procs: fq -> P (with idx); infos: fq -> analysis
proc ::tjit::codegen::module {procs infos} {
    variable lits {}; variable ulits {}; variable recs {}; variable inlineMode
    variable profSites {}; variable profN 0
    # specialized variants (analysis Specialize): only the typed C function
    dict for {name info} $infos {
        if {[dict exists $info vP]} { dict set procs $name [dict get $info vP] }
    }
    set inlineMode [InlineModes $procs $infos]
    set c ""
    dict for {fq P} $procs {
        append c "/* $fq */\n[typedProto [dict get $P idx] $P [dict get $infos $fq ret]];\n"
    }
    dict for {fq P} $procs {
        set i [dict get $P idx]
        if {[dict get $inlineMode $i] eq "never"} {
            append c "static int (*volatile JTp$i)([::join [typedParams $P [dict get $infos $fq ret]] {, }]) = JT$i;  /* -noinline */\n"
        }
    }
    append c "\n"
    set bodies ""
    variable deferIdx {}
    variable ffiUsed {}
    variable ffiSeq 0
    dict for {fq P} $procs {
        set i [dict get $P idx]
        append bodies "/* ---- $fq ---- */\n"
        append bodies [proc1 $i $P [dict get $infos $fq] $infos $procs]
        if {![dict exists $P variant]} { append bodies [entry $i $P [dict get $infos $fq ret]] }
    }
    if {[llength $deferIdx]} {
        # tailcall chains (§37): a deferred command that is a procedure of
        # this module runs here, in a loop; any other through Tcl (NR)
        set tr "static int jt_tramp(Tcl_Interp *interp, int nr) {\n  for (;;) {\n"
        append tr "    Tcl_Obj *_t = jt_tail_cmd, **_v; Tcl_Size _n; int _rc; void *_p;\n    jt_tail_cmd = NULL;\n"
        append tr "    Tcl_ListObjGetElements(NULL, _t, &_n, &_v);\n    _p = jt_cmd_proc(interp, _v\[0\]);\n"
        set sep "    "
        foreach i $deferIdx {
            append tr "${sep}if (_p == (void *)JTC$i) _rc = JTB$i\(NULL, interp, (int)_n, _v);\n"
            set sep "    else "
        }
        append tr "    else return jt_tail_eval(interp, _t, nr);\n"
        append tr "    Tcl_DecrRefCount(_t);\n    if (_rc != JT_TAILPEND) return _rc;\n  }\n}\n\n"
        append bodies $tr
        set fwd "static int jt_tramp(Tcl_Interp *interp, int nr);\n"
        foreach i $deferIdx { append fwd "int JTC$i\(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv\[\]);\n" }
        set bodies "$fwd$bodies"
    }
    # C functions called (tjit::ffi::func): their prototypes
    if {[dict size $ffiUsed]} {
        set protos ""
        set sns {}
        foreach id [dict keys $ffiUsed] {
            set fd [dict get $::tjit::ffi::funcs $id]
            foreach p [list {*}[dict get $fd params] [dict get $fd ret]] {
                if {[dict get $p kind] eq "struct"} { lappend sns [dict get $p sname] }
                if {[dict get $p kind] eq "array" && [dict get $p elem sname] ne ""} { lappend sns [dict get $p elem sname] }
            }
        }
        append protos [::tjit::ffi::StructDecls [lsort -unique $sns]]
        foreach id [lsort -integer [dict keys $ffiUsed]] { append protos [::tjit::ffi::Proto $id] "\n" }
        set bodies "$protos\n$bodies"
    }
    # literal table (filled while generating the bodies)
    set nl [dict size $lits]
    set h "/* generated by tjit */\nstatic Tcl_Obj *jt_lit\[[expr {max($nl,1)}]\];\nstatic int jt_inited;\n"
    if {[dict size $recs]} { append h "static const JtRecDef *jt_rd\[[dict size $recs]\];\n" }
    append h "static void jt_init(void) {\n"
    if {[dict size $recs]} { append h "  jt_rectp = Tcl_GetObjType(\"tjit.record\");\n" }
    dict for {name idx} $recs {
        append h "  jt_rd\[$idx\] = jt_rec_def([cstr [::tjit::rec::Signature $name]]);\n"
    }
    dict for {text idx} $lits {
        append h "  jt_lit\[$idx\] = Tcl_NewStringObj([cstr $text], [string length [TclUtf $text]]); Tcl_IncrRefCount(jt_lit\[$idx\]);\n"
    }
    append h "  jt_inited = 1;\n}\n\n"
    if {[dict get $::tjit::config -profile]} {
        # the counters (tjit::profile): a list of numbers, JTPROF's result
        set np [expr {max($profN, 1)}]
        append h "static Tcl_WideInt jt_prof\[$np\];\nstatic const Tcl_ObjType *jt_proft\[2\];\n"
        append h "static int jt_profkind(Tcl_Obj *o) {\n"
        # (Tcl 9 registers no type named "int": the type of an integer)
        append h "  if (!jt_proft\[0\]) { Tcl_Obj *i = Tcl_NewWideIntObj(0); jt_proft\[0\] = i->typePtr; Tcl_IncrRefCount(i); Tcl_DecrRefCount(i); jt_proft\[1\] = Tcl_GetObjType(\"double\"); }\n"
        append h "  return !o->typePtr ? 2 : o->typePtr == jt_proft\[0\] ? 0 : o->typePtr == jt_proft\[1\] ? 1 : 2;\n}\n"
        append h "int JTPROF(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv\[\]) {\n"
        append h "  Tcl_Obj *r = Tcl_NewListObj(0, NULL); int k;\n  (void)cd; (void)objv;\n"
        append h "  if (objc > 1) { for (k = 0; k < $profN; k++) jt_prof\[k\] = 0; return TCL_OK; }\n"
        append h "  for (k = 0; k < $profN; k++) Tcl_ListObjAppendElement(NULL, r, Tcl_NewWideIntObj(jt_prof\[k\]));\n"
        append h "  Tcl_SetObjResult(interp, r);\n  return TCL_OK;\n}\n\n"
        append h "/* profile sites: [list $profSites] */\n"
    }
    dict for {text idx} $ulits {
        set cps [lmap ch [split $text ""] {scan $ch %c}]
        if {![llength $cps]} { set cps 0 }
        append h "static const Tcl_UniChar jt_u$idx\[\] = {[::join $cps {, }]};\n"
    }
    return "$h$c$bodies"
}

# dict set/unset/incr/lappend/append through a link (jt_tv_pdict), and
# dict unset on a local (jt_dict_opv): the keys (and the value) are the top
# of the stack; the new dict is pushed (on a local: the local itself)
proc ::tjit::codegen::DictOpC {op a stack P} {
    variable curLocalT
    set v [lindex $a end]
    set n [llength $stack]
    lassign [switch -- $op {
        dictSet     { list [lindex $a 0] 1 JT_DICT_SET }
        dictUnset   { list [lindex $a 0] 0 JT_DICT_UNSET }
        dictIncrImm { list 1 0 JT_DICT_INCR }
        dictLappend { list 1 1 JT_DICT_LAPPEND }
        dictAppend  { list 1 1 JT_DICT_APPEND }
    }] nk hasv dop
    set m [expr {$nk + $hasv}]
    set r [expr {$n - $m}]
    set pre ""; set post ""; set keys {}
    for {set kk $r} {$kk < $r + $nk} {incr kk} {
        lassign [Obj $kk [lindex $stack $kk]] p1 o p2
        append pre $p1; append post $p2; lappend keys $o
    }
    set vo NULL
    if {$hasv} {
        lassign [Obj [expr {$n - 1}] [lindex $stack end]] p1 vo p2
        append pre $p1; append post $p2
    }
    set amt [expr {$op eq "dictIncrImm" ? [clit int [lindex $a 0]] : 0}]
    set kd [expr {$nk ? "_k\[$nk\]" : "_k\[1\]"}]
    set c "  \{ Tcl_Obj *$kd; $pre"
    set j 0
    foreach o $keys { append c "_k\[$j\] = $o; "; incr j }
    if {[dict get $curLocalT $v] eq "link"} {
        set L [cstr [::tjit::analyze::VarName $P $v]]
        append c "\n    Tcl_Obj *_r = jt_tv_pdict(interp, &vp$v, v$v, $dop, $nk, _k, $vo, $amt, $L);$post if (!_r) goto [label E_out];[Drops [Top $stack $m]] [slot $r obj] = _r; \}\n"
    } else {
        append c "\n    int _rc = jt_dict_opv(interp, &v$v, $dop, $nk, _k, $vo, $amt);$post if (_rc != TCL_OK) goto [label E_out];[Drops [Top $stack $m]] \}\n"
        append c [RefreshVar $v]
    }
    return $c
}

# dict update: the start sets the target locals from the dict (unset for a
# missing key); the end puts them back -- the key list is the top of the
# stack, popped by the end only.  The dict variable is a local or a link.
proc ::tjit::codegen::DictUpdateC {op a stack P bc} {
    variable curLocalT
    lassign $a v aux
    set targets [dict get [lindex [dict get $bc aux] $aux] variables]
    set nt [llength $targets]
    set n [llength $stack]
    set k1 [expr {$n - 1}]
    lassign [Obj $k1 [lindex $stack end]] pre o post
    set link [expr {[dict get $curLocalT $v] eq "link"}]
    set L [cstr [::tjit::analyze::VarName $P $v]]
    if {$op eq "dictUpdateStart"} {
        set c "  \{ Tcl_Obj *_d, *_uv\[$nt\]; int _rc; $pre\n"
        if {$link} {
            append c "    _d = jt_tv_pget(interp, &vp$v, v$v, $L);"
        } else {
            append c "    _d = v$v; if (_d) Tcl_IncrRefCount(_d); else jt_err_novar(interp, $L, 0);"
        }
        append c " _rc = _d ? jt_dict_upd_get(interp, _d, $o, $nt, _uv) : TCL_ERROR;\n    if (_rc == TCL_OK) \{"
        set i 0
        foreach t $targets {
            append c " if (_uv\[$i\]) JT_OSET(v$t, _uv\[$i\]); else JT_DROP(v$t);"
            incr i
        }
        append c " \}\n    if (_d) Tcl_DecrRefCount(_d);$post if (_rc != TCL_OK) goto [label E_out]; \}\n"
        foreach t $targets { append c [RefreshVar $t] }
        if {!$link} { append c [RefreshVar $v] }
        return $c
    }
    set vals [join [lmap t $targets { set _ v$t }] ", "]
    set c "  \{ int _rc = TCL_OK; $pre\n"
    if {$link} {
        append c "    Tcl_Obj *_d = jt_tv_pget0(interp, &vp$v, v$v);\n"
        append c "    if (_d) \{ Tcl_Obj *_uv\[$nt\] = \{$vals\}; _rc = jt_dict_upd_put(interp, &_d, $o, $nt, _uv);"
        append c " if (_rc == TCL_OK && !jt_tv_pset(interp, &vp$v, v$v, _d, 0, $L)) _rc = TCL_ERROR; Tcl_DecrRefCount(_d); \}\n"
    } else {
        append c "    if (v$v) \{ Tcl_Obj *_uv\[$nt\] = \{$vals\}; _rc = jt_dict_upd_put(interp, &v$v, $o, $nt, _uv); \}\n"
    }
    append c "   $post if (_rc != TCL_OK) goto [label E_out];[Drops [list $k1 [lindex $stack end]]] \}\n"
    if {!$link} { append c [RefreshVar $v] }
    return $c
}

# dict with (§50).  The expansion sets the keys of the dict (at the path)
# as variables and pushes the key list; the recombination (dict variable a
# local or a link) puts the variables named by the keys back.  A key is
# matched at run time against the names of the locals; another name is kept
# in _jtdyn if the proc names variables at run time (nothing else can see
# it), or set as is when qualified.
proc ::tjit::codegen::DictWithC {op a stack P bc} {
    variable curLocalT; variable dynProc
    set n [llength $stack]
    set base [expr {$n - 2}]
    lassign [Obj $base [lindex $stack $base]] p1 o1 q1
    lassign [Obj [expr {$n - 1}] [lindex $stack end]] p2 o2 q2
    set names {}; set locs {}
    set i 0
    foreach x [dict get $bc vars] {
        if {[dict get $x name] ne ""} { lappend names [cstr [dict get $x name]]; lappend locs $i }
        incr i
    }
    set nn [llength $names]
    set nm [expr {$nn ? "const char *const _nm\[\] = \{[join $names ", "]\};" : "const char *const *_nm = NULL;"}]
    set dyn [expr {$dynProc ? "&_jtdyn" : "NULL"}]
    if {$op eq "dictExpand"} {
        set c "  \{ Tcl_Obj *_d, *_sd, *_kl = NULL, *_k, *_x; Tcl_DictSearch _s; int _done = 1, _rc = TCL_ERROR; $nm\n"
        append c "    $p1$p2 _d = $o1; Tcl_IncrRefCount(_d);\n"
        append c "    _sd = jt_dict_path(interp, _d, $o2);\n"
        append c "    if (_sd && Tcl_DictObjFirst(interp, _sd, &_s, &_k, &_x, &_done) == TCL_OK) \{\n"
        append c "      _rc = TCL_OK; _kl = Tcl_NewListObj(0, NULL); Tcl_IncrRefCount(_kl);\n"
        append c "      for (; !_done; Tcl_DictObjNext(&_s, &_k, &_x, &_done)) \{\n"
        append c "        Tcl_ListObjAppendElement(NULL, _kl, _k);\n"
        append c "        switch (jt_name_index(_k, _nm, $nn)) \{\n"
        set j 0
        foreach v $locs {
            set L [lindex $names $j]
            switch -- [dict get $curLocalT $v] {
                link {
                    append c "        case $j: if (!v$v) _rc = jt_err_unlinked(interp, $L); else if (!jt_tv_pset(interp, &vp$v, v$v, _x, 0, $L)) _rc = TCL_ERROR; break;\n"
                }
                larray {
                    append c "        case $j: _rc = jt_err_isarray(interp, $L); break;\n"
                }
                default { append c "        case $j: JT_OSET(v$v, _x); break;\n" }
            }
            incr j
        }
        append c "        default: _rc = jt_dw_other(interp, $dyn, _k, _x);\n        \}\n"
        append c "        if (_rc != TCL_OK) \{ Tcl_DictObjDone(&_s); break; \}\n      \}\n    \}\n"
        append c "    Tcl_DecrRefCount(_d);$q1$q2\n"
        append c "    if (_rc != TCL_OK) \{ if (_kl) Tcl_DecrRefCount(_kl); goto [label E_out]; \}\n"
        append c "   [Drops [list $base [lindex $stack $base] [expr {$n - 1}] [lindex $stack end]]] [slot $base obj] = _kl; \}\n"
        foreach v $locs { if {[dict get $curLocalT $v] ni {link larray}} { append c [RefreshVar $v] } }
        return $c
    }
    set v [lindex $a 0]
    set link [expr {[dict get $curLocalT $v] eq "link"}]
    set L [cstr [::tjit::analyze::VarName $P $v]]
    # o1: the path, o2: the key list
    set c "  \{ Tcl_Obj *_d, *_lf = NULL, **_kv; Tcl_Size _kn, _i; int _rc = TCL_OK; $nm\n    $p1$p2\n"
    if {$link} {
        append c "    Tcl_Obj **_dp = &_d; _d = jt_tv_pget0(interp, &vp$v, v$v);\n"
    } else {
        append c "    Tcl_Obj **_dp = &v$v; _d = v$v;\n"
    }
    append c "    if (_d) _lf = jt_dw_begin(interp, _dp, $o1, &_rc);\n"
    append c "    if (_lf) \{\n      Tcl_ListObjGetElements(NULL, $o2, &_kn, &_kv);\n"
    append c "      for (_i = 0; _i < _kn; _i++) \{ Tcl_Obj *_k = _kv\[_i\], *_x;\n"
    append c "        switch (jt_name_index(_k, _nm, $nn)) \{\n"
    set j 0
    foreach w $locs {
        switch -- [dict get $curLocalT $w] {
            link {
                append c "        case $j: _x = v$w ? jt_tv_pget0(interp, &vp$w, v$w) : NULL; jt_dw_put(_lf, _k, _x); if (_x) Tcl_DecrRefCount(_x); continue;\n"
            }
            larray { append c "        case $j: _x = NULL; break;\n" }
            default { append c "        case $j: _x = v$w; break;\n" }
        }
        incr j
    }
    # a qualified name: read as is
    append c "        default: \{ const char *_s = Tcl_GetStringFromObj(_k, NULL); if (_s\[0\] == ':' && _s\[1\] == ':') _x = Tcl_ObjGetVar2(interp, _k, NULL, 0); else "
    append c [expr {$dynProc ? "_x = jt_dyn_get(_jtdyn, _k); \}\n" : "continue; \}\n"}]
    append c "        \}\n        jt_dw_put(_lf, _k, _x);\n      \}\n"
    append c "      _rc = jt_dw_end(interp, *_dp, $o1, _lf);\n"
    if {$link} {
        append c "      if (_rc == TCL_OK && !jt_tv_pset(interp, &vp$v, v$v, _d, 0, $L)) _rc = TCL_ERROR;\n"
    }
    append c "    \}\n"
    if {$link} { append c "    if (_d) Tcl_DecrRefCount(_d);\n" }
    append c "   $q1$q2 if (_rc != TCL_OK) goto [label E_out];[Drops [list $base [lindex $stack $base] [expr {$n - 1}] [lindex $stack end]]] \}\n"
    if {!$link} { append c [RefreshVar $v] }
    return $c
}

# dict with on a variable named on the stack: the Tcl helper, every local
# mirrored (analysis dictRecombineStk)
proc ::tjit::codegen::DictWithStkC {pc stack P calls mirrors} {
    set n [llength $stack]
    set base [expr {$n - 3}]
    set argv {}
    for {set k $base} {$k < $n} {incr k} { lappend argv [list $k [lindex $stack $k]] }
    set c [Escape [dict get $calls $pc] $base "" $argv [dict get $P ns] {} [dict getdef $mirrors $pc {}] $P]
    append c "  JT_DROP([slot $base obj]);\n"
    append c [RefreshAll]
    return $c
}

# tjit::net (design.md §55): res {net SUB FLAGS VAR} (VAR -1 but for recv).
#   recv CHAN VAR OFFSET LENGTH ?OPTION ...?  the vector of the local (or
#                                             linked variable), in place
#   send CHAN DATA OFFSET LENGTH ?-dontwait?
#   sendall CHAN DATA ?OFFSET? ?LENGTH?
#   sendfile CHAN FILE OFFSET LENGTH
# OFFSET and LENGTH as C integers; the result an int
proc ::tjit::codegen::NetC {res argv base P} {
    variable curLocalT
    lassign $res - sub flags vv
    set E_out [label E_out]
    set drops [Drops [concat {*}$argv]]
    set pre ""; set post ""; set conv ""
    # the channel, and DATA / FILE: objects
    set os {}
    foreach i [expr {$sub eq "recv" ? {0} : {0 1}}] {
        lassign [lindex $argv $i] k x
        lassign [Obj $k $x] p1 o p2
        append pre $p1; append post $p2
        lappend os $o
    }
    # OFFSET, LENGTH: integers (sendall: 0 and the rest by default)
    set ints {}
    foreach i {2 3} def {0 JT_NET_REST} {
        set a _na$i
        lappend ints $a
        if {$i >= [llength $argv]} { append conv "Tcl_WideInt $a = $def; "; continue }
        lassign [lindex $argv $i] k x
        append conv "Tcl_WideInt $a = 0; "
        switch -- [K $x] {
            num {
                lassign [NumSlot $k] nt ni nd
                append conv "if (_rc == TCL_OK && jt_num_int(interp, $nt, $ni, $nd, &$a) != TCL_OK) _rc = TCL_ERROR; "
            }
            obj - char {
                lassign [Obj $k $x] p1 o p2
                append pre $p1; append post $p2
                append conv "if (_rc == TCL_OK && Tcl_GetWideIntFromObj(interp, $o, &$a) != TCL_OK) _rc = TCL_ERROR; "
            }
            default { append conv "$a = [coerce [E $k $x] [K $x] int]; " }
        }
    }
    lassign $ints off len
    set ch [lindex $os 0]; set data [lindex $os 1]
    set refresh ""
    switch -- $sub {
        recv {
            set L [cstr [::tjit::analyze::VarName $P $vv]]
            if {[dict get $curLocalT $vv] eq "link"} {
                set call "jt_net_precv(interp, &vp$vv, v$vv, $L, $ch, $off, $len, $flags, &_r)"
            } else {
                set call "jt_net_recv(interp, &v$vv, $L, $ch, $off, $len, $flags, &_r)"
                set refresh [RefreshVar $vv]
            }
        }
        send { set call "jt_net_send(interp, $ch, $data, $off, $len, $flags, &_r)" }
        sendall { set call "jt_net_sendall(interp, $ch, $data, $off, $len, &_r)" }
        sendfile { set call "jt_net_sendfile(interp, $ch, $data, $off, $len, &_r)" }
    }
    set c "  \{ ${pre}Tcl_WideInt _r = 0; int _rc = TCL_OK; $conv\n    if (_rc == TCL_OK) _rc = $call;$post"
    append c " if (_rc != TCL_OK) goto $E_out;$drops [slot $base int] = _r; \}\n"
    append c $refresh
    return $c
}

# ::tjit::data::vec get/len/set/push (design.md §53): res {vec sub ?var?},
# argv the words after the command name ({k v}: the subcommand first).
# The element access is inline (JT_VEC_* in rt.h): MIR does not inline a
# function this size; the runtime functions take the other cases (a value
# to convert, a shared vector, an index out of range, errors)
proc ::tjit::codegen::VecC {res argv base P} {
    variable curLocalT
    lassign $res - sub vv
    set args [lrange $argv 1 end]
    set E_out [label E_out]
    set drops [Drops [concat {*}$args]]
    switch -- $sub {
        find - search {
            lassign [lindex $args 0] kv xv
            lassign [Obj $kv $xv] pre o post
            lassign [lindex $args 1] kx xx
            if {$sub eq "find" && [K $xx] eq "int"} { set needle [list NULL [E $kx $xx]] } else {
                lassign [Obj $kx $xx] p1 no p2
                append pre $p1; append post $p2
                set needle [list $no 0]
            }
            set ix {}
            foreach kx [lrange $args 2 end] {
                lassign $kx k x
                if {[K $x] eq "int"} { lappend ix NULL [E $k $x] } else {
                    lassign [Obj $k $x] p1 io p2
                    append pre $p1; append post $p2
                    lappend ix $io 0
                }
            }
            set n [expr {[llength $args] - 2}]
            while {[llength $ix] < 4} { lappend ix NULL 0 }
            set s [expr {$sub eq "search"}]
            return "  \{ ${pre}Tcl_WideInt _r = -1; int _rc = jt_vec_find(interp, $o, $s, [::join $needle {, }], $n, [::join $ix {, }], &_r);$post if (_rc != TCL_OK) goto $E_out;$drops [slot $base int] = _r; \}\n"
        }
        bytes {
            lassign [lindex $args 0] kv xv
            lassign [Obj $kv $xv] pre o post
            set ix {}
            foreach kx [lrange $args 1 end] {
                lassign $kx k x
                if {[K $x] eq "int"} { lappend ix NULL [E $k $x] } else {
                    lassign [Obj $k $x] p1 io p2
                    append pre $p1; append post $p2
                    lappend ix $io 0
                }
            }
            set n [expr {[llength $args] - 1}]
            while {[llength $ix] < 4} { lappend ix NULL 0 }
            return "  \{ ${pre}Tcl_Obj *_r = jt_vec_bytes(interp, $o, $n, [::join $ix {, }]);$post if (!_r) goto $E_out; Tcl_IncrRefCount(_r);$drops [slot $base obj] = _r; \}\n"
        }
        get - len {
            lassign [lindex $args 0] kv xv
            lassign [Obj $kv $xv] p1 o p2
            if {$sub eq "len"} {
                return "  \{ ${p1}Tcl_WideInt _n = JT_VEC_IS($o) ? (Tcl_WideInt)JT_VEC_P($o)->len : jt_vec_len(interp, $o);$p2 if (_n < 0) goto $E_out;$drops [slot $base int] = _n; \}\n"
            }
            lassign [lindex $args 1] ki xi
            lassign [NumSlot $base] nt ni nd
            if {[K $xi] eq "int"} {
                set c "  \{ ${p1}Tcl_WideInt _i = [E $ki $xi]; JtVec *_v;"
                append c " if (JT_VEC_IS($o) && (Tcl_WideUInt)_i < (Tcl_WideUInt)(_v = JT_VEC_P($o))->len) \{ JT_VEC_LD(_v, _i, $nt, $ni, $nd) \}"
                append c " else if (($nt = jt_vec_get(interp, $o, NULL, _i, &$ni, &$nd)) < 0) \{$p2 goto $E_out; \}$p2$drops \}\n"
                return $c
            }
            lassign [Obj $ki $xi] q1 io q2
            return "  \{ ${p1}${q1}Tcl_WideInt _w = 0; double _d = 0.0; int _t = jt_vec_get(interp, $o, $io, 0, &_w, &_d);$p2$q2 if (_t < 0) goto $E_out;$drops $nt = _t; $ni = _w; $nd = _d; \}\n"
        }
    }
    # set VAR I X / push VAR X ...: the variable named by args[0]
    set link [expr {[dict get $curLocalT $vv] eq "link"}]
    set L [cstr [::tjit::analyze::VarName $P $vv]]
    set pre ""; set post ""
    set io NULL; set iw 0
    if {$sub eq "set"} {
        lassign [lindex $args 1] ki xi
        if {[K $xi] eq "int"} { set iw [E $ki $xi] } else {
            lassign [Obj $ki $xi] p1 io p2
            append pre $p1; append post $p2
        }
        set op JT_VEC_SET
        set vals [lrange $args 2 2]
    } else {
        set op JT_VEC_PUSH
        set vals [lrange $args 1 end]
    }
    # each value: {t w d xo}
    set tvs {}
    foreach kx $vals {
        lassign $kx k x
        switch -- [K $x] {
            int { lappend tvs [list 0 [E $k $x] 0.0 NULL] }
            double { lappend tvs [list 1 0 [E $k $x] NULL] }
            num { lappend tvs [list {*}[NumSlot $k] NULL] }
            default {
                lassign [Obj $k $x] p1 o p2
                append pre $p1; append post $p2
                lappend tvs [list 2 0 0.0 $o]
            }
        }
    }
    set c "  \{ $pre"
    if {$link} {
        append c "Tcl_Obj *_r = NULL;"
        foreach tv $tvs {
            append c " if (_r) Tcl_DecrRefCount(_r); _r = jt_tv_pvec(interp, &vp$vv, v$vv, $L, $op, $io, $iw, [::join $tv {, }]);"
            append c " if (!_r) \{$post goto $E_out; \}"
        }
        append c "$post$drops [slot $base obj] = _r; \}\n"
        return $c
    }
    append c "JtVec *_v; int _rc = TCL_OK;"
    foreach tv $tvs {
        lassign $tv t w d xo
        set slow "_rc = jt_vec_opv(interp, &v$vv, $L, $op, $io, $iw, $t, $w, $d, $xo);"
        if {$t eq "2" || $io ne "NULL"} {
            append c "\n    if (_rc == TCL_OK) $slow"
            continue
        }
        set at [expr {$op eq "JT_VEC_SET" ? $iw : "_v->len"}]
        set room [expr {$op eq "JT_VEC_SET" ? "(Tcl_WideUInt)$iw < (Tcl_WideUInt)_v->len" : "_v->len < _v->cap"}]
        set bump [expr {$op eq "JT_VEC_PUSH" ? " _v->len++;" : ""}]
        set stw "JT_VEC_STW(_v, $at, $w)"
        set std "if (JT_VEC_ISF(_v->code)) \{ JT_VEC_STD(_v, $at, $d);$bump \} else $slow"
        switch -- $t {
            0 { set st "\{ $stw$bump \}" }
            1 { set st "$std" }
            default { set st "if (!$t) \{ $stw$bump \} else $std" }
        }
        append c "\n    if (_rc == TCL_OK) \{ if (JT_VEC_MUT(v$vv) && (_v = JT_VEC_P(v$vv), $room)) $st else $slow \}"
    }
    append c "\n    $post if (_rc != TCL_OK) goto $E_out;$drops \}\n"
    append c [RefreshVar $vv]
    return $c
}

# ---------------------------------------------------------------- records (§60)
#
# The forms of analysis RecGet/RecSet.  JT_REC checks that the value still
# has the record's representation (a command of Tcl that used it as a dict
# or a list changes it) and converts it back if not; the fields are then
# loads and stores.

# a value for a field of type t, in {pre var post}: pre declares var, a
# number, or an object with a reference of its own; post frees the boxes.
# fail: what to do before leaving on an error
proc ::tjit::codegen::RecVal {k v t {fail ""}} {
    set E_out [label E_out]
    if {$t in {int double bool}} {
        set ct [expr {$t eq "double" ? "double" : "Tcl_WideInt"}]
        switch -- [K $v] {
            int - double { return [list "$ct _x = [coerce [E $k $v] [K $v] $t]; " _x ""] }
            num {
                lassign [NumSlot $k] nt ni nd
                return [list [switch -- $t {
                    int    { set _ "Tcl_WideInt _x; if (jt_num_int(interp, $nt, $ni, $nd, &_x) != TCL_OK) \{ ${fail}goto $E_out; \} " }
                    double { set _ "double _x = [AsDouble $nt $ni $nd]; " }
                    bool   { set _ "Tcl_WideInt _x = ($nt ? $nd != 0.0 : $ni != 0); " }
                }] _x ""]
            }
        }
        lassign [Obj $k $v] p1 o p2
        set get [switch -- $t {
            int    { set _ "Tcl_WideInt _x; int _rx = Tcl_GetWideIntFromObj(interp, $o, &_x);" }
            double { set _ "double _x; int _rx = Tcl_GetDoubleFromObj(interp, $o, &_x);" }
            bool   { set _ "Tcl_WideInt _x; int _b, _rx = JT_GETBOOL(interp, $o, &_b); _x = _b;" }
        }]
        return [list "$p1[ProfKind conv $o]$get$p2 if (_rx != TCL_OK) \{ ${fail}goto $E_out; \} " _x ""]
    }
    lassign [Obj $k $v] p1 o p2
    set pre "${p1}Tcl_Obj *_x = $o; "
    if {[string match ::* $t] && [A $v rec] ne $t} {
        append pre "if (!JT_REC(_x, [rd $t])) \{$p2 ${fail}goto $E_out; \} "
    }
    list "${pre}Tcl_IncrRefCount(_x); " _x $p2
}
# slot member of a field type
proc ::tjit::codegen::RecMem {t} { dict getdef {int w bool w double d} $t o }

# the record types along a path of field indexes, the record R's first
proc ::tjit::codegen::RecTypes {R path} {
    set ts [list $R]
    foreach i [lrange $path 0 end-1] { lappend ts [lindex [dict get $::tjit::rec::records [lindex $ts end]] $i 1] }
    return $ts
}

proc ::tjit::codegen::RecC {pc res a stack} {
    set E_out [label E_out]
    lassign $res - form npop R
    set n [llength $stack]
    set base [expr {$n - $npop}]
    set words [Top $stack $npop]
    set drops [Drops $words]
    switch -- $form {
        true - false { return "  $drops [slot $base int] = [expr {$form eq "true"}];\n" }
        get {
            lassign $res - - - - path t
            set o [E {*}[lrange $words 0 1]]
            set c [Hz $pc [list $o]]
            append c "  \{ Tcl_Obj *_o = $o; JtRec *_r = JT_REC(_o, [rd $R]); if (!_r) goto $E_out;"
            foreach i [lrange $path 0 end-1] rt [lrange [RecTypes $R $path] 1 end] {
                append c " _o = _r->f\[$i\].o; _r = JT_REC(_o, [rd $rt]); if (!_r) goto $E_out;"
            }
            set f "_r->f\[[lindex $path end]\].[RecMem $t]"
            switch -- $t {
                int - bool { append c " [slot $base int] = $f;$drops \}\n" }
                double { append c " [slot $base double] = $f;$drops \}\n" }
                default { append c " _o = $f; Tcl_IncrRefCount(_o);$drops [slot $base obj] = _o; \}\n" }
            }
            return "$c[RefreshFor]"
        }
        getk - existsk {
            set nk [lindex $res 4]
            set o [E {*}[lrange $words 0 1]]
            lassign [RecKeys [lrange $words 2 [expr {2 * $nk + 1}]]] pre post
            set c [Hz $pc [lmap {k v} $words {OE $k $v}]]
            append c "  \{ Tcl_Obj *_k\[$nk\]; $pre"
            if {$form eq "getk"} {
                append c "Tcl_Obj *_o = jt_rec_getk(interp, $o, [rd $R], $nk, _k, NULL);$post if (!_o) goto $E_out;$drops [slot $base obj] = _o; \}\n"
            } else {
                append c "int _e; jt_rec_getk(interp, $o, [rd $R], $nk, _k, &_e);$post$drops [slot $base int] = _e; \}\n"
            }
            return "$c[RefreshFor]"
        }
    }
    # on a variable: the operand of the opcode
    set v [lindex $a end]
    switch -- $form {
        set {
            lassign $res - - - - path t
            lassign [RecVal {*}[lrange $words end-1 end] $t] pre x post
            set undo [expr {[RecMem $t] eq "o" ? "Tcl_DecrRefCount(_x); " : ""}]
            set c "  \{ $pre$post JtRec *_r = JT_REC_W(v$v, [rd $R]); if (!_r) \{ ${undo}goto $E_out; \}"
            foreach i [lrange $path 0 end-1] rt [lrange [RecTypes $R $path] 1 end] {
                append c " _r = JT_REC_W(_r->f\[$i\].o, [rd $rt]); if (!_r) \{ ${undo}goto $E_out; \}"
            }
            set f "_r->f\[[lindex $path end]\].[RecMem $t]"
            if {$undo ne ""} { append c " Tcl_Obj *_q = $f; $f = _x; Tcl_DecrRefCount(_q);" } else { append c " $f = _x;" }
            append c "$drops \}\n"
        }
        incr {
            lassign $res - - - - path amt
            set c "  \{ JtRec *_r = JT_REC_W(v$v, [rd $R]); if (!_r) goto $E_out;"
            foreach i [lrange $path 0 end-1] rt [lrange [RecTypes $R $path] 1 end] {
                append c " _r = JT_REC_W(_r->f\[$i\].o, [rd $rt]); if (!_r) goto $E_out;"
            }
            set f "_r->f\[[lindex $path end]\].w"
            append c " JT_ADD($f, $f, [clit int $amt], [label E_ovf]);$drops \}\n"
        }
        opk {
            lassign $res - - - - nk hasv dop
            lassign [RecKeys [lrange $words 0 [expr {2 * $nk - 1}]]] pre post
            set vo NULL
            if {$hasv} {
                lassign [Obj {*}[lrange $words end-1 end]] p1 vo p2
                append pre $p1; append post $p2
            }
            set amt [expr {$dop eq "JT_DICT_INCR" ? [clit int [lindex $a 0]] : 0}]
            set c "  \{ Tcl_Obj *_k\[$nk\]; ${pre}int _rc = jt_rec_opv(interp, &v$v, [rd $R], $dop, $nk, _k, $vo, $amt);$post if (_rc != TCL_OK) goto $E_out;$drops \}\n"
        }
    }
    # values the operation may have converted: cached variables among them
    return "[Hz $pc [lmap {k w} $words {OE $k $w}]]$c[RefreshVar $v][RefreshFor]"
}
# the keys (k v ...) into _k[]: {pre post}
proc ::tjit::codegen::RecKeys {kvs} {
    set pre ""; set post ""; set j -1
    foreach {k v} $kvs {
        lassign [Obj $k $v] p1 o p2
        append pre "${p1}_k\[[incr j]\] = $o; "; append post $p2
    }
    list $pre $post
}

# NAME new ?field value ...? ({rec new R ORDER}: the argument of each
# field) and NAME from VALUE; argv the words after the command name
proc ::tjit::codegen::RecNewC {res argv base} {
    lassign $res - form R order
    set E_out [label E_out]
    set drops [Drops [concat {*}$argv]]
    set d [rd $R]
    if {$form eq "from"} {
        lassign [Obj {*}[lindex $argv 1]] pre o post
        return "  \{ ${pre}Tcl_Obj *_o = jt_rec_from(interp, $o, $d);$post if (!_o) goto $E_out;$drops [slot $base obj] = _o; \}\n"
    }
    # the fields not set yet are NULL or 0: jt_rec_drop frees the others
    set c "  \{ JtRec *_r = jt_rec_alloc($d); Tcl_Obj *_o;\n"
    set i -1
    foreach f [dict get $::tjit::rec::records $R] at $order {
        incr i
        set t [lindex $f 1]
        if {$at eq ""} {
            # the default: a literal
            set v [::tjit::analyze::V obj text [lindex $f 3]]
            if {$t in {int double}} {
                append c "    _r->f\[$i\].[RecMem $t] = [clit $t [lindex $f 3]];\n"; continue
            } elseif {$t eq "bool"} {
                append c "    _r->f\[$i\].w = [expr {bool([lindex $f 3])}];\n"; continue
            }
            set k 0
        } else {
            # argv counts from the subcommand
            lassign [lindex $argv $at] k v
        }
        lassign [RecVal $k $v $t "jt_rec_drop(_r); "] pre x post
        append c "    \{ ${pre}_r->f\[$i\].[RecMem $t] = $x;$post \}\n"
    }
    append c "    _o = jt_rec_obj(_r); Tcl_IncrRefCount(_o);$drops [slot $base obj] = _o; \}\n"
    return $c
}
