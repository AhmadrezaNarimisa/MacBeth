// The MacBeth side of the FNV-MacExtension bridge (upstream/recomp/host/fme_macbeth_shim.c).
//
// Checks the two contracts the 18 upstream/fme/*.c units depend on but cannot see from their own
// side: the register file (GPR offsets, x87 TOP byte, the shift-register pop) and the host-function
// table (allocation, dedup, dispatch, and the cdecl argument list that is consumed on return).
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include "FNVGuestMemory.h"
#include "host.h"
#include "fme_macbeth_shim.h"

uint8_t *MEM;
int64_t rt_budget = INT64_MAX;
int host_import_count;
HostImport host_imports[MAX_IMPORTS];

static int failed;
static void check(const char *what, int good) { printf("%s: %s\n", good ? "PASS" : "FAIL", what); failed += !good; }

// ---- stubs for the parts of the runtime this test does not exercise --------------------------------
void rt_import_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
void rt_script_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
void rt_fallback(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
// guest_call drives rt_call; this stub is the guest callee it calls.
static uint32_t guest_seen_args[4];
static int guest_callee_args;
static double guest_callee_st0;
void rt_call(CPU *c, uint32_t a) {
    if (a != 0x00410000u) rt_trap(c, TRAP_NOFN, a);
    guest_callee_args = 2;
    guest_seen_args[0] = G32(REG(c, R_ESP) + 4);
    guest_seen_args[1] = G32(REG(c, R_ESP) + 8);
    memcpy(c->r + 4352, &guest_callee_st0, 8);
    SETREG(c, R_EAX, 0xcafef00du);
}
void rt_trap(CPU *c, int code, uint32_t addr) {
    (void)c;
    fprintf(stderr, "unexpected trap %d at %#x\n", code, addr);
    abort();
}
uint64_t rt_rdtsc(void) { return 0; }
void rt_cpuid(CPU *c) { (void)c; }
void rt_lock(void) {}
void rt_unlock(void) {}
void rt_calltrace_dump(void) {}
int rt_has_fn(uint32_t a) { (void)a; return 0; }
uint32_t gmalloc(uint32_t n) { static uint32_t at = 0x1000; uint32_t p = at; at += (n + 15) & ~15u; memset(MEM + p, 0, n); return p; }
void gfree(uint32_t p) { (void)p; }
uint32_t grealloc(uint32_t p, uint32_t n) { (void)p; return gmalloc(n); }
// The real one (host/gheap.c) keeps a ledger of fixed ranges so a second reservation cannot overlap
// the first; this stub does the same, minimally, so gvm_alloc's contract is what is under test.
static struct { uint32_t lo, hi; } reservations[8];
static int reservations_n;
int gheap_reserve_fixed(uint32_t lo, uint32_t hi) {
    if (lo >= hi) return 0;
    for (int i = 0; i < reservations_n; i++) if (lo < reservations[i].hi && reservations[i].lo < hi) return 0;
    if (reservations_n == 8) return 0;
    reservations[reservations_n].lo = lo;
    reservations[reservations_n].hi = hi;
    reservations_n++;
    return 1;
}
int host_vm_reserve_fixed(uint32_t lo, uint32_t hi) { return gheap_reserve_fixed(lo, hi); }
const char *host_game_dir(void) { return "/tmp/fme-shim-fixture"; }
void host_path(const char *win, char *out, size_t n) { snprintf(out, n, "%s", win); }
void host_vfs_resolve_read(const char *rel, char *out, size_t n) { snprintf(out, n, "READ:%s", rel); }
void host_vfs_resolve_write(const char *rel, char *out, size_t n, int copy) { snprintf(out, n, "WRITE%s:%s", copy ? "+COPY" : "", rel); }
void host_vfs_list_dir(const char *rel, void (*cb)(const char *, int, void *), void *ctx) {
    char buf[64];
    snprintf(buf, sizeof buf, "LISTED:%s", rel);
    cb(buf, 0, ctx);
}
// guest memory handed to the extension is the runtime's own; the reserve hook is optional
void input_keyboard_state(uint8_t out[256]) { memset(out, 0, 256); out[0x1e] = 0x80; }
void input_mouse_buttons(uint8_t out[8]) { memset(out, 0, 8); out[1] = 0x80; }
void input_set_scancode_disabled(int sc, int disabled) { (void)sc; (void)disabled; }
int input_is_scancode_disabled(int sc) { return sc == 0x20; }
int input_is_script_held(int sc) { return sc == 0x21; }
void input_script_hold_scancode(int sc) { (void)sc; }
void input_script_release_scancode(int sc) { (void)sc; }
static int taps;
void input_script_tap_buffered(int sc) { (void)sc; taps++; }

// ---- the test -------------------------------------------------------------------------------------
static int calls_a, calls_b;
static int reserve_calls, window_hook_calls, init_calls;
static uintptr_t seen_ctx;
static void hostfn_a(CPU *c) { (void)c; calls_a++; }
static void hostfn_b(CPU *c, uintptr_t ctx) { (void)c; calls_b++; seen_ctx = ctx; }

int main(void) {
    void *window = fnv_reserve_guest();
    assert(window != MAP_FAILED);
    MEM = window;
    // A bound CPU, as host_thread_init leaves it.
    static CPU cpu;
    SETREG(&cpu, R_ESP, 0x00080000);
    fme_macbeth_thread_bind(&cpu, 0x00090000, 1);
    check("rt_cpu() returns the bound state", rt_cpu() == &cpu);
    check("rt_thread() reports the bound TEB", rt_thread()->teb == 0x00090000);

    // --- the register file the FME side names is this one ---
    check("sizeof(CPU) is the 8960-byte Ghidra file", sizeof(CPU) == 8960);
    SETREG(&cpu, R_EAX, 0x11111111u);
    SETREG(&cpu, R_ECX, 0x22222222u);
    uint32_t raw[8];
    memcpy(raw, cpu.r, sizeof raw);
    check("R_EAX/R_ECX/R_EDX/R_ESP are the first four words",
          raw[0] == 0x11111111u && raw[1] == 0x22222222u && R_EAX == 0 && R_ECX == 4 && R_EDX == 8 && R_ESP == 16);
    check("REG_TOP is the byte after the register file's data", REG_TOP == 8900 && REG_TOP < (int)sizeof cpu.r);

    // --- x87: pop reads ST0, shifts ST1..ST7 down, advances TOP ---
    double st[8];
    for (int i = 0; i < 8; i++) { st[i] = 100.0 + i; memcpy(cpu.r + 4352 + 16 * i, &st[i], 8); }
    cpu.r[REG_TOP] = 0;
    double v = fme_x87_pop(&cpu);
    check("fme_x87_pop reads ST0", v == 100.0);
    double now0, now6, now7;
    memcpy(&now0, cpu.r + 4352, 8);
    memcpy(&now6, cpu.r + 4352 + 16 * 6, 8);
    memcpy(&now7, cpu.r + 4352 + 16 * 7, 8);
    check("fme_x87_pop shifts ST1 down to ST0", now0 == 101.0);
    check("fme_x87_pop shifts ST7 down to ST6", now6 == 107.0);
    check("fme_x87_pop clears the vacated ST7", now7 == 0.0);
    check("fme_x87_pop advances TOP", cpu.r[REG_TOP] == 1);
    // wrapping: a second pop leaves TOP at 2, and eight more wrap back to 2
    for (int i = 0; i < 9; i++) fme_x87_pop(&cpu);
    check("fme_x87_pop wraps TOP modulo 8", cpu.r[REG_TOP] == 2);

    // --- host functions: stable addresses, dedup, opaque context, dispatch ---
    uint32_t a1 = rt_host_fn(hostfn_a, "a");
    uint32_t a2 = rt_host_fn(hostfn_a, "a");
    check("rt_host_fn is stable for one function", a1 == a2 && a1 != 0);
    check("a host function lives in [FME_HOSTFN_BASE, FME_HOSTFN_END)", a1 >= FME_HOSTFN_BASE && a1 < FME_HOSTFN_END);
    check("fme_macbeth_is_hostfn recognises it", fme_macbeth_is_hostfn(a1));
    check("fme_macbeth_is_hostfn rejects its own base", !fme_macbeth_is_hostfn(FME_HOSTFN_BASE));
    check("fme_macbeth_is_hostfn rejects ordinary guest code", !fme_macbeth_is_hostfn(0x00401000u));
    uint32_t b1 = rt_host_fn_ctx(hostfn_b, 0xdeadbeefu, "b");
    check("a ctx host function gets a different slot", b1 != 0 && b1 != a1);
    check("fme_macbeth_is_hostfn recognises the ctx function", fme_macbeth_is_hostfn(b1));

    SETREG(&cpu, R_ESP, 0x00080000);
    P32(0x00080000, 0x00401000u);              // the return address the caller pushed
    fme_macbeth_hostfn_call(&cpu, a1);
    check("fme_macbeth_hostfn_call runs fn", calls_a == 1);
    check("fme_macbeth_hostfn_call consumes the return address", REG(&cpu, R_ESP) == 0x00080004u);
    SETREG(&cpu, R_ESP, 0x00080000);
    fme_macbeth_hostfn_call(&cpu, b1);
    check("fme_macbeth_hostfn_call runs fn_ctx", calls_b == 1);
    check("fme_macbeth_hostfn_call passes the opaque context", seen_ctx == 0xdeadbeefu);

    // --- guest_call: only ESP is saved, so an x87 return value survives ---
    // rt_call is a stub here, so the callee is installed as one: it leaves a float on ST0 and sets EAX.
    guest_callee_args = 0;
    guest_callee_st0 = 42.5;
    SETREG(&cpu, R_ESP, 0x00080000);
    uint32_t args[2] = {0xaaaaaaaau, 0xbbbbbbbbu};
    uint32_t ret = guest_call(&cpu, 0x00410000u, 2, args);
    check("guest_call returns the callee's EAX", ret == 0xcafef00du);
    check("guest_call passes the arguments cdecl", guest_callee_args == 2 && guest_seen_args[0] == 0xaaaaaaaau && guest_seen_args[1] == 0xbbbbbbbbu);
    check("guest_call restores the caller's ESP exactly", REG(&cpu, R_ESP) == 0x00080000);
    double returned;
    memcpy(&returned, cpu.r + 4352, 8);
    check("guest_call leaves the callee's x87 result on ST0 for fme_x87_pop", returned == 42.5);

    // --- guest allocation: reserve-fixed, committed, zeroed ---
    uint32_t p = gvm_alloc(0x21000000u, 0x1000u, 1, 4);
    check("gvm_alloc returns the requested address", p == 0x21000000u);
    check("gvm_alloc zeroes the block", MEM[0x21000000u] == 0 && MEM[0x21000fffu] == 0);
    check("gvm_alloc rejects a zero size", gvm_alloc(0x21000000u, 0, 1, 4) == 0);
    check("gvm_alloc refuses an occupied range", gvm_alloc(0x21000800u, 0x1000u, 1, 4) == 0);
    check("gvm_alloc commit on exact reserved range is idempotent", gvm_alloc(0x21000000u, 0x1000u, 1, 4) == 0x21000000u);
    uint32_t c = gcalloc(16, 4);
    check("gcalloc zeroes its block", c != 0 && MEM[c] == 0 && MEM[c + 63] == 0);
    uint32_t s = gstrdup("hello");
    check("gstrdup copies the string into guest memory", s != 0 && !strcmp((char *)MEM + s, "hello"));
    check("gcalloc rejects an overflowing count/size", gcalloc(0x10000u, 0x10000u) == 0);

    // --- DirectInput state ---
    check("rt_dinput_key_down reads the keyboard state", rt_dinput_key_down(0x1e) == 1 && rt_dinput_key_down(0x1f) == 0);
    check("fnv_input_disabled reports a disabled scancode", fnv_input_disabled(0x20) == 1 && fnv_input_disabled(0x1e) == 0);
    check("fnv_input_state: the user's own key (flags 2)", fnv_input_state(0x1e, 2) == 1);
    check("fnv_input_state: a script hold is the scripts' (flags 4)", fnv_input_state(0x21, 4) == 1);
    check("fnv_input_state: the scripts' hold is also what the game sees (flags 1)", fnv_input_state(0x21, 1) == 1);
    check("fnv_input_state: a disabled key is not what the game sees", fnv_input_state(0x20, 1) == 0);
    check("fnv_input_state: ...but flags 8 reports it", fnv_input_state(0x20, 8) == 1);
    check("fnv_input_state: mouse button 257 is down (flags 2)", fnv_input_state(257, 2) == 1);
    check("fnv_input_state: mouse button 257 is down (flags 1 / game view)", fnv_input_state(257, 1) == 1);
    check("fnv_input_state: an up mouse button is not", fnv_input_state(258, 2) == 0);
    fnv_input_control(0x1e, 1, 1);
    check("fnv_input_control(what=1) is a buffered tap", taps == 1);

    // --- the VFS routing: Data/ paths go through the overlay, everything else to libc ---
    FILE *f = fme_vfs_fopen("/tmp/fme-shim-fixture/Data/Textures/skin.dds", "rb");
    check("a Data/ read with no overlay layer reports the resolver's path", f == NULL);
    char probed[1400];
    host_vfs_resolve_read("Textures/skin.dds", probed, sizeof probed);
    check("...and the mapping was Data/-relative", !strcmp(probed, "READ:Textures/skin.dds"));
    // --- rt_host_path redirects FME's hardcoded Saves path to FNV_SAVES_DIR / FNV_USER_DIR ---
    setenv("FNV_SAVES_DIR", "/tmp/profile-saves", 1);
    rt_host_path("C:\\Users\\Player\\Documents\\My Games\\FalloutNV\\Saves\\slot1.fme", probed, sizeof probed);
    check("rt_host_path honours FNV_SAVES_DIR for co-saves", !strcmp(probed, "/tmp/profile-saves/slot1.fme"));
    unsetenv("FNV_SAVES_DIR");
    setenv("FNV_USER_DIR", "/tmp/user-dir", 1);
    rt_host_path("C:\\Users\\Player\\Documents\\My Games\\FalloutNV\\Saves\\slot1.fme", probed, sizeof probed);
    check("rt_host_path falls back to FNV_USER_DIR for co-saves", !strcmp(probed, "/tmp/user-dir/My Games/FalloutNV/Saves/slot1.fme"));
    // --- start-up is gated on FNV_SCRIPT_EXT (cached per process, so mode depends on env) ---
    const char *se_env = getenv("FNV_SCRIPT_EXT");
    if (se_env && se_env[0] && strcmp(se_env, "0") != 0) {
        fme_macbeth_pre_load(MEM, (uint64_t)1 << 32);
        check("FNV_SCRIPT_EXT=1 invokes fme_reserve and rt_guest_window_hook once",
              reserve_calls == 1 && window_hook_calls == 1);
        fme_macbeth_post_init(&cpu);
        check("FNV_SCRIPT_EXT=1 activates relocated table when populated",
              init_calls == 1 && host_script_cmd_base == 0x21000000u &&
              host_script_cmd_max_opcode == 0x8000u && host_script_cmd_count == 0x7000u &&
              host_fme_hooks_enabled == 1);
    } else {
        setenv("FNV_SCRIPT_EXT", "0", 1);
        uint32_t saved_base = host_script_cmd_base;
        fme_macbeth_pre_load(MEM, (uint64_t)1 << 32);
        fme_macbeth_post_init(&cpu);
        check("FNV_SCRIPT_EXT=0 leaves the vanilla command table", host_script_cmd_base == saved_base && host_fme_hooks_enabled == 0);
        check("FNV_SCRIPT_EXT=0 never runs fme_reserve", reserve_calls == 0 && window_hook_calls == 0);
    }

    munmap(window, (size_t)1 << 32);
    printf("%s\n", failed ? "FAILED" : "PASS: FME host shim verified (register file, x87 pop, host functions, VFS routing)");
    return failed ? 1 : 0;
}

// upstream/fme/'s two host entry points.
static void (*saved_prev_hook)(void *, uint64_t);
static void test_window_hook(void *base, uint64_t size) {
    if (saved_prev_hook) saved_prev_hook(base, size);
    window_hook_calls++;
}
void fme_reserve(void) {
    reserve_calls++;
    saved_prev_hook = rt_guest_window_hook;
    rt_guest_window_hook = test_window_hook;
}
void fme_init(void) {
    init_calls++;
    P32(0x21000000u, 0x00401234u);   // non-zero entry simulating populated command table
}

// upstream/fme/fme_compat.c is not linked here (tests/fme_compat_bridge_test.py covers it); the shim
// only forwards to it, so two inert stand-ins are enough to link the compatibility bridge.
int fme_compat_scan(const char *plugin_path, void *out) {
    (void)plugin_path;
    (void)out;
    return 0;
}
int fme_compat_last_run(const char *tsv_path, const char *mod, char *report, size_t cap) {
    (void)tsv_path;
    (void)mod;
    if (report && cap) report[0] = 0;
    return 0;
}
