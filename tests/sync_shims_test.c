// Test the actual exported Win32 shims with real host pthreads and waitable objects.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include "shims.h"
uint8_t *MEM;
_Thread_local uint32_t host_last_error;
extern const ShimTable sync_shims;
#ifdef FNV_TEST_DIAGNOSTICS
void host_sync_diagnostics(CPU *);
#endif
#ifdef RT_CALLTRACE
_Thread_local uint32_t rt_ct_ring[256],rt_ct_pos;
#endif
static _Thread_local uint32_t call_sp;
static uint32_t next_sp=0x1000,next_guest=0x80000,entries;
static int failures;
static void check(const char *name,int ok){printf("%s: %s\n",ok?"PASS":"FAIL",name);fflush(stdout);failures+=!ok;}
static uint32_t invoke(const char *name,const uint32_t *args,int count){
    if(!call_sp)call_sp=__atomic_fetch_add(&next_sp,0x1000,__ATOMIC_RELAXED);
    CPU c={0};SETREG(&c,R_ESP,call_sp);P32(call_sp,0xabc);
    SETREG(&c,272,call_sp+0x800);P32(call_sp+0x824,1);
    for(int i=0;i<count;i++)P32(call_sp+4+4*i,args[i]);
    for(int i=0;i<sync_shims.count;i++)if(!strcmp(sync_shims.list[i].name,name)){sync_shims.list[i].fn(&c);return REG(&c,R_EAX);}
    abort();
}
#define CALL(name,...) invoke(name,(uint32_t[]){__VA_ARGS__},sizeof((uint32_t[]){__VA_ARGS__})/4)
// The historical module under comparison exports a smaller shim table, so a test that needs a newer
// entry point has to ask first instead of aborting inside invoke().
static int has_shim(const char *name){
    for(int i=0;i<sync_shims.count;i++)if(!strcmp(sync_shims.list[i].name,name))return 1;
    return 0;
}
void host_thread_init(CPU *c,uint32_t size){
    (void)size;uint32_t base=__atomic_fetch_add(&next_guest,0x4000,__ATOMIC_RELAXED);
    SETREG(c,R_ESP,base+0x2000);SETREG(c,272,base+0x3000);
}
void rt_calltrace_dump(void){}
int host_run_guest(CPU *c,uint32_t entry){
    __atomic_fetch_add(&entries,1,__ATOMIC_RELAXED);
    if(entry==2){uint32_t sp=REG(c,R_ESP);P32(sp+4,55);for(int i=0;i<sync_shims.count;i++)if(!strcmp(sync_shims.list[i].name,"ExitThread"))sync_shims.list[i].fn(c);abort();}
    SETREG(c,R_EAX,7);return 0;
}
static uint64_t ns(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return (uint64_t)t.tv_sec*1000000000ull+t.tv_nsec;}
static void *signal_later(void *p){usleep(20000);CALL("SetEvent",(uint32_t)(uintptr_t)p);return NULL;}
static uint32_t event(int manual,int signaled){return CALL("CreateEventA",0,manual,signaled,0);}

// ---- critical section stress -------------------------------------------------------------------
// Covers the lock-free cs_get() fast path, concurrent first-entry (cold) creation on shared and
// distinct addresses, recursive re-entry, TryEnterCriticalSection contention and mutual exclusion.
enum { CS_THREADS = 8, CS_ITERS = 4000, CS_RESERVED = 4 };
static uint32_t cs_arrived, cs_go;       // gate: aligns every thread on the cold first-entry
static uint32_t cs_shared[CS_RESERVED];  // CS_RESERVED addresses contended by every thread
static uint32_t cs_counter;              // protected by cs_shared[0]
static uint32_t cs_owner;                // 0 = unlocked, else the owning thread id + 1
static uint32_t cs_errors;               // protected by cs_shared[0]
static uint32_t cs_try_wins;             // TryEnter from the owner must always succeed
static uint32_t cs_hold_addr, cs_hold_in, cs_hold_out;

// Start gate (macOS has no pthread_barrier_t): everyone waits until main releases them together.
static void cs_wait_gate(void){
    __atomic_fetch_add(&cs_arrived,1,__ATOMIC_SEQ_CST);
    while(!__atomic_load_n(&cs_go,__ATOMIC_ACQUIRE))sched_yield();
}

// Holds one address across a TryEnterCriticalSection from the main thread.
static void *cs_holder(void *p) {
    (void)p;
    CALL("EnterCriticalSection",cs_hold_addr);
    CALL("SetEvent",cs_hold_in);
    CALL("WaitForSingleObject",cs_hold_out,2000);
    CALL("LeaveCriticalSection",cs_hold_addr);
    return NULL;
}

static void *cs_worker(void *p) {
    uint32_t id=(uint32_t)(uintptr_t)p, mine=0x70000u+0x100u*id;
    // Every thread enters the SAME cold addresses at the same instant (concurrent first-entry).
    cs_wait_gate();
    for(uint32_t i=0;i<CS_RESERVED-1u;i++)CALL("EnterCriticalSection",cs_shared[i]);
    for(uint32_t i=CS_RESERVED-1u;i>0;i--)CALL("LeaveCriticalSection",cs_shared[i-1]);
    // Recursive re-entry on a fresh address: both levels resolve through the same node.
    CALL("EnterCriticalSection",mine);
    CALL("EnterCriticalSection",mine);
    CALL("LeaveCriticalSection",mine);
    CALL("LeaveCriticalSection",mine);
    for(int i=0;i<CS_ITERS;i++){
        CALL("EnterCriticalSection",cs_shared[0]);
        if(__atomic_load_n(&cs_owner,__ATOMIC_RELAXED))__atomic_fetch_add(&cs_errors,1,__ATOMIC_RELAXED);
        __atomic_store_n(&cs_owner,id+1u,__ATOMIC_RELAXED);
        uint32_t v=__atomic_load_n(&cs_counter,__ATOMIC_RELAXED);
        __atomic_store_n(&cs_counter,v+1u,__ATOMIC_RELAXED);
        __atomic_store_n(&cs_owner,0u,__ATOMIC_RELAXED);
        // Distinct per-thread address: concurrent cold creation on private buckets as well.
        CALL("EnterCriticalSection",mine+4u);CALL("LeaveCriticalSection",mine+4u);
        // TryEnterCriticalSection from the owning thread always wins (recursive mutex).
        CALL("EnterCriticalSection",cs_shared[2]);
        uint32_t r=CALL("TryEnterCriticalSection",cs_shared[2]);
        if(r){__atomic_fetch_add(&cs_try_wins,1,__ATOMIC_RELAXED);CALL("LeaveCriticalSection",cs_shared[2]);}
        else __atomic_fetch_add(&cs_errors,1,__ATOMIC_RELAXED);
        CALL("LeaveCriticalSection",cs_shared[2]);
        CALL("LeaveCriticalSection",cs_shared[0]);
        if(!(i&63))sched_yield();
    }
    return NULL;
}

// Delayed signal helper: records the instant it signals so the waiter can measure wakeup latency.
typedef struct Lat { uint32_t handle; uint64_t at_ns; useconds_t delay_us; const char *op; } Lat;
static void *signal_lat(void *p) {
    Lat *l = p;
    if (l->delay_us) usleep(l->delay_us);
    l->at_ns = ns();
    if (l->op[0] == 's') CALL("SetEvent", l->handle);
    else if (l->op[0] == 'r') CALL("ReleaseSemaphore", l->handle, 1, 0);
    else CALL("ReleaseMutex", l->handle);
    return NULL;
}

// Concurrent overlapping waiters: every helper blocks in WaitForMultipleObjects on its own pair.
enum { MW_WAITERS = 5 };
static uint32_t mw_results[MW_WAITERS], mw_done;
static uint32_t mw_handles[MW_WAITERS][3];
static void *mw_waiter(void *p) {
    uint32_t id = (uint32_t)(uintptr_t)p;
    uint32_t arr = 0x54000u + 0x20u * id;
    for (int i = 0; i < 2; i++) P32(arr + 4 * (uint32_t)i, mw_handles[id][i]);
    mw_results[id] = CALL("WaitForMultipleObjects", 2, arr, mw_handles[id][2], 5000);
    __atomic_fetch_add(&mw_done, 1, __ATOMIC_RELEASE);
    return NULL;
}

// ReleaseMutex wakeup probe: a helper thread owns the mutex until it releases it.
static uint32_t mutex_probe[2];
static uint64_t mutex_released_ns;
static void *mutex_holder(void *p) {
    (void)p;
    CALL("WaitForSingleObject", mutex_probe[0], 5000);     // take ownership
    CALL("SetEvent", mutex_probe[1]);                      // handshake: main may start waiting
    usleep(3000);
    mutex_released_ns = ns();
    CALL("ReleaseMutex", mutex_probe[0]);
    return NULL;
}

int main(void){
    MEM=calloc(1,4<<20);setenv("FNV_NO_QOS","1",1);setenv("FNV_TRACE_SYNC","1",1);
    uint32_t a=event(0,1),b=event(0,0);P32(0x50000,a);P32(0x50004,b);
    check("wait-all unsatisfied returns timeout",CALL("WaitForMultipleObjects",2,0x50000,1,0)==0x102);
    check("wait-all preserves auto-reset signal on timeout",CALL("WaitForSingleObject",a,0)==0);
    uint32_t s1=CALL("CreateSemaphoreA",0,1,3,0),s2=CALL("CreateSemaphoreA",0,0,3,0);
    P32(0x50000,s1);P32(0x50004,s2);CALL("WaitForMultipleObjects",2,0x50000,1,0);
    check("wait-all preserves semaphore count on timeout",CALL("WaitForSingleObject",s1,0)==0);
    a=event(0,1);b=event(0,0);P32(0x50000,a);P32(0x50004,b);
    pthread_t producer;pthread_create(&producer,NULL,signal_later,(void *)(uintptr_t)b);
    uint32_t r=CALL("WaitForMultipleObjects",2,0x50000,1,200);pthread_join(producer,NULL);
    check("wait-all completes after second event arrives",r==0);
    check("successful wait-all consumes both auto-reset events",CALL("WaitForSingleObject",a,0)==0x102&&CALL("WaitForSingleObject",b,0)==0x102);
    a=event(1,0);b=event(1,1);P32(0x50000,a);P32(0x50004,b);
    check("wait-any returns signaled index",CALL("WaitForMultipleObjects",2,0x50000,0,0)==1);
    CALL("SetEvent",a);check("wait-any chooses lowest signaled index",CALL("WaitForMultipleObjects",2,0x50000,0,0)==0);
    host_last_error=0;check("invalid single wait reports invalid handle",CALL("WaitForSingleObject",0xffff,0)==0xffffffffu&&host_last_error==6);
    // Cross a second boundary, where an unsigned nanosecond subtraction used to expire early.
    for(;;){uint64_t part=ns()%1000000000ull;if(part>=940000000&&part<960000000)break;usleep(1000);}
    CALL("ResetEvent",a);uint64_t before=ns();r=CALL("WaitForMultipleObjects",1,0x50000,0,120);uint64_t elapsed=ns()-before;
    check("finite wait spans monotonic second boundary",r==0x102&&elapsed>=110000000ull);
    uint32_t h=CALL("CreateThread",0,0,1,0,0,0);r=CALL("WaitForSingleObject",h,1000);CALL("GetExitCodeThread",h,0x51000);
    check("normal thread return signals and records exit code",h&&r==0&&G32(0x51000)==7);
    h=CALL("CreateThread",0,0,2,0,0,0);r=CALL("WaitForSingleObject",h,1000);CALL("GetExitCodeThread",h,0x51000);
    check("ExitThread signals and records explicit exit code",h&&r==0&&G32(0x51000)==55);
    uint32_t count=__atomic_load_n(&entries,__ATOMIC_RELAXED);h=CALL("CreateThread",0,0,1,0,4,0);
    check("CREATE_SUSPENDED does not execute early",h&&CALL("WaitForSingleObject",h,20)==0x102&&__atomic_load_n(&entries,__ATOMIC_RELAXED)==count);
    check("ResumeThread releases suspended worker",CALL("ResumeThread",h)==1&&CALL("WaitForSingleObject",h,1000)==0);
    // Multi-threaded CriticalSection stress: lock-free fast path, cold creation races, recursion,
    // try-enter contention and mutual exclusion.
    {
        cs_shared[0]=0x60000;cs_shared[1]=0x60040;cs_shared[2]=0x60080;cs_shared[3]=0x600c0;
        // InitializeCriticalSection zeroes the guest block and warms the node.
        for(int i=0;i<CS_RESERVED;i++)CALL("InitializeCriticalSection",cs_shared[i]);
        // Wipe the guest blocks again: EnterCriticalSection must still work on a raw address.
        for(int i=0;i<CS_RESERVED;i++)memset(MEM+cs_shared[i],0xCC,24);
        pthread_t th[CS_THREADS];
        for(uint32_t i=0;i<CS_THREADS;i++)pthread_create(&th[i],NULL,cs_worker,(void*)(uintptr_t)i);
        while(__atomic_load_n(&cs_arrived,__ATOMIC_ACQUIRE)<CS_THREADS)usleep(200);
        __atomic_store_n(&cs_go,1,__ATOMIC_RELEASE);
        for(uint32_t i=0;i<CS_THREADS;i++)pthread_join(th[i],NULL);
        check("concurrent cold CS creation has exactly one owner at a time",__atomic_load_n(&cs_errors,__ATOMIC_RELAXED)==0);
        check("CS mutual exclusion counter is exact",__atomic_load_n(&cs_counter,__ATOMIC_RELAXED)==(uint32_t)CS_THREADS*CS_ITERS);
        check("TryEnterCriticalSection from the owner always succeeds",__atomic_load_n(&cs_try_wins,__ATOMIC_RELAXED)==(uint32_t)CS_THREADS*CS_ITERS);
        check("recursive re-entry on the fast path balances",CALL("TryEnterCriticalSection",cs_shared[0])==1&&CALL("LeaveCriticalSection",cs_shared[0])==0);
        // Deterministic TryEnter contention: a foreign owner must make it fail.
        cs_hold_addr=cs_shared[3];cs_hold_in=event(0,0);cs_hold_out=event(0,0);
        pthread_t holder;pthread_create(&holder,NULL,cs_holder,NULL);
        r=CALL("WaitForSingleObject",cs_hold_in,2000);
        int blocked=r==0&&CALL("TryEnterCriticalSection",cs_shared[3])==0;
        CALL("SetEvent",cs_hold_out);pthread_join(holder,NULL);
        check("TryEnterCriticalSection fails while another thread owns",blocked);
        check("TryEnterCriticalSection succeeds after the owner leaves",CALL("TryEnterCriticalSection",cs_shared[3])==1&&CALL("LeaveCriticalSection",cs_shared[3])==0);

    }
    // ---- event-driven multi-object waits -----------------------------------------------------
    // The wait must be woken by the signalling operation itself, not by polling: every latency
    // below is measured on the signalling thread's own clock, so a 200 us poll loop would blow
    // the budget out by an order of magnitude.
    {

        // wait-any woken by SetEvent: the signal must wake the waiter directly. A usleep(200)
        // poll loop adds up to a full 200 us of latency per wait, so a large majority of the
        // cycles below land well inside that granularity only on the event-driven path.
        {
            enum { CYCLES = 16 };
            int fast = 0;
            double worst_us = 0.0, total_us = 0.0;
            for (int c = 0; c < CYCLES; c++) {
                uint32_t e0 = event(0, 0), e1 = event(0, 0);
                P32(0x52000, e0); P32(0x52004, e1);
                Lat lat = { e1, 0, 2000, "s" };
                pthread_t th; pthread_create(&th, NULL, signal_lat, &lat);
                r = CALL("WaitForMultipleObjects", 2, 0x52000, 0, 5000);
                uint64_t woke = ns();
                pthread_join(th, NULL);
                if (r != 1 || !lat.at_ns) { worst_us = 1e9; break; }
                double us = (double)(woke - lat.at_ns) / 1000.0;
                if (us > worst_us) worst_us = us;
                total_us += us;
                if (us < 100.0) fast++;
            }
            check("wait-any woken by SetEvent returns the signaled index", r == 1);
            // The historical usleep(200) poll averages several milliseconds per wakeup (worst case
            // is a full poll period plus the usleep granularity); an event-driven wakeup averages
            // well under a millisecond even with the scheduler in the way.
            check("wait-any wakes promptly on SetEvent (no polling)",
                  fast >= CYCLES / 2 && total_us / CYCLES < 1000.0);
            (void)worst_us;
        }
        // wait-any woken by ReleaseSemaphore
        {
            uint32_t e0 = event(0, 0), sem = CALL("CreateSemaphoreA", 0, 0, 4, 0);
            P32(0x52000, e0); P32(0x52004, sem);
            Lat lat = { sem, 0, 3000, "r" };
            pthread_t th; pthread_create(&th, NULL, signal_lat, &lat);
            r = CALL("WaitForMultipleObjects", 2, 0x52000, 0, 5000);
            uint64_t woke = ns();
            pthread_join(th, NULL);
            check("wait-any wakes on ReleaseSemaphore", r == 1 && lat.at_ns && woke - lat.at_ns < 50000000ull);
        }
        // wait-any woken by ReleaseMutex (owned by another thread until it releases)
        if (has_shim("ReleaseMutex")) {
            uint32_t e0 = event(0, 0), mtx = CALL("CreateMutexA", 0, 0, 0);
            P32(0x52000, e0); P32(0x52004, mtx);
            mutex_probe[0] = mtx;
            mutex_probe[1] = event(0, 0);          // handshake: "the helper owns the mutex"
            pthread_t th; pthread_create(&th, NULL, mutex_holder, NULL);
            CALL("WaitForSingleObject", mutex_probe[1], 5000);
            r = CALL("WaitForMultipleObjects", 2, 0x52000, 0, 5000);
            uint64_t woke = ns();
            pthread_join(th, NULL);
            check("wait-any wakes on ReleaseMutex",
                  r == 1 && mutex_released_ns && woke >= mutex_released_ns && woke - mutex_released_ns < 50000000ull);
            CALL("WaitForSingleObject", mtx, 0);   // the wait above acquired it
            CALL("ReleaseMutex", mtx);
        } else {
            printf("SKIP: ReleaseMutex is not exported by this module\n");
        }
        // wait-all across two objects, woken by the second one
        {
            uint32_t e0 = event(0, 0), e1 = event(0, 0);
            P32(0x52000, e0); P32(0x52004, e1);
            Lat lat = { e1, 0, 3000, "s" };
            pthread_t th; pthread_create(&th, NULL, signal_lat, &lat);
            CALL("SetEvent", e0);
            r = CALL("WaitForMultipleObjects", 2, 0x52000, 1, 5000);
            uint64_t woke = ns();
            pthread_join(th, NULL);
            check("wait-all wakes promptly when the last object signals", r == 0 && lat.at_ns && woke - lat.at_ns < 1000000ull);
        }
        // wait-all woken by a thread completing
        {
            uint32_t e0 = event(0, 0), h = CALL("CreateThread", 0, 0, 1, 0, 0, 0);
            P32(0x52000, e0); P32(0x52004, h);
            CALL("SetEvent", e0);
            uint64_t t0 = ns();
            r = CALL("WaitForMultipleObjects", 2, 0x52000, 1, 5000);
            uint64_t elapsed = ns() - t0;
            CALL("GetExitCodeThread", h, 0x51000);
            check("wait-all wakes on thread completion", r == 0 && G32(0x51000) == 7);
            check("thread-completion wakeup is fast", elapsed < 100000000ull);
        }
        // wait-any already satisfied must not block at all
        {
            uint32_t e0 = event(0, 0), e1 = event(1, 1);
            P32(0x52000, e0); P32(0x52004, e1);
            uint64_t t0 = ns();
            r = CALL("WaitForMultipleObjects", 2, 0x52000, 0, 0xFFFFFFFFu);
            check("wait-any satisfied immediately never blocks", r == 1 && ns() - t0 < 20000000ull);
        }
        // finite timeout accuracy (no early return, no polling overshoot)
        {
            uint32_t e0 = event(0, 0), e1 = event(0, 0);
            P32(0x52000, e0); P32(0x52004, e1);
            uint64_t t0 = ns();
            r = CALL("WaitForMultipleObjects", 2, 0x52000, 0, 40);
            uint64_t elapsed = ns() - t0;
            check("wait-any timeout is accurate", r == 0x102 && elapsed >= 39000000ull && elapsed < 200000000ull);
            t0 = ns();
            r = CALL("WaitForMultipleObjects", 2, 0x52000, 1, 40);
            elapsed = ns() - t0;
            check("wait-all timeout is accurate", r == 0x102 && elapsed >= 39000000ull && elapsed < 200000000ull);
        }
        // Several concurrent waiters on overlapping object sets all wake up.
        {
            // Manual-reset events: every waiter must be able to observe the same signal.
            uint32_t e0 = event(1, 0), e1 = event(1, 0), e2 = event(1, 0);
            uint32_t specs[3][3] = { { e0, e1, 0 }, { e1, e2, 1 }, { e0, e2, 0 } };
            enum { WAITERS = MW_WAITERS };
            for (int i = 0; i < WAITERS; i++) {
                mw_handles[i][0] = specs[i % 3][0];
                mw_handles[i][1] = specs[i % 3][1];
                mw_handles[i][2] = specs[i % 3][2];
                mw_results[i] = 0xFFFFFFFFu;
            }
            __atomic_store_n(&mw_done, 0, __ATOMIC_RELEASE);
            pthread_t th[WAITERS];
            for (uint32_t i = 0; i < WAITERS; i++) pthread_create(&th[i], NULL, mw_waiter, (void *)(uintptr_t)i);
            usleep(30000);                                  // let every waiter register + block
            int registered = __atomic_load_n(&mw_done, __ATOMIC_ACQUIRE) == 0;
            CALL("SetEvent", e0);
            CALL("SetEvent", e1);
            CALL("SetEvent", e2);
            // The historical polling wait can spin (it re-checks a timeout that a second-boundary
            // wrap makes look large); wait with a bound and stop caring about its verdict.
            for (int spin = 0; spin < 200 && __atomic_load_n(&mw_done, __ATOMIC_ACQUIRE) < WAITERS; spin++) usleep(10000);
            if (__atomic_load_n(&mw_done, __ATOMIC_ACQUIRE) == WAITERS) {
                for (uint32_t i = 0; i < WAITERS; i++) pthread_join(th[i], NULL);
            } else {
                printf("FAIL: multiple concurrent waiters all wake on signaling\n");
                failures++;
                fflush(stdout);
                return failures ? 1 : 0;   // waiters are still blocked; do not hang the harness
            }
            int ok = registered;
            for (int i = 0; i < WAITERS; i++) if (mw_results[i] == 0x102 || mw_results[i] == 0xFFFFFFFFu) ok = 0;
            check("multiple concurrent waiters all wake on signaling", ok);
        }
        // A waiter that times out must leave no registration behind: a later signal has to be
        // observable by a fresh wait (a stale node would be freed stack memory).
        {
            uint32_t e0 = event(0, 0), e1 = event(0, 0);
            P32(0x52000, e0); P32(0x52004, e1);
            CALL("WaitForMultipleObjects", 2, 0x52000, 0, 10);
            CALL("SetEvent", e1);
            check("a timed-out waiter unregisters cleanly", CALL("WaitForMultipleObjects", 2, 0x52000, 0, 0) == 1);
        }
    }
#ifdef FNV_TEST_DIAGNOSTICS
    {
        CPU snapshot={0};SETREG(&snapshot,R_ESP,0x60000);SETREG(&snapshot,272,0x61000);P32(0x61024,1);P32(0x60000,0x401123);
#ifdef RT_CALLTRACE
        rt_ct_ring[0]=0x401000;rt_ct_ring[1]=0x401001;rt_ct_ring[2]=0x401002;rt_ct_pos=3;
#endif
        host_sync_diagnostics(&snapshot);
    }
#endif
    return failures?1:0;
}
