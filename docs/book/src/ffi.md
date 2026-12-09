# Calling C libraries

`tjit::ffi::lib` loads a shared library and `tjit::ffi::func` declares its
functions. No C glue is written: each declaration becomes a Tcl command,
and a `tjit::proc` that calls it makes a direct C call, with its arguments
in native types.

The commands are `lib`, `func`, `struct`, `union`, `callback` and
`pointer` in `::tjit::ffi`; `namespace import ::tjit::ffi::*` brings them
into a namespace under those short names.

```tcl
package require tjit
tjit::ffi::lib sqlite3 {libsqlite3.so.0 libsqlite3.dylib sqlite3.dll}

namespace eval ::sql {
    tjit::ffi::func sqlite3 sqlite3_libversion {} string
    tjit::ffi::func sqlite3 sqlite3_open {filename:string db:pointer.sqlite3:out} int
    tjit::ffi::func sqlite3 sqlite3_close {db:pointer.sqlite3} int
    tjit::ffi::func sqlite3 sqlite3_prepare_v2 \
        {db:pointer.sqlite3 sql:string n:int stmt:pointer.stmt:out tail:pointer:out} int
    tjit::ffi::func sqlite3 sqlite3_step {stmt:pointer.stmt} int
    tjit::ffi::func sqlite3 sqlite3_column_int64 {stmt:pointer.stmt i:int} int64
    tjit::ffi::func sqlite3 sqlite3_finalize {stmt:pointer.stmt} int

    tjit::proc sum {db sql} int {
        sqlite3_prepare_v2 $db $sql -1 st tail
        set s 0
        while {[sqlite3_step $st] == 100} { incr s [sqlite3_column_int64 $st 0] }
        sqlite3_finalize $st
        return $s
    }
}

sql::sqlite3_libversion              ;# 3.50.2
sql::sqlite3_open :memory: db        ;# 0, and db is 0x55dad76ddca8^sqlite3
sql::sum $db "SELECT 1 UNION SELECT 41"   ;# 42
```

`tjit::report ::sql::sum` shows no calls out to Tcl: `sum` calls SQLite
directly.

## Libraries

```
tjit::ffi::lib name paths
```

Loads the first of `paths` that loads (a file name searched as the system
loader does, or a full path) and names it `name` for `tjit::ffi::func`. List
the names of every platform you support: `libz.so.1 libz.dylib zlib1.dll`.

## Functions

```
tjit::ffi::func lib cname params ?result?
tjit::ffi::func lib {cname tclname} params ?result?
```

Declares the C function `cname` of `lib`, as the command `tclname`
(default `cname`) in the current namespace. `params` lists
`name:type` or `name:type:annotation...`; `result` defaults to `void`. A
last parameter `...` makes the function variadic.

| type | C type | Tcl value |
|---|---|---|
| `int`, `uint`, `long`, `ulong` | `int`, `unsigned int`, `long`, `unsigned long` | integer |
| `int8` … `uint64`, `size_t`, `intptr` | the fixed-width types, `size_t`, `ptrdiff_t` | integer |
| `float`, `double` | `float`, `double` | number |
| `string` | `const char *` (UTF-8) | string; a result is copied |
| `bytes` | `const unsigned char *` | byte array (`binary`, `encoding convertto`) |
| `bytes[LEN]` | `unsigned char *` | an output byte buffer of `LEN` bytes |
| `T[]`, `T[LEN]` | `T *` | a list of numbers, strings, pointers, or (`struct.NAME[]`) dicts |
| `pointer`, `pointer.TAG` | `void *` | `0xADDR^TAG`, or `NULL` |
| `struct.NAME`, `union.NAME` | `struct NAME *` (by value: `:byval`, and as a result) | a dict of the fields |
| `callback.NAME` | a function pointer | a command prefix, or `NULL` |
| `void` | `void` | result only: the command returns "" |

`LEN` is a number or the name of another integer parameter.

Integers are checked against the C type: `abs 4294967296` with `x:int`
raises `integer value 4294967296 out of range for C type int`. Unsigned
types refuse negative values.

### Annotations

| annotation | meaning |
|---|---|
| `out` | the caller passes a variable name; the variable gets the value the function stores |
| `inout` | the same, and the variable's value goes in |
| `dispose` | (pointer) the pointer is unregistered after the call, as by a `close` or `free` |
| `nullok` | (pointer.TAG) `NULL` is accepted |
| `byval` | (struct.NAME) the struct is passed by value |
| `retlen` | (`bytes[LEN]:out`) the buffer comes back cut to the function's integer result, as `recv` and `read` report what they wrote (negative: empty) |
| `into` | (`bytes[LEN]`, `T[LEN]` of numbers) the caller passes the name of a variable holding a [typed vector](vectors.md); the function writes into its memory (see [Offsets](#offsets-and-writing-into-vectors)) |

Numbers, pointers, arrays, buffers and structs can be outputs. In a
`tjit::proc` the variable name must be a literal local variable.

```tcl
tjit::ffi::lib m {libm.so.6 libSystem.B.dylib msvcrt.dll}
tjit::ffi::func m frexp {x:double exp:int:out} double
frexp 8.0 e                  ;# 0.5, and e is 4
```

### Pointers

A pointer carries a tag: `sqlite3_open` makes `0x...^sqlite3`, and a
parameter `pointer.sqlite3` refuses a `pointer.stmt`. Pointers with a tag
that C functions return are **registered**, and a `pointer.TAG` parameter
takes only a registered pointer of that tag: a pointer that was closed
(`:dispose`) or made up raises an error instead of crashing.

```tcl
tjit::ffi::func sqlite3 sqlite3_close {db:pointer.sqlite3:dispose} int
sqlite3_close $db
sqlite3_errmsg $db           ;# error: pointer "0x...^sqlite3" is not registered
```

A plain `pointer` parameter takes any pointer, and `NULL`, unchecked.
`tjit::ffi::pointer register|unregister|registered PTR ?TAG?` handles pointers
made elsewhere. A function pointer argument (`sqlite3_bind_text`'s
destructor) can be declared `intptr` to pass `-1` (`SQLITE_TRANSIENT`).

### Arrays and buffers

An input array comes from a list; with a length (`double[3]`) a longer
list is an error. An output array `T[LEN]:out` is allocated with `LEN`
elements and comes back as a list. An output buffer `bytes[LEN]:out` comes
back as a byte array: the function writes into the byte array object that
the variable then gets, with no copy. If `LEN` names an `inout` parameter,
its value after the call gives the length, as zlib reports how much it
wrote (with `retlen`, the function's result does). When the result would
leave most of a large buffer unused (more than half, and over 4 KB), the
bytes are copied to an object of their size instead, so a small result
does not hold a large allocation. An input `bytes` parameter passes the
byte array's own bytes, also without a copy. A typed vector
([`tjit::data::vec`](vectors.md)) of the element type passes its own memory
to `T[]`, and any vector to `bytes`.

```tcl
tjit::ffi::lib z {libz.so.1 libz.dylib zlib1.dll}
tjit::ffi::func z compressBound {n:ulong} ulong
tjit::ffi::func z compress {dst:bytes[dlen]:out dlen:ulong:inout src:bytes slen:ulong} int
set len [compressBound [string length $data]]
compress packed len $data [string length $data]     ;# packed: len bytes
```

### Structs and unions

```
tjit::ffi::struct NAME fields
tjit::ffi::union NAME fields
```

Declares a C struct (or union): fields `name:type` of numbers, `string`,
pointers, nested `struct.OTHER` or `union.OTHER`, and fixed arrays `T[N]`
(`char[N]`: a string; `struct.OTHER[N]`: a list of dicts). The layout follows
the C rules of the platform, and the generated code checks it against the C
compiler's. A struct is a dict of its fields; a parameter `struct.NAME`
passes a pointer to a copy (`:out` and `:inout` bring it back), and a result
`struct.NAME` is returned by value.

```tcl
tjit::ffi::struct div_t {quot:int rem:int}
tjit::ffi::func c div {a:int b:int} struct.div_t
div 17 5                     ;# quot 3 rem 2
```

A parameter `struct.NAME:byval` passes the struct itself, by value, as
msvcrt's `double _cabs(struct _complex z)` takes it (libm's `cabs` takes a
`double complex`, passed the same way):

```tcl
tjit::ffi::struct complex {x:double y:double}
tjit::ffi::func m cabs {z:struct.complex:byval} double     ;# {_cabs cabs} on Windows
cabs {x 3 y 4}               ;# 5.0
```

An array of structs is a list of dicts: `pts:struct.point[]`, or
`pts:struct.point[n]:out` for one the function fills.

A field `struct.OTHER` holds the other struct itself (by value, as in C),
and is a dict inside the dict; `OTHER` must be declared first. A pointer to
a struct is a field `pointer.OTHER`, read with `OTHER get`:

```tcl
tjit::ffi::struct pt  {x:int32 y:int32}
tjit::ffi::struct box {tl:struct.pt br:struct.pt next:pointer.box}
box new {tl {x 1 y 2} br {x 3 y 4}}
```

**Memory of a struct argument.** For each call, a `struct.NAME` parameter
is built in C memory from the dict, given to the function and freed after
the call (in a `tjit::proc` too); a `string` field points to the dict's own
string, with no copy, valid during the call only. An `:out` parameter or a
struct result becomes a new dict. A function that keeps a struct, or one of
its `string` pointers, after it returns needs memory from `NAME new`.

**String fields.** A `string` field is a `const char *`. Reading it copies
the C string into a Tcl string. In memory from `NAME new`, `NAME new` and
`NAME set` give the field its own copy of the string, freed by `NAME free`
or by the next `set` of the field (a copy is not freed if the C side has
put another pointer in the field). A `set` into struct memory that C owns
also copies the string; only a later `set` of the field frees that copy. For text kept inside the struct, use `char[N]`.

**Bit fields** are fields `name:type:BITS` of an integer type:

```tcl
tjit::ffi::struct flags {kind:uint:3 level:int:5 on:uint8:1 _:int:0 extra:uint16}
```

A width of 0 starts a new storage unit (its name is not a field). They are
laid out as the platform's C compiler does: by the System V rules on Linux
and macOS (gcc, clang), by MSVC's on Windows (MinGW's gcc follows them too).
Values out of the field's range are an error.

A **union** has all its fields at offset 0. `get` returns every field, read
from the same bytes; `set` and a dict argument write the fields given. A
union cannot hold a `string` (any other member could be read as one), and
its pointers are not registered.

The command `NAME` handles structs in C memory: `NAME new ?dict?` (a
registered `pointer.NAME`), `NAME get ptr`, `NAME set ptr dict`,
`NAME free ptr`, `NAME size`, `NAME fields`.

### Callbacks

```
tjit::ffi::callback NAME params ?result? ?default?
```

Declares a callback type. A parameter `callback.NAME` takes a command
prefix: tjit compiles a C function with the callback's signature that calls
the command with the C arguments (an array parameter `T[n]` becomes a
list) and converts its result. One is compiled per callback type and
command, the first time it is passed.

```tcl
tjit::ffi::callback row {arg:pointer n:int vals:string[n] cols:string[n]} int
tjit::ffi::func sqlite3 sqlite3_exec \
    {db:pointer.sqlite3 sql:string cb:callback.row arg:pointer err:pointer} int
proc collect {arg n vals cols} { lappend ::rows $vals; return 0 }
sqlite3_exec $db "SELECT a, b FROM t" collect NULL NULL
```

The command runs at global level. If it raises an error, the C function
gets `default` (0, or NULL) from the callback, and the error is raised by
the call to the C function when it returns.

When the command is a `tjit::proc`, the callback calls its compiled code
**directly**: no command lookup, no Tcl call, and its typed parameters
(`int`, `double`) take the C numbers as they are. The procedure is called
this way when it takes the callback's arguments as Tcl would pass them (an
`int` parameter for an integer, `int` or `double` for a floating value;
untyped parameters take any), and does not use `upvar`/`uplevel` into its
caller, `tailcall` or `args`; otherwise, and for a command prefix with
arguments, the call goes through Tcl. If the procedure is redefined or
renamed, the callback sees it.

```tcl
tjit::ffi::callback binop {a:int64 b:int64} int64
tjit::ffi::func mylib fold {f:callback.binop n:int} int64
tjit::proc add {a:int b:int} int { expr {$a + $b} }
fold add 1000000             ;# 1,000,000 calls to add: 16 ms (a Tcl proc: 330 ms)
```

### Variadic functions

The extra arguments are pairs `type value`, of numbers, strings and
pointers (passed with C's default promotions):

```tcl
tjit::ffi::func c snprintf {buf:bytes[n]:out n:size_t fmt:string ...} int
set k [snprintf b 64 "%s=%d" string x int 7]     ;# b: "x=7" and zeros
```

In a `tjit::proc` the types must be literal words; from Tcl, a command is
compiled per combination of types.

### Offsets and writing into vectors

A parameter `name:offset.P` is not passed to C: it is an integer added to
the address of parameter `P`, in bytes for `bytes` and in elements for
`T[]`. `P` is a `bytes` input, an input array of numbers, or an `into`
parameter. The offset, plus `P`'s length when it has one, is checked
against the size of the value: past the end is an error (`TJIT VEC RANGE`)
instead of a read or write out of bounds. An input `bytes[LEN]` is a
`bytes` input that must hold at least `LEN` bytes.

With `into`, the C function writes into the vector of a variable rather
than a new value. The vector is changed in place when the variable holds
the only reference to it; when another variable shares it, the variable
gets a changed copy, as with `vec set`. For `bytes[LEN]:into` the vector
can be of any element type (the offset and `LEN` are in bytes); for
`T[LEN]:into` it must be a vector of `T`.

```tcl
namespace import ::tjit::data::vec
tjit::ffi::func c memcpy {dst:int32[2]:into doff:offset.dst src:int32[] soff:offset.src n:size_t} pointer
set d [vec new int32 4]
memcpy d 1 [vec from int32 {7 8 9}] 1 8    ;# d is {0 8 9 0}
```

In a `tjit::proc` the variable must be a literal local name, as for `out`.
A vector kept in a global or an array element is shared with the local
that holds it during the call, so the first write copies it. Move it into
the local for the duration (`set b $::buf; set ::buf {}`, then put it
back) to keep it from being copied.

### Sockets and file descriptors

For sockets, [`::tjit::net`](net.md) does this without declarations:
`recv`, `send`, `sendall` and `sendfile` on a channel, with POSIX errors,
offsets and range checks. The declarations below are for other functions,
or for control over every detail.

`tjit::net::fd channel ?read|write?` gives the operating system handle of a
Tcl channel (a file descriptor; a `SOCKET` or `HANDLE` on Windows), so
that C functions can work on a socket or file that Tcl opened. Tcl's
buffered output is flushed first. Input that Tcl has already read ahead
(by `gets`/`read` on the channel) would be skipped by the C function, so it
is an error (`TJIT NET BUFFERED`): read it through Tcl first, or don't mix
the two on one channel.

With `send` and `recv` the data goes between the socket and Tcl byte
arrays with no copy in user space; `sendfile` (Linux) sends a file to a
socket without the data passing through the process at all:

```tcl
tjit::ffi::lib c {libc.so.6}
tjit::ffi::func c send {fd:int buf:bytes n:size_t flags:int} int64
tjit::ffi::func c recv {fd:int buf:bytes[n]:out:retlen n:size_t flags:int} int64
tjit::ffi::func c sendfile {out:int in:int off:pointer n:size_t} int64

fconfigure $sock -translation binary
set fd [tjit::net::fd $sock]
send $fd $data [string length $data] 0
set k [recv $fd buf 65536 0]       ;# buf: the k bytes received
sendfile $fd [tjit::net::fd $file] NULL $size
```

Receiving 655 MB in 32 KB blocks over a local socket from a `tjit::proc`:
0.36 s with `send`/`recv` (1.8 GB/s), 1.65 s with `puts`/`read` on the Tcl
channels.

To reuse one buffer instead of getting a new byte array for every call,
send from and receive into a typed vector, at an offset:

```tcl
namespace import ::tjit::data::vec
tjit::ffi::func c send {fd:int buf:bytes[n] off:offset.buf n:size_t flags:int} int64
tjit::ffi::func c recv {fd:int buf:bytes[n]:into off:offset.buf n:size_t flags:int} int64

tjit::proc readRequest {fd} {
    set buf [vec new byte 65536]
    set used 0
    while {$used < 65536} {
        set k [recv $fd buf $used [expr {65536 - $used}] 0]
        if {$k <= 0} break
        incr used $k
        # ... stop at the end of the request
    }
    list $buf $used
}
send $fd $buf 0 $used 0
```

`recv` writes the bytes into `buf` from offset `used` on, without a copy,
and returns how many it wrote; `vec get $buf $i` reads them as numbers.

## Speed

`bench/sqlite.tcl` inserts 200,000 rows into an in-memory database with a
prepared statement, then reads them back, against Tcl's own `sqlite3`
package (a C extension):

| | tjit + `tjit::ffi::func` | sqlite3 package | speedup |
|---|---:|---:|---:|
| insert | 207 ms | 505 ms | **2.4x** |
| select and sum | 67 ms | 259 ms | **3.9x** |

The time left is SQLite's own: the loop around it is native code, the
values go to SQLite without being converted to Tcl objects, and a pointer
argument already checked is not looked up again.

`bench/sqlfunc.tcl` defines a SQL function, `f(a) = 2a+1`, called by SQLite
for each of 200,000 rows (`SELECT sum(f(a)) FROM t`):

| `f` | time |
|---|---:|
| a `tjit::proc`, called directly by the callback | 87 ms |
| a Tcl proc, through the callback | 227 ms (2.6x) |
| `db function` of the sqlite3 package | 211 ms (2.4x) |

The query alone takes 17 ms; most of the rest is the three Tcl objects
of each call (`ctx`, the `argv` list and its pointer). With numbers only,
as `fold` above, a direct callback costs about 16 ns.

## Limits

- Callbacks cannot take structs or return them, and their parameters
  cannot be outputs.
- A struct by value can be a parameter (`:byval`) or a result, not a
  field of a variadic call.
- Bit fields: little-endian targets only (x86-64, arm64).
- A `string` result is copied; who frees the C string is up to the
  library's rules (most return strings they own).
- Needs libjtmir (built with `make`).
