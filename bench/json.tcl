# json.tcl -- phase 2 benchmark: a JSON tokenizer in pure Tcl, interpreted vs tjit::proc
#   tclsh9.0 bench/json.tcl ?sizeKB?
set here [file dirname [file normalize [info script]]]
set auto_path [linsert $auto_path 0 [file join $here .. lib]]
package require tjit
set sizeKB [expr {[llength $argv] ? [lindex $argv 0] : 1024}]

# ---- the code under test: plain Tcl
set tokenize {
    set toks {}
    set i 0
    set n [string length $s]
    while {$i < $n} {
        set c [string index $s $i]
        if {$c eq " " || $c eq "\t" || $c eq "\n" || $c eq "\r"} { incr i; continue }
        if {$c eq "\{" || $c eq "\}" || $c eq "\[" || $c eq "\]" || $c eq ":" || $c eq ","} {
            lappend toks $c
            incr i
        } elseif {$c eq "\""} {
            set j [expr {$i + 1}]
            while {$j < $n} {
                set d [string index $s $j]
                if {$d eq "\\"} { incr j 2; continue }
                if {$d eq "\""} break
                incr j
            }
            if {$j >= $n} { error "unterminated string at $i" }
            lappend toks [string range $s $i $j]
            set i [expr {$j + 1}]
        } elseif {[string is digit $c] || $c eq "-"} {
            set j $i
            while {$j < $n && [string first [string index $s $j] "0123456789+-.eE"] >= 0} { incr j }
            lappend toks [string range $s $i [expr {$j - 1}]]
            set i $j
        } elseif {[string range $s $i [expr {$i + 3}]] in {true null}} {
            lappend toks [string range $s $i [expr {$i + 3}]]
            incr i 4
        } elseif {[string range $s $i [expr {$i + 4}]] eq "false"} {
            lappend toks false
            incr i 5
        } else {
            error "unexpected \"$c\" at $i"
        }
    }
    return $toks
}
# same scanner, counting tokens instead of building a list (no allocation)
set count [string map {
    {set toks {}} {set toks 0}
    {lappend toks $c} {incr toks}
    {lappend toks [string range $s $i $j]} {incr toks}
    {lappend toks [string range $s $i [expr {$j - 1}]]} {incr toks}
    {lappend toks [string range $s $i [expr {$i + 3}]]} {incr toks}
    {lappend toks false} {incr toks}
} $tokenize]

namespace eval ::jb {}
namespace eval ::ib {}
namespace eval ::jb [list tjit::proc tokenize {s:string} list $tokenize]
namespace eval ::jb [list tjit::proc count {s:string} int $count]
proc ::ib::tokenize {s} $tokenize
proc ::ib::count {s} $count

# ---- test document
proc mkdoc {kb} {
    set items {}
    set i 0
    set doc "\["
    set len 0
    while {$len < $kb * 1024} {
        if {$i} { append doc ",\n" }
        append doc [set item [format {  {"id": %d, "name": "item %d \"quoted\" ação 日本", "price": %s, "tags": ["a", "b\\n", "c"], "ok": %s, "none": null, "nested": {"x": -%d.5e-3, "y": [1, 2, 3]}}} \
            $i $i [expr {$i * 1.25}] [expr {$i % 2 ? "true" : "false"}] $i]]
        incr len [expr {[string length $item] + 2}]
        incr i
    }
    append doc "\n\]"
}
set doc [mkdoc $sizeKB]
set kb [expr {[string length $doc] / 1024.0}]

set t0 [clock microseconds]; tjit::compile ::jb; set ct [expr {([clock microseconds] - $t0) / 1000.0}]

puts "Tcl [info patchlevel], doc [format %.0f $kb] KB ([string length $doc] chars)"
puts [format "jit module compile: %.1f ms\n" $ct]

proc bench {label script} {
    uplevel #0 $script                  ;# warm up (shimmer the doc, first-call compile)
    set us [lindex [uplevel #0 [list timerate $script 3000]] 0]
    puts [format "  %-34s %10.2f ms  %8.1f MB/s" $label [expr {$us / 1000.0}] [expr {$::kb / 1024.0 / ($us / 1e6)}]]
    return $us
}

set ri [::ib::tokenize $doc]; set rj [::jb::tokenize $doc]
puts "tokenize -> list of tokens ([llength $rj] tokens, results [expr {$ri eq $rj ? "identical" : "DIFFER"}])"
set a [bench "interpreted" {::ib::tokenize $doc}]
set b [bench "tjit::proc" {::jb::tokenize $doc}]
puts [format "  speedup: %.1fx\n" [expr {double($a) / $b}]]

puts "count tokens (scan only, [::jb::count $doc] tokens, [expr {[::ib::count $doc] == [::jb::count $doc] ? "identical" : "DIFFER"}])"
set a [bench "interpreted" {::ib::count $doc}]
set b [bench "tjit::proc" {::jb::count $doc}]
puts [format "  speedup: %.1fx" [expr {double($a) / $b}]]

