# sqlfunc.tcl ?N? -- a user-defined SQL function (a C callback of SQLite):
# SELECT sum(f(a)) over N rows, with f a tjit::proc (called directly by the
# callback), a Tcl proc (through the callback), and through Tcl's own
# sqlite3 package (db function).
set here [file dirname [file normalize [info script]]]
set auto_path [linsert $auto_path 0 [file join $here .. lib]]
package require tjit
set N [expr {$argc ? [lindex $argv 0] : 200000}]
tjit::ffi::lib sqlite3 {libsqlite3.so.0 libsqlite3.so libsqlite3.dylib sqlite3.dll libsqlite3-0.dll}
namespace eval ::sql {
    tjit::ffi::callback sqlfn {ctx:pointer n:int argv:pointer[n]}
    tjit::ffi::func sqlite3 sqlite3_open {filename:string db:pointer.sqlite3:out} int
    tjit::ffi::func sqlite3 sqlite3_exec {db:pointer.sqlite3 sql:string cb:pointer arg:pointer err:pointer} int
    tjit::ffi::func sqlite3 sqlite3_prepare_v2 {db:pointer.sqlite3 sql:string n:int stmt:pointer.stmt:out tail:pointer:out} int
    tjit::ffi::func sqlite3 sqlite3_step {stmt:pointer.stmt} int
    tjit::ffi::func sqlite3 sqlite3_finalize {stmt:pointer.stmt} int
    tjit::ffi::func sqlite3 sqlite3_column_int64 {stmt:pointer.stmt i:int} int64
    tjit::ffi::func sqlite3 sqlite3_value_int64 {v:pointer} int64
    tjit::ffi::func sqlite3 sqlite3_result_int64 {ctx:pointer v:int64}
    tjit::ffi::func sqlite3 sqlite3_create_function_v2 \
        {db:pointer.sqlite3 name:string n:int enc:int app:pointer f:callback.sqlfn step:pointer final:pointer destroy:pointer} int

    # f(a) = 2a + 1, compiled and interpreted
    tjit::proc fj {ctx n argv} { sqlite3_result_int64 $ctx [expr {2 * [sqlite3_value_int64 [lindex $argv 0]] + 1}] }
    proc ft {ctx n argv} { sqlite3_result_int64 $ctx [expr {2 * [sqlite3_value_int64 [lindex $argv 0]] + 1}] }

    tjit::proc query {db sql} int {
        sqlite3_prepare_v2 $db $sql -1 st tail
        sqlite3_step $st
        set s [sqlite3_column_int64 $st 0]
        sqlite3_finalize $st
        return $s
    }
}
sql::sqlite3_open :memory: db
sql::sqlite3_exec $db "CREATE TABLE t(a INTEGER); WITH RECURSIVE c(x) AS (SELECT 0 UNION ALL SELECT x+1 FROM c WHERE x < [expr {$N-1}]) INSERT INTO t SELECT x FROM c" NULL NULL NULL
# SQLITE_UTF8 | SQLITE_DETERMINISTIC
sql::sqlite3_create_function_v2 $db fj 1 0x801 NULL ::sql::fj NULL NULL NULL
sql::sqlite3_create_function_v2 $db ft 1 0x801 NULL ::sql::ft NULL NULL NULL

package require sqlite3
sqlite3 tdb :memory:
tdb eval "CREATE TABLE t(a INTEGER); WITH RECURSIVE c(x) AS (SELECT 0 UNION ALL SELECT x+1 FROM c WHERE x < [expr {$N-1}]) INSERT INTO t SELECT x FROM c"
tdb function fp -deterministic {apply {a { expr {2 * $a + 1} }}}

proc ms {script} {
    uplevel 1 $script
    set best Inf
    for {set i 0} {$i < 3} {incr i} { set best [expr {min($best, [lindex [time {uplevel 1 $script}] 0])}] }
    format %.1f [expr {$best / 1000.0}]
}
set r1 [sql::query $db "SELECT sum(fj(a)) FROM t"]
set r2 [sql::query $db "SELECT sum(ft(a)) FROM t"]
set r3 [tdb eval "SELECT sum(fp(a)) FROM t"]
set tj [ms {sql::query $db "SELECT sum(fj(a)) FROM t"}]
set tt [ms {sql::query $db "SELECT sum(ft(a)) FROM t"}]
set tp [ms {tdb eval "SELECT sum(fp(a)) FROM t"}]
puts "N=$N  results equal: [expr {$r1 == $r2 && $r2 == $r3}] ($r1)"
puts [format "f a tjit::proc (direct):  %8s ms" $tj]
puts [format "f a Tcl proc (callback):  %8s ms   %.1fx slower" $tt [expr {$tt / $tj}]]
puts [format "sqlite3 package function: %8s ms   %.1fx slower" $tp [expr {$tp / $tj}]]
