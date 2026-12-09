# Typed vectors

Tcl has no array of machine numbers: a list of a million integers is a
million `Tcl_Obj`s (about 56 MB) plus the list's own array, and changing an
element means a new object. `::tjit::data::vec` is a C array of numbers of
one element type held in a Tcl value:

- no allocation per element: 1M `int32` elements are 4 MB;
- `get`, `set`, `len` and `push` compile inline in a `tjit::proc`: about
  4–5 ns per element, against 80 ns to build a list with `lappend`;
- it is still a Tcl value: it prints as a list of numbers, list commands
  read it, and it is copied on write like any other value;
- a C function declared with `tjit::ffi::func` gets its memory with no copy.

```tcl
package require tjit
namespace import ::tjit::data::vec

tjit::proc histogram {data} {
    set h [vec new int32 256]
    set n [vec len $data]
    for {set i 0} {$i < $n} {incr i} {
        set b [vec get $data $i]
        vec set h $b [expr {[vec get $h $b] + 1}]
    }
    return $h
}
histogram [vec frombytes uint8 [read $chan]]
```

`::tjit::data::vec` comes with the `mir` backend's library (libjtmir).

## Element types

| type | C type | alias |
|---|---|---|
| `int8`, `uint8` | `signed char`, `unsigned char` | `byte` = `uint8` |
| `int16`, `uint16` | `short`, `unsigned short` | |
| `int32`, `uint32` | `int`, `unsigned int` | `int` = `int32`, `uint` = `uint32` |
| `int64` | `long long` | |
| `float`, `double` | `float`, `double` | |

An integer stored into a narrower element is cut to its width, as C (and
`binary format`) does: `300` in a `uint8` is `44`, `-1` is `255`. A double
into an integer vector is an error (`expected integer but got "1.5"`); an
integer into a `float`/`double` vector is converted.

## Subcommands

```
vec new TYPE N ?VALUE?           a vector of N elements, zero or VALUE
vec from TYPE LIST               the numbers of LIST (or another vector, converted)
vec frombytes TYPE BYTES         a byte array as elements (machine byte order)
vec get VEC INDEX                an element
vec len VEC                      the number of elements
vec type VEC                     the element type
vec list VEC                     a plain Tcl list of the elements
vec bytes VEC ?FIRST? ?LAST?     the elements' memory as a byte array
                                 (elements FIRST..LAST, as lrange)
vec find VEC VALUE ?FIRST? ?LAST?   the index of the first element equal
                                 to VALUE, or -1 (FIRST..LAST as lrange)
vec search VEC BYTES ?FIRST? ?LAST? the index where BYTES first occurs,
                                 whole within FIRST..LAST, or -1 (int8/uint8)
vec set VARNAME INDEX VALUE      change an element; returns the vector
vec push VARNAME VALUE ?...?     append (amortized growth); returns the vector
vec fill VARNAME VALUE ?FIRST? ?LAST?   set a range (default: all)
vec resize VARNAME N             cut, or grow with zeros
```

Indexes are Tcl's: `5`, `end`, `end-1`, `i+1`. An index out of range is an
error (`TJIT VEC RANGE`), unlike `lindex`, which returns an empty string.
`find`, `search` and `bytes` take a range as `lrange` does instead: it is
clamped to the vector, and an empty one finds nothing.

`find` and `search` scan in C (`memchr` on byte vectors), so a parser
finds delimiters without a loop of `vec get`:

```tcl
set head [vec search $buf "\r\n\r\n" 0 [expr {$used - 1}]]  ;# end of an HTTP head
set sp   [vec find $buf 32]                                   ;# the first space
```

In a `tjit::proc` both are direct calls, as `get`, `len` and `bytes` are.

`set`, `push`, `fill` and `resize` take a variable name and change the
vector in place when the variable holds the only reference; when it is
shared (another variable, a list, an argument still held by the caller),
the variable gets a changed copy, as `lset` and `dict set` do:

```tcl
set v [vec from int32 {1 2 3}]
set w $v
vec set w 0 9          ;# w is {9 2 3}, v is still {1 2 3}
```

## As a Tcl list

A vector is an abstract list (Tcl 9): `llength`, `lindex`, `foreach`,
`lmap`, `lrange`, `lreverse`, `lsort`, `in`, `join` and string commands
work on it without converting it. `lrange` and `lreverse` give vectors of
the same type. Commands that change a list (`lappend`, `lset`, `linsert`)
turn it into an ordinary list; a later `vec` command converts it back,
with type `int64` if every element is an integer and `double` otherwise.
Any list of numbers can be passed where a vector is expected, the same way:
`vec get {4 5 6} 1` is `5`.

## In compiled code

In a `tjit::proc`, `vec get`, `vec len`, `vec set` and `vec push` are
compiled to direct accesses of the C array. `vec get` gives a number whose
kind (integer or double) is known at run time. Everything else is called as
the command.

- `set` and `push` need the variable named literally: a local, a
  `global`/`variable`/`upvar` variable (also passed by name to another
  `tjit::proc`), or a qualified name (`vec set ::cfg::v 0 1`, through the
  command). A computed name (`vec set $name ...`) is a compile error.
- The fastest loop is an index loop with `vec get`. `foreach` over a vector
  reads the C array too, and reuses the loop variable's number object
  instead of allocating one per element.

1M elements (`bench`-style loop in a `tjit::proc`, AMD Ryzen 7 3700U):

| | vec | list |
|---|---:|---:|
| fill (`vec set` / `lappend`) | 18 ms | 91 ms |
| `push` | 20 ms | — |
| sum, index loop (`vec get`) | 5.8 ms | — |
| sum, `foreach` | 11.6 ms | 12.6 ms |
| memory, `int32` | 4 MB | ~56 MB |

## With C functions

A `T[]` parameter of `tjit::ffi::func` takes a vector of the same element type
(`int32[]` and an `int32` vector, `double[]` and a `double` vector) without
a copy: the function gets the vector's own memory. With a declared length
(`T[LEN]`), the vector must have at least `LEN` elements, or it is copied.
A `bytes` parameter takes any vector's memory as bytes. Other values are
converted as before.

```tcl
tjit::ffi::lib c {libc.so.6}
tjit::ffi::func c {memcmp memcmpi} {a:int32[] b:int32[] n:size_t} int
set x [vec from int32 {1 2 3}]
memcmpi $x $x 12        ;# 0, no copy of either argument
```

The function must not write into an input array: the vector is a Tcl value
that other variables may share. To have a C function write into a vector,
declare the parameter `into` (`T[LEN]:into`, `bytes[LEN]:into`) and pass a
variable name: the vector is changed in place when the variable holds the
only reference, and copied first otherwise. A parameter `name:offset.P`
points `P` into the middle of the vector, with the range checked:

```tcl
tjit::ffi::func c recv {fd:int buf:bytes[n]:into off:offset.buf n:size_t flags:int} int64
set buf [vec new byte 4096]
set k [recv $fd buf 100 512 0]     ;# up to 512 bytes into buf[100..611]
```

See [Offsets and writing into vectors](ffi.md#offsets-and-writing-into-vectors).
Output arrays (`T[LEN]:out`, a list) and output buffers (`bytes[LEN]:out`,
a new byte array, which `vec frombytes` converts) still work as before.
