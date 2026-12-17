/* jtmir.c -- the MIR backend of tjit
 *
 * Compiles the C that tjit generates, in process, with the C compiler
 * (c2mir) and the code generator of MIR (https://github.com/vnmakarov/mir,
 * MIT), and binds the entry points as Tcl commands.
 *
 *   jtmir::compile code ?-O level? ?-lazy bool? ?-peephole bool? ?-big insns?  -> handle
 *   jtmir::compile code ... -async cmdPrefix
 *                                    compiled and generated (all of it) in a
 *                                    thread of its own; then, in this thread's
 *                                    event loop: {*}cmdPrefix ok handle mir
 *                                    or {*}cmdPrefix error message {}
 *   jtmir::bind cmdName handle symbol
 *   jtmir::release handle
 *   jtmir::dump code                 MIR of code (after the jump peephole)
 *   jtmir::info                      {units N peepholes N}
 *   jtmir::memtime script ?count?    time plus allocations (tjit::memtime)
 *   jtmir::perfmap ?bool?            write /tmp/perf-PID.map (Linux perf)
 *   jtmir::dlopen path               load a shared library -> handle (FFI)
 *   jtmir::dlsym handle name         address of a symbol in it (FFI)
 *
 * A unit is one MIR context: the compiled module and its machine code. It
 * lives while its handle or any command bound to it exists; the last
 * reference frees it.  Handles are per interpreter; a unit belongs to the
 * thread of its interpreter.
 *
 * Externals of the generated code are resolved from a fixed table
 * (rt_syms.h): the Tcl API from the stub table, libm, and the runtime
 * helpers of ../lib/rt_impl.c, which are compiled into this library.
 */
#include <tcl.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "mir.h"
#if defined(__GLIBC__)
#include <malloc.h>
#endif
#if !defined(_WIN32)
#include <dlfcn.h>
#include <unistd.h>
#else
#include <windows.h>
#endif

/* a FILE whose output ends up in a malloc'd buffer: open_memstream, or a
 * temporary file read back on close where there is none (Windows) */
static FILE *MemOpen(char **buf, size_t *len) {
#if defined(_WIN32)
    *buf = NULL; *len = 0;
    return tmpfile();
#else
    return open_memstream(buf, len);
#endif
}
static void MemClose(FILE *f, char **buf, size_t *len) {
#if defined(_WIN32)
    long n;
    fflush(f);
    fseek(f, 0, SEEK_END);
    n = ftell(f);
    rewind(f);
    *buf = malloc((size_t)(n > 0 ? n : 0) + 1);
    *len = n > 0 ? fread(*buf, 1, (size_t)n, f) : 0;
    (*buf)[*len] = 0;
    fclose(f);
#else
    (void)buf; (void)len;
    fclose(f);
#endif
}
#include "mir-gen.h"
#include "c2mir/c2mir.h"

/* the runtime helpers (rt_impl.c, compiled into this library) */
#define JT_FN extern
#define JT_DATA extern
#define JT_AOT
#include "rt.h"

#define PACKAGE_NAME "jtmir"
#define PACKAGE_VERSION "0.1"

/* ---------------------------------------------------------------- symbols */

static Tcl_HashTable syms;                  /* name -> address, read-only after init */
static int symsReady = 0;
TCL_DECLARE_MUTEX(symsMutex)

static void InitSyms(void) {
    int isNew;
    Tcl_MutexLock(&symsMutex);
    if (!symsReady) {
        Tcl_InitHashTable(&syms, TCL_STRING_KEYS);
#define JT_STUB(name, field) Tcl_SetHashValue(Tcl_CreateHashEntry(&syms, #name, &isNew), (void *)tclStubsPtr->field);
#define JT_SYM(name) Tcl_SetHashValue(Tcl_CreateHashEntry(&syms, #name, &isNew), (void *)&name);
#include "rt_syms.h"
#undef JT_STUB
#undef JT_SYM
        symsReady = 1;
    }
    Tcl_MutexUnlock(&symsMutex);
}

/* per-thread compile state: MIR's error callback has no user data */
typedef struct {
    jmp_buf jmp;
    char msg[1024];
    Tcl_Obj *missing;           /* unresolved symbols of the current link */
    FILE *mf;                   /* c2mir diagnostics of the current compile */
    char *msgs;
    size_t msgLen;
    int levelsReady;
    Tcl_HashTable levels;       /* MIR_context_t -> Level*, units of this thread */
    unsigned char *wb;          /* binary MIR being written (-mirout) */
    size_t wn, wcap;
    const unsigned char *rb;    /* binary MIR being read (-mir) */
    size_t rn, rpos;
    Tcl_Obj *externs;           /* name -> address of the current link (-externs) */
} ThreadState;
static Tcl_ThreadDataKey stateKey;
static ThreadState *State(void) {
    return (ThreadState *)Tcl_GetThreadData(&stateKey, sizeof(ThreadState));
}

static MIR_NO_RETURN void OnMirError(MIR_error_type_t type, const char *fmt, ...) {
    ThreadState *ts = State();
    va_list ap;
    (void)type;
    va_start(ap, fmt);
    vsnprintf(ts->msg, sizeof ts->msg, fmt, ap);
    va_end(ap);
    longjmp(ts->jmp, 1);
}

static void *Resolve(const char *name) {
    Tcl_HashEntry *e = Tcl_FindHashEntry(&syms, name);
    if (e) return Tcl_GetHashValue(e);
    if (State()->externs) {
        /* C functions of other libraries (tjit::ffi::func): addresses from dlsym */
        Tcl_Obj *k = Tcl_NewStringObj(name, -1), *v = NULL;
        Tcl_WideInt a;
        Tcl_IncrRefCount(k);
        Tcl_DictObjGet(NULL, State()->externs, k, &v);
        Tcl_DecrRefCount(k);
        if (v && Tcl_GetWideIntFromObj(NULL, v, &a) == TCL_OK) return (void *)(intptr_t)a;
    }
    if (State()->missing) Tcl_ListObjAppendElement(NULL, State()->missing, Tcl_NewStringObj(name, -1));
    return NULL;
}

/* ---------------------------------------------------------------- per-function level
 * The optimizing passes of the MIR generator grow faster than linearly with
 * the size of a function: a 30000-instruction function (tcllib's MD5Hash,
 * fully unrolled) takes 7 s at -O2 and 1.5 s at -O1.  A function above `big`
 * instructions is generated at -O1 at most.  The level is chosen when the
 * function is generated (on its first call, when lazy). */
typedef struct { int level, big; Tcl_Obj *names; } Level;

/* perf map (/tmp/perf-PID.map): one line per generated function, "start
 * size name", for Linux perf to name JIT code.  names: C function name ->
 * the name to show (jtmir::compile -names); the size is how far the code
 * holder's free pointer moved past the function's code */
static FILE *perfMap;
TCL_DECLARE_MUTEX(perfLock)

static void PerfEntry(MIR_context_t ctx, MIR_item_t item, Tcl_Obj *names) {
    const char *cn = item->u.func->name, *shown = cn;
    uint8_t *start = item->u.func->machine_code, *end;
    Tcl_Obj *v = NULL, *k;
    size_t size;
    if (!perfMap || !start) return;
    end = _MIR_get_new_code_addr(ctx, 0);
    size = end > start && (size_t)(end - start) < ((size_t)1 << 24) ? (size_t)(end - start) : 64;
    if (names) {
        k = Tcl_NewStringObj(cn, -1);
        Tcl_IncrRefCount(k);
        if (Tcl_DictObjGet(NULL, names, k, &v) == TCL_OK && v) shown = Tcl_GetString(v);
        Tcl_DecrRefCount(k);
    }
    Tcl_MutexLock(&perfLock);
    if (perfMap) {
        fprintf(perfMap, "%lx %lx %s%s\n", (unsigned long)(uintptr_t)start, (unsigned long)size,
                v ? "" : "jtmir:", shown);
        fflush(perfMap);
    }
    Tcl_MutexUnlock(&perfLock);
}

static Tcl_HashTable *Levels(void) {
    ThreadState *ts = State();
    if (!ts->levelsReady) { Tcl_InitHashTable(&ts->levels, TCL_ONE_WORD_KEYS); ts->levelsReady = 1; }
    return &ts->levels;
}

static void ForgetLevel(MIR_context_t ctx) {
    Tcl_HashEntry *e = Tcl_FindHashEntry(Levels(), (char *)ctx);
    if (e) {
        Level *l = Tcl_GetHashValue(e);
        if (l->names) Tcl_DecrRefCount(l->names);
        Tcl_Free(l);
        Tcl_DeleteHashEntry(e);
    }
}

static void *GenSized(MIR_context_t ctx, MIR_item_t item) {
    Tcl_HashEntry *e = Tcl_FindHashEntry(Levels(), (char *)ctx);
    int level = 2;
    Tcl_Obj *names = NULL;
    if (e) {
        Level *l = Tcl_GetHashValue(e);
        long n = 0;
        MIR_insn_t i;
        level = l->level;
        names = l->names;
        if (level > 1 && l->big > 0) {
            for (i = DLIST_HEAD(MIR_insn_t, item->u.func->insns); i != NULL && n <= l->big; i = DLIST_NEXT(MIR_insn_t, i)) n++;
            if (n > l->big) level = 1;
        }
    }
    MIR_gen_set_optimize_level(ctx, (unsigned)level);
    MIR_gen(ctx, item);
    PerfEntry(ctx, item, names);
    return item->u.func->machine_code;
}

static void LazySized(MIR_context_t ctx, MIR_item_t item) {
    if (item == NULL) return;
    _MIR_redirect_thunk(ctx, item->addr, _MIR_get_wrapper(ctx, item, GenSized));
}

static void EagerSized(MIR_context_t ctx, MIR_item_t item) {
    if (item == NULL) MIR_set_gen_interface(ctx, NULL); else GenSized(ctx, item);
}

/* ---------------------------------------------------------------- units */

typedef struct Unit {
    MIR_context_t ctx;
    int refs;
} Unit;

typedef struct {
    Tcl_HashTable units;        /* handle -> Unit* */
    int seq;
    long peepholes;             /* statistics */
} InterpData;

static void UnitUnref(Unit *u) {
    if (--u->refs > 0) return;
    ForgetLevel(u->ctx);
    MIR_gen_finish(u->ctx);
    MIR_finish(u->ctx);
    Tcl_Free(u);
}

static void InterpDeleted(void *cd, Tcl_Interp *interp) {
    InterpData *d = cd;
    Tcl_HashSearch s;
    Tcl_HashEntry *e;
    (void)interp;
    for (e = Tcl_FirstHashEntry(&d->units, &s); e != NULL; e = Tcl_NextHashEntry(&s))
        UnitUnref(Tcl_GetHashValue(e));
    Tcl_DeleteHashTable(&d->units);
    Tcl_Free(d);
}

/* ---------------------------------------------------------------- jump peephole
 * c2mir compiles `if (c) goto L;` as a branch around a jump:
 *     b<!c> Lskip; [labels]; jmp L; [dead code]; Lskip:
 * and the MIR generator keeps the extra jump.  Generated jit code is made of
 * such gotos, so they become a direct branch, b<c> L.  Only integer branches
 * are inverted (a floating-point comparison is not invertible with NaN), and
 * only when the labels between the branch and the jump have no other
 * references. */
static MIR_insn_code_t InvertBranch(MIR_insn_code_t c) {
    static const MIR_insn_code_t pairs[][2] = {
        {MIR_BT, MIR_BF}, {MIR_BTS, MIR_BFS}, {MIR_BEQ, MIR_BNE}, {MIR_BEQS, MIR_BNES},
        {MIR_BLT, MIR_BGE}, {MIR_BLTS, MIR_BGES}, {MIR_UBLT, MIR_UBGE}, {MIR_UBLTS, MIR_UBGES},
        {MIR_BLE, MIR_BGT}, {MIR_BLES, MIR_BGTS}, {MIR_UBLE, MIR_UBGT}, {MIR_UBLES, MIR_UBGTS},
        {MIR_BO, MIR_BNO}, {MIR_UBO, MIR_UBNO}};
    size_t k;
    for (k = 0; k < sizeof pairs / sizeof pairs[0]; k++) {
        if (pairs[k][0] == c) return pairs[k][1];
        if (pairs[k][1] == c) return pairs[k][0];
    }
    return MIR_INSN_BOUND;
}
static void LabelRefs(MIR_context_t ctx, MIR_item_t f, Tcl_HashTable *refs) {
    MIR_insn_t in;
    size_t k, n;
    int isNew;
    for (in = DLIST_HEAD(MIR_insn_t, f->u.func->insns); in != NULL; in = DLIST_NEXT(MIR_insn_t, in)) {
        n = MIR_insn_nops(ctx, in);
        for (k = 0; k < n; k++) {
            if (in->ops[k].mode == MIR_OP_LABEL) {
                Tcl_HashEntry *e = Tcl_CreateHashEntry(refs, (char *)in->ops[k].u.label, &isNew);
                Tcl_SetHashValue(e, (void *)((isNew ? 0 : (intptr_t)Tcl_GetHashValue(e)) + 1));
            }
        }
    }
}
static int Referenced(Tcl_HashTable *refs, MIR_insn_t label) {
    Tcl_HashEntry *e = Tcl_FindHashEntry(refs, (char *)label);
    return e && (intptr_t)Tcl_GetHashValue(e) > 0;
}
/* returns the number of rewritten branches */
static long JumpPeephole(MIR_context_t ctx) {
    MIR_module_t m;
    MIR_item_t f;
    long count = 0;
    for (m = DLIST_HEAD(MIR_module_t, *MIR_get_module_list(ctx)); m != NULL; m = DLIST_NEXT(MIR_module_t, m)) {
        for (f = DLIST_HEAD(MIR_item_t, m->items); f != NULL; f = DLIST_NEXT(MIR_item_t, f)) {
            Tcl_HashTable refs;
            MIR_insn_t in, nx;
            if (f->item_type != MIR_func_item) continue;
            Tcl_InitHashTable(&refs, TCL_ONE_WORD_KEYS);
            LabelRefs(ctx, f, &refs);
            for (in = DLIST_HEAD(MIR_insn_t, f->u.func->insns); in != NULL; in = nx) {
                MIR_insn_t j, k, skip, target;
                MIR_insn_code_t inv;
                int ok = 1, sawLabel = 0, found = 0;
                nx = DLIST_NEXT(MIR_insn_t, in);
                if (!MIR_int_branch_code_p(in->code) || in->ops[0].mode != MIR_OP_LABEL) continue;
                if ((inv = InvertBranch(in->code)) == MIR_INSN_BOUND) continue;
                skip = in->ops[0].u.label;
                for (j = nx; j != NULL && j->code == MIR_LABEL; j = DLIST_NEXT(MIR_insn_t, j))
                    if (Referenced(&refs, j)) { ok = 0; break; }
                if (!ok || j == NULL || j->code != MIR_JMP || j->ops[0].mode != MIR_OP_LABEL) continue;
                target = j->ops[0].u.label;
                for (k = DLIST_NEXT(MIR_insn_t, j); k != NULL; k = DLIST_NEXT(MIR_insn_t, k)) {
                    if (k->code == MIR_LABEL) { if (k == skip) { found = 1; break; } sawLabel = 1; continue; }
                    if (sawLabel) break;          /* reachable code before skip */
                }
                if (!found) continue;
                {
                    Tcl_HashEntry *e = Tcl_FindHashEntry(&refs, (char *)skip);
                    if (e) Tcl_SetHashValue(e, (void *)((intptr_t)Tcl_GetHashValue(e) - 1));
                }
                in->code = inv;
                in->ops[0] = MIR_new_label_op(ctx, target);
                while ((k = DLIST_NEXT(MIR_insn_t, in)) != j) MIR_remove_insn(ctx, f, k);
                MIR_remove_insn(ctx, f, j);
                nx = DLIST_NEXT(MIR_insn_t, in);
                count++;
            }
            Tcl_DeleteHashTable(&refs);
        }
    }
    return count;
}

/* ---------------------------------------------------------------- compile */

typedef struct { const char *s; } Src;
static int GetC(void *d) {
    Src *src = d;
    unsigned char c = (unsigned char)*src->s;
    if (!c) return EOF;
    src->s++;
    return c;
}

/* c2mir diagnostics ("cdef:LINE:COL: text"), each followed by its source
 * line and a caret */
static Tcl_Obj *Diagnostics(const char *msgs, const char *code) {
    Tcl_Obj *r = Tcl_NewObj();
    const char *p = msgs;
    while (p && *p) {
        const char *eol = strchr(p, '\n');
        size_t len = eol ? (size_t)(eol - p) : strlen(p);
        int line, col;
        Tcl_AppendToObj(r, p, (Tcl_Size)len);
        Tcl_AppendToObj(r, "\n", 1);
        if (sscanf(p, "cdef:%d:%d:", &line, &col) == 2 && line > 0) {
            const char *s = code, *e;
            int l;
            for (l = 1; l < line && s; l++) { s = strchr(s, '\n'); if (s) s++; }
            if (s) {
                e = strchr(s, '\n');
                Tcl_AppendToObj(r, "    ", 4);
                Tcl_AppendToObj(r, s, e ? (Tcl_Size)(e - s) : -1);
                Tcl_AppendPrintfToObj(r, "\n    %*s^\n", col > 0 ? col - 1 : 0, "");
            }
        }
        p = eol ? eol + 1 : NULL;
    }
    return r;
}

/* compile code into a MIR context with its modules generated and linked;
 * NULL with an error in interp */
/* binary MIR to and from memory (MIR's io callbacks have no user data) */
static int MirWriter(MIR_context_t ctx, uint8_t byte) {
    ThreadState *ts = State();
    if (ts->wn == ts->wcap) {
        ts->wcap = ts->wcap ? 2 * ts->wcap : 65536;
        ts->wb = Tcl_Realloc(ts->wb, ts->wcap);
    }
    ts->wb[ts->wn++] = byte;
    return 1;
}
static int MirReader(MIR_context_t ctx) {
    ThreadState *ts = State();
    return ts->rpos < ts->rn ? ts->rb[ts->rpos++] : EOF;
}

/* code is C, or binary MIR (mirLen >= 0) as -mirout produced it; with
 * mirOut, the binary MIR of the compiled C (after the peephole) is returned
 * there, for a cache */
static MIR_context_t Compile(Tcl_Interp *interp, const char *code, Tcl_Size mirLen, Tcl_Obj **mirOut,
                             int level, int lazy, int peephole, int big, long *peepholes, Tcl_Obj *names,
                             Tcl_Obj *externs) {
    ThreadState *ts = State();
    jmp_buf saved;
    MIR_context_t ctx;
    MIR_module_t m;
    struct c2mir_options ops;
    Src src;
    int ok;
    volatile int phase = 0;     /* 0: c2mir, 1: link */

    memcpy(saved, ts->jmp, sizeof saved);
    ctx = MIR_init();
    MIR_set_error_func(ctx, OnMirError);
    /* state touched after setjmp lives in ts (memory), not in locals */
    ts->mf = NULL; ts->msgs = NULL; ts->msgLen = 0;
    if (setjmp(ts->jmp)) {
        Tcl_Size n = 0;
        if (ts->mf) { MemClose(ts->mf, &ts->msgs, &ts->msgLen); ts->mf = NULL; }
        if (ts->missing) Tcl_ListObjLength(NULL, ts->missing, &n);
        if (n) {
            Tcl_SetObjResult(interp, Tcl_ObjPrintf("jtmir: undefined symbols: %s", Tcl_GetString(ts->missing)));
        } else {
            Tcl_SetObjResult(interp, Tcl_ObjPrintf("jtmir: %s%s", ts->msgs ? ts->msgs : "", ts->msg));
        }
        Tcl_SetErrorCode(interp, "JTMIR", phase ? "LINK" : "COMPILE", (char *)NULL);
        if (ts->missing) { Tcl_DecrRefCount(ts->missing); ts->missing = NULL; }
        free(ts->msgs); ts->msgs = NULL;
        if (phase) { ForgetLevel(ctx); MIR_gen_finish(ctx); }
        MIR_finish(ctx);
        memcpy(ts->jmp, saved, sizeof saved);
        return NULL;
    }
    if (mirLen >= 0) {
        ts->rb = (const unsigned char *)code; ts->rn = (size_t)mirLen; ts->rpos = 0;
        MIR_read_with_func(ctx, MirReader);
        ts->rb = NULL;
        goto loaded;
    }
    ts->mf = MemOpen(&ts->msgs, &ts->msgLen);
    memset(&ops, 0, sizeof ops);
    ops.message_file = ts->mf;
    src.s = code;
    c2mir_init(ctx);
    ok = c2mir_compile(ctx, &ops, GetC, &src, "cdef", NULL);
    c2mir_finish(ctx);
    MemClose(ts->mf, &ts->msgs, &ts->msgLen);
    ts->mf = NULL;
    if (!ok) {
        Tcl_Obj *d = Diagnostics(ts->msgs ? ts->msgs : "", code);
        Tcl_IncrRefCount(d);
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("jtmir: compile failed:\n%s", Tcl_GetString(d)));
        Tcl_DecrRefCount(d);
        Tcl_SetErrorCode(interp, "JTMIR", "COMPILE", (char *)NULL);
        free(ts->msgs); ts->msgs = NULL;
        MIR_finish(ctx);
        memcpy(ts->jmp, saved, sizeof saved);
        return NULL;
    }
    free(ts->msgs);
    ts->msgs = NULL;
    if (peephole) *peepholes += JumpPeephole(ctx);
    if (mirOut) {
        ts->wn = 0;
        MIR_write_with_func(ctx, MirWriter);
        *mirOut = Tcl_NewByteArrayObj(ts->wb, (Tcl_Size)ts->wn);
        Tcl_Free(ts->wb); ts->wb = NULL; ts->wn = ts->wcap = 0;
    }
loaded:
    for (m = DLIST_HEAD(MIR_module_t, *MIR_get_module_list(ctx)); m != NULL; m = DLIST_NEXT(MIR_module_t, m))
        MIR_load_module(ctx, m);
    MIR_gen_init(ctx);
    MIR_gen_set_optimize_level(ctx, (unsigned)level);
    {
        Level *l = Tcl_Alloc(sizeof *l);
        int isNew;
        l->level = level; l->big = big; l->names = names;
        if (names) Tcl_IncrRefCount(names);
        Tcl_SetHashValue(Tcl_CreateHashEntry(Levels(), (char *)ctx, &isNew), l);
    }
    phase = 1;
    ts->missing = Tcl_NewListObj(0, NULL);
    Tcl_IncrRefCount(ts->missing);
    ts->externs = externs;
    MIR_link(ctx, lazy ? LazySized : EagerSized, Resolve);
    ts->externs = NULL;
    Tcl_DecrRefCount(ts->missing);
    ts->missing = NULL;
    memcpy(ts->jmp, saved, sizeof saved);
    return ctx;
}

/* ---------------------------------------------------------------- background compilation
 * jtmir::compile -async: c2mir, the link and the generation of every
 * function (eager: nothing is left for the first call) run in a thread of
 * their own.  A MIR context is only data and machine code, so the unit is
 * handed to the thread that asked once it is complete, through an event
 * (Tcl_ThreadQueueEvent); the callback binds its commands there.  The
 * compiling thread sees no Tcl_Obj of the other: the code, the names and
 * the externs travel as bytes. */
typedef struct {
    Tcl_ThreadId owner;
    Tcl_Interp *interp;         /* preserved until the event runs */
    Tcl_Obj *cmd;               /* the owner's */
    char *code;                 /* C, or binary MIR (isMir) */
    Tcl_Size codeLen;
    int isMir, level, peephole, big;
    char *names, *externs;      /* string forms, or NULL */
    /* results, read by the owner after the event arrives */
    MIR_context_t ctx;
    char *err;
    unsigned char *mir;
    size_t mirLen;
    long peepholes;
} AsyncJob;

typedef struct { Tcl_Event header; AsyncJob *job; } AsyncEvent;

static char *DupBytes(const char *p, size_t n) {
    char *r = Tcl_Alloc(n + 1);
    memcpy(r, p, n);
    r[n] = 0;
    return r;
}

static void AsyncFree(AsyncJob *j) {
    Tcl_Free(j->code);
    if (j->names) Tcl_Free(j->names);
    if (j->externs) Tcl_Free(j->externs);
    if (j->err) Tcl_Free(j->err);
    if (j->mir) Tcl_Free(j->mir);
    Tcl_Free(j);
}

/* in the owner thread: the unit becomes a handle, then the callback */
static int AsyncDone(Tcl_Event *ev, int flags) {
    AsyncJob *j = ((AsyncEvent *)ev)->job;
    Tcl_Interp *interp = j->interp;
    if (!(flags & TCL_FILE_EVENTS)) return 0;
    if (!Tcl_InterpDeleted(interp)) {
        InterpData *d = Tcl_GetAssocData(interp, PACKAGE_NAME, NULL);
        Tcl_Obj *cmd = Tcl_DuplicateObj(j->cmd);
        int code, isNew;
        Tcl_IncrRefCount(cmd);
        if (j->ctx && d) {
            char handle[32];
            Unit *u = Tcl_Alloc(sizeof *u);
            u->ctx = j->ctx;
            u->refs = 1;
            j->ctx = NULL;
            d->peepholes += j->peepholes;
            snprintf(handle, sizeof handle, "jtmir%d", ++d->seq);
            Tcl_SetHashValue(Tcl_CreateHashEntry(&d->units, handle, &isNew), u);
            Tcl_ListObjAppendElement(NULL, cmd, Tcl_NewStringObj("ok", -1));
            Tcl_ListObjAppendElement(NULL, cmd, Tcl_NewStringObj(handle, -1));
            Tcl_ListObjAppendElement(NULL, cmd, j->mir ? Tcl_NewByteArrayObj(j->mir, (Tcl_Size)j->mirLen) : Tcl_NewObj());
        } else {
            Tcl_ListObjAppendElement(NULL, cmd, Tcl_NewStringObj("error", -1));
            Tcl_ListObjAppendElement(NULL, cmd, Tcl_NewStringObj(j->err ? j->err : "jtmir: interpreter gone", -1));
            Tcl_ListObjAppendElement(NULL, cmd, Tcl_NewObj());
        }
        code = Tcl_EvalObjEx(interp, cmd, TCL_EVAL_GLOBAL);
        if (code != TCL_OK) Tcl_BackgroundException(interp, code);
        Tcl_DecrRefCount(cmd);
    }
    if (j->ctx) { MIR_gen_finish(j->ctx); MIR_finish(j->ctx); }
    Tcl_DecrRefCount(j->cmd);
    Tcl_Release(interp);
    AsyncFree(j);
    return 1;
}

static Tcl_ThreadCreateType AsyncWorker(void *cd) {
    AsyncJob *j = cd;
    Tcl_Interp *wi = Tcl_CreateInterp();       /* for Compile's messages */
    Tcl_Obj *names = j->names ? Tcl_NewStringObj(j->names, -1) : NULL;
    Tcl_Obj *externs = j->externs ? Tcl_NewStringObj(j->externs, -1) : NULL;
    Tcl_Obj *mirOut = NULL;
    AsyncEvent *ev;
    ThreadState *ts;
    if (names) Tcl_IncrRefCount(names);
    if (externs) Tcl_IncrRefCount(externs);
    j->ctx = Compile(wi, j->code, j->isMir ? j->codeLen : -1, j->isMir ? NULL : &mirOut,
                     j->level, 0, j->peephole, j->big, &j->peepholes, names, externs);
    if (!j->ctx) {
        const char *m = Tcl_GetString(Tcl_GetObjResult(wi));
        j->err = DupBytes(m, strlen(m));
    } else {
        /* every function is generated: the level table is not needed again */
        ForgetLevel(j->ctx);
        if (mirOut) {
            Tcl_Size n;
            const unsigned char *b;
            Tcl_IncrRefCount(mirOut);
            b = Tcl_GetBytesFromObj(NULL, mirOut, &n);
            if (b) { j->mir = (unsigned char *)DupBytes((const char *)b, (size_t)n); j->mirLen = (size_t)n; }
            Tcl_DecrRefCount(mirOut);
        }
    }
    if (names) Tcl_DecrRefCount(names);
    if (externs) Tcl_DecrRefCount(externs);
    Tcl_DeleteInterp(wi);
    ev = Tcl_Alloc(sizeof *ev);
    ev->header.proc = AsyncDone;
    ev->job = j;
    Tcl_ThreadQueueEvent(j->owner, &ev->header, TCL_QUEUE_TAIL);
    Tcl_ThreadAlert(j->owner);
    ts = State();
    if (ts->levelsReady) { Tcl_DeleteHashTable(&ts->levels); ts->levelsReady = 0; }
    Tcl_FinalizeThread();
    TCL_THREAD_CREATE_RETURN;
}

static int CompileCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    InterpData *d = cd;
    /* lazy generation (a thunk generates a function on its first call)
     * crashes in MIR's Windows wrappers: functions are generated at once there */
#if defined(_WIN32)
    int level = 2, lazy = 0, peephole = 1, big = 8000, mir = 0, i, isNew;
#else
    int level = 2, lazy = 1, peephole = 1, big = 8000, mir = 0, i, isNew;
#endif
    MIR_context_t ctx;
    Unit *u;
    char handle[32];
    Tcl_Obj *mirVar = NULL, *mirOut = NULL, *names = NULL, *externs = NULL, *async = NULL;
    const char *code;
    Tcl_Size mirLen = -1;
    if (objc < 2 || objc % 2) {
        Tcl_WrongNumArgs(interp, 1, objv, "code ?-O level? ?-lazy bool? ?-peephole bool? ?-big insns? ?-mir bool? ?-mirout varName?");
        return TCL_ERROR;
    }
    for (i = 2; i < objc; i += 2) {
        const char *o = Tcl_GetString(objv[i]);
        int *dst = strcmp(o, "-O") == 0 ? &level : strcmp(o, "-lazy") == 0 ? &lazy
                 : strcmp(o, "-peephole") == 0 ? &peephole : strcmp(o, "-big") == 0 ? &big
                 : strcmp(o, "-mir") == 0 ? &mir : NULL;
        if (strcmp(o, "-mirout") == 0) { mirVar = objv[i+1]; continue; }
        if (strcmp(o, "-names") == 0) { names = objv[i+1]; continue; }
        if (strcmp(o, "-externs") == 0) { externs = objv[i+1]; continue; }
        if (strcmp(o, "-async") == 0) { async = objv[i+1]; continue; }
        if (!dst) {
            Tcl_SetObjResult(interp, Tcl_ObjPrintf("bad option \"%s\": must be -O, -lazy, -peephole, -big, -mir, -mirout, -names, -externs or -async", o));
            return TCL_ERROR;
        }
        if ((dst == &level || dst == &big ? Tcl_GetIntFromObj(interp, objv[i+1], dst)
                           : Tcl_GetBooleanFromObj(interp, objv[i+1], dst)) != TCL_OK) return TCL_ERROR;
#if defined(_WIN32)
        lazy = 0;
#endif
    }
    if (level < 0 || level > 3) { Tcl_SetObjResult(interp, Tcl_NewStringObj("-O must be 0..3", -1)); return TCL_ERROR; }
    if (mir) {
        /* binary MIR from -mirout (a cache): no C compiler, no peephole */
        code = (const char *)Tcl_GetBytesFromObj(interp, objv[1], &mirLen);
        if (!code) return TCL_ERROR;
    } else {
        code = Tcl_GetString(objv[1]);
    }
    if (async) {
        AsyncJob *j = Tcl_Alloc(sizeof *j);
        Tcl_ThreadId id;
        Tcl_Size n;
        memset(j, 0, sizeof *j);
        if (mir) {
            j->code = DupBytes(code, (size_t)mirLen);
            j->codeLen = mirLen;
        } else {
            (void)Tcl_GetStringFromObj(objv[1], &n);
            j->code = DupBytes(code, (size_t)n);
            j->codeLen = n;
        }
        j->isMir = mir; j->level = level; j->peephole = peephole; j->big = big;
        if (names) { const char *p = Tcl_GetStringFromObj(names, &n); j->names = DupBytes(p, (size_t)n); }
        if (externs) { const char *p = Tcl_GetStringFromObj(externs, &n); j->externs = DupBytes(p, (size_t)n); }
        j->owner = Tcl_GetCurrentThread();
        j->interp = interp;
        j->cmd = async;
        Tcl_IncrRefCount(async);
        Tcl_Preserve(interp);
        if (Tcl_CreateThread(&id, AsyncWorker, j, TCL_THREAD_STACK_DEFAULT, TCL_THREAD_NOFLAGS) != TCL_OK) {
            Tcl_DecrRefCount(async);
            Tcl_Release(interp);
            AsyncFree(j);
            Tcl_SetObjResult(interp, Tcl_NewStringObj("jtmir: can't create a compiler thread", -1));
            return TCL_ERROR;
        }
        return TCL_OK;
    }
    ctx = Compile(interp, code, mirLen, mirVar && !mir ? &mirOut : NULL, level, lazy, peephole, big, &d->peepholes, names, externs);
    if (!ctx) return TCL_ERROR;
    if (mirOut && !Tcl_ObjSetVar2(interp, mirVar, NULL, mirOut, TCL_LEAVE_ERR_MSG)) {
        Tcl_DecrRefCount(mirOut);
        ForgetLevel(ctx); MIR_gen_finish(ctx); MIR_finish(ctx);
        return TCL_ERROR;
    }
    u = Tcl_Alloc(sizeof *u);
    u->ctx = ctx;
    u->refs = 1;
    snprintf(handle, sizeof handle, "jtmir%d", ++d->seq);
    Tcl_SetHashValue(Tcl_CreateHashEntry(&d->units, handle, &isNew), u);
    Tcl_SetObjResult(interp, Tcl_NewStringObj(handle, -1));
    return TCL_OK;
}

static void *FindFunc(Unit *u, const char *name) {
    MIR_module_t m;
    MIR_item_t it;
    for (m = DLIST_HEAD(MIR_module_t, *MIR_get_module_list(u->ctx)); m != NULL; m = DLIST_NEXT(MIR_module_t, m))
        for (it = DLIST_HEAD(MIR_item_t, m->items); it != NULL; it = DLIST_NEXT(MIR_item_t, it))
            if (it->item_type == MIR_func_item && it->export_p && strcmp(it->u.func->name, name) == 0)
                return it->addr;
    return NULL;
}

static void CmdDeleted(void *cd) { UnitUnref(cd); }

static int BindCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    InterpData *d = cd;
    Tcl_HashEntry *e;
    Unit *u;
    void *f;
    void *nre = NULL;
    if (objc != 4 && objc != 5) { Tcl_WrongNumArgs(interp, 1, objv, "cmdName handle symbol ?nrSymbol?"); return TCL_ERROR; }
    e = Tcl_FindHashEntry(&d->units, Tcl_GetString(objv[2]));
    if (!e) { Tcl_SetObjResult(interp, Tcl_ObjPrintf("no jtmir unit \"%s\"", Tcl_GetString(objv[2]))); return TCL_ERROR; }
    u = Tcl_GetHashValue(e);
    f = FindFunc(u, Tcl_GetString(objv[3]));
    if (!f) { Tcl_SetObjResult(interp, Tcl_ObjPrintf("no exported function \"%s\"", Tcl_GetString(objv[3]))); return TCL_ERROR; }
    /* nrSymbol, if the unit exports it: the NR implementation (tailcall) */
    if (objc == 5) nre = FindFunc(u, Tcl_GetString(objv[4]));
    u->refs++;
    if (nre) {
        Tcl_NRCreateCommand(interp, Tcl_GetString(objv[1]), (Tcl_ObjCmdProc *)f, (Tcl_ObjCmdProc *)nre, u, CmdDeleted);
    } else {
        Tcl_CreateObjCommand(interp, Tcl_GetString(objv[1]), (Tcl_ObjCmdProc *)f, u, CmdDeleted);
    }
    return TCL_OK;
}

static int ReleaseCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    InterpData *d = cd;
    Tcl_HashEntry *e;
    if (objc != 2) { Tcl_WrongNumArgs(interp, 1, objv, "handle"); return TCL_ERROR; }
    e = Tcl_FindHashEntry(&d->units, Tcl_GetString(objv[1]));
    if (!e) return TCL_OK;
    UnitUnref(Tcl_GetHashValue(e));
    Tcl_DeleteHashEntry(e);
    return TCL_OK;
}

static int DumpCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    ThreadState *ts = State();
    jmp_buf saved;
    MIR_context_t ctx;
    struct c2mir_options ops;
    char *out = NULL, *msgs = NULL;
    size_t outLen = 0, msgLen = 0;
    FILE *of, *mf;
    MIR_module_t m;
    Src src;
    int ok;
    (void)cd;
    if (objc != 2) { Tcl_WrongNumArgs(interp, 1, objv, "code"); return TCL_ERROR; }
    memcpy(saved, ts->jmp, sizeof saved);
    ctx = MIR_init();
    MIR_set_error_func(ctx, OnMirError);
    if (setjmp(ts->jmp)) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("jtmir: %s", ts->msg));
        MIR_finish(ctx);
        memcpy(ts->jmp, saved, sizeof saved);
        return TCL_ERROR;
    }
    mf = MemOpen(&msgs, &msgLen);
    memset(&ops, 0, sizeof ops);
    ops.message_file = mf;
    src.s = Tcl_GetString(objv[1]);
    c2mir_init(ctx);
    ok = c2mir_compile(ctx, &ops, GetC, &src, "cdef", NULL);
    c2mir_finish(ctx);
    MemClose(mf, &msgs, &msgLen);
    if (!ok) {
        Tcl_SetObjResult(interp, Diagnostics(msgs ? msgs : "", Tcl_GetString(objv[1])));
        free(msgs);
        MIR_finish(ctx);
        memcpy(ts->jmp, saved, sizeof saved);
        return TCL_ERROR;
    }
    free(msgs);
    JumpPeephole(ctx);
    of = MemOpen(&out, &outLen);
    for (m = DLIST_HEAD(MIR_module_t, *MIR_get_module_list(ctx)); m != NULL; m = DLIST_NEXT(MIR_module_t, m))
        MIR_output_module(ctx, of, m);
    MemClose(of, &out, &outLen);
    Tcl_SetObjResult(interp, Tcl_NewStringObj(out, (Tcl_Size)outLen));
    free(out);
    MIR_finish(ctx);
    memcpy(ts->jmp, saved, sizeof saved);
    return TCL_OK;
}

/* FFI: shared libraries and their symbols.  Handles and addresses are
 * plain integers; libraries stay loaded for the life of the process */
static int DlopenCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    void *h;
    (void)cd;
    if (objc != 2) { Tcl_WrongNumArgs(interp, 1, objv, "path"); return TCL_ERROR; }
#if defined(_WIN32)
    h = (void *)LoadLibraryA(Tcl_GetString(objv[1]));
    if (!h) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("couldn't load library \"%s\": error %lu",
                                               Tcl_GetString(objv[1]), (unsigned long)GetLastError()));
        return TCL_ERROR;
    }
#else
    h = dlopen(Tcl_GetString(objv[1]), RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("couldn't load library \"%s\": %s", Tcl_GetString(objv[1]), dlerror()));
        return TCL_ERROR;
    }
#endif
    Tcl_SetObjResult(interp, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)h));
    return TCL_OK;
}

/* ::jtmir::chanfd chan ?read|write?: the OS handle (a file descriptor; a
 * SOCKET or HANDLE on Windows) of a Tcl channel, for C functions that work
 * on it directly (sendfile, splice, recv...).  Output Tcl buffered is
 * flushed first; input Tcl already read ahead would be skipped, so it is an
 * error */
static int ChanFdCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    static const char *const dirs[] = {"read", "write", NULL};
    Tcl_Channel ch;
    ClientData h = NULL;
    int mode, dir = -1;
    (void)cd;
    if (objc != 2 && objc != 3) { Tcl_WrongNumArgs(interp, 1, objv, "channel ?read|write?"); return TCL_ERROR; }
    ch = Tcl_GetChannel(interp, Tcl_GetString(objv[1]), &mode);
    if (!ch) return TCL_ERROR;
    if (objc == 3 && Tcl_GetIndexFromObj(interp, objv[2], dirs, "direction", 0, &dir) != TCL_OK) return TCL_ERROR;
    if (dir < 0) dir = (mode & TCL_READABLE) ? 0 : 1;
    if (!(mode & (dir == 0 ? TCL_READABLE : TCL_WRITABLE))) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("channel \"%s\" wasn't opened for %s",
                                               Tcl_GetString(objv[1]), dir == 0 ? "reading" : "writing"));
        Tcl_SetErrorCode(interp, "TJIT", "NET", "CHANNEL", (char *)NULL);
        return TCL_ERROR;
    }
    if ((mode & TCL_WRITABLE) && Tcl_OutputBuffered(ch) > 0 && Tcl_Flush(ch) != TCL_OK) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("error flushing \"%s\": %s",
                                               Tcl_GetString(objv[1]), Tcl_PosixError(interp)));
        return TCL_ERROR;
    }
    if ((mode & TCL_READABLE) && Tcl_InputBuffered(ch) > 0) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("channel \"%s\" has %d bytes Tcl already read ahead: "
                                               "read them through Tcl first", Tcl_GetString(objv[1]),
                                               (int)Tcl_InputBuffered(ch)));
        Tcl_SetErrorCode(interp, "TJIT", "NET", "BUFFERED", (char *)NULL);
        return TCL_ERROR;
    }
    if (Tcl_GetChannelHandle(ch, dir == 0 ? TCL_READABLE : TCL_WRITABLE, &h) != TCL_OK) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("channel \"%s\" has no OS handle", Tcl_GetString(objv[1])));
        Tcl_SetErrorCode(interp, "TJIT", "NET", "CHANNEL", (char *)NULL);
        return TCL_ERROR;
    }
    Tcl_SetObjResult(interp, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)h));
    return TCL_OK;
}

static int DlsymCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    Tcl_WideInt h;
    void *a;
    (void)cd;
    if (objc != 3) { Tcl_WrongNumArgs(interp, 1, objv, "handle name"); return TCL_ERROR; }
    if (Tcl_GetWideIntFromObj(interp, objv[1], &h) != TCL_OK) return TCL_ERROR;
#if defined(_WIN32)
    a = (void *)GetProcAddress((HMODULE)(intptr_t)h, Tcl_GetString(objv[2]));
#else
    a = dlsym((void *)(intptr_t)h, Tcl_GetString(objv[2]));
#endif
    if (!a) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("symbol \"%s\" not found", Tcl_GetString(objv[2])));
        return TCL_ERROR;
    }
    Tcl_SetObjResult(interp, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)a));
    return TCL_OK;
}

/* jtmir::addr handle symbol: the address of an exported function of a unit
 * (FFI callbacks: the trampoline handed to C) */
static void *FindFunc(Unit *u, const char *name);
static int AddrCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    InterpData *d = cd;
    Tcl_HashEntry *e;
    void *f;
    if (objc != 3) { Tcl_WrongNumArgs(interp, 1, objv, "handle symbol"); return TCL_ERROR; }
    e = Tcl_FindHashEntry(&d->units, Tcl_GetString(objv[1]));
    if (!e) { Tcl_SetObjResult(interp, Tcl_ObjPrintf("no jtmir unit \"%s\"", Tcl_GetString(objv[1]))); return TCL_ERROR; }
    f = FindFunc(Tcl_GetHashValue(e), Tcl_GetString(objv[2]));
    if (!f) { Tcl_SetObjResult(interp, Tcl_ObjPrintf("no exported function \"%s\"", Tcl_GetString(objv[2]))); return TCL_ERROR; }
    Tcl_SetObjResult(interp, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)f));
    return TCL_OK;
}

/* jtmir::cmdsym cmdName ?symbol?: for a command bound by jtmir::bind, the
 * address of its proc, of its client data and of the exported function
 * symbol of its unit, which stays loaded from then on (an FFI callback calls
 * the function while the command still has that proc and client data) */
static int CmdSymCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    Tcl_CmdInfo info;
    Unit *u;
    void *f;
    Tcl_Obj *r;
    (void)cd;
    if (objc != 2 && objc != 3) { Tcl_WrongNumArgs(interp, 1, objv, "cmdName ?symbol?"); return TCL_ERROR; }
    if (!Tcl_GetCommandInfo(interp, Tcl_GetString(objv[1]), &info) || info.deleteProc != CmdDeleted) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("\"%s\" is not a command of jtmir code", Tcl_GetString(objv[1])));
        return TCL_ERROR;
    }
    u = info.deleteData;
    if (objc == 2) {
        /* only the proc and client data: is it still the same code? */
        r = Tcl_NewListObj(0, NULL);
        Tcl_ListObjAppendElement(NULL, r, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)info.objProc));
        Tcl_ListObjAppendElement(NULL, r, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)info.objClientData));
        Tcl_SetObjResult(interp, r);
        return TCL_OK;
    }
    f = FindFunc(u, Tcl_GetString(objv[2]));
    if (!f) { Tcl_SetObjResult(interp, Tcl_ObjPrintf("no exported function \"%s\"", Tcl_GetString(objv[2]))); return TCL_ERROR; }
    u->refs++;
    r = Tcl_NewListObj(0, NULL);
    Tcl_ListObjAppendElement(NULL, r, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)info.objProc));
    Tcl_ListObjAppendElement(NULL, r, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)info.objClientData));
    Tcl_ListObjAppendElement(NULL, r, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)f));
    Tcl_SetObjResult(interp, r);
    return TCL_OK;
}

/* jtmir::interp: the address of the interpreter (FFI callbacks call into it) */
static int InterpCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    Tcl_SetObjResult(interp, Tcl_NewWideIntObj((Tcl_WideInt)(intptr_t)interp));
    return TCL_OK;
}

static int PerfMapCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    int on;
    char path[64];
    (void)cd;
    if (objc > 2) { Tcl_WrongNumArgs(interp, 1, objv, "?bool?"); return TCL_ERROR; }
    if (objc == 2) {
        if (Tcl_GetBooleanFromObj(interp, objv[1], &on) != TCL_OK) return TCL_ERROR;
        Tcl_MutexLock(&perfLock);
        if (on && !perfMap) {
#if defined(_WIN32)
            (void)path;
#else
            snprintf(path, sizeof path, "/tmp/perf-%ld.map", (long)getpid());
            perfMap = fopen(path, "a");
#endif
        } else if (!on && perfMap) {
            fclose(perfMap);
            perfMap = NULL;
        }
        Tcl_MutexUnlock(&perfLock);
    }
    Tcl_SetObjResult(interp, Tcl_NewBooleanObj(perfMap != NULL));
    return TCL_OK;
}

static int InfoCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    InterpData *d = cd;
    (void)objc; (void)objv;
    Tcl_SetObjResult(interp, Tcl_ObjPrintf("units %ld peepholes %ld", (long)d->units.numEntries, d->peepholes));
    return TCL_OK;
}

/* jtmir::memtime script ?count?: as time, plus the allocations of the
 * script.  From Tcl's threaded allocator (Tcl_GetMemoryInfo, this thread's
 * cache): blocks allocated and freed per iteration (numRemoves/numInserts
 * of its buckets; Tcl_Obj structs come from a cache of their own and are
 * not counted) and the change of the bytes it holds (totalAssigned), over
 * the whole run.  From glibc's malloc (mallinfo2): the change of the bytes
 * in use -- blocks over 16 KB go to malloc directly.  Tcl_GetMemoryInfo
 * cannot be called through the stub table: it is looked up in the
 * process; without it (a build without the threaded allocator, Windows)
 * only the time is reported. */
typedef struct { Tcl_WideInt allocs, frees, held; } MemSnap;
static void (*getMemInfo)(Tcl_DString *);

static void Snap(MemSnap *s) {
    Tcl_DString ds;
    Tcl_Obj *l, **caches, **b;
    Tcl_Size nc, nb, i, j;
    char me[64];
    memset(s, 0, sizeof *s);
    if (!getMemInfo) return;
    Tcl_DStringInit(&ds);
    getMemInfo(&ds);
    l = Tcl_NewStringObj(Tcl_DStringValue(&ds), Tcl_DStringLength(&ds));
    Tcl_IncrRefCount(l);
    Tcl_DStringFree(&ds);
    snprintf(me, sizeof me, "thread%p", (void *)Tcl_GetCurrentThread());
    if (Tcl_ListObjGetElements(NULL, l, &nc, &caches) == TCL_OK) {
        for (i = 0; i < nc; i++) {
            if (Tcl_ListObjGetElements(NULL, caches[i], &nb, &b) != TCL_OK || nb == 0
                    || strcmp(Tcl_GetString(b[0]), me) != 0) continue;
            for (j = 1; j < nb; j++) {
                unsigned long long sz, nfree, rem, ins, tot, locks;
                if (sscanf(Tcl_GetString(b[j]), "%llu %llu %llu %llu %llu %llu",
                           &sz, &nfree, &rem, &ins, &tot, &locks) != 6) continue;
                s->allocs += (Tcl_WideInt)rem;
                s->frees += (Tcl_WideInt)ins;
                s->held += (Tcl_WideInt)tot;
            }
        }
    }
    Tcl_DecrRefCount(l);
}

static Tcl_WideInt MallocInUse(void) {
#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 33))
    return (Tcl_WideInt)mallinfo2().uordblks;
#else
    return -1;
#endif
}

static int MemTimeCmd(void *cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    int count = 1, i, rc = TCL_OK;
    MemSnap a, z, o0, o1;
    Tcl_WideInt ma, mz;
    Tcl_Time t0, t1;
    Tcl_Obj *r;
    (void)cd;
    if (objc < 2 || objc > 3) { Tcl_WrongNumArgs(interp, 1, objv, "script ?count?"); return TCL_ERROR; }
    if (objc == 3 && Tcl_GetIntFromObj(interp, objv[2], &count) != TCL_OK) return TCL_ERROR;
    if (count < 1) count = 1;
    Tcl_IncrRefCount(objv[1]);
    /* what a snapshot itself allocates (Tcl_GetMemoryInfo's report),
     * subtracted below: an empty script reports 0 */
    Snap(&o0); Snap(&o1);
    Snap(&a); ma = MallocInUse(); Tcl_GetTime(&t0);
    for (i = 0; i < count && rc == TCL_OK; i++) rc = Tcl_EvalObjEx(interp, objv[1], 0);
    Tcl_GetTime(&t1); mz = MallocInUse(); Snap(&z);
    Tcl_DecrRefCount(objv[1]);
    if (rc != TCL_OK) return rc;
    r = Tcl_NewDictObj();
#define PUT(k, v) Tcl_DictObjPut(NULL, r, Tcl_NewStringObj(k, -1), v)
    PUT("us", Tcl_NewDoubleObj(((double)(t1.sec - t0.sec) * 1e6 + (double)(t1.usec - t0.usec)) / count));
    if (getMemInfo) {
        PUT("allocs", Tcl_NewDoubleObj((double)(z.allocs - a.allocs - (o1.allocs - o0.allocs)) / count));
        PUT("frees", Tcl_NewDoubleObj((double)(z.frees - a.frees - (o1.frees - o0.frees)) / count));
        PUT("held", Tcl_NewWideIntObj(z.held - a.held - (o1.held - o0.held)));
    }
    if (ma >= 0) PUT("malloc", Tcl_NewWideIntObj(mz - ma));
#undef PUT
    Tcl_SetObjResult(interp, r);
    return TCL_OK;
}

DLLEXPORT int Jtmir_Init(Tcl_Interp *interp);
DLLEXPORT int Jtmir_Init(Tcl_Interp *interp) {
    InterpData *d;
    if (Tcl_InitStubs(interp, "9.0", 0) == NULL) return TCL_ERROR;
    InitSyms();
    d = Tcl_Alloc(sizeof *d);
    Tcl_InitHashTable(&d->units, TCL_STRING_KEYS);
    d->seq = 0;
    d->peepholes = 0;
    Tcl_SetAssocData(interp, PACKAGE_NAME, InterpDeleted, d);
    Tcl_CreateObjCommand(interp, "::jtmir::compile", CompileCmd, d, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::bind", BindCmd, d, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::release", ReleaseCmd, d, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::dump", DumpCmd, d, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::info", InfoCmd, d, NULL);
#if !defined(_WIN32)
    getMemInfo = (void (*)(Tcl_DString *))dlsym(RTLD_DEFAULT, "Tcl_GetMemoryInfo");
#endif
    Tcl_CreateObjCommand(interp, "::jtmir::memtime", MemTimeCmd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::perfmap", PerfMapCmd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::dlopen", DlopenCmd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::dlsym", DlsymCmd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::chanfd", ChanFdCmd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::addr", AddrCmd, d, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::cmdsym", CmdSymCmd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::jtmir::interp", InterpCmd, NULL, NULL);
    jt_ffi_init(interp);
    jt_vec_init(interp);
    jt_rec_init(interp);
    jt_net_init(interp);
    return Tcl_PkgProvide(interp, PACKAGE_NAME, PACKAGE_VERSION);
}
