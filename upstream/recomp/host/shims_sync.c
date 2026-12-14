// Handles, threads and synchronisation: events, semaphores, mutexes, critical sections, waits.
// Each guest thread is a host pthread running recompiled code on its own CPU + stack + TEB.
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include "shims.h"

// ---- handle table ----------------------------------------------------------------------------
#define MAXH 65536
static struct { int type; void *obj; } htab[MAXH];
static pthread_mutex_t hlock = PTHREAD_MUTEX_INITIALIZER;
uint32_t handle_new(int type, void *obj) {
    pthread_mutex_lock(&hlock);
    for (uint32_t i = 64; i < MAXH; i++)
        if (!htab[i].type) { htab[i].type = type; htab[i].obj = obj; pthread_mutex_unlock(&hlock); return i * 4; }
    pthread_mutex_unlock(&hlock);
    return 0;
}
void *handle_get(uint32_t h, int type) {
    uint32_t i = h / 4;
    return i < MAXH && htab[i].type == type ? htab[i].obj : NULL;
}
void *handle_get_ref(uint32_t h, int type, void (*ref)(void *obj)) {
    uint32_t i = h / 4;
    if (i >= MAXH) return NULL;
    pthread_mutex_lock(&hlock);
    void *obj = htab[i].type == type ? htab[i].obj : NULL;
    if (obj) ref(obj);
    pthread_mutex_unlock(&hlock);
    return obj;
}
int handle_type(uint32_t h) { uint32_t i = h / 4; return i < MAXH ? htab[i].type : 0; }
void file_close_obj(void *obj) __attribute__((weak));
void file_close_obj(void *obj) { (void)obj; }

static void *handle_detach(uint32_t h, int *type_out) {
    uint32_t i = h / 4;
    void *obj = NULL;
    int type = 0;
    pthread_mutex_lock(&hlock);
    if (i < MAXH && htab[i].type) {
        type = htab[i].type;
        obj = htab[i].obj;
        htab[i].type = 0;
        htab[i].obj = NULL;
    }
    pthread_mutex_unlock(&hlock);
    if (type_out) *type_out = type;
    return obj;
}

void handle_close(uint32_t h) {
    int type = 0;
    void *obj = handle_detach(h, &type);
    if (type == H_FILE) file_close_obj(obj);
}

// ---- waitable objects ------------------------------------------------------------------------
// Multi-object waits register a stack-allocated MultiWaiter on every object they are blocked on;
// signalling an object wakes those waiters directly instead of having them poll with usleep().
// Lock order is strict: an Obj->m is ALWAYS taken before a MultiWaiter->m, and an Obj->m is NEVER
// taken while a MultiWaiter->m is held.
typedef struct MultiWaiter {
    pthread_mutex_t m; pthread_cond_t cv;
    int woken;                          // set under m by obj_notify_locked()
} MultiWaiter;
typedef struct MultiWaitNode {
    MultiWaiter *mw;
    struct MultiWaitNode *next;
} MultiWaitNode;

typedef struct {
    pthread_mutex_t m; pthread_cond_t cv;
    int manual, signaled;          // event
    int count, max;                // semaphore
    pthread_t owner; int recursion; int owned;  // mutex
    int done; uint32_t exit_code;  // thread
    int suspend;                   // thread: >0 while suspended (CREATE_SUSPENDED / SuspendThread)
    MultiWaitNode *mwaiters;       // multi-object waiters blocked on this object (under m)
} Obj;

// Snapshots are written by the owning thread at shim boundaries. Never sample another
// thread's live CPU/register file or unsynchronised RT_CALLTRACE ring.
typedef struct { uint32_t tid, caller, object, trace[8]; uint64_t transitions; const char *state; } SyncDiag;
static SyncDiag diagnostics[64];
static unsigned diagnostic_count;
static pthread_mutex_t diagnostic_lock = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local SyncDiag *my_diagnostic;
static _Thread_local unsigned diagnostic_calls;
static int diagnostic_enabled(void) { return getenv("FNV_TRACE_SYNC") != NULL; }
static void diagnostic_state(CPU *c, const char *state, uint32_t object) {
    if (!diagnostic_enabled()) return;
    pthread_mutex_lock(&diagnostic_lock);
    if (!my_diagnostic && diagnostic_count < 64) {
        my_diagnostic = &diagnostics[diagnostic_count++];
        my_diagnostic->tid = G32(REG(c,272) + 0x24);
    }
    if (my_diagnostic) {
        my_diagnostic->state=state; my_diagnostic->object=object;
        uint32_t sp=REG(c,R_ESP);
        my_diagnostic->caller=sp<=0xfffffffbu?G32(sp):0;
        my_diagnostic->transitions++;
#ifdef RT_CALLTRACE
        for(unsigned i=0;i<8;i++) my_diagnostic->trace[i]=rt_ct_pos>i?rt_ct_ring[(rt_ct_pos-1-i)&255]:0;
#endif
    }
    pthread_mutex_unlock(&diagnostic_lock);
}
void host_sync_boundary(CPU *c) {
    if (!(++diagnostic_calls & 8191)) diagnostic_state(c,"api-progress",0);
}
void host_sync_diagnostics(CPU *c) {
    static uint64_t last;
    if (!diagnostic_enabled()) return;
    uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now-last < 10000000000ull) return;
    last=now;
    diagnostic_state(c,"present",0);
    pthread_mutex_lock(&diagnostic_lock);
    for(unsigned i=0;i<diagnostic_count;i++) {
        SyncDiag *d=&diagnostics[i];
        fprintf(stderr,"[sync-snapshot] tid=%u state=%s object=%#x caller=%#x transitions=%llu recent_entries=",
            d->tid,d->state,d->object,d->caller,(unsigned long long)d->transitions);
        for(unsigned j=0;j<8;j++)fprintf(stderr,"%#x%s",d->trace[j],j==7?"\n":",");
    }
    pthread_mutex_unlock(&diagnostic_lock);
    rt_calltrace_dump();
}

static Obj *obj_new(void) {
    Obj *o = calloc(1, sizeof *o);
    pthread_mutex_init(&o->m, NULL);
    pthread_cond_init(&o->cv, NULL);
    return o;
}

// Wake every waiter of this object: its own condvar plus every multi-object waiter registered on it.
// Caller holds o->m. Waking a MultiWaiter only ever takes mw->m, never another Obj->m.
static void obj_notify_locked(Obj *o) {
    pthread_cond_broadcast(&o->cv);
    for (MultiWaitNode *n = o->mwaiters; n; n = n->next) {
        MultiWaiter *mw = n->mw;
        pthread_mutex_lock(&mw->m);
        mw->woken = 1;
        pthread_cond_signal(&mw->cv);
        pthread_mutex_unlock(&mw->m);
    }
}

// is the object signaled for the calling thread? (called with o->m held); consumes if it can
static int try_acquire(int type, Obj *o) {
    switch (type) {
    case H_EVENT: if (o->signaled) { if (!o->manual) o->signaled = 0; return 1; } return 0;
    case H_SEMA: if (o->count > 0) { o->count--; return 1; } return 0;
    case H_MUTEX:
        if (!o->owned || pthread_equal(o->owner, pthread_self())) { o->owned = 1; o->owner = pthread_self(); o->recursion++; return 1; }
        return 0;
    case H_THREAD: return o->done;
    }
    return 0;
}

static int can_acquire(int type, Obj *o) {
    switch(type) {
    case H_EVENT: return o->signaled;
    case H_SEMA: return o->count>0;
    case H_MUTEX: return !o->owned || pthread_equal(o->owner,pthread_self());
    case H_THREAD: return o->done;
    default: return 0;
    }
}

static void deadline(struct timespec *ts, uint32_t ms) {
    clock_gettime(CLOCK_REALTIME, ts);
    ts->tv_sec += ms / 1000;
    ts->tv_nsec += (long)(ms % 1000) * 1000000L;
    if (ts->tv_nsec >= 1000000000L) { ts->tv_sec++; ts->tv_nsec -= 1000000000L; }
}

// 0 = WAIT_OBJECT_0, 0x102 = WAIT_TIMEOUT
static uint32_t wait_one(uint32_t h, uint32_t ms) {
    int t = handle_type(h);
    Obj *o = t>=H_EVENT && t<=H_THREAD ? handle_get(h, t) : NULL;
    if (!o) { SETERR(6); return 0xFFFFFFFFu; }
    struct timespec ts; deadline(&ts, ms);
    pthread_mutex_lock(&o->m);
    while (!try_acquire(t, o)) {
        if (ms == 0) { pthread_mutex_unlock(&o->m); return 0x102; }
        int r = ms == 0xFFFFFFFFu ? pthread_cond_wait(&o->cv, &o->m) : pthread_cond_timedwait(&o->cv, &o->m, &ts);
        if (r == ETIMEDOUT) { pthread_mutex_unlock(&o->m); return 0x102; }
    }
    pthread_mutex_unlock(&o->m);
    return 0;
}

// ---- named events / mutexes & thread-local I/O APC queue -------------------------------------
#define MAX_NAMED 128
static struct { int type; char name[128]; uint32_t handle; } named_objs[MAX_NAMED];
static int n_named;
static pthread_mutex_t named_lk = PTHREAD_MUTEX_INITIALIZER;

static uint32_t find_named(int type, const char *name) {
    if (!name || !name[0]) return 0;
    pthread_mutex_lock(&named_lk);
    uint32_t r = 0;
    for (int i = 0; i < n_named; i++)
        if (named_objs[i].type == type && !strcasecmp(named_objs[i].name, name)) { r = named_objs[i].handle; break; }
    pthread_mutex_unlock(&named_lk);
    return r;
}
static void register_named(int type, const char *name, uint32_t handle) {
    if (!name || !name[0]) return;
    pthread_mutex_lock(&named_lk);
    if (n_named < MAX_NAMED) {
        named_objs[n_named].type = type;
        snprintf(named_objs[n_named].name, sizeof named_objs[n_named].name, "%s", name);
        named_objs[n_named].handle = handle;
        n_named++;
    }
    pthread_mutex_unlock(&named_lk);
}

#define MAX_APCS 64
typedef struct { uint32_t fn, err, nbytes, ov; } ApcItem;
static _Thread_local ApcItem apc_q[MAX_APCS];
static _Thread_local int apc_h, apc_t;

void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov) {
    if (!fn) return;
    int next = (apc_t + 1) % MAX_APCS;
    if (next == apc_h) return;
    apc_q[apc_t] = (ApcItem){fn, err, nbytes, ov};
    apc_t = next;
}
static int drain_io_apcs(CPU *c) {
    int ran = 0;
    while (apc_h != apc_t) {
        ApcItem item = apc_q[apc_h];
        apc_h = (apc_h + 1) % MAX_APCS;
        uint32_t esp = REG(c, R_ESP);
        uint32_t sp = esp - 64;
        P32(sp, HOST_EXIT_THUNK);
        P32(sp + 4, item.err);
        P32(sp + 8, item.nbytes);
        P32(sp + 12, item.ov);
        SETREG(c, R_ESP, sp);
        rt_call(c, item.fn);
        SETREG(c, R_ESP, esp);
        ran++;
    }
    return ran;
}

SHIM(CreateEventA) {
    const char *nm = GSTR(ARG(c, 3));
    uint32_t ex = find_named(H_EVENT, nm);
    if (ex) { SETERR(183 /* ERROR_ALREADY_EXISTS */); RET(c, ex, 4); return; }
    Obj *o = obj_new(); o->manual = (int)ARG(c, 1); o->signaled = (int)ARG(c, 2);
    uint32_t h = handle_new(H_EVENT, o);
    register_named(H_EVENT, nm, h);
    SETERR(0);
    RET(c, h, 4);
}
SHIM(CreateEventW) {
    Obj *o = obj_new(); o->manual = (int)ARG(c, 1); o->signaled = (int)ARG(c, 2);
    RET(c, handle_new(H_EVENT, o), 4);
}
SHIM(OpenEventA) {
    uint32_t h = find_named(H_EVENT, GSTR(ARG(c, 2)));
    if (!h) SETERR(2);
    RET(c, h, 3);
}
SHIM(SetEvent) {
    Obj *o = handle_get(ARG(c, 0), H_EVENT);
    if (o) { pthread_mutex_lock(&o->m); o->signaled = 1; obj_notify_locked(o); pthread_mutex_unlock(&o->m); }
    RET(c, o != NULL, 1);
}
SHIM(ResetEvent) {
    Obj *o = handle_get(ARG(c, 0), H_EVENT);
    if (o) { pthread_mutex_lock(&o->m); o->signaled = 0; pthread_mutex_unlock(&o->m); }
    RET(c, o != NULL, 1);
}
SHIM(CreateSemaphoreA) { Obj *o = obj_new(); o->count = (int)ARG(c, 1); o->max = (int)ARG(c, 2); RET(c, handle_new(H_SEMA, o), 4); }
SHIM(ReleaseSemaphore) {
    Obj *o = handle_get(ARG(c, 0), H_SEMA); uint32_t prev = ARG(c, 2);
    if (!o) { RET(c, 0, 3); return; }
    pthread_mutex_lock(&o->m);
    if (prev) P32(prev, (uint32_t)o->count);
    o->count += (int)ARG(c, 1);
    obj_notify_locked(o);
    pthread_mutex_unlock(&o->m);
    RET(c, 1, 3);
}
SHIM(CreateMutexA) {
    const char *nm = GSTR(ARG(c, 2));
    uint32_t ex = find_named(H_MUTEX, nm);
    if (ex) { SETERR(183 /* ERROR_ALREADY_EXISTS */); RET(c, ex, 3); return; }
    Obj *o = obj_new();
    if (ARG(c, 1)) { o->owned = 1; o->owner = pthread_self(); o->recursion = 1; }
    uint32_t h = handle_new(H_MUTEX, o);
    register_named(H_MUTEX, nm, h);
    SETERR(0);
    RET(c, h, 3);
}
SHIM(OpenMutexA) {
    uint32_t h = find_named(H_MUTEX, GSTR(ARG(c, 2)));
    if (!h) SETERR(2);
    RET(c, h, 3);
}
SHIM(ReleaseMutex) {
    Obj *o = handle_get(ARG(c, 0), H_MUTEX);
    if (!o) { SETERR(6); RET(c, 0, 1); return; }
    pthread_mutex_lock(&o->m);
    if (!o->owned || !pthread_equal(o->owner, pthread_self())) {
        pthread_mutex_unlock(&o->m); SETERR(288); RET(c, 0, 1); return;
    }
    if (--o->recursion <= 0) { o->owned = 0; o->recursion = 0; obj_notify_locked(o); }
    pthread_mutex_unlock(&o->m);
    RET(c, 1, 1);
}
SHIM(SleepEx) {
    uint32_t ms = ARG(c, 0), alertable = ARG(c, 1);
    if (alertable && drain_io_apcs(c) > 0) { RET(c, 0xC0u /* WAIT_IO_COMPLETION */, 2); return; }
    if (ms && ms != 0xFFFFFFFFu) usleep((useconds_t)ms * 1000u);
    if (alertable && drain_io_apcs(c) > 0) { RET(c, 0xC0u, 2); return; }
    RET(c, 0, 2);
}
SHIM(WaitForSingleObject) {
    uint32_t h=ARG(c,0),ms=ARG(c,1);
    if(ms)diagnostic_state(c,"wait-one",h);
    uint32_t result=wait_one(h,ms);
    if(ms)diagnostic_state(c,"wait-returned",h);
    RET(c,result,2);
}
SHIM(WaitForSingleObjectEx) {
    uint32_t h=ARG(c,0),ms=ARG(c,1);
    if(ms)diagnostic_state(c,"wait-one",h);
    uint32_t result=wait_one(h,ms);
    if(ms)diagnostic_state(c,"wait-returned",h);
    RET(c,result,3);
}
// Monotonic "now" in nanoseconds; the wait loop never looks at CLOCK_REALTIME deadlines on Darwin.
static uint64_t mono_ns(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

// One non-blocking acquisition attempt over `n` objects (wait-all: everything at once, atomically
// under every object lock in sorted address order; wait-any: lowest index wins). Returns 0 or 0x102.
static uint32_t multi_try(Obj **objects, const int *types, const unsigned *order, uint32_t n, int all) {
    if (all) {
        for (uint32_t i = 0; i < n; i++) pthread_mutex_lock(&objects[order[i]]->m);
        int ok = 1;
        for (uint32_t i = 0; i < n; i++) if (!can_acquire(types[i], objects[i])) { ok = 0; break; }
        if (ok) for (uint32_t i = 0; i < n; i++) try_acquire(types[i], objects[i]);
        for (uint32_t i = n; i > 0; i--) pthread_mutex_unlock(&objects[order[i - 1]]->m);
        return ok ? 0 : 0x102;
    }
    for (uint32_t i = 0; i < n; i++) {
        pthread_mutex_lock(&objects[i]->m);
        int got = try_acquire(types[i], objects[i]);
        pthread_mutex_unlock(&objects[i]->m);
        if (got) return i;
    }
    return 0x102;
}

SHIM(WaitForMultipleObjects) {
    uint32_t n = ARG(c, 0), arr = ARG(c, 1), all = ARG(c, 2), ms = ARG(c, 3);
    Obj *objects[64]; int types[64]; unsigned order[64];
    if(!n || n>64 || !arr || arr>0xffffffffu-4*n) { SETERR(87); RET(c,0xffffffffu,4); return; }
    for(unsigned i=0;i<n;i++) {
        uint32_t h=G32(arr+4*i);types[i]=handle_type(h);order[i]=i;
        objects[i]=types[i]>=H_EVENT&&types[i]<=H_THREAD?handle_get(h,types[i]):NULL;
        if(!objects[i]) { SETERR(6); RET(c,0xffffffffu,4); return; }
        for(unsigned j=0;j<i;j++)if(objects[j]==objects[i]) { SETERR(87); RET(c,0xffffffffu,4); return; }
    }
    // Locking every object of a wait-all in a stable address order is what keeps concurrent
    // overlapping wait-alls deadlock-free.
    for(unsigned i=1;i<n;i++)for(unsigned j=i;j>0 && (uintptr_t)objects[order[j]]<(uintptr_t)objects[order[j-1]];j--) {
        unsigned swap=order[j];order[j]=order[j-1];order[j-1]=swap;
    }
    if(ms)diagnostic_state(c,all?"wait-all":"wait-any",arr);

    // Fast path: already satisfied, or a zero timeout (one non-blocking pass, no condvar setup).
    uint32_t result = multi_try(objects, types, order, n, all != 0);
    if (result != 0x102) { if(ms)diagnostic_state(c,"wait-returned",arr); RET(c,result,4); return; }
    if (ms == 0) { if(ms)diagnostic_state(c,"wait-timeout",arr); RET(c,0x102,4); return; }

    // Blocking path: register on every object, then sleep until one of them signals us.
    MultiWaiter mw;
    MultiWaitNode nodes[64];
    pthread_mutex_init(&mw.m, NULL);
    pthread_cond_init(&mw.cv, NULL);
    mw.woken = 0;
    for (uint32_t i = 0; i < n; i++) nodes[i].mw = &mw;
    for (unsigned i = 0; i < n; i++) {
        Obj *o = objects[order[i]];
        pthread_mutex_lock(&o->m);                       // Obj->m before MultiWaiter->m, always
        nodes[i].next = o->mwaiters;
        o->mwaiters = &nodes[i];
        pthread_mutex_unlock(&o->m);
    }
    const int infinite = (ms == 0xFFFFFFFFu);
    const uint64_t start = mono_ns(), budget = (uint64_t)ms * 1000000ull;
    for (;;) {
        pthread_mutex_lock(&mw.m);
        mw.woken = 0;
        pthread_mutex_unlock(&mw.m);

        result = multi_try(objects, types, order, n, all != 0);
        if (result != 0x102) break;

        uint64_t remaining = 0;
        if (!infinite) {
            uint64_t elapsed = mono_ns() - start;
            if (elapsed >= budget) { result = 0x102; break; }
            remaining = budget - elapsed;
        }
        pthread_mutex_lock(&mw.m);
        if (!mw.woken) {
#ifdef __APPLE__
            // Relative wait: immune to wall-clock jumps and correct across monotonic second
            // boundaries (a CLOCK_REALTIME deadline can be dragged backwards by NTP).
            if (infinite) {
                pthread_cond_wait(&mw.cv, &mw.m);
            } else {
                struct timespec rel;
                rel.tv_sec = (time_t)(remaining / 1000000000ull);
                rel.tv_nsec = (long)(remaining % 1000000000ull);
                pthread_cond_timedwait_relative_np(&mw.cv, &mw.m, &rel);
            }
#else
            if (infinite) {
                pthread_cond_wait(&mw.cv, &mw.m);
            } else {
                struct timespec ts;
                clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_sec += (time_t)(remaining / 1000000000ull);
                ts.tv_nsec += (long)(remaining % 1000000000ull);
                if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
                pthread_cond_timedwait(&mw.cv, &mw.m, &ts);
            }
#endif
        }
        pthread_mutex_unlock(&mw.m);
    }
    for (unsigned i = 0; i < n; i++) {
        Obj *o = objects[order[i]];
        pthread_mutex_lock(&o->m);
        for (MultiWaitNode **pp = &o->mwaiters; *pp; pp = &(*pp)->next) {
            if (*pp == &nodes[i]) { *pp = nodes[i].next; nodes[i].next = NULL; break; }
        }
        pthread_mutex_unlock(&o->m);
    }
    pthread_cond_destroy(&mw.cv);
    pthread_mutex_destroy(&mw.m);
    if (ms) diagnostic_state(c, result == 0x102 ? "wait-timeout" : "wait-returned", arr);
    RET(c, result, 4);
}

// ---- critical sections: guest address -> host recursive mutex ---------------------------------
#define CS_BUCKETS 4096
_Static_assert((CS_BUCKETS & (CS_BUCKETS - 1)) == 0, "CS_BUCKETS must be a power of two");
typedef struct CSNode { uint32_t addr; pthread_mutex_t m; struct CSNode *next; } CSNode;
static CSNode *cs_tab[CS_BUCKETS];
static pthread_mutex_t cs_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint32_t cs_bucket(uint32_t a) { return ((a >> 3) ^ (a >> 15)) & (CS_BUCKETS - 1u); }

// Cold path: the bucket chain does not hold the address yet, so create its mutex under cs_lock.
// The chain is fully re-checked under the lock (another thread may have published it meanwhile).
__attribute__((noinline)) static pthread_mutex_t *cs_get_slow(uint32_t a, uint32_t b) {
    pthread_mutex_lock(&cs_lock);
    CSNode *n = cs_tab[b];
    while (n && n->addr != a) n = n->next;
    if (!n) {
        n = calloc(1, sizeof *n);
        if (!n) { pthread_mutex_unlock(&cs_lock); abort(); }
        n->addr = a;
        pthread_mutexattr_t at;
        pthread_mutexattr_init(&at);
        pthread_mutexattr_settype(&at, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&n->m, &at);
        pthread_mutexattr_destroy(&at);
        n->next = cs_tab[b];
        __atomic_store_n(&cs_tab[b], n, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&cs_lock);
    return &n->m;
}

// Hot path: walk the already-published chain lock-free. Nodes are never freed or moved and are
// linked with a release store, so a hit needs no cs_lock acquisition at all.
static pthread_mutex_t *cs_get(uint32_t a) {
    uint32_t b = cs_bucket(a);
    for (CSNode *n = __atomic_load_n(&cs_tab[b], __ATOMIC_ACQUIRE); n; n = n->next)
        if (n->addr == a) return &n->m;
    return cs_get_slow(a, b);
}
SHIM(InitializeCriticalSection) { memset(MEM + ARG(c, 0), 0, 24); cs_get(ARG(c, 0)); RET(c, 0, 1); }
SHIM(InitializeCriticalSectionAndSpinCount) { memset(MEM + ARG(c, 0), 0, 24); cs_get(ARG(c, 0)); RET(c, 1, 2); }
SHIM(InitializeCriticalSectionEx) { memset(MEM + ARG(c, 0), 0, 24); cs_get(ARG(c, 0)); RET(c, 1, 3); }
SHIM(InitializeSListHead) { memset(MEM + ARG(c, 0), 0, 8); RET(c, 0, 1); }
SHIM(DeleteCriticalSection) { RET(c, 0, 1); }

#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION) && !defined(FNV_GAME_FALLOUT3)
// Fallout: New Vegas 1.4.0.525 (GOG and Steam share identical code/data layout) vanilla lock-order
// deadlock fixes (GitHub issue #21). Set FNV_NO_DEADLOCK_FIX=1 to disable.
//
// 1) LoadingMenu::ShowChanges (0x0078d080) vs NiDX9Renderer::CreateSourceTexture (0x00e6dc40):
//    CreateSourceTexture holds pkR->m_kSourceDataCriticalSection (pkR+0x180) while allocating
//    texture data; on ProcessMemoryProblem it purges BSTexturePalette and destroys NiSourceTexture
//    objects, calling EnterCriticalSection(&g_NiObjectNETExtraDataLock) (0x011f4380). Meanwhile
//    LoadingMenu::ShowChanges does TryEnterCriticalSection(0x011f4380) (sole caller of g_78d1d0,
//    return address 0x0078d1e1) and then renders the loading menu, whose PrepareTextureForRendering
//    (0x00e90b10) enters pkR+0x180. Enforcing pkR+0x180 before 0x011f4380 inside that TryEnter
//    makes LoadingMenu skip one frame instead of deadlocking.
//
// 2) BipedAnim::RemoveAllParts (0x004aae70) vs LoadFaceGenModel (0x004ae790) vs QueuedHead::Run (0x0043ecb0):
//    3-thread cycle: Main holds 0x011c5cf0 -> wants BSFaceGenManager (0x011d5a9c); Worker 1 holds
//    0x011d5a9c -> spins on ModelLoader::m_pModelMap->lock; Worker 2 in RemoveAllParts acquires
//    ModelMap->lock and immediately enters 0x011c5cf0 with no intermediate memory accesses. Under
//    contention on 0x011c5cf0 from RemoveAllParts, temporarily releasing ModelMap->lock before
//    blocking and re-acquiring it afterward establishes total order 0x011c5cf0 < 0x011d5a9c < ModelMap.
#define FNV_EXTRA_DATA_CS       0x011f4380u
#define FNV_TRY_EXTRA_DATA_RET  0x0078d1e1u
#define FNV_DX9_RENDERER_PTR    0x011f4748u
#define FNV_SRC_DATA_CS_OFF     0x00000180u

#define FNV_BIPED_FACEGEN_CS    0x011c5cf0u
#define FNV_MODEL_LOADER_PTR    0x011c3b3cu
#define FNV_MODEL_MAP_LOCK_OFF  0x00000020u
#define FNV_CS_LOCK_RET         0x004538f1u
#define FNV_CS_WRAP_RET         0x004538b3u
#define FNV_REMOVE_PARTS_RET    0x004aae90u

static _Thread_local uint32_t fnv_extradata_depth;
static _Thread_local uint32_t fnv_held_src_data_cs;
static _Thread_local uint32_t fnv_held_src_data_depth;

static inline int fnv_deadlock_fix_enabled(void) {
    static int enabled = -1;
    if (__builtin_expect(enabled < 0, 0)) {
        const char *env = getenv("FNV_NO_DEADLOCK_FIX");
        enabled = !(env && env[0] && env[0] != '0');
    }
    return enabled;
}

static inline uint32_t fnv_guest_tid(CPU *c) {
    uint32_t teb = REG(c, 272);
    uint32_t tid = teb ? G32(teb + 0x24u) : 0u;
    return tid ? tid : 1u;
}

static inline int fnv_in_remove_all_parts_cs(CPU *c) {
    uint32_t sp = REG(c, R_ESP);
    if (sp > 0xfffffffbu || G32(sp) != FNV_CS_LOCK_RET) return 0;
    uint32_t ebp0 = REG(c, 20); // R_EBP
    if (ebp0 < 0x1000u || ebp0 > 0xfffffff0u) return 0;
    if (G32(ebp0 + 4u) != FNV_CS_WRAP_RET) return 0;
    uint32_t ebp1 = G32(ebp0);
    if (ebp1 < 0x1000u || ebp1 > 0xfffffff0u) return 0;
    return G32(ebp1 + 4u) == FNV_REMOVE_PARTS_RET;
}

static int fnv_enter_biped_cs_contended(CPU *c, uint32_t address, pthread_mutex_t *mutex) {
    if (address != FNV_BIPED_FACEGEN_CS || !fnv_deadlock_fix_enabled() || !fnv_in_remove_all_parts_cs(c))
        return 0;
    uint32_t model_loader = G32(FNV_MODEL_LOADER_PTR);
    if (model_loader < 0x00400000u || model_loader > 0xfffffff0u) return 0;
    uint32_t model_map = G32(model_loader);
    if (model_map < 0x00400000u || model_map > 0xffffffd0u) return 0;
    uint32_t spin_addr = model_map + FNV_MODEL_MAP_LOCK_OFF;
    if (spin_addr & 3u) return 0;

    uint32_t my_tid = fnv_guest_tid(c);
    uint32_t *owner_ptr = (uint32_t *)(void *)(MEM + spin_addr);
    uint32_t *rec_ptr = (uint32_t *)(void *)(MEM + spin_addr + 4u);
    if (__atomic_load_n(owner_ptr, __ATOMIC_RELAXED) != my_tid ||
        __atomic_load_n(rec_ptr, __ATOMIC_RELAXED) != 1u)
        return 0;

    // Release ModelMap spinlock before blocking on 0x011c5cf0, then re-acquire it afterward.
    __atomic_store_n(rec_ptr, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(owner_ptr, 0u, __ATOMIC_RELEASE);

    diagnostic_state(c, "critical-section", address);
    pthread_mutex_lock(mutex);
    diagnostic_state(c, "critical-acquired", address);

    unsigned spins = 0;
    for (;;) {
        uint32_t expected = 0u;
        if (__atomic_compare_exchange_n(owner_ptr, &expected, my_tid, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
            __atomic_store_n(rec_ptr, 1u, __ATOMIC_RELAXED);
            break;
        }
        if (++spins < 10000u) sched_yield();
        else usleep(1000);
    }
    return 1;
}
#endif

SHIM(EnterCriticalSection) {
    uint32_t address=ARG(c,0);pthread_mutex_t *mutex=cs_get(address);
    if(pthread_mutex_trylock(mutex)) {
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION) && !defined(FNV_GAME_FALLOUT3)
        if (!fnv_enter_biped_cs_contended(c, address, mutex)) {
            diagnostic_state(c,"critical-section",address);
            pthread_mutex_lock(mutex);
            diagnostic_state(c,"critical-acquired",address);
        }
#else
        diagnostic_state(c,"critical-section",address);
        pthread_mutex_lock(mutex);
        diagnostic_state(c,"critical-acquired",address);
#endif
    }
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION) && !defined(FNV_GAME_FALLOUT3)
    if (address == FNV_EXTRA_DATA_CS) fnv_extradata_depth++;
#endif
    RET(c,0,1);
}
SHIM(LeaveCriticalSection) {
    uint32_t addr = ARG(c, 0);
    pthread_mutex_unlock(cs_get(addr));
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION) && !defined(FNV_GAME_FALLOUT3)
    if (addr == FNV_EXTRA_DATA_CS && fnv_extradata_depth > 0u) {
        if (fnv_held_src_data_cs != 0u && fnv_extradata_depth == fnv_held_src_data_depth) {
            uint32_t src_cs = fnv_held_src_data_cs;
            fnv_held_src_data_cs = 0u;
            fnv_held_src_data_depth = 0u;
            pthread_mutex_unlock(cs_get(src_cs));
        }
        fnv_extradata_depth--;
    }
#endif
    RET(c, 0, 1);
}
SHIM(TryEnterCriticalSection) {
    uint32_t addr = ARG(c, 0);
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION) && !defined(FNV_GAME_FALLOUT3)
    if (addr == FNV_EXTRA_DATA_CS && fnv_deadlock_fix_enabled()) {
        uint32_t sp = REG(c, R_ESP);
        uint32_t caller = sp <= 0xfffffffbu ? G32(sp) : 0u;
        if (caller == FNV_TRY_EXTRA_DATA_RET && fnv_held_src_data_cs == 0u) {
            uint32_t pkR = G32(FNV_DX9_RENDERER_PTR);
            if (pkR >= 0x00400000u && pkR <= 0xfffffe00u) {
                uint32_t src_cs = pkR + FNV_SRC_DATA_CS_OFF;
                pthread_mutex_t *src_m = cs_get(src_cs);
                if (pthread_mutex_trylock(src_m) != 0) {
                    RET(c, 0, 1);
                    return;
                }
                pthread_mutex_t *ed_m = cs_get(addr);
                if (pthread_mutex_trylock(ed_m) != 0) {
                    pthread_mutex_unlock(src_m);
                    RET(c, 0, 1);
                    return;
                }
                fnv_extradata_depth++;
                fnv_held_src_data_cs = src_cs;
                fnv_held_src_data_depth = fnv_extradata_depth;
                RET(c, 1, 1);
                return;
            }
        }
    }
    int ok = pthread_mutex_trylock(cs_get(addr)) == 0;
    if (ok && addr == FNV_EXTRA_DATA_CS) fnv_extradata_depth++;
    RET(c, ok, 1);
#else
    RET(c, pthread_mutex_trylock(cs_get(addr)) == 0, 1);
#endif
}

// interlocked: real atomics on guest memory (with mutex fallback for unaligned guest addresses on ARM64)
static pthread_mutex_t unaligned_ilock = PTHREAD_MUTEX_INITIALIZER;
enum { IL_ADD, IL_XCHG, IL_CMPXCHG };
static uint32_t il_unaligned(uint32_t a, int op, uint32_t val, uint32_t exp) {
    pthread_mutex_lock(&unaligned_ilock);
    uint32_t cur = 0, next = val, ret;
    memcpy(&cur, MEM + a, 4);
    if (op == IL_ADD) { next = cur + val; ret = next; }
    else if (op == IL_XCHG) { ret = cur; }
    else { ret = cur; if (cur != exp) next = cur; }
    memcpy(MEM + a, &next, 4);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&unaligned_ilock);
    return ret;
}
SHIM(InterlockedIncrement) {
    uint32_t a = ARG(c, 0);
    RET(c, !(a & 3) ? __atomic_add_fetch((uint32_t *)(MEM + a), 1, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_ADD, 1, 0), 1);
}
SHIM(InterlockedDecrement) {
    uint32_t a = ARG(c, 0);
    RET(c, !(a & 3) ? __atomic_sub_fetch((uint32_t *)(MEM + a), 1, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_ADD, (uint32_t)-1, 0), 1);
}
SHIM(InterlockedExchange) {
    uint32_t a = ARG(c, 0), v = ARG(c, 1);
    RET(c, !(a & 3) ? __atomic_exchange_n((uint32_t *)(MEM + a), v, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_XCHG, v, 0), 2);
}
SHIM(InterlockedExchangeAdd) {
    uint32_t a = ARG(c, 0), v = ARG(c, 1);
    RET(c, !(a & 3) ? __atomic_fetch_add((uint32_t *)(MEM + a), v, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_ADD, v, 0) - v, 2);
}
SHIM(InterlockedCompareExchange) {
    uint32_t a = ARG(c, 0), v = ARG(c, 1), exp = ARG(c, 2);
    if (!(a & 3)) {
        __atomic_compare_exchange_n((uint32_t *)(MEM + a), &exp, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    } else {
        exp = il_unaligned(a, IL_CMPXCHG, v, exp);
    }
    RET(c, exp, 3);
}

// ---- threads ---------------------------------------------------------------------------------
typedef struct { uint32_t start, param; Obj *obj; uint32_t tid; CPU *cpu; uint32_t exit_code; } ThreadStart;
static _Thread_local ThreadStart *current_thread;
static uint32_t next_tid = 2;
extern int host_run_guest(CPU *c, uint32_t entry);   // host.c: trap-guarded call

static void thread_finished(void *p) {
    ThreadStart *ts=p;
    pthread_mutex_lock(&ts->obj->m);
    ts->obj->done=1;ts->obj->exit_code=ts->exit_code;
    obj_notify_locked(ts->obj);
    pthread_mutex_unlock(&ts->obj->m);
    fprintf(stderr,"[thread] completed tid=%u start=%#x exit=%#x\n",ts->tid,ts->start,ts->exit_code);
    if(ts->cpu)diagnostic_state(ts->cpu,"completed",ts->exit_code);
    current_thread=NULL;free(ts->cpu);free(ts);
}
static void *thread_main(void *p) {
    ThreadStart *ts = p;
    current_thread=ts;
    pthread_cleanup_push(thread_finished,ts);
    if (!getenv("FNV_NO_QOS")) pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);   // game workers
    pthread_mutex_lock(&ts->obj->m);                      // CREATE_SUSPENDED: wait for ResumeThread
    while (ts->obj->suspend > 0) pthread_cond_wait(&ts->obj->cv, &ts->obj->m);
    pthread_mutex_unlock(&ts->obj->m);
    CPU *c = calloc(1, sizeof *c);
    ts->cpu=c;
    host_thread_init(c, 1 << 20);
    P32(REG(c, 272) + 0x24, ts->tid);
    ST(c->r + 4256, 0x027F, 2);
    uint32_t esp = REG(c, R_ESP) - 8;
    P32(esp, HOST_EXIT_THUNK); P32(esp + 4, ts->param);
    SETREG(c, R_ESP, esp);
    diagnostic_state(c,"started",ts->start);
    int result=host_run_guest(c, ts->start);
    ts->exit_code=result?1067:REG(c,R_EAX);
    pthread_cleanup_pop(1);
    return NULL;
}
SHIM(CreateThread) {
    ThreadStart *ts = calloc(1, sizeof *ts);
    ts->start = ARG(c, 2); ts->param = ARG(c, 3); ts->obj = obj_new();
    ts->tid = __atomic_fetch_add(&next_tid, 1, __ATOMIC_SEQ_CST);
    if (ARG(c, 4) & 4) ts->obj->suspend = 1;
    uint32_t h = handle_new(H_THREAD, ts->obj);
    uint32_t tid=ts->tid,start=ts->start,param=ts->param;
    pthread_attr_t at; pthread_attr_init(&at);
    int error=pthread_attr_setstacksize(&at,64u<<20);
    pthread_t th;
    if(!error)error=pthread_create(&th,&at,thread_main,ts);
    pthread_attr_destroy(&at);
    if(error) {
        fprintf(stderr,"[thread] CreateThread FAILED start=%#x pthread_error=%d (%s)\n",start,error,strerror(error));
        handle_close(h);pthread_cond_destroy(&ts->obj->cv);pthread_mutex_destroy(&ts->obj->m);free(ts->obj);free(ts);
        SETERR(error==EINVAL?87:8);RET(c,0,6);return;
    }
    pthread_detach(th);
    if (ARG(c, 5)) P32(ARG(c, 5), tid);
    fprintf(stderr, "[thread] CreateThread start %#x param %#x flags %#x -> handle %#x tid %u\n",start,param,ARG(c,4),h,tid);
    RET(c, h, 6);
}
SHIM(ResumeThread) {
    Obj *o = handle_get(ARG(c, 0), H_THREAD);
    fprintf(stderr, "[thread] ResumeThread(%#x) %s\n", ARG(c, 0), o ? "" : "-> invalid handle");
    if (!o) { RET(c, 0xFFFFFFFFu, 1); return; }
    pthread_mutex_lock(&o->m);
    int prev = o->suspend;
    if (o->suspend > 0) o->suspend--;
    pthread_cond_broadcast(&o->cv);
    pthread_mutex_unlock(&o->m);
    RET(c, (uint32_t)prev, 1);
}
// Suspending a running thread asynchronously is not supported; only the count is tracked.
SHIM(SuspendThread) { Obj *o = handle_get(ARG(c, 0), H_THREAD); RET(c, o ? (uint32_t)o->suspend : 0xFFFFFFFFu, 1); }
SHIM(SetThreadPriority) { RET(c, 1, 2); }
SHIM(SetThreadIdealProcessor) { RET(c, 0, 2); }
SHIM(GetExitCodeThread) {
    Obj *o = handle_get(ARG(c, 0), H_THREAD);
    if (o) P32(ARG(c, 1), o->done ? o->exit_code : 259 /* STILL_ACTIVE */);
    RET(c, o != NULL, 2);
}
SHIM(ExitThread) {
    uint32_t code=ARG(c,0);
    fprintf(stderr,"[host] ExitThread(%u)\n",code);
    if(current_thread)current_thread->exit_code=code;
    pthread_exit(NULL);
}
SHIM(CloseHandle) {
    uint32_t h = ARG(c, 0);
    if (handle_type(h) == H_THREAD) {
        fprintf(stderr, "[thread] CloseHandle(%#x) thread, caller %#x\n", h, G32(REG(c, R_ESP)));
        static int dumped;
        if (!dumped++) {
            uint32_t sp = REG(c, R_ESP);
            fprintf(stderr, "[thread]   stack:");
            for (int i = 0, n = 0; i < 2048 && n < 24; i++) { uint32_t v = G32(sp + 4 * (uint32_t)i); if (v >= 0x401000 && v < 0x1080000) { fprintf(stderr, " %#x", v); n++; } }
            fprintf(stderr, "\n");
        }
    }
    handle_close(h); RET(c, 1, 1);
}

SHIM_TABLE(sync_shims,
    E(CreateEventA) E(CreateEventW) E(OpenEventA) E(SetEvent) E(ResetEvent) E(CreateSemaphoreA) E(ReleaseSemaphore)
    E(CreateMutexA) E(OpenMutexA) E(ReleaseMutex) E(SleepEx)
    E(WaitForSingleObject) E(WaitForSingleObjectEx) E(WaitForMultipleObjects) E(InitializeCriticalSection)
    E(InitializeCriticalSectionAndSpinCount) E(InitializeCriticalSectionEx) E(InitializeSListHead)
    E(DeleteCriticalSection) E(EnterCriticalSection)
    E(LeaveCriticalSection) E(TryEnterCriticalSection) E(InterlockedIncrement) E(InterlockedDecrement)
    E(InterlockedExchange) E(InterlockedExchangeAdd) E(InterlockedCompareExchange) E(CreateThread)
    E(ResumeThread) E(SuspendThread) E(SetThreadPriority) E(SetThreadIdealProcessor) E(GetExitCodeThread)
    E(ExitThread) E(CloseHandle))
