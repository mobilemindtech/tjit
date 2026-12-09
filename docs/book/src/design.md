# Design: motivation, how it works, and why

This chapter explains why tjit exists, how it turns a Tcl procedure into
machine code, and the reasoning behind the main decisions. The detailed
design notes, written in Portuguese while the project was being built, are
in [`docs/design.md`](https://github.com/mobilemindtech/tjit/blob/master/docs/design.md).

## Motivation

Tcl is a good language for glue, configuration, and tooling, but it is slow
at work done one character or one number at a time, such as parsers,
tokenizers, checksums, ciphers, and numeric loops. The usual answer is to
rewrite the hot part in C as an extension. That works, but it means a
second language, a build step, and code that the people who maintain the
Tcl code may not be able to change.

Compiling Tcl has been tried before. **tclquadcode** compiled bytecode
through an SSA form to LLVM, with good results. It depended on LLVM through
Tcl bindings, and it stopped at Tcl 8.6 and LLVM 3.9: a huge dependency
that changes faster than a small team can follow.

tjit aims at something smaller:

- **The source stays Tcl.** The fast version and the readable version are
  the same code, and the interpreter is always available to check it.
- **It is opt-in, per procedure.** You choose what to compile; nothing else
  changes.
- **The dependency is small.** The compiler is about 4500 lines of Tcl, and
  the runtime about 1000 lines of C. The native backend is one C file on top
  of MIR, a compact JIT library with no dependencies, pinned to a known
  commit.

## What the prototype showed

Before writing the compiler, a prototype translated Tcl bytecode to C in two
ways and compiled it with `gcc -O2`:

| benchmark | interpreted | C keeping `Tcl_Obj` values | C with native values |
|---|---:|---:|---:|
| sum of squares, 1e6 | 1x | 0.5x | ~190x |
| `fib 25` | 1x | 1.4x | ~165x |

Translating bytecode to C one instruction at a time, while keeping every
value as a `Tcl_Obj`, gains nothing. It is even slower, because Tcl's
bytecode engine is already efficient at dispatch. The cost lies in boxing,
reference counting, generic type dispatch, and command calls. **Speed comes
from keeping values out of `Tcl_Obj`**: integers in registers, strings as
arrays of code points, and calls between compiled procedures as C calls.

That result shapes the whole design: **the compiler is built around
types.** Its job is to find out, for each value, what it really is, and to
generate code for that type.

## The pipeline

```
tjit::proc ──► signature parser ──► registers a stub command
                                       │  first call (or tjit::compile)
                                       ▼
          Tcl compiles the body to bytecode (as for any proc)
                                       │
                                       ▼
   front-end: bytecode ──► normalized instructions (frontend.tcl)
                                       │
                                       ▼
   analysis: types, ownership, variables, calls (analyze.tcl)
                                       │
                                       ▼
   C generation, one C unit per module (codegen.tcl)
                                       │
                                       ▼
   backend: C ──► MIR ──► machine code (libjtmir), commands installed
```

### Front-end: reuse Tcl's own bytecode

The compiler doesn't parse Tcl source. It asks Tcl to compile the body,
exactly as for a normal `proc`, and reads the bytecode.

*Why:* Tcl's parsing rules (quoting, substitution, `expr` syntax, which
commands are compiled inline) are subtle, and the bytecode compiler is the
reference implementation of them. Starting from bytecode means that
`if`, `for`, `expr`, `switch`, and the `string`/`list`/`dict` subcommands
arrive already resolved into operations, and everything left as a command
call really is one. The cost is that the bytecode format is an internal
interface that changes between Tcl versions. The front-end isolates it, so
a new Tcl version means updating one file. Porting to Tcl 9.1 took six
new opcodes (`isEmpty`, `swap`, `jumpTableNum`, `errorPrefixEq`,
`uplevel`, `dictPut`); the operand-width renames (`push4` → `push`) were
already normalized away.

### Analysis: abstract interpretation

The analyzer runs the bytecode **abstractly**: instead of values, the stack
and the variables hold *types* (`int`, `double`, `bool`, `char`, `string`,
`list`, `num`, `obj`, ...). It iterates over the control flow until nothing
changes (a fixpoint). The return types of the procedures in a module feed
each other in the same way. Along the way, it decides:

- the type of each local and stack slot;
- which values are *borrowed* (an alias of a variable or literal, with no
  reference count operation) and which are *owned*;
- which commands are direct calls, calls out to Tcl, or refused;
- which locals must be mirrored into a Tcl frame for a command that takes a
  variable name;
- which integer operations only need their low 64 bits (modular
  arithmetic).

*Why abstract interpretation over the bytecode:* the bytecode is a stack
machine with jumps. Simulating it with types is the most direct way to know
what is on the stack at every point, with no intermediate representation
to keep in sync.

### Code generation: C as the intermediate language

The generator emits C, one C variable per local and per stack slot, with
gotos for control flow.

*Why C rather than a lower-level IR:*

- **You can read it**: `tjit::dump c` shows exactly what will run, and a bug
  in the generator shows up as wrong C, not as a crash in opaque code.
- **You can check it**: the test suite compiles every generated module with
  `gcc -Wall` (`JT_LINT=1`), which catches type mistakes the JIT compiler
  would accept silently.
- **It doesn't tie the project to a backend**: the C could run through
  any C compiler; today it goes through libjtmir.

Scalar variables matter: MIR keeps scalars in registers but not array
elements, so a stack modeled as an array would be several times slower.

### Backend: MIR, through a small extension

`libjtmir` (`native/jtmir.c`, about 500 lines) compiles the C with c2mir,
MIR's C compiler, and generates machine code in memory.

*Why MIR:* it is small, has no dependencies, compiles fast (about 10 ms for
a typical module), and its code is within a small factor of
`gcc -O2`, which is plenty when the alternative is an interpreter. LLVM
would generate faster code, but it compiles much more slowly and is a
massive, fast-moving dependency, which is what stalled tclquadcode.

The project started on [jitc](https://github.com/cyanogilvie/jitc), a
third-party package that wraps a C compiler and MIR. Measured on the same
generated C, the dedicated backend compiles more than twice as fast, uses
half the memory over many recompilations, and generates code that is as
fast or faster. It also leaves the project with one dependency, upstream
MIR at a pinned commit, instead of a package and two forks. jitc was kept
as an optional backend for a while, then removed: libjtmir is the only
backend.

Several details keep compilation fast:

- **Runtime helpers are precompiled.** About 70 helper functions (numeric
  conversions, string and list operations, calls out to Tcl) are compiled
  once by gcc into the extension. Generated code calls them by address.
- **A minimal header.** Parsing `<tcl.h>` costs c2mir 36 ms per module, so
  the generated code includes a generated header with only the declarations
  it uses. A tool checks it against the installed `<tcl.h>`.
- **Symbols through the stubs table.** The Tcl API is resolved through Tcl's
  stubs table, not `dlsym`, so it also works with statically linked Tcl
  builds, and one build of the library works with every Tcl 9.0.x and 9.1.x.
  Generated code calls only functions with a stub slot in all of them.
- **Lazy, per-function optimization.** Machine code for a function is
  generated on its first call. Functions above 8000 MIR instructions are
  optimized at `-O1`, because MIR's optimizer grows faster than linearly
  with function size: an unrolled MD5 took 7 s at `-O2` and takes 1.5 s
  at `-O1`.

## The value model

| Tcl value | in compiled code |
|---|---|
| integer | `int64_t` with overflow checks |
| double | `double` |
| boolean | `int` |
| single character | a code point (`string index` returns one) |
| string, list, dict | `Tcl_Obj*`, with a cached Unicode array for strings that are indexed |
| unknown number | `num`: a tag plus an integer and a double, resolved at run time |

Strings are the subtle part. Tcl 9 can index a string in O(1) once it has a
Unicode representation, so a variable used with `string index` or
`string length` keeps a pointer and a length next to its `Tcl_Obj`.
`string index $s $i` becomes an array access with a bounds check. The cache
is refreshed lazily: after an operation that may change the object's
internal representation, the cache is only marked stale and is rebuilt at
the next use. An earlier eager version converted a byte string back and
forth on every iteration of a `binary scan` loop and made blowfish 5x
*slower* than the interpreter. The lazy version makes it 2.6x faster.

**Reference counting** follows one rule: every variable and owned stack
slot holds exactly one reference or none, and every exit runs through a
single cleanup. Loading a variable onto the stack is a borrow, with no code
emitted. As a result, `lappend toks $x` in a loop modifies the list in place
instead of copying it, just as the interpreter does.

## Interacting with the rest of Tcl

### Two entry points per procedure

Each `tjit::proc` produces a **typed C function**, which other compiled
procedures in the module call directly with native arguments, and a
**Tcl command** that checks and converts arguments and calls the typed
function. Calls from Tcl use the command; calls inside a module use C.

### Calls out, and why a compiled procedure has no frame

A compiled procedure keeps its locals in C variables. Giving it a real Tcl
call frame would cost a frame push and a variable table per call, which
would undo much of the gain on small procedures. Most code never needs the
frame, so frames are created only where they are needed:

- **Commands that take a variable name** (`scan ... v`, `regexp ... m`,
  `upvar 1 $name x` in the callee) get a temporary frame. It is pushed in
  C (`Tcl_PushCallFrame`), filled with the named locals, and read back after
  the call. The values are *moved* into the frame, not copied, so a callee
  that does `lappend` through `upvar` modifies the list in place, as in
  Tcl. A plain call out with this mechanism is cheaper than the same call
  in the interpreter.
- **Constructs whose names are unknown at compile time** (`eval`, `subst`,
  `set $name`, `expr $e`) mirror *all* locals. This is correct but slow,
  and confined to the procedures that use these constructs, which are
  typically glue code.
- **Constructs that need the frame to persist** (`yield`,
  `info frame`, `trace`/`vwait` on locals) are refused
  with a clear message. The `tjit::tcl` hatch covers the rest.

This design favors the fast path: native code pays nothing for features it
doesn't use.

### Variables outside the procedure

Namespace variables, globals, and `upvar` targets stay in Tcl. A local
linked with `variable`, `global`, or `upvar` holds the variable's *name*,
and every access goes through Tcl's variable API. This is slower than a C
local, but it is always coherent with what other code sees, including
traces.

### Modules and invalidation

Procedures are compiled per **module** (by default, per namespace), as one C
unit. Calls inside a module become direct calls, and the C compiler sees
the whole unit.

Correctness under redefinition comes from command traces rather than
per-call guards. Every installed command has a `rename`/`delete` trace.
Redefining a `tjit::proc`, or replacing it with a `proc`, invalidates its
module and the modules compiled against its signature, and they are
recompiled at the next call. A running call finishes with the old code.
There is no check on the fast path.

## Correctness first

The guiding rule is: **a compiled procedure either produces the same result
as Tcl, or it fails loudly.**

- **Differential tests.** Every test case runs both compiled and
  interpreted, and compares results, error messages, and error codes. The
  suites run on both backends.
- **Tcl's messages and error codes.** Number conversions, list errors, and
  variable errors reproduce Tcl's text and `errorCode`, because Tcl code
  matches on them.
- **Refuse rather than diverge.** When the compiler can't be sure, it
  refuses at compile time or calls the real Tcl command. A compile error is
  annoying, but a silently wrong result is much worse. Two bugs of that
  kind found during development (a local that might be unset, and a
  variable written by a callee through `upvar`) were fixed by making the
  behavior exact, not by documenting them.
- **64-bit integers, no bignums.** Supporting bignums would put a check and
  a slow path on every integer operation. Instead, an operation that leaves
  64 bits is an error, never a wrong value. The bit-demand analysis removes
  this error for masked, modular arithmetic, where the low 64 bits are
  provably all that is needed. Those are the bits Tcl computes with
  bignums.
- **Testing on real code.** tcllib's 3611 procedures serve as a corpus:
  each change is checked against all of them, both for coverage (96% now
  compile) and for compiler errors (none).

## Costs and open problems

- **Compile time.** The analyzer is written in Tcl. A typical module
  compiles in tens to hundreds of milliseconds, but a 164-procedure package
  takes about 3.5 s, most of it in analysis. A compile cache keeps the
  result (analysis, C, and the compiled MIR) across runs, keyed by the
  bytecode and checked against what the analysis saw outside the module;
  a cached module loads about 4 times faster. Speeding up the analysis
  itself is still open.
- **Glue code doesn't gain.** Code that mostly calls Tcl commands (regexp,
  string map, lsort) runs at about interpreter speed, sometimes a little
  slower when it passes variables by name in a loop.
- **Missing pieces.** These include integers beyond 64 bits (an overflow
  error instead of Tcl's bignums), `vwait` and
  `trace` on locals, source-level debugging of compiled code (gdb sees no
  line information; `errorInfo` and `perf` profiles do name the Tcl
  commands and procedures), and an MSVC build on Windows (MinGW-w64 works).
  The README lists them as future work.
- **A transparent JIT** that compiles ordinary `proc`s without being asked
  would need hooks in the Tcl core. It is out of scope; tjit deliberately
  works as a package.
