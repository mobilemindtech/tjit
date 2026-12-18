# frontend.tcl -- Tcl bytecode loader (tcl::unsupported::getbytecode)
#
# The bytecode format is unsupported API and changes between Tcl versions,
# so everything version specific lives here.  The rest of the compiler sees
# normalised instructions:  {pc op argList}
#   op   : opcode name without its operand-width suffix (push1/push4 -> push,
#          incrScalar1Imm -> incrScalarImm, jumpTrue4 -> jumpTrue, ...)
#   args : literal / local indexes as integers, jump targets as absolute pcs

namespace eval ::tjit::frontend {
    # Opcodes understood by the analyser (Tcl 9.0 and 9.1).  Anything else
    # is reported as outside the subset.  9.1 renamed the 4-byte forms
    # (push4 -> push), which the suffix normalisation already covers, and
    # added isEmpty, jumpTableNum, errorPrefixEq and uplevel; swap becomes reverse 2.
    # dictPut, dictRemove and arithSeries (lseq) run as commands
    # (analyze::Fallback).
    variable supported90 {
        push loadScalar storeScalar incrScalarImm incrScalar pop dup over reverse nop
        startCommand jump jumpTrue jumpFalse jumpTable done returnImm invokeStk
        add sub mult div mod expon uminus uplus not bitnot
        bitand bitor bitxor lshift rshift
        lt gt le ge eq neq tryCvtToNumeric
        streq strneq strcmp strlen strindex strrange strrangeImm strcat strclass
        strfind strrfind strmatch strcaseLower strcaseUpper strcaseTitle
        appendScalar lappendScalar lappendList
        list listLength listIndex listIndexImm listRangeImm listIn listNotIn
        foreach_start foreach_step foreach_end
        numericType tryCvtToBoolean invokeReplace jtBoolOr
        variable upvar nsupvar loadArray storeArray incrArrayImm incrArray appendArray
        lappendArray existScalar existArray unsetScalar unsetArray arrayExistsImm arrayMakeImm
        loadStk storeStk incrStkImm incrStk appendStk lappendStk loadArrayStk storeArrayStk
        incrArrayStkImm incrArrayStk appendArrayStk lappendArrayStk existStk existArrayStk
        unsetStk unsetArrayStk currentNamespace originCmd
        beginCatch endCatch pushResult pushReturnCode pushReturnOpts syntax returnStk dictSet
        break continue infoLevelArgs infoLevelNumber resolveCmd exprStk
        expandStart expandStkTop invokeExpanded lmap_collect regexp strmap
        isEmpty jumpTableNum errorPrefixEq uplevel
        dictFirst dictNext dictIncrImm dictLappend dictAppend tailcall tailcallList
        lappendListArray lappendListStk lappendListArrayStk
        dictUnset verifyDict dictUpdateStart dictUpdateEnd dictExpand dictRecombineImm dictRecombineStk
    }
}

proc ::tjit::frontend::supported {} {
    variable supported90
    if {[package vsatisfies [info tclversion] 9.0-9.2]} { return $supported90 }
    return -code error -errorcode {TJIT UNSUPPORTED VERSION} \
        "tjit: Tcl [info patchlevel] is not supported yet (bytecode front-end exists for 9.0)"
}

# Load the bytecode of a body compiled as a lambda in namespace $ns (same
# compilation as a proc body, without defining any helper command).
proc ::tjit::frontend::load {arglist body ns} {
    supported
    # a switch Tcl does not compile (patterns with backslash escapes) is
    # rewritten as if/elseif, which it does (design.md §36)
    for {set n 0} {$n < 1000} {incr n} {
        set d [tcl::unsupported::getbytecode lambda [list $arglist $body $ns]]
        set nb [RewriteSwitch $body $d]
        if {$nb eq ""} break
        set body $nb
    }
    set ins {}
    dict for {pc i} [dict get $d instructions] {
        set op [lindex $i 0]
        regsub {^(.*[a-zA-Z_])(1|4)(Imm)?$} $op {\1\3} op
        if {$op eq "swap"} { lappend ins $pc reverse 2; continue }   ;# 9.1
        set args {}
        foreach a [lrange $i 1 end] {
            switch -regexp -matchvar m -- $a {
                {^[@%?](\d+)$}  {lappend args [lindex $m 1]}
                {^pc (\d+)$}    {lappend args [lindex $m 1]}
                default         {lappend args $a}
            }
        }
        lappend ins $pc $op $args
    }
    set ins [BoolPeephole $ins [dict get $d literals]]
    set vars {}
    foreach v [dict get $d variables] {
        lassign $v flags name
        lappend vars [dict create name $name flags $flags]
    }
    # upvar with a computed level-or-name (upvar $n v) is not compiled, and
    # a v the body uses only as a name passed to commands is no compiled
    # local: one is added, so the link exists and those commands see it
    set names [lmap v $vars {dict get $v name}]
    foreach n [UpvarNames $d] {
        if {$n ni $names} { lappend vars [dict create name $n flags {}]; lappend names $n }
    }
    # command map for error messages: innermost command wins
    set cmds {}
    foreach c [dict get $d commands] {
        lappend cmds [list [dict get $c codefrom] [dict get $c codeto] \
            [dict get $c scriptfrom] [dict get $c script]]
    }
    dict create ins $ins lits [dict get $d literals] vars $vars \
        exceptions [dict get $d exception] cmds $cmds body $body \
        aux [dict get $d auxiliary]
}

# The literal words of the upvar commands Tcl left uncompiled that may be
# local names
proc ::tjit::frontend::UpvarNames {d} {
    set lits [dict get $d literals]
    set ins [dict get $d instructions]
    set out {}
    dict for {pc i} $ins {
        if {![regexp {^push[14]? @(\d+)$} $i -> li] || [lindex $lits $li] ni {upvar ::upvar}} continue
        set best ""; set bl inf
        foreach c [dict get $d commands] {
            if {$pc >= [dict get $c codefrom] && $pc <= [dict get $c codeto]
                    && [dict get $c codeto] - [dict get $c codefrom] < $bl} {
                set best $c; set bl [expr {[dict get $c codeto] - [dict get $c codefrom]}]
            }
        }
        if {$best eq "" || ![string match upvar* [string trimleft [dict get $best script] :]]} continue
        dict for {q j} $ins {
            if {$q <= $pc || $q > [dict get $best codeto]} continue
            if {[regexp {^push[14]? @(\d+)$} $j -> lj] && [regexp {^[A-Za-z_]\w*$} [lindex $lits $lj]]} {
                lappend out [lindex $lits $lj]
            }
        }
    }
    lsort -unique $out
}

# The body with one switch command that Tcl left uncompiled (it pushes the
# word "switch" and invokes the command) written as if/elseif; "" if none
# can be.
proc ::tjit::frontend::RewriteSwitch {body d} {
    set lits [dict get $d literals]
    set cands {}
    dict for {pc i} [dict get $d instructions] {
        if {![regexp {^push[14]? @(\d+)$} $i -> li] || [lindex $lits $li] ne "switch"} continue
        # the innermost command around the push
        set best ""; set bl inf
        foreach c [dict get $d commands] {
            if {$pc >= [dict get $c codefrom] && $pc <= [dict get $c codeto]
                    && [dict get $c codeto] - [dict get $c codefrom] < $bl} {
                set best $c; set bl [expr {[dict get $c codeto] - [dict get $c codefrom]}]
            }
        }
        if {$best ne ""} { lappend cands $best }
    }
    foreach c $cands {
        set from [dict get $c scriptfrom]; set to [dict get $c scriptto]
        set new [SwitchToIf [string range $body $from $to]]
        if {$new ne ""} { return [string replace $body $from $to $new] }
    }
    return ""
}

# switch ?options? value {pattern body ...} as if/elseif: the value goes
# into a local first unless it is a plain variable read; "" if the form
# is not one handled (several words for the patterns, -matchvar...)
proc ::tjit::frontend::SwitchToIf {script} {
    if {![regexp {^switch(\s.*)$} $script -> rest]} return
    set mode exact; set nocase 0
    while {[regexp {^\s+(-\S*)(.*)$} $rest -> o r2]} {
        set rest $r2
        if {$o eq "--"} break
        switch -- $o {
            -exact { set mode exact }
            -glob { set mode glob }
            -regexp { set mode regexp }
            -nocase { set nocase 1 }
            default return
        }
    }
    set rest [string trim $rest]
    # the last word: one braced word
    set v ""
    for {set i 1} {$i < [string length $rest]} {incr i} {
        if {[string index $rest $i] ne "\{" || ![string is space [string index $rest $i-1]]} continue
        set w [string range $rest $i end]
        if {[string index $w end] ne "\}" || ![info complete $w]} continue
        if {[catch {llength $w} n] || $n != 1 || [lindex $w 0] ne [string range $w 1 end-1]} continue
        set v [string trimright [string range $rest 0 $i-1]]
        break
    }
    if {$v eq ""} return
    # the value: one word
    if {[regexp {^\$(?:[\w:]+|\{[^\}]*\})$} $v]} {
        set sv $v; set pre ""
    } else {
        if {!([regexp {^\[.*\]$} $v] && [info complete [string range $v 1 end-1]])
                && ![regexp {^\$[\w:]+\([^()\s]*\)$} $v] && ![regexp {^"[^"]*"$} $v]
                && ![regexp {^[^\s$\[\]{}"\\;]+$} $v]} return
        set sv {$__jt_switch}; set pre "set __jt_switch $v; "
    }
    set L [string range $w 1 end-1]
    if {[catch {llength $L} n] || $n == 0 || $n % 2} return
    if {[lindex $L end] eq "-"} return
    set nc [expr {$nocase ? "-nocase " : ""}]
    set out {}; set conds {}
    set k 0
    foreach {pat b} $L {
        set q [list $pat]
        incr k 2
        if {$pat eq "default" && $k == [llength $L]} {
            # default: only as the last pattern
            lappend conds 1
        } else {
            lappend conds [switch -- $mode {
                exact  { set _ "\[string equal $nc$sv $q\]" }
                glob   { set _ "\[string match $nc$q $sv\]" }
                regexp { set _ "\[regexp $nc-- $q $sv\]" }
            }]
        }
        if {$b eq "-"} continue
        set cond [join $conds " || "]
        if {"1" in $conds} {
            if {![llength $out]} { lappend out if 1 $b } else { lappend out else $b }
        } else {
            lappend out [expr {[llength $out] ? "elseif" : "if"}] $cond $b
        }
        set conds {}
    }
    return "$pre$out"
}

# Source context of a pc: {line script} (line is 1-based within the body)
proc ::tjit::frontend::where {bc pc {mode inner}} {
    # mode "enclosing": the command must start strictly before pc (used for
    # catch ranges, whose first pc is the first command of the caught script)
    set best ""; set bestLen inf
    foreach c [dict get $bc cmds] {
        lassign $c from to sfrom script
        if {$mode eq "enclosing" && $from >= $pc} continue
        if {$pc >= $from && $pc <= $to && ($to - $from) < $bestLen} {
            set best $c; set bestLen [expr {$to - $from}]
        }
    }
    if {$best eq ""} { return {} }
    lassign $best from to sfrom script
    set line [expr {[regexp -all \n [string range [dict get $bc body] 0 $sfrom-1]] + 1}]
    list $line [string trim $script]
}

# `string is true|false ?-strict? $s` compiles to
#     tryCvtToBoolean; jumpTrue T; <false branch>; T: not ...
# where the taken edge carries the string (a valid boolean) and the false
# branch an int, which would meet at T with different kinds.  The sequence up
# to T becomes one synthetic instruction
#     jtBoolOr MODE   value -> its boolean value, or else (not a boolean):
#                     eq: value eq ""   ne: value ne ""   0 / 1: constant
proc ::tjit::frontend::BoolPeephole {ins lits} {
    set n [llength $ins]
    set out {}
    for {set i 0} {$i < $n} {incr i 3} {
        lassign [lrange $ins $i $i+2] pc op a
        if {$op eq "tryCvtToBoolean" && [lindex $ins $i+4] eq "jumpTrue"} {
            set T [lindex $ins $i+5 0]
            # false branch: {push ""; streq|strneq} or {pop; push "0"|"1"}
            set b [lrange $ins $i+6 $i+11]
            lassign $b p1 o1 a1 p2 o2 a2
            set p3 [lindex $ins $i+12]
            set mode ""
            if {$p3 == $T} {
                if {$o1 eq "push" && [lindex $lits [lindex $a1 0]] eq "" && $o2 in {streq strneq}} {
                    set mode [expr {$o2 eq "streq" ? "eq" : "ne"}]
                } elseif {$o1 eq "pop" && $o2 eq "push" && [lindex $lits [lindex $a2 0]] in {0 1}} {
                    set mode [lindex $lits [lindex $a2 0]]
                }
            }
            if {$mode ne "" && [lindex $ins $i+13] eq "not"} {
                lappend out $pc jtBoolOr [list $mode]
                incr i 9        ;# skip jumpTrue and the two branch instructions
                continue
            }
        }
        lappend out $pc $op $a
    }
    return $out
}

