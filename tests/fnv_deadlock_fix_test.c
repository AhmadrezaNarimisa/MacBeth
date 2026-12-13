// Multi-threaded regression tests for Fallout: New Vegas lock-order deadlock fixes (issue #21).
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "shims.h"

uint8_t *MEM;
_Thread_local uint32_t host_last_error;
extern const ShimTable sync_shims;

void host_thread_init(CPU *c, uint32_t size) { (void)c; (void)size; }
void rt_calltrace_dump(void) {}
void rt_call(CPU *c, uint32_t a) { (void)c; (void)a; }
int host_run_guest(CPU *c, uint32_t entry) { (void)c; (void)entry; return 0; }

#define FNV_EXTRA_DATA_CS      0x011f4380u
#define FNV_TRY_EXTRA_DATA_RET 0x0078d1e1u
#define FNV_DX9_RENDERER_PTR   0x011f4748u
#define FNV_SRC_DATA_CS_OFF    0x00000180u

#define FNV_BIPED_FACEGEN_CS   0x011c5cf0u
#define FNV_FACEGEN_MGR_CS     0x011d5a9cu
#define FNV_MODEL_LOADER_PTR   0x011c3b3cu
#define FNV_MODEL_MAP_LOCK_OFF 0x00000020u
#define FNV_CS_LOCK_RET        0x004538f1u
#define FNV_CS_WRAP_RET        0x004538b3u
#define FNV_REMOVE_PARTS_RET   0x004aae90u

#define SYNTH_RENDERER_ADDR    0x01500000u
#define SYNTH_SRC_DATA_CS      (SYNTH_RENDERER_ADDR + FNV_SRC_DATA_CS_OFF)
#define SYNTH_MODEL_LOADER     0x01510000u
#define SYNTH_MODEL_MAP        0x01520000u
#define SYNTH_SPINLOCK_ADDR    (SYNTH_MODEL_MAP + FNV_MODEL_MAP_LOCK_OFF)

static _Thread_local uint32_t tls_stack_base;
static uint32_t next_stack_base = 0x01600000u;
static int failures;

static void check(const char *name, int ok) {
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    fflush(stdout);
    failures += !ok;
}

static ShimFn find_shim(const char *name) {
    for (int i = 0; i < sync_shims.count; i++)
        if (!strcmp(sync_shims.list[i].name, name))
            return sync_shims.list[i].fn;
    abort();
}

static uint32_t ensure_stack(void) {
    if (!tls_stack_base)
        tls_stack_base = __atomic_fetch_add(&next_stack_base, 0x4000u, __ATOMIC_RELAXED);
    return tls_stack_base;
}

static uint32_t call_cs_full(const char *name, uint32_t cs_addr, uint32_t tid,
                             uint32_t ret0, uint32_t ret1, uint32_t ret2) {
    uint32_t base = ensure_stack();
    uint32_t sp = base + 0x1000u;
    uint32_t ebp0 = base + 0x1100u;
    uint32_t ebp1 = base + 0x1200u;
    uint32_t teb = base + 0x2000u;

    CPU c = {0};
    SETREG(&c, R_ESP, sp);
    SETREG(&c, 20, ebp0); // R_EBP
    SETREG(&c, 272, teb);
    P32(teb + 0x24u, tid);
    P32(sp, ret0);
    P32(sp + 4u, cs_addr);
    P32(ebp0, ebp1);
    P32(ebp0 + 4u, ret1);
    P32(ebp1, 0u);
    P32(ebp1 + 4u, ret2);

    find_shim(name)(&c);
    return REG(&c, R_EAX);
}

static uint32_t call_cs(const char *name, uint32_t cs_addr, uint32_t tid, uint32_t ret0) {
    return call_cs_full(name, cs_addr, tid, ret0, 0x111111u, 0x222222u);
}

// Guest BSSpinLock helpers matching g_40fbf0 / g_40fba0.
static void spin_lock(uint32_t addr, uint32_t tid) {
    uint32_t *owner = (uint32_t *)(void *)(MEM + addr);
    uint32_t *rec = (uint32_t *)(void *)(MEM + addr + 4u);
    if (__atomic_load_n(owner, __ATOMIC_RELAXED) == tid) {
        __atomic_store_n(rec, __atomic_load_n(rec, __ATOMIC_RELAXED) + 1u, __ATOMIC_RELAXED);
        return;
    }
    unsigned spins = 0;
    for (;;) {
        uint32_t zero = 0u;
        if (__atomic_compare_exchange_n(owner, &zero, tid, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
            __atomic_store_n(rec, 1u, __ATOMIC_RELAXED);
            return;
        }
        if (++spins < 10000u) sched_yield();
        else usleep(1000);
    }
}

static void spin_unlock(uint32_t addr) {
    uint32_t *owner = (uint32_t *)(void *)(MEM + addr);
    uint32_t *rec = (uint32_t *)(void *)(MEM + addr + 4u);
    uint32_t r = __atomic_load_n(rec, __ATOMIC_RELAXED) - 1u;
    __atomic_store_n(rec, r, __ATOMIC_RELAXED);
    if (r == 0u)
        __atomic_store_n(owner, 0u, __ATOMIC_RELEASE);
}

// Reusable pthread barrier (macOS lacks pthread_barrier_t).
typedef struct {
    pthread_mutex_t m;
    pthread_cond_t cv;
    unsigned count, arrived, gen;
} Barrier;

static void barrier_init(Barrier *b, unsigned count) {
    pthread_mutex_init(&b->m, NULL);
    pthread_cond_init(&b->cv, NULL);
    b->count = count;
    b->arrived = 0;
    b->gen = 0;
}

static void barrier_wait(Barrier *b) {
    pthread_mutex_lock(&b->m);
    unsigned g = b->gen;
    if (++b->arrived == b->count) {
        b->arrived = 0;
        b->gen++;
        pthread_cond_broadcast(&b->cv);
    } else {
        while (g == b->gen)
            pthread_cond_wait(&b->cv, &b->m);
    }
    pthread_mutex_unlock(&b->m);
}

// ---- Helper thread to probe TryEnterCriticalSection from another thread ----------------------
typedef struct {
    uint32_t cs_addr;
    uint32_t ret0;
    uint32_t result;
    int release_if_acquired;
} ProbeArgs;

static void *probe_try_enter(void *p) {
    ProbeArgs *a = p;
    a->result = call_cs("TryEnterCriticalSection", a->cs_addr, 99u, a->ret0);
    if (a->result && a->release_if_acquired)
        call_cs("LeaveCriticalSection", a->cs_addr, 99u, 0xaaaau);
    return NULL;
}

static uint32_t try_from_other_thread(uint32_t cs_addr, uint32_t ret0) {
    ProbeArgs a = {cs_addr, ret0, 0, 1};
    pthread_t th;
    pthread_create(&th, NULL, probe_try_enter, &a);
    pthread_join(th, NULL);
    return a.result;
}

// ---- Hang #1 stress test ---------------------------------------------------------------------
typedef struct {
    Barrier start;
    int iters;
    int loading_acquired;
} Hang1Stress;

static void *hang1_main_thread(void *p) {
    Hang1Stress *s = p;
    barrier_wait(&s->start);
    for (int i = 0; i < s->iters; i++) {
        call_cs("EnterCriticalSection", SYNTH_SRC_DATA_CS, 1u, 0x00e6dc55u);
        call_cs("EnterCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x00a5bfafu);
        call_cs("LeaveCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x00a5bff8u);
        call_cs("LeaveCriticalSection", SYNTH_SRC_DATA_CS, 1u, 0x00e6dc6eu);
    }
    return NULL;
}

static void *hang1_loading_thread(void *p) {
    Hang1Stress *s = p;
    barrier_wait(&s->start);
    int acquired = 0;
    for (int i = 0; i < s->iters; i++) {
        if (call_cs("TryEnterCriticalSection", FNV_EXTRA_DATA_CS, 12u, FNV_TRY_EXTRA_DATA_RET)) {
            acquired++;
            // Simulate PrepareTextureForRendering (0x00e90b10) entering pkR+0x180 recursively.
            call_cs("EnterCriticalSection", SYNTH_SRC_DATA_CS, 12u, 0x00e90b30u);
            call_cs("LeaveCriticalSection", SYNTH_SRC_DATA_CS, 12u, 0x00e90b60u);
            // Simulate recursive NiObjectNET::GetExtraData inside RenderMenu.
            call_cs("EnterCriticalSection", FNV_EXTRA_DATA_CS, 12u, 0x00a5bdfbu);
            call_cs("LeaveCriticalSection", FNV_EXTRA_DATA_CS, 12u, 0x00a5be57u);
            call_cs("LeaveCriticalSection", FNV_EXTRA_DATA_CS, 12u, 0x0082f201u);
        }
    }
    s->loading_acquired = acquired;
    return NULL;
}

// ---- Hang #2 deterministic 3-thread cycle + concurrent stress --------------------------------
typedef struct {
    Barrier ready;
    Barrier next_iter;
    int iters;
    int spinlock_restored_ok;
} Hang2Cycle;

static void *hang2_main_thread(void *p) {
    Hang2Cycle *c = p;
    for (int i = 0; i < c->iters; i++) {
        call_cs("EnterCriticalSection", FNV_BIPED_FACEGEN_CS, 1u, 0x004538f1u);
        barrier_wait(&c->ready);
        call_cs("EnterCriticalSection", FNV_FACEGEN_MGR_CS, 1u, 0x004538f1u);
        call_cs("LeaveCriticalSection", FNV_FACEGEN_MGR_CS, 1u, 0x0082f201u);
        call_cs("LeaveCriticalSection", FNV_BIPED_FACEGEN_CS, 1u, 0x0082f201u);
        barrier_wait(&c->next_iter);
    }
    return NULL;
}

static void *hang2_queued_head_thread(void *p) {
    Hang2Cycle *c = p;
    for (int i = 0; i < c->iters; i++) {
        call_cs("EnterCriticalSection", FNV_FACEGEN_MGR_CS, 14u, 0x004538f1u);
        barrier_wait(&c->ready);
        spin_lock(SYNTH_SPINLOCK_ADDR, 14u);
        spin_unlock(SYNTH_SPINLOCK_ADDR);
        call_cs("LeaveCriticalSection", FNV_FACEGEN_MGR_CS, 14u, 0x0082f201u);
        barrier_wait(&c->next_iter);
    }
    return NULL;
}

static void *hang2_remove_parts_thread(void *p) {
    Hang2Cycle *c = p;
    int ok = 1;
    for (int i = 0; i < c->iters; i++) {
        spin_lock(SYNTH_SPINLOCK_ADDR, 15u);
        barrier_wait(&c->ready);
        // Exact EBP/ESP chain of BipedAnim::RemoveAllParts (0x004aae70) -> g_4538a0 -> g_4538e0 -> EnterCriticalSection.
        call_cs_full("EnterCriticalSection", FNV_BIPED_FACEGEN_CS, 15u,
                     FNV_CS_LOCK_RET, FNV_CS_WRAP_RET, FNV_REMOVE_PARTS_RET);
        if (G32(SYNTH_SPINLOCK_ADDR) != 15u || G32(SYNTH_SPINLOCK_ADDR + 4u) != 1u)
            ok = 0;
        call_cs("LeaveCriticalSection", FNV_BIPED_FACEGEN_CS, 15u, 0x0082f201u);
        spin_unlock(SYNTH_SPINLOCK_ADDR);
        barrier_wait(&c->next_iter);
    }
    c->spinlock_restored_ok = ok;
    return NULL;
}

typedef struct {
    Barrier start;
    int iters;
    int ok;
} Hang2Stress;

static void *hang2_stress_main(void *p) {
    Hang2Stress *s = p;
    barrier_wait(&s->start);
    for (int i = 0; i < s->iters; i++) {
        call_cs("EnterCriticalSection", FNV_BIPED_FACEGEN_CS, 1u, 0x004538f1u);
        call_cs("EnterCriticalSection", FNV_FACEGEN_MGR_CS, 1u, 0x004538f1u);
        call_cs("LeaveCriticalSection", FNV_FACEGEN_MGR_CS, 1u, 0x0082f201u);
        call_cs("LeaveCriticalSection", FNV_BIPED_FACEGEN_CS, 1u, 0x0082f201u);
    }
    return NULL;
}

static void *hang2_stress_head(void *p) {
    Hang2Stress *s = p;
    barrier_wait(&s->start);
    for (int i = 0; i < s->iters; i++) {
        call_cs("EnterCriticalSection", FNV_FACEGEN_MGR_CS, 14u, 0x004538f1u);
        spin_lock(SYNTH_SPINLOCK_ADDR, 14u);
        spin_unlock(SYNTH_SPINLOCK_ADDR);
        call_cs("LeaveCriticalSection", FNV_FACEGEN_MGR_CS, 14u, 0x0082f201u);
    }
    return NULL;
}

static void *hang2_stress_remove(void *p) {
    Hang2Stress *s = p;
    int ok = 1;
    barrier_wait(&s->start);
    for (int i = 0; i < s->iters; i++) {
        spin_lock(SYNTH_SPINLOCK_ADDR, 15u);
        call_cs_full("EnterCriticalSection", FNV_BIPED_FACEGEN_CS, 15u,
                     FNV_CS_LOCK_RET, FNV_CS_WRAP_RET, FNV_REMOVE_PARTS_RET);
        if (G32(SYNTH_SPINLOCK_ADDR) != 15u || G32(SYNTH_SPINLOCK_ADDR + 4u) != 1u)
            ok = 0;
        call_cs("LeaveCriticalSection", FNV_BIPED_FACEGEN_CS, 15u, 0x0082f201u);
        spin_unlock(SYNTH_SPINLOCK_ADDR);
    }
    s->ok = ok;
    return NULL;
}

// ---- Safety check: non-RemoveAllParts caller or recursion > 1 must NOT release spinlock ------
typedef struct {
    int mode; // 0 = wrong caller, 1 = recursion > 1
    int saw_released;
} SafetyCtx;

static void *safety_contender(void *p) {
    SafetyCtx *ctx = p;
    spin_lock(SYNTH_SPINLOCK_ADDR, 20u);
    if (ctx->mode == 1)
        spin_lock(SYNTH_SPINLOCK_ADDR, 20u); // recursion == 2

    if (ctx->mode == 0) {
        // Different caller chain: must NOT touch ModelMap spinlock while waiting on 0x011c5cf0.
        call_cs_full("EnterCriticalSection", FNV_BIPED_FACEGEN_CS, 20u,
                     FNV_CS_LOCK_RET, FNV_CS_WRAP_RET, 0x004ae7cdu);
    } else {
        // Exact RemoveAllParts chain, but recursion == 2: must NOT release ModelMap spinlock.
        call_cs_full("EnterCriticalSection", FNV_BIPED_FACEGEN_CS, 20u,
                     FNV_CS_LOCK_RET, FNV_CS_WRAP_RET, FNV_REMOVE_PARTS_RET);
    }

    call_cs("LeaveCriticalSection", FNV_BIPED_FACEGEN_CS, 20u, 0x0082f201u);
    if (ctx->mode == 1)
        spin_unlock(SYNTH_SPINLOCK_ADDR);
    spin_unlock(SYNTH_SPINLOCK_ADDR);
    return NULL;
}

static int run_safety_case(int mode) {
    SafetyCtx ctx = {mode, 0};
    call_cs("EnterCriticalSection", FNV_BIPED_FACEGEN_CS, 1u, 0x004538f1u);
    pthread_t th;
    pthread_create(&th, NULL, safety_contender, &ctx);
    // Give the contender thread time to acquire the spinlock and block on 0x011c5cf0.
    for (int i = 0; i < 50; i++) {
        if (G32(SYNTH_SPINLOCK_ADDR) == 20u) break;
        usleep(1000);
    }
    usleep(15000);
    uint32_t owner_while_blocked = G32(SYNTH_SPINLOCK_ADDR);
    uint32_t rec_while_blocked = G32(SYNTH_SPINLOCK_ADDR + 4u);
    call_cs("LeaveCriticalSection", FNV_BIPED_FACEGEN_CS, 1u, 0x0082f201u);
    pthread_join(th, NULL);
    uint32_t expected_rec = mode == 1 ? 2u : 1u;
    return owner_while_blocked == 20u && rec_while_blocked == expected_rec;
}

int main(void) {
    MEM = calloc(1, 32u << 20);
    if (!MEM) abort();
    setenv("FNV_NO_QOS", "1", 1);

    // Initialize synthetic FNV globals and CS objects.
    P32(FNV_DX9_RENDERER_PTR, SYNTH_RENDERER_ADDR);
    P32(FNV_MODEL_LOADER_PTR, SYNTH_MODEL_LOADER);
    P32(SYNTH_MODEL_LOADER, SYNTH_MODEL_MAP);
    call_cs("InitializeCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x100u);
    call_cs("InitializeCriticalSection", SYNTH_SRC_DATA_CS, 1u, 0x100u);
    call_cs("InitializeCriticalSection", FNV_BIPED_FACEGEN_CS, 1u, 0x100u);
    call_cs("InitializeCriticalSection", FNV_FACEGEN_MGR_CS, 1u, 0x100u);

#if defined(FNV_GAME_SKYRIM) || defined(FNV_GAME_OBLIVION) || defined(FNV_GAME_FALLOUT3)
    int expect_enabled = 0;
#else
    const char *disabled_env = getenv("FNV_NO_DEADLOCK_FIX");
    int expect_enabled = !(disabled_env && disabled_env[0] && disabled_env[0] != '0');
#endif

    // ---- Test 1A: LoadingMenu TryEnter(0x011f4380) when Main holds pkR+0x180 -----------------
    call_cs("EnterCriticalSection", SYNTH_SRC_DATA_CS, 1u, 0x00e6dc55u);
    uint32_t try_while_src_held = try_from_other_thread(FNV_EXTRA_DATA_CS, FNV_TRY_EXTRA_DATA_RET);
    if (expect_enabled) {
        check("hang1: LoadingMenu TryEnter fails while pkR+0x180 held", try_while_src_held == 0u);
        // Main can still acquire 0x011f4380 immediately without deadlocking.
        call_cs("EnterCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x00a5bfafu);
        call_cs("LeaveCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x00a5bff8u);
    } else {
        check("disabled: LoadingMenu TryEnter ignores pkR+0x180", try_while_src_held == 1u);
    }
    call_cs("LeaveCriticalSection", SYNTH_SRC_DATA_CS, 1u, 0x00e6dc6eu);

    if (!expect_enabled) {
        // In disabled/non-FNV mode we only verify isolation and exit cleanly (the deadlock cycles
        // would intentionally hang without the fix).
        return failures ? 1 : 0;
    }

    // ---- Test 1B: LoadingMenu acquires BOTH locks and preserves pkR+0x180 across recursion ---
    uint32_t ok = call_cs("TryEnterCriticalSection", FNV_EXTRA_DATA_CS, 1u, FNV_TRY_EXTRA_DATA_RET);
    check("hang1: LoadingMenu TryEnter succeeds when free", ok == 1u);
    check("hang1: pkR+0x180 is held after LoadingMenu TryEnter",
          try_from_other_thread(SYNTH_SRC_DATA_CS, 0xbbbbu) == 0u);

    // Recursive Enter/Leave on 0x011f4380 must NOT release pkR+0x180 early.
    call_cs("EnterCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x00a5bdfbu);
    call_cs("LeaveCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x00a5be57u);
    check("hang1: pkR+0x180 stays held after inner ExtraData Leave",
          try_from_other_thread(SYNTH_SRC_DATA_CS, 0xbbbbu) == 0u);

    // Recursive Enter/Leave on pkR+0x180 (PrepareTextureForRendering) must also keep it held.
    call_cs("EnterCriticalSection", SYNTH_SRC_DATA_CS, 1u, 0x00e90b30u);
    call_cs("LeaveCriticalSection", SYNTH_SRC_DATA_CS, 1u, 0x00e90b60u);
    check("hang1: pkR+0x180 stays held after inner PrepareTexture Leave",
          try_from_other_thread(SYNTH_SRC_DATA_CS, 0xbbbbu) == 0u);

    // Outer LeaveCriticalSection(0x011f4380) releases BOTH 0x011f4380 and pkR+0x180.
    call_cs("LeaveCriticalSection", FNV_EXTRA_DATA_CS, 1u, 0x0082f201u);
    check("hang1: pkR+0x180 released after outer ExtraData Leave",
          try_from_other_thread(SYNTH_SRC_DATA_CS, 0xbbbbu) == 1u);
    check("hang1: 0x011f4380 released after outer ExtraData Leave",
          try_from_other_thread(FNV_EXTRA_DATA_CS, 0xbbbbu) == 1u);

    // ---- Test 1C: Concurrent 2-thread Hang #1 stress test ------------------------------------
    Hang1Stress h1 = {.iters = 5000, .loading_acquired = 0};
    barrier_init(&h1.start, 2);
    pthread_t t_main, t_load;
    pthread_create(&t_main, NULL, hang1_main_thread, &h1);
    pthread_create(&t_load, NULL, hang1_loading_thread, &h1);
    pthread_join(t_main, NULL);
    pthread_join(t_load, NULL);
    check("hang1: 5000-iter 2-thread stress completes without deadlock", h1.loading_acquired > 0);

    // ---- Test 2A: Deterministic 3-thread Hang #2 cycle (50 iterations) -----------------------
    Hang2Cycle h2 = {.iters = 50, .spinlock_restored_ok = 0};
    barrier_init(&h2.ready, 3);
    barrier_init(&h2.next_iter, 3);
    pthread_t th_m, th_h, th_r;
    pthread_create(&th_m, NULL, hang2_main_thread, &h2);
    pthread_create(&th_h, NULL, hang2_queued_head_thread, &h2);
    pthread_create(&th_r, NULL, hang2_remove_parts_thread, &h2);
    pthread_join(th_m, NULL);
    pthread_join(th_h, NULL);
    pthread_join(th_r, NULL);
    check("hang2: 50-iter deterministic 3-thread cycle resolves with ModelMap spinlock restored",
          h2.spinlock_restored_ok && G32(SYNTH_SPINLOCK_ADDR) == 0u && G32(SYNTH_SPINLOCK_ADDR + 4u) == 0u);

    // ---- Test 2B: Concurrent 3-thread Hang #2 stress test (2000 iterations) ------------------
    Hang2Stress h2s = {.iters = 2000, .ok = 0};
    barrier_init(&h2s.start, 3);
    pthread_create(&th_m, NULL, hang2_stress_main, &h2s);
    pthread_create(&th_h, NULL, hang2_stress_head, &h2s);
    pthread_create(&th_r, NULL, hang2_stress_remove, &h2s);
    pthread_join(th_m, NULL);
    pthread_join(th_h, NULL);
    pthread_join(th_r, NULL);
    check("hang2: 2000-iter 3-thread stress completes without deadlock",
          h2s.ok && G32(SYNTH_SPINLOCK_ADDR) == 0u && G32(SYNTH_SPINLOCK_ADDR + 4u) == 0u);

    // ---- Test 2C: Safety guards (wrong caller & recursion > 1) -------------------------------
    check("hang2: non-RemoveAllParts caller does not release ModelMap spinlock", run_safety_case(0));
    check("hang2: ModelMap recursion > 1 does not release ModelMap spinlock", run_safety_case(1));

    return failures ? 1 : 0;
}
