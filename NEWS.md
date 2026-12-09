# tjit release notes

## Unreleased

- **FFI commands in `::tjit::ffi`**: `tjit::clib`, `cfunc`, `cstruct`,
  `cunion`, `ccallback` and `pointer` are now `tjit::ffi::lib`, `func`,
  `struct`, `union`, `callback` and `pointer` (exported, for
  `namespace import ::tjit::ffi::*`); `tjit::chanfd` is `tjit::net::fd`,
  and its errors are `TJIT NET ...`.
- **Only the `mir` backend**: the optional `jitc` backend is gone, with
  `tjit::configure -backend` and `JT_BACKEND`. libjtmir (built with `make`)
  is the backend; without it `tjit::proc` defines plain procs, as before.
  The installed package no longer includes `rt_impl.c`. Compile cache
  entries from earlier versions are not reused (new key).
- **`::tjit::net`**: `recv`, `send`, `sendall` and `sendfile` on sockets
  Tcl opened, with no C declarations. `recv CHAN VAR OFFSET LENGTH` writes
  into the byte vector of a variable in place; `OFFSET + LENGTH` beyond it
  is an error, so the buffer is the limit of what a server accepts, or,
  with `-grow`, makes it longer. Errors are POSIX errors (`EPIPE`, no
  `SIGPIPE`), `-1` means a non-blocking socket would block, flags are
  options (`-peek`, `-dontwait`). `sendfile` takes a channel or a file
  name. In a `tjit::proc`, `recv` is a direct C call on the variable.
  Linux, macOS and the BSDs.
- **FFI into typed vectors, at an offset**: a parameter `name:offset.P`
  (not passed to C) offsets parameter P's address, and a new annotation
  `into` (`bytes[LEN]:into`, `T[LEN]:into`) makes the C function write into
  the vector held by a variable, in place when the variable holds the only
  reference. With `send {fd:int buf:bytes[n] off:offset.buf n:size_t
  flags:int}` and `recv {fd:int buf:bytes[n]:into off:offset.buf n:size_t
  flags:int}` a server sends from and receives into a preallocated buffer
  with no copy. `off + LEN` is checked against the value's size
  (`TJIT VEC RANGE`); an input `bytes[LEN]` is checked to hold `LEN` bytes.
- **`binary scan`** runs in C: no Tcl frame, and with a format known at
  compile time (a literal, or built from literals and locals such as
  `"@${pos}cu"`) the fields go from the bytes straight into typed locals.
  A scan loop runs ~90x faster than interpreted (it was 2x slower). This
  makes binary parsers (class files, archives) practical.
- **Variables passed by name between `tjit::proc`s**: a procedure that
  does `upvar 1 $name v`, called from another `tjit::proc` of the same
  module, now compiles (it was refused) and gets the variable by reference,
  with a direct C call: 6x the interpreter on a call-heavy loop.
- **Local arrays** never passed by name are a hash table of the call (same
  hash and iteration order as Tcl's arrays), with the `array` subcommands
  size, exists, names, get, set, unset in C: up to 3x the interpreter.
- **Dicts**: `dict unset`, `dict merge`, `dict filter` (by key, value or
  script), `dict update` and `dict with` compile, and `dict set/unset/incr/
  lappend/append/update/with` work on linked variables (`upvar`, `global`,
  `variable`), changed in place as Tcl does. `break`/`continue` in the body
  of `dict update`/`dict with` inside a loop work.
- `incr` on a generic local changes the value in place when unshared.
- Fix (FFI): `NAME new` and `NAME set` of a `tjit::ffi::struct` stored a
  `string` field as a pointer into the Tcl value, which dangled once the
  value was freed. The field now gets its own copy, freed by `NAME free`.
- Fix: a call with every local mirrored (computed variable names) that
  ended with an error lost the changes it had made to the variables.
- tcllib coverage: 3534 of 3611 procedures compile (was 3525).
- **`tjit::jit`** compiles procs that already exist, such as a library's,
  without touching their source: `tjit::jit ::sha2`, `tjit::jit -package
  md5`, `tjit::jit ::ns::parse*`. Refused procs stay interpreted; the
  result lists what compiled and why the rest didn't.
- FFI: an output buffer `bytes[LEN]:out` is the byte array the variable
  gets, written by the C function in place (no copy, no zeroing when a
  length cuts it). New annotation `retlen`: the buffer is cut to the
  function's result, as `recv`/`read` return. New `tjit::net::fd`: the file
  descriptor of a Tcl channel, for `send`/`recv`/`sendfile`/`splice` on
  sockets and files Tcl opened. Socket I/O through `send`/`recv` runs 4.6x
  faster than through Tcl channels.

- **Typed vectors**, `::tjit::data::vec`: a C array of numbers of one
  element type (`int8`..`int64`, `uint8`..`uint32`, `float`, `double`) as a
  Tcl value, with no object per element (1M `int32` take 4 MB). `get`,
  `len`, `set` and `push` compile inline (5x faster than building a list
  with `lappend`); the value is an abstract list, so `llength`, `lindex`,
  `foreach`, `lrange`, `lsort` read the C array; copy on write as any Tcl
  value. `tjit::ffi::func` passes a vector to `T[]` and `bytes` parameters
  without a copy.

## 0.2 — renamed to tjit

The package was `jitc::tcl` (repository `jitctcl`) in 0.1. Only the names
changed:

| 0.1 | 0.2 |
|---|---|
| `package require jitc::tcl` | `package require tjit` |
| `jit::proc`, `jit::compile`, `jit::report`, `jit::dump`, `jit::configure`, `jit::cache`, `jit::memtime`, `jit::tcl` | `tjit::proc`, `tjit::compile`, ... |
| errorCodes `{JITC TCL ...}` | `{TJIT ...}` |
| installed directory `jitc-tcl0.1` | `tjit0.2` |
| cache directory `~/.cache/jitc-tcl` | `~/.cache/tjit` |
| https://github.com/mobilemindtech/jitctcl | https://github.com/mobilemindtech/tjit |

The `jitc` backend (the third-party package) keeps its name.

New: **calling C libraries** without glue code. `tjit::ffi::lib` loads a shared
library; `tjit::ffi::func` declares a C function with typed parameters (integers
range-checked, doubles, strings, byte arrays, tagged pointers, outputs) as a
command, and `tjit::proc`s call it directly in C. SQLite from compiled code
runs 2.4x (insert) and 3.9x (select) faster than through Tcl's own sqlite3
package (`bench/sqlite.tcl`). Also: `inout` parameters, arrays and output
buffers (`T[LEN]`, `bytes[LEN]`), structs (`tjit::ffi::struct`, layout checked
against the C compiler), callbacks (`tjit::ffi::callback`: a C trampoline
compiled per command), variadic functions, and a registry of tagged
pointers (`:dispose`, `:nullok`, `tjit::ffi::pointer`). Structs can have bit
fields (`name:uint:3`, laid out as the platform's C compiler does), arrays
of structs (`struct.NAME[N]`), and be passed by value (`:byval`);
`tjit::ffi::union` declares unions. A callback whose command is a `tjit::proc`
calls its compiled code directly: a SQL function for SQLite runs 2.4x
faster than with the sqlite3 package's `db function` (`bench/sqlfunc.tcl`).

## 0.1 — first release (as jitc::tcl)

tjit compiles a typed subset of Tcl 9 procedures to native code through
C and [MIR](https://github.com/vnmakarov/mir). `tjit::proc` is a drop-in
`proc`; type annotations on parameters (`n:int`, `s:string`, ...) are
optional.

- **Coverage**: 3525 of tcllib 2.0's 3611 procedures (97.6%) compile
  without any annotation and behave as interpreted; the rest are refused
  with a message naming the construct.
- **Speed**: numeric kernels 21–150x faster than the interpreter;
  unmodified tcllib packages up to 5x (sha256), 3.9x (aes), 2.6x (blowfish);
  a tail-recursive loop 400x.
- **Language**: arithmetic with Tcl's semantics (64-bit, with an overflow
  error), strings and Unicode indexing, lists, dicts (`dict for`/`map`/`set`/
  `incr`/`lappend`/`append`), arrays, `foreach`/`lmap`, `switch` (also with
  escaped patterns), `catch`/`try`/`throw`, `return -code/-level`,
  `tailcall`, `regexp`/`regsub`, `upvar`/`global`/`variable`, `uplevel`,
  `eval`/`subst`, `{*}`; any other command is called through Tcl.
- **Calls**: direct C calls inside a module, inlining, and specialized
  variants of untyped procedures for typed callers.
- **Tools**: `tjit::report`, `tjit::dump`, a compile cache on disk,
  `tjit::memtime` (time and allocations), `errorInfo` as Tcl writes it, and
  a perf map for Linux `perf` (`-perfmap`).
- **Platforms**: Linux (x86_64, aarch64), macOS (arm64, x86_64), Windows
  (x86_64, MinGW-w64); Tcl 9.0 and 9.1, one binary for any of them.

Packages below: unpack into a directory on `auto_path`. Documentation:
https://mobilemindtech.github.io/tjit/
