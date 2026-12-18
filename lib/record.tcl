# record.tcl -- typed records, ::tjit::data::record (design.md §60)
#
#   tjit::data::record NAME {field:type | {field:type default} ...}
#
# defines the record type NAME and its command:
#
#   NAME new ?field value ...?   a record; the fields left out take their
#                                defaults (an error without one)
#   NAME from DICT               the same from a dict (a record: itself)
#   NAME fields                  the field names
#   NAME is VALUE                whether VALUE is a dict of exactly the
#                                fields, each of its type
#   NAME schema                  {field type ?default?} per field, in the
#                                order declared; the type of a record
#                                field is the record's qualified name
#
#   tjit::data::recordname NAME ?NAMESPACE?
#
# the record a name means (fully qualified), looked up as a command name
# from NAMESPACE (the caller's by default), or "": for code that takes
# record names, such as a serializer.
#
# A record is a dict, as a string; its internal representation is a C array
# of fields (rt_impl.c, "tjit.record").  NAME is also a type of tjit::proc
# signatures (p:NAME, and the return type): `dict get $p field` and `dict
# set p field value` are then direct accesses.  Field types: int double
# bool string list dict obj, or another record.

namespace eval ::tjit::rec {
    variable records {}   ;# fq -> {{field type hasDefault default} ...}
    variable types {int double bool string list dict obj}
}

proc ::tjit::rec::Fail {code msg} {
    return -code error -level 2 -errorcode [list TJIT RECORD $code] $msg
}

# the record a type name means in namespace ns (as a command name does), or ""
proc ::tjit::rec::Resolve {name ns} {
    variable records
    if {[string match ::* $name]} { set cands [list $name] } else {
        set cands [list [expr {$ns eq "::" ? "::$name" : "${ns}::$name"}] ::$name]
    }
    foreach c $cands {
        if {![llength [info commands $c]]} continue
        set c [namespace origin $c]
        if {[dict exists $records $c]} { return $c }
    }
    return ""
}

namespace eval ::tjit::data {}
proc ::tjit::data::record {name fields} {
    set ns [uplevel 1 {namespace current}]
    ::tjit::rec::Define $name $fields $ns
}

# tjit::data::recordname NAME ?NAMESPACE?: the fully qualified name of the
# record NAME means, looked up as a command name is (in NAMESPACE, by
# default the caller's, then in the global one), or "" if it is no record
proc ::tjit::data::recordname {name args} {
    if {[llength $args] > 1} {
        return -code error -errorcode {TCL WRONGARGS} "wrong # args: should be \"tjit::data::recordname name ?namespace?\""
    }
    set ns [expr {[llength $args] ? [lindex $args 0] : [uplevel 1 {namespace current}]}]
    if {![string match ::* $ns]} { set ns ::$ns }
    ::tjit::rec::Resolve $name [expr {$ns eq "::" ? "::" : [string trimright $ns :]}]
}

proc ::tjit::rec::Define {name fields ns} {
    variable records; variable types
    set fq [::tjit::Qualify $ns $name]
    set q [namespace qualifiers $fq]
    if {[namespace tail $fq] eq "" || ($q ne "" && ![namespace exists $q])} {
        Fail NAME "can't create record \"$name\": unknown namespace"
    }
    if {![llength $fields]} { Fail FIELD "record $name needs at least one field" }
    set fl {}; set seen {}
    foreach spec $fields {
        if {[llength $spec] ni {1 2} || ![regexp {^([A-Za-z_]\w*):(\S+)$} [lindex $spec 0] -> fn type]} {
            Fail FIELD "bad field \"$spec\" of record $name: name:type or {name:type default}"
        }
        if {$fn in $seen} { Fail FIELD "duplicate field \"$fn\" of record $name" }
        lappend seen $fn
        if {$type ni $types} {
            set r [Resolve $type $ns]
            if {$r eq "" || $r eq $fq} {
                Fail TYPE "unknown type \"$type\" of field \"$fn\" of record $name (expected one of: [join $types {, }], or a record defined before)"
            }
            set type $r
        }
        set f [list $fn $type [expr {[llength $spec] == 2}] [lindex $spec 1]]
        if {[lindex $f 2] && [catch {Value $type [lindex $f 3] 0}]} {
            Fail DEFAULT "default value \"[lindex $f 3]\" of field \"$fn\" of record $name is not a valid $type"
        }
        lappend fl $f
    }
    set new [expr {![dict exists $records $fq]}]
    if {!$new && [dict get $records $fq] eq $fl} { return $fq }
    set old [expr {$new ? "" : [dict get $records $fq]}]
    dict set records $fq $fl
    if {[Reaches $fq $fq]} {
        # a redefinition that would make the record contain itself
        dict set records $fq $old
        Fail TYPE "record $name would contain itself"
    }
    Command $fq
    if {!$new} { Redefined $fq }
    return $fq
}

# does record fq have a field, at any depth, of record target?
proc ::tjit::rec::Reaches {fq target} {
    variable records
    foreach f [dict getdef $records $fq {}] {
        set t [lindex $f 1]
        if {[string match ::* $t] && ($t eq $target || [Reaches $t $target])} { return 1 }
    }
    return 0
}

# (re)create the command of a record; deleted or renamed, the name is no
# longer a record
proc ::tjit::rec::Command {fq} {
    set tr [list ::tjit::rec::Gone $fq]
    if {[llength [info commands $fq]]} { trace remove command $fq {rename delete} $tr }
    if {[llength [info commands ::jtmir::record]]} {
        ::jtmir::record $fq [Signature $fq]
    } else {
        interp alias {} $fq {} ::tjit::rec::Fallback $fq
    }
    trace add command $fq {rename delete} $tr
}
proc ::tjit::rec::Gone {fq args} {
    variable records
    dict unset records $fq
}

# a record changed: the records that contain it too, and the compiled
# modules that use records are compiled again
proc ::tjit::rec::Redefined {fq} {
    variable records
    dict for {r -} $records { if {$r ne $fq && [Reaches $r $fq]} { Command $r } }
    dict for {m md} $::tjit::modules {
        if {[dict get $md state] in {compiled compiling} && [string match {*jt_rd\[*} [dict get $md csrc]]} {
            ::tjit::Invalidate $m
        }
    }
}

# the signature that identifies a definition (rt_impl.c, jt_rec_def):
# {NAME {FIELD TYPE ?DEFAULT?} ...}, TYPE of a record field its signature
proc ::tjit::rec::Signature {fq} {
    variable records
    if {![dict exists $records $fq]} { return -code error -errorcode {TJIT RECORD NAME} "record $fq no longer exists" }
    set s [list $fq]
    foreach f [dict get $records $fq] {
        lassign $f fn type has def
        if {[string match ::* $type]} { set type [Signature $type] }
        lappend s [expr {$has ? [list $fn $type $def] : [list $fn $type]}]
    }
    return $s
}

# {index type} of a field, or "" if the record has none of that name
proc ::tjit::rec::Field {fq name} {
    variable records
    set i [lsearch -exact -index 0 [dict getdef $records $fq {}] $name]
    if {$i < 0} { return "" }
    list $i [lindex [dict get $records $fq] $i 1]
}

# ---- in Tcl: the checks of defaults, and the command without libjtmir

# v as a value of a field type
proc ::tjit::rec::Value {type v fill} {
    switch -glob -- $type {
        int {
            if {![string is wideinteger -strict $v]} {
                return -code error -errorcode {TCL VALUE NUMBER} "expected integer but got \"$v\""
            }
            expr {$v + 0}
        }
        double {
            if {![string is double -strict $v]} {
                return -code error -errorcode {TCL VALUE NUMBER} "expected floating-point number but got \"$v\""
            }
            expr {double($v)}
        }
        bool {
            if {![string is boolean -strict $v]} {
                return -code error -errorcode {TCL VALUE BOOLEAN} "expected boolean value but got \"$v\""
            }
            expr {bool($v)}
        }
        ::* { Read $type $v $fill; return $v }     ;# kept as written
        default { return $v }
    }
}
proc ::tjit::rec::Read {fq d fill} {
    variable records
    if {[catch {dict size $d}]} {
        return -code error -errorcode {TJIT RECORD VALUE} \
            "expected a record $fq (a dict of its fields) but got \"[string range $d 0 49][expr {[string length $d] > 50 ? "..." : ""}]\""
    }
    dict for {k v} $d {
        if {[Field $fq $k] eq ""} {
            return -code error -errorcode [list TJIT RECORD FIELD $k] "record $fq has no field \"$k\""
        }
    }
    set r {}
    foreach f [dict get $records $fq] {
        lassign $f fn type has def
        if {[dict exists $d $fn]} { set v [dict get $d $fn] } elseif {$fill && $has} { set v $def } else {
            return -code error -errorcode [list TJIT RECORD FIELD $fn] "record $fq: missing field \"$fn\""
        }
        dict set r $fn [Value $type $v 0]
    }
    return $r
}
proc ::tjit::rec::Fallback {fq sub args} {
    variable records
    switch -- $sub {
        new {
            if {[llength $args] % 2} { return -code error "wrong # args: should be \"$fq new ?field value ...?\"" }
            Read $fq $args 1
        }
        from {
            if {[llength $args] != 1} { return -code error "wrong # args: should be \"$fq from dict\"" }
            Read $fq [lindex $args 0] 1
        }
        fields { lmap f [dict get $records $fq] { lindex $f 0 } }
        schema {
            if {[llength $args]} { return -code error "wrong # args: should be \"$fq schema\"" }
            lmap f [dict get $records $fq] {
                lassign $f fn type has def
                expr {$has ? [list $fn $type $def] : [list $fn $type]}
            }
        }
        is {
            if {[llength $args] != 1} { return -code error "wrong # args: should be \"$fq is value\"" }
            expr {![catch {Read $fq [lindex $args 0] 0}]}
        }
        default { return -code error "bad subcommand \"$sub\": must be new, from, fields, is, or schema" }
    }
}
