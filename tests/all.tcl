# all.tcl -- run every test suite in its own process; exit 1 on any failure
#
#   tclsh9.0 tests/all.tcl ?suite ...?
#
# Environment (JT_LINT, JT_CACHE) is passed through.  tcltest's
# cleanupTests does not set an exit status, so the summary line of each suite
# is checked here, along with JT_LINT reports.

set here [file dirname [file normalize [info script]]]
set suites [expr {[llength $argv] ? $argv : {signature compile strings calls vars numbers cache ffi vec record net threads httpd tier}}]
set tclsh [info nameofexecutable]
set bad {}
foreach s $suites {
    puts "==== $s"
    set code [catch {exec $tclsh [file join $here $s.test] 2>@1} out]
    puts $out
    if {![regexp {Total\s+(\d+)\s+Passed\s+(\d+)\s+Skipped\s+(\d+)\s+Failed\s+(\d+)} $out -> total passed skipped failed]} {
        lappend bad "$s: no summary (exit status $code)"
    } elseif {$failed > 0 || $total == 0} {
        lappend bad "$s: $failed of $total failed"
    }
    # JT_LINT=1 reports gcc warnings on generated C without failing a test
    if {[set n [llength [regexp -all -inline {JT_LINT \(} $out]]]} {
        lappend bad "$s: $n lint report(s)"
    }
}
if {[llength $bad]} {
    puts "\nFAILED:\n  [join $bad "\n  "]"
    exit 1
}
puts "\nall suites passed: [join $suites {, }]"
