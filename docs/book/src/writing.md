# Writing tjit::procs

```
tjit::proc name arglist ?rettype? body ?options?
```

`tjit::proc` takes the same arguments as `proc`, plus optional type hints
and options. The options come **after** the body.

## Type hints

Two equivalent forms are accepted, and you can mix them.

**Hints in the argument list**, written as `name:type`, with a default value
in the usual `{name:type default}` form. The return type goes between the
argument list and the body:

```tcl
tjit::proc count_digits {s:string {from:int 0}} int {
    set n 0
    set len [string length $s]
    for {set i $from} {$i < $len} {incr i} {
        if {[string is digit [string index $s $i]]} { incr n }
    }
    return $n
}
```

**The `-types` option** keeps the argument list as standard Tcl:

```tcl
tjit::proc count_digits {s {from 0}} {
    ...
} -types {s string from int -> int}
```

Rules:

- The hint uses a single colon. `::` is namespace syntax and is rejected.
- A parameter without a hint is `obj`, a generic Tcl value. A procedure
  without a return type has its return type inferred.
- `args` is always a `list` and must be the last parameter.
- The default value is checked against the type: `{n:int abc}` is an error.
- In the interpreted version, the hints are removed, so `$s` works whether
  the code runs compiled or interpreted.

## Types

| type | in compiled code | notes |
|---|---|---|
| `int` | 64-bit integer | overflow is an error, see [Errors](errors.md) |
| `double` | C `double` | |
| `bool` | 0/1 | accepts every Tcl boolean form on entry |
| `char` | one Unicode code point | a string of exactly one character |
| `string` | Unicode array | `string index` and `string length` are O(1) |
| `bytes` | byte array | binary data: `string index/range/length` on the bytes |
| `list` | Tcl list | elements are read without copying in loops |
| `dict` | Tcl dict | |
| `obj` | any Tcl value | the default for parameters without a hint |
| `void` | (return only) | returns the empty string |

A `bytes` parameter must hold a byte sequence (characters up to `\xFF`,
as `binary format` or a binary channel produce); anything else is Tcl's
own error at the call. Indexing reads the byte array directly, without
converting the data to a Unicode array, which is faster and keeps the
value binary for the Tcl commands it goes to next. A `bytes` variable that
is assigned something else later must still hold bytes when it is
indexed.

On entry, an argument is converted to its declared type once, with Tcl's
own error message if it does not fit (`expected integer but got "abc"`).
Pay conversion costs at the boundary, not inside the loop.

## Type inference

Local variables have no hints. Their types are inferred from literals,
operations, parameter types, and the return types of other `tjit::proc`s:

```tcl
tjit::proc mean {xs} {
    set s 0.0
    foreach x $xs { set s [expr {$s + $x}] }
    expr {$s / [llength $xs]}
}
tjit::dump types mean   ;# return double variables {xs obj s double x obj}
```

When the compiler cannot pin a value down, for example `$a + $b` with
untyped parameters, it uses a *dynamic number*. The value is an integer or a
double, decided at run time with Tcl's rules, and non-numeric strings fail
with Tcl's messages:

```tcl
tjit::proc add {a b} { expr {$a + $b} }
add 1 2.5     ;# 3.5
add 1 x       ;# cannot use non-numeric string "x" as right operand of "+"
```

Dynamic numbers are fast, but declared types are faster. In hot numeric
code, give the parameters a type.

## Modules

`tjit::proc`s are compiled in **modules**. By default, the module is the
procedure's namespace. A module is compiled as a single unit of C the first
time any of its procedures is called. Inside a module:

- calls between `tjit::proc`s are direct C calls, with unboxed arguments and
  return values;
- the backend sees the whole module, so it can optimize across procedures,
  and it inlines calls to small procedures by itself.

## Inlining

By default the backend (MIR) inlines a call to another procedure of the
module when the callee is small, about 50 MIR instructions. You can
override this per procedure:

- `-inline`: every call from the module is inlined, whatever the size. A
  procedure that calls itself, directly or through others, only gets a
  stronger hint (inlined up to about 200 instructions), since forcing it
  would never end.
- `-noinline`: calls from the module are never inlined. Use it to keep a
  large, rarely called procedure from bloating its callers.

Calls from Tcl and from other modules go through the Tcl command and are
never inlined. Measured on a loop calling two small helpers 3 million
times: 29.5 ms with `-inline`, 32.9 ms by default, 40.0 ms with
`-noinline`.

## Specialization

A procedure without type hints receives generic Tcl values: a caller in
the same module that has an integer in a machine register has to box it
into a Tcl object, and the callee converts it back. To avoid this, when a
call in the module passes computed numbers (`int` or `double`) to
parameters without a type, the compiler also compiles a **variant** of
the callee with those parameters typed, and the call goes to it:

```tcl
tjit::proc sq {x} { expr {$x * $x} }      ;# no hints
tjit::proc sum {n:int} int {
    set s 0
    for {set i 0} {$i < $n} {incr i} { incr s [sq $i] }   ;# calls sq with an int x
    return $s
}
```

Measured on 3 million calls: 203 ms without the variant, 9.2 ms with it,
the same as declaring `x:int`.

- The callee sees the same value: a computed number's string is its
  canonical form, as in Tcl. Literal arguments (`sq 007`) keep their text
  and are not specialized.
- Up to 4 variants per procedure. A variant that does not compile (a
  typed variable cannot do what the untyped one could, such as `incr` of a
  `double`) is dropped, and its callers call the procedure itself.
- Calls from Tcl and from other modules use the procedure as declared.
- `tjit::report` lists a call of a variant under the procedure's name;
  `tjit::dump c` shows the variants as `name%int`, `name%double,obj`...

Redefining, renaming, or deleting a `tjit::proc` invalidates its module,
which is recompiled on the next call. Calls from other modules go through
the Tcl command, so they always see the current definition.

Use `-module name` to group procedures from different namespaces, or to
isolate an experimental procedure. **If one procedure of a module fails to
compile, the whole module fails** (or runs interpreted with
`-onfail interp`), so keep code you are unsure about in its own module.

## Options

| option | effect |
|---|---|
| `-types spec` | types as `{p1 t1 p2 t2 ... ?-> ret?}` |
| `-module name` | compilation module (default: the namespace) |
| `-inline` | always inline this procedure where other procedures of its module call it |
| `-noinline` | never inline it |
| `-strict` | any call out to the Tcl interpreter is a compile error |

`-strict` guarantees that the procedure runs entirely in native code.
Without it, the compiler calls the Tcl command for anything it can't
translate. See [Calling Tcl](calls.md).

## Global configuration

```tcl
tjit::configure                    ;# -enable 1 -onfail error -opt -O2 -perfmap 0 -outline 1 -tierup 0 -background 0 -cache ...
tjit::configure -onfail interp     ;# a module that fails to compile runs interpreted (with a warning)
tjit::configure -enable 0          ;# tjit::proc defines plain procs from now on
tjit::configure -opt -O1           ;# backend optimization level
tjit::configure -cache ""          ;# no compile cache on disk
tjit::configure -background 1      ;# compile in another thread, run as Tcl meanwhile
tjit::configure -tierup 100        ;# run as Tcl for the first 100 calls of a module
```

## The compile cache

Compiling a module the first time costs its analysis, C generation, and C
compilation: from a few milliseconds to a few seconds for a package with
hundreds of procedures. The result is cached, in memory and on disk, so the
next run of the program (or a redefinition back to a version already seen)
loads it instead. With the `mir` backend the cache holds the compiled MIR,
so the C compiler doesn't run either. For tcllib's statistics package (164
procedures), compiling takes 3.8 s the first time and 0.9 s from the cache.

- The directory is `-cache` (default: `$JT_CACHE`, else
  `$XDG_CACHE_HOME/tjit`, else `~/.cache/tjit`). An empty value
  keeps the cache in memory only.
- An entry is used only when everything that went into it is the same: the
  procedures' bytecode and signatures, the Tcl version, the backend and its
  options, the version of tjit itself, and what the compiler saw outside
  the module (which names were `tjit::proc`s, with which signatures, or plain
  commands). Otherwise the module is compiled again and the entry replaced.
- `tjit::cache info` reports the directory and the hits and misses;
  `tjit::cache clear` deletes the entries. Deleting the directory is safe.
- Only load cache files you trust: an entry contains code that will run.
