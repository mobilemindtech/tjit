# Calling Tcl and the tjit::tcl hatch

## Calls out to Tcl

When compiled code meets a command it doesn't translate, it calls the Tcl
command:

```tcl
tjit::proc words {text} {
    set n 0
    foreach w [split $text] { if {$w ne ""} { incr n } }
    puts "found $n words"
    return $n
}
tjit::report words
;# module :: return int
;# calls {{line 3 kind tcl command split} {line 4 kind tcl command puts}}
;# escapes 2
```

Each entry of `calls` is a place where the compiled code leaves native code:

- `kind direct`: a call to a `tjit::proc` in the same module, a plain C call.
- `kind module`: a call to a `tjit::proc` in another module, through its Tcl
  command.
- `kind tcl`: a call to a Tcl command.

A call out costs about as much as the same call in the interpreter. One
call before or after a loop doesn't matter. A call in the middle of the hot
loop limits the speedup to what the rest of the loop gains. Use
`tjit::report` to find these calls, and `-strict` to make sure a procedure
has none.

Commands are resolved the way Tcl resolves them, in the procedure's
namespace, at the time of the call. Redefining a command that compiled code
calls takes effect immediately.

## Variables passed by name

Many commands take a variable *name* and read or write it in the caller's
frame: `scan`, `regexp` with match variables, `gets`, `binary scan`,
`incr`/`lappend` on a name, or your own procs using `upvar`. A compiled
procedure keeps its locals in C variables, not in a Tcl frame, so the
compiler **mirrors** them:

1. It pushes a temporary Tcl call frame in the procedure's namespace.
2. It moves the named locals into that frame. The values are moved, not
   copied, so `upvar` + `lappend` or `dict set` in the callee modifies them
   in place, as in Tcl.
3. It runs the command.
4. It reads the variables back, including variables the command created or
   unset, and also after an error.

`binary scan` with literal variable names skips the mirroring: the
compiler scans in C and sets the locals (with a format known at compile
time, straight from the bytes into typed locals). `regexp` and `regsub`
skip it when their options and variable names are literal and the names
are plain locals: the compiler calls the
value form (`regexp -inline ...`, or `regsub` without the variable name)
with no frame, and sets the locals from the result. For `regsub` this needs
its count to be unused (the usual `regsub ... line` statement).

Commands whose variable names are computed (`set $name`, `eval $script`,
`subst $text`, `expr $e`) mirror **all** locals, because any of them could
be named. This is correct but slower, and it forces those locals to be
generic Tcl values in that procedure. `dict with` also names variables at
run time (the keys of the dict), but it needs no frame: each key is
matched against the names of the locals; every named local becomes a
generic Tcl value in that procedure.

A `tjit::proc` that links a parameter into its caller's frame
(`upvar 1 $name v`), called from another `tjit::proc` of the same module,
needs no frame either: the caller passes where its variable lives (its C
local, or the name of a Tcl variable), and the callee reads and writes it
directly. The callee must use the parameter only as the name to link
(no `uplevel`, no computed names, no `tailcall`).

## tailcall

`tailcall cmd ?arg ...?` works as in Tcl: the procedure ends, and `cmd`
runs in its caller's frame, resolved in the procedure's namespace. Its
result is the procedure's result.

- **A tailcall of the procedure itself** is a jump back to its start, with
  every local unset as in a new call. A tail-recursive loop runs at native
  speed and in constant stack:

  ```tcl
  tjit::proc count {n:int acc:int} int {
      if {$n == 0} { return $acc }
      tailcall count [expr {$n - 1}] [expr {$acc + 1}]
  }
  count 1000000 0   ;# 2.7 ms; interpreted, 1.1 s
  ```

- **A tailcall of any other command** runs after the procedure has
  returned, so a chain of tailcalls between procedures (a state machine,
  mutual recursion) also runs in constant stack. The chain has no length
  limit, as in Tcl.
- `tailcall` inside `catch` or `try` is refused.

## The tjit::tcl hatch

```
tjit::tcl ?varNames? script
```

`tjit::tcl` runs a fragment **interpreted** in the middle of a compiled
procedure. Use it for the few things the compiler refuses, without moving
the code to a separate proc:

```tcl
tjit::proc histogram {s} {
    set n [string length $s]          ;# compiled
    tjit::tcl {s count} {              ;# interpreted
        foreach c [split $s ""] { incr tmp($c) }
        set count [array size tmp]
    }
    list $n $count                    ;# compiled, sees the new count
}
histogram hello   ;# 5 4
```

- The locals in `varNames` (by default, every local named in the script
  text) are mirrored into the frame the script runs in, and their final
  values come back. Variables the script creates and that are not locals of
  the procedure, such as `tmp` above, are discarded.
- The result is the script's result, and errors propagate with the script's
  message and `errorCode`.
- `return`, `break`, and `continue` inside the script are errors
  (`TJIT ESCAPECODE`): they would only affect a throwaway frame.
- With a computed script, `varNames` is required.
- Outside a `tjit::proc`, or when the code runs interpreted, `tjit::tcl` just
  runs the script in the caller's frame. The code means the same thing
  either way.
