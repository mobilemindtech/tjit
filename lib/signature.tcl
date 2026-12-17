# signature.tcl -- parsing and normalisation of tjit::proc signatures
#
# Two equivalent syntaxes are accepted and normalised to the same dict:
#
#   Inline hints:   tjit::proc name {s:string {n:int 0}} int {body} ?options?
#   -types option:  tjit::proc name {s {n 0}} {body} -types {s string n int -> int} ?options?
#
# Both may be mixed (e.g. inline hints + return type in -types), but a
# parameter or the return type may only be given conflicting types once.
#
# Normalised signature (dict):
#   name     command name as written
#   params   list of dicts {name N type T hasDefault 0|1 default V}
#   variadic 1 if the last parameter is "args"
#   ret      return type
#   body     the proc body
#   options  dict: inline auto|always|never, strict 0|1, module ""|name
#   procArgs standard Tcl argument list (hints stripped) for the interpreted
#            fallback proc

namespace eval ::tjit::sig {
    namespace export parse
    # value types accepted in signatures; "void" only as return type
    variable types {int double bool char string bytes list dict obj}
    variable retOnly {void}
    # the namespace where names of record types (§60) are resolved (Define)
    variable curNs ::
}

proc ::tjit::sig::Fail {msg} {
    return -code error -errorcode {TJIT SIGNATURE} $msg
}

proc ::tjit::sig::CheckType {t what {allowVoid 0}} {
    variable types; variable retOnly
    if {$t in $types || ($allowVoid && $t in $retOnly)} {return $t}
    # a record (tjit::data::record): its full name
    variable curNs
    if {[llength [info commands ::tjit::rec::Resolve]]} {
        set r [::tjit::rec::Resolve $t $curNs]
        if {$r ne ""} { return $r }
    }
    Fail "unknown type \"$t\" for $what (expected one of: [join [expr {$allowVoid ? [concat $types $retOnly] : $types}] {, }], or a tjit::data::record)"
}

# Does literal value $v fit type $t?  (Used for default values.)
proc ::tjit::sig::Fits {t v} {
    switch -- $t {
        int    {string is wideinteger -strict $v}
        double {string is double -strict $v}
        bool   {string is boolean -strict $v}
        char   {expr {[string length $v] == 1}}
        list   {string is list $v}
        dict   {expr {[string is list $v] && [llength $v] % 2 == 0}}
        default {expr {![string match ::* $t] || ![catch {::tjit::rec::Read $t $v 0}]}}
    }
}

# parse name arglist ?rettype? body ?-option ...?
proc ::tjit::sig::parse {name arglist args} {
    if {[llength $args] == 0} { Fail "wrong # args: should be \"tjit::proc name arglist ?rettype? body ?options?\"" }

    # rettype is present iff the word after it (the body) is not an option.
    # Options always start with "-", so this is unambiguous.
    set ret ""
    if {[llength $args] >= 2 && ![string match -* [lindex $args 1]]} {
        set args [lassign $args ret body]
        set ret [CheckType $ret "return value" 1]
    } else {
        set args [lassign $args body]
    }

    # ---- options
    set options [dict create inline auto strict 0 module ""]
    set typesSpec {}
    set haveTypes 0
    while {[llength $args]} {
        set args [lassign $args opt]
        switch -- $opt {
            -types {
                if {![llength $args]} { Fail "-types needs a value" }
                set args [lassign $args typesSpec]; set haveTypes 1
            }
            -module {
                if {![llength $args]} { Fail "-module needs a value" }
                set args [lassign $args m]; dict set options module $m
            }
            -inline   { dict set options inline always }
            -noinline { dict set options inline never }
            -strict   { dict set options strict 1 }
            default   { Fail "unknown option \"$opt\": must be -types, -module, -inline, -noinline or -strict" }
        }
    }

    # ---- -types spec: {p1 t1 p2 t2 ... ?-> ret?}
    set specTypes [dict create]
    if {$haveTypes} {
        set spec $typesSpec
        set arrow [lsearch -exact $spec ->]
        if {$arrow >= 0} {
            if {$arrow != [llength $spec] - 2} { Fail "-types: \"->\" must be followed by exactly one return type, at the end" }
            set r [CheckType [lindex $spec end] "return value" 1]
            if {$ret ne "" && $ret ne $r} { Fail "return type given twice with different types: \"$ret\" and \"$r\"" }
            set ret $r
            set spec [lrange $spec 0 end-2]
        }
        if {[llength $spec] % 2} { Fail "-types: expected parameter/type pairs" }
        foreach {p t} $spec {
            if {[dict exists $specTypes $p]} { Fail "-types: parameter \"$p\" given twice" }
            dict set specTypes $p [CheckType $t "parameter \"$p\""]
        }
    }

    # ---- parameters
    set params {}; set procArgs {}; set seen {}
    set n [llength $arglist]; set i 0; set variadic 0
    foreach a $arglist {
        incr i
        if {[llength $a] ni {1 2}} { Fail "bad parameter specifier \"$a\"" }
        set hasDefault [expr {[llength $a] == 2}]
        set word [lindex $a 0]
        set default [expr {$hasDefault ? [lindex $a 1] : ""}]
        # split "name:type"; a single colon only ("::" would be namespace syntax)
        if {[regexp {^([^:]+):((?:::)?[^:]+(?:::[^:]+)*)$} $word -> pname ptype]} {
            set ptype [CheckType $ptype "parameter \"$pname\""]
        } elseif {[string first : $word] >= 0} {
            Fail "bad parameter name \"$word\": use name:type"
        } else {
            set pname $word; set ptype ""
        }
        if {$pname in $seen} { Fail "parameter \"$pname\" declared twice" }
        lappend seen $pname
        if {[dict exists $specTypes $pname]} {
            set st [dict get $specTypes $pname]
            if {$ptype ne "" && $ptype ne $st} { Fail "parameter \"$pname\" given two different types: \"$ptype\" and \"$st\"" }
            set ptype $st
            dict unset specTypes $pname
        }
        if {$pname eq "args"} {
            if {$i != $n} { Fail "\"args\" must be the last parameter" }
            if {$hasDefault} { Fail "\"args\" cannot have a default value" }
            if {$ptype ni {"" list}} { Fail "\"args\" is always a list, not \"$ptype\"" }
            set ptype list; set variadic 1
        }
        if {$ptype eq ""} { set ptype obj }
        if {$hasDefault && ![Fits $ptype $default]} { Fail "default value \"$default\" of parameter \"$pname\" is not a valid $ptype" }
        lappend params [dict create name $pname type $ptype hasDefault $hasDefault default $default]
        lappend procArgs [expr {$hasDefault ? [list $pname $default] : $pname}]
    }
    if {[dict size $specTypes]} { Fail "-types names unknown parameter(s): [join [dict keys $specTypes] {, }]" }
    if {$ret eq ""} { set ret obj }

    dict create name $name params $params variadic $variadic ret $ret body $body \
        options $options procArgs $procArgs
}
