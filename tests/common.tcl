# common.tcl -- shared test setup
package require tcltest
namespace import ::tcltest::*

set ::jt_here [file dirname [file normalize [info script]]]
set auto_path [linsert $auto_path 0 [file join $::jt_here .. lib]]
package require tjit
# the tests exercise the compiler: no compile cache on disk unless asked
if {![info exists ::env(JT_CACHE)]} { tjit::configure -cache "" }

# Differential testing: compile body as a tjit::proc in its own module and as a
# plain proc, run both on every case, return the list of mismatches.
#   cases: list of argument lists
proc difftest {name arglist ret body cases args} {
    set ns ::dt::$name
    namespace eval $ns {}
    if {$ret eq "-"} {
        namespace eval $ns [list tjit::proc $name $arglist $body {*}$args]
    } else {
        namespace eval $ns [list tjit::proc $name $arglist $ret $body {*}$args]
    }
    set sig [::tjit::sig::parse $name $arglist {*}[expr {$ret eq "-" ? [list $body] : [list $ret $body]}] {*}$args]
    namespace eval ${ns}::ref {}
    proc ${ns}::ref::$name [dict get $sig procArgs] $body
    set bad {}
    foreach c $cases {
        set rc1 [catch {${ns}::$name {*}$c} r1 o1]
        set rc2 [catch {${ns}::ref::$name {*}$c} r2 o2]
        set e1 [expr {$rc1 == 1 ? [dict get $o1 -errorcode] : ""}]
        set e2 [expr {$rc2 == 1 ? [dict get $o2 -errorcode] : ""}]
        # documented divergence: 64-bit overflow is an error where Tcl
        # would produce a bignum
        if {$rc1 == 1 && $e1 eq {TJIT OVERFLOW} && $rc2 == 0
                && [string is entier -strict $r2] && ![string is wideinteger -strict $r2]} continue
        if {$rc1 != $rc2 || $r1 ne $r2 || $e1 ne $e2} {
            lappend bad [list $c jit [list $rc1 $r1 $e1] tcl [list $rc2 $r2 $e2]]
        }
    }
    return $bad
}

# compile error message of a tjit::proc (forces compilation)
proc compileError {name arglist args} {
    set ns ::ce::$name
    namespace eval $ns {}
    namespace eval $ns [list tjit::proc $name $arglist {*}$args]
    if {[catch {tjit::compile $ns} msg opts]} {
        return [list [dict get $opts -errorcode] $msg]
    }
    return "compiled OK"
}

# JT_LINT=1: also compile every generated module with gcc -Wall (catches C
# bugs such as macro variable capture that MIR silently accepts), as the
# module is compiled: rt.h on the minimal rt_tcl.h
if {[info exists ::env(JT_LINT)] && $::env(JT_LINT)} {
    set ::jt_lint_n 0
    trace add execution ::tjit::CompileModule leave {apply {{cmd code res op} {
        if {$code != 0} return
        set m [lindex $cmd 1]
        set csrc [dict get $::tjit::modules $m csrc]
        if {![info exists ::jt_lint_dir]} { set ::jt_lint_dir [file tempdir jt_lint] }
        set lib [file join $::jt_here .. lib]
        set flags {-fsyntax-only -Wall -Wextra -Wno-unused-function -Wno-unused-parameter
                   -Wno-unused-variable -Wno-unused-label -Wno-unused-but-set-variable
                   -Wno-misleading-indentation -Wno-sign-compare}
        foreach {kind prefix} {
            mini "#include \"rt_tcl.h\"\n#define JT_FN extern\n#define JT_MINI_HEADERS\n#include \"rt.h\"\n"
        } {
            set f [file join $::jt_lint_dir m[incr ::jt_lint_n].c]
            set fh [open $f w]; puts $fh "$prefix$csrc"; close $fh
            set inc [tcl::pkgconfig get includedir,runtime]
            if {[catch {exec gcc {*}$flags -I$lib -I$inc $f 2>@1} out] || [string match *warning* $out]} {
                puts stderr "JT_LINT ($kind): module $m ($f):\n$out"
            }
        }
    }}}
}
