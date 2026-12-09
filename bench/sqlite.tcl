# sqlite.tcl ?N? -- SQLite from tjit::procs through tjit::ffi::func (direct C
# calls) against Tcl's own sqlite3 package: insert N rows with a prepared
# statement in one transaction, then read them back.
set here [file dirname [file normalize [info script]]]
set auto_path [linsert $auto_path 0 [file join $here .. lib]]
package require tjit
tjit::ffi::lib sqlite3 {libsqlite3.so.0 libsqlite3.so libsqlite3.dylib sqlite3.dll libsqlite3-0.dll}
namespace eval ::sql {
    tjit::ffi::func sqlite3 sqlite3_libversion {} string
    tjit::ffi::func sqlite3 sqlite3_open {filename:string db:pointer.sqlite3:out} int
    tjit::ffi::func sqlite3 sqlite3_close {db:pointer.sqlite3} int
    tjit::ffi::func sqlite3 sqlite3_errmsg {db:pointer.sqlite3} string
    tjit::ffi::func sqlite3 sqlite3_exec {db:pointer.sqlite3 sql:string cb:pointer arg:pointer err:pointer} int
    tjit::ffi::func sqlite3 sqlite3_prepare_v2 {db:pointer.sqlite3 sql:string n:int stmt:pointer.stmt:out tail:pointer:out} int
    tjit::ffi::func sqlite3 sqlite3_step {stmt:pointer.stmt} int
    tjit::ffi::func sqlite3 sqlite3_reset {stmt:pointer.stmt} int
    tjit::ffi::func sqlite3 sqlite3_finalize {stmt:pointer.stmt} int
    tjit::ffi::func sqlite3 sqlite3_bind_int64 {stmt:pointer.stmt i:int v:int64} int
    tjit::ffi::func sqlite3 sqlite3_bind_double {stmt:pointer.stmt i:int v:double} int
    tjit::ffi::func sqlite3 sqlite3_bind_text {stmt:pointer.stmt i:int v:string n:int destructor:intptr} int
    tjit::ffi::func sqlite3 sqlite3_column_int64 {stmt:pointer.stmt i:int} int64
    tjit::ffi::func sqlite3 sqlite3_column_double {stmt:pointer.stmt i:int} double
    tjit::ffi::func sqlite3 sqlite3_column_text {stmt:pointer.stmt i:int} string
}
namespace eval ::sql {
    # SQLITE_TRANSIENT: sqlite copies the text
    variable TRANSIENT -1
    tjit::proc exec {db sql} {
        set rc [sqlite3_exec $db $sql NULL NULL NULL]
        if {$rc != 0} { error "sqlite: [sqlite3_errmsg $db]" }
    }
    tjit::proc insert {db n:int} int {
        if {[sqlite3_prepare_v2 $db "INSERT INTO t(a, b, c) VALUES (?, ?, ?)" -1 st tail] != 0} {
            error "prepare: [sqlite3_errmsg $db]"
        }
        for {set i 0} {$i < $n} {incr i} {
            sqlite3_bind_int64 $st 1 $i
            sqlite3_bind_double $st 2 [expr {$i * 0.5}]
            sqlite3_bind_text $st 3 "row $i" -1 -1
            if {[sqlite3_step $st] != 101} { error "step: [sqlite3_errmsg $db]" }
            sqlite3_reset $st
        }
        sqlite3_finalize $st
        return $n
    }
    tjit::proc total {db} {
        sqlite3_prepare_v2 $db "SELECT a, b, c FROM t" -1 st tail
        set sa 0; set sb 0.0; set len 0
        while {[sqlite3_step $st] == 100} {
            incr sa [sqlite3_column_int64 $st 0]
            set sb [expr {$sb + [sqlite3_column_double $st 1]}]
            incr len [string length [sqlite3_column_text $st 2]]
        }
        sqlite3_finalize $st
        list $sa $sb $len
    }
}

package require sqlite3
set N [expr {$argc ? [lindex $argv 0] : 200000}]
# tjit + direct C calls
sql::sqlite3_open :memory: db
sql::exec $db "CREATE TABLE t(a INTEGER, b REAL, c TEXT)"
sql::insert $db 10; sql::total $db       ;# compile first
sql::exec $db "DELETE FROM t"
set t0 [clock microseconds]
sql::exec $db BEGIN; sql::insert $db $N; sql::exec $db COMMIT
set t1 [clock microseconds]
set rj [sql::total $db]
set t2 [clock microseconds]
# Tcl's sqlite3 package
sqlite3 tdb :memory:
tdb eval {CREATE TABLE t(a INTEGER, b REAL, c TEXT)}
proc tins {n} {
    tdb transaction {
        for {set i 0} {$i < $n} {incr i} {
            set b [expr {$i * 0.5}]; set c "row $i"
            tdb eval {INSERT INTO t(a, b, c) VALUES ($i, $b, $c)}
        }
    }
}
proc ttot {} {
    set sa 0; set sb 0.0; set len 0
    tdb eval {SELECT a, b, c FROM t} {
        incr sa $a; set sb [expr {$sb + $b}]; incr len [string length $c]
    }
    list $sa $sb $len
}
set t3 [clock microseconds]
tins $N
set t4 [clock microseconds]
set rt [ttot]
set t5 [clock microseconds]
puts "N=$N  results equal: [expr {$rj eq $rt}] ($rj)"
puts [format "insert: tjit+FFI %6.1f ms   sqlite3 package %6.1f ms   %.1fx" [expr {($t1-$t0)/1e3}] [expr {($t4-$t3)/1e3}] [expr {double($t4-$t3)/($t1-$t0)}]]
puts [format "select: tjit+FFI %6.1f ms   sqlite3 package %6.1f ms   %.1fx" [expr {($t2-$t1)/1e3}] [expr {($t5-$t4)/1e3}] [expr {double($t5-$t4)/($t2-$t1)}]]
