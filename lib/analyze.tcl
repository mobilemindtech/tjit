# analyze.tcl -- type inference and subset checking (phases 1-2)
#
# Abstract interpretation of the bytecode.  Abstract values are lists
#   {kind attrs}
# with kind one of
#   int double     numbers
#   num            int or double decided at run time (strings used as
#                  numbers, merges of int and double)
#   char           one character (or "" from an out-of-range index): codepoint
#   obj            a Tcl_Obj* (strings, lists, dicts)
#   none           not known yet (bottom; recursion / inference in progress)
#   junk           different kinds met at a merge: may only be popped
#   big            integer literal that does not fit in 64 bits
#   fe             foreach iteration state (internal)
# and attrs a dict that may hold
#   text  the literal's source text (constants)
#   src   local variable index: the value is a *borrowed alias* of that
#         variable (loaded and not modified since); obj only
#   rec   full name of a record type (§60): the value is a record of it,
#         or a dict of exactly its fields; obj only
#
# Every local has ONE kind for the whole proc: int, double, char or obj.
# char and obj may share a variable (it becomes obj); numbers never mix with
# strings, and int never mixes with double.

namespace eval ::tjit::analyze {
    namespace export V K A HasA
    variable exitsOf {}
    variable intOnly  {mod bitand bitor bitxor lshift rshift}
    variable arith    {add sub mult div expon}
    variable compare  {lt gt le ge eq neq}
    variable float1   {sqrt exp log log10 sin cos tan asin acos atan sinh cosh tanh floor ceil}
    variable float2   {pow atan2 fmod hypot}
    variable classes  {alnum alpha ascii control digit graph lower print punct space upper wordchar word xdigit}
    variable friendly {
        returnStk "return with computed options"
        beginCatch "catch/try"
        break "break outside a loop"
        continue "continue outside a loop"
        yield "yield"
        expandStart "argument expansion {*} (planned)"
    }
}

# Opcodes with no C translation yet that only compute a value from their
# operands (no variables, no control flow) run the equivalent Tcl command.
# Returns {npop command resultKind}, or "" when there is no fallback.
proc ::tjit::analyze::Fallback {op a} {
    set rt ::tjit::rt
    switch -- $op {
        strtrim      { list 2 ::tcl::string::trim obj }
        strtrimLeft  { list 2 ::tcl::string::trimleft obj }
        strtrimRight { list 2 ::tcl::string::trimright obj }
        strreplace   { list 4 ::tcl::string::replace obj }
        concatStk    { list [lindex $a 0] ::concat obj }
        listConcat   { list 2 ${rt}::listConcat obj }
        lindexMulti  { list [lindex $a 0] ::lindex obj }
        lsetList     { list 3 ${rt}::lset obj }
        lsetFlat     { list [lindex $a 0] ${rt}::lset obj }
        dictGet      { list [expr {[lindex $a 0] + 1}] ::tcl::dict::get obj }
        dictExists   { list [expr {[lindex $a 0] + 1}] ::tcl::dict::exists int }
        dictGetDef   { list [expr {[lindex $a 0] + 2}] ::tcl::dict::getdef obj }
        dictPut      { list 3 ::tcl::dict::replace obj }
        dictRemove   { list 2 ::tcl::dict::remove obj }
        arithSeries  { list 4 ${rt}::arithSeries[lindex $a 0] obj }
        lreplace {
            switch -- [lindex $a 1] {
                1 { list [lindex $a 0] ::lreplace obj }
                2 { list [lindex $a 0] ::linsert obj }
                default { return "" }
            }
        }
        clockRead {
            set u [lindex {clicks microseconds milliseconds seconds} [lindex $a 0]]
            if {$u eq ""} { return "" }
            list 0 ::tcl::clock::$u int
        }
        default { return "" }
    }
}

# ---------------------------------------------------------------- linked variables
#
# variable/global/upvar/namespace upvar turn a local into a link to a Tcl
# variable (localT "link"); every access then goes through Tcl's variable
# API (runtime.h, jt_tv_*).  Arrays are supported on linked variables only.
# Accesses to Tcl variables: op -> {kind nameOnStack key value}
#   kind: get set incrImm incr append lappend lappendList exists unset
#         arrexists arrmake
# The *Stk forms carry the variable name on the stack (`$::ns::x`); a
# tjit::proc supports them when the name is a qualified literal.
variable ::tjit::analyze::access {
    loadScalar {get 0 0 0}     storeScalar {set 0 0 1}     incrScalarImm {incrImm 0 0 0}
    incrScalar {incr 0 0 1}    appendScalar {append 0 0 1} lappendScalar {lappend 0 0 1}
    lappendList {lappendList 0 0 1}       lappendListArray {lappendList 0 1 1}
    lappendListStk {lappendList 1 0 1}    lappendListArrayStk {lappendList 1 1 1}
    loadArray {get 0 1 0}      storeArray {set 0 1 1}      incrArrayImm {incrImm 0 1 0}
    incrArray {incr 0 1 1}     appendArray {append 0 1 1}  lappendArray {lappend 0 1 1}
    existScalar {exists 0 0 0} existArray {exists 0 1 0}
    unsetScalar {unset 0 0 0}  unsetArray {unset 0 1 0}
    arrayExistsImm {arrexists 0 0 0} arrayMakeImm {arrmake 0 0 0}
    loadStk {get 1 0 0}        storeStk {set 1 0 1}        incrStkImm {incrImm 1 0 0}
    incrStk {incr 1 0 1}       appendStk {append 1 0 1}    lappendStk {lappend 1 0 1}
    loadArrayStk {get 1 1 0}   storeArrayStk {set 1 1 1}   incrArrayStkImm {incrImm 1 1 0}
    incrArrayStk {incr 1 1 1}  appendArrayStk {append 1 1 1} lappendArrayStk {lappend 1 1 1}
    existStk {exists 1 0 0}    existArrayStk {exists 1 1 0}
    unsetStk {unset 1 0 0}     unsetArrayStk {unset 1 1 0}
}
# local variable index an instruction works on ("" if none)
proc ::tjit::analyze::LinkVarOf {op a} {
    variable access
    if {![dict exists $access $op] || [lindex [dict get $access $op] 1]} { return "" }
    if {$op in {unsetScalar unsetArray}} { return [lindex $a 1] }
    return [lindex $a 0]
}
# a *Stk access whose name is not a qualified literal
proc ::tjit::analyze::StkComputed {op stack} {
    lassign [AccessShape $op] m
    set nm [lindex $stack end-[expr {$m-1}]]
    expr {![HasA $nm text] || [string first :: [A $nm text]] < 0}
}
proc ::tjit::analyze::IsStkAccess {op} {
    variable access
    expr {[dict exists $access $op] && [lindex [dict get $access $op] 1]}
}
# stack effect of an access: number of operands, and the result kind
# (value: the stored value itself; "" nothing)
proc ::tjit::analyze::AccessShape {op} {
    variable access
    lassign [dict get $access $op] kind stk key val
    set m [expr {$stk + $key + $val}]
    set r [dict get {get obj set value incrImm int incr int append obj lappend obj lappendList obj
                     exists int unset "" arrexists int arrmake ""} $kind]
    list $m $r
}
# `array SUB name ...` (compiled as ::tcl::array::SUB name ...) works on a
# variable by name.  On a linked local, call it with the link's name; on a
# qualified literal name, as is.  Called directly (no throwaway frame), so
# frame-relative links (upvar 1) resolve in the caller's frame.
# Returns a builtin call entry, or "" (then the frame check refuses it).
proc ::tjit::analyze::ArrayCmd {P localT cmd argv} {
    if {![regexp {^(?:::)?tcl::array::(\w+)$} $cmd -> sub]} { return "" }
    set nm [lindex $argv 0]
    if {$nm eq "" || ![HasA $nm text]} { return "" }
    set name [A $nm text]
    set subst {}
    if {[string first :: $name] >= 0} {
        # qualified literal: absolute name, no substitution needed
        set abs [NsVarName [dict get $P ns] $name]
        if {$abs ne $name} { return "" }
    } else {
        set v [lsearch -exact [lmap x [dict get $P bc vars] {dict get $x name}] $name]
        if {$v < 0 || [dict get $localT $v] ni {link larray}} { return "" }
        dict set subst 0 $v
    }
    list builtin ::tcl::array::$sub obj [expr {[llength $argv] + 1}] $subst
}

# Arguments of a call out to Tcl that name variables of the tjit::proc: a
# command may read or write them through upvar (getByte data tag, binary
# scan, regexp ... -> m).  Literal words equal to a local's name, and
# NAME or NAME(..) for a linked one.  {locals {v ...} links {v ...}}
proc ::tjit::analyze::Mirrors {P localT argv} {
    set names [lmap x [dict get $P bc vars] {dict get $x name}]
    set locals {}; set links {}
    foreach w $argv {
        if {![HasA $w text]} continue
        set t [A $w text]
        set base [expr {[regexp {^([^(]+)\(} $t -> b] ? $b : $t}]
        set v [lsearch -exact $names $base]
        if {$v < 0} continue
        if {[dict get $localT $v] in {link larray}} {
            if {$v ni $links} { lappend links $v }
        } elseif {$base eq $t && $v ni $locals} {
            lappend locals $v
        }
    }
    dict create locals $locals links $links
}

# Innermost catch range containing pc: its index in the exception table, or ""
proc ::tjit::analyze::CatchAt {bc pc} {
    set best ""; set lev -1
    set i 0
    foreach e [dict get $bc exceptions] {
        if {[dict get $e type] eq "catch" && $pc >= [dict get $e from] && $pc <= [dict get $e to]
                && [dict get $e level] > $lev} {
            set best $i; set lev [dict get $e level]
        }
        incr i
    }
    return $best
}

# does a returnStk with this stack re-raise a caught exception (its options
# from pushReturnOpts)?
proc ::tjit::analyze::Rethrow {stack} {
    expr {[A [lindex $stack end-1] opts] eq "1"}
}

# the stack depth of the loop of exception range e, for a returnStk at pc
# whose break/continue goes to its targets: the depth where the range
# starts, less the options and value when the range is the returnStk
# itself (Tcl 9.1 wraps a re-raise in a loop range of its own)
proc ::tjit::analyze::LoopDepth {states e pc} {
    set d [llength [lindex [dict get $states [dict get $e from]] 0]]
    expr {[dict get $e from] == $pc ? $d - 2 : $d}
}

# the innermost exception range around pc: {catch|loop index} or ""
proc ::tjit::analyze::RangeAt {bc pc} {
    set best ""; set lev -1
    set i 0
    foreach e [dict get $bc exceptions] {
        if {$pc >= [dict get $e from] && $pc <= [dict get $e to] && [dict get $e level] > $lev} {
            set best [list [dict get $e type] $i]; set lev [dict get $e level]
        }
        incr i
    }
    return $best
}

# return -code C -level L, as Tcl's TclProcessReturn sees it (-code return:
# one level more, code ok)
proc ::tjit::analyze::NormReturn {code level} {
    if {$code == 2} { return [list 0 [expr {$level + 1}]] }
    list $code $level
}

# a linked variable passed to a command by name must be linked on every path
proc ::tjit::analyze::NeedLinked {P pc localT assigned v} {
    if {[dict get $localT $v] eq "link" && ![dict exists $assigned $v]} {
        Err $P $pc "\"[VarName $P $v]\" is passed by name where variable/global/upvar may not have linked it yet"
    }
}

# every local of the proc, as literal words for Mirrors
proc ::tjit::analyze::AllLocals {P} {
    lmap x [dict get $P bc vars] {V obj text [dict get $x name]}
}
# mirror the variables named by margs (literal words) for the call at pc:
# record them, and make the mirrored locals obj and possibly unset after it
proc ::tjit::analyze::ApplyMirrors {P pc margs {all 0}} {
    upvar 1 localT localT changed changed mirrors mirrors nullable nullable assigned assigned stack stack
    set mi [Mirrors $P $localT $margs]
    # all: names computed at run time -- variables the call creates that are
    # not locals of the proc are kept between such calls (codegen _jtdyn)
    dict set mi all $all
    if {!$all && ![llength [dict get $mi locals]] && ![llength [dict get $mi links]]} return
    dict set mirrors $pc $mi
    foreach v [dict get $mi locals] {
        SetVar $P $pc localT changed $v obj
        dict set nullable $v 1
        dict unset assigned $v
        set stack [unalias $stack $v]
    }
}

# binary scan formats known at compile time (§47): invokeStk pc ->
# {strcat PC|"" pieces {{lit TEXT}|{var V} ...}} for the calls whose words
# end in a format word (a literal, or a strcat of literals and local reads)
# and the literal variable names.  A pattern on the instructions only: the
# analysis checks that the call is `binary scan` (BinTyped).
proc ::tjit::analyze::BinFmts {bc} {
    set lits [dict get $bc lits]
    set ins {}
    foreach {pc op a} [dict get $bc ins] { lappend ins [list $pc $op $a] }
    set r {}
    set j 0
    foreach i $ins {
        lassign $i pc op a
        if {$op eq "invokeStk" && [lindex $a 0] >= 4} {
            set nn [expr {[lindex $a 0] - 3}]
            set k [expr {$j - 1}]
            set ok 1
            for {set m 0} {$m < $nn} {incr m} {
                if {[lindex $ins $k 1] ne "push"} { set ok 0; break }
                incr k -1
            }
            if {$ok} {
                lassign [lindex $ins $k] fpc fop fa
                if {$fop eq "push"} {
                    dict set r $pc [dict create strcat "" pieces [list [list lit [lindex $lits [lindex $fa 0]]]]]
                } elseif {$fop eq "strcat"} {
                    set pieces {}
                    set cnt [lindex $fa 0]
                    if {$k - $cnt < 0} { incr j; continue }
                    for {set m [expr {$k - $cnt}]} {$m < $k} {incr m} {
                        lassign [lindex $ins $m] - pop pa
                        switch -- $pop {
                            push { lappend pieces [list lit [lindex $lits [lindex $pa 0]]] }
                            loadScalar { lappend pieces [list var [lindex $pa 0]] }
                            default { set pieces ""; break }
                        }
                    }
                    if {$pieces ne ""} {
                        dict set r $pc [dict create strcat $fpc pieces $pieces]
                    }
                }
            }
        }
        incr j
    }
    return $r
}

# The fields of a binary scan format known at compile time, if every one
# can be read in C: {strcat PC fields {{cmd uns count} ...} kinds {..}
# pvar V|""}.  count: N, -1 (*), -2 (none) or {var V} (`@$pos`, V an int
# local).  kinds: the type each target gets (int double obj), "" for the
# names no field sets.  "" when the generic scan must run (jt_binscan):
# other fields, more fields than names, a target that is the data or the
# position, a format Tcl would refuse.
proc ::tjit::analyze::BinTyped {localT vf bf argv} {
    set first [dict get $vf first]
    set vars [dict get $vf vars]
    # the format as characters, with the local reads as markers
    set chars {}
    foreach p [dict get $bf pieces] {
        lassign $p kind x
        if {$kind eq "lit"} { foreach ch [split $x ""] { lappend chars $ch } } else { lappend chars [list var $x] }
    }
    set pj [lsearch -index 0 [dict get $bf pieces] var]
    set fields {}
    set n [llength $chars]
    set i 0
    set pvar ""
    while 1 {
        while {$i < $n && [lindex $chars $i] eq " "} { incr i }
        if {$i >= $n} break
        set cmd [lindex $chars $i]; incr i
        if {[llength $cmd] != 1 || [string length $cmd] != 1} { return "" }
        set uns 0
        if {[lindex $chars $i] eq "u"} { set uns 1; incr i }
        set c [lindex $chars $i]
        if {$c eq "*"} { set count -1; incr i } \
        elseif {[llength $c] == 2} {
            # a local read: only as the position of @, not followed by digits
            # (an int local is read directly; any other value from the stack
            # slot strcat left it in, checked to be decimal: BinScanTyped)
            if {$cmd ne "@" || $uns || $pvar ne ""} { return "" }
            set v [lindex $c 1]
            if {[dict get $localT $v] ni {int none obj link num}} { return "" }
            incr i
            set nx [lindex $chars $i]
            if {[llength $nx] == 2 || [string is digit -strict $nx] || $nx eq "*"} { return "" }
            set count [list var $v]; set pvar $v
        } elseif {[string is digit -strict $c]} {
            set d ""
            while {$i < $n && [llength [lindex $chars $i]] == 1 && [string is digit -strict [lindex $chars $i]]} {
                append d [lindex $chars $i]; incr i
            }
            if {[llength [lindex $chars $i]] == 2} { return "" }
            set d [string trimleft $d 0]
            if {$d eq ""} { set d 0 }
            if {[string length $d] > 15} { return "" }
            set count $d
        } else { set count -2 }
        lappend fields [list $cmd $uns $count]
    }
    set kinds {}
    foreach f $fields {
        lassign $f cmd uns count
        switch -- $cmd {
            c - s - S - t - i - I - n - w - W - m {
                if {$count != -2} { return "" }
                if {$uns && $cmd in {w W m}} { return "" }
                lappend kinds int
            }
            f - r - R - d - q - Q { if {$count != -2} { return "" }; lappend kinds double }
            a - A - C { lappend kinds obj }
            x - X - @ { if {$cmd eq "@" && $count eq "-2"} { return "" } }
            default { return "" }
        }
    }
    if {[llength $kinds] > [llength $vars]} { return "" }
    while {[llength $kinds] < [llength $vars]} { lappend kinds "" }
    # the data and the position are read while the targets are set
    set dsrc [A [lindex $argv $first-2] src]
    foreach v $vars k $kinds {
        if {$k ne "" && $v >= 0 && ($v eq $dsrc || $v eq $pvar)} { return "" }
    }
    dict create strcat [dict get $bf strcat] fields $fields kinds $kinds pvar $pvar piece $pj
}

# regexp/regsub called in value form (FrameCheck {vform cmd first indices}):
# argv the words after the command, nextOp the instruction after the call.
# Returns {cmd regexp|regsub first i indices 0|1 vars {local|-1 ...}} -- -1:
# a name that is no local of the proc, set in the call's frame and gone with
# it -- or "" when the names are not all plain variables (mirrored then).
# regsub's count must be discarded: its value form returns the string.
proc ::tjit::analyze::VForm {P localT fc argv nextOp} {
    lassign $fc - cmd first ind
    if {$cmd eq "regsub" && [lindex $nextOp 0] ne "pop"} { return "" }
    foreach w $argv { if {[HasA $w expand]} { return "" } }
    set names [lmap x [dict get $P bc vars] {dict get $x name}]
    set vars {}
    foreach w [lrange $argv $first end] {
        if {![HasA $w text]} { return "" }
        set t [A $w text]
        if {[string match *::* $t] || [string match *(* $t]} { return "" }
        set v [lsearch -exact $names $t]
        if {$v >= 0 && [dict get $localT $v] in {link larray}} { return "" }
        lappend vars $v
    }
    dict create cmd $cmd first $first indices $ind vars $vars
}

# eval/subst: the locals a script may use -- the identifiers of literal
# words, or every local when a word is computed
proc ::tjit::analyze::ScriptNames {P argv} {
    set names {}
    foreach w $argv {
        if {![HasA $w text]} {
            return [lmap x [dict get $P bc vars] {V obj text [dict get $x name]}]
        }
        lappend names {*}[regexp -all -inline {[A-Za-z_][A-Za-z0-9_]*} [A $w text]]
    }
    lmap n [lsort -unique $names] { V obj text $n }
}

# tjit::tcl ?varNames? script: the variables to mirror, as literal words for
# Mirrors -- the listed names, or every identifier of the script
proc ::tjit::analyze::EscapeHatchNames {P pc argv} {
    if {[llength $argv] == 2} {
        set nl [lindex $argv 0]
        if {![HasA $nl text]} { Err $P $pc "tjit::tcl: the variable names must be a literal list" }
        set names [A $nl text]
    } else {
        set sc [lindex $argv end]
        if {![HasA $sc text]} { Err $P $pc "tjit::tcl: with a computed script, list the variables it uses (tjit::tcl {names} \$script)" }
        set names [lsort -unique [regexp -all -inline {[A-Za-z_][A-Za-z0-9_]*} [A $sc text]]]
    }
    lmap n $names { V obj text $n }
}

# absolute name of a namespace variable named in proc namespace ns
proc ::tjit::analyze::NsVarName {ns name} {
    if {[string match ::* $name]} { return $name }
    if {$ns eq "::"} { return ::$name }
    # relative qualified names (a::b) are relative to the proc's namespace
    # only (Tcl 9 does not fall back to the global namespace for variables)
    return ${ns}::$name
}
# Parameters a procedure links into its caller's frame by name (upvar 1
# $p v, upvar $p v; p never assigned), when every frame-relative construct
# of its bytecode is such an upvar: {p ...} sorted, or "" (not callable with
# references: uplevel, upvar with a computed name, tailcall, none at all).
# Direct callers pass, for each such parameter, where the variable it names
# lives (codegen RefArgs / JtRef).
proc ::tjit::analyze::RefParams {P} {
    set bc [dict get $P bc]
    set lits [dict get $bc lits]
    set np [llength [dict get $P sig params]]
    if {[dict get $P sig variadic]} { return "" }
    set ins {}
    foreach {pc op a} [dict get $bc ins] { lappend ins [list $op $a] }
    set refs {}
    set n [llength $ins]
    for {set j 0} {$j < $n} {incr j} {
        lassign [lindex $ins $j] op a
        switch -- $op {
            upvar {
                # push LEVEL (loadScalar NAME upvar V)*: the level below the names
                lassign [lindex $ins $j-1] nop na
                set k [expr {$j - 2}]
                while {$k > 0 && [lindex $ins $k 0] eq "upvar"} { incr k -2 }
                lassign [lindex $ins $k] lop la
                if {$lop ne "push"} { return "" }
                set lev [lindex $lits [lindex $la 0]]
                if {$lev in {#0 0}} continue
                if {$lev ne "1" || $nop ne "loadScalar" || [lindex $na 0] >= $np} { return "" }
                lappend refs [lindex $na 0]
            }
            invokeStk {
                set m [lindex $a 0]
                lassign [lindex $ins $j-$m] w0op w0a
                if {$w0op ne "push"} continue
                set cmd [string trimleft [lindex $lits [lindex $w0a 0]] :]
                if {$cmd in {uplevel tailcall}} { return "" }
                if {$cmd ne "upvar"} continue
                # upvar ?level? other my ...: each word one instruction
                set words {}
                for {set k [expr {$j - $m + 1}]} {$k < $j} {incr k} {
                    lassign [lindex $ins $k] wop wa
                    switch -- $wop {
                        push { lappend words [list lit [lindex $lits [lindex $wa 0]]] }
                        loadScalar { lappend words [list var [lindex $wa 0]] }
                        default { return "" }
                    }
                }
                if {[llength $words] % 2} {
                    lassign [lindex $words 0] lk lev
                    if {$lk ne "lit" || $lev ni {1 #0 0}} { return "" }
                    set words [lrange $words 1 end]
                    if {$lev in {#0 0}} continue
                }
                foreach {o my} $words {
                    lassign $o ok ov
                    if {$ok ne "var" || $ov >= $np || [lindex $my 0] ne "lit"} { return "" }
                    lappend refs $ov
                }
            }
            uplevel - tailcall - tailcallList { return "" }
            invokeReplace {
                set cmd [string trimleft [lindex $lits [lindex [lindex $ins $j-1] 1 0]] :]
                if {$cmd in {uplevel upvar tailcall}} { return "" }
            }
        }
    }
    if {![llength $refs]} { return "" }
    set refs [lsort -integer -unique $refs]
    # the names must be the values the caller passed
    foreach {pc op a} [dict get $bc ins] {
        if {$op in {loadScalar existScalar}} continue
        set v [LinkVarOf $op $a]
        if {$v ne "" && $v in $refs} { return "" }
        if {$op in {dictSet dictUnset dictIncrImm dictLappend dictAppend} && [lindex $a end] in $refs} { return "" }
        if {$op in {dictUpdateStart dictUpdateEnd dictRecombineImm} && [lindex $a 0] in $refs} { return "" }
        if {$op eq "dictExpand"} { return "" }
    }
    dict for {spc d} [foreaches $bc] {
        foreach v [concat {*}[dict get $d lists]] { if {$v in $refs} { return "" } }
    }
    return $refs
}

# the reference parameters of the procedure being analysed (a variant: of
# its procedure)
proc ::tjit::analyze::MyRefParams {P} {
    variable refParams
    dict getdef $refParams [lindex [split [dict get $P fq] %] 0] {}
}
# where each variable passed to a reference parameter of tgt lives: param
# index -> {local V} (a local of the caller: its slot) | {link V} | {arr V}
# (a Tcl variable: the name it holds) | {name} (a qualified name: itself)
# | {tmp} (no variable of the caller: a slot for the call)
proc ::tjit::analyze::RefArgs {P pc tgt argv} {
    variable refParams
    upvar 1 localT localT
    set names [lmap x [dict get $P bc vars] {dict get $x name}]
    set refs {}
    foreach k [dict get $refParams $tgt] {
        if {$k >= [llength $argv]} { dict set refs $k tmp; continue }
        set w [lindex $argv $k]
        if {[HasA $w expand]} { Err $P $pc "{*} in a call to $tgt, which links its arguments by name" }
        if {![HasA $w text]} {
            Err $P $pc "$tgt links argument [expr {$k + 1}] by name (upvar), and the name is computed here; a tjit::proc can pass its variables by literal name only"
        }
        set t [A $w text]
        if {[string first :: $t] >= 0} { dict set refs $k name; continue }
        if {[string first ( $t] >= 0} {
            Err $P $pc "$tgt links argument [expr {$k + 1}] by name (upvar): an array element "$t" of a tjit::proc cannot be passed by name"
        }
        set v [lsearch -exact $names $t]
        if {$v < 0} { dict set refs $k tmp; continue }
        switch -- [dict get $localT $v] {
            link { dict set refs $k [list link $v] }
            larray { dict set refs $k [list arr $v] }
            default { dict set refs $k [list local $v] }
        }
    }
    return $refs
}

# does a proc body use upvar into its caller's frame (level 1, or no level)?
proc ::tjit::analyze::FrameRel {body} {
    # upvar #N and upvar 0 (a qualified name: the same as #0) do not
    regexp {(?:^|[\s;\[\{])(?:upvar\s+(?!#|0\s)|uplevel\s+(?!#))} $body
}
# link local v at pc: {mode data} (see codegen::LinkC)
proc ::tjit::analyze::Link {P pc localTVar changedVar assignedVar callsVar v how} {
    upvar 1 $localTVar localT $changedVar changed $assignedVar assigned $callsVar calls
    set old [dict get $localT $v]
    if {$old eq "larray"} { set old none }      ;# an array that is linked, not local
    if {$old ni {none link}} {
        Err $P $pc "variable \"[VarName $P $v]\" is used as a local variable before being linked (variable/global/upvar)"
    }
    if {$old eq "none"} { dict set localT $v link; set changed 1 }
    dict set assigned $v 1
    dict set calls $pc [list link $v {*}$how]
}

# ---------------------------------------------------------------- values
proc ::tjit::analyze::V {kind args} { list $kind [dict create {*}$args] }
proc ::tjit::analyze::K {v} { lindex $v 0 }
proc ::tjit::analyze::A {v key} { dict getdef [lindex $v 1] $key "" }
proc ::tjit::analyze::HasA {v key} { dict exists [lindex $v 1] $key }

proc ::tjit::analyze::Err {P pc msg} {
    set where [expr {$pc < 0 ? {} : [::tjit::frontend::where [dict get $P bc] {*}$pc]}]
    set text "tjit::proc [dict get $P fq]: $msg"
    if {[llength $where]} {
        lassign $where line script
        if {[string length $script] > 70} { set script "[string range $script 0 66]..." }
        append text "\n    at line $line: $script"
    }
    return -code error -level 2 -errorcode {TJIT COMPILE} $text
}

# literal -> abstract value (keeps the source text)
proc ::tjit::analyze::classify {s} {
    if {[string is wideinteger -strict $s]} { return [V int text $s] }
    if {[string is entier -strict $s]}      { return [V big text $s] }
    if {[string is double -strict $s] && ![string match -nocase *nan* $s]} { return [V double text $s] }
    return [V obj text $s]
}

# Tcl index syntax -> {abs N} | {end K} (end+K) | "" if not a constant index
proc ::tjit::analyze::parseIndex {s} {
    if {[string index $s 0] eq "."} { set s [string range $s 1 end] }
    if {[regexp {^([-+]?\d+)$} $s -> n]} { return [list abs [expr {$n}]] }
    if {$s eq "end"} { return {end 0} }
    if {[regexp {^end([-+]\d+)$} $s -> k]} { return [list end [expr {$k}]] }
    if {[regexp {^([-+]?\d+)([-+])(\d+)$} $s -> a op b]} { return [list abs [expr "$a $op $b"]] }
    return ""
}

proc ::tjit::analyze::Show {v} {
    if {[HasA $v text]} { return "\"[A $v text]\"" }
    switch -- [K $v] { obj { return "a string" } char { return "a char" } default { return [K $v] } }
}

# merge of two stack values at a join point
proc ::tjit::analyze::join {P pc a b what} {
    if {$a eq $b} { return $a }
    set ka [K $a]; set kb [K $b]
    if {$ka eq "none"} { return $b }
    if {$kb eq "none"} { return $a }
    if {$ka ne $kb} {
        if {$ka in {int double num} && $kb in {int double num}} { return [V num] }
        # a number or char and a string: a string (boxed on the edge)
        if {$ka in {int double num char obj} && $kb in {int double num char obj}} { return [V obj] }
        return [V junk]
    }
    set attrs {}
    foreach key {text src rec} {
        if {[HasA $a $key] && [HasA $b $key] && [A $a $key] eq [A $b $key]} { dict set attrs $key [A $a $key] }
    }
    return [list $ka $attrs]
}

# merge of variable kinds
proc ::tjit::analyze::joinVar {P pc old new name} {
    if {$old eq $new || $new eq "none"} { return $old }
    if {($old in {link larray} || $new in {link larray}) && $old ne "none"} {
        Err $P $pc "variable \"$name\" is linked to a Tcl variable (variable/global/upvar): only set, incr, append, lappend, unset, info exists and array elements work on it"
    }
    if {$old eq "none"} { return $new }
    set pair [lsort [list $old $new]]
    if {$pair eq {char obj}} { return obj }
    # int and double: decided at run time
    if {$old in {int double num} && $new in {int double num}} { return num }
    # numbers and strings: the variable holds strings, numbers are formatted
    if {$old in {char obj int double num} && $new in {char obj int double num}} { return obj }
    Err $P $pc "variable \"$name\" mixes $old and $new"
}

proc ::tjit::analyze::needNum {P pc v what} {
    switch -- [K $v] {
        int - double - none - num { return [K $v] }
        big  { Err $P $pc "integer literal [A $v text] does not fit in 64 bits" }
        junk { Err $P $pc "$what: value has different kinds on different paths (e.g. if without else)" }
        char - obj { return num }
        default { Err $P $pc "$what: unexpected value [K $v]" }
    }
}

proc ::tjit::analyze::needInt {P pc v what} {
    set t [needNum $P $pc $v $what]
    if {$t eq "double"} { Err $P $pc "$what requires integer operands (got double)" }
    return $t
}

# any value usable as a string (numbers are formatted, chars boxed)
proc ::tjit::analyze::needStr {P pc v what} {
    switch -- [K $v] {
        int - double - char - obj - none - num { return [K $v] }
        big  { Err $P $pc "integer literal [A $v text] does not fit in 64 bits" }
        junk { Err $P $pc "$what: value has different kinds on different paths (e.g. if without else)" }
        default { Err $P $pc "$what: unexpected value [K $v]" }
    }
}

# index operand: int value or constant index text
proc ::tjit::analyze::needIndex {P pc v what} {
    switch -- [K $v] {
        int - none - num { return }
        obj {
            # a constant index, or any string: parsed at run time (jt_index)
            return
        }
        double {
            if {[HasA $v text] && [parseIndex [A $v text]] ne ""} return
        }
    }
    Err $P $pc "$what: index must be an integer or a constant like end-1 (got [Show $v])"
}

# map a declared signature type to a value kind
proc ::tjit::analyze::vtype {t} {
    switch -- $t {
        bool { return int }
        string - bytes - list - dict - obj { return obj }
        default { return [expr {[string match ::* $t] ? "obj" : $t}] }
    }
}

# a tjit::net call that compiles to a direct C call: {net SUB FLAGS}, or ""
# (the command, which reports bad arguments): the argument count right,
# recv's variable a literal name, the options literal
proc ::tjit::analyze::NetForm {sub argv} {
    set n [llength $argv]
    switch -- $sub {
        recv {
            if {$n < 4 || ![HasA [lindex $argv 1] text] || [string match *::* [A [lindex $argv 1] text]]} { return "" }
            set allowed {-peek -dontwait -grow}
        }
        send { if {$n < 4} { return "" }; set allowed {-peek -dontwait} }
        sendall { if {$n < 2 || $n > 4} { return "" }; set allowed {} }
        sendfile { if {$n != 4} { return "" }; set allowed {} }
    }
    set fl 0
    foreach w [lrange $argv 4 end] {
        set x [expr {[HasA $w text] ? [lsearch -exact $allowed [A $w text]] : -1}]
        # -peek is not an option of send: the command reports it
        if {$x < 0 || ($sub eq "send" && $x == 0)} { return "" }
        set fl [expr {$fl | (1 << $x)}]
    }
    list net $sub $fl
}

# Resolve a command used in an invokeStk:
#   {mathfunc NAME}   built-in math function, compiled inline
#   {call FQ}         tjit::proc of the same module: direct C call
#   {xcall FQ}        tjit::proc of another module: through its Tcl command
#   {escape NAME}     any other command: Tcl_EvalObjv (NAME "" if computed)
#   {escape NAME "" FQ}  one that only uses its arguments' values (Frameless):
#                     called by its full name FQ, with no frame pushed
proc ::tjit::analyze::resolve {P pc name registry argv} {
    if {[regexp {^(?:::)?tcl::mathfunc::(\w+)$} $name -> fn]} {
        variable float1; variable float2
        if {$fn in $float1 || $fn in $float2 || $fn in {int double entier wide round bool abs min max}} {
            return [list mathfunc $fn]
        }
        # rand(), srand(), isqrt()...: Tcl's own (user-defined ones too)
        return [list escape ::tcl::mathfunc::$fn]
    }
    if {$name eq "switch"} {
        Err $P $pc "this switch was not compiled by Tcl (patterns with backslash escapes such as \"\\t\", given as separate words or with -matchvar/-indexvar); put the patterns and bodies in one braced list, or use if/elseif"
    }
    set ns [dict get $P ns]
    if {[string match ::* $name]} {
        set cands [list $name]
    } else {
        set cands [list [expr {$ns eq "::" ? "::$name" : "${ns}::$name"}] "::$name"]
        if {[lindex $cands 0] eq [lindex $cands 1]} { set cands [lrange $cands 0 0] }
    }
    foreach c $cands {
        # a C function (tjit::ffi::func): called directly
        if {[dict exists $::tjit::ffi::byName $c]} { return [list ffi [dict get $::tjit::ffi::byName $c]] }
        # what the resolution saw, for the compile cache to check later
        variable deps
        dict set deps $c [::tjit::DepState $c]
        if {[dict exists $registry $c]} {
            variable refParams
            set same [expr {[dict get $registry $c module] eq [dict get $P module]}]
            if {[FrameRel [dict get $registry $c sig body]] && !($same && [dict exists $refParams $c])} {
                Err $P $pc "$c uses upvar into its caller's frame, and a tjit::proc has no Tcl frame to give it (its variables live in C); [expr {$same ? {name the variable by a parameter (upvar 1 $nameVar v)} : {put it in the same module (-module)}}], call it from Tcl code, or pass and return values"
            }
            if {$same} { return [list call $c] }
            Strict $P $pc "call to tjit::proc $c of another module"
            return [list xcall $c]
        }
        if {[llength [info commands $c]]} {
            # typed vectors (§53): get/len/set/push compiled inline
            if {[namespace origin $c] eq "::tjit::data::vec" && [llength $argv]
                    && [HasA [lindex $argv 0] text] && [A [lindex $argv 0] text] in {get len set push bytes find search}} {
                set vsub [A [lindex $argv 0] text]
                set vn [expr {$vsub in {set push} && [llength $argv] > 1 && [HasA [lindex $argv 1] text]
                    ? [A [lindex $argv 1] text] : ""}]
                # set/push on a qualified variable: the command, in Tcl
                if {![string match *::* $vn]} { return [list vec $vsub] }
            }
            # the constructors of a record (§60)
            if {[dict exists $::tjit::rec::records [namespace origin $c]] && [llength $argv]
                    && [HasA [lindex $argv 0] text] && [A [lindex $argv 0] text] in {new from}} {
                return [list rec [A [lindex $argv 0] text] [namespace origin $c] $c]
            }
            # tjit::net (§55): direct C calls to libjtmir's functions
            if {[regexp {^::tjit::net::(recv|send|sendall|sendfile)$} [namespace origin $c] -> nsub]} {
                set nres [NetForm $nsub $argv]
                if {$nres ne ""} { return $nres }
            }
            break
        }
    }
    set fc [FrameCheck $P $pc $name $argv]
    # the value form calls the builtin: not a command of the namespace
    set vcmd [expr {[lindex $fc 1] eq "binscan" ? "binary" : [lindex $fc 1]}]
    if {[lindex $fc 0] eq "vform" && $c ni [list ::$vcmd ::tcl::binary::scan]} { set fc "" }
    Strict $P $pc "call out to Tcl command \"$name\""
    if {$fc eq ""} {
        set fq [Frameless $cands $argv]
        if {$fq ne ""} { return [list escape $name "" $fq] }
    }
    return [list escape $name $fc]
}

# Commands that only use the values of their arguments -- no variable, no
# namespace, no script of the caller -- need no frame of the proc's
# namespace to run in: called by their full name, directly (jt_escape), not
# through jt_call_ns.  The name as resolved now (cands: the candidates of
# resolve), or "" if it is not one of them.
proc ::tjit::analyze::Frameless {cands argv} {
    set fq ""
    foreach c $cands { if {[llength [info commands $c]]} { set fq [namespace origin $c]; break } }
    if {$fq eq ""} { return "" }
    if {[dict exists $::tjit::rec::records $fq]} { return $fq }
    set sub [expr {[llength $argv] && [HasA [lindex $argv 0] text] ? [A [lindex $argv 0] text] : "?"}]
    set lit [lmap a $argv {expr {[HasA $a text] ? [A $a text] : "?"}}]
    switch -glob -- $fq {
        ::tcl::string::* - ::tcl::encoding::convertto - ::tcl::encoding::convertfrom
        - ::format - ::join - ::split - ::concat - ::list - ::lrange - ::lreverse - ::lrepeat
        - ::llength - ::lindex - ::linsert - ::lreplace - ::lsearch
        - ::tcl::clock::milliseconds - ::tcl::clock::microseconds - ::tcl::clock::seconds - ::tcl::clock::clicks
        - ::tcl::dict::get - ::tcl::dict::exists - ::tcl::dict::getdef - ::tcl::dict::keys - ::tcl::dict::values
        - ::tcl::dict::size - ::tcl::dict::create - ::tcl::dict::merge - ::tcl::dict::remove - ::tcl::dict::replace {
            return $fq
        }
        ::scan {
            # without variable names (those are mirrored, never here)
            if {[llength $argv] == 2} { return $fq }
        }
        ::lsort {
            # a -command runs a script, named in the caller's namespace
            if {"?" ni [lrange $lit 0 end-1] && "-command" ni $lit} { return $fq }
        }
        ::tjit::data::vec {
            # the value forms (set, push, fill, resize name a variable)
            if {$sub in {new from get len type list bytes frombytes find search}} { return $fq }
        }
    }
    return ""
}

proc ::tjit::analyze::Strict {P pc what} {
    if {[dict get $P sig options strict]} {
        Err $P $pc "$what is not allowed with -strict"
    }
}

# Commands that read or write variables of the calling frame, or evaluate
# scripts in it, cannot be called out of a tjit::proc: its variables live in
# C, not in a Tcl frame.  Value-only forms are allowed.
proc ::tjit::analyze::FrameCheck {P pc name argv} {
    # Tcl compiles ensemble subcommands straight to their implementation:
    # `info vars` arrives as ::tcl::info::vars with the subcommand dropped
    set isEns 0
    if {[regexp {^(?:::)?tcl::(\w+)::(\w+)$} $name -> ens sub]} {
        set name $ens
        set argv [linsert $argv 0 [V obj text $sub]]
        set isEns 1
    }
    set cmd [namespace tail $name]
    if {$name ni [list $cmd ::$cmd]} return     ;# a namespaced command, not the builtin
    set lit [lmap a $argv {expr {[HasA $a text] ? [list [A $a text]] : "?"}}]
    set sub [lindex $lit 0 0]
    # words after leading options
    set rest $lit
    while {[llength $rest] && [string match -* [lindex $rest 0 0]] && [lindex $rest 0] ne "?"} {
        if {[lindex $rest 0 0] eq "--"} { set rest [lrange $rest 1 end]; break }
        # regexp/regsub -start takes a value
        set skip [expr {$cmd in {regexp regsub} && [lindex $rest 0 0] eq "-start" ? 2 : 1}]
        set rest [lrange $rest $skip end]
    }
    set opts [lrange $lit 0 end-[llength $rest]]
    set bad ""
    switch -- $cmd {
        set - unset - incr - append - lappend - lassign - lset {
            # called as commands: the variable names are computed; every
            # local is mirrored into the call's frame
            return all
        }
        upvar - global
        - catch - try - if - while - for - foreach - lmap - array
        - trace - vwait - expr - time - timerate - tailcall {
            set bad "\"$cmd\" works on variables or scripts of the calling frame"
        }
        dict {
            # on a variable named by a literal: the variable is mirrored
            # (the forms Tcl compiles to opcodes are native)
            if {$sub in {incr lappend append unset set} && [lindex $lit 1] ne "?"} { return "" }
            if {$sub in {incr lappend append unset set}} { return all }
            # dict filter by key or value: a value form
            if {$sub eq "filter" && [lindex $lit 2] ne "?" && [lindex $lit 2 0] in {key value}} { return "" }
            # forms that run a script or name variables, called as commands
            # (Tcl compiles the literal ones): every local is mirrored
            if {$sub in {filter for map update with}} { return all }
            if {$sub ni {get create exists keys values size merge remove replace info getdef getwithdefault}} {
                set bad "\"dict $sub\" works on a variable or a script; use the value forms (dict replace, dict merge, dict remove...) and set the result"
            }
        }
        regexp - regsub - scan - gets - binary {
            # commands that write variables named by their arguments: the
            # named locals are mirrored into the call's frame (codegen
            # Escape), which needs the names to be literals
            set names [switch -- $cmd {
                regexp { expr {[lsearch $opts -inline] < 0 ? [lrange $rest 2 end] : {}} }
                regsub { lrange $rest 3 3 }
                scan   { lrange $rest 2 end }
                gets   { lrange $lit 1 1 }
                binary { expr {$sub eq "scan" ? [lrange $lit 3 end] : {}} }
            }]
            # computed names: every local is mirrored
            if {"?" in $names} { return all }
            # binary scan: the runtime's own scan returns the values, which
            # are set into the locals in C (analysis VForm) -- no frame
            if {$cmd eq "binary" && $sub eq "scan" && [llength $lit] >= 3} {
                return [list vform binscan [expr {$isEns ? 2 : 3}] 0]
            }
            # regexp/regsub with the options spelled out (-command: its
            # prefix resolves in the caller's namespace) and the words
            # after them known: the value form (regexp -inline, regsub
            # without varName) can be called instead, and the variables set
            # from its result in C (analysis VForm) -- no frame, no mirrors
            if {$cmd in {regexp regsub} && ("--" in $opts || [lindex $rest 0] ne "?")} {
                set known [dict get {
                    regexp {-all -about -indices -inline -expanded -line -linestop -lineanchor -nocase -start --}
                    regsub {-all -expanded -line -linestop -lineanchor -nocase -start --}
                } $cmd]
                set ok 1; set skip 0
                foreach o $opts {
                    if {$skip} { set skip 0; continue }
                    if {[lindex $o 0] ni $known} { set ok 0 }
                    if {[lindex $o 0] eq "-start"} { set skip 1 }
                }
                set first [expr {[llength $opts] + ($cmd eq "regexp" ? 2 : 3)}]
                if {$ok && $cmd eq "regexp" && [llength $rest] >= 2
                        && !("-all" in $opts || "-inline" in $opts || "-about" in $opts)} {
                    return [list vform regexp $first [expr {"-indices" in $opts}]]
                }
                if {$ok && $cmd eq "regsub" && [llength $rest] == 4} {
                    return [list vform regsub $first 0]
                }
            }
        }
        info {
            if {$sub in {exists locals vars level frame default args body}} {
                set bad "\"info $sub\" inspects the calling frame, which a tjit::proc does not have"
            }
        }
        namespace {
            if {$sub eq "upvar"} { set bad "\"namespace upvar\" creates local variables" }
        }
    }
    if {$bad ne ""} { Err $P $pc "$bad (tjit::proc variables live in C, not in a Tcl frame)" }
    return ""
}

proc ::tjit::analyze::mathfunc {P pc fn argv} {
    variable float1; variable float2
    set n [llength $argv]
    set arity [expr {$fn in {min max} ? "1+" : $fn in $float2 ? 2 : 1}]
    if {($arity eq "1+" && $n < 1) || ($arity ne "1+" && $n != $arity)} {
        Err $P $pc "wrong # args to math function ${fn}() (expected $arity, got $n)"
    }
    # int() and double() also convert strings (Tcl semantics, checked at run time)
    if {$fn in {int double} && [K [lindex $argv 0]] in {obj char}} {
        return [V [expr {$fn eq "int" ? "int" : "double"}]]
    }
    set types [lmap a $argv {needNum $P $pc $a "argument of ${fn}()"}]
    set t [lindex $types 0]
    switch -- $fn {
        double { return [V double] }
        int - entier - wide - round - bool { return [V int] }
        abs { return [V $t] }
        min - max {
            set r none
            foreach a $types {
                if {$a eq "none"} continue
                if {$r ne "none" && $a ne $r} { set r num; continue }
                set r $a
            }
            return [V $r]
        }
        default {
            if {$fn in $float1 || $fn in $float2} { return [V double] }
            Err $P $pc "math function ${fn}() is not supported"
        }
    }
}

# Stack values aliasing variable v become owned copies (v is being modified)
proc ::tjit::analyze::unalias {stack v} {
    lmap x $stack {
        if {[HasA $x src] && [A $x src] == $v} { list [K $x] [dict remove [lindex $x 1] src] } else { set x }
    }
}

# Foreach descriptors from the aux data: startPc -> dict {lists stepPc bodyPc}
proc ::tjit::analyze::foreaches {bc} {
    set r {}
    foreach {pc op a} [dict get $bc ins] {
        if {$op ne "foreach_start"} continue
        set aux [lindex [dict get $bc aux] [lindex $a 0]]
        set off [dict get $aux jumpOffset]
        set step [expr {$pc + 5 - $off}]
        dict set r $pc [dict create lists [dict get $aux assign] stepPc $step bodyPc [expr {$step + $off}]]
    }
    return $r
}

# Analyse one proc once.  Returns dict:
#   localT   idx -> int|double|char|obj|none
#   states   pc -> {stack assigned}   entry state (reachable pcs only)
#   outs     pc -> stack after the instruction (before merging into successors)
#   calls    pc -> {mathfunc fn} | {call fq}
#   incrInit pcs where an incr creates the variable
#   rets     list of returned kinds (int|double|char|obj|void|junk|none)
#   targets  jump target pcs
#   preds    pc -> {pred 1 ...}  the instructions that go on at pc
#   ucache   vars whose unicode representation is used for indexing
#   fe       foreach descriptors (see foreaches)
proc ::tjit::analyze::once {P localT registry retTypes} {
    variable intOnly; variable arith; variable compare; variable friendly; variable classes
    variable access
    set bc [dict get $P bc]
    set ops [::tjit::frontend::supported]
    set lits [dict get $bc lits]
    set fe [foreaches $bc]
    set stepOf {}
    dict for {spc d} $fe { dict set stepOf [dict get $d stepPc] $spc }
    set binFmts [BinFmts $bc]

    set byPc {}; set next {}; set prev ""
    foreach {pc op a} [dict get $bc ins] {
        dict set byPc $pc [list $op $a]
        if {$prev ne ""} { dict set next $prev $pc }
        set prev $pc
    }
    set nparams [llength [dict get $P sig params]]
    set assigned0 {}
    for {set i 0} {$i < $nparams} {incr i} { dict set assigned0 $i 1 }

    # locals used with array operations are local arrays (§23), decided up
    # front so that every use (e.g. passed by name) sees them as arrays; a
    # variable/upvar link found later takes precedence
    foreach {apc aop aa} [dict get $bc ins] {
        set av [LinkVarOf $aop $aa]
        if {$av ne "" && [dict get $localT $av] eq "none"
                && ([dict exists $access $aop] && [lindex [dict get $access $aop] 2] || $aop in {arrayExistsImm arrayMakeImm})} {
            dict set localT $av larray
            set changed 1
        }
    }
    set states [dict create 0 [list {} $assigned0]]
    set work {0}
    set calls {}; set incrInit {}; set rets {}; set targets {}; set outs {}; set ucache {}; set preds {}
    # exits: the codes other than ok/error the procedure's caller may get,
    # {code level}: level 0, the code itself; level > 0, TCL_RETURN with
    # that many levels left.  abn: pc of a direct call that may get one ->
    # catch (caught by the enclosing catch) | out
    variable exitsOf
    set exits {}; set abn {}
    set nullable {}; set checks {}  ;# locals that may be unset; reads that check
    set unlinked {}                 ;# accesses to a link that may not be linked yet
    # records (§60): variable -> the record type of every value it is given,
    # or * (others too); kept between the rounds, as localT is
    variable recTs; variable curRec; variable recErrs {}
    set recKey [dict getdef $P variant [dict get $P fq]]
    set curRec [dict getdef $recTs $recKey {}]
    for {set i 0} {$i < $nparams} {incr i} {
        set pt [dict get [lindex [dict get $P sig params] $i] type]
        if {![dict exists $curRec $i]} { dict set curRec $i [expr {[string match ::* $pt] ? $pt : "*"}] }
    }
    set iters {}                    ;# temporaries holding a dict for iteration
    set mirrors {}                  ;# pc -> {locals {v ..} links {v ..}} (Mirrors)
    set changed 0

    while {[llength $work]} {
        set work [lassign $work pc]
        lassign [dict get $states $pc] stack assigned
        lassign [dict get $byPc $pc] op a
        # lset of a local list stored back at once (`lset s $i $v`): the list
        # is changed in place when the variable holds the only reference
        set lst [lindex $stack end]
        set nx [dict getdef $next $pc ""]
        if {$op eq "lsetList" && [HasA $lst src] && $nx ne ""
                && [dict get $byPc $nx] eq [list storeScalar [list [A $lst src]]]
                && [dict exists $assigned [A $lst src]] && [dict get $localT [A $lst src]] eq "obj"} {
            set v [A $lst src]
            needStr $P $pc [lindex $stack end-1] "value of lset"
            if {[K [lindex $stack end-2]] ne "int"} { needStr $P $pc [lindex $stack end-2] "index of lset" }
            dict set calls $pc [list lsetvar $v]
            SetRec changed $v *
            set stack [unalias [lrange $stack 0 end-3] $v]
            lappend stack [V obj src $v]
            set op lsetvar
        } elseif {$op in {dictGet dictExists dictGetDef} && [set ro [RecGet $pc $op $a $stack]] ne ""} {
            # a field of a record (§60)
            dict set calls $pc [lindex $ro 0]
            set stack [lrange $stack 0 end-[lindex $ro 0 2]]
            lappend stack [lindex $ro 1]
            set op fallback
        } elseif {$op ni $ops && [set fb [Fallback $op $a]] ne ""} {
            lassign $fb npop fcmd frt
            Strict $P $pc "\"$op\" (no C translation yet, runs $fcmd)"
            if {$npop > 0} {
                foreach w [lrange $stack end-[expr {$npop-1}] end] { needStr $P $pc $w "argument of $fcmd" }
                set stack [lrange $stack 0 end-$npop]
            }
            dict set calls $pc [list builtin $fcmd $frt $npop]
            lappend stack [V $frt]
            set op fallback
        } elseif {$op ni $ops} {
            if {[dict exists $friendly $op]} {
                Err $P $pc "[dict get $friendly $op] is not supported yet"
            }
            Err $P $pc "bytecode operation \"$op\" is outside the supported subset"
        }
        set top [lindex $stack end]
        set lv [LinkVarOf $op $a]
        if {$op in {variable upvar nsupvar}} {
            set v [lindex $a 0]
            set name $top
            needStr $P $pc $name "$op name"
            switch -- $op {
                variable {
                    if {[HasA $name text]} {
                        set how [list abs [NsVarName [dict get $P ns] [A $name text]]]
                    } else {
                        # variable ::ns::${x}::name: made absolute at run time
                        set how [list rel [dict get $P ns]]
                    }
                }
                upvar {
                    set lev [lindex $stack end-1]
                    set lt [expr {[HasA $lev text] ? [A $lev text] : "?"}]
                    if {$lt ni {1 #0 0}} {
                        Err $P $pc "upvar level $lt: a tjit::proc supports levels 1 and #0 only"
                    }
                    set how [dict get {#0 global 1 frame 0 zero} $lt]
                }
                nsupvar {
                    set nsv [lindex $stack end-1]
                    if {[HasA $nsv text] && [HasA $name text]} {
                        set how [list abs [NsVarName [NsVarName [dict get $P ns] [A $nsv text]] [A $name text]]]
                    } else {
                        set how ns
                    }
                }
            }
            Link $P $pc localT changed assigned calls $v $how
            # upvar 1 $param v in a procedure called with references: the
            # variable its caller passed for that parameter (codegen LinkC)
            if {$how eq "frame" && [HasA $name src] && [A $name src] in [MyRefParams $P]} {
                dict set calls $pc [list link $v frame "" [A $name src]]
            }
            set stack [lrange $stack 0 end-1]
            set op linked
        } elseif {$lv ne "" && [dict get $localT $lv] eq "none"
                  && ([lindex [dict get $access $op] 2] || $op in {arrayExistsImm arrayMakeImm})} {
            # first array operation on a local: a local array (§23)
            dict set localT $lv larray
            set changed 1
            set work [linsert $work 0 $pc]
            continue
        } elseif {[IsStkAccess $op] && [StkComputed $op $stack]} {
            # access by a computed name (set $n v, $n through set $n, incr $n,
            # info exists $n, unset $n): the Tcl command, with every local
            # mirrored into its frame (it may name one of them)
            variable access
            lassign [dict get $access $op] kind stk key val
            lassign [AccessShape $op] m rk
            if {$key || $kind ni {get set incrImm incr append lappend exists unset}} {
                Err $P $pc "array access by computed name is not supported (tjit::proc variables live in C); use a qualified literal name, or tjit::tcl"
            }
            foreach w [lrange $stack end-[expr {$m-1}] end] { needStr $P $pc $w "variable access" }
            set stack [lrange $stack 0 end-$m]
            dict set calls $pc [list stkcmd $kind [expr {$kind eq "unset" ? [lindex $a 0] & 1 : [lindex $a end]}]]
            ApplyMirrors $P $pc [AllLocals $P] 1
            if {$kind ne "unset"} { lappend stack [V obj] }
            set op linked
        } elseif {($lv ne "" && [dict get $localT $lv] in {link larray}) || [IsStkAccess $op]} {
            variable access
            lassign [dict get $access $op] kind stk key val
            lassign [AccessShape $op] m rk
            set ops_ [lrange $stack end-[expr {$m-1}] end]
            if {$m == 0} { set ops_ {} }
            if {$stk} {
                set nm [lindex $ops_ 0]
                dict set calls $pc [list qvar [NsVarName [dict get $P ns] [A $nm text]]]
            } elseif {[dict get $localT $lv] ne "larray" && ![dict exists $assigned $lv]} {
                # linked on some paths only (`if {$m} { upvar $n v }` ... `if
                # {$m} { set v .. }`): checked at run time.  Unlinked, the
                # variable is an unset local -- a tjit::proc keeps no plain
                # copy of a linked variable: reads fail as in Tcl, writes fail
                dict set unlinked $pc 1
            }
            set i 0
            foreach w $ops_ {
                set role [expr {$stk && $i == 0 ? "name" : ($key && $i == $stk ? "key" : "value")}]
                if {$role eq "value" && $kind in {incr}} {
                    if {[K $w] ni {int none obj}} { needInt $P $pc $w "incr amount" }
                } else {
                    needStr $P $pc $w "[expr {$role eq "key" ? "array element name" : "value"}]"
                }
                incr i
            }
            set value [lindex $stack end]
            if {$m > 0} { set stack [lrange $stack 0 end-$m] }
            switch -- $rk {
                obj - int { lappend stack [V $rk] }
                value { lappend stack $value }
            }
            set op linked
        } elseif {[dict exists $access $op] && [lindex [dict get $access $op] 2] || $op in {arrayExistsImm arrayMakeImm}} {
            Err $P $pc "array operation on \"[VarName $P $lv]\", which holds a scalar"
        }
        set nx [expr {[dict exists $next $pc] ? [dict get $next $pc] : ""}]
        set succ [expr {$nx ne "" ? [list $nx] : {}}]
        set top [lindex $stack end]
        set extra {}        ;# {pc assigned} for a successor with extra assignments
        set sstacks {}      ;# pc -> stack for a successor reached with another stack
        switch -- $op {
            linked - lsetvar { }
            push {
                lappend stack [classify [lindex $lits [lindex $a 0]]]
            }
            loadScalar {
                set v [lindex $a 0]
                if {![dict exists $assigned $v]} {
                    # may be unset here: checked at run time, as Tcl does
                    dict set nullable $v 1
                    dict set checks $pc 1
                    if {[dict get $localT $v] eq "none"} { SetVar $P $pc localT changed $v obj "" }
                }
                set t [dict get $localT $v]
                set R [RecVar $v]
                lappend stack [expr {$t ne "obj" ? [V $t] : $R ne "" ? [V obj src $v rec $R] : [V obj src $v]}]
            }
            storeScalar {
                set v [lindex $a 0]
                set t [needStr $P $pc $top "assignment to \"[VarName $P $v]\""]
                SetVar $P $pc localT changed $v $t [expr {[HasA $top rec] ? [A $top rec] : "*"}]
                dict set assigned $v 1
                set stack [unalias $stack $v]
            }
            incrScalarImm - incrScalar {
                set v [lindex $a 0]
                if {$op eq "incrScalar"} {
                    if {[K $top] ni {int none obj}} { needInt $P $pc $top "incr amount" }
                    set stack [lrange $stack 0 end-1]
                }
                set vt [dict get $localT $v]
                if {$vt in {double char}} {
                    Err $P $pc "incr requires an integer variable, \"[VarName $P $v]\" is $vt"
                }
                # incr of a variable that may be unset: starts from 0 if it is
                if {![dict exists $assigned $v]} { dict set incrInit $pc 1; dict set nullable $v 1 }
                if {$vt eq "none"} { SetVar $P $pc localT changed $v int }
                SetRec changed $v *
                dict set assigned $v 1
                set stack [unalias $stack $v]
                lappend stack [V int]
            }
            appendScalar - lappendScalar - lappendList {
                set v [lindex $a 0]
                needStr $P $pc $top $op
                SetVar $P $pc localT changed $v obj
                if {![dict exists $assigned $v]} { dict set nullable $v 1 }
                dict set assigned $v 1
                set stack [unalias [lrange $stack 0 end-1] $v]
                lappend stack [V obj src $v]
            }
            beginCatch {
                # errors in the range go to the catch target with this stack;
                # values on it become owned (code in the range must not
                # change what the target sees)
                set e [lindex [dict get $bc exceptions] [lindex $a 0]]
                foreach v [lsort -unique [lmap x $stack {expr {[HasA $x src] ? [A $x src] : ""}}]] {
                    if {$v ne ""} { set stack [unalias $stack $v] }
                }
                set t [dict get $e catch]
                dict set targets $t 1
                lappend succ $t
            }
            endCatch { }
            pushResult { lappend stack [V obj] }
            pushReturnOpts {
                # the options of the exception being handled: a returnStk
                # given them re-raises it (Rethrow)
                lappend stack [V obj opts 1]
            }
            pushReturnCode { lappend stack [V int] }
            break - continue {
                # only inside a catch: caught as code 3 / 4
                if {[CatchAt $bc $pc] eq ""} { Err $P $pc "$op outside a loop is not supported" }
                set succ {}
            }
            syntax {
                # an expression that does not compile: raises its error
                needStr $P $pc [lindex $stack end-1] "error message"
                set succ {}
            }
            returnStk {
                # return -options $opts $value: goes on (-level 0 -code ok),
                # returns from the proc (-level 1 -code ok), or raises an error
                # -code break/continue -level 0 (a break in the body of dict
                # update/with, re-raised): the innermost loop's targets, with
                # the options and the value popped
                needStr $P $pc $top "return options"; needStr $P $pc [lindex $stack end-1] "return value"
                set pstack [lrange $stack 0 end-2]
                # re-raising a caught exception never goes on: its code is
                # not ok (Tcl 9.1 leaves values on the stack below, so the
                # next instruction would see another depth)
                if {[Rethrow $stack]} { set succ {} }
                set stack [lreplace $stack end-1 end [V obj]]
                lappend rets obj
                set r [RangeAt $bc $pc]
                if {[lindex $r 0] eq "loop"} {
                    set e [lindex [dict get $bc exceptions] [lindex $r 1]]
                    # Tcl unwinds the stack to the loop's depth
                    if {![dict exists $states [dict get $e from]]} { Err $P $pc "return -options inside a loop entered elsewhere" }
                    set d [LoopDepth $states $e $pc]
                    if {[llength $pstack] < $d} { Err $P $pc "inconsistent stack depth at return -options" }
                    set pstack [lrange $pstack 0 $d-1]
                    foreach t [list [dict get $e break] [dict get $e continue]] {
                        lappend succ $t; dict set targets $t 1; dict set sstacks $t $pstack
                    }
                }
            }
            dictSet - dictUnset - dictIncrImm - dictLappend - dictAppend {
                # dict set/unset/incr/lappend/append on a local or a linked
                # variable: pops the keys (and the value), pushes the new dict
                set v [lindex $a end]
                set m [switch -- $op {
                    dictSet { expr {[lindex $a 0] + 1} }
                    dictUnset { lindex $a 0 }
                    dictIncrImm { expr 1 }
                    default { expr 2 }
                }]
                set what "dict [string tolower [string range $op 4 end-[expr {$op eq "dictIncrImm" ? 3 : 0}]]]"
                if {[dict get $localT $v] eq "larray"} { Err $P $pc "$what on an array (a dict is a scalar value)" }
                if {$m} { foreach w [lrange $stack end-[expr {$m - 1}] end] { needStr $P $pc $w $what } }
                set words [expr {$m ? [lrange $stack end-[expr {$m - 1}] end] : {}}]
                set stack [lrange $stack 0 end-$m]
                set R [RecVar $v]
                if {[dict get $localT $v] eq "link"} {
                    NeedLinked $P $pc $localT $assigned $v
                    lappend stack [V obj]
                } elseif {$R ne "" && [dict exists $assigned $v]} {
                    # a field of a record (§60): the variable stays one
                    dict set calls $pc [RecSet $pc $op $a $R $words $what]
                    SetVar $P $pc localT changed $v obj $R
                    set stack [unalias $stack $v]
                    lappend stack [V obj src $v rec $R]
                } else {
                    SetVar $P $pc localT changed $v obj
                    if {![dict exists $assigned $v]} { dict set nullable $v 1 }
                    dict set assigned $v 1
                    set stack [unalias $stack $v]
                    lappend stack [V obj src $v]
                }
            }
            verifyDict {
                # dict merge: its first argument must be a dict
                needStr $P $pc $top "dict merge"
                set stack [lrange $stack 0 end-1]
            }
            dictUpdateStart - dictUpdateEnd {
                # dict update: the key list stays on the stack around the
                # body; the start sets the variables from the dict (unset
                # for a missing key), the end puts them back
                lassign $a v aux
                set utargets [dict get [lindex [dict get $bc aux] $aux] variables]
                foreach t [concat $v $utargets] {
                    switch -- [dict get $localT $t] {
                        larray { Err $P $pc "dict update with an array variable (a dict is a scalar value)" }
                        link { if {$t ne $v} { Err $P $pc "dict update into a linked variable is not supported yet" } }
                    }
                }
                needStr $P $pc $top "dict update"
                if {[dict get $localT $v] eq "link"} {
                    NeedLinked $P $pc $localT $assigned $v
                } else {
                    SetVar $P $pc localT changed $v obj
                    if {![dict exists $assigned $v]} { dict set nullable $v 1 }
                    set stack [unalias $stack $v]
                }
                if {$op eq "dictUpdateStart"} {
                    foreach t $utargets {
                        SetVar $P $pc localT changed $t obj
                        dict set nullable $t 1
                        dict unset assigned $t
                        set stack [unalias $stack $t]
                    }
                } else {
                    set stack [lrange $stack 0 end-1]
                }
            }
            dictExpand - dictRecombineImm {
                # dict with (§50): the keys of the dict become variables,
                # named at run time -- matched against the names of the
                # locals (codegen DictWithC), so any named local may be set
                set m 2
                foreach w [lrange $stack end-1 end] { needStr $P $pc $w "dict with" }
                set stack [lrange $stack 0 end-2]
                if {$op eq "dictExpand"} {
                    set i 0
                    foreach x [dict get $bc vars] {
                        if {[dict get $x name] ne "" && [dict get $localT $i] ni {link larray}} {
                            SetVar $P $pc localT changed $i obj
                            set stack [unalias $stack $i]
                        }
                        incr i
                    }
                    lappend stack [V obj]
                } else {
                    set v [lindex $a 0]
                    switch -- [dict get $localT $v] {
                        larray { Err $P $pc "dict with on an array (a dict is a scalar value)" }
                        link { NeedLinked $P $pc $localT $assigned $v }
                        default {
                            SetVar $P $pc localT changed $v obj
                            if {![dict exists $assigned $v]} { dict set nullable $v 1 }
                            set stack [unalias $stack $v]
                        }
                    }
                }
            }
            dictRecombineStk {
                # dict with on a variable named on the stack (qualified, an
                # array element): a Tcl helper with every local mirrored
                foreach w [lrange $stack end-2 end] { needStr $P $pc $w "dict with" }
                set stack [lrange $stack 0 end-3]
                dict set calls $pc [list escape ::tjit::rt::dictWithFinish]
                ApplyMirrors $P $pc [AllLocals $P] 1
            }
            dictFirst - dictNext {
                # dict for / dict map: the iteration lives in the temporary
                # local v (codegen: the dict held in v, the search beside it);
                # pushes value, key, done
                set v [lindex $a 0]
                if {$op eq "dictFirst"} {
                    needStr $P $pc $top "dict for"
                    set stack [lrange $stack 0 end-1]
                    SetVar $P $pc localT changed $v obj
                    dict set nullable $v 1
                    dict set iters $v 1
                }
                lappend stack [V obj] [V obj] [V int]
            }
            existScalar {
                # info exists on a local
                set v [lindex $a 0]
                if {![dict exists $assigned $v]} { dict set nullable $v 1 }
                lappend stack [V int]
            }
            unsetScalar {
                set v [lindex $a 1]
                dict set nullable $v 1
                dict unset assigned $v
                set stack [unalias $stack $v]
                if {[dict get $localT $v] eq "none"} { SetVar $P $pc localT changed $v obj "" }
            }
            pop { set stack [lrange $stack 0 end-1] }
            dup { lappend stack $top }
            over { lappend stack [lindex $stack end-[lindex $a 0]] }
            reverse {
                set n [lindex $a 0]
                set stack [concat [lrange $stack 0 end-$n] [lreverse [lrange $stack end-[expr {$n-1}] end]]]
            }
            nop - startCommand { }
            tryCvtToNumeric {
                # expr {$s}: a numeric string becomes its canonical number (run time)
                needStr $P $pc $top "expr"
                if {[K $top] in {obj char} && !([HasA $top text] && ![string is double -strict [A $top text]])} {
                    set stack [lreplace $stack end end [V obj]]
                }
            }
            uplus {
                # +$s checks that $s is a number
                if {[K $top] in {obj char}} { set stack [lreplace $stack end end [V num]] } \
                else { needNum $P $pc $top "unary +" }
            }
            jump { set succ [list [lindex $a 0]]; dict set targets [lindex $a 0] 1 }
            jumpTrue - jumpFalse {
                if {[K $top] ne "obj"} { needNum $P $pc $top "condition" }
                set stack [lrange $stack 0 end-1]
                lappend succ [lindex $a 0]; dict set targets [lindex $a 0] 1
            }
            jumpTableNum {
                # Tcl 9.1: integer keys (try dispatching on the return code)
                if {[K $top] ne "obj"} { needInt $P $pc $top "jump table" }
                set stack [lrange $stack 0 end-1]
                set aux [lindex [dict get $bc aux] [lindex $a 0]]
                foreach {key off} [dict get $aux mapping] {
                    set t [expr {$pc + $off}]
                    lappend succ $t; dict set targets $t 1
                }
            }
            errorPrefixEq {
                # Tcl 9.1, try ... trap: compare the first N words of two lists
                needStr $P $pc $top "try trap"; needStr $P $pc [lindex $stack end-1] "try trap"
                set stack [lreplace $stack end-1 end [V int]]
            }
            isEmpty {
                # Tcl 9.1: $x eq ""
                needStr $P $pc $top "string comparison"
                set stack [lreplace $stack end end [V int]]
            }
            jumpTable {
                needStr $P $pc $top "switch value"
                set stack [lrange $stack 0 end-1]
                set aux [lindex [dict get $bc aux] [lindex $a 0]]
                foreach {key off} [dict get $aux mapping] {
                    set t [expr {$pc + $off}]
                    lappend succ $t; dict set targets $t 1
                }
            }
            done {
                set succ {}
                switch -- [K $top] {
                    int - double - char - none - num { lappend rets [K $top] }
                    obj { lappend rets [expr {[HasA $top text] && [A $top text] eq "" ? "void" : "obj"}] }
                    junk { lappend rets junk }
                    default { needStr $P $pc $top "return value" }
                }
            }
            tailcallList {
                # Tcl 9.1, tailcall with {*}: one list {namespace cmd arg ...}
                needStr $P $pc $top "tailcall"
                if {[CatchAt $bc $pc] ne ""} { Err $P $pc "tailcall inside catch/try is not supported" }
                set stack [lrange $stack 0 end-1]
                dict set calls $pc [list tail]
                lappend rets obj
                set succ {}
            }
            tailcall {
                # tailcall cmd ?arg ...? (words: "tailcall" cmd args): the
                # procedure ends with the command's result (§37)
                set n [lindex $a 0]
                set words [lrange $stack end-[expr {$n-1}] end]
                set stack [lrange $stack 0 end-$n]
                if {[CatchAt $bc $pc] ne ""} { Err $P $pc "tailcall inside catch/try is not supported" }
                set cmd [lindex $words 1]
                set argv [lrange $words 2 end]
                set res [list escape ""]
                if {[K $cmd] eq "obj" && [HasA $cmd text]} {
                    set r [resolve $P $pc [A $cmd text] $registry $argv]
                    if {[lindex $r 0] eq "call"} { set res $r }
                }
                if {[lindex $res 0] eq "call"} {
                    set tgt [Specialize [lindex $res 1] $argv $registry]
                    set rv [CallType $P $pc $tgt $argv $registry $retTypes]
                    dict set calls $pc [list tail call $tgt]
                    # the callee's codes reach this procedure's caller as they are
                    foreach x [dict getdef $exitsOf $tgt {}] {
                        if {$x ni $exits} { lappend exits $x }
                    }
                    lappend rets [expr {[K $rv] eq "obj" && [HasA $rv text] && [A $rv text] eq "" ? "void" : [K $rv]}]
                } else {
                    foreach w [lrange $words 1 end] { needStr $P $pc $w "argument of tailcall" }
                    dict set calls $pc [list tail escape]
                    lappend rets obj
                }
                set succ {}
            }
            returnImm {
                lassign [NormReturn {*}$a] code level
                if {$level == 0 && $code != 1} {
                    Err $P $pc "return -level 0 is not supported"
                }
                needStr $P $pc [lindex $stack end-1] "return value"
                if {!($code == 1 && $level <= 1) && !($code == 0 && $level == 1) && [CatchAt $bc $pc] eq ""} {
                    # the caller gets the code (level 1) or TCL_RETURN
                    set x [list $code [expr {$level - 1}]]
                    if {$x ni $exits} { lappend exits $x }
                }
                # a plain return inside a catch is caught (code 2); outside, it returns
                if {$code == 0 && $level == 1 && [CatchAt $bc $pc] eq ""} {
                    set rv [lindex $stack end-1]
                    lappend rets [expr {[K $rv] eq "obj" && [HasA $rv text] && [A $rv text] eq "" ? "void" : [K $rv]}]
                }
                set succ {}
            }
            uminus { set stack [lreplace $stack end end [V [needNum $P $pc $top "unary minus"]]] }
            not {
                if {[K $top] ne "obj"} { needNum $P $pc $top "!" }
                set stack [lreplace $stack end end [V int]]
            }
            bitnot {
                set t [needInt $P $pc $top "~"]
                set stack [lreplace $stack end end [V [expr {$t eq "none" ? "none" : "int"}]]]
            }
            streq - strneq - strcmp {
                needStr $P $pc $top $op; needStr $P $pc [lindex $stack end-1] $op
                set stack [lreplace $stack end-1 end [V int]]
            }
            strmap {
                # string map {from to} s, one pair (Tcl's INST_STR_MAP)
                foreach w [lrange $stack end-2 end] { needStr $P $pc $w "string map" }
                set stack [lreplace $stack end-2 end [V obj]]
            }
            strlen {
                # the length alone does not put a variable in the Unicode
                # cache (Tcl_GetCharLength is cheap, and keeping the cache
                # would convert a byte array back to Unicode after each call:
                # binary scan $data in a loop)
                needStr $P $pc $top "string length"
                set stack [lreplace $stack end end [V int]]
            }
            strindex {
                needIndex $P $pc $top "string index"
                needStr $P $pc [lindex $stack end-1] "string index"
                MarkU ucache [lindex $stack end-1]
                set stack [lreplace $stack end-1 end [V char]]
            }
            strrange {
                needIndex $P $pc $top "string range"
                needIndex $P $pc [lindex $stack end-1] "string range"
                needStr $P $pc [lindex $stack end-2] "string range"
                MarkU ucache [lindex $stack end-2]
                set stack [lreplace $stack end-2 end [V obj]]
            }
            strrangeImm {
                needStr $P $pc $top "string range"
                MarkU ucache $top
                set stack [lreplace $stack end end [V obj]]
            }
            strcat {
                set n [lindex $a 0]
                foreach x [lrange $stack end-[expr {$n-1}] end] { needStr $P $pc $x "string concatenation" }
                set stack [lreplace $stack end-[expr {$n-1}] end [V obj]]
            }
            strclass {
                set cls [string trimleft [lindex $a 0] =]
                if {$cls ni $classes} { Err $P $pc "string is $cls is not supported (classes: [::join $classes {, }])" }
                needStr $P $pc $top "string is"
                MarkU ucache $top
                set stack [lreplace $stack end end [V int]]
            }
            strfind - strrfind {
                needStr $P $pc $top $op; needStr $P $pc [lindex $stack end-1] $op
                MarkU ucache $top; MarkU ucache [lindex $stack end-1]
                set stack [lreplace $stack end-1 end [V int]]
            }
            fallback { }
            expandStart {
                # {*}: a marker on the abstract stack (no C value)
                lappend stack [V xmark]
            }
            expandStkTop {
                needStr $P $pc $top "{*} argument"
                set stack [lreplace $stack end end [list [K $top] [dict merge [lindex $top 1] {expand 1}]]]
            }
            invokeExpanded {
                # a command with {*} words: a call out, words built at run time
                set xm [lsearch -exact -index 0 -all $stack xmark]
                set xm [lindex $xm end]
                set words [lrange $stack $xm+1 end]
                set stack [lrange $stack 0 $xm-1]
                set cmd [lindex $words 0]
                foreach w $words { needStr $P $pc $w "argument" }
                if {[K $cmd] eq "obj" && [HasA $cmd text] && [A $cmd text] in {tailcall ::tailcall} && [llength $words] > 1} {
                    # tailcall with {*} words: called after the procedure,
                    # in its caller's frame -- no locals passed
                    if {[CatchAt $bc $pc] ne ""} { Err $P $pc "tailcall inside catch/try is not supported" }
                    dict set calls $pc [list tail]
                    lappend rets obj
                    set succ {}
                    set res tail
                } elseif {[K $cmd] eq "obj" && [HasA $cmd text] && ![HasA $cmd expand]} {
                    set res [resolve $P $pc [A $cmd text] $registry [lrange $words 1 end]]
                    if {[lindex $res 0] ne "escape"} { set res [list escape [A $cmd text] ""] }
                } else {
                    Strict $P $pc "call of a computed command"
                    set res [list escape "" ""]
                }
                if {$res ne "tail"} {
                dict set calls $pc $res
                set margs [lmap w [lrange $words 1 end] { expr {[HasA $w expand] ? [V obj] : $w} }]
                ApplyMirrors $P $pc [expr {[lindex $res 2] eq "all" ? [AllLocals $P] : $margs}] [expr {[lindex $res 2] eq "all"}]
                lappend stack [V obj]
                }
            }
            regexp {
                needStr $P $pc $top "regexp"; needStr $P $pc [lindex $stack end-1] "regexp"
                set stack [lreplace $stack end-1 end [V int]]
            }
            lmap_collect {
                # lmap: append the body's value to the accumulator below the
                # foreach state and its lists
                needStr $P $pc $top "lmap value"
                set stack [lrange $stack 0 end-1]
                set f [lsearch -exact -index 0 -all $stack fe]
                set f [lindex $f end-1]
                set nl [llength [dict get $fe [A [lindex $stack $f] spc] lists]]
                set ai [expr {$f - $nl - 1}]
                if {$ai < 0 || [K [lindex $stack $ai]] ne "obj"} { Err $P $pc "lmap: unexpected stack layout" }
                set stack [lreplace $stack $ai $ai [V obj]]
            }
            exprStk {
                # expr $e: Tcl's expr; the expression may name any local
                needStr $P $pc $top "expr"
                dict set calls $pc [list escape ::expr]
                ApplyMirrors $P $pc [AllLocals $P] 1
                set stack [lreplace $stack end end [V obj]]
            }
            infoLevelArgs {
                # info level 0: this call's words (built at entry); else Tcl's
                if {[HasA $top text] && [A $top text] eq "0"} {
                    dict set calls $pc self
                } else {
                    needStr $P $pc $top "info level"
                    dict set calls $pc [list builtin ::tjit::rt::levelargs obj 1]
                }
                set stack [lreplace $stack end end [V obj]]
            }
            infoLevelNumber {
                dict set calls $pc [list builtin ::tjit::rt::level int 0]
                lappend stack [V int]
            }
            resolveCmd {
                needStr $P $pc $top "namespace which"
                dict set calls $pc [list escape ::tjit::rt::which]
                set stack [lreplace $stack end end [V obj]]
            }
            currentNamespace {
                # a tjit::proc always runs in its own namespace
                lappend stack [V obj text [dict get $P ns]]
            }
            originCmd {
                # namespace origin: resolved in the proc's namespace
                needStr $P $pc $top "namespace origin"
                dict set calls $pc [list escape ::tcl::namespace::origin]
                set stack [lreplace $stack end end [V obj]]
            }
            numericType {
                needStr $P $pc $top "string is"
                set stack [lreplace $stack end end [V int]]
            }
            jtBoolOr {
                needStr $P $pc $top "string is true/false"
                set stack [lreplace $stack end end [V int]]
            }
            tryCvtToBoolean {
                needStr $P $pc $top "string is boolean"
                lappend stack [V int]
            }
            invokeReplace {
                # {word0 ... wordN-1 cmd}: run cmd with the words after the
                # first M (Tcl's ensemble dispatch, e.g. ::tcl::string::first)
                lassign $a nw nr
                set cmd $top
                set words [lrange $stack end-$nw end-1]
                set stack [lrange $stack 0 end-[expr {$nw + 1}]]
                if {[K $cmd] ne "obj" || ![HasA $cmd text]} { Err $P $pc "invokeReplace with a computed command" }
                set argv [lrange $words $nr end]
                set res [resolve $P $pc [A $cmd text] $registry $argv]
                if {[lindex $res 0] ne "escape"} { Err $P $pc "unexpected ensemble target [A $cmd text]" }
                foreach w $argv { needStr $P $pc $w "argument of [A $cmd text]" }
                dict set calls $pc [list escape [A $cmd text] obj $nr]
                # variables named by the words (dict lappend d k a b, binary
                # scan): mirrored
                set all [expr {[lindex $res 2] eq "all"}]
                set margs [switch -glob -- [string trimleft [A $cmd text] :] {
                    tcl::dict::incr - tcl::dict::lappend - tcl::dict::append
                    - tcl::dict::unset - tcl::dict::set { lrange $argv 0 0 }
                    tcl::binary::scan { lrange $argv 2 end }
                    default { list }
                }]
                ApplyMirrors $P $pc [expr {$all ? [AllLocals $P] : $margs}] $all
                lappend stack [V obj]
            }
            strmatch {
                needStr $P $pc $top "string match"; needStr $P $pc [lindex $stack end-1] "string match"
                set stack [lreplace $stack end-1 end [V int]]
            }
            strcaseLower - strcaseUpper - strcaseTitle {
                needStr $P $pc $top $op
                set stack [lreplace $stack end end [V obj]]
            }
            list {
                set n [lindex $a 0]
                if {$n > 0} {
                    foreach x [lrange $stack end-[expr {$n-1}] end] { needStr $P $pc $x "list element" }
                    set stack [lrange $stack 0 end-$n]
                }
                lappend stack [V obj]
            }
            listLength {
                needStr $P $pc $top "llength"
                set stack [lreplace $stack end end [V int]]
            }
            listIndex {
                needIndex $P $pc $top "lindex"
                needStr $P $pc [lindex $stack end-1] "lindex"
                set stack [lreplace $stack end-1 end [V obj]]
            }
            listIndexImm - listRangeImm {
                needStr $P $pc $top $op
                set stack [lreplace $stack end end [V obj]]
            }
            listIn - listNotIn {
                needStr $P $pc $top "in/ni"; needStr $P $pc [lindex $stack end-1] "in/ni"
                set stack [lreplace $stack end-1 end [V int]]
            }
            foreach_start {
                set d [dict get $fe $pc]
                set nl [llength [dict get $d lists]]
                foreach x [lrange $stack end-[expr {$nl-1}] end] { needStr $P $pc $x "foreach list" }
                lappend stack [V fe spc $pc] [V fe spc $pc]
                set succ [list [dict get $d stepPc]]
                dict set targets [dict get $d stepPc] 1
            }
            foreach_step {
                set d [dict get $fe [dict get $stepOf $pc]]
                set vars [concat {*}[dict get $d lists]]
                foreach v $vars {
                    SetVar $P $pc localT changed $v obj
                    set stack [unalias $stack $v]
                }
                set body [dict get $d bodyPc]
                dict set targets $body 1
                set bassigned $assigned
                foreach v $vars { dict set bassigned $v 1 }
                set extra [list $body $bassigned]
                lappend succ $body
            }
            foreach_end {
                set spc [dict get $stepOf [expr {$pc - 1}]]
                set nl [llength [dict get $fe $spc lists]]
                set stack [lrange $stack 0 end-[expr {$nl + 2}]]
            }
            invokeStk - uplevel {
                if {$op eq "uplevel"} {
                    # Tcl 9.1 compiles uplevel to {level script} -> result:
                    # the uplevel command called out, as Tcl 9.0 invokes it
                    set n 2
                    set words [list [V obj text uplevel] {*}[lrange $stack end-1 end]]
                    set stack [lrange $stack 0 end-2]
                } else {
                    set n [lindex $a 0]
                    set words [lrange $stack end-[expr {$n-1}] end]
                    set stack [lrange $stack 0 end-$n]
                }
                set newRec ""
                set cmd [lindex $words 0]
                if {[K $cmd] eq "obj" && [HasA $cmd text] && [A $cmd text] in {upvar ::upvar}} {
                    # upvar ?level? other my ...: Tcl compiles it only with a literal level
                    set argv [lrange $words 1 end]
                    set off 1
                    set lt 1
                    if {[llength $argv] % 2} {
                        set lev [lindex $argv 0]
                        set lt [expr {[HasA $lev text] ? [A $lev text] : "?"}]
                        if {$lt ni {1 #0 0}} { Err $P $pc "upvar level $lt: a tjit::proc supports levels 1 and #0 only" }
                        set argv [lrange $argv 1 end]
                        set off 2
                    }
                    if {![llength $argv]} { Err $P $pc "wrong # args: upvar" }
                    set names [lmap x [dict get $P bc vars] {dict get $x name}]
                    set pairs {}; set refps {}
                    foreach {other my} $argv {
                        needStr $P $pc $other "upvar name"
                        if {![HasA $my text]} { Err $P $pc "upvar with a computed local name" }
                        set v [lsearch -exact $names [A $my text]]
                        if {$v >= 0} {
                            Link $P $pc localT changed assigned calls $v [dict get {#0 global 1 frame 0 zero} $lt]
                            lappend pairs $off $v
                            if {$lt eq "1" && [HasA $other src] && [A $other src] in [MyRefParams $P]} {
                                dict set refps $off [A $other src]
                            }
                        }
                        incr off 2
                    }
                    dict set calls $pc [list upvarStk [dict get {#0 global 1 frame 0 zero} $lt] $pairs $refps]
                    lappend stack [V obj text ""]
                } elseif {[K $cmd] eq "obj" && [HasA $cmd text]
                          && [set ares [ArrayCmd $P $localT [A $cmd text] [lrange $words 1 end]]] ne ""} {
                    # array SUB name ...: on a linked or qualified variable
                    foreach w [lrange $words 1 end] { needStr $P $pc $w "argument of [A $cmd text]" }
                    foreach v [dict values [lindex $ares 4]] { NeedLinked $P $pc $localT $assigned $v }
                    dict set calls $pc $ares
                    lappend stack [V obj]
                } elseif {[K $cmd] eq "obj" && [HasA $cmd text]} {
                    set res [resolve $P $pc [A $cmd text] $registry [lrange $words 1 end]]
                    # NAME new / NAME from (§60): built here, or by the command
                    # when the fields are only known at run time
                    if {[lindex $res 0] eq "rec"} {
                        set newRec [lindex $res 2]
                        set rargv [lrange $words 2 end]
                        if {[lindex $res 1] eq "from"} {
                            if {[llength $rargv] != 1} { Err $P $pc "wrong # args: should be \"$newRec from dict\"" }
                            needStr $P $pc [lindex $rargv 0] "$newRec from"
                            set res [list rec from $newRec]
                        } elseif {[set rn [RecNew $P $pc $newRec $rargv]] ne ""} {
                            set res $rn
                        } else {
                            set res [list escape [A $cmd text] "" $newRec]
                        }
                    }
                } else {
                    needStr $P $pc $cmd "command name"
                    Strict $P $pc "call of a computed command"
                    set res [list escape ""]
                }
                set ck [lindex [dict getdef $calls $pc {}] 0]
                if {$ck in {upvarStk builtin}} { set res $ck } \
                else { dict set calls $pc $res }
                switch -- [lindex $res 0] {
                    upvarStk - builtin { }
                    mathfunc { lappend stack [mathfunc $P $pc [lindex $res 1] [lrange $words 1 end]] }
                    net {
                        # tjit::net::recv CHAN VAR OFFSET LENGTH ?OPTION ...?,
                        # send CHAN DATA OFFSET LENGTH ?-dontwait?, sendall CHAN
                        # DATA ?OFFSET? ?LENGTH?, sendfile CHAN FILE OFFSET LENGTH
                        set nsub [lindex $res 1]
                        set nargv [lrange $words 1 end]
                        needStr $P $pc [lindex $nargv 0] "channel of $nsub"
                        foreach w [lrange $nargv 2 3] {
                            if {[needNum $P $pc $w "offset or length of $nsub"] eq "double"} { Err $P $pc "the offset and length of $nsub are integers, got double" }
                        }
                        if {$nsub ne "recv"} {
                            needStr $P $pc [lindex $nargv 1] "data of $nsub"
                            set nv -1
                        } else {
                            set nw [A [lindex $nargv 1] text]
                            if {[string match *(* $nw]} { Err $P $pc "recv into an array element: use a scalar variable" }
                            set nv [lsearch -exact [lmap x [dict get $P bc vars] {dict get $x name}] $nw]
                            if {$nv < 0} { Err $P $pc "recv into \"$nw\": not a local variable of the procedure" }
                            switch -- [dict get $localT $nv] {
                                larray { Err $P $pc "recv into an array (the buffer is a vec, a scalar value)" }
                                link { NeedLinked $P $pc $localT $assigned $nv }
                                default {
                                    SetVar $P $pc localT changed $nv obj
                                    if {![dict exists $assigned $nv]} { dict set nullable $nv 1 }
                                    dict set assigned $nv 1
                                    set stack [unalias $stack $nv]
                                }
                            }
                        }
                        dict set calls $pc [list net $nsub [lindex $res 2] $nv]
                        lappend stack [V int]
                    }
                    vec {
                        # ::tjit::data::vec get V I | len V | set VAR I X | push VAR X ?X ...?
                        set vsub [lindex $res 1]
                        set vargv [lrange $words 2 end]
                        set vnargs [llength $vargv]
                        if {($vsub eq "get" && $vnargs != 2) || ($vsub eq "len" && $vnargs != 1)
                                || ($vsub eq "set" && $vnargs != 3) || ($vsub eq "push" && $vnargs < 2)
                                || ($vsub eq "bytes" && ($vnargs < 1 || $vnargs > 3))
                                || ($vsub in {find search} && ($vnargs < 2 || $vnargs > 4))} {
                            Err $P $pc "wrong # args: should be \"vec [dict get {get {get vec index} len {len vec} set {set varName index value} push {push varName value ?value ...?} bytes {bytes vec ?first? ?last?} find {find vec value ?first? ?last?} search {search vec bytes ?first? ?last?}} $vsub]\""
                        }
                        switch -- $vsub {
                            find - search {
                                needStr $P $pc [lindex $vargv 0] "vec $vsub"
                                if {$vsub eq "search" || [K [lindex $vargv 1]] ne "int"} { needStr $P $pc [lindex $vargv 1] "vec $vsub value" }
                                foreach vx [lrange $vargv 2 end] {
                                    if {[K $vx] ni {int obj char}} { needStr $P $pc $vx "vec $vsub index" }
                                }
                                lappend stack [V int]
                            }
                            bytes {
                                needStr $P $pc [lindex $vargv 0] "vec bytes"
                                foreach vx [lrange $vargv 1 end] {
                                    if {[K $vx] ni {int obj char}} { needStr $P $pc $vx "vec bytes index" }
                                }
                                lappend stack [V obj]
                            }
                            get {
                                needStr $P $pc [lindex $vargv 0] "vec get"
                                if {[K [lindex $vargv 1]] ni {int obj char}} { needStr $P $pc [lindex $vargv 1] "vec get index" }
                                lappend stack [V num]
                            }
                            len {
                                needStr $P $pc [lindex $vargv 0] "vec len"
                                lappend stack [V int]
                            }
                            set - push {
                                set vw [lindex $vargv 0]
                                if {![HasA $vw text]} { Err $P $pc "vec $vsub with a computed variable name: name a local variable" }
                                if {[string match *(* [A $vw text]]} { Err $P $pc "vec $vsub on an array element: use a scalar variable" }
                                set vnames [lmap x [dict get $P bc vars] {dict get $x name}]
                                set vv [lsearch -exact $vnames [A $vw text]]
                                if {$vv < 0} { Err $P $pc "vec $vsub on \"[A $vw text]\": not a local variable of the procedure" }
                                if {$vsub eq "set" && [K [lindex $vargv 1]] ni {int obj char}} { needStr $P $pc [lindex $vargv 1] "vec set index" }
                                foreach vx [lrange $vargv [expr {$vsub eq "set" ? 2 : 1}] end] {
                                    if {[K $vx] ni {int double num}} { needStr $P $pc $vx "vec $vsub value" }
                                }
                                switch -- [dict get $localT $vv] {
                                    larray { Err $P $pc "vec $vsub on an array (a vec is a scalar value)" }
                                    link {
                                        NeedLinked $P $pc $localT $assigned $vv
                                        lappend stack [V obj]
                                    }
                                    default {
                                        SetVar $P $pc localT changed $vv obj
                                        if {![dict exists $assigned $vv]} { dict set nullable $vv 1 }
                                        dict set assigned $vv 1
                                        set stack [unalias $stack $vv]
                                        lappend stack [V obj src $vv]
                                    }
                                }
                                dict set calls $pc [list vec $vsub $vv]
                            }
                        }
                    }
                    ffi {
                        # a C function: the arguments typed by its declaration;
                        # outputs are literal local names, set after the call
                        set ffF [dict get $::tjit::ffi::funcs [lindex $res 1]]
                        set ffPs [dict get $ffF params]
                        set ffArgv [lrange $words 1 end]
                        set ffCn [dict get $ffF cname]
                        set ffN [llength $ffPs]
                        set ffExtra [lrange $ffArgv $ffN end]
                        if {[llength $ffArgv] < $ffN || (![dict get $ffF variadic] && [llength $ffExtra])
                                || [llength $ffExtra] % 2} {
                            Err $P $pc "wrong # args in call to C function $ffCn (expected $ffN[expr {[dict get $ffF variadic] ? " and type value pairs" : ""}], got [llength $ffArgv])"
                        }
                        set ffNames [lmap x [dict get $P bc vars] {dict get $x name}]
                        set ffOuts {}
                        foreach ffW [lrange $ffArgv 0 $ffN-1] ffP $ffPs {
                            set ffWhat "argument \"[dict get $ffP name]\" of C function $ffCn"
                            if {[dict get $ffP out]} {
                                if {![HasA $ffW text] || [string match *::* [A $ffW text]] || [string match *(* [A $ffW text]]} {
                                    Err $P $pc "$ffWhat is an output: give a local variable name"
                                }
                                set ffV [lsearch -exact $ffNames [A $ffW text]]
                                if {$ffV >= 0 && [dict get $localT $ffV] in {link larray}} {
                                    Err $P $pc "$ffWhat is an output: give a local variable, not a linked one"
                                }
                                if {$ffV < 0 && [dict get $ffP dir] in {inout into}} {
                                    Err $P $pc "$ffWhat is read and set: give a local variable that holds its value"
                                }
                                lappend ffOuts $ffV
                                if {$ffV >= 0} {
                                    SetVar $P $pc localT changed $ffV obj
                                    dict set assigned $ffV 1
                                    set stack [unalias $stack $ffV]
                                }
                                continue
                            }
                            switch -- [dict get $ffP kind] {
                                int - offset { if {[needNum $P $pc $ffW $ffWhat] eq "double"} { Err $P $pc "$ffWhat is an integer, got double" } }
                                double { needNum $P $pc $ffW $ffWhat }
                                default { needStr $P $pc $ffW $ffWhat }
                            }
                        }
                        # variadic: TYPE VALUE pairs, the type a literal
                        set ffVt {}
                        foreach {ffT ffW} $ffExtra {
                            if {![HasA $ffT text]} { Err $P $pc "a variadic argument of $ffCn needs a literal type before its value" }
                            if {[catch {::tjit::ffi::Type [A $ffT text] "a variadic argument of $ffCn"} ffD]} { Err $P $pc $ffD }
                            switch -- [dict get $ffD kind] {
                                int { if {[needNum $P $pc $ffW "a variadic argument of $ffCn"] eq "double"} { Err $P $pc "a variadic [A $ffT text] argument of $ffCn got a double" } }
                                double { needNum $P $pc $ffW "a variadic argument of $ffCn" }
                                string - pointer { needStr $P $pc $ffW "a variadic argument of $ffCn" }
                                default { Err $P $pc "variadic arguments are numbers, strings or pointers ([A $ffT text], $ffCn)" }
                            }
                            lappend ffVt $ffD
                        }
                        dict set calls $pc [list ffi [lindex $res 1] $ffOuts $ffVt]
                        switch -- [dict get $ffF ret kind] {
                            int { lappend stack [V int] }
                            double { lappend stack [V double] }
                            void { lappend stack [V obj text ""] }
                            default { lappend stack [V obj] }
                        }
                    }
                    call {
                        set tgt [Specialize [lindex $res 1] [lrange $words 1 end] $registry]
                        if {$tgt ne [lindex $res 1]} { dict set calls $pc [list call $tgt] }
                        variable refParams
                        set rbase [lindex [split $tgt %] 0]
                        if {[dict exists $refParams $rbase]} {
                            # variables passed by name to a procedure that links
                            # them: where each one lives (codegen RefArgs)
                            set refs [RefArgs $P $pc $rbase [lrange $words 1 end]]
                            dict set calls $pc [list call $tgt $refs]
                            dict for {k r} $refs {
                                lassign $r rk rv
                                if {$rk eq "local"} {
                                    # set or unset by the callee
                                    SetVar $P $pc localT changed $rv obj
                                    dict set nullable $rv 1
                                    dict unset assigned $rv
                                    set stack [unalias $stack $rv]
                                } elseif {$rk eq "link"} {
                                    NeedLinked $P $pc $localT $assigned $rv
                                }
                            }
                        }
                        lappend stack [CallType $P $pc $tgt [lrange $words 1 end] $registry $retTypes]
                        CalleeExits $P $pc $tgt
                    }
                    xcall - escape {
                        foreach w [lrange $words 1 end] { needStr $P $pc $w "argument of [lindex $res 1]" }
                        set vf ""
                        if {[lindex $res 0] eq "escape" && [lindex $res 2 0] eq "vform"} {
                            set vf [VForm $P $localT [lindex $res 2] [lrange $words 1 end] \
                                        [dict getdef $byPc [dict getdef $next $pc ""] ""]]
                            lset res 2 $vf
                            dict set calls $pc $res
                        }
                        set bt ""
                        if {$vf ne "" && [dict get $vf cmd] eq "binscan" && [dict exists $binFmts $pc]} {
                            set bt [BinTyped $localT $vf [dict get $binFmts $pc] [lrange $words 1 end]]
                        }
                        if {$bt ne ""} {
                            # binary scan with a format known here: the fields
                            # are read in C into the locals, typed (BinScanC)
                            dict set vf typed $bt
                            dict set calls $pc [lreplace $res 2 2 $vf]
                            if {[dict get $bt strcat] ne ""} { dict set calls [dict get $bt strcat] binfmt }
                            foreach v [dict get $vf vars] k [dict get $bt kinds] {
                                if {$v < 0 || $k eq ""} continue
                                SetVar $P $pc localT changed $v $k
                                if {![dict exists $assigned $v]} { dict set nullable $v 1 }
                                set stack [unalias $stack $v]
                            }
                        } elseif {$vf ne ""} {
                            # regexp/regsub value form: the variables are set
                            # from the result (regexp: only on a match)
                            foreach v [dict get $vf vars] {
                                if {$v < 0} continue
                                SetVar $P $pc localT changed $v obj
                                if {![dict exists $assigned $v]} { dict set nullable $v 1 }
                                if {[dict get $vf cmd] eq "regsub"} { dict set assigned $v 1 }
                                set stack [unalias $stack $v]
                            }
                        } elseif {[lindex $res 0] eq "escape"} {
                            # locals passed by name: mirrored into the call's frame and
                            # read back after it (they may be set or unset by it)
                            set margs [lrange $words 1 end]
                            if {[lindex $res 1] in {tjit::tcl ::tjit::tcl}} { set margs [EscapeHatchNames $P $pc $margs] }
                            set script [expr {[lindex $res 1] in {eval ::eval subst ::subst}}]
                            if {[lindex $res 1] in {subst ::subst}} {
                                # subst -nocommands -novariables: backslashes only, no variables
                                set ow [lmap w [lrange $margs 0 end-1] {expr {[HasA $w text] ? [A $w text] : "?"}}]
                                if {"-nocommands" in $ow && "-novariables" in $ow} { set margs {}; set script 0 }
                            }
                            if {$script} { set margs [ScriptNames $P $margs] }
                            set all [expr {[lindex $res 2] eq "all" || ($script && [llength $margs] == [llength [dict get $P bc vars]])}]
                            if {[lindex $res 2] eq "all"} { set margs [AllLocals $P] }
                            ApplyMirrors $P $pc $margs $all
                        }
                        set rt [expr {$vf ne "" ? "int" : "obj"}]
                        if {[lindex $res 0] eq "xcall"} { set rt [dict get $registry [lindex $res 1] sig ret] }
                        switch -- $rt {
                            int - bool { lappend stack [V int] }
                            double { lappend stack [V double] }
                            char { lappend stack [V char] }
                            default {
                                if {[string match ::* $rt]} { set newRec $rt }
                                lappend stack [expr {$newRec ne "" ? [V obj rec $newRec] : [V obj]}]
                            }
                        }
                    }
                    rec { lappend stack [V obj rec $newRec] }
                }
            }
            default {
                # binary operators
                set b $top; set x [lindex $stack end-1]
                set stack [lrange $stack 0 end-2]
                if {$op in $intOnly} {
                    set ta [needInt $P $pc $x "operator [OpName $op]"]
                    set tb [needInt $P $pc $b "operator [OpName $op]"]
                    lappend stack [V [expr {"none" in [list $ta $tb] ? "none" : "int"}]]
                } elseif {$op in $arith} {
                    set ta [needNum $P $pc $x "operator [OpName $op]"]
                    set tb [needNum $P $pc $b "operator [OpName $op]"]
                    if {"none" in [list $ta $tb]} { lappend stack [V none] } \
                    elseif {$ta eq "int" && $tb eq "int"} { lappend stack [V int] } \
                    elseif {"double" in [list $ta $tb]} { lappend stack [V double] } \
                    else { lappend stack [V num] }
                } elseif {$op in $compare} {
                    if {[CompareKinds $P $pc $op $x $b] eq "dyn"} { dict set calls $pc cmpdyn }
                    lappend stack [V int]
                } else {
                    Err $P $pc "bytecode operation \"$op\" is not handled"
                }
            }
        }
        dict set outs $pc $stack
        foreach s $succ {
            dict set preds $s $pc 1
            set sassigned $assigned
            if {[llength $extra] && $s == [lindex $extra 0]} { set sassigned [lindex $extra 1] }
            set sstack [dict getdef $sstacks $s $stack]
            if {![dict exists $states $s]} {
                dict set states $s [list $sstack $sassigned]; lappend work $s; continue
            }
            lassign [dict get $states $s] ostack oassigned
            if {[llength $ostack] != [llength $sstack]} { Err $P $s "inconsistent stack depth at merge" }
            set nstack [lmap p $ostack q $sstack {join $P $s $p $q "value"}]
            set nassigned [dict filter $oassigned script {k v} {dict exists $sassigned $k}]
            if {$nstack ne $ostack || [dict size $nassigned] != [dict size $oassigned]} {
                dict set states $s [list $nstack $nassigned]
                if {$s ni $work} { lappend work $s }
            }
        }
    }
    dict set recTs $recKey $curRec
    dict create localT $localT states $states outs $outs calls $calls incrInit $incrInit \
        nullable $nullable checks $checks mirrors $mirrors unlinked $unlinked iters $iters \
        rets $rets targets $targets changed $changed ucache $ucache fe $fe \
        exits $exits abn $abn preds $preds recT $curRec recErrs $recErrs
}

# a direct call of tgt, which may end with other codes than ok and error
# (return -code/-level): what the caller does with them, as Tcl's
# bytecode and procedure epilogue do
proc ::tjit::analyze::CalleeExits {P pc tgt} {
    variable exitsOf
    upvar 1 exits exits abn abn rets rets bc bc
    set xs [dict getdef $exitsOf $tgt {}]
    if {![llength $xs]} return
    set r [RangeAt $bc $pc]
    if {[lindex $r 0] eq "catch"} { dict set abn $pc catch; return }
    dict set abn $pc out
    foreach x $xs {
        lassign $x code level
        if {$level > 0} {
            # TCL_RETURN: this procedure returns too, one level less
            set y [list $code [expr {$level - 1}]]
            if {$y eq {0 0}} { lappend rets obj; continue }
            if {$y eq {1 0}} continue
            if {$y ni $exits} { lappend exits $y }
        } elseif {$code in {3 4}} {
            if {[lindex $r 0] eq "loop"} {
                Err $P $pc "$tgt may return -code [expr {$code == 3 ? "break" : "continue"}], inside a loop"
            }
            # out of a loop: Tcl's error "invoked break outside of a loop"
        } elseif {$x ni $exits} {
            lappend exits $x
        }
    }
}

# the variable v gets a value of kind t; rec: a record of that type (§60),
# * any other value, "" no value yet
proc ::tjit::analyze::SetVar {P pc localTVar changedVar v t {rec *}} {
    upvar 1 $localTVar localT $changedVar changed
    # a temporary of Tcl's compiler has no name: `dict merge $p ...` builds
    # its result, a dict with any keys, in one that starts as $p
    if {$rec ne "" && [VarName $P $v] eq ""} { set rec * }
    if {$t ne "none"} { SetRec changed $v $rec }
    set old [dict get $localT $v]
    set new [joinVar $P $pc $old $t [VarName $P $v]]
    if {$new ne $old} { dict set localT $v $new; set changed 1 }
}

# ---------------------------------------------------------------- records (§60)
#
# Values known to be of a record type (attr rec: parameters and results
# declared with it, its constructors, its record fields) have their fields
# accessed directly: `dict get`, `dict exists`, `dict getdef` on the value,
# `dict set`, `dict incr`, `dict lappend`, `dict append` on a variable that
# only ever holds records of one type.  In calls: {rec FORM NPOP RECORD ...}
#   get PATH TYPE       the field at PATH, the field indexes from the record
#   getk NK             dict get with keys known at run time, or going on
#                       into a dict field (jt_rec_getk)
#   existsk NK          the same, dict exists
#   true, false         dict exists, known here
#   set PATH TYPE       dict set of a field
#   incr PATH AMOUNT    dict incr of an int field
#   opk NK HASVALUE OP  jt_rec_opv
# An error of use (a field the record does not have) is only an error if
# the variable is still of that type at the end: recErrs, raised by Module.

proc ::tjit::analyze::SetRec {changedVar v rec} {
    upvar 1 $changedVar changed
    variable curRec
    if {$rec eq ""} return
    set old [dict getdef $curRec $v ""]
    if {$old eq $rec || $old eq "*"} return
    dict set curRec $v [expr {$old eq "" ? $rec : "*"}]
    set changed 1
}
# the record type of variable v, or ""
proc ::tjit::analyze::RecVar {v} {
    variable curRec
    set r [dict getdef $curRec $v ""]
    expr {$r eq "*" ? "" : $r}
}
proc ::tjit::analyze::RecErr {pc msg} {
    variable recErrs
    if {![dict exists $recErrs $pc]} { dict set recErrs $pc $msg }
}
# the fields that keys (abstract values) name from record R:
#   {ok PATH TYPE} | {run} (known at run time) | {bad RECORD FIELD}
proc ::tjit::analyze::RecPath {R keys} {
    set path {}; set t $R
    foreach k $keys {
        if {![string match ::* $t] || ![HasA $k text]} { return run }
        set f [::tjit::rec::Field $t [A $k text]]
        if {$f eq ""} { return [list bad $t [A $k text]] }
        lappend path [lindex $f 0]
        set t [lindex $f 1]
    }
    list ok $path $t
}
# the value of a field of type t
proc ::tjit::analyze::RecValue {t} {
    switch -glob -- $t {
        int - bool { V int }
        double { V double }
        ::* { V obj rec $t }
        default { V obj }
    }
}
# dict get/exists/getdef on a record: {CALLS VALUE}, or "" if it is not one
proc ::tjit::analyze::RecGet {pc op a stack} {
    set nk [lindex $a 0]
    set def [expr {$op eq "dictGetDef"}]
    set n [expr {$nk + 1 + $def}]
    if {$nk < 1 || [llength $stack] < $n} { return "" }
    set words [lrange $stack end-[expr {$n - 1}] end]
    set o [lindex $words 0]
    if {[K $o] ne "obj" || ![HasA $o rec]} { return "" }
    foreach w $words { if {[K $w] ni {int double num char obj}} { return "" } }
    set R [A $o rec]
    set p [RecPath $R [lrange $words 1 $nk]]
    set what [dict get {dictGet "dict get" dictExists "dict exists" dictGetDef "dict getdef"} $op]
    switch -- [lindex $p 0] {
        ok {
            if {$op eq "dictExists"} { return [list [list rec true $n] [V int]] }
            lassign $p - path t
            return [list [list rec get $n $R $path $t] [RecValue $t]]
        }
        bad {
            if {$op eq "dictExists"} { return [list [list rec false $n] [V int]] }
            if {$def} { return "" }
            RecErr $pc "$what: record [lindex $p 1] has no field \"[lindex $p 2]\""
            return [list [list rec getk $n $R $nk] [V obj]]
        }
    }
    switch -- $op {
        dictGet { list [list rec getk $n $R $nk] [V obj] }
        dictExists { list [list rec existsk $n $R $nk] [V int] }
        default { return "" }
    }
}
# a dict opcode on a variable that holds a record R: its calls entry;
# words: the keys (and the value)
proc ::tjit::analyze::RecSet {pc op a R words what} {
    set n [llength $words]
    set nk [expr {$op eq "dictSet" ? [lindex $a 0] : 1}]
    if {$op eq "dictUnset"} {
        RecErr $pc "$what on a record $R: its fields are fixed (use a dict)"
        return [list rec false $n]
    }
    set dop [dict get {dictSet JT_DICT_SET dictIncrImm JT_DICT_INCR dictLappend JT_DICT_LAPPEND dictAppend JT_DICT_APPEND} $op]
    set run [list rec opk $n $R $nk [expr {$op ne "dictIncrImm"}] $dop]
    set p [RecPath $R [lrange $words 0 $nk-1]]
    if {[lindex $p 0] eq "run"} { return $run }
    if {[lindex $p 0] eq "bad"} {
        RecErr $pc "$what: record [lindex $p 1] has no field \"[lindex $p 2]\""
        return $run
    }
    lassign $p - path t
    set fw "field \"[A [lindex $words $nk-1] text]\" of record $R"
    if {$op eq "dictSet"} {
        if {$t eq "int" && [K [lindex $words end]] eq "double"} { RecErr $pc "$what: $fw is int, got double"; return $run }
        return [list rec set $n $R $path $t]
    }
    if {$op eq "dictIncrImm" && $t eq "int"} { return [list rec incr $n $R $path [lindex $a 0]] }
    if {$t in {double bool} || [string match ::* $t] || ($op ne "dictIncrImm" && $t eq "int")} {
        RecErr $pc "$what: $fw is [expr {[string match ::* $t] ? "a record $t" : $t}]"
    }
    return $run
}
# NAME new ?field value ...?: {calls entry} with the argument of each field
# ("" the default), or "" when the fields are only known at run time
proc ::tjit::analyze::RecNew {P pc R argv} {
    if {[llength $argv] % 2} { Err $P $pc "wrong # args: should be \"$R new ?field value ...?\"" }
    set at {}; set j 0
    foreach {k v} $argv {
        if {![HasA $k text]} { return "" }
        set fn [A $k text]
        set f [::tjit::rec::Field $R $fn]
        if {$f eq ""} { Err $P $pc "record $R has no field \"$fn\"" }
        if {[dict exists $at $fn]} { return "" }
        if {[lindex $f 1] eq "int" && [K $v] eq "double"} { Err $P $pc "field \"$fn\" of record $R is int, got double" }
        needStr $P $pc $v "field \"$fn\" of record $R"
        dict set at $fn [incr j 2]
    }
    set order {}
    foreach f [dict get $::tjit::rec::records $R] {
        set fn [lindex $f 0]
        if {![dict exists $at $fn] && ![lindex $f 2]} { Err $P $pc "record $R: missing field \"$fn\"" }
        lappend order [dict getdef $at $fn ""]
    }
    list rec new $R $order
}

proc ::tjit::analyze::MarkU {ucacheVar v} {
    upvar 1 $ucacheVar ucache
    if {[K $v] eq "obj" && [HasA $v src]} { dict set ucache [A $v src] 1 }
}

# Which comparisons are statically typable (see docs/design.md §15)
proc ::tjit::analyze::CompareKinds {P pc op x b} {
    set kx [K $x]; set kb [K $b]
    if {$kx in {int double none num} && $kb in {int double none num}} return
    foreach {u w} [list $x $b $b $x] {
        set ku [K $u]; set kw [K $w]
        # char vs char: codepoint order equals Tcl's order for single characters
        if {$ku eq "char" && $kw in {char none}} return
        # char vs a constant of at most one character (digits: same order either way)
        if {$ku eq "char" && [HasA $w text] && [string length [A $w text]] <= 1} return
        # string vs non-numeric constant: always a string comparison in Tcl
        if {$ku in {char obj} && $kw eq "obj" && [HasA $w text] && ![string is double -strict [A $w text]]} return
    }
    # Tcl decides between numeric and string comparison at run time
    return dyn
}

# Specialization (design §32): a call inside the module that passes native
# numbers (int/double, computed: no source text) to parameters declared obj
# (untyped) calls a variant of the procedure with those parameters typed:
# no boxing, and the callee's code is typed too.  The variant is named
# fq%kind,kind.. and analysed with the module (module); one that does not
# compile, or more than maxVariants per procedure, falls back to the
# procedure itself.  The value is the same a Tcl caller would pass: a
# computed number's string is its canonical form.
set ::tjit::analyze::maxVariants 4
proc ::tjit::analyze::Specialize {target argv registry} {
    variable variants; variable badVariants; variable maxVariants
    set base [lindex [split $target %] 0]
    if {$base ne $target} { return $target }
    set sig [dict get $registry $target sig]
    if {[dict get $sig variadic]} { return $target }
    set params [dict get $sig params]
    set kinds {}; set any 0
    foreach p $params v $argv {
        set k obj
        if {$v ne "" && [dict get $p type] eq "obj" && [K $v] in {int double} && ![HasA $v text]} {
            set k [K $v]; set any 1
        }
        lappend kinds $k
    }
    if {!$any} { return $target }
    set name $target%[::join $kinds ,]
    if {[dict exists $badVariants $name]} { return $target }
    if {![dict exists $variants $name]} {
        if {[llength [dict keys $variants $target%*]] >= $maxVariants} { return $target }
        set np {}
        foreach p $params k $kinds { dict set p type $k; lappend np $p }
        dict set sig params $np
        dict set variants $name $sig
    }
    return $name
}

proc ::tjit::analyze::CallType {P pc target argv registry retTypes} {
    variable variants
    set T [expr {[dict exists $variants $target] ? [dict create sig [dict get $variants $target]] : [dict get $registry $target]}]
    set params [dict get $T sig params]
    set n [llength $argv]
    set variadic [dict get $T sig variadic]
    set req [llength [lmap p $params {if {[dict get $p hasDefault] || [dict get $p name] eq "args"} continue; set p}]]
    set max [expr {$variadic ? "inf" : [llength $params]}]
    if {$n < $req || $n > $max} {
        set exp [expr {$req == $max ? $req : "$req..[expr {$variadic ? "" : $max}]"}]
        Err $P $pc "wrong # args in call to $target (expected $exp, got $n)"
    }
    if {$variadic} {
        # the words for args are packed into a list: any value goes
        set fixed [expr {[llength $params] - 1}]
        foreach v [lrange $argv $fixed end] { needStr $P $pc $v "argument of $target" }
        set argv [lrange $argv 0 $fixed-1]
        set params [lrange $params 0 end-1]
    }
    foreach v $argv p $params {
        if {$v eq ""} break
        set pt [vtype [dict get $p type]]
        set what "argument \"[dict get $p name]\" of $target"
        switch -- $pt {
            int { if {[needNum $P $pc $v $what] eq "double"} { Err $P $pc "$what is int, got double" } }
            double { needNum $P $pc $v $what }
            char { if {[K $v] ni {char none}} { Err $P $pc "$what is char, got [Show $v]" } }
            obj { needStr $P $pc $v $what }
        }
    }
    # a variant asked for in this round: analysed in the next
    set rt [dict getdef $retTypes $target none]
    switch -- $rt {
        void { return [V obj text ""] }
        bool { return [V int] }
        string - list - dict { return [V obj] }
        default { return [expr {[string match ::* $rt] ? [V obj rec $rt] : [V $rt]}] }
    }
}

proc ::tjit::analyze::VarName {P idx} {
    dict get [lindex [dict get $P bc vars] $idx] name
}

proc ::tjit::analyze::OpName {op} {
    dict getdef {add + sub - mult * div / mod % expon ** bitand & bitor | bitxor ^
        lshift << rshift >> lt < gt > le <= ge >= eq == neq !=} $op $op
}

proc ::tjit::analyze::precheck {P} {
    set bc [dict get $P bc]
}

# Analyse all procs of a module.  procs: fq -> P.  Returns fq -> info.
proc ::tjit::analyze::module {procs registry} {
    variable deps {}    ;# name -> DepState, filled by resolve
    variable variants {}; variable badVariants {}
    set base [dict keys $procs]
    while 1 {
        try {
            set infos [Module $procs $registry]
        } trap {TJIT VARIANT} {msg opts} {
            # a variant that does not compile: its callers call the procedure
            dict set badVariants $msg 1
            dict unset variants $msg
            set procs [dict filter $procs key {*}$base]
            continue
        }
        break
    }
    # the variants analysed, with their procedure descriptions (codegen)
    dict for {name info} $infos {
        if {$name ni $base} { dict set infos $name vP [dict get $variantPs $name] }
    }
    return $infos
}
proc ::tjit::analyze::Module {procs registry} {
    variable variants
    upvar 1 variantPs variantPs
    set variantPs {}
    set retTypes {}
    variable exitsOf {}
    variable recTs {}     ;# proc -> its variables that hold records (§60)
    # procedures of the module whose upvar into the caller's frame names a
    # parameter: callable directly, the variables passed by reference (§48)
    variable refParams {}
    dict for {fq P} $procs {
        set rp [RefParams $P]
        if {$rp ne ""} { dict set refParams $fq $rp }
    }
    dict for {fq P} $procs {
        precheck $P
        set r [dict get $P sig ret]
        dict set retTypes $fq [expr {$r eq "obj" ? "none" : $r}]
    }
    set localTs {}
    dict for {fq P} $procs {
        set lt {}
        set i 0
        set params [dict get $P sig params]
        foreach v [dict get $P bc vars] {
            dict set lt $i [expr {$i < [llength $params] ? [vtype [dict get [lindex $params $i] type]] : "none"}]
            incr i
        }
        dict set localTs $fq $lt
    }
    for {set iter 0} {$iter < 50} {incr iter} {
        set moduleChanged 0
        set infos {}
        dict for {fq P} $procs {
            set lt [dict get $localTs $fq]
            for {set k 0} {$k < 50} {incr k} {
                set info [Variant $P { once $P $lt $registry $retTypes }]
                if {![dict get $info changed]} break
                set lt [dict get $info localT]
            }
            dict set localTs $fq $lt
            dict set infos $fq $info
            if {[lsort [dict get $info exits]] ne [lsort [dict getdef $exitsOf $fq {}]]} {
                dict set exitsOf $fq [dict get $info exits]; set moduleChanged 1
            }
            if {[dict get $P sig ret] eq "obj"} {
                set r none
                foreach t [dict get $info rets] {
                    if {$t eq "none"} continue
                    if {$t eq "junk"} { MErr $P "returns values of different kinds on different paths; declare the return type" }
                    if {$r eq "none"} { set r $t; continue }
                    if {$r eq $t} continue
                    set pair [lsort [list $r $t]]
                    if {$pair in {{char obj} {obj void} {char void}}} { set r obj; continue }
                    if {$r in {int double num} && $t in {int double num}} { set r num; continue }
                    # numbers and strings (or nothing): a string, as in Tcl
                    if {$r in {int double num char obj void} && $t in {int double num char obj void}} { set r obj; continue }
                    MErr $P "returns values of kinds $r and $t; declare the return type"
                }
                # a number decided at run time is returned as a Tcl value
                if {$r eq "num"} { set r obj }
                if {$r ne [dict get $retTypes $fq]} { dict set retTypes $fq $r; set moduleChanged 1 }
            }
        }
        # variants the calls asked for: analysed in the next round
        dict for {name sig} $variants {
            if {[dict exists $procs $name]} continue
            set P [dict get $procs [lindex [split $name %] 0]]
            dict set P sig $sig
            dict set P idx [dict size $procs]
            dict set P variant $name
            dict set procs $name $P
            dict set variantPs $name $P
            set r [dict get $sig ret]
            dict set retTypes $name [expr {$r eq "obj" ? "none" : $r}]
            set lt {}
            set i 0
            foreach v [dict get $P bc vars] {
                dict set lt $i [expr {$i < [llength [dict get $sig params]] ? [vtype [dict get [lindex [dict get $sig params] $i] type]] : "none"}]
                incr i
            }
            dict set localTs $name $lt
            set moduleChanged 1
        }
        if {!$moduleChanged} break
    }
    dict for {fq P} $procs {
        set info [dict get $infos $fq]
        set ret [dict get $retTypes $fq]
        if {$ret eq "none" && ![llength [lsearch -all -inline -not [dict get $info rets] none]]} {
            # no path returns (every one raises an error): any type will do
            set ret obj
            dict set retTypes $fq obj
        }
        if {$ret eq "none"} { MErr $P "cannot infer the return type; declare it" }
        dict for {v t} [dict get $info localT] {
            if {$t eq "none" && [Used $info $v]} {
                MErr $P "cannot infer the type of variable \"[VarName $P $v]\""
            }
        }
        dict for {epc emsg} [dict get $info recErrs] {
            if {[dict exists $P variant]} { MErr $P $emsg }
            Err $P $epc $emsg
        }
        set rk [vtype $ret]
        foreach t [dict get $info rets] {
            if {$t eq "none"} continue
            if {$t eq "junk" && $rk ne "void"} { MErr $P "returns values of different kinds on different paths" }
            switch -- $rk {
                int { if {$t ni {int num}} { MErr $P "declared to return $ret but returns $t" } }
                double { if {$t ni {int double num}} { MErr $P "declared to return $ret but returns $t" } }
                char { if {$t ne "char"} { MErr $P "declared to return char but returns $t" } }
            }
        }
        dict set info ret $ret
        dict set infos $fq $info
    }
    return $infos
}

# Err for the module checks: in a variant, TJIT VARIANT (module drops it)
proc ::tjit::analyze::MErr {P msg} {
    if {[dict exists $P variant]} {
        return -code error -level 2 -errorcode {TJIT VARIANT} [dict get $P variant]
    }
    tailcall Err $P -1 $msg
}

# run script in the caller; a compile error in a variant (P variant) is
# raised as TJIT VARIANT with the variant's name (module drops it)
proc ::tjit::analyze::Variant {P script} {
    if {![dict exists $P variant]} { return [uplevel 1 $script] }
    try {
        uplevel 1 $script
    } trap {TJIT COMPILE} {} {
        return -code error -errorcode {TJIT VARIANT} [dict get $P variant]
    }
}

proc ::tjit::analyze::Used {info v} {
    dict for {pc st} [dict get $info states] {
        if {[dict exists [lindex $st 1] $v]} { return 1 }
    }
    return 0
}
