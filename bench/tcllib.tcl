# tcllib.tcl -- tcllib packages, interpreted vs compiled with tjit
#
#   tclsh9.0 bench/tcllib.tcl ?TCLLIB_MODULES? ?case ...?
#
# For each case: load the package, time the workload interpreted, then turn
# the package's procs into tjit::procs (one module per namespace, so calls
# inside the package are direct C calls; procs that do not compile stay
# interpreted), time it again and check the result is identical.  No type
# annotations: the package's code as it is.

set here [file dirname [file normalize [info script]]]
set tcllib [expr {[llength $argv] ? [lindex $argv 0] : [file normalize [file join $here .. .. tcllib modules]]}]
set only [lrange $argv 1 end]
set auto_path [linsert $auto_path 0 [file join $here .. lib] $tcllib]
package require tjit

# ---------------------------------------------------------------- jitize
proc allProcs {ns} {
    set r [info procs ${ns}::*]
    foreach c [namespace children $ns] { lappend r {*}[allProcs $c] }
    return $r
}
proc procDef {fq} {
    set al {}
    foreach a [info args $fq] {
        if {[info default $fq $a d]} { lappend al [list $a $d] } else { lappend al $a }
    }
    list $al [info body $fq]
}
# Redefine the procs of ns as tjit::procs in module $mod and compile it.
# Returns {compiled total ms}, ms the time of the compilation that succeeded
# (each refusal costs a recompilation of the module without that proc).
# A proc the module cannot compile goes back to a proc.
proc jitize {ns} {
    set procs [allProcs $ns]
    set defs {}
    foreach fq $procs { dict set defs $fq [procDef $fq] }
    set mod jitbench$ns
    set in [dict keys $defs]
    while 1 {
        foreach fq $in {
            lassign [dict get $defs $fq] al body
            namespace eval [namespace qualifiers $fq] [list tjit::proc [namespace tail $fq] $al $body -module $mod]
        }
        set t0 [clock microseconds]
        if {![llength $in] || ![catch {tjit::compile $mod} msg]} break
        # the first proc the compiler names goes back to Tcl; retry
        if {![regexp {^tjit::proc (\S+): } $msg -> bad] || $bad ni $in} {
            # not attributable to one proc: give up on the module
            foreach fq $in { lassign [dict get $defs $fq] al body; proc $fq $al $body }
            return [list 0 [llength $procs] 0]
        }
        set in [lsearch -all -inline -not -exact $in $bad]
        lassign [dict get $defs $bad] al body
        proc $bad $al $body
    }
    list [llength $in] [llength $procs] [expr {([clock microseconds] - $t0) / 1000.0}]
}

# ---------------------------------------------------------------- timing
proc best {n script} {
    set b Inf
    for {set i 0} {$i < $n} {incr i} {
        set t [clock microseconds]
        uplevel #0 $script
        set d [expr {[clock microseconds] - $t}]
        if {$d < $b} { set b $d }
    }
    return [expr {$b / 1000.0}]
}

# deterministic data
proc bytes {n} {
    set s {}
    for {set i 0} {$i < $n} {incr i} { append s [format %c [expr {($i * 7 + ($i >> 3)) & 0xff}]] }
    return $s
}
proc text {n} {
    set words {alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu}
    set s {}
    for {set i 0} {[string length $s] < $n} {incr i} { append s [lindex $words [expr {$i % 12}]] " " }
    return $s
}

set data64 [bytes 65536]
set data16 [bytes 16384]
set txt [text 65536]
set json "\{\"items\": \["
for {set i 0} {$i < 1500} {incr i} {
    append json [expr {$i ? "," : ""}] "\{\"id\": $i, \"name\": \"item $i\", \"tags\": \[\"a\", \"b\"\], \"price\": [expr {$i * 1.25}], \"ok\": true\}"
}
append json "\]\}"
set csvlines {}
for {set i 0} {$i < 3000} {incr i} { lappend csvlines "$i,\"name, $i\",[expr {$i * 3}],\"quoted \"\"x\"\"\",end" }
set nums {}
for {set i 0} {$i < 50000} {incr i} { lappend nums [expr {($i * 37 % 1000) / 10.0}] }
set wordlist [lrepeat 300 Robert Rupert Rubin Ashcraft Tymczak Pfister Lloyd Lee]

# case: name package namespaces runs workload ?C reference?
set cases {
    md5        md5              {::md5}               7 {md5::md5 -hex $data64}
    sha1       sha1             {::sha1}              7 {sha1::sha1 -hex $data64}
    sha256     sha256           {::sha2}              7 {sha2::sha256 -hex $data64}
    crc32      crc32            {::crc}               7 {crc::crc32 $data64}
    crc16      crc16            {::crc}               7 {crc::crc16 $data64}
    base32     base32           {::base32}            7 {base32::encode $data64}
    ascii85    ascii85          {::ascii85}           7 {ascii85::encode $data64}
    uuencode   uuencode         {::uuencode}          7 {uuencode::encode $data64}
    rc4        rc4              {::rc4}               7 {rc4::rc4 -hex -key secretkey $data64}
    blowfish   blowfish         {::blowfish}          7 {blowfish::blowfish -hex -mode cbc -dir encrypt -key secretkey -iv 12345678 $data16}
    aes        aes              {::aes}               7 {aes::aes -hex -mode cbc -dir encrypt -key 0123456789abcdef -iv fedcba9876543210 $data16}
    des        des              {::DES ::des}         7 {DES::des -hex -mode cbc -dir encrypt -key secretk! -iv 12345678 $data16}
    json       json             {::json}              7 {json::json2dict $json}
    csv        csv              {::csv}               7 {lmap l $csvlines {csv::split $l}}
    statistics math::statistics {::math::statistics}  7 {math::statistics::basic-stats $nums}
    soundex    soundex          {::soundex}           7 {lmap w $wordlist {soundex::knuth $w}}
}
set refs {
    crc32 {zlib crc32 $data64}
}

puts "Tcl [info patchlevel], options [tjit::configure -opt]"
puts [format "%-11s %10s %10s %8s %9s %10s  %s" case interp(ms) jit(ms) speedup compile procs result]
foreach {name pkg nss runs work} $cases {
    if {[llength $only] && $name ni $only} continue
    if {[catch {package require $pkg} err]} { puts [format "%-11s package not available: %s" $name $err]; continue }
    set ti [best $runs $work]
    set ri [uplevel #0 $work]
    set nc 0; set nt 0; set tc 0
    foreach ns $nss {
        if {![namespace exists $ns]} continue
        lassign [jitize $ns] c t ms
        incr nc $c; incr nt $t
        set tc [expr {$tc + $ms}]
    }
    if {[catch {uplevel #0 $work} rj]} {
        puts [format "%-11s %10.1f %10s %8s %9s %4d/%-4d  jit error: %s" $name $ti - - - $nc $nt [string range [regsub -all {[^ -~]} $rj ?] 0 70]]
        if {[info exists env(BENCH_TRACE)]} { puts [string range $::errorInfo 0 2000] }
        continue
    }
    set tj [best $runs $work]
    set ok [expr {$ri eq $rj ? "identical" : "DIFFERENT"}]
    puts [format "%-11s %10.1f %10.1f %7.1fx %8.0fms %4d/%-4d  %s" $name $ti $tj [expr {$ti / $tj}] $tc $nc $nt $ok]
    if {[dict exists $refs $name]} {
        set tr [best $runs [dict get $refs $name]]
        puts [format "%-11s %10s %10.3f   (C, built into Tcl: jit is %.0fx slower)" "  C ref" "" $tr [expr {$tj / $tr}]]
    }
}
