# httpd.tcl -- a multi-threaded, event-driven HTTP/1.1 server on tjit: a
# skeleton to start from.
#
#   tclsh9.0 examples/httpd.tcl ?port? ?threads? ?-option value ...?
#
#   -port 8080, -threads 4   where to listen, how many worker threads
#   -root DIR                serve the files of DIR under /static/
#   -app FILE                a Tcl file of routes, sourced in ::app by each worker
#   -log FILE                access log (combined format); "-" is stdout
#   -maxconn 10000           connections at once, all threads (503 past it)
#   -maxperip 1024           connections at once from one address (0: any)
#   -maxbody 67108864        the largest request body (413 past it)
#   -console 0               1: "quit" on stdin shuts the server down
#   -grace 10000             ms a shutdown waits for answers under way
#
# Each worker thread listens on the port itself (SO_REUSEPORT: the kernel
# spreads the connections over them; Linux and the BSDs) and runs its own
# event loop; only the connection counts are shared (tsv).  Per connection
# a worker keeps a receive buffer (a byte vec) in an array, reused by every
# request of the connection (keep-alive).  On each readable event the
# buffer is moved out of the array into a local, so that recv writes into
# it in place and the parse reads it at native speed, and moved back
# afterwards.
#
# Nothing blocks: an answer the socket does not take at once waits for the
# writable event, and the connection is not read meanwhile.  Requests sent
# back to back (pipelining) are answered in order, at most MAXPIPE per
# event so that one connection does not hold the thread.
#
# The parse is strict where leniency lets a proxy in front frame a request
# otherwise than this server does (request smuggling): header names are
# tokens followed at once by ":", no control characters (bare CR or LF
# included) anywhere in the head, no obs-fold, Content-Length and
# Transfer-Encoding not both, chunk lines checked byte by byte, exactly
# HTTP/1.0 or HTTP/1.1 (505 for another version), one Host in HTTP/1.1.
# Errors: 400 malformed, 413 body too large, 417 unknown expectation, 431
# head too large, 501 method or transfer coding not implemented.  After an
# error the server shuts its side and reads what the client still sends for
# LINGERMS before closing, so that the kernel does not reset the
# connection and lose the answer.
#
# Bodies come with Content-Length or chunked; one that does not fit in the
# buffer goes to a temporary file (up to -maxbody).  A client that sends
# "Expect: 100-continue" gets the 100 before it sends the body.
#
# Timeouts, checked every second: a connection idle between requests is
# closed after IDLEMS; a request must arrive whole within REQMS of its
# first byte (408: slowloris), a large body at MINRATE bytes/s at least; an
# answer must be taken at MINRATE bytes/s after SENDMS (slow read).
#
# Answers: HEAD has no body, nor do 204 and 304; Date on every answer;
# conditional requests (ETag, Last-Modified) give 304; files support
# Range; text compresses with gzip when the client accepts it.
#
# Write your application at the end of the worker script: routes (route,
# static, websocket) and helpers (header, param, cookie, ...); see ::app.
# Known limits: no TLS (put a reverse proxy in front: tjit::net reads the
# file descriptor, under any Tcl channel transform); accept errors such as
# EMFILE are Tcl's (keep -maxconn below ulimit -n).

package require Thread

set worker {
    set auto_path [linsert $auto_path 0 @LIB@]
    package require tjit
    package require Thread
    set ::cfg @CFG@
    interp bgerror {} {apply {{msg opts} { puts stderr "httpd: $msg" }}}

    namespace eval ::httpd {
        namespace import ::tjit::data::vec ::tjit::net::*
        namespace export route static websocket handle dispatch header headers method target \
            path segments query param params cookie cookies setcookie multipart body bodyfile \
            remote urldecode urlencode wssend wsclose

        variable BUFSZ 16384    ;# the largest head; bodies larger go to a file
        variable MAXHDR 64      ;# the most header lines
        variable MAXBODY [dict get $::cfg maxbody]
        variable IDLEMS 15000   ;# keep-alive: idle between requests
        variable REQMS 10000    ;# a whole request, from its first byte
        variable SENDMS 10000   ;# an answer: this, then MINRATE
        variable MINRATE 4096   ;# bytes/s a client sends or takes at least
        variable LINGERMS 2000  ;# reading what comes after the last answer
        variable MAXCONN [dict get $::cfg maxconn]
        variable MAXPERIP [dict get $::cfg maxperip]
        variable MAXPIPE 32     ;# answers per readable event
        variable MAXREQS 10000  ;# requests per connection
        variable CHUNK 65536    ;# a piece of a file sent
        variable GZIPMIN 1024   ;# smaller answers are not compressed
        variable WSBUF 65550    ;# websocket: the largest frame (64 KB) and its header
        variable WSMSG 1048576  ;# websocket: the largest message
        variable WSIDLEMS 60000 ;# websocket: quiet this long, a ping; again, closed
        # the methods the server knows; others get 501 (CONNECT, TRACE too)
        variable METHODS {GET HEAD POST PUT DELETE PATCH OPTIONS}
        # on every answer, unless the application sets them
        variable DEFHDRS {x-content-type-options nosniff}
        variable MIME {
            .html {text/html; charset=utf-8} .htm {text/html; charset=utf-8}
            .css {text/css; charset=utf-8} .js {text/javascript; charset=utf-8}
            .mjs {text/javascript; charset=utf-8} .json application/json .map application/json
            .txt {text/plain; charset=utf-8} .xml application/xml .svg image/svg+xml
            .png image/png .jpg image/jpeg .jpeg image/jpeg .gif image/gif .webp image/webp
            .ico image/x-icon .wasm application/wasm .pdf application/pdf
            .mp4 video/mp4 .webm video/webm .woff font/woff .woff2 font/woff2
        }

        # character classes, by byte: 1 tchar (names, methods), 2 field
        # value (HT, SP, visible, obs-text), 4 request target (visible ASCII)
        variable CC [vec new byte 256]
        for {set c 0} {$c < 256} {incr c} {
            set k 0
            if {$c > 32 && $c < 127} {
                incr k 4
                if {[string first [format %c $c] "\"(),/:;<=>?@\[\\\]{}"] < 0} { incr k 1 }
            }
            if {$c == 9 || ($c >= 32 && $c != 127)} { incr k 2 }
            vec set CC $c $k
        }
        unset c k

        # per connection, by socket: the receive buffer (a byte vec) and the
        # bytes in it, read on every event (arrays of their own: no key to
        # build)
        variable inbuf
        variable inused
        # and the rest, by "$sock,KEY":
        #   ip       the client's address     nreq     requests answered
        #   out      an answer not sent yet    outoff   how much of it was sent
        #   src      more of it: {file CHAN LEFT} or {stream CMD CHUNKED}
        #   t0 sent  when it began, bytes sent (the rate)
        #   closing  once sent: 0 go on, 1 linger and close, 2 close
        #   cont     100 Continue sent         eof      the client closed its side
        #   linger   closing: reading what comes   rh   the read handler
        #   sp*      a body going to a file    ws*      a websocket
        variable conn
        # per connection: when it times out (in ms, against now)
        variable dl
        # the time, as clock milliseconds, and the Date header, updated
        # every second by sweep: no clock call per request
        variable now [clock milliseconds]
        variable date ""
        variable logdate ""
        variable logch ""
        variable draining 0
        variable graceEnd 0
        variable listener ""
        variable stop 0
        variable routes {}

        # offs: where the parse found each part of the request in buf
        #   0       end of the head (just after \r\n\r\n)
        #   1 2     method          [start, end)
        #   3 4     target
        #   5 6     version
        #   7       number of header lines, n
        #   8+4i    header i: name start, name end, value start, value end

        # ---- connections

        # a new connection
        proc adopt {sock addr port} {
            variable conn; variable inbuf; variable inused; variable dl; variable now
            variable BUFSZ; variable IDLEMS; variable MAXCONN; variable MAXPERIP; variable draining
            chan configure $sock -blocking 0 -translation binary -buffering none
            if {$draining} { catch {close $sock}; return }
            set over [tsv::lock httpd {
                set t [tsv::incr httpd conns]
                set p [tsv::incr httpd ip,$addr]
                expr {$t > $MAXCONN || ($MAXPERIP > 0 && $p > $MAXPERIP)}
            }]
            if {$over} {
                Release $addr
                set a [Plain 503 0 {retry-after 5}]
                catch {send $sock $a 0 [string length $a] -dontwait}
                catch {close $sock}
                return
            }
            set inbuf($sock) [vec new byte $BUFSZ]
            set inused($sock) 0
            array set conn [list $sock,ip $addr $sock,cont 0 $sock,out {} $sock,outoff 0 \
                $sock,closing 0 $sock,src {} $sock,eof 0 $sock,nreq 0 $sock,linger 0 \
                $sock,sp 0 $sock,ws {} $sock,wsclosing 0 $sock,wsping 0 $sock,wsopen 0 \
                $sock,busy 0 $sock,wsdead 0 $sock,rh ::httpd::readable $sock,t0 0 $sock,sent 0]
            set dl($sock) [expr {$now + $IDLEMS}]
            chan event $sock readable [list ::httpd::readable $sock]
        }

        # the counts of a connection that ends
        proc Release {addr} {
            tsv::lock httpd {
                tsv::incr httpd conns -1
                if {[tsv::incr httpd ip,$addr -1] <= 0} { tsv::unset httpd ip,$addr }
            }
        }

        proc drop {sock} {
            variable conn; variable inbuf; variable inused; variable dl
            if {![info exists conn($sock,ip)]} return
            set ip $conn($sock,ip)
            unset conn($sock,ip)            ;# once (a websocket handler may drop again)
            if {$conn($sock,wsopen)} {
                set conn($sock,wsopen) 0
                if {[catch {{*}$conn($sock,ws) close $sock ""} e]} { puts stderr "httpd: websocket: $e" }
            }
            set src $conn($sock,src)
            if {[lindex $src 0] eq "file"} { catch {close [lindex $src 1]} }
            if {[lindex $src 0] eq "stream"} { catch {uplevel #0 [list {*}[lindex $src 1] abort]} }
            if {$conn($sock,sp)} { catch {close $conn($sock,spf)}; catch {file delete $conn($sock,spp)} }
            Release $ip
            array unset conn $sock,*
            unset -nocomplain inbuf($sock) inused($sock) dl($sock)
            catch {close $sock}
        }

        # done answering: shut our side, and read what the client still
        # sends for a while, so that unread data does not make the kernel
        # reset the connection (and lose the last answer)
        proc linger {sock} {
            variable conn; variable dl; variable now; variable LINGERMS
            if {[catch {chan close $sock write}]} { drop $sock; return }
            set conn($sock,linger) 1
            set dl($sock) [expr {$now + $LINGERMS}]
            chan event $sock writable {}
            chan event $sock readable [list ::httpd::discard $sock]
        }

        proc discard {sock} {
            variable inbuf
            set buf $inbuf($sock); set inbuf($sock) {}
            if {[catch {recv $sock buf 0 [vec len $buf] -dontwait} k] || $k == 0} { drop $sock; return }
            set inbuf($sock) $buf
        }

        # every second: the time, and the connections past their time
        proc sweep {} {
            variable conn; variable inused; variable dl; variable now; variable date; variable logdate
            variable draining; variable graceEnd; variable WSIDLEMS; variable stop
            set now [clock milliseconds]
            set s [expr {$now / 1000}]
            set date [clock format $s -format {%a, %d %b %Y %H:%M:%S GMT} -gmt 1]
            set logdate [clock format $s -format {%d/%b/%Y:%H:%M:%S +0000} -gmt 1]
            set late [expr {$draining && $now >= $graceEnd}]
            foreach {sock t} [array get dl] {
                if {$now < $t && !$late} continue
                if {![info exists conn($sock,ip)]} continue
                if {$conn($sock,ws) ne "" && !$late && !$conn($sock,linger)} {
                    # a quiet websocket: a ping, then closed if still nothing
                    if {!$conn($sock,wsclosing) && !$conn($sock,wsping)} {
                        set conn($sock,wsping) 1
                        set dl($sock) [expr {$now + $WSIDLEMS}]
                        WsOut $sock [WsFrame 9 ""]
                        continue
                    }
                } elseif {!$conn($sock,linger) && $conn($sock,out) eq "" && ($inused($sock) > 0 || $conn($sock,sp))} {
                    # a request coming too slowly: 408, if the socket takes it
                    set a [Plain 408 0 {}]
                    catch {send $sock $a 0 [string length $a] -dontwait}
                }
                drop $sock
            }
            if {$draining && ![array size dl]} { set stop 1; return }
            after 1000 ::httpd::sweep
        }

        # stop: no new connections; idle ones closed now, the others after
        # their answer, all of them after grace ms
        proc shutdown {grace} {
            variable draining; variable graceEnd; variable listener; variable conn; variable dl; variable inused
            set draining 1
            set graceEnd [expr {[clock milliseconds] + $grace}]
            catch {close $listener}
            foreach sock [array names dl] {
                if {![info exists conn($sock,ip)]} continue
                if {$conn($sock,ws) ne ""} {
                    wsclose $sock 1001 "going away"
                } elseif {!$conn($sock,linger) && $conn($sock,out) eq "" && $inused($sock) == 0 && !$conn($sock,sp)} {
                    drop $sock
                }
            }
        }

        # data on a connection: receive, answer every complete request
        tjit::proc readable {sock} {
            variable conn; variable inbuf; variable inused; variable dl; variable now
            variable BUFSZ; variable MAXHDR; variable MAXBODY; variable IDLEMS; variable REQMS
            variable MAXPIPE; variable MINRATE
            if {![info exists inused($sock)]} return      ;# closed meanwhile (after 0)
            # the buffer into a local, the array's reference let go: recv
            # writes into it in place
            set buf $inbuf($sock); set inbuf($sock) {}
            set used $inused($sock)
            set was $used
            if {$used < $BUFSZ && !$conn($sock,eof)} {
                if {[catch {recv $sock buf $used [expr {$BUFSZ - $used}] -dontwait} k]} { drop $sock; return }
                if {$k == 0} { set conn($sock,eof) 1 } elseif {$k > 0} { incr used $k }
            }
            set eof $conn($sock,eof)
            # the parse of this call (~1 KB, cheaper to make than to keep)
            set offs [vec new int32 [expr {8 + 4 * $MAXHDR}]]
            # r: 1 go on, 0 close (after the answer), -1 close now, 2 an
            # answer waits for the socket, 3 yield to other connections
            set r 1
            set pos 0
            set nans 0
            while {$pos < $used} {
                if {$nans == $MAXPIPE} { set r 3; break }
                if {$conn($sock,sp)} {
                    # a body going to a file
                    set np [spoolFeed $sock $buf $pos $used]
                    if {$np < 0} { set r [reply $sock [expr {$np == -2 ? 413 : 400}]]; break }
                    if {!$conn($sock,spdone)} {
                        # a chunk line longer than the buffer
                        if {$np == 0 && $used == $BUFSZ} { set r [reply $sock 400] }
                        set pos $np
                        break
                    }
                    set pos $np
                    set r [spoolDone $sock]
                    incr nans
                    if {$r != 1} break
                    continue
                }
                set st [parse $buf $pos $used offs]
                if {$st == 0} {
                    # the head is not complete: wait for more, unless full
                    if {$pos == 0 && $used == $BUFSZ} { set r [reply $sock 431] }
                    break
                }
                if {$st < 0} { set r [reply $sock [expr {$st == -2 ? 431 : ($st == -3 ? 505 : 400)}]]; break }
                set rs [vec get $offs 1]
                set hend [vec get $offs 0]
                # the body: Content-Length, or chunked (f -2)
                set f [framing $buf $offs]
                if {$f == -1 || $f == -3} { set r [reply $sock [expr {$f == -1 ? 400 : 501}]]; break }
                set e [check $buf $offs]
                if {$e} { set r [reply $sock $e]; break }
                if {$f == -2} {
                    set end [chunkEnd $buf $hend $used [expr {$rs + $BUFSZ}]]
                    if {$end == -1} { set r [reply $sock 400]; break }
                    if {$end == -2 || ($end == 0 && $rs == 0 && $used == $BUFSZ)} {
                        set r [spoolStart $sock $buf $offs $hend -1]
                        set pos $hend
                        if {$r != 1} break
                        continue
                    }
                } else {
                    set end [expr {$hend + $f}]
                    if {$end - $rs > $BUFSZ} {
                        if {$f > $MAXBODY} { set r [reply $sock 413]; break }
                        set r [spoolStart $sock $buf $offs $hend $f]
                        set pos $hend
                        if {$r != 1} break
                        continue
                    }
                    if {$used < $end} { set end 0 }
                }
                if {$end == 0} {
                    # the body is still coming; the client may wait for 100
                    if {$eof} { set r -1; break }
                    if {!$conn($sock,cont) && [expects100 $buf $offs]} {
                        set conn($sock,cont) 1
                        set r [out $sock "HTTP/1.1 100 Continue\r\n\r\n" 1 ""]
                    }
                    set pos $rs
                    break
                }
                set blen [expr {$f == -2 ? [chunkCompact buf $hend $end] : $f}]
                set conn($sock,cont) 0
                set r [respond $sock $buf $offs $hend $blen ""]
                set pos $end
                incr nans
                if {$r != 1 || ![info exists inused($sock)] || $conn($sock,ws) ne ""} break
            }
            if {![info exists inused($sock)]} return
            if {$r == -1} { drop $sock; return }
            # what is left (a request not complete yet) to the start
            if {$pos > 0} {
                set rest [expr {$used - $pos}]
                for {set i 0} {$i < $rest} {incr i} { vec set buf $i [vec get $buf [expr {$pos + $i}]] }
                set used $rest
            }
            set inbuf($sock) $buf; set inused($sock) $used
            if {$r == 0} {
                if {$eof} { drop $sock } else { linger $sock }
                return
            }
            if {$conn($sock,ws) ne ""} {
                # upgraded: what follows is websocket frames
                set conn($sock,rh) ::httpd::wsreadable
                if {$r == 1} {
                    chan event $sock readable [list ::httpd::wsreadable $sock]
                    wsreadable $sock
                }
                return
            }
            if {$r == 2} return               ;# out set the deadline
            if {$eof} {
                chan event $sock readable {}
                if {$r == 3} { after 0 [list ::httpd::readable $sock] } else { drop $sock }
                return
            }
            if {$r == 3} { after 0 [list ::httpd::readable $sock] }
            if {$conn($sock,sp)} {
                set dl($sock) [expr {$conn($sock,spt0) + $REQMS + $conn($sock,spn) * 1000 / $MINRATE}]
            } elseif {$used == 0} {
                set dl($sock) [expr {$now + $IDLEMS}]
            } elseif {$was == 0 || $nans > 0} {
                set dl($sock) [expr {$now + $REQMS}]   ;# a request began
            }
        }

        # the socket takes data again: send the rest of the answer
        proc writable {sock} {
            variable conn; variable inused; variable dl; variable now
            variable SENDMS; variable MINRATE; variable IDLEMS; variable REQMS; variable WSIDLEMS
            while {1} {
                set data $conn($sock,out)
                set off $conn($sock,outoff)
                set n [expr {[string length $data] - $off}]
                if {$n > 0} {
                    if {[catch {send $sock $data $off $n -dontwait} k]} { drop $sock; return }
                    if {$k > 0} { incr off $k; incr conn($sock,sent) $k }
                    if {$k < $n} {
                        set conn($sock,outoff) $off
                        set dl($sock) [expr {$conn($sock,t0) + $SENDMS + $conn($sock,sent) * 1000 / $MINRATE}]
                        return
                    }
                }
                # all of it sent: the next piece of the answer, if any
                if {$conn($sock,src) eq ""} break
                if {[catch {Next $sock} more]} { puts stderr "httpd: $more"; drop $sock; return }
                if {!$more} break
            }
            set conn($sock,out) {}
            set conn($sock,outoff) 0
            chan event $sock writable {}
            switch -- $conn($sock,closing) {
                1 { linger $sock; return }
                2 { drop $sock; return }
            }
            set rh $conn($sock,rh)
            if {$conn($sock,ws) ne ""} {
                set dl($sock) [expr {$now + ($conn($sock,wsclosing) ? 2000 : $WSIDLEMS)}]
            } else {
                set dl($sock) [expr {$now + ($inused($sock) ? $REQMS : $IDLEMS)}]
            }
            if {!$conn($sock,eof)} { chan event $sock readable [list $rh $sock] }
            # requests (or frames) that came meanwhile may be in the buffer
            $rh $sock
        }

        # the next piece of an answer from its source into out: 1, or 0
        # when the source has no more.  A stream's command is called with
        # "next" (and "abort" by drop): its result is bytes, "" at the end
        proc Next {sock} {
            variable conn; variable CHUNK
            lassign $conn($sock,src) type a b
            if {$type eq "file"} {
                if {$b <= 0} { close $a; set conn($sock,src) {}; return 0 }
                set d [read $a [expr {min($b, $CHUNK)}]]
                if {$d eq ""} { close $a; set conn($sock,src) {}; error "file shorter than its size" }
                set conn($sock,src) [list file $a [expr {$b - [string length $d]}]]
            } else {
                set d [uplevel #0 [list {*}$a next]]
                if {$d eq ""} {
                    set conn($sock,src) {}
                    if {!$b} { return 0 }
                    set d "0\r\n\r\n"
                } elseif {$b} {
                    set d "[format %x [string length $d]]\r\n$d\r\n"
                }
            }
            set conn($sock,out) $d
            set conn($sock,outoff) 0
            return 1
        }

        # ---- parsing

        # parse the head in buf[pos, used) into the vec named by offsName:
        # 1 complete, 0 not yet, -1 malformed, -2 too many header lines,
        # -3 an HTTP version not supported
        tjit::proc parse {buf pos:int used:int offsName} int {
            upvar 1 $offsName o
            variable MAXHDR; variable CC
            # empty lines before a request are ignored (RFC 9112 §2.2)
            while {$pos + 1 < $used && [vec get $buf $pos] == 13 && [vec get $buf [expr {$pos + 1}]] == 10} { incr pos 2 }
            # the end of the head: \r\n\r\n (vec search: memchr, not a Tcl loop)
            set e [vec search $buf "\r\n\r\n" $pos [expr {$used - 1}]]
            if {$e < 0} { return 0 }
            vec set o 0 [expr {$e + 4}]
            # request line: METHOD SP TARGET SP HTTP/x.y CRLF
            set le [vec search $buf "\r\n" $pos [expr {$e + 1}]]
            set i $pos
            while {$i < $le && ([vec get $CC [vec get $buf $i]] & 1)} { incr i }
            if {$i == $pos || $i == $le || [vec get $buf $i] != 32} { return -1 }
            set s1 $i
            incr i
            while {$i < $le && ([vec get $CC [vec get $buf $i]] & 4)} { incr i }
            if {$i == $s1 + 1 || $i == $le || [vec get $buf $i] != 32} { return -1 }
            set s2 $i
            if {$le - $s2 != 9} { return -1 }
            set v [vec bytes $buf [expr {$s2 + 1}] [expr {$le - 1}]]
            if {$v ne "HTTP/1.1" && $v ne "HTTP/1.0"} {
                if {[regexp {^HTTP/[0-9]\.[0-9]$} $v]} { return -3 }
                return -1
            }
            vec set o 1 $pos
            vec set o 2 $s1
            vec set o 3 [expr {$s1 + 1}]
            vec set o 4 $s2
            vec set o 5 [expr {$s2 + 1}]
            vec set o 6 $le
            # header lines: NAME ":" OWS VALUE OWS CRLF, up to the empty
            # line; NAME a token right before the colon, VALUE without
            # control characters (a bare CR or LF is one)
            set n 0
            set ls [expr {$le + 2}]
            while {$ls <= $e} {
                if {$n == $MAXHDR} { return -2 }
                set le [vec search $buf "\r\n" $ls [expr {$e + 1}]]
                set i $ls
                while {$i < $le && ([vec get $CC [vec get $buf $i]] & 1)} { incr i }
                if {$i == $ls || $i == $le || [vec get $buf $i] != 58} { return -1 }
                set colon $i
                incr i
                while {$i < $le && ([vec get $CC [vec get $buf $i]] & 2)} { incr i }
                if {$i < $le} { return -1 }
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

        # how the body comes: its length (Content-Length, 0 without one),
        # -2 chunked, -1 malformed, -3 a transfer coding not supported.
        # Both headers, or two different lengths, are malformed: a proxy
        # in front could frame the request otherwise (request smuggling);
        # so is Transfer-Encoding in HTTP/1.0, which has none
        tjit::proc framing {buf offs} {
            set te [Lines $buf $offs transfer-encoding 116]
            set cl [Lines $buf $offs content-length 99]
            if {[llength $te]} {
                if {[llength $cl] || [llength $te] > 1} { return -1 }
                if {[vec get $buf [expr {[vec get $offs 6] - 1}]] == 48} { return -1 }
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

        # what the request asks beyond its syntax: 0, or the status to
        # answer with (501 an unknown method; 400 a bad target or Host; 417)
        tjit::proc check {buf offs} int {
            variable METHODS
            set m [field $buf [vec get $offs 1] [vec get $offs 2]]
            if {$m ni $METHODS} { return 501 }
            # origin-form (/path), absolute-form (http://host/path), or * for OPTIONS
            set t0 [vec get $offs 3]
            set t1 [vec get $offs 4]
            set c [vec get $buf $t0]
            if {$c == 42} {
                if {$t1 - $t0 != 1 || $m ne "OPTIONS"} { return 400 }
            } elseif {$c != 47 && ![regexp {^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]+} [field $buf $t0 $t1]]} {
                return 400
            }
            set v11 [expr {[vec get $buf [expr {[vec get $offs 6] - 1}]] == 49}]
            set hosts [Lines $buf $offs host 104]
            if {[llength $hosts] > 1 || ($v11 && ![llength $hosts])} { return 400 }
            set ex [Lines $buf $offs expect 101]
            if {$v11 && [llength $ex] && ([llength $ex] > 1
                    || ![string equal -nocase [value $buf $offs [lindex $ex 0]] 100-continue])} { return 417 }
            return 0
        }

        tjit::proc expects100 {buf offs} int {
            if {[vec get $buf [expr {[vec get $offs 6] - 1}]] != 49} { return 0 }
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

        # a chunk-size line at p in buf[0, used): {NEXT SIZE}, NEXT just
        # after its CRLF, 0 not complete yet, -1 malformed.
        #   SIZE (hex) [BWS ";" extensions] CRLF
        # the extensions visible characters only: no bare CR or LF
        tjit::proc chunkLine {buf p:int used:int} {
            variable CC
            set size 0; set nd 0
            while {$p < $used && [set h [hexval [vec get $buf $p]]] >= 0} {
                if {$nd == 15} { return {-1 0} }
                set size [expr {$size * 16 + $h}]
                incr nd; incr p
            }
            if {$p >= $used} { return {0 0} }
            if {$nd == 0} { return {-1 0} }
            set c [vec get $buf $p]
            while {$c == 32 || $c == 9} {
                incr p
                if {$p >= $used} { return {0 0} }
                set c [vec get $buf $p]
            }
            if {$c != 13} {
                if {$c != 59} { return {-1 0} }
                while {$p < $used && ([vec get $CC [vec get $buf $p]] & 2)} { incr p }
                if {$p >= $used} { return {0 0} }
                if {[vec get $buf $p] != 13} { return {-1 0} }
            }
            if {$p + 1 >= $used} { return {0 0} }
            if {[vec get $buf [expr {$p + 1}]] != 10} { return {-1 0} }
            list [expr {$p + 2}] $size
        }

        # a field line buf[ls, le): NAME ":" VALUE, as in the head
        tjit::proc fieldLine {buf ls:int le:int} int {
            variable CC
            set i $ls
            while {$i < $le && ([vec get $CC [vec get $buf $i]] & 1)} { incr i }
            if {$i == $ls || $i == $le || [vec get $buf $i] != 58} { return 0 }
            incr i
            while {$i < $le && ([vec get $CC [vec get $buf $i]] & 2)} { incr i }
            expr {$i == $le}
        }

        # a trailer line at p: {NEXT LAST}, NEXT just after its CRLF (0 not
        # complete, -1 malformed); LAST 1 for the empty line that ends them
        tjit::proc trailerLine {buf p:int used:int} {
            set le [vec search $buf "\r\n" $p [expr {$used - 1}]]
            if {$le < 0} { return {0 0} }
            if {$le == $p} { return [list [expr {$le + 2}] 1] }
            if {![fieldLine $buf $p $le]} { return {-1 0} }
            list [expr {$le + 2}] 0
        }

        # a chunked body from p in buf[0, used): the offset just after it,
        # 0 not complete yet, -1 malformed, -2 beyond limit.
        #   chunk:   SIZE line, DATA, CRLF
        #   the end: 0 line, trailer lines, CRLF
        tjit::proc chunkEnd {buf p:int used:int limit:int} {
            while {1} {
                lassign [chunkLine $buf $p $used] np size
                if {$np <= 0} { return $np }
                set p $np
                if {$size == 0} {
                    while {1} {
                        lassign [trailerLine $buf $p $used] np last
                        if {$np <= 0} { return $np }
                        set p $np
                        if {$last} { return $p }
                    }
                }
                if {$p + $size + 2 > $limit} { return -2 }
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

        # ---- bodies larger than the buffer: to a temporary file

        # the head (buf up to hend) is kept aside; m: the body's length, or
        # -1 chunked.  1, or what out returns for a 100 Continue
        proc spoolStart {sock buf offs hend m} {
            variable conn; variable now
            set fh [file tempfile path]
            chan configure $fh -translation binary
            array set conn [list $sock,sp 1 $sock,spf $fh $sock,spp $path $sock,spm $m \
                $sock,spst 0 $sock,spr 0 $sock,spn 0 $sock,spdone 0 $sock,spt0 $now \
                $sock,sph [vec frombytes uint8 [vec bytes $buf 0 [expr {$hend - 1}]]] \
                $sock,spo $offs $sock,sphend $hend]
            if {!$conn($sock,cont) && [expects100 $buf $offs]} {
                set conn($sock,cont) 1
                return [out $sock "HTTP/1.1 100 Continue\r\n\r\n" 1 ""]
            }
            return 1
        }

        # the body's bytes in buf[pos, used) to the file: the offset after
        # those taken, -1 malformed, -2 too large.  A chunked body is
        # decoded as it comes: spst 0 a size line, 1 data (spr left), 2 its
        # CRLF, 3 trailers
        tjit::proc spoolFeed {sock buf pos:int used:int} {
            variable conn; variable MAXBODY
            set fh $conn($sock,spf)
            set m $conn($sock,spm)
            if {$m >= 0} {
                set take [expr {min($m, $used - $pos)}]
                if {$take > 0} { puts -nonewline $fh [vec bytes $buf $pos [expr {$pos + $take - 1}]] }
                set conn($sock,spm) [expr {$m - $take}]
                incr conn($sock,spn) $take
                if {$m == $take} { set conn($sock,spdone) 1 }
                return [expr {$pos + $take}]
            }
            set st $conn($sock,spst); set rem $conn($sock,spr); set n $conn($sock,spn)
            while {$pos < $used} {
                if {$st == 0} {
                    lassign [chunkLine $buf $pos $used] np size
                    if {$np < 0} { return -1 }
                    if {$np == 0} break
                    set pos $np
                    if {$size == 0} {
                        set st 3
                    } elseif {$n + $size > $MAXBODY} {
                        return -2
                    } else {
                        set st 1; set rem $size
                    }
                } elseif {$st == 1} {
                    set take [expr {min($rem, $used - $pos)}]
                    puts -nonewline $fh [vec bytes $buf $pos [expr {$pos + $take - 1}]]
                    incr pos $take; incr n $take
                    set rem [expr {$rem - $take}]
                    if {$rem == 0} { set st 2 }
                } elseif {$st == 2} {
                    if {$pos + 1 >= $used} break
                    if {[vec get $buf $pos] != 13 || [vec get $buf [expr {$pos + 1}]] != 10} { return -1 }
                    incr pos 2
                    set st 0
                } else {
                    lassign [trailerLine $buf $pos $used] np last
                    if {$np < 0} { return -1 }
                    if {$np == 0} break
                    set pos $np
                    if {$last} { set conn($sock,spdone) 1; break }
                }
            }
            set conn($sock,spst) $st; set conn($sock,spr) $rem; set conn($sock,spn) $n
            return $pos
        }

        # the body is in the file: answer, then remove it (unless the
        # application moved it away)
        proc spoolDone {sock} {
            variable conn
            close $conn($sock,spf)
            set path $conn($sock,spp)
            set conn($sock,sp) 0
            set r [respond $sock $conn($sock,sph) $conn($sock,spo) $conn($sock,sphend) 0 $path]
            catch {file delete $path}
            if {[info exists conn($sock,sph)]} {
                set conn($sock,sph) {}; set conn($sock,spo) {}; set conn($sock,cont) 0
            }
            return $r
        }

        # ---- answers: each returns 1 to go on, 0 to close the connection
        # after it, -1 to close now, 2 when the answer waits for the socket

        # for the helpers, while the application answers a request: the
        # buffer and parse (headers are read from them when asked), and
        # the rest in a dict
        variable rbuf {}
        variable roffs {}
        variable req {}

        # call the application and send its answer
        tjit::proc respond {sock buf offs hend:int blen:int bfile} {
            variable conn; variable rbuf; variable roffs; variable req; variable MAXREQS; variable draining
            set method [field $buf [vec get $offs 1] [vec get $offs 2]]
            set target [field $buf [vec get $offs 3] [vec get $offs 4]]
            set version [field $buf [vec get $offs 5] [vec get $offs 6]]
            set ct [Tokens [Value $buf $offs connection 99]]
            set keep [expr {$version eq "HTTP/1.1" ? "close" ni $ct : "keep-alive" in $ct}]
            if {[incr conn($sock,nreq)] >= $MAXREQS || $draining} { set keep 0 }
            set body [expr {$blen ? [field $buf $hend [expr {$hend + $blen}]] : ""}]
            # the references let go after it: recv must find the buffer unshared
            set rbuf $buf; set roffs $offs
            set req [dict create sock $sock method $method target $target version $version body $body bodyfile $bfile]
            if {[catch {handle $method $target $body} res]} {
                puts stderr "httpd: $method $target: $res"
                set res [Status 500]
            }
            if {[catch {Build $sock $method $version $keep $res} r]} {
                puts stderr "httpd: the answer to $method $target: $r"
                set r [out $sock [Plain 500 $keep {}] $keep ""]
            }
            set rbuf {}; set roffs {}; set req {}
            return $r
        }

        # the application's answer {status headers body ?kind?} sent: kind
        # "" text (sent as UTF-8), binary (bytes), file (body is its path),
        # stream (body is a command: see Next), upgrade (websocket, 101)
        tjit::proc Build {sock method version keep:int res} int {
            variable conn; variable req; variable date; variable DEFHDRS; variable GZIPMIN; variable CHUNK
            lassign $res status headers body kind
            if {![string is integer -strict $status] || $status > 599
                    || ($status < 200 && !($status == 101 && $kind eq "upgrade"))
                    || ($kind eq "upgrade" && $status != 101)} {
                error "bad status \"$status\""
            }
            if {[llength $headers] % 2} { error "headers: not a list of names and values" }
            # the application's headers, checked: no line breaks smuggled in
            set h ""
            set names {}
            set etag ""; set lm ""; set ctype ""; set cenc ""
            foreach {k v} $headers {
                set k [string tolower $k]
                if {![regexp {^[-!#$%&'*+.^_`|~0-9a-z]+$} $k]} { error "bad header name \"$k\"" }
                set v [encoding convertto utf-8 $v]
                if {[regexp {[\x00-\x08\x0a-\x1f\x7f]} $v]} { error "bad value of header $k" }
                switch -- $k {
                    content-length - transfer-encoding - connection - date { continue }
                    etag { set etag $v; continue }
                    last-modified { set lm $v }
                    content-type { set ctype $v }
                    content-encoding { set cenc $v }
                }
                lappend names $k
                append h $k ": " $v "\r\n"
            }
            foreach {k v} $DEFHDRS { if {$k ni $names} { append h $k ": " $v "\r\n" } }
            set cl -1
            set src ""
            set chunked 0
            set wscmd ""
            switch -- $kind {
                file {
                    lassign [FileMeta $body] size mtime
                    if {$etag eq ""} { set etag "\"[format %x-%x $mtime $size]\"" }
                    if {$lm eq ""} { set lm [HttpDate $mtime]; append h "last-modified: " $lm "\r\n" }
                    if {$ctype eq ""} { append h "content-type: " [Mime $body] "\r\n" }
                    set off 0
                    set len $size
                    if {$status == 200} {
                        append h "accept-ranges: bytes\r\n"
                        if {$method in {GET HEAD} && [NotModified $etag $lm]} {
                            set status 304
                        } elseif {$method eq "GET" && [header range] ne "" && [IfRange $etag $lm]} {
                            set x [Range [header range] $size]
                            if {$x eq "-1"} {
                                set status 416
                                append h "content-range: bytes */" $size "\r\n"
                                set len 0
                            } elseif {$x ne ""} {
                                lassign $x a b
                                set status 206
                                set off $a
                                set len [expr {$b - $a + 1}]
                                append h "content-range: bytes " $a "-" $b "/" $size "\r\n"
                            }
                        }
                    }
                    set cl $len
                    set path $body
                    set body ""
                    if {$status != 204 && $status != 304 && $method ne "HEAD" && $len > 0} {
                        # the first piece goes with the head (one send)
                        set ch [open $path rb]
                        if {$off} { seek $ch $off }
                        set n [expr {min($len, $CHUNK)}]
                        set body [read $ch $n]
                        if {[string length $body] < $n} { close $ch; error "$path: shorter than its size" }
                        if {$len > $n} { set src [list file $ch [expr {$len - $n}]] } else { close $ch }
                    }
                }
                stream {
                    if {$version eq "HTTP/1.1"} { set chunked 1 } else { set keep 0 }
                    set src [list stream $body $chunked]
                    set body ""
                }
                upgrade {
                    set wscmd $body
                    set body ""
                }
                default {
                    if {$kind ne "binary"} { set body [encoding convertto utf-8 $body] }
                    if {$status == 200 && $method in {GET HEAD} && [NotModified $etag $lm]} { set status 304 }
                    if {$status != 204 && $status != 206 && $status != 304 && [Compressible $ctype]} {
                        append h "vary: accept-encoding\r\n"
                        if {$cenc eq "" && [string length $body] >= $GZIPMIN && [AcceptsGzip]} {
                            set body [zlib gzip $body]
                            append h "content-encoding: gzip\r\n"
                            # another representation: not the same strong tag
                            if {$etag ne "" && ![string match W/* $etag]} { set etag "W/$etag" }
                        }
                    }
                    set cl [string length $body]
                }
            }
            # no body: 204 and 304 (nor its length), HEAD (the length GET has)
            if {$status == 204 || $status == 304 || $method eq "HEAD"} {
                if {$status == 204 || $status == 304} { set cl -1 }
                if {[lindex $src 0] eq "file"} { close [lindex $src 1] }
                if {[lindex $src 0] eq "stream"} { catch {uplevel #0 [list {*}[lindex $src 1] abort]} }
                set src ""; set body ""; set chunked 0
            }
            set a "HTTP/1.1 $status [Reason $status]\r\ndate: $date\r\n$h"
            if {$etag ne ""} { append a "etag: " $etag "\r\n" }
            if {$cl >= 0} { append a "content-length: " $cl "\r\n" }
            if {$chunked} { append a "transfer-encoding: chunked\r\n" }
            if {$kind eq "upgrade"} {
                append a "connection: upgrade\r\nupgrade: websocket\r\n\r\n"
            } else {
                append a [expr {$keep ? "connection: keep-alive\r\n\r\n" : "connection: close\r\n\r\n"}] $body
            }
            Log $sock "$method [dict get $req target] $version" $status $cl
            set r [out $sock $a $keep $src]
            if {$kind eq "upgrade" && $r > 0} { WsOpen $sock $wscmd }
            return $r
        }

        # an error, closing the connection
        tjit::proc reply {sock status:int} int {
            Log $sock - $status -1
            out $sock [Plain $status 0 {}] 0 ""
        }

        # a short answer of the server's own, its reason as the body
        tjit::proc Plain {status:int keep:int extra} {
            variable date
            set body "[Reason $status]\n"
            set h "HTTP/1.1 $status [Reason $status]\r\ndate: $date\r\ncontent-type: text/plain; charset=utf-8\r\nx-content-type-options: nosniff\r\n"
            foreach {k v} $extra { append h $k ": " $v "\r\n" }
            append h "content-length: " [string length $body] \
                [expr {$keep ? "\r\nconnection: keep-alive\r\n\r\n" : "\r\nconnection: close\r\n\r\n"}] $body
        }

        # send data, head and body in one string (a second send would wait
        # for the client's delayed ACK, ~40 ms); what the socket does not
        # take now, and the rest from src, waits for writable, and the
        # connection is not read meanwhile
        tjit::proc out {sock data keep:int src} int {
            variable conn; variable dl; variable now; variable SENDMS; variable MINRATE
            set n [string length $data]
            if {[catch {send $sock $data 0 $n -dontwait} k]} {
                if {[lindex $src 0] eq "file"} { close [lindex $src 1] }
                return -1
            }
            if {$k == $n && $src eq ""} { return $keep }
            if {$k < 0} { set k 0 }
            set conn($sock,out) $data
            set conn($sock,outoff) $k
            set conn($sock,src) $src
            set conn($sock,closing) [expr {$keep ? 0 : ($conn($sock,eof) ? 2 : 1)}]
            set conn($sock,t0) $now
            set conn($sock,sent) $k
            chan event $sock readable {}
            chan event $sock writable [list ::httpd::writable $sock]
            set dl($sock) [expr {$now + $SENDMS + $k * 1000 / $MINRATE}]
            return 2
        }

        tjit::proc Reason {status:int} {
            switch -- $status {
                100 { return Continue }
                101 { return "Switching Protocols" }
                200 { return OK }
                201 { return Created }
                202 { return Accepted }
                204 { return "No Content" }
                206 { return "Partial Content" }
                301 { return "Moved Permanently" }
                302 { return Found }
                303 { return "See Other" }
                304 { return "Not Modified" }
                307 { return "Temporary Redirect" }
                308 { return "Permanent Redirect" }
                400 { return "Bad Request" }
                401 { return Unauthorized }
                403 { return Forbidden }
                404 { return "Not Found" }
                405 { return "Method Not Allowed" }
                406 { return "Not Acceptable" }
                408 { return "Request Timeout" }
                409 { return Conflict }
                410 { return Gone }
                411 { return "Length Required" }
                412 { return "Precondition Failed" }
                413 { return "Content Too Large" }
                414 { return "URI Too Long" }
                415 { return "Unsupported Media Type" }
                416 { return "Range Not Satisfiable" }
                417 { return "Expectation Failed" }
                422 { return "Unprocessable Content" }
                426 { return "Upgrade Required" }
                428 { return "Precondition Required" }
                429 { return "Too Many Requests" }
                431 { return "Request Header Fields Too Large" }
                500 { return "Internal Server Error" }
                501 { return "Not Implemented" }
                502 { return "Bad Gateway" }
                503 { return "Service Unavailable" }
                504 { return "Gateway Timeout" }
                505 { return "HTTP Version Not Supported" }
            }
            return ""
        }

        # ---- answers: helpers

        proc Tokens {s} { lmap t [split [string tolower $s] ,] { string trim $t } }

        proc FileMeta {path} {
            file stat $path st
            if {$st(type) ne "file"} { error "$path: not a file" }
            list $st(size) $st(mtime)
        }

        proc Mime {path} {
            variable MIME
            dict getdef $MIME [string tolower [file extension $path]] application/octet-stream
        }

        proc HttpDate {t} { clock format $t -format {%a, %d %b %Y %H:%M:%S GMT} -gmt 1 }

        proc ParseDate {s} {
            if {[catch {clock scan $s -format {%a, %d %b %Y %H:%M:%S GMT} -gmt 1} t]} { return "" }
            return $t
        }

        proc WeakTag {t} { expr {[string match W/* $t] ? [string range $t 2 end] : $t} }

        # If-None-Match (weak comparison), else If-Modified-Since
        proc NotModified {etag lm} {
            set inm [header if-none-match]
            if {$inm ne ""} {
                if {$etag eq ""} { return 0 }
                if {[string trim $inm] eq "*"} { return 1 }
                set e [WeakTag $etag]
                foreach t [split $inm ,] { if {[WeakTag [string trim $t]] eq $e} { return 1 } }
                return 0
            }
            set ims [header if-modified-since]
            if {$ims eq "" || $lm eq ""} { return 0 }
            set a [ParseDate $ims]
            set b [ParseDate $lm]
            expr {$a ne "" && $b ne "" && $b <= $a}
        }

        # If-Range: the range applies (a strong tag, or the date, matches)
        proc IfRange {etag lm} {
            set ir [header if-range]
            if {$ir eq ""} { return 1 }
            if {[string match {"*} $ir] || [string match W/* $ir]} {
                return [expr {$ir eq $etag && ![string match W/* $etag]}]
            }
            expr {$ir eq $lm}
        }

        # Range bytes=A-B, A-, -N: {first last}, -1 not satisfiable, ""
        # ignored (another unit, several ranges, malformed: the whole file)
        proc Range {spec size} {
            if {![regexp {^bytes=([0-9]*)-([0-9]*)$} [string trim $spec] -> a b] || ($a eq "" && $b eq "")} {
                return ""
            }
            if {$a eq ""} {
                if {$b == 0 || $size == 0} { return -1 }
                return [list [expr {max(0, $size - $b)}] [expr {$size - 1}]]
            }
            if {$a >= $size} { return -1 }
            if {$b eq "" || $b >= $size} {
                set b [expr {$size - 1}]
            } elseif {$b < $a} {
                return ""
            }
            list $a $b
        }

        # Accept-Encoding allows gzip (q-values: q=0 refuses it)
        proc AcceptsGzip {} {
            set star 0
            foreach item [split [header accept-encoding] ,] {
                set parts [split $item ";"]
                set c [string tolower [string trim [lindex $parts 0]]]
                set q 1
                foreach p [lrange $parts 1 end] {
                    if {[regexp -nocase {^\s*q\s*=\s*([0-9.]+)\s*$} $p -> q]} break
                }
                if {![string is double -strict $q]} { set q 0 }
                if {$c in {gzip x-gzip}} { return [expr {$q > 0}] }
                if {$c eq "*"} { set star [expr {$q > 0}] }
            }
            return $star
        }

        proc Compressible {ctype} {
            regexp -nocase {^(text/|application/(json|javascript|xml|[^;]*\+(json|xml))|image/svg\+xml)} $ctype
        }

        # one line of access log, combined format
        proc Log {sock request status size} {
            variable logch; variable logdate; variable conn
            if {$logch eq ""} return
            set ref -; set ua -
            if {$request ne "-"} {
                set ref [header referer]; set ua [header user-agent]
                if {$ref eq ""} { set ref - }
                if {$ua eq ""} { set ua - }
            }
            set q {\" \\\" \\ \\\\}
            puts $logch "$conn($sock,ip) - - \[$logdate\] \"[string map $q $request]\" $status\
                [expr {$size < 0 ? "-" : $size}] \"[string map $q $ref]\" \"[string map $q $ua]\""
        }

        # ---- for the application, while it answers a request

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

        proc method {} { variable req; dict get $req method }
        proc target {} { variable req; dict get $req target }
        proc remote {} { variable req; variable conn; set conn([dict get $req sock],ip) }
        proc bodyfile {} { variable req; dict get $req bodyfile }

        # body: the request's body, read from its file if it went to one
        proc body {} {
            variable req
            set f [dict get $req bodyfile]
            if {$f eq ""} { return [dict get $req body] }
            set ch [open $f rb]
            set d [read $ch]
            close $ch
            return $d
        }

        # the target's path (raw) and query
        proc Target {} {
            variable req
            set t [dict get $req target]
            if {$t eq "*"} { return {* ""} }
            if {[string index $t 0] ne "/"} {
                regexp {^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*(.*)$} $t -> t
                if {[string index $t 0] ne "/"} { set t /$t }
            }
            set q ""
            set i [string first ? $t]
            if {$i >= 0} { set q [string range $t $i+1 end]; set t [string range $t 0 $i-1] }
            set i [string first # $q]
            if {$i >= 0} { set q [string range $q 0 $i-1] }
            list $t $q
        }

        # segments: the path's segments, decoded, "." and ".." resolved;
        # a trailing slash is a last empty segment
        proc segments {} {
            variable req
            if {[dict exists $req segs]} { return [dict get $req segs] }
            set raw [lrange [split [lindex [Target] 0] /] 1 end]
            set out {}
            foreach s $raw {
                if {$s eq "."} continue
                if {$s eq ".."} { set out [lrange $out 0 end-1]; continue }
                lappend out [urldecode $s]
            }
            if {[lindex $raw end] in {. ..} || ![llength $out]} { lappend out "" }
            dict set req segs $out
            return $out
        }

        proc path {} { return /[join [segments] /] }
        proc query {} { lindex [Target] 1 }

        proc urldecode {s {plus 0}} {
            if {$plus} { set s [string map {+ { }} $s] }
            if {[string first % $s] >= 0} {
                set s [subst -nocommands -novariables \
                    [regsub -all {%([0-9A-Fa-f]{2})} [string map {\\ \\\\} $s] {\\u00\1}]]
            }
            encoding convertfrom -profile replace utf-8 $s
        }

        proc urlencode {s} {
            set out ""
            foreach c [split [encoding convertto utf-8 $s] ""] {
                if {[string match {[A-Za-z0-9._~-]} $c]} { append out $c } else { append out [format %%%02X [scan $c %c]] }
            }
            return $out
        }

        proc QueryDict {s} {
            set d {}
            foreach kv [split $s &] {
                if {$kv eq ""} continue
                set i [string first = $kv]
                if {$i < 0} { set k $kv; set v "" } else { set k [string range $kv 0 $i-1]; set v [string range $kv $i+1 end] }
                dict set d [urldecode $k 1] [urldecode $v 1]
            }
            return $d
        }

        # params: the query's fields, a urlencoded form's, the path's
        # (route) parameters, in one dict (later ones win)
        proc params {} {
            variable req
            if {[dict exists $req all]} { return [dict get $req all] }
            set d [QueryDict [query]]
            if {[string match -nocase application/x-www-form-urlencoded* [header content-type]]} {
                set d [dict merge $d [QueryDict [body]]]
            }
            if {[dict exists $req params]} { set d [dict merge $d [dict get $req params]] }
            dict set req all $d
            return $d
        }

        proc param {name {default ""}} { dict getdef [params] $name $default }

        proc cookies {} {
            set d {}
            foreach c [split [header cookie] ";"] {
                set i [string first = $c]
                if {$i < 0} continue
                set k [string trim [string range $c 0 $i-1]]
                set v [string trim [string range $c $i+1 end]]
                if {[string length $v] > 1 && [string match {"*"} $v]} { set v [string range $v 1 end-1] }
                if {![dict exists $d $k]} { dict set d $k $v }
            }
            return $d
        }

        proc cookie {name {default ""}} { dict getdef [cookies] $name $default }

        # setcookie NAME VALUE ?-maxage S? ?-path P? ?-domain D? ?-secure 0|1?
        # ?-httponly 0|1? ?-samesite Lax|Strict|None?: a header, name and
        # value, for an answer's headers (HttpOnly, SameSite=Lax by default)
        proc setcookie {name value args} {
            set o [dict merge {-path / -httponly 1 -samesite Lax -secure 0} $args]
            if {![regexp {^[!#$%&'*+.^_`|~0-9A-Za-z-]+$} $name]} { error "bad cookie name \"$name\"" }
            if {![regexp {^[\x21\x23-\x2b\x2d-\x3a\x3c-\x5b\x5d-\x7e]*$} $value]} {
                error "bad cookie value \"$value\" (urlencode it)"
            }
            set c "$name=$value"
            dict for {k v} $o {
                if {$k in {-path -domain -samesite} && [regexp {[;\x00-\x1f\x7f]} $v]} { error "bad cookie $k \"$v\"" }
                switch -- $k {
                    -path { if {$v ne ""} { append c "; Path=$v" } }
                    -domain { if {$v ne ""} { append c "; Domain=$v" } }
                    -maxage { append c "; Max-Age=[expr {int($v)}]" }
                    -secure { if {$v} { append c "; Secure" } }
                    -httponly { if {$v} { append c "; HttpOnly" } }
                    -samesite { if {$v ne ""} { append c "; SameSite=$v" } }
                    default { error "bad option \"$k\"" }
                }
            }
            list set-cookie $c
        }

        # multipart: the parts of a multipart/form-data body, a list of
        # dicts {name N filename F type T data BYTES}
        proc multipart {} {
            if {![regexp -nocase {^multipart/form-data\s*;.*boundary=(?:"([^"]+)"|([^;\s]+))} [header content-type] -> b1 b2]} {
                error "not multipart/form-data"
            }
            set delim "--$b1$b2"
            set data [body]
            set p [string first $delim $data]
            if {$p < 0} { error "multipart: no boundary" }
            set parts {}
            while {1} {
                incr p [string length $delim]
                if {[string range $data $p [expr {$p + 1}]] eq "--"} break
                set hs [string first "\r\n" $data $p]
                set he [string first "\r\n\r\n" $data $hs]
                if {$hs < 0 || $he < 0} { error "multipart: malformed part" }
                set part {name "" filename "" type text/plain}
                foreach line [split [string range $data [expr {$hs + 2}] [expr {$he - 1}]] \n] {
                    set i [string first : $line]
                    if {$i < 0} continue
                    set k [string tolower [string trim [string range $line 0 $i-1]]]
                    set v [encoding convertfrom -profile replace utf-8 [string trim [string range $line $i+1 end]]]
                    if {$k eq "content-type"} { dict set part type $v }
                    if {$k eq "content-disposition"} {
                        foreach a {name filename} {
                            set re [format {(?:^|;)\s*%s=(?:"((?:[^"\\]|\\.)*)"|([^;]*))} $a]
                            if {[regexp -nocase $re $v -> q u]} { dict set part $a [string trim [string map {\\\" \"} "$q$u"]] }
                        }
                    }
                }
                set ds [expr {$he + 4}]
                set p [string first "\r\n$delim" $data $ds]
                if {$p < 0} { error "multipart: unterminated part" }
                dict set part data [string range $data $ds [expr {$p - 1}]]
                lappend parts $part
                incr p 2
            }
            return $parts
        }

        # ---- routes

        # route METHOD PATTERN CMD: {*}CMD BODY answers METHOD (* any) on
        # the paths of PATTERN: /literal, /:name (a segment, see param),
        # /* (the rest, param *).  The first route that matches answers;
        # GET answers HEAD too; OPTIONS and 405 list what the path allows
        proc route {method pattern cmd} {
            variable routes
            lappend routes [list [string toupper $method] [lrange [split $pattern /] 1 end] $cmd]
        }

        proc Match {pat segs} {
            set p {}
            set i 0
            foreach ps $pat {
                if {$ps eq "*"} { dict set p * [join [lrange $segs $i end] /]; return [list 1 $p] }
                if {$i >= [llength $segs]} { return 0 }
                set s [lindex $segs $i]
                if {[string index $ps 0] eq ":"} {
                    if {$s eq ""} { return 0 }
                    dict set p [string range $ps 1 end] $s
                } elseif {$ps ne $s} {
                    return 0
                }
                incr i
            }
            if {$i != [llength $segs]} { return 0 }
            list 1 $p
        }

        proc Status {code} { list $code {content-type {text/plain; charset=utf-8}} "[Reason $code]\n" }

        proc dispatch {method target body} {
            variable routes; variable req; variable METHODS
            if {$target eq "*"} { return [list 204 [list allow [join $METHODS ", "]] ""] }
            set segs [segments]
            set allow {}
            foreach r $routes {
                lassign $r m pat cmd
                lassign [Match $pat $segs] ok params
                if {!$ok} continue
                if {$m eq $method || $m eq "*" || ($m eq "GET" && $method eq "HEAD")} {
                    dict set req params $params
                    return [uplevel #0 [list {*}$cmd $body]]
                }
                lappend allow $m
                if {$m eq "GET"} { lappend allow HEAD }
            }
            if {![llength $allow]} { return [Status 404] }
            set allow [join [lsort -unique [lappend allow OPTIONS]] ", "]
            if {$method eq "OPTIONS"} { return [list 204 [list allow $allow] ""] }
            list 405 [list allow $allow content-type {text/plain; charset=utf-8}] "[Reason 405]\n"
        }

        # the application: method, target, body (bytes) -> {status headers
        # body ?kind?} (see Build).  By default the routes answer
        proc handle {method target body} { dispatch $method $target $body }

        # static PREFIX DIR: the files of DIR under PREFIX (GET, HEAD), with
        # index.html for a directory; dotfiles, and paths that lead out of
        # DIR (.., symbolic links), are not found
        proc static {prefix dir} {
            set root [file dirname [file normalize [file join $dir __]]]
            route GET [string trimright $prefix /]/* [list ::httpd::Static $root]
        }

        proc Static {root body} {
            variable req
            set rel [dict get $req params *]
            set parts [split $rel /]
            foreach s $parts {
                if {[string index $s 0] eq "." || [regexp {[\\\x00]} $s]} { return [Status 404] }
            }
            set p [file join $root {*}$parts]
            if {[file isdirectory $p]} {
                set raw [lindex [Target] 0]
                if {[string index $raw end] ne "/"} { return [list 301 [list location $raw/] ""] }
                set p [file join $p index.html]
            }
            if {![file isfile $p] || ![file readable $p]} { return [Status 404] }
            set real [file dirname [file normalize [file join $p __]]]
            if {[string first $root/ $real] != 0} { return [Status 404] }
            list 200 {} $p file
        }

        # ---- websockets (RFC 6455)

        # websocket PATTERN CMD: GET on PATTERN upgrades to a websocket;
        # {*}CMD EVENT SOCK DATA gets the events open, text, binary (a
        # whole message) and close.  wssend SOCK DATA ?text|binary? and
        # wsclose SOCK ?CODE? ?REASON? answer
        proc websocket {pattern cmd} { route GET $pattern [list ::httpd::WsAccept $cmd] }

        proc WsAccept {cmd body} {
            variable req
            if {[method] ne "GET"} { return [Status 400] }
            if {[dict get $req version] ne "HTTP/1.1" || "websocket" ni [Tokens [header upgrade]]
                    || "upgrade" ni [Tokens [header connection]]} {
                return [list 426 {upgrade websocket content-type {text/plain; charset=utf-8}} "[Reason 426]\n"]
            }
            if {[header sec-websocket-version] ne "13"} {
                return [list 426 {sec-websocket-version 13 content-type {text/plain; charset=utf-8}} "[Reason 426]\n"]
            }
            set key [header sec-websocket-key]
            if {[catch {binary decode base64 -strict $key} k] || [string length $k] != 16} { return [Status 400] }
            if {[catch {package require sha1}]} { return [Status 501] }
            set acc [binary encode base64 [sha1::sha1 -bin "${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11"]]
            list 101 [list sec-websocket-accept $acc] $cmd upgrade
        }

        proc WsOpen {sock cmd} {
            variable conn; variable dl; variable now; variable WSIDLEMS
            array set conn [list $sock,ws $cmd $sock,rh ::httpd::wsreadable $sock,wsopen 1 \
                $sock,wsop 0 $sock,wsmsg {} $sock,wsclosing 0 $sock,wsping 0]
            if {$conn($sock,out) eq ""} { set dl($sock) [expr {$now + $WSIDLEMS}] }
            if {[catch {{*}$cmd open $sock ""} e]} { puts stderr "httpd: websocket: $e" }
        }

        # frames on a websocket
        tjit::proc wsreadable {sock} {
            variable conn; variable inbuf; variable inused; variable dl; variable now
            variable WSBUF; variable WSIDLEMS
            if {![info exists inused($sock)]} return
            set buf $inbuf($sock); set inbuf($sock) {}
            if {[vec len $buf] < $WSBUF} { vec resize buf $WSBUF }
            set used $inused($sock)
            set k 0
            if {$used < $WSBUF} {
                if {[catch {recv $sock buf $used [expr {$WSBUF - $used}] -dontwait} k] || $k == 0} { drop $sock; return }
                if {$k > 0} { incr used $k }
            }
            set pos 0
            set more 1
            set conn($sock,busy) 1
            while {$more && $conn($sock,wsclosing) != 2} {
                set f [wsFrame $buf $pos $used]
                set np [lindex $f 0]
                if {$np == 0} {
                    if {$pos == 0 && $used == $WSBUF} { WsFail $sock 1009 }
                    break
                }
                if {$np < 0} { WsFail $sock [expr {-$np}]; break }
                set pos $np
                set more [WsIn $sock [lindex $f 1] [lindex $f 2] [lindex $f 3]]
                if {![info exists inused($sock)]} return
            }
            if {![info exists inused($sock)]} return
            set conn($sock,busy) 0
            if {$pos > 0} {
                set rest [expr {$used - $pos}]
                for {set i 0} {$i < $rest} {incr i} { vec set buf $i [vec get $buf [expr {$pos + $i}]] }
                set used $rest
            }
            set inbuf($sock) $buf; set inused($sock) $used
            if {$conn($sock,wsdead)} { drop $sock; return }
            if {$conn($sock,wsclosing) == 2} {
                if {$conn($sock,out) eq ""} { linger $sock } else { set conn($sock,closing) 1 }
                return
            }
            if {$k > 0 && !$conn($sock,wsclosing) && $conn($sock,out) eq ""} {
                set dl($sock) [expr {$now + $WSIDLEMS}]
                set conn($sock,wsping) 0
            }
        }

        # a frame at p in buf[0, used): {NEXT FIN OPCODE PAYLOAD} (payload
        # unmasked), {0} not complete, {-CODE} a protocol error to close with
        tjit::proc wsFrame {buf p:int used:int} {
            variable WSBUF
            if {$used - $p < 2} { return {0} }
            set b0 [vec get $buf $p]
            set b1 [vec get $buf [expr {$p + 1}]]
            # no extension was agreed (RSV bits); a client masks its frames
            if {$b0 & 112} { return {-1002} }
            if {!($b1 & 128)} { return {-1002} }
            set len [expr {$b1 & 127}]
            set q [expr {$p + 2}]
            if {$len == 126} {
                if {$used - $q < 2} { return {0} }
                set len [expr {([vec get $buf $q] << 8) | [vec get $buf [expr {$q + 1}]]}]
                incr q 2
            } elseif {$len == 127} {
                if {$used - $q < 8} { return {0} }
                if {[vec get $buf $q] & 128} { return {-1009} }
                set len 0
                for {set i 0} {$i < 8} {incr i} { set len [expr {($len << 8) | [vec get $buf [expr {$q + $i}]]}] }
                incr q 8
            }
            if {$len > $WSBUF - 14} { return {-1009} }
            if {$used - $q < 4 + $len} { return {0} }
            set m $q
            incr q 4
            set pl [vec new byte $len]
            for {set i 0} {$i < $len} {incr i} {
                vec set pl $i [expr {[vec get $buf [expr {$q + $i}]] ^ [vec get $buf [expr {$m + ($i & 3)}]]}]
            }
            list [expr {$q + $len}] [expr {$b0 >> 7}] [expr {$b0 & 15}] [vec bytes $pl]
        }

        # a frame received: 1 go on, 0 stop reading
        proc WsIn {sock fin op data} {
            variable conn; variable WSMSG
            if {$op >= 8} {
                # control frames: whole, short
                if {!$fin || [string length $data] > 125} { WsFail $sock 1002; return 0 }
                switch -- $op {
                    8 {
                        # a close: answered with a close, then the connection ends
                        if {$conn($sock,wsclosing) == 0} { WsOut $sock [WsFrame 8 [string range $data 0 1]] }
                        set conn($sock,wsclosing) 2
                        return 0
                    }
                    9 { WsOut $sock [WsFrame 10 $data]; return 1 }
                    10 { return 1 }
                }
                WsFail $sock 1002
                return 0
            }
            if {$conn($sock,wsclosing)} { return 1 }
            if {$op == 0} {
                if {!$conn($sock,wsop)} { WsFail $sock 1002; return 0 }
                append conn($sock,wsmsg) $data
            } elseif {$op == 1 || $op == 2} {
                if {$conn($sock,wsop)} { WsFail $sock 1002; return 0 }
                set conn($sock,wsop) $op
                set conn($sock,wsmsg) $data
            } else {
                WsFail $sock 1002
                return 0
            }
            if {[string length $conn($sock,wsmsg)] > $WSMSG} { WsFail $sock 1009; return 0 }
            if {!$fin} { return 1 }
            set op $conn($sock,wsop)
            set msg $conn($sock,wsmsg)
            set conn($sock,wsop) 0
            set conn($sock,wsmsg) {}
            set ev binary
            if {$op == 1} {
                if {[catch {encoding convertfrom -profile strict utf-8 $msg} msg]} { WsFail $sock 1007; return 0 }
                set ev text
            }
            if {[catch {{*}$conn($sock,ws) $ev $sock $msg} e]} {
                puts stderr "httpd: websocket: $e"
                WsFail $sock 1011
                return 0
            }
            expr {[info exists conn($sock,ip)] && $conn($sock,wsclosing) != 2}
        }

        # a protocol error: a close with code, then the connection ends
        proc WsFail {sock code} {
            variable conn
            if {![info exists conn($sock,ip)]} return
            if {$conn($sock,wsclosing) == 0} { WsOut $sock [WsFrame 8 [binary format S $code]] }
            set conn($sock,wsclosing) 2
            if {!$conn($sock,busy) && [info exists conn($sock,ip)]} {
                if {$conn($sock,out) eq ""} { linger $sock } else { set conn($sock,closing) 1 }
            }
        }

        proc WsFrame {op data} {
            set n [string length $data]
            set b0 [expr {0x80 | $op}]
            if {$n < 126} {
                set h [binary format cc $b0 $n]
            } elseif {$n < 65536} {
                set h [binary format ccS $b0 126 $n]
            } else {
                set h [binary format ccW $b0 127 $n]
            }
            return $h$data
        }

        # frames out, after what is waiting if anything is
        proc WsOut {sock data} {
            variable conn
            if {![info exists conn($sock,ip)] || $conn($sock,linger)} { return 0 }
            if {$conn($sock,out) ne ""} { append conn($sock,out) $data; return 1 }
            if {[out $sock $data 1 ""] == -1} {
                if {$conn($sock,busy)} { set conn($sock,wsdead) 1 } else { drop $sock }
                return 0
            }
            return 1
        }

        proc wssend {sock data {type text}} {
            variable conn
            if {![info exists conn($sock,ip)] || $conn($sock,ws) eq "" || $conn($sock,wsclosing)} { return 0 }
            if {$type eq "text"} {
                WsOut $sock [WsFrame 1 [encoding convertto utf-8 $data]]
            } else {
                WsOut $sock [WsFrame 2 $data]
            }
        }

        # close: our close frame, then the client's is awaited (2 s)
        proc wsclose {sock {code 1000} {reason ""}} {
            variable conn; variable dl; variable now
            if {![info exists conn($sock,ip)] || $conn($sock,ws) eq "" || $conn($sock,wsclosing)} return
            set conn($sock,wsclosing) 1
            WsOut $sock [WsFrame 8 [binary format S $code][string range [encoding convertto utf-8 $reason] 0 122]]
            if {[info exists conn($sock,ip)] && $conn($sock,out) eq ""} { set dl($sock) [expr {$now + 2000}] }
        }
    }

    # ---- the application.  A route's command gets the body (bytes) and
    # returns {status headers body ?kind?}: kind "" (text, sent as UTF-8),
    # binary, file (body: a path), stream (body: a command, called with
    # "next" for the next bytes, "" at the end, or "abort").  Helpers:
    # header, headers, method, target, path, query, param, params, cookie,
    # setcookie, body, bodyfile (a large body's file), multipart, remote
    namespace eval ::app {
        namespace import ::httpd::*

        # GET /: hello, the request line and the user agent
        proc hello {body} {
            set text "hello\n[method] [target]\n"
            set ua [header user-agent]
            if {$ua ne ""} { append text "user-agent: $ua\n" }
            list 200 {content-type {text/plain; charset=utf-8}} $text
        }
        route GET / ::app::hello

        # GET /hello/NAME
        proc greet {body} { list 200 {content-type {text/plain; charset=utf-8}} "hello, [param name]\n" }
        route GET /hello/:name ::app::greet

        # POST /echo: the parameters (query, form) and the body's size; a
        # cookie counts the visits
        proc echo {body} {
            set n [cookie visits 0]
            set n [expr {[string is integer -strict $n] ? $n + 1 : 1}]
            set text "params: [params]\nbody: [string length [body]] bytes\nvisits: $n\n"
            list 200 [list content-type {text/plain; charset=utf-8} {*}[setcookie visits $n -maxage 3600]] $text
        }
        route POST /echo ::app::echo

        # GET /count/N: N lines, streamed (chunked) from a coroutine
        proc count {body} {
            set n [param n]
            if {![string is integer -strict $n] || $n < 0 || $n > 1000000} {
                return [list 400 {content-type text/plain} "bad count\n"]
            }
            set co ::app::stream[incr ::app::streams]
            coroutine $co ::app::Counter $n
            list 200 {content-type {text/plain; charset=utf-8}} $co stream
        }
        proc Counter {n} {
            yield
            for {set i 1} {$i <= $n} {incr i} {
                if {[yield "line $i\n"] eq "abort"} return
            }
            return ""
        }
        route GET /count/:n ::app::count

        # /ws: a websocket that echoes what it gets
        proc wsecho {event sock data} {
            if {$event in {text binary}} { wssend $sock $data $event }
        }
        websocket /ws ::app::wsecho

        # -root DIR: its files under /static/
        if {[dict get $::cfg root] ne ""} { static /static [dict get $::cfg root] }
        # -app FILE: more routes
        if {[dict get $::cfg app] ne ""} { source [dict get $::cfg app] }
    }

    # the access log, one channel per thread (append: lines stay whole)
    set lf [dict get $::cfg log]
    if {$lf eq "-"} {
        set ::httpd::logch stdout
    } elseif {$lf ne ""} {
        set ::httpd::logch [open $lf {WRONLY APPEND CREAT}]
    }
    if {$::httpd::logch ne ""} { chan configure $::httpd::logch -buffering line -encoding iso8859-1 }

    # compile now (or from the cache), not on this thread's first request
    tjit::compile
    ::httpd::sweep
    # a burst of connections waits in the kernel until accepted: a large
    # queue (the default is small: at 1024 at once, a quarter timed out)
    set ::httpd::listener [socket -server ::httpd::adopt -reuseport 1 -backlog 4096 [dict get $::cfg port]]
    vwait ::httpd::stop
    if {$::httpd::logch ni {"" stdout}} { close $::httpd::logch }
}

# ---- options: ?port? ?threads? then -option value
set cfg [dict create port 8080 threads 4 root "" app "" log "" maxconn 10000 maxperip 1024 \
    maxbody 67108864 console 0 grace 10000]
set args $argv
foreach k {port threads} {
    if {[llength $args] && [string index [lindex $args 0] 0] ne "-"} {
        dict set cfg $k [lindex $args 0]
        set args [lrange $args 1 end]
    }
}
if {[llength $args] % 2} { set args [list -usage {}] }
foreach {k v} $args {
    if {[string index $k 0] ne "-" || ![dict exists $cfg [string range $k 1 end]]} {
        puts stderr "usage: [file tail [info script]] ?port? ?threads? ?-[join [dict keys $cfg] { value? ?-}] value?"
        exit 2
    }
    dict set cfg [string range $k 1 end] $v
}
foreach k {root app} {
    if {[dict get $cfg $k] ne ""} { dict set cfg $k [file normalize [dict get $cfg $k]] }
}

set lib [file normalize [file join [file dirname [info script]] .. lib]]
tsv::set httpd conns 0
set script [string map [list @LIB@ [list $lib] @CFG@ [list $cfg]] $worker]
set tids {}
for {set i 0} {$i < [dict get $cfg threads]} {incr i} {
    lappend tids [thread::create -joinable $script]
}
puts "httpd: http://localhost:[dict get $cfg port]/ ([dict get $cfg threads] threads)"

# -console 1: "quit" on stdin stops the server (answers under way are
# finished, for -grace ms at most)
if {[dict get $cfg console]} {
    chan configure stdin -blocking 0
    chan event stdin readable {
        if {[gets stdin line] >= 0} {
            if {[string trim $line] eq "quit"} { set ::quit 1 }
        } elseif {[eof stdin]} {
            chan event stdin readable {}
        }
    }
}
vwait ::quit
puts "httpd: stopping"
foreach t $tids { thread::send -async $t [list ::httpd::shutdown [dict get $cfg grace]] }
foreach t $tids { thread::join $t }
puts "httpd: stopped"
