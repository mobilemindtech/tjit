# tjit.tcl -- tjit: compile a typed subset of Tcl to native code
# (the backend: libjtmir, on MIR, built in native/)
#
#   tjit::proc name arglist ?rettype? body ?-types spec? ?-module m? ?-inline|-noinline? ?-strict?
#   tjit::compile ?module ...?
#   tjit::dump c|mir|types procName
#   tjit::report procName
#   tjit::tcl ?varNames? script
#   tjit::configure ?-option ?value? ...?
#   tjit::profile procName ?-reset?
#   tjit::cache info|clear
#
# See docs/design.md.

namespace eval ::tjit {
  variable dir [file dirname [file normalize [info script]]]
  variable registry {}      ;# fq -> dict {sig ns module}
  variable modules {}       ;# module -> dict {procs {fq ...} state stubs|counting|compiling|compiled|interp csrc {} infos {} cdef {} calls N gen N}
    # -tierup N: a module runs interpreted (tier 0) for its first N calls,
    # then is compiled; -background 1: compiled (and all its machine code
    # generated) in another thread while it runs interpreted; -outline:
    # cold paths in functions of their own (§59)
  variable config {-enable 1 -onfail error -opt -O2 -perfmap 0 -outline 1 -tierup 0 -background 0 -profile 0}
    # the backend: libjtmir (native/, built on MIR's c2mir), next to this
    # file; without it tjit::procs run interpreted
  variable available [expr {![catch {load [file join $dir libjtmir[info sharedlibextension]] Jtmir}]}]
  variable seq 0
    # compile cache (see CompileModule): $JT_CACHE, else the user's cache
    # directory; "" turns it off
  if {[info exists ::env(JT_CACHE)]} {
    dict set config -cache $::env(JT_CACHE)
  } elseif {[info exists ::env(XDG_CACHE_HOME)] && $::env(XDG_CACHE_HOME) ne ""} {
    dict set config -cache [file join $::env(XDG_CACHE_HOME) tjit]
  } elseif {![catch {file home} h]} {
    dict set config -cache [file join $h .cache tjit]
  } else {
    dict set config -cache ""
  }
  variable memCache {}      ;# file name -> {key entry}, this interpreter
  variable cacheStats {hits 0 misses 0}
}

foreach f {signature frontend analyze codegen ffi record} {
  source [file join $::tjit::dir $f.tcl]
}

namespace eval ::tjit::la {}   ;# private arrays of local arrays (§23)
# typed vectors (§53): ::tjit::data::vec, a command of libjtmir
# and records (§60): ::tjit::data::record (lib/record.tcl)
namespace eval ::tjit::data { namespace export vec record recordname }
# sockets (§55): ::tjit::net::recv/send/sendall/sendfile, commands of libjtmir
namespace eval ::tjit::net { namespace export recv send sendall sendfile sendtimeout fd }
# C functions of other libraries (§44-46): ::tjit::ffi::lib, func, struct...
namespace eval ::tjit::ffi { namespace export lib func struct union callback pointer }
namespace eval ::tjit {
  namespace export proc compile dump configure report tcl cache memtime jit profile
}

proc ::tjit::proc {name arglist args} {
  ::tjit::Define [uplevel 1 {namespace current}] $name $arglist {*}$args
}
proc ::tjit::compile {args} {
  if {![llength $args]} { set args [dict keys $::tjit::modules] }
  foreach m $args { ::tjit::CompileModule $m [dict get $::tjit::config -background] }
}
# tjit::tcl ?varNames? script -- run script interpreted.  Inside a tjit::proc
# the compiler turns it into a call out to Tcl that mirrors the named
# variables (all locals named in the script if varNames is omitted) into the
# frame the script runs in, and reads them back afterwards (§22).
proc ::tjit::tcl {args} {
  if {[llength $args] ni {1 2}} {
    return -code error {wrong # args: should be "tjit::tcl ?varNames? script"}
  }
  set code [catch {uplevel 1 [lindex $args end]} r opts]
  if {$code in {2 3 4}} {
    return -code error -errorcode {TJIT ESCAPECODE} \
            "[lindex {- - return break continue} $code] inside tjit::tcl is not supported"
  }
  dict incr opts -level
  return -options $opts $r
}
proc ::tjit::dump {what name} {
  set fq [::tjit::Qualify [uplevel 1 {namespace current}] $name]
  ::tjit::Dump $what $fq
}
proc ::tjit::report {name} {
  set fq [::tjit::Qualify [uplevel 1 {namespace current}] $name]
  if {![dict exists $::tjit::registry $fq]} { return -code error "\"$fq\" is not a tjit::proc" }
  ::tjit::Report $fq
}
proc ::tjit::configure {args} {
  variable ::tjit::config
  if {[llength $args] == 0} { return $config }
  if {[llength $args] == 1} { return [dict get $config [lindex $args 0]] }
  foreach {k v} $args {
    if {![dict exists $config $k]} { return -code error "unknown option \"$k\": must be [join [dict keys $config] {, }]" }
    if {$k in {-outline -background -profile} && ![string is boolean -strict $v]} { return -code error "expected boolean but got \"$v\"" }
    if {$k eq "-tierup" && !([string is entier -strict $v] && $v >= 0)} { return -code error "expected a count (integer >= 0) but got \"$v\"" }
    if {$k eq "-perfmap"} {
            # /tmp/perf-PID.map for Linux perf: functions generated from now on
      if {![string is boolean -strict $v]} { return -code error "expected boolean but got \"$v\"" }
      if {[info commands ::jtmir::perfmap] eq ""} {
        if {$v} { return -code error "-perfmap needs libjtmir (native/)" }
      } else {
        ::jtmir::perfmap $v
      }
    }
    dict set config $k $v
  }
}

# tjit::cache info   -> dict {dir hits misses memory}
# tjit::cache clear  -> forget the entries in memory and delete the files
# tjit::memtime script ?count?: as time, plus allocations (native/jtmir.c):
# dict us allocs frees held malloc.  An alias: the script runs in the
# caller's frame, as with time.
if {[info commands ::jtmir::memtime] ne ""} {
  interp alias {} ::tjit::memtime {} ::jtmir::memtime
} else {
  proc ::tjit::memtime {args} {
    return -code error "tjit::memtime needs libjtmir (native/)"
  }
}

proc ::tjit::cache {what} {
  variable ::tjit::config; variable ::tjit::memCache; variable ::tjit::cacheStats
  set d [dict get $config -cache]
  switch -- $what {
    info { dict create dir $d {*}$cacheStats memory [dict size $memCache] }
    clear {
      set memCache {}
      if {$d ne ""} { foreach f [glob -nocomplain -directory $d *.jtc] { file delete $f } }
      return
    }
    default { return -code error "bad option \"$what\": must be info or clear" }
  }
}

# tjit::profile procName ?-reset?: the counters of a proc compiled with
# -profile 1 (§59): calls N branches {{line L pc P not N taken N} ...}
# conversions {{line L pc P kind conv|cond|cmp|arg int N double N other N} ...};
# -reset zeroes the counters of its module
proc ::tjit::profile {name args} {
  variable registry; variable modules
  set fq [Qualify [uplevel 1 {namespace current}] $name]
  if {![dict exists $registry $fq]} { return -code error "\"$fq\" is not a tjit::proc" }
  if {$args ni {{} -reset}} { return -code error {wrong # args: should be "tjit::profile procName ?-reset?"} }
  set m [dict get $registry $fq module]
  if {[dict get $modules $m state] ne "compiled"} { return -code error "\"$fq\" is not compiled (yet)" }
  if {![dict exists $modules $m profcmd]} { return -code error "\"$fq\" was compiled without -profile 1" }
  set cmd [dict get $modules $m profcmd]
  if {$args eq "-reset"} { $cmd reset; return }
  set counts [$cmd]
  set bc [dict get $modules $m procs_ir $fq bc]
  set calls 0; set branches {}; set convs {}
  foreach site [dict get $modules $m profsites] {
    lassign $site sfq pc kind base n
    if {$sfq ne $fq && ![string match $fq%* $sfq]} continue
    set c [lrange $counts $base [expr {$base + $n - 1}]]
    if {$kind eq "call"} { incr calls [lindex $c 0]; continue }
    set line [lindex [frontend::where $bc $pc] 0]
    if {$kind eq "branch"} {
      lappend branches [dict create line $line pc $pc not [lindex $c 0] taken [lindex $c 1]]
    } else {
      lassign $c i d o
      lappend convs [dict create line $line pc $pc kind $kind int $i double $d other $o]
    }
  }
  set byLine {apply {{a b} {
    set d [expr {[dict get $a line] - [dict get $b line]}]
    expr {$d ? $d : [dict get $a pc] - [dict get $b pc]}
  }}}
  dict create calls $calls branches [lsort -command $byLine $branches] conversions [lsort -command $byLine $convs]
}

proc ::tjit::Qualify {ns name} {
  if {[string match ::* $name]} { return $name }
  if {$ns eq "::"} { return "::$name" }
  return "${ns}::$name"
}

proc ::tjit::Define {callerNs name arglist args} {
  variable registry; variable modules; variable config; variable available
  set sig::curNs $callerNs     ;# where the names of record types are looked up
  set sig [sig::parse $name $arglist {*}$args]
  set fq [Qualify $callerNs $name]
  set ns [namespace qualifiers $fq]
  if {$ns eq ""} { set ns "::" }
  if {![namespace exists $ns]} { return -code error "can't create tjit::proc \"$name\": unknown namespace" }

  if {!$available || ![dict get $config -enable]} {
        # degrade gracefully: plain Tcl proc with the hints stripped
    uplevel #0 [list ::proc $fq [dict get $sig procArgs] [dict get $sig body]]
    return
  }
  set module [dict get $sig options module]
  if {$module eq ""} { set module $ns }

    # redefinition moving a proc between modules
  if {[dict exists $registry $fq]} {
    set old [dict get $registry $fq module]
    if {$old ne $module} {
      dict set modules $old procs [lsearch -all -inline -not -exact [dict get $modules $old procs] $fq]
      Invalidate $old
    }
  }
  if {[dict exists $registry $fq]} { InvalidateCallers $fq $module }
  dict set registry $fq [dict create sig $sig ns $ns module $module]
  if {![dict exists $modules $module]} {
    dict set modules $module [dict create procs {} state stubs csrc {} infos {} cdef {} calls 0 gen 0]
  }
  set mprocs [dict get $modules $module procs]
  if {$fq ni $mprocs} { dict set modules $module procs [linsert $mprocs end $fq] }
  Invalidate $module
  return
}

# tjit::jit ?-module NAME? ?-norecurse? ?-package PKG ?VERSION??? ?TARGET ...?
#
# Compile procs that already exist (a library's, unmodified, no type
# annotations): each is redefined as a tjit::proc in its own namespace, one
# module per namespace (jit:NS, or NAME for all), and compiled now.  A proc
# the compiler refuses goes back to the proc it was.  TARGET: a namespace
# (its procs, and its children's unless -norecurse), or a proc name or glob
# pattern, resolved in the caller's namespace.  -package requires PKG and
# takes the procs it defined (with the targets, only those among them).
# Returns a dict: compiled {fq ...} refused {fq reason ...}.
proc ::tjit::jit {args} {
  variable registry; variable config
  set module ""; set recurse 1; set pkg ""
  while {[llength $args] && [string match -* [lindex $args 0]]} {
    set args [lassign $args o]
    switch -- $o {
      -module { set args [lassign $args module] }
      -norecurse { set recurse 0 }
      -package {
        set args [lassign $args pkg]
        if {[regexp {^[0-9]} [lindex $args 0]]} { set args [lassign $args pver] }
      }
      -- { break }
      default { return -code error "bad option \"$o\": must be -module, -norecurse, -package or --" }
    }
  }
  set callerNs [uplevel 1 {namespace current}]
  set procs {}
  if {$pkg ne ""} {
    set before [JitAllProcs ::]
    uplevel #0 [list package require $pkg {*}[expr {[info exists pver] ? [list $pver] : {}}]]
    set new [lmap p [JitAllProcs ::] { expr {$p in $before ? [continue] : $p} }]
    if {![llength $args]} { set procs $new }
  }
  foreach t $args {
    set q [Qualify $callerNs $t]
    if {[namespace exists $q]} {
      set found [expr {$recurse ? [JitAllProcs $q] : [lmap p [info procs ${q}::*] { Qualify :: $p }]}]
    } else {
      set found [lmap p [uplevel 1 [list ::info procs $t]] { Qualify [namespace qualifiers $q] [namespace tail $p] }]
      if {![llength $found] && ![string match {*[*?[]*} $t]} {
        return -code error -errorcode {TJIT JIT NOTFOUND} "no proc or namespace \"$t\""
      }
    }
    if {$pkg ne ""} { set found [lmap p $found { expr {$p in $new ? $p : [continue]} }] }
    foreach p $found { if {$p ni $procs} { lappend procs $p } }
  }
    # already tjit::procs, and tjit's own
  set procs [lmap p $procs {
    if {[dict exists $registry $p] || [string match ::tjit::* $p] || [string match ::jtmir::* $p]} continue
    set p
  }]
    # definitions, by module
  set defs {}; set bymod {}
  foreach fq $procs {
    set al {}
    foreach a [info args $fq] {
      if {[info default $fq $a d]} { lappend al [list $a $d] } else { lappend al $a }
    }
    dict set defs $fq [list $al [info body $fq]]
    set ns [namespace qualifiers $fq]; if {$ns eq ""} { set ns :: }
    dict lappend bymod [expr {$module ne "" ? $module : "jit:$ns"}] $fq
  }
  set compiled {}; set refused {}
  set onfail [dict get $config -onfail]
  dict set config -onfail error
  try {
    dict for {mod in} $bymod {
      foreach fq $in { JitDefine $fq [dict get $defs $fq] $mod }
      while {[llength $in]} {
        if {![catch {CompileModule $mod 0} msg]} break
                # the proc the compiler names goes back to Tcl; the rest again
        if {[regexp {^tjit::proc (\S+): ([^\n]*)} $msg -> bad why] && $bad in $in} {
          dict set refused $bad $why
          set in [lsearch -all -inline -not -exact $in $bad]
          JitRestore $bad [dict get $defs $bad]
          continue
        }
                # not attributable to one proc: the module stays Tcl
        foreach fq $in {
          dict set refused $fq [lindex [split $msg \n] 0]
          JitRestore $fq [dict get $defs $fq]
        }
        set in {}
      }
      lappend compiled {*}$in
    }
  } finally {
    dict set config -onfail $onfail
  }
  dict create compiled $compiled refused $refused
}
proc ::tjit::JitAllProcs {ns} {
  set r [lmap p [info procs ${ns}::*] { Qualify :: $p }]
  foreach c [namespace children $ns] {
    if {$c in {::tjit ::jtmir ::tcl ::oo}} continue
    lappend r {*}[JitAllProcs $c]
  }
  return $r
}
proc ::tjit::JitDefine {fq def mod} {
  lassign $def al body
  set ns [namespace qualifiers $fq]; if {$ns eq ""} { set ns :: }
  Define $ns [namespace tail $fq] $al $body -module $mod
}
proc ::tjit::JitRestore {fq def} {
  lassign $def al body
  uplevel #0 [list ::proc $fq $al $body]
}

# ---------------------------------------------------------------- runtime helpers
#
# Commands run by compiled code for bytecode operations that have no C
# translation yet (see analyze::Fallback); operands arrive in stack order.
namespace eval ::tjit::rt {}
proc ::tjit::rt::strmap {from to s} { ::string map [::list $from $to] $s }
proc ::tjit::rt::listConcat {a b} { ::list {*}$a {*}$b }
# arithSeries MASK (Tcl 9.1, lseq): from to step count, only those of the
# bits of MASK (1 from, 2 to, 4 step, 8 count) given; one command per MASK
proc ::tjit::rt::ArithSeries {mask from to step count} {
  set a {}
  if {$mask & 1} { lappend a $from }
  if {$mask & 2} { lappend a to $to }
  if {$mask & 8} { if {$mask & 1} { lappend a count }; lappend a $count }
  if {$mask & 4} { lappend a by $step }
  ::lseq {*}$a
}
apply {{} {
  for {set m 0} {$m < 16} {incr m} {
    proc ::tjit::rt::arithSeries$m {from to step count} \
      "::tjit::rt::ArithSeries $m \$from \$to \$step \$count"
  }
}}
# info level / info level N, called directly from the compiled code (no
# frame of their own in between): the tjit::proc's level is the current one
proc ::tjit::rt::level {} { ::info level }
proc ::tjit::rt::levelargs {n} {
  if {$n == 0} { return -code error "info level with a computed level 0 is not supported in a tjit::proc" }
  ::info level $n
}
# namespace which -command, through a call out (in the proc's namespace)
proc ::tjit::rt::which {name} { uplevel 1 [list ::namespace which -command $name] }
# lsetList {indexList value list} / lsetFlat {index... value list}
proc ::tjit::rt::lset {args} {
  ::set l [::lindex $args end]
  ::lset l {*}[::lrange $args 0 end-1]
}

# ---------------------------------------------------------------- commands
#
# Every command we install (stub or compiled) carries a command trace, so
# that renaming, deleting or redefining a tjit::proc from the outside (rename,
# proc, namespace delete) takes it out of jit control and invalidates its
# module: the other procs of the module called it directly in C and must be
# recompiled.  Our own replacements run with `internal` raised so the traces
# ignore them.
variable ::tjit::internal 0

proc ::tjit::Install {fq script} {
  variable internal
    # its namespace is being deleted (namespace delete: the first proc's
    # trace invalidates the module): nothing can be created in it, and the
    # proc's own trace takes it out of the registry
  set ns [namespace qualifiers $fq]
  if {$ns ne "" && ![namespace exists $ns]} return
  incr internal
  try {
    uplevel #0 $script
    trace add command $fq {rename delete} [list ::tjit::OnCommandChange $fq]
  } finally {
    incr internal -1
  }
}

proc ::tjit::OnCommandChange {fq old new op} {
  variable internal; variable registry; variable modules
  if {$internal || ![dict exists $registry $fq]} return
  set m [dict get $registry $fq module]
  set sig [dict get $registry $fq sig]
  set wasStub [expr {[dict get $modules $m state] in {stubs counting compiling}}]
  dict unset registry $fq
  dict set modules $m procs [lsearch -all -inline -not -exact [dict get $modules $m procs] $fq]
    # a renamed compiled proc keeps working under its new name, frozen; a
    # renamed stub would compile a proc that is no longer registered, so it
    # becomes the plain Tcl proc it stands for
  if {$op eq "rename" && $new ne "" && $wasStub} {
    incr internal
    try {
      uplevel #0 [list ::proc $new [dict get $sig procArgs] [dict get $sig body]]
    } finally {
      incr internal -1
    }
  }
  if {[llength [dict get $modules $m procs]]} { Invalidate $m } else { dict set modules $m state stubs }
  InvalidateCallers $fq $m
}

# Modules that call fq through its command (xcall) were compiled against its
# signature (argument and return conversions): recompile them too.
proc ::tjit::InvalidateCallers {fq {except ""}} {
  variable modules
  dict for {m md} $modules {
    if {$m eq $except || [dict get $md state] ne "compiled"} continue
    dict for {caller info} [dict get $md infos] {
      if {[lsearch -exact [dict values [dict get $info calls]] [list xcall $fq]] >= 0} {
        Invalidate $m
        break
      }
    }
  }
}

# Put every proc of the module back to a stub that compiles on first call;
# a background compilation under way is forgotten (gen)
proc ::tjit::Invalidate {module} {
  variable modules
  dict set modules $module state stubs
  dict set modules $module cdef {}
  dict set modules $module calls 0
  dict set modules $module gen [expr {[dict getdef $modules $module gen 0] + 1}]
  foreach fq [dict get $modules $module procs] {
    Install $fq [list ::proc $fq args "tailcall ::tjit::Trigger [list $fq] {*}\$args"]
  }
}

# A proc that has no Tcl form (the command of a C function, whose body calls
# it directly): its module is always compiled, never run interpreted
proc ::tjit::Native {fq} {
  variable registry
  if {[dict exists $registry $fq]} { dict set registry $fq native 1 }
}
proc ::tjit::Tierable {module} {
  variable modules; variable registry
  foreach fq [dict get $modules $module procs] {
    if {[dict getdef $registry $fq native 0]} { return 0 }
  }
  return 1
}

# The first call of a proc of the module: compile it, or (-tierup) run it
# interpreted and count the calls, or (-background) compile it in another
# thread and run it interpreted meanwhile
proc ::tjit::Trigger {fq args} {
  variable registry; variable config
  set m [dict get $registry $fq module]
  if {[dict get $config -tierup] > 0 && [Tierable $m]} {
    Tier0 $m counting
  } else {
    CompileModule $m [dict get $config -background]
  }
  tailcall $fq {*}$args
}

# Tier 0: the procs of the module as the Tcl procs they stand for; while
# counting, each call counts (::tjit::Count, first on the body's first line,
# which keeps the line numbers of errors)
proc ::tjit::Tier0 {module state} {
  variable modules; variable registry
  foreach fq [dict get $modules $module procs] {
    set sig [dict get $registry $fq sig]
    set body [dict get $sig body]
    if {$state eq "counting"} { set body "::tjit::Count [list $module]; $body" }
    Install $fq [list ::proc $fq [dict get $sig procArgs] $body]
  }
  dict set modules $module state $state
}

proc ::tjit::Count {module} {
  variable modules; variable config
  if {![dict exists $modules $module] || [dict get $modules $module state] ne "counting"} return
  set n [expr {[dict get $modules $module calls] + 1}]
  dict set modules $module calls $n
  if {$n >= [dict get $config -tierup]} { CompileModule $module [dict get $config -background] }
}

# Compile the module now, or with async, in another thread (the procs run
# interpreted until AsyncDone installs them)
proc ::tjit::CompileModule {module {async 0}} {
  variable registry; variable modules; variable config; variable dir; variable seq
  if {![dict exists $modules $module]} { return -code error "unknown jit module \"$module\"" }
  set state [dict get $modules $module state]
  if {$async && ![Tierable $module]} { set async 0 }
  if {$state eq "compiled" || ($async && $state eq "compiling")} return
  set procs {}
  set i 0
  try {
    foreach fq [dict get $modules $module procs] {
      set R [dict get $registry $fq]
      set sig [dict get $R sig]
      set bc [frontend::load [dict get $sig procArgs] [dict get $sig body] [dict get $R ns]]
      dict set procs $fq [dict create fq $fq sig $sig bc $bc ns [dict get $R ns] module $module idx $i]
      incr i
    }
    set level [string trimleft [dict get $config -opt] -O]
    set key [CacheKey $module $procs]
    set entry [CacheGet $key]
    if {$entry ne ""} {
      set infos [dict get $entry infos]
      set csrc [dict get $entry csrc]
    } else {
      set infos [analyze::module $procs $registry]
      set csrc [codegen::module $procs $infos]
    }
        # a unique marker keeps distinct compilations of the same module apart
    set cdef [list options [dict get $config -opt] \
            code "/* tjit module $module #[incr seq] */\n[RuntimeText]\n$csrc"]
        # kept for inspection (tjit::dump, failed compilations)
    dict set modules $module csrc $csrc
        # compile (and resolve every entry point) before replacing any command;
        # names of the C functions, for profilers (tjit::configure -perfmap)
    set names {}
    dict for {fq P} $procs {
      set i [dict get $P idx]
      dict set names JT$i $fq
      foreach e {JTC JTN JTB JTX} { dict set names $e$i "$fq (entry)" }
    }
    dict for {nm inf} $infos {
      if {[dict exists $inf vP]} { dict set names JT[dict get $inf vP idx] $nm }
    }
    if {$async} {
      set gen [expr {[dict getdef $modules $module gen 0] + 1}]
      dict set modules $module gen $gen
      if {$state ne "counting"} { Tier0 $module compiling }
      dict set modules $module state compiling
      dict set modules $module pending [dict create infos $infos procs $procs cdef $cdef \
              key $key entry $entry deps [expr {$entry eq "" ? $analyze::deps : ""}]]
      set cb [list ::tjit::AsyncDone $module $gen]
      set mir [expr {$entry ne "" ? [dict get $entry mir] : ""}]
      if {$mir ne ""} {
        jtmir::compile $mir -mir 1 -O $level -names $names -externs [ffi::Externs] -async [linsert $cb end 1]
      } else {
        jtmir::compile [dict get $cdef code] -O $level -names $names -externs [ffi::Externs] -async [linsert $cb end 0]
      }
      return
    }
    set h ""
    if {$entry ne "" && [dict get $entry mir] ne ""} {
              # binary MIR from the cache: no C compiler
      catch {set h [jtmir::compile [dict get $entry mir] -mir 1 -O $level -names $names -externs [ffi::Externs]]}
    }
    if {$h eq ""} {
      set h [jtmir::compile [dict get $cdef code] -O $level -mirout mir -names $names -externs [ffi::Externs]]
              # a new entry, or one whose MIR did not load (rewritten)
      set deps [expr {$entry eq "" ? $analyze::deps : [dict get $entry deps]}]
      CachePut $key [dict create deps $deps infos $infos csrc $csrc mir $mir]
    }
    Installed $module $procs $h $infos $cdef
  } on error {msg opts} {
    if {[dict get $config -onfail] eq "interp"} {
      Failed $module $msg
      return
    }
    return -options $opts $msg
  }
}

# The compiled module (handle h) replaces the procs
proc ::tjit::Installed {module procs h infos cdef} {
  variable modules
  dict for {fq P} $procs {
    Install $fq [list jtmir::bind $fq $h JTC[dict get $P idx] JTN[dict get $P idx]]
  }
    # the counters of a profiled module (tjit::profile): ::tjit::prof::<n>
  dict unset modules $module profcmd
  if {[regexp {/\* profile sites: (.*?) \*/\n} [dict get $modules $module csrc] -> sites]} {
    variable seq
    set pc ::tjit::prof::p[incr seq]
    catch {rename $pc {}}
    jtmir::bind $pc $h JTPROF
    dict set modules $module profcmd $pc
    dict set modules $module profsites [lindex $sites 0]
  }
  jtmir::release $h
  dict set modules $module state compiled
  dict set modules $module infos $infos
  dict set modules $module procs_ir $procs
  dict set modules $module cdef $cdef
  dict unset modules $module pending
}

proc ::tjit::Failed {module msg} {
  variable modules
  puts stderr "tjit: module $module not compiled, running interpreted:\n$msg"
  Tier0 $module interp
  dict unset modules $module pending
}

# A background compilation (CompileModule async) is over: status ok (h, the
# unit; mir, its binary MIR when compiled from C) or error (h, the message).
# A module changed since (gen) is compiled again on its next call.
proc ::tjit::AsyncDone {module gen fromMir status h mir} {
  variable modules; variable config
  if {![dict exists $modules $module] || [dict getdef $modules $module gen 0] != $gen
      || [dict get $modules $module state] ne "compiling"} {
    if {$status eq "ok"} { jtmir::release $h }
    return
  }
  set p [dict get $modules $module pending]
  if {$status ne "ok"} {
    if {$fromMir} {
      # binary MIR from the cache that did not load: from the C, still in
      # the background
      set cb [list ::tjit::AsyncDone $module $gen 0]
      dict set modules $module pending entry {}
      jtmir::compile [dict get $p cdef code] -O [string trimleft [dict get $config -opt] -O] \
              -externs [ffi::Externs] -async $cb
      return
    }
    if {[dict get $config -onfail] eq "interp"} { Failed $module $h; return }
    # the procs stay interpreted; the error goes to the background handler
    Tier0 $module interp
    dict unset modules $module pending
    return -code error -errorcode {TJIT BACKGROUND} "tjit: module $module not compiled, running interpreted:\n$h"
  }
  if {!$fromMir} {
    set entry [dict get $p entry]
    set deps [expr {$entry eq "" ? [dict get $p deps] : [dict get $entry deps]}]
    CachePut [dict get $p key] [dict create deps $deps infos [dict get $p infos] csrc [dict get $modules $module csrc] mir $mir]
  }
  Installed $module [dict get $p procs] $h [dict get $p infos] [dict get $p cdef]
}

# ---------------------------------------------------------------- compile cache
#
# Analysis and C generation are written in Tcl and dominate compile time
# (with c2mir); their result depends only on:
#   - the module's procs as Tcl compiled them (bytecode, literals, ...) and
#     their signatures: the cache key, with the Tcl version,
#     its options and a fingerprint of the compiler itself;
#   - what command resolution saw outside the module (which names are
#     tjit::procs, with which signature and module, or commands): recorded
#     by analyze::resolve as deps and checked again on a hit.
# An entry {deps infos csrc mir} is kept in memory and, if -cache names a
# directory, in a file named after a checksum of the key; the file holds
# the key itself, compared in full on load.  mir is the binary MIR of the
# module, loaded without running the C compiler.

# What resolving name c depends on
proc ::tjit::DepState {c} {
  variable registry
  if {[dict exists $registry $c]} {
    return [list jit [dict get $registry $c sig] [dict get $registry $c module]]
  }
  expr {[llength [info commands $c]] ? "cmd" : "none"}
}

proc ::tjit::Fingerprint {} {
  variable fingerprint; variable dir
  if {![info exists fingerprint]} {
    set fingerprint {}
    foreach f [lsort [glob -nocomplain -directory $dir *.tcl *.h *.c libjtmir*]] {
      set h [open $f rb]; set data [read $h]; close $h
      lappend fingerprint [file tail $f] [zlib crc32 $data]
    }
  }
  return $fingerprint
}

proc ::tjit::CacheKey {module procs} {
  variable config
  set ps {}
  dict for {fq P} $procs {
    lappend ps $fq [dict get $P sig] [dict get $P bc] [dict get $P ns] [dict get $P idx]
  }
  list tjit-cache 3 [Fingerprint] [info patchlevel] \
        [dict get $config -opt] $module $ps [ffi::Signature] $rec::records \
        [expr {[dict get $config -outline] ? $codegen::outline : 0}] [dict get $config -profile]
}
proc ::tjit::CacheName {key} {
  set k [encoding convertto utf-8 $key]
  format %08x%08x.jtc [zlib crc32 $k] [zlib adler32 $k]
}

# The cached entry for key, if any and still valid, else ""
proc ::tjit::CacheGet {key} {
  variable memCache; variable config; variable cacheStats
  set name [CacheName $key]
  set entry ""
  if {[dict exists $memCache $name] && [lindex [dict get $memCache $name] 0] eq $key} {
    set entry [lindex [dict get $memCache $name] 1]
  } elseif {[dict get $config -cache] ne ""} {
    catch {
      set h [open [file join [dict get $config -cache] $name] rb]
      set data [read $h]; close $h
      lassign [encoding convertfrom utf-8 [zlib decompress $data]] k e
      if {$k eq $key} {
        set entry $e
        dict set memCache $name [list $key $entry]
      }
    }
  }
  if {$entry ne ""} {
    dict for {c st} [dict get $entry deps] {
      if {[DepState $c] ne $st} { set entry ""; break }
    }
  }
  dict incr cacheStats [expr {$entry eq "" ? "misses" : "hits"}]
  return $entry
}

proc ::tjit::CachePut {key entry} {
  variable memCache; variable config
  set name [CacheName $key]
  dict set memCache $name [list $key $entry]
  set d [dict get $config -cache]
  if {$d eq ""} return
    # written to a temporary file and renamed: readers never see half a file
  catch {
    file mkdir $d
    set tmp [file join $d $name.[pid].tmp]
    set h [open $tmp wb]
    puts -nonewline $h [zlib compress [encoding convertto utf-8 [list $key $entry]]]
    close $h
    file rename -force $tmp [file join $d $name]
  }
}

# Runtime support prepended to every module's C: rt_tcl.h (minimal Tcl
# declarations) + rt.h; the helpers of rt_impl.c are compiled into libjtmir
proc ::tjit::RuntimeText {} {
  variable dir; variable rtText
  if {![info exists rtText]} {
    set files {rt_tcl.h rt.h}
    set f [open [file join $dir rt_tcl.h]]; set h [read $f]; close $f
    # the header holds public types and prototypes only, which Tcl keeps
    # binary compatible within a major version (9.0.x, 9.1...)
    if {![regexp {JT_RT_TCL_VERSION "([^"]+)"} $h -> v]
        || [lindex [split $v .] 0] ne [lindex [split [info patchlevel] .] 0]} {
      # header generated for another major Tcl: use the real one (slower)
      set files {rt.h}
      set t "#include <tcl.h>\n#define JT_FN extern\n"
    } else {
      set t "#define JT_FN extern\n#define JT_MINI_HEADERS\n"
    }
    foreach fn $files {
      set f [open [file join $dir $fn]]; append t [read $f] "\n"; close $f
    }
    set rtText $t
  }
  return $rtText
}

# What a compiled proc does at run time: calls out to Tcl and their lines
proc ::tjit::Report {fq} {
    variable registry; variable modules
    set m [dict get $registry $fq module]
    CompileModule $m
    set info [dict get $modules $m infos $fq]
    set P [dict get $modules $m procs_ir $fq]
    set calls {}
    dict for {pc res} [dict get $info calls] {
        lassign $res kind name
        if {$kind ni {call xcall escape builtin}} continue   ;# math functions, variable links
        set line [lindex [frontend::where [dict get $P bc] $pc] 0]
        # a specialized variant (fq%int,..) is a call of fq
        if {$kind eq "call"} { set name [lindex [split $name %] 0] }
        lappend calls [dict create line $line kind [dict get {call direct xcall module escape tcl builtin tcl} $kind] command $name]
    }
    set calls [lsort -command {apply {{a b} {expr {[dict get $a line] - [dict get $b line]}}}} $calls]
    dict create module $m return [dict get $info ret] calls $calls \
        escapes [llength [lsearch -all -index 3 $calls tcl]]
}

proc ::tjit::Dump {what fq} {
    variable registry; variable modules
    if {![dict exists $registry $fq]} { return -code error "\"$fq\" is not a tjit::proc" }
    set m [dict get $registry $fq module]
    CompileModule $m
    switch -- $what {
        c { return [dict get $modules $m csrc] }
        mir {
            # the MIR of the module, as the backend's C compiler produces it
            set code [dict get $modules $m cdef code]
            return [jtmir::dump $code]
        }
        types {
            set info [dict get $modules $m infos $fq]
            set P [dict get $modules $m procs_ir $fq]
            set vars {}
            dict for {v t} [dict get $info localT] {
                set r [dict getdef $info recT $v ""]
                if {[string match ::* $r]} { set t $r }
                lappend vars [dict get [lindex [dict get $P bc vars] $v] name] $t
            }
            return [dict create return [dict get $info ret] variables $vars]
        }
        default { return -code error "bad dump type \"$what\": must be c, mir or types" }
    }
}

# $JT_PERFMAP=1: tjit::configure -perfmap 1 from the start
if {[info exists ::env(JT_PERFMAP)] && [string is true -strict $::env(JT_PERFMAP)]} {
    catch {tjit::configure -perfmap 1}
}
# $JT_CONFIG: options of tjit::configure, applied when the package loads
# (in every thread that loads it), e.g. JT_CONFIG="-background 1"
if {[info exists ::env(JT_CONFIG)] && [catch {tjit::configure {*}$::env(JT_CONFIG)} msg]} {
    puts stderr "tjit: JT_CONFIG: $msg"
}

package provide tjit 0.2

# dict with (§50) on a variable named on the stack (qualified, an array
# element), called with every local of the tjit::proc mirrored into the
# caller's frame: TclDictWithFinish in Tcl
proc ::tjit::rt::dictWithFinish {var path keys} {
    ::upvar 1 $var d
    if {![::info exists d]} return
    ::dict size $d
    if {[::llength $path]} {
        if {![::dict exists $d {*}$path]} return
        set leaf [::dict get $d {*}$path]
    } else {
        set leaf $d
    }
    foreach k $keys {
        if {[::uplevel 1 [::list ::info exists $k]]} {
            ::dict set leaf $k [::uplevel 1 [::list ::set $k]]
        } else {
            ::dict unset leaf $k
        }
    }
    if {[::llength $path]} { ::dict set d {*}$path $leaf } else { set d $leaf }
    return
}