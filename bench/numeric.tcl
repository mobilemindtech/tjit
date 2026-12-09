# numeric.tcl -- phase 1 benchmark: tjit::proc vs the same body interpreted
#   tclsh9.0 bench/numeric.tcl ?-opt -O2?
set here [file dirname [file normalize [info script]]]
set auto_path [linsert $auto_path 0 [file join $here .. lib]]
package require tjit
if {[llength $argv]} { tjit::configure {*}$argv }

set defs {
    sumsq {n:int} {
        set s 0
        for {set i 0} {$i < $n} {incr i} { set s [expr {$s + $i*$i}] }
        return $s
    }
    fib {n:int} {
        if {$n < 2} { return $n }
        expr {[fib [expr {$n-1}]] + [fib [expr {$n-2}]]}
    }
    collatz {limit:int} {
        set best 0; set arg 0
        for {set n 1} {$n < $limit} {incr n} {
            set x $n; set steps 0
            while {$x != 1} {
                if {$x % 2 == 0} { set x [expr {$x / 2}] } else { set x [expr {3*$x + 1}] }
                incr steps
            }
            if {$steps > $best} { set best $steps; set arg $n }
        }
        return $arg
    }
    gcdsum {n:int} {
        set s 0
        for {set a 1} {$a <= $n} {incr a} {
            for {set b 1} {$b <= $n} {incr b} {
                set x $a; set y $b
                while {$y} { set t [expr {$x % $y}]; set x $y; set y $t }
                incr s $x
            }
        }
        return $s
    }
    mandel {size:int maxiter:int} {
        set inside 0
        for {set py 0} {$py < $size} {incr py} {
            set ci [expr {2.0 * $py / $size - 1.0}]
            for {set px 0} {$px < $size} {incr px} {
                set cr [expr {2.5 * $px / $size - 2.0}]
                set zr 0.0; set zi 0.0; set k 0
                while {$k < $maxiter && $zr*$zr + $zi*$zi <= 4.0} {
                    set t [expr {$zr*$zr - $zi*$zi + $cr}]
                    set zi [expr {2.0*$zr*$zi + $ci}]
                    set zr $t
                    incr k
                }
                if {$k == $maxiter} { incr inside }
            }
        }
        return $inside
    }
}
set calls {
    sumsq   {1000000}
    fib     {25}
    collatz {100000}
    gcdsum  {300}
    mandel  {200 200}
}

namespace eval ::jb {}
namespace eval ::ib {}
foreach {name arglist body} $defs {
    namespace eval ::jb [list tjit::proc $name $arglist $body]
    set sig [::tjit::sig::parse $name $arglist $body]
    proc ::ib::$name [dict get $sig procArgs] $body
}
set t0 [clock microseconds]
tjit::compile ::jb
set ct [expr {([clock microseconds] - $t0) / 1000.0}]

puts "Tcl [info patchlevel], options [tjit::configure -opt]"
puts [format "module compile (5 procs, analysis + codegen + MIR): %.1f ms\n" $ct]
puts [format "%-8s %12s %12s %8s  %s" bench interp(us) jit(us) speedup result]
foreach {name args} $calls {
    set ri [::ib::$name {*}$args]
    set rj [::jb::$name {*}$args]
    set ti [lindex [timerate [list ::ib::$name {*}$args] 2000] 0]
    set tj [lindex [timerate [list ::jb::$name {*}$args] 2000] 0]
    puts [format "%-8s %12.1f %12.1f %7.0fx  %s" $name $ti $tj [expr {$ti/$tj}] [expr {$ri eq $rj ? "ok ($rj)" : "MISMATCH $ri vs $rj"}]]
}
