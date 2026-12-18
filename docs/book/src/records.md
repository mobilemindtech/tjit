# Typed records

A dict is the usual way to keep the fields of a thing together in Tcl, and
each access is a hash lookup and often a conversion (a `Tcl_Obj` to a
`double` and back). `::tjit::data::record` defines a record: a dict with
fixed, typed fields, kept in a C array. Where the compiler knows a value is
a record, `dict get $p x` is a load and `dict set p x ...` a store:

```tcl
package require tjit
namespace import ::tjit::data::record

record Point {x:double y:double}

tjit::proc step {p:Point v:Point dt:double} Point {
    dict set p x [expr {[dict get $p x] + [dict get $v x] * $dt}]
    dict set p y [expr {[dict get $p y] + [dict get $v y] * $dt}]
    return $p
}
step {x 0 y 0} [Point new x 1 y 2] 0.5      ;# x 0.5 y 1.0
```

The code is the `dict` code you would write anyway: the same body runs in a
plain `proc` on plain dicts.

## Defining a record

```
tjit::data::record NAME {field:type | {field:type default} ...}
```

Field types are `int`, `double`, `bool`, `string`, `list`, `dict`, `obj`
(any value), or the name of a record defined before. `NAME` becomes a
command, in the current namespace unless it is qualified:

```
NAME new ?field value ...?    a record; the fields left out take their
                              default (an error if they have none)
NAME from DICT                the same, from a dict; a record is returned
                              as it is
NAME fields                   the field names
NAME is VALUE                 1 if VALUE is a dict of exactly the fields,
                              each of its type
NAME schema                   the definition: {field type ?default?} per
                              field, in the order declared
```

```tcl
record Body {name:string pos:Point {mass:double 1} {tags:list {}}}
set b [Body new name earth pos {x 0 y 0}]
;# name earth pos {x 0 y 0} mass 1.0 tags {}
```

`NAME` is also a type for the parameters and the result of a `tjit::proc`
(`p:Point`, `-types {p Point -> Point}`), looked up as a command name is:
in the procedure's namespace, then in the global one. An argument may be a
record or any dict with exactly the fields; another value is an error
(`TJIT RECORD VALUE`, `TJIT RECORD FIELD`).

Defining a record again with other fields recompiles the procedures that
use records.

`schema` is for code that works from the definition, such as a
serializer. The type of a record field is the record's qualified name,
itself a record command, and a default is given as it was written:

```tcl
Body schema
;# {name string} {pos ::Point} {mass double 1} {tags list {}}
```

`tjit::data::recordname NAME ?NAMESPACE?` tells such code which record a
name means: its fully qualified name, looked up as a command name is (in
`NAMESPACE`, by default the caller's, then in the global one), or `""` when
it is not a record. A record imported with `namespace import` gives its
own name; an `interp alias` of one is not a record.

```tcl
tjit::data::recordname Point          ;# ::Point
tjit::data::recordname Point ::geo    ;# ::geo::Point, or else ::Point
tjit::data::recordname lindex         ;# ""
```

## What is compiled

A value is known to be a record when it comes from a parameter or a result
declared with the type, from `NAME new` or `NAME from`, or from a record
field of another record. A variable is one if every value it is given in
the procedure is. Then these are direct accesses:

- `dict get`, `dict exists` and `dict getdef` with literal field names,
  through nested records too (`dict get $b pos x`);
- `dict set` of a field (`dict set b pos x 1`), `dict incr` of an `int`
  field by a literal amount;
- `NAME new` with literal field names, and `NAME from`.

`dict append`, `dict lappend`, a field name computed at run time, and a
path that goes on into a `dict` field are one call into the runtime. Every
other command gets the record as a value and treats it as a dict or a
string; the record is converted back at the next access, so mixing them in
a hot loop is slow.

- Values from a list, an array element, a namespace variable or a command
  are not known to be records: `set p [Point from $e]` makes one, at no
  cost when it already is.

  ```tcl
  tjit::proc total {points} double {
      set s 0.0
      foreach e $points { set p [Point from $e]; set s [expr {$s + [dict get $p x]}] }
      return $s
  }
  ```

- `dict incr p n $k` with a computed amount, `dict update` and `dict with`
  run as Tcl's commands, and the variable is no longer known to be a
  record. Write `dict set p n [expr {[dict get $p n] + $k}]`.

A record is a value: changing a variable changes it in place when nothing
else holds it, and a copy otherwise, at each level of nested records.

## Differences from a dict

In a `tjit::proc`, for values known to be records:

- the fields are typed: `dict set p x abc` is an error for a `double` field,
  and an `int` read from a `double` field is a double (`1` becomes `1.0`),
  as with typed parameters;
- the fields are fixed: a field the record does not have, or `dict unset`,
  is a compile error (a computed name, an error at run time). To add keys,
  build a dict: `dict merge $p {z 1}`;
- once changed, the string lists the fields in the order they were
  declared. Until then a converted dict keeps its string as written.

In interpreted code a record is a dict. `dict get $p x` there converts it,
which costs more than on a plain dict the first time.

## Cost

Per iteration, in a `tjit::proc` unless noted (AMD Ryzen 7 3700U):

| | record | dict, compiled | dict, plain Tcl |
|---|---:|---:|---:|
| read two `double` fields and add | 6 ns | 255 ns | 237 ns |
| read and write two fields | 8 ns | 500 ns | 430 ns |
| make one (two fields) | 83 ns | 264 ns | 593 ns |
| one field of each record in a list | 13 ns | 152 ns | 134 ns |
| memory, two `double` fields | 111 bytes | 656 bytes | 656 bytes |
