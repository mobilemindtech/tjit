# tjit

[![tests](https://github.com/mobilemindtech/tjit/actions/workflows/tests.yml/badge.svg)](https://github.com/mobilemindtech/tjit/actions/workflows/tests.yml)
[![book](https://github.com/mobilemindtech/tjit/actions/workflows/book.yml/badge.svg)](https://github.com/mobilemindtech/tjit/actions/workflows/book.yml)

Compile Tcl procedures to native code at run time. Write plain Tcl, declare
the procedure with `tjit::proc` instead of `proc`, and it runs as machine
code, generated through C and [MIR](https://github.com/vnmakarov/mir).

```tcl
package require tjit

tjit::proc collatz {limit:int} {
    set best 0; set arg 0
    for {set n 1} {$n < $limit} {incr n} {
        set x $n; set steps 0
        while {$x != 1} {
            if {$x % 2 == 0} { set x [expr {$x / 2}] } else { set x [expr {3*$x + 1}] }
            incr steps
        }
        if {$steps > $best} { set best $steps; set arg $n }
    }
    return $arg
}

collatz 100000   ;# compiled on the first call, then ~60x faster than interpreted
```

**Every `tjit::proc` is also a valid `proc`.** Type hints (`limit:int`) are
optional and are stripped when the code runs interpreted. Without a backend,
or when compilation fails with `-onfail interp`, the same code runs in the
interpreter and gives the same result.

📖 **Documentation**: [the tjit book](docs/book/src/SUMMARY.md) (mdBook,
in `docs/book`), including
[design, motivation, and rationale](docs/book/src/design.md).

## Results

AMD Ryzen 7 3700U, Tcl 9.0.2, `mir` backend, idle machine:

| workload | speedup |
|---|---:|
| numeric kernels (`bench/numeric.tcl`: sum of squares, fib, collatz, gcd, mandelbrot) | **25–101x** |
| JSON scanner in plain Tcl, 1 MB (`bench/json.tcl`) | **41x** (8.9x when building the token list) |
| tcllib sha256 / aes / blowfish / des, **no annotations** (`bench/tcllib.tcl`) | **5.4x / 3.9x / 2.6x / 2.0x** |
| tcllib uuencode, statistics, rc4, ascii85 | 1.5–2.0x |
| tcllib json, csv, base32, soundex (mostly calls to Tcl commands) | 1.0–1.2x |

`tjit::jit ::ns` (or `tjit::jit -package name`) compiles the procs a
library already defined, unmodified; the ones that don't compile stay
interpreted.

`::tjit::data::vec` holds numbers in a C array (int8 to int64, float,
double) as a Tcl value: no object per element, `get`/`set`/`push` inline in
compiled code, and C functions get its memory without a copy.
`::tjit::data::record Point {x:double y:double}` defines a dict with typed
fields: on a parameter `p:Point`, `dict get $p x` and `dict set p x ...` are
a load and a store.

As a coverage test, 98% of tcllib's procedures (3534 of 3611) compile
without type annotations, and none triggers a compiler error. See
[Performance](docs/book/src/performance.md) for the full tables and what
makes code fast.

## What compiles

The core language becomes native code: arithmetic and `expr`, control flow
(`if`, `for`, `while`, `foreach`, `lmap`, `switch`, `try`, `catch`),
strings, lists, dicts (including `dict update`/`dict with`), local and
namespace variables, arrays, `upvar` (by reference between `tjit::proc`s),
`binary scan`, and direct C calls between `tjit::proc`s. Any other command is called through
the Tcl interpreter, with the same semantics. A few constructs that need the
procedure's own Tcl frame (`yield`, `info frame`, ...) are
refused with a clear message. The `tjit::tcl` hatch runs such a fragment
interpreted inside a compiled procedure.

C libraries are declared, not wrapped: `tjit::ffi::func` turns a C function into
a command, and compiled code calls it directly (see
[Calling C libraries](docs/book/src/ffi.md)):

```tcl
tjit::ffi::lib sqlite3 {libsqlite3.so.0 libsqlite3.dylib sqlite3.dll}
tjit::ffi::func sqlite3 sqlite3_open {filename:string db:pointer.sqlite3:out} int
tjit::ffi::func sqlite3 sqlite3_step {stmt:pointer.stmt} int
```

Integers are 64 bits: an operation that would need a bignum raises an error
instead of giving a wrong value. Masked, modular arithmetic, as used by
hashes and ciphers, is exempt.

```tcl
tjit::dump types fib        ;# inferred types
tjit::dump c fib            ;# generated C
tjit::report fib            ;# where compiled code calls back into Tcl
tjit::configure -onfail interp
```

## Installing

Prebuilt packages for Linux (x86_64, aarch64), macOS (arm64, x86_64), and
Windows (x86_64) are attached to each
[release](https://github.com/mobilemindtech/tjit/releases): unpack one
into a directory on your Tcl's `auto_path` (or add its parent to it) and
`package require tjit`.

## Building

Requires Tcl 9.0 or 9.1, a C compiler, and git. CI tests Tcl 9.0.0, 9.0.4, and
9.1.0 on x86_64 Linux, and Tcl 9.0.4 on aarch64 Linux, macOS (arm64 and
x86_64), and Windows (x86_64, MinGW-w64 under MSYS2); one build of the library
works with any Tcl 9.

```sh
make                   # fetches MIR at a pinned commit, builds lib/libjtmir.so
make test              # the test suites
make install           # into the Tcl's auto_path; PKGDIR=... DESTDIR=... to change
```

`TCLSH=tclsh9.1` builds and installs for another Tcl. Or skip the install and
put `lib/` on your `auto_path`.

## Tests and benchmarks

```sh
tclsh9.0 tests/all.tcl                    # every suite; exit status 1 on any failure
JT_LINT=1 tclsh9.0 tests/all.tcl          # also compiles the generated C with gcc -Wall
tclsh9.0 bench/numeric.tcl
tclsh9.0 bench/json.tcl ?KB?
tclsh9.0 bench/tcllib.tcl ?TCLLIB_MODULES? ?case ...?
```

Every test runs compiled and interpreted and compares the results.

## Future work

- Integers beyond 64 bits (Tcl's bignums): today an overflow error; it keeps
  tcllib's md5, sha1, and crc32 from compiling.
- The rest of tcllib's refusals (2.1%): `vwait`/`trace` on locals, `info
  args/body/default/vars`, linked variables used before they are linked.
- `errorInfo` names the procedure qualified (Tcl: as it was called), and the
  first call, which compiles the module, adds one `invoked from within` line.
- An MSVC build on Windows (MinGW-w64 works), and DWARF for gdb.
- Compiled regular expressions: csv and json spend their time in Tcl's regex
  engine.
- Profile-guided speculation: tiers by call count (`-tierup`) and
  compilation in a background thread (`-background`) exist; the next step
  is code specialized on observed types and branches, with
  deoptimization back to Tcl (docs/design.md §59).

## Documents

- [The book](docs/book/src/SUMMARY.md): user guide, reference, and design
  (English). Build it with `mdbook build docs/book`.
- [docs/design.md](docs/design.md): detailed design notes and the history of
  each phase (Portuguese).
- [docs/estudo.md](docs/estudo.md): the initial study and prototype
  (Portuguese).


## License

MIT, see [LICENSE](LICENSE). The MIR backend fetched by `native/Makefile` is
MIT as well.
