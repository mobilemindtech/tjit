# Performance

All numbers in this chapter were measured on an AMD Ryzen 7 3700U laptop
(x86_64 Linux) with Tcl 9.0.2, the `mir` backend, and `-O2`, with the
machine otherwise idle. Each figure is the best of several runs. The
benchmarks are in `bench/` and can be rerun.

## Numeric code (`bench/numeric.tcl`)

Small kernels with typed parameters:

| benchmark | interpreted | tjit::proc | speedup |
|---|---:|---:|---:|
| `sumsq 1000000` (sum of squares) | 136.9 ms | 1.77 ms | **77x** |
| `fib 25` (recursive calls) | 79.5 ms | 1.24 ms | **64x** |
| `collatz 100000` (longest chain) | 2238 ms | 36.6 ms | **61x** |
| `gcdsum 300` (Euclid on 90000 pairs) | 55.2 ms | 2.24 ms | **25x** |
| `mandel 200 200` (doubles) | 1952 ms | 19.3 ms | **101x** |

Compiling the module of 5 procs (analysis, C generation, and native code)
takes 51 ms.

## A JSON tokenizer in plain Tcl (`bench/json.tcl`)

A character-by-character scanner over a 1 MB JSON document. The string
parameter is typed `string`; nothing else is annotated.

| task | interpreted | tjit::proc | speedup |
|---|---:|---:|---:|
| build the list of tokens (304301 tokens) | 559 ms | 62.7 ms | **8.9x** |
| scan only (count tokens) | 499 ms | 12.1 ms | **41x** |

Building the list is dominated by creating 300 thousand Tcl string objects,
which costs the same in both versions. The scan alone runs at 83 MB/s,
within 4.9x of a hand-written re2c validator in C.

## Unmodified tcllib packages (`bench/tcllib.tcl`)

Each package's procedures were redefined as `tjit::proc`s **without any
type annotation**, with one module per namespace. Procedures that did not
compile were left interpreted. The workload was timed and the result
compared with the interpreted run; all results are identical.

| package | interpreted | tjit::proc | speedup | compile time | procs compiled |
|---|---:|---:|---:|---:|---:|
| sha256 | 236 ms | 44 ms | **5.4x** | 0.39 s | 33/35 |
| aes | 291 ms | 74 ms | **3.9x** | 0.41 s | 30/31 |
| blowfish | 47 ms | 18 ms | **2.6x** | 0.33 s | 17/18 |
| uuencode | 83 ms | 42 ms | **2.0x** | 0.17 s | 6/6 |
| des | 79 ms | 39 ms | **2.0x** | 1.1 s | 17/20 |
| statistics | 47 ms | 30 ms | **1.6x** | 4.2 s | 164/169 |
| rc4 | 61 ms | 40 ms | **1.5x** | 0.22 s | 12/13 |
| ascii85 | 30 ms | 20 ms | **1.5x** | 0.18 s | 6/6 |
| json | 233 ms | 200 ms | 1.2x | 0.15 s | 13/20 |
| csv | 77 ms | 71 ms | 1.1x | 0.37 s | 14/14 |
| base32 | 14 ms | 15 ms | 1.0x | 0.16 s | 8/9 |
| soundex | 16 ms | 16 ms | 1.0x | 0.05 s | 1/1 |

md5, sha1, crc32, and crc16 run into the [64-bit limit](errors.md): their
code relies on Tcl's bignums to hold intermediate values.

How to read this table:

- **Arithmetic-heavy code gains the most** (sha256, aes, blowfish, des),
  even without types. The compiler infers integer types from the operations
  and the masks. Their lookup tables are namespace variables (`variable
  K`): a compiled procedure resolves such a variable once per call and
  then reads it through a pointer, as Tcl's own compiled locals do. Their
  untyped helpers get [specialized](writing.md#specialization) variants.
- **Code that mostly calls Tcl commands gains little.** json and csv spend
  their time in `regexp`, `string map`, `split`, and `lsort`, which run the
  same C code either way: profiled, both spend most of their time in Tcl's
  regular expression engine. json's parser procedures also pass variables
  by name with `upvar`, so they stay interpreted.
- **Compile time is paid once per module**, and then once per program
  change: it is usually well under a second; `statistics` compiles 164
  procedures in 3–4 s, and loads them from the
  [compile cache](writing.md#the-compile-cache) in 0.9 s on later runs.

## The first call

The backend generates the machine code of each C function on its first
call, not when the module compiles: `tjit::compile` takes a module to MIR,
and the first call of each function pays for its code generation, which
grows with the size of the function. In the HTTP [server of
tfast](https://github.com/mobilemindtech/tfast/blob/master/http/server.tcl)
the first request of each thread took ~0.5 s to generate the code of its biggest
procedures; later requests take ~1 ms.

Three things help, the first on by default:

- **Cold paths** (`-outline 1`): arms of `if` and `switch` that only end in
  an error, and big arms outside loops, become C functions of their own,
  generated only if they run. Arms inside loops stay where they are (a call
  per iteration would cost more than it saves).
- **Tiers** (`-tierup N`): a module runs as plain Tcl for its first `N`
  calls; code called a few times is never compiled.
- **Background compilation** (`-background 1`): the module is compiled, and
  all its machine code generated, in another thread, while its procs run as
  plain Tcl; the compiled commands replace them from the event loop when
  ready. Analysis and C generation (written in Tcl) still run in the
  calling thread, and are skipped on a [compile cache](writing.md#the-compile-cache) hit.

```
$ JT_CONFIG="-background 1" tclsh9.0 app.tcl    # an application of tfast
```

First request after start (one thread, the same server):

| | first request | later |
|---|---:|---:|
| default | 510–530 ms | ~1 ms |
| `-background 1` | 5 ms | ~1 ms |

The program needs an event loop (`vwait`, Tk) for the compiled commands
to be installed; until then the procs stay plain Tcl. While a module runs
as plain Tcl, its type annotations are not enforced (see
[`tjit::configure`](reference.md#tjitconfigure)).

## Profiling

### Counters in compiled code

`tjit::configure -profile 1` compiles modules with counters, read with
[`tjit::profile`](reference.md#tjitprofile): calls, how often each
branch is taken, and what values held where they are converted to numbers
(an integer already, a double, or a string to parse). It shows the hot
branches, and the places where untyped values cost a conversion.

### perf

With `tjit::configure -perfmap 1` (or `JT_PERFMAP=1` in the environment),
each function the backend generates is listed in `/tmp/perf-PID.map`,
the file Linux `perf` reads for JIT code. Profiles then name compiled
procedures, their specialized variants, and their Tcl entry points:

```
$ JT_PERFMAP=1 perf record tclsh app.tcl
$ perf report --stdio
    57.83%  tclsh9.0  [JIT] tid 190063  [.] ::pm::sq%int
    20.41%  tclsh9.0  [JIT] tid 190063  [.] ::pm::run
     1.38%  tclsh9.0  libtcl9.0.so      [.] CreateHashEntry
```

Code loaded before the option was set is not listed. Remove the map files
when done; perf does not.

## Making code fast

`tjit::memtime` (see the [reference](reference.md#jitmemtime)) reports the
allocations of a script along with its time. Allocation counts often
explain a speedup or the lack of one: a compiled loop that builds strings
still allocates each one.

1. **Keep the hot loop native.** Run `tjit::report` and move calls to Tcl
   commands out of the inner loop. `-strict` enforces this.
2. **Type the parameters of hot procedures.** `int`, `double`, and `string`
   let the compiler keep values unboxed from the start. Untyped numbers
   still work, with a run-time check of their type.
3. **Index strings rather than splitting them.** `string index $s $i` on a
   `string` parameter is an array access. `foreach c [split $s ""]` builds
   a list of objects.
4. **Put procedures that call each other in the same module.** Calls inside
   a module are C calls; calls across modules go through the Tcl command.
5. **Avoid passing locals by name in loops** (`scan ... v`, computed
   names, `eval`). They work, but each call mirrors the variables into a
   temporary frame. `binary scan`, `regexp`/`regsub` with literal variable
   names, and `upvar 1 $name` between procedures of one module are the
   exceptions (see [variables passed by name](calls.md#variables-passed-by-name)).
6. **Mask modular arithmetic early.** `& 0xFFFFFFFF` right after the
   operation keeps the computation in 64-bit registers and avoids the
   overflow error.
