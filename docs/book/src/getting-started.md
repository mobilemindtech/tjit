# Getting started

## Installing a release

Each [release](https://github.com/mobilemindtech/tjit/releases) has a
prebuilt package per platform: Linux (x86_64, aarch64), macOS (arm64,
x86_64), and Windows (x86_64). Unpack it into a directory on your Tcl's
`auto_path`, such as `/usr/local/lib/tcl9.0`, or add the directory you
unpacked it in:

```tcl
lappend auto_path /path/to/dir      ;# the directory holding tjit0.1/
package require tjit
```

One package works with any Tcl 9.0.x or 9.1.x.

## Building the backend

The default backend, `libjtmir`, is a small C library built on
[MIR](https://github.com/vnmakarov/mir) and its C compiler, c2mir. The
Makefile fetches MIR at a pinned commit and builds it:

```sh
git clone https://github.com/mobilemindtech/tjit.git
cd tjit/native
make            # produces ../lib/libjtmir.so (.dylib, .dll)
```

The build needs `cc`, `git`, and the `tclConfig.sh` of Tcl 9.0 or 9.1. The
Makefile finds it through `tclsh9.0`; set `TCLSH=...` (for example
`TCLSH=tclsh9.1`) or `TCLCONFIG=...` to choose another. The library uses Tcl
stubs and only stub slots present in every Tcl 9, so one build works with
any Tcl 9.0.x or 9.1.x.

The first build of a checkout also regenerates `lib/rt_tcl.h`, the small Tcl
header the generated code is compiled with, for the platform's types. On
Windows, build in an MSYS2 MinGW-w64 shell (`mingw-w64-x86_64-gcc`, `make`,
`git`) against a Tcl built there; `tools/smoke.tcl` checks a new build
stage by stage.

`make install` (from the top directory) installs the package into a directory
on that Tcl's `auto_path`; `PKGDIR=...` chooses another, and `DESTDIR=...`
stages it for packaging. `make test` runs the test suites.

Or use the checkout directly: the package itself is plain Tcl in `lib/`. Put
that directory on your `auto_path`:

```tcl
lappend auto_path /path/to/tjit/lib
package require tjit
```

If `libjtmir.so` is missing (not built), the package still loads, and
`tjit::proc` defines ordinary procs.

## Your first tjit::proc

```tcl
package require tjit

tjit::proc fib {n:int} {
    if {$n < 2} { return $n }
    expr {[fib [expr {$n-1}]] + [fib [expr {$n-2}]]}
}

puts [fib 25]                  ;# 75025: compiles the module, then runs natively
puts [tjit::dump types fib]     ;# return int variables {n int}
```

`n:int` tells the compiler that `n` is an integer. The compiler infers the
return type and the types of the local variables. Without the hint, `fib`
still compiles, but `n` arrives as a generic Tcl value, and the arithmetic
checks its type at run time.

Calling `fib` with a value that is not an integer gives the same error as
Tcl:

```tcl
fib abc   ;# expected integer but got "abc"
```

## Compiling an existing library

`tjit::jit` compiles procs that already exist, such as a library's, without
changing their source:

```tcl
package require sha256
tjit::jit ::sha2                 ;# every proc of ::sha2 and its children
tjit::jit -package md5           ;# require md5 and compile the procs it defines
tjit::jit ::mylib::parse*        ;# procs matching a pattern
```

Each proc is redefined as a `tjit::proc` in its namespace (one module per
namespace, so calls between them are C calls) and compiled at once. A proc
the compiler refuses stays the proc it was. The result says which:

```tcl
% tjit::jit ::sha2
compiled {::sha2::SHA256Init ...} refused {::sha2::hmac {"vwait" works on ...}}
```

The procs keep their names: callers go on calling `sha2::sha256` as before
and get the compiled code. A module is only how tjit groups procedures for
compilation; it adds no command and renames nothing.

`-package md5` is `package require md5` followed by compiling the procs
that the require defined, wherever they are: useful when you don't know
the package's namespaces.

`-module` puts the procs of several targets in one module. Calls inside a
module are direct C calls; calls between modules go through Tcl. Use it
when the namespaces call each other a lot:

```tcl
namespace eval ::a { proc sum {x y} { expr {$x + $y} } }
namespace eval ::b { proc double {x} { ::a::sum $x $x } }
tjit::jit -module m ::a ::b
::b::double 5      ;# 10: compiled, and its call to ::a::sum is a C call
```

## Looking inside

```tcl
tjit::dump types fib     ;# inferred types of the return value and locals
tjit::dump c fib         ;# the C generated for fib's module
tjit::dump mir fib       ;# the MIR code of the module
tjit::report fib         ;# calls the compiled code makes, with line numbers
```

`tjit::report` is the main tool for performance work. It lists every place
where compiled code calls back into the Tcl interpreter. See
[Calling Tcl](calls.md).

## Running the tests

```sh
tclsh9.0 tests/all.tcl                  # every suite; exit status 1 on any failure
tclsh9.0 tests/all.tcl calls vars       # some suites
JT_LINT=1 tclsh9.0 tests/all.tcl        # also compiles the generated C with gcc -Wall
```

The GitHub workflow `tests` runs every suite, with `JT_LINT=1`, on Tcl
9.0.0, 9.0.4, and 9.1.0.
