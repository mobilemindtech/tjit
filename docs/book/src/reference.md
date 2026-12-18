# Command reference

All commands are in the `::tjit` namespace, which exports them.

## tjit::proc

```
tjit::proc name arglist ?rettype? body ?-types spec? ?-module name? ?-strict? ?-inline|-noinline?
```

Defines `name` as a compiled procedure. The procedure is compiled with its
module on the first call of any procedure of the module. See
[Writing tjit::procs](writing.md).

- `arglist`: as in `proc`, with optional `name:type` hints.
- `rettype`: optional return type, recognized because the body never
  starts with `-`.
- `-types {p1 t1 ... ?-> ret?}`: types without touching the argument list.
- `-module name`: compilation module; the default is the namespace.
- `-strict`: a call out to Tcl is a compile error.
- `-inline`: always inline it where its module calls it (only a hint for
  recursive procedures).
- `-noinline`: never inline it.

Types: `int`, `double`, `bool`, `char`, `string`, `bytes`, `list`, `dict`, `obj`,
and `void` (return only).

## tjit::jit

```
tjit::jit ?-module name? ?-norecurse? ?-package pkg ?version?? ?target ...?
```

Compiles procs that already exist. A target is a namespace (its procs and,
unless `-norecurse`, its children's) or a proc name or glob pattern,
resolved in the caller's namespace. `-package` requires the package and
takes the procs it defined (with targets, only those among them). Each proc
becomes a `tjit::proc` in its namespace, in module `jit:NS` (or `name` for
all of them with `-module`), and the modules are compiled now; a proc the
compiler refuses is defined again as the proc it was, and the module is
compiled without it. Procs that are already `tjit::proc`s are left alone.
Returns a dict: `compiled` (a list of procs) and `refused` (proc → the
reason). A name that matches no proc or namespace is an error; a pattern
that matches nothing is not.

Procs defined later (by a lazy `package require`, an `auto_load`, or a
library that redefines its procs) are not affected; TclOO methods and
`apply` lambdas are not procs.

## tjit::compile

```
tjit::compile ?module ...?
```

Compiles the given modules now instead of on first call, or all modules if
no module is given. Use it to pay the compile time at startup, or to see
compile errors early.

## tjit::tcl

```
tjit::tcl ?varNames? script
```

Runs `script` interpreted inside a compiled procedure, with the listed
locals (or every local named in the script) visible to it and updated
afterwards. Outside a `tjit::proc`, runs `script` in the caller's frame. See
[the hatch](calls.md#the-jittcl-hatch).

## tjit::report

```
tjit::report procName
```

Compiles the procedure's module if needed and returns a dict:

- `module`: the module name.
- `return`: the inferred return type.
- `calls`: a list of dicts `{line N kind direct|module|tcl command NAME}`,
  one per call the compiled code makes, sorted by line.
- `escapes`: the number of calls out to the Tcl interpreter (`kind tcl`).

## tjit::dump

```
tjit::dump types|c|mir procName
```

- `types`: dict `{return TYPE variables {name type ...}}` with the inferred
  types. `obj` is a generic Tcl value, `num` a number decided at run time,
  and `link` a variable linked to another frame or namespace.
- `c`: the C source of the procedure's module.
- `mir`: the MIR code of the module, as produced by the backend's C
  compiler.

## tjit::configure

```
tjit::configure ?-option ?value? ...?
```

With no arguments, returns all options. With one, returns its value.
Otherwise, sets options.

| option | default | meaning |
|---|---|---|
| `-enable` | `1` | `0`: later `tjit::proc`s are defined as plain procs |
| `-onfail` | `error` | `interp`: a module that fails to compile runs interpreted, with a warning on stderr |
| `-opt` | `-O2` | backend optimization level (`-O0` … `-O2`) |
| `-cache` | see below | directory of the compile cache; `""` keeps it in memory only |
| `-perfmap` | `0` | `1`: write `/tmp/perf-PID.map`, so Linux `perf` names compiled code (see [Profiling](performance.md#profiling)) |
| `-outline` | `1` | cold paths (arms that only raise errors, big arms of `if`/`switch` outside loops) go to C functions of their own, generated only if they run |
| `-tierup` | `0` | `N`: a module runs as plain Tcl for its first `N` calls (of any of its procs), then is compiled; `0` compiles on the first call |
| `-background` | `0` | `1`: a module is compiled, and all its machine code generated, in another thread; its procs run as plain Tcl until it is ready |
| `-profile` | `0` | `1`: modules compiled from now on count calls, branches and the values they convert, for [`tjit::profile`](#tjitprofile) (slower: 1.2–1.7× in tight numeric loops) |

`-tierup` and `-background` trade exactness for latency: while a module runs
as plain Tcl (tier 0), its procs are the procs they stand for, so the type
annotations are not enforced (no conversion of the arguments, bignums
instead of overflow errors) and what the compiler would refuse (with
`-onfail error`) only shows when the module compiles. `tjit::compile`
compiles at once, whatever `-tierup` says; with `-background 1` it returns
before the code is ready. Modules holding the commands of C functions
(`tjit::ffi::func`) are always compiled at once. See
[the first call](performance.md#the-first-call).

## tjit::profile

```
tjit::profile procName ?-reset?
```

The counters of a procedure whose module was compiled with
`tjit::configure -profile 1`:

- `calls`: how many times it was called;
- `branches`: for each conditional jump (`if`, loop conditions...),
  `{line L pc P not N taken N}`;
- `conversions`: for each place where a value is converted to a number
  (`conv`), to a boolean for a condition (`cond`), compared with `<`, `==`...
  (`cmp`), or passed to a typed parameter of a direct call (`arg`),
  `{line L pc P kind K int N double N other N}`: how many times it held an
  integer, a double, or anything else (a string, parsed there).

Lines count from the first line of the body. `-reset` zeroes the counters
of the procedure's module.

```tcl
tjit::configure -profile 1
tjit::proc f {xs} { set s 0; foreach x $xs { if {$x > 10} { incr s $x } }; return $s }
f {1 20 30}
tjit::profile f
;# calls 1 branches {{line 1 pc 17 not 2 taken 1}} conversions {...}
```

## tjit::cache

```
tjit::cache info|clear
```

`info` returns a dict `{dir DIR hits N misses N memory N}`: the cache
directory, the modules found in the cache and compiled since the package
was loaded, and the entries kept in memory. `clear` forgets the entries in
memory and deletes the files. See
[the compile cache](writing.md#the-compile-cache).

## tjit::memtime

```
tjit::memtime script ?count?
```

Like `time`: runs `script` `count` times (default 1) in the caller's frame.
It returns a dict:

| key | meaning |
|---|---|
| `us` | microseconds per iteration |
| `allocs`, `frees` | memory blocks allocated and freed per iteration by Tcl's allocator (this thread) |
| `held` | change in the bytes Tcl's allocator holds, over the whole run: memory allocated and not yet freed when the run ends (results kept, caches, leaks); negative when the run freed more than it allocated |
| `malloc` | change in the bytes in use by `malloc` (glibc), over the whole run; blocks over 16 KB go there directly |

```tcl
tjit::memtime {build 1000} 10
;# us 1058.2 allocs 2012.6 frees 1812.1 held 47684 malloc 38416
```

What `tjit::memtime` itself allocates is subtracted: an empty script
reports 0. The first run of a script object includes its compilation to
bytecode, and the first call of a `proc` or `tjit::proc` its compilation:
call it once before, and give a `count` for short calls (`us` has the
clock's resolution, 1 µs). The same script in a variable is compiled once:
`set s {f $x}; tjit::memtime $s; tjit::memtime $s 100000`.

`Tcl_Obj` structures come from a cache of their own and are not counted
in `allocs`; their strings and list storage are. The allocation keys need
Tcl's threaded allocator (the default build on Linux and macOS); without
it, and on Windows, only `us` is returned. `malloc` is glibc only.
`tjit::memtime` comes with the `mir` backend's library.

## tjit::ffi::lib, tjit::ffi::func, tjit::ffi::struct, tjit::ffi::union, tjit::ffi::callback, tjit::ffi::pointer, tjit::net::fd

```
tjit::ffi::lib name paths
tjit::ffi::func lib cname|{cname tclname} params ?result?
tjit::ffi::struct name fields
tjit::ffi::union name fields
tjit::ffi::callback name params ?result? ?default?
tjit::ffi::pointer register|unregister|registered ptr ?tag?
tjit::net::fd channel ?read|write?
```

Load a shared library and declare its C functions as commands, called
directly from compiled code; declare structs (with bit fields), unions and
callback types (a `tjit::proc` as a callback is called directly); manage
the pointer registry; get the file descriptor of a Tcl channel. See
[Calling C libraries](ffi.md).

## tjit::data::vec

```
tjit::data::vec new|from|frombytes|get|len|type|list|bytes|set|push|fill|resize ...
```

A C array of numbers of one element type (`int8` to `int64`, `uint8` to
`uint32`, `float`, `double`) as a Tcl value; `get`, `len`, `set` and `push`
compile inline. See [Typed vectors](vectors.md). Comes with the `mir`
backend's library.

## tjit::data::record

```
tjit::data::record NAME {field:type | {field:type default} ...}
NAME new ?field value ...? | NAME from DICT | NAME fields | NAME is VALUE
NAME schema
tjit::data::recordname NAME ?NAMESPACE?
```

Defines a dict with fixed, typed fields, kept in a C array, and the type
`NAME` for `tjit::proc` signatures. `dict get`, `dict set` and the other
`dict` commands on values known to be records compile to direct accesses.
`recordname` gives the record a name means, fully qualified, or `""`.
See [Typed records](records.md).

## tjit::net

```
tjit::net::recv channel varName offset length ?-peek? ?-dontwait? ?-grow?
tjit::net::send channel data offset length ?-dontwait?
tjit::net::sendall channel data ?offset? ?length?
tjit::net::sendfile channel file offset length
tjit::net::sendtimeout channel ?ms?
```

Socket I/O between a socket and a typed vector or byte array, with no copy
and no C declarations; `recv` on a variable compiles to a direct call. See
[Sockets](net.md). Comes with the `mir` backend's library (not yet on
Windows).

## Environment variables

| variable | meaning |
|---|---|
| `JT_CACHE` | default compile cache directory (`""`: none on disk); the tests use none unless it is set |
| `JT_LINT` | `1`: the tests also compile the generated C with `gcc -Wall` |
| `JT_PERFMAP` | `1`: `tjit::configure -perfmap 1` at package load |
| `JT_CONFIG` | options of `tjit::configure`, applied at package load (in every thread), e.g. `JT_CONFIG="-background 1"` |
