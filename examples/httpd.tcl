# httpd.tcl -- a multi-threaded, event-driven HTTP/1.1 server on tjit: a
# skeleton to start from.
#
#   tclsh9.0 examples/httpd.tcl ?port? ?threads?
#
# Each worker thread listens on the port itself (SO_REUSEPORT: the kernel
# spreads the connections over them; Linux and the BSDs) and runs its own
# event loop: nothing passes between threads.  Per connection a worker keeps
# a receive buffer (a byte vec) and the positions of the parsed request (an
# int32 vec) in an array, reused by every request of the connection
# (keep-alive): nothing is allocated per request but the handler's own
# values.  On each readable event the vecs are moved out of the array into
# locals, so that recv writes into the buffer in place and the parse reads
# it at native speed, and moved back afterwards.
#
# Nothing blocks: an answer the socket does not take at once waits for the
# writable event, and the connection is not read meanwhile.  Bodies come
# with Content-Length or chunked (Transfer-Encoding); a client that sends
# "Expect: 100-continue" gets the 100 before it sends the body.  A head
# larger than the buffer gets 431, a body that does not fit 413, a malformed
# request 400, another transfer coding 501.  Requests sent back to back
# (pipelining) are answered in order.
#
# Timeouts, checked every second: a connection idle between requests is
# closed after IDLEMS; a request must arrive whole (head and body) within
# REQMS of its first byte, else 408 (slow clients: slowloris); an answer
# the client does not read for SENDMS closes the connection.
#
# Write your application in ::httpd::handle.

package require Thread

set port [expr {$argc > 0 ? [lindex $argv 0] : 8080}]
set nthreads [expr {$argc > 1 ? [lindex $argv 1] : 4}]
set lib [file normalize [file join [file dirname [info script]] .. lib]]

set worker {
    set auto_path [linsert $auto_path 0 @LIB@]
    package require tjit

    namespace eval ::httpd {
        namespace import ::tjit::data::vec ::tjit::net::*

        variable BUFSZ 16384    ;# the largest request (head and body)
        variable MAXHDR 64      ;# the most header lines
        variable IDLEMS 15000   ;# keep-alive: idle between requests
        variable REQMS 10000    ;# a whole request, from its first byte
        variable SENDMS 10000   ;# an answer the client does not read
        # per connection, by socket: the receive buffer (a byte vec) and the
        # bytes in it, read on every event (arrays of their own: no key to
        # build)
        variable inbuf
        variable inused
        # and the rest, by "$sock,KEY":
        #   cont     100 Continue sent            out      an answer not sent yet
        #   outoff   how much of it was sent      closing  close once it is sent
        variable conn
        # per connection: when it times out (in ms, against now)
        variable dl
        # the time, as clock milliseconds, updated every second by sweep:
        # deadlines need no clock call per request
        variable now [clock milliseconds]

        # offs: where the parse found each part of the request in buf
        #   0       end of the head (just after \r\n\r\n)
        #   1 2     method          [start, end)
        #   3 4     target
        #   5 6     version
        #   7       number of header lines, n
        #   8+4i    header i: name start, name end, value start, value end

        # ---- the application: method, target, body (bytes) -> {status
        # headers body ?binary?}: the body is text, sent as UTF-8, or with
        # binary, bytes sent as they are.  [header NAME] gives a header of
        # the request, [headers] all of them (a dict).  A tjit::proc here is
        # called directly; a plain proc works too
        tjit::proc handle {method target body} {
            set text "hello\n$method $target\n"
            set ua [header user-agent]
            if {$ua ne ""} { append text "user-agent: $ua\n" }
            if {[string length $body]} { append text "body: [string length $body] bytes\n" }
            list 200 {content-type text/plain} $text
        }

        # ---- connections

        # a new connection
        proc adopt {sock addr port} {
            variable conn; variable inbuf; variable inused; variable dl; variable now; variable BUFSZ; variable IDLEMS
            chan configure $sock -blocking 0 -translation binary -buffering none
            set inbuf($sock) [vec new byte $BUFSZ]
            set inused($sock) 0
            array set conn [list $sock,cont 0 $sock,out {} $sock,outoff 0 $sock,closing 0]
            set dl($sock) [expr {$now + $IDLEMS}]
            chan event $sock readable [list ::httpd::readable $sock]
        }

        proc drop {sock} {
            variable conn; variable inbuf; variable inused; variable dl
            array unset conn $sock,*
            unset -nocomplain inbuf($sock) inused($sock) dl($sock)
            catch {close $sock}
        }

        # every second: close the connections past their time
        proc sweep {} {
            variable conn; variable inused; variable dl; variable now
            set now [clock milliseconds]
            foreach {sock t} [array get dl] {
                if {$now < $t} continue
                # a request coming too slowly: 408, if the socket takes it
                if {$conn($sock,out) eq "" && $inused($sock) > 0} {
                    set a [Answer 408 {content-type text/plain} "[Reason 408]\n" 0]
                    catch {send $sock $a 0 [string length $a] -dontwait}
                }
                drop $sock
            }
            after 1000 ::httpd::sweep
        }

        # data on a connection: receive, answer every complete request
        tjit::proc readable {sock} {
            variable conn; variable inbuf; variable inused; variable dl; variable now
            variable BUFSZ; variable MAXHDR; variable IDLEMS; variable REQMS
            # the buffer into a local, the array's reference let go: recv
            # writes into it in place
            set buf $inbuf($sock); set inbuf($sock) {}
            set used $inused($sock)
            # the parse of this call (~1 KB, cheaper to make than to keep)
            set offs [vec new int32 [expr {8 + 4 * $MAXHDR}]]
            set was $used
            if {$used < $BUFSZ} {
                if {[catch {recv $sock buf $used [expr {$BUFSZ - $used}] -dontwait} k] || $k == 0} {
                    drop $sock                    ;# reset, or closed by the client
                    return
                }
                if {$k > 0} { incr used $k }
            }
            # r: 1 go on, 0 close now, 2 an answer waits for the socket
            set r 1
            while {$used > 0} {
                set st [parse $buf $used offs]
                if {$st == 0} {
                    # the head is not complete: wait for more, unless full
                    if {$used == $BUFSZ} { set r [reply $sock 431] }
                    break
                }
                if {$st < 0} { set r [reply $sock [expr {$st == -2 ? 431 : 400}]]; break }
                set hend [vec get $offs 0]
                # the body: Content-Length, or chunked (f -2)
                set f [framing $buf $offs]
                if {$f == -1 || $f == -3} { set r [reply $sock [expr {$f == -1 ? 400 : 501}]]; break }
                if {$f == -2} {
                    set end [chunkEnd $buf $hend $used]
                    if {$end == -1} { set r [reply $sock 400]; break }
                    if {$end == -2 || ($end == 0 && $used == $BUFSZ)} { set r [reply $sock 413]; break }
                } else {
                    set end [expr {$hend + $f}]
                    if {$end > $BUFSZ} { set r [reply $sock 413]; break }
                    if {$used < $end} { set end 0 }
                }
                if {$end == 0} {
                    # the body is still coming; the client may wait for 100
                    if {!$conn($sock,cont) && [expects100 $buf $offs]} {
                        set conn($sock,cont) 1
                        set r [out $sock "HTTP/1.1 100 Continue\r\n\r\n" 1]
                    }
                    break
                }
                set blen [expr {$f == -2 ? [chunkCompact buf $hend $end] : $f}]
                set conn($sock,cont) 0
                set r [respond $sock $buf $offs $hend $blen]
                # the next request (pipelined) to the start of the buffer
                set rest [expr {$used - $end}]
                for {set i 0} {$i < $rest} {incr i} { vec set buf $i [vec get $buf [expr {$end + $i}]] }
                set used $rest
                if {$r != 1} break
            }
            if {$r == 0} { drop $sock; return }
            set inbuf($sock) $buf; set inused($sock) $used
            if {$r == 2} return               ;# out set the deadline
            if {$used == 0} {
                set dl($sock) [expr {$now + $IDLEMS}]
            } elseif {$was == 0} {
                set dl($sock) [expr {$now + $REQMS}]   ;# a request began
            }
        }

        # the socket takes data again: send the rest of the answer
        proc writable {sock} {
            variable conn; variable inused; variable dl; variable now; variable SENDMS; variable IDLEMS; variable REQMS
            set data $conn($sock,out)
            set off $conn($sock,outoff)
            set n [expr {[string length $data] - $off}]
            if {[catch {send $sock $data $off $n -dontwait} k]} { drop $sock; return }
            if {$k > 0} { incr off $k }
            if {$k < $n} {
                set conn($sock,outoff) $off
                if {$k > 0} { set dl($sock) [expr {$now + $SENDMS}] }
                return
            }
            set conn($sock,out) {}
            chan event $sock writable {}
            if {$conn($sock,closing)} { drop $sock; return }
            set dl($sock) [expr {$now + ($inused($sock) ? $REQMS : $IDLEMS)}]
            chan event $sock readable [list ::httpd::readable $sock]
            # requests that came meanwhile may be waiting in the buffer
            readable $sock
        }

        # ---- parsing

        # parse the head in buf[0, used) into the vec named by offsName:
        # 1 complete, 0 not yet, -1 malformed, -2 too many header lines
        tjit::proc parse {buf used:int offsName} int {
            upvar 1 $offsName o
            variable MAXHDR
            # the end of the head: \r\n\r\n (vec search: memchr, not a Tcl loop)
            set e [vec search $buf "\r\n\r\n" 0 [expr {$used - 1}]]
            if {$e < 0} { return 0 }
            vec set o 0 [expr {$e + 4}]
            # request line: METHOD SP TARGET SP VERSION CRLF
            set le [vec search $buf "\r\n" 0 [expr {$e + 1}]]
            set s1 [vec find $buf 32 0 $le]
            if {$s1 <= 0} { return -1 }
            set s2 [vec find $buf 32 [expr {$s1 + 1}] $le]
            if {$s2 <= $s1 + 1 || $s2 + 1 >= $le || [vec find $buf 32 [expr {$s2 + 1}] [expr {$le - 1}]] >= 0} { return -1 }
            vec set o 1 0
            vec set o 2 $s1
            vec set o 3 [expr {$s1 + 1}]
            vec set o 4 $s2
            vec set o 5 [expr {$s2 + 1}]
            vec set o 6 $le
            # header lines: NAME ":" OWS VALUE OWS CRLF, up to the empty line
            set n 0
            set ls [expr {$le + 2}]
            while {$ls <= $e} {
                if {$n == $MAXHDR} { return -2 }
                set le [vec search $buf "\r\n" $ls [expr {$e + 1}]]
                set colon [vec find $buf 58 $ls [expr {$le - 1}]]
                if {$colon <= $ls} { return -1 }
                set vs [expr {$colon + 1}]
                while {$vs < $le && [vec get $buf $vs] in {32 9}} { incr vs }
                set ve $le
                while {$ve > $vs && [vec get $buf [expr {$ve - 1}]] in {32 9}} { incr ve -1 }
                set at [expr {8 + 4 * $n}]
                vec set o $at $ls
                vec set o [expr {$at + 1}] $colon
                vec set o [expr {$at + 2}] $vs
                vec set o [expr {$at + 3}] $ve
                incr n
                set ls [expr {$le + 2}]
            }
            vec set o 7 $n
            return 1
        }

        # a field of buf, [a, b), as bytes
        tjit::proc field {buf a:int b:int} { vec bytes $buf $a [expr {$b - 1}] }

        # the header lines named name (lower case), as their numbers.  c0:
        # the code of name's first character, compared in the buffer (either
        # case) with the length first: most lines are told apart without
        # making a string
        tjit::proc Lines {buf offs name c0:int} {
            set r {}
            set len [string length $name]
            set n [vec get $offs 7]
            for {set i 0} {$i < $n} {incr i} {
                set at [expr {8 + 4 * $i}]
                set ns [vec get $offs $at]; set ne [vec get $offs [expr {$at + 1}]]
                if {$ne - $ns == $len && ([vec get $buf $ns] | 32) == $c0
                        && [string equal -nocase [field $buf $ns $ne] $name]} { lappend r $i }
            }
            return $r
        }

        tjit::proc value {buf offs i:int} {
            set at [expr {10 + 4 * $i}]
            field $buf [vec get $offs $at] [vec get $offs [expr {$at + 1}]]
        }

        # the value of the header name in a request: repeated, the values
        # joined, as RFC 9110 allows; "" without it
        tjit::proc Value {buf offs name c0:int} {
            set r ""
            set first 1
            foreach i [Lines $buf $offs $name $c0] {
                if {$first} { set r [value $buf $offs $i]; set first 0 } else { append r ", " [value $buf $offs $i] }
            }
            return $r
        }

        # ---- for the application, while it answers a request: its headers,
        # read from the buffer when asked (no string for the others)
        variable rbuf {}
        variable roffs {}

        # header NAME: the value of a header ("" without it)
        tjit::proc header {name} {
            variable rbuf; variable roffs
            if {$name eq ""} { return "" }
            set name [string tolower $name]
            Value $rbuf $roffs $name [scan [string index $name 0] %c]
        }

        # headers: all of them, a dict (names in lower case)
        tjit::proc headers {} {
            variable rbuf; variable roffs
            set d {}
            set n [vec get $roffs 7]
            for {set i 0} {$i < $n} {incr i} {
                set at [expr {8 + 4 * $i}]
                set name [string tolower [field $rbuf [vec get $roffs $at] [vec get $roffs [expr {$at + 1}]]]]
                set v [value $rbuf $roffs $i]
                if {[dict exists $d $name]} { set v "[dict get $d $name], $v" }
                dict set d $name $v
            }
            return $d
        }

        # how the body comes: its length (Content-Length, 0 without one),
        # -2 chunked, -1 malformed, -3 a transfer coding not supported.
        # Both headers, or two different lengths, are malformed: a proxy
        # in front could frame the request otherwise (request smuggling)
        tjit::proc framing {buf offs} {
            set te [Lines $buf $offs transfer-encoding 116]
            set cl [Lines $buf $offs content-length 99]
            if {[llength $te]} {
                if {[llength $cl] || [llength $te] > 1} { return -1 }
                if {![string equal -nocase [value $buf $offs [lindex $te 0]] chunked]} { return -3 }
                return -2
            }
            set len 0
            foreach i $cl {
                set v [value $buf $offs $i]
                if {![string is digit -strict $v] || [string length $v] > 12} { return -1 }
                if {$i != [lindex $cl 0] && [scan $v %lld] != $len} { return -1 }
                set len [scan $v %lld]
            }
            return $len
        }

        tjit::proc expects100 {buf offs} int {
            foreach i [Lines $buf $offs expect 101] {
                if {[string equal -nocase [value $buf $offs $i] 100-continue]} { return 1 }
            }
            return 0
        }

        # a hex digit's value, -1 if c is not one
        tjit::proc hexval {c:int} int {
            if {$c >= 48 && $c <= 57} { return [expr {$c - 48}] }
            if {$c >= 65 && $c <= 70} { return [expr {$c - 55}] }
            if {$c >= 97 && $c <= 102} { return [expr {$c - 87}] }
            return -1
        }

        # a chunked body from p in buf[0, used): the offset just after it,
        # 0 not complete yet, -1 malformed, -2 larger than the buffer.
        #   chunk:   SIZE (hex) [;extensions] CRLF DATA CRLF
        #   the end: 0 [;extensions] CRLF, trailer lines, CRLF
        tjit::proc chunkEnd {buf p:int used:int} int {
            variable BUFSZ
            while {1} {
                set size 0; set nd 0
                while {$p < $used && [set h [hexval [vec get $buf $p]]] >= 0} {
                    if {$size > $BUFSZ} { return -2 }
                    set size [expr {$size * 16 + $h}]
                    incr nd; incr p
                }
                if {$p >= $used} { return 0 }
                if {$nd == 0} { return -1 }
                set c [vec get $buf $p]
                if {$c != 13 && $c != 59 && $c != 32 && $c != 9} { return -1 }
                while {$p < $used && [vec get $buf $p] != 13} { incr p }
                if {$p + 1 >= $used} { return 0 }
                if {[vec get $buf [expr {$p + 1}]] != 10} { return -1 }
                incr p 2
                if {$size == 0} {
                    # trailer lines, up to an empty one
                    while {1} {
                        set ls $p
                        while {$p < $used && [vec get $buf $p] != 13} { incr p }
                        if {$p + 1 >= $used} { return 0 }
                        if {[vec get $buf [expr {$p + 1}]] != 10} { return -1 }
                        incr p 2
                        if {$p - 2 == $ls} { return $p }
                    }
                }
                if {$p + $size + 2 > $BUFSZ} { return -2 }
                if {$p + $size + 2 > $used} { return 0 }
                incr p $size
                if {[vec get $buf $p] != 13 || [vec get $buf [expr {$p + 1}]] != 10} { return -1 }
                incr p 2
            }
        }

        # the data of a chunked body from p (checked by chunkEnd) moved
        # together, from p on, in the vec named by bufName: its length
        tjit::proc chunkCompact {bufName p:int end:int} int {
            upvar 1 $bufName b
            set w $p
            set from $p
            while {1} {
                set size 0
                while {[set h [hexval [vec get $b $p]]] >= 0} { set size [expr {$size * 16 + $h}]; incr p }
                while {[vec get $b $p] != 13} { incr p }
                incr p 2
                if {$size == 0} break
                for {set i 0} {$i < $size} {incr i} { vec set b [expr {$w + $i}] [vec get $b [expr {$p + $i}]] }
                incr w $size
                incr p [expr {$size + 2}]
            }
            return [expr {$w - $from}]
        }

        # ---- answers: each returns 1 to go on, 0 to close the connection
        # now, 2 when the answer waits for the socket

        # call the application and send its answer
        tjit::proc respond {sock buf offs hend:int blen:int} int {
            set method [field $buf [vec get $offs 1] [vec get $offs 2]]
            set target [field $buf [vec get $offs 3] [vec get $offs 4]]
            set version [field $buf [vec get $offs 5] [vec get $offs 6]]
            set conn [string tolower [Value $buf $offs connection 99]]
            set body [expr {$blen ? [field $buf $hend [expr {$hend + $blen}]] : ""}]
            set keep [expr {$version eq "HTTP/1.1" ? $conn ne "close" : $conn eq "keep-alive"}]
            # the request for header/headers while the application runs (the
            # references let go after it: recv must find the buffer unshared)
            variable rbuf; variable roffs
            set rbuf $buf; set roffs $offs
            set c [catch {handle $method $target $body} r]
            set rbuf {}; set roffs {}
            if {$c} {
                puts stderr "httpd: $r"
                return [out $sock [Answer 500 {content-type text/plain} "[Reason 500]\n" $keep] $keep]
            }
            lassign $r status rheaders rbody bin
            if {$bin ne "binary"} { set rbody [encoding convertto utf-8 $rbody] }
            out $sock [Answer $status $rheaders $rbody $keep] $keep
        }

        # an error, closing the connection
        tjit::proc reply {sock status:int} int {
            out $sock [Answer $status {content-type text/plain} "[Reason $status]\n" 0] 0
        }

        # an answer, head and body in one string: sent in one piece (a
        # second send would wait for the client's delayed ACK, ~40 ms)
        tjit::proc Answer {status:int headers body keep:int} {
            set h "HTTP/1.1 $status [Reason $status]\r\n"
            foreach {k v} $headers { append h $k ": " $v "\r\n" }
            append h "content-length: " [string length $body] \
                [expr {$keep ? "\r\nconnection: keep-alive\r\n\r\n" : "\r\nconnection: close\r\n\r\n"}] $body
            return $h
        }

        # send data; what the socket does not take now waits for writable,
        # and the connection is not read meanwhile
        tjit::proc out {sock data keep:int} int {
            variable conn; variable dl; variable now; variable SENDMS
            set n [string length $data]
            if {[catch {send $sock $data 0 $n -dontwait} k]} { return 0 }
            if {$k == $n} { return $keep }
            set conn($sock,out) $data
            set conn($sock,outoff) [expr {$k > 0 ? $k : 0}]
            set conn($sock,closing) [expr {!$keep}]
            chan event $sock readable {}
            chan event $sock writable [list ::httpd::writable $sock]
            set dl($sock) [expr {$now + $SENDMS}]
            return 2
        }

        tjit::proc Reason {status:int} {
            switch -- $status {
                200 { return OK }
                400 { return "Bad Request" }
                408 { return "Request Timeout" }
                413 { return "Content Too Large" }
                431 { return "Request Header Fields Too Large" }
                500 { return "Internal Server Error" }
                501 { return "Not Implemented" }
            }
            return ""
        }
    }
    # compile now (or from the cache), not on this thread's first request
    tjit::compile
    after 1000 ::httpd::sweep
    # a burst of connections waits in the kernel until accepted: a large
    # queue (the default is small: at 1024 at once, a quarter timed out)
    socket -server ::httpd::adopt -reuseport 1 -backlog 4096 @PORT@
    thread::wait
}

for {set i 0} {$i < $nthreads} {incr i} {
    thread::create [string map [list @LIB@ [list $lib] @PORT@ $port] $worker]
}
puts "httpd: http://localhost:$port/ ($nthreads threads)"
vwait forever
