// M2 host: loads a 32-bit PE image into the guest address space, binds its imports to native
// shims, builds the main thread (stack + TEB) and runs the recompiled entry point.
//
//   fnvhost <game.exe> [args...]
//
// An import with no shim stops the run and names itself â€” that list is the M2 work queue.
#include <execinfo.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <unistd.h>
#include "FNVGuestMemory.h"
#include <pthread.h>
#include <pthread/qos.h>
#include "../rt.h"
#include "host.h"
#include "script_ext.h"
#include "fme_macbeth_shim.h"
int host_run_guest(CPU *c, uint32_t entry);

#ifndef RT_FIXED_MEM
uint8_t *MEM;   // with -DRT_FIXED_MEM, MEM is the compile-time constant from rt.h
#endif
int64_t rt_budget = INT64_MAX;
static _Thread_local jmp_buf *trap_jb;
static _Thread_local int trap_code;
static _Thread_local uint32_t trap_addr;
static _Thread_local CPU *import_cpu;
void host_heap_fault(const char *why,uint32_t address,uint32_t expected,uint32_t actual){
    (void)why;(void)expected;(void)actual;
    CPU *c=import_cpu;
    if(c){
        uint32_t esp=REG(c,R_ESP);
        fprintf(stderr,"[heap-context] guest=%#x eip=%#x caller=%#x eax=%#x ecx=%#x edx=%#x edi=%#x\n",address,REG(c,644),esp<=0xfffffffbu?G32(esp):0,REG(c,R_EAX),REG(c,R_ECX),REG(c,R_EDX),REG(c,28));
        if(esp<=0xffffff00u){fprintf(stderr,"[heap-stack] esp=%#x",esp);for(int i=0;i<40;i++)fprintf(stderr," %#x",G32(esp+4u*i));fprintf(stderr,"\n");}
    }
    void *frames[24]; int n = backtrace(frames, 24);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
}

void rt_trap(CPU *c, int code, uint32_t addr) {
    (void)c;
    trap_code = code;
    trap_addr = addr;
    longjmp(*trap_jb, 1);
}

static const char *trap_name(int code) {
    switch (code) {
    case TRAP_BUDGET: return "budget";
    case TRAP_BRANCHIND: return "unresolved indirect branch";
    case TRAP_DIV0: return "divide by zero";
    case TRAP_FALLOUT: return "fell out of function";
    case TRAP_UNSUPPORTED: return "unsupported/not emitted";
    case TRAP_NOFN: return "no function at address";
    case TRAP_INT3: return "int3";
    case TRAP_IMPORT: return "unimplemented import";
    default: return "?";
    }
}

static uint32_t rd32(uint32_t a) { uint32_t v; memcpy(&v, MEM + a, 4); return v; }
static uint16_t rd16(uint32_t a) { uint16_t v; memcpy(&v, MEM + a, 2); return v; }

// ---- imports ---------------------------------------------------------------------------------
HostImport host_imports[MAX_IMPORTS];
int host_import_count;
void host_sync_boundary(CPU *c);

static void bind_imports(uint32_t base) {
    uint32_t pe = base + rd32(base + 0x3C);
    uint32_t imp = rd32(pe + 24 + 96 + 8);
    if (!imp) return;
    for (uint32_t d = base + imp; rd32(d + 12); d += 20) {
        const char *dll = (const char *)MEM + base + rd32(d + 12);
        uint32_t ilt = rd32(d) ? base + rd32(d) : base + rd32(d + 16);
        uint32_t iat = base + rd32(d + 16);
        for (; rd32(ilt); ilt += 4, iat += 4) {
            uint32_t e = rd32(ilt);
            HostImport *hi = &host_imports[host_import_count];
            snprintf(hi->dll, sizeof hi->dll, "%s", dll);
            if (e & 0x80000000u) snprintf(hi->name, sizeof hi->name, "#%u", e & 0xFFFF);
            else snprintf(hi->name, sizeof hi->name, "%s", (const char *)MEM + base + e + 2);
            hi->fn = host_find_shim(hi->dll, hi->name);
            uint32_t thunk = IMPORT_THUNK_BASE + 4 * host_import_count;
            memcpy(MEM + iat, &thunk, 4);
            host_import_count++;
        }
    }
}

// called by rt_call for addresses in the thunk range
void rt_import_call(CPU *c, uint32_t addr) {
    int i = (int)((addr - IMPORT_THUNK_BASE) / 4);
    if (i < 0 || i >= host_import_count) rt_trap(c, TRAP_NOFN, addr);
    HostImport *hi = &host_imports[i];
    host_sync_boundary(c);
    if (!hi->fn) {
        fprintf(stderr, "[host] unimplemented import %s!%s\n", hi->dll, hi->name);
        rt_trap(c, TRAP_IMPORT, addr);
    }
    static int trace = -1;
    if (trace < 0) trace = getenv("FNV_TRACE") != NULL;
    if (trace) fprintf(stderr, "[imp] %s!%s(%#x, %#x, %#x, %#x)\n", hi->dll, hi->name,
                       G32(REG(c, R_ESP) + 4), G32(REG(c, R_ESP) + 8), G32(REG(c, R_ESP) + 12), G32(REG(c, R_ESP) + 16));
    CPU *previous_import=import_cpu;import_cpu=c;
    hi->fn(c);
    import_cpu=previous_import;
    if (trace) fprintf(stderr, "[imp]   -> %#x\n", REG(c, R_EAX));
}

// ---- loader ----------------------------------------------------------------------------------
static uint32_t load_pe(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *d = malloc(n);
    if (fread(d, 1, n, f) != (size_t)n) { perror("read"); exit(1); }
    fclose(f);
    uint32_t pe; memcpy(&pe, d + 0x3C, 4);
    uint32_t base, soh, ep; uint16_t nsec, osz;
    memcpy(&nsec, d + pe + 6, 2); memcpy(&osz, d + pe + 20, 2);
    memcpy(&ep, d + pe + 24 + 16, 4); memcpy(&base, d + pe + 24 + 28, 4); memcpy(&soh, d + pe + 24 + 60, 4);
    memcpy(MEM + base, d, soh);
    for (int i = 0; i < nsec; i++) {
        uint8_t *s = d + pe + 24 + osz + 40 * i;
        uint32_t vs, va, rs, rp, sc;
        memcpy(&vs, s + 8, 4); memcpy(&va, s + 12, 4); memcpy(&rs, s + 16, 4); memcpy(&rp, s + 20, 4); memcpy(&sc, s + 36, 4);
        uint32_t take = rs < vs || !vs ? rs : vs;
        memcpy(MEM + base + va, d + rp, take);
        if (!memcmp(s, ".text", 5) || (sc & 0x20000000u)) {
            // Some GOG builds append a second executable section (.text2). Keep the
            // enclosing range instead of letting the last section shrink it, otherwise
            // Unicorn fallback rejects normal .text addresses as "outside text".
            uint32_t sec_start = base + va, sec_end = sec_start + (vs ? vs : rs);
            if (sec_start < host_text_start) host_text_start = sec_start;
            if (sec_end > host_text_end) host_text_end = sec_end;
        }
    }
    // static TLS (__declspec(thread)): snapshot the template; host_thread_init gives every thread its
    // own copy in TLS array[index], as the Windows loader does
    uint32_t tls_rva; memcpy(&tls_rva, d + pe + 24 + 96 + 9 * 8, 4);
    if (tls_rva) {
        uint32_t td[5]; memcpy(td, MEM + base + tls_rva, sizeof td);   // start, end, &index, &callbacks, zerofill
        host_tls_template_size = td[1] - td[0];
        host_tls_block_size = host_tls_template_size + td[4];
        host_tls_template = malloc(host_tls_template_size + 1);
        memcpy(host_tls_template, MEM + td[0], host_tls_template_size);
        P32(td[2], 0);                                                    // our module's TLS index
        uint32_t cb = td[3] ? G32(td[3]) : 0;
        fprintf(stderr, "[host] static TLS: %u-byte template + %u zero-fill%s\n", host_tls_template_size, td[4],
                cb ? " (TLS callbacks present: NOT run)" : "");
    }
    free(d);
    host_image_base = base;
    return base + ep;
}

uint32_t host_image_base;
uint32_t host_text_start = 0x401000, host_text_end = 0x1000000;
uint8_t *host_tls_template;
uint32_t host_tls_template_size, host_tls_block_size;

// Selected generated entry probes are inserted by the diagnostic builder only.
// The register file is read before LOAD_ENTRY; no guest state is changed.
void rt_diag_entry(CPU *c,uint32_t entry) {
    uint32_t sp=REG(c,R_ESP),object=REG(c,4);
    fprintf(stderr,"[entry-state] entry=%#x return_pc=%#x eax=%#x ecx=%#x edx=%#x esp=%#x ebp=%#x arg0=%#x arg1=%#x arg2=%#x\n",
        entry,sp<=0xfffffff0u?G32(sp):0,REG(c,0),object,REG(c,8),sp,REG(c,20),
        sp<=0xfffffff0u?G32(sp+4):0,sp<=0xfffffff0u?G32(sp+8):0,sp<=0xfffffff0u?G32(sp+12):0);
    if(object<=0xfffffff0u)
        fprintf(stderr,"[entry-object] entry=%#x receiver=%#x words=%#x,%#x,%#x,%#x\n",entry,object,G32(object),G32(object+4),G32(object+8),G32(object+12));
}
void rt_diag_return(CPU *c,uint32_t site,uint32_t callee) {
    fprintf(stderr,"[callee-return] site=%#x callee=%#x eax=%#x ecx=%#x esp=%#x ebp=%#x\n",
        site,callee,REG(c,0),REG(c,4),REG(c,16),REG(c,20));
}

static void on_fault(int sig, siginfo_t *si, void *uctx) {
    (void)uctx;
    uintptr_t raw = si ? (uintptr_t)si->si_addr : 0;
    uintptr_t base = (uintptr_t)MEM;
    uint64_t g = (MEM && raw >= base && raw - base < 0x100000000ULL) ? (uint64_t)(raw - base) : UINT64_MAX;
    char buf[192];
    int len = snprintf(buf, sizeof buf, "\n[host] FAULT sig=%d addr=%p guest=%#llx\n",
                       sig, (void *)raw, (unsigned long long)g);
    if (len > 0) write(STDERR_FILENO, buf, (size_t)len);
    void *frames[32];
    int n = backtrace(frames, 32);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    _exit(128 + sig);
}

static void install_fault_handler(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
}

// A Finder/`open` launch inherits a soft descriptor limit of a few hundred (356 observed), while
// the game streams thousands of loose files and BSAs on several threads. Raise it before any guest
// code runs; still capped below macOS's per-process OPEN_MAX (10240).
static void raise_fd_limit(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl)) return;
    rlim_t want = rl.rlim_max < 4096 ? rl.rlim_max : 4096, was = rl.rlim_cur;
    if (was >= want) return;
    rl.rlim_cur = want;
    if (setrlimit(RLIMIT_NOFILE, &rl)) { perror("setrlimit(RLIMIT_NOFILE)"); return; }
    fprintf(stderr, "[host] descriptor limit raised from %llu to %llu\n", (unsigned long long)was, (unsigned long long)want);
}

int fnv_run_game(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s game.exe [args]\n", argv[0]); return 2; }
    install_fault_handler();
    void *p = fnv_reserve_guest();
    if (p == MAP_FAILED) { perror("reserve 4 GiB guest address space"); return 1; }
#ifndef RT_FIXED_MEM
    MEM = p;
#endif
    // FNV-Mac-Extension: reserve its address ranges while the window is still empty (WITH_FME builds;
    // a no-op otherwise). It chains onto the runtime's own rt_guest_window_hook.
    fme_macbeth_pre_load(MEM, 1ull << 32);
    // the game's main thread runs the frame: keep it on performance cores ahead of the game's workers
    // (a CLI process otherwise starts at default QoS and can land on efficiency cores)
    if (!getenv("FNV_NO_QOS")) pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    raise_fd_limit();
    host_init_args(argc - 1, argv + 1);
    uint32_t entry = load_pe(argv[1]);
    bind_imports(host_image_base);
#if defined(WITH_FME) && !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_FALLOUT3) && !defined(FNV_GAME_OBLIVION)
    // The native script extension (upstream/fme/) replaces script_ext.c entirely; tools/build.py
    // compiles exactly one of the two. It is initialised below, once the guest thread exists.
#else
    script_ext_init();
#endif
    fprintf(stderr, "[host] image @%#x, entry %#x, %d imports (%d shimmed)\n", host_image_base, entry,
            host_import_count, host_shimmed_count());

    static CPU cpu;
    CPU *c = &cpu;
    host_thread_init(c, 1 << 20);
#if !defined(WITH_FME) || defined(FNV_GAME_SKYRIM) || defined(FNV_GAME_FALLOUT3) || defined(FNV_GAME_OBLIVION)
    // script_ext.c is initialised above, before the main thread exists (its own long-standing order).
#else
    // FME needs both the image (bind_imports) and this thread's TEB, so it starts here.
    fme_macbeth_post_init(c);
#endif
    ST(c->r + 4256, 0x027F, 2);              // FPU control word as the MSVC CRT expects
    // push a return address that ends the run cleanly
    uint32_t esp = (uint32_t)LD(c->r + 16, 4) - 4;
    memcpy(MEM + esp, &(uint32_t){HOST_EXIT_THUNK}, 4);
    ST(c->r + 16, esp, 4);

    int rc = host_run_guest(c, entry);
    if (rc) return 3;
    fprintf(stderr, "[host] entry returned, EAX=%#x\n", (uint32_t)LD(c->r, 4));
    return 0;
}

// Runs guest code on this host thread with a trap guard; returns 0, or the trap code.
int host_run_guest(CPU *c, uint32_t entry) {
    jmp_buf jb;
    jmp_buf *saved = trap_jb;
    CPU *saved_import=import_cpu;
    trap_jb = &jb;
    if (setjmp(jb)) {
        uint32_t trap_sp=REG(c,16);
        fprintf(stderr, "[host] TRAP (thread %u): %s at %#x (EIP~%#x, stack_return=%#x)\n", G32(REG(c, 272) + 0x24),
                trap_name(trap_code), trap_addr, (uint32_t)LD(c->r + 644, 4),trap_sp<=0xfffffffbu?G32(trap_sp):0);
        rt_calltrace_dump();
        fprintf(stderr,"[guest-state] eax=%#x ecx=%#x edx=%#x ebx=%#x esp=%#x ebp=%#x esi=%#x edi=%#x\n",
            REG(c,0),REG(c,4),REG(c,8),REG(c,12),REG(c,16),REG(c,20),REG(c,24),REG(c,28));
        uint32_t sp=REG(c,16), object=REG(c,4);
        if(sp<=0xffffffbfu) {
            fprintf(stderr,"[guest-stack] @%#x",sp);
            for(int i=0;i<16;i++) fprintf(stderr," %#x",G32(sp+4u*i));
            fprintf(stderr,"\n");
        }
        if(object<=0xffffffdfu) {
            fprintf(stderr,"[guest-ecx-object] @%#x",object);
            for(int i=0;i<8;i++) fprintf(stderr," %#x",G32(object+4u*i));
            uint32_t vt=G32(object);
            fprintf(stderr,"\n");
            if(vt && vt<=0xffffffdfu) {
                fprintf(stderr,"[guest-object-vtable] @%#x",vt);
                for(int i=0;i<8;i++) fprintf(stderr," %#x",G32(vt+4u*i));
                fprintf(stderr,"\n");
            }
        }
        // Register-based indirect COM calls often leave ECX holding a thunk. Inspect
        // the actual first stdcall argument, not only the ECX register.
        if(trap_addr==0 && sp<=0xfffffffbu){
            uint32_t o=G32(sp+4);
            if(o && o<=0xffffffbfu){
                fprintf(stderr,"[guest-arg0-object] @%#x",o);
                for(unsigned i=0;i<16;i++)fprintf(stderr," %#x",G32(o+4*i));
                uint32_t vt=G32(o);fprintf(stderr,"\n");
                if(vt && vt<=0xffffff9fu)for(unsigned i=0;i<24;i++){
                    uint32_t target=G32(vt+4*i),slot=(target-IMPORT_THUNK_BASE)/4;
                    fprintf(stderr,"[guest-arg0-vtable] +%#x target=%#x %s\n",4*i,target,target>=IMPORT_THUNK_BASE&&slot<(uint32_t)host_import_count?host_imports[slot].name:"");
                }
            }
        }
        trap_jb = saved;import_cpu=saved_import;
        return trap_code;
    }
    rt_call(c, entry);
    trap_jb = saved;import_cpu=saved_import;
    return 0;
}
