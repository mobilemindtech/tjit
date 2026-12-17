# Sockets

`::tjit::net` reads and writes sockets that Tcl opened, with no C
declarations: the data goes between the socket and a
[typed vector](vectors.md) (or a byte array) with no copy, and no Tcl
channel buffering in between.

```tcl
package require tjit
namespace import ::tjit::data::vec ::tjit::net::*

set buf [vec new byte 65536]
set k [recv $sock buf 0 65536]          ;# up to 64 KB into buf[0..]
sendall $sock $buf 0 $k                 ;# echo them back
sendfile $sock index.html 0 [file size index.html]
```

`::tjit::net` comes with the `mir` backend's library (libjtmir), on Linux,
macOS and the BSDs (not yet on Windows).

## Commands

```
recv CHAN VARNAME OFFSET LENGTH ?-peek? ?-dontwait? ?-grow?
send CHAN DATA OFFSET LENGTH ?-dontwait?
sendall CHAN DATA ?OFFSET? ?LENGTH?
sendfile CHAN FILE OFFSET LENGTH
sendtimeout CHAN ?MS?
```

- **`recv`** receives up to `LENGTH` bytes into the byte vector (`uint8`)
  held by the variable `VARNAME`, from byte `OFFSET` on. It returns how many
  it received: `0` when the other end has closed the connection, `-1` when
  the socket is non-blocking and nothing has arrived. `-peek` leaves the
  bytes in the socket (`MSG_PEEK`), `-dontwait` does not block on this call
  (`MSG_DONTWAIT`).
- **`send`** sends `LENGTH` bytes of `DATA` from byte `OFFSET` on, and
  returns how many were sent: possibly fewer, or `-1` with `-dontwait` when
  the socket cannot take any. `DATA` is a vector (of any element type, as
  bytes) or a byte array.
- **`sendall`** sends all of them, waiting when the socket is
  non-blocking and its buffer is full. `OFFSET` defaults to 0 and `LENGTH`
  to the rest of `DATA`.
- **`sendfile`** sends `LENGTH` bytes of a file from `OFFSET` on, without
  the data passing through the process where the system allows it
  (`sendfile` on Linux, macOS, FreeBSD; else read and send). `FILE` is a
  channel open for reading or a file name. The file's position does not
  change. It returns the bytes sent: fewer than `LENGTH` when the file ends
  first.
- **`sendtimeout`** sets how long `sendall` and `sendfile` wait for the
  socket to take more data, in milliseconds (`0`, the default: no limit),
  and returns it. Past it they fail with `POSIX ETIMEDOUT`: a client that
  stops reading does not hold the thread for ever. The value is the
  socket's own (`SO_SNDTIMEO`). An event-driven server should not wait at
  all: send with `-dontwait` and keep the rest for the writable event
  (the [server of tfast](https://github.com/mobilemindtech/tfast/blob/master/http/server.tcl)
  does).

`CHAN` is a Tcl channel (a socket from `socket`, or any channel with a file
descriptor) or a file descriptor as an integer. Use these commands instead
of `gets`/`read`/`puts` on the channel, not mixed with them: data Tcl has
already read into its buffer would be skipped, so `recv` on such a channel
is an error (`TJIT NET BUFFERED`). Output Tcl has buffered is flushed
before `send`. `fconfigure $sock -translation binary` is not needed, as
Tcl's translation is not involved, but non-blocking mode
(`-blocking 0`) applies.

Errors are reported as Tcl reports them, with the POSIX error code:
`error writing "sock5": broken pipe`, error code `POSIX EPIPE {broken pipe}`.
A call interrupted by a signal is retried. Writing to a closed connection
does not raise `SIGPIPE`.

## The buffer's size is a limit

`OFFSET + LENGTH` beyond the vector's length is an error
(`TJIT VEC RANGE`), as is an offset or length outside the data of `send`.
A server can make its buffer the limit of what it accepts:

```tcl
tjit::proc readHead {sock} {
    set buf [vec new byte 8192]
    set used 0
    while {$used < 8192} {
        set k [recv $sock buf $used [expr {8192 - $used}]]
        if {$k <= 0} { return -code error "connection closed" }
        incr used $k
        # ... return when the header is complete (\r\n\r\n)
    }
    return -code error "request header too large"    ;# 431
}
```

With **`-grow`** the vector grows to `OFFSET + LENGTH` instead, doubling
its capacity as `vec push` does, and its length becomes the end of the
bytes received. A variable that does not exist or is empty gets a new
`uint8` vector. This suits a client that does not know the size in
advance; the limit is still the caller's, since it grows only as far as
`LENGTH` asks:

```tcl
set body ""
while {[recv $sock body [vec len $body] 65536 -grow] > 0} {}
```

## In place

`recv` writes into the vector the variable holds, without a copy, when the
variable holds the only reference to it. When the vector is shared (another
variable, a list, an array element), the variable gets a copy first, as
with `vec set`: the other holders do not see the bytes. To keep a buffer
in a global or an array between calls without copying it at each one, move
it into a local for the duration:

```tcl
set buf $::conn($sock)
set ::conn($sock) {}         ;# the local is now its only holder
recv $sock buf $off $len
set ::conn($sock) $buf
```

## In compiled code

In a `tjit::proc`, the four commands are direct C calls, with the offset
and length as C integers: they do not appear among the procedure's calls
out in `tjit::report`. `recv` works on the variable itself (a local, or a
`global`/`variable`/`upvar` variable named literally), with no Tcl frame.
The options must be literal words; with a computed option, or a wrong
number of arguments, the command is called and reports the error.

The system call dominates: a `send` and a `recv` of one byte over a local
socket take ~17 µs, compiled or not (a loop of them is ~6% faster
compiled). What compiling saves is the work around the calls.
