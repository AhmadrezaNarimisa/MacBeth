// MacBeth host port: the FNV-Mac-Extension (upstream/fme/) host side.
//
// The 18 upstream/fme/*.c translation units are compiled in isolation (see
// upstream/recomp/host/fme_shim/rt32.h and cpu32.h); this file is what they call back into. It is a
// normal MacBeth host source: rt.h, host.h and input.h, never cpu32.h/rt32.h. The CPU it receives is
// the runtime's, and the static assertions below pin the two register-file layouts together.
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include "host.h"
#include "shims.h"
#include "input.h"
#include "fme_macbeth_shim.h"

// The script-input overrides live in input.c; input.h declares the frame/script entry points only.
extern void input_set_scancode_disabled(int sc, int disabled);
extern int input_is_scancode_disabled(int sc);
extern int input_is_script_held(int sc);
extern void input_script_hold_scancode(int sc);
extern void input_script_release_scancode(int sc);

// FME only means anything for Fallout: New Vegas, and only when its sources are compiled in.
#if defined(WITH_FME) && !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_FALLOUT3) && !defined(FNV_GAME_OBLIVION)

// FME's host entry points, declared here rather than by including upstream/fme/fme_host.h: that header
// pulls in cpu32.h (the extension's own CPU), which must not meet rt.h's. Signatures match fme_host.h.
void fme_reserve(void);   // before the image is mapped: reserve the script command table's range
void fme_init(void);      // after the image, heap and TEB exist: register commands, load native plugins

// fme_compat.c's host-side entry points. Declared here for the same reason: fme_compat.h pulls in
// nothing of the extension's runtime view, but it does define FMECompat, and this file must not
// include two spellings of the same struct. The _Static_assert below pins the two layouts together.
extern int fme_compat_scan(const char *plugin_path, void *out);
extern int fme_compat_last_run(const char *tsv_path, const char *mod, char *report, size_t cap);

// The compatibility scan hands its output buffer to fme_compat_scan(), which writes an FMECompat
// into it (FMECompat in upstream/fme/fme_compat.h). int status/scripts/commands/calls/missing/
// missing_calls followed by char report[4096], identical here.
_Static_assert(sizeof(FmeMacbethCompat) == 6 * sizeof(int) + 4096,
               "FmeMacbethCompat must stay bit-identical to upstream/fme/fme_compat.h's FMECompat");

// ---- register-file layout ------------------------------------------------------------------------
// cpu32.h (the FME side) and rt.h (here) name the same 8960-byte Ghidra x86 register file.
_Static_assert(sizeof(CPU) == 8960, "CPU register file is the Ghidra x86 layout");
_Static_assert(R_EAX == 0 && R_ECX == 4 && R_EDX == 8 && R_ESP == 16, "GPR offsets must match cpu32.h");
_Static_assert(REG_TOP == 8900, "x87 TOP byte offset must match cpu32.h");

#define FME_O_ST0 4352   // ST0..ST7: 8-byte doubles, 16 bytes apart (rt.h's x87 layout)

// ---- script command table globals ----------------------------------------------------------------
// script_ext.c defines these too, but FME builds do not compile it (tools/build.py keeps exactly one
// of the two). Initialised to the vanilla FNV values, so with the extension off nothing changes.
int host_fme_hooks_enabled = 0;
uint32_t host_script_cmd_base = 0x01190910u;
uint32_t host_script_cmd_max_opcode = 0x1280u;
uint32_t host_script_cmd_count = 0x280u;

static int fme_enabled(void) {
    static int on = -1;
    if (on < 0) {
        const char *env = getenv("FNV_SCRIPT_EXT");
        on = env && env[0] && strcmp(env, "0") != 0;
    }
    return on;
}

// ---- the guest window hook -----------------------------------------------------------------------
// fme_reserve() chains onto this so the command table's address range is reserved before the image,
// the modules and the heap are placed.
void (*rt_guest_window_hook)(void *, uint64_t);
void fme_macbeth_pre_load(uint8_t *mem, uint64_t size) {
    if (!fme_enabled()) return;
    rt_guest_window_hook = NULL;
    fme_reserve();   // installs fme_window_hook onto rt_guest_window_hook
    if (rt_guest_window_hook) rt_guest_window_hook(mem, size);
}

// ---- host functions the guest calls --------------------------------------------------------------
// FME hands the game an address it CALLs for a command's execute or parse function. Those addresses
// live in [FME_HOSTFN_BASE, FME_HOSTFN_END): rt_dispatch hands them here instead of looking for
// translated code, and the Unicorn fallback stops its block hook on them (fallback.c), so they run
// natively on the very CPU state the guest call left behind.
typedef struct {
    void (*fn)(CPU *);
    void (*fn_ctx)(CPU *, uintptr_t);
    uintptr_t ctx;
    char name[64];
} FmeHostFn;
#define FME_HOSTFN_SLOT_SIZE 8u
#define FME_HOSTFN_SLOTS ((FME_HOSTFN_END - FME_HOSTFN_BASE) / FME_HOSTFN_SLOT_SIZE)
static FmeHostFn *fme_hostfns[FME_HOSTFN_SLOTS];   // slot 0 stays empty: 0 means "no such function"
static unsigned fme_hostfn_used = 1;               // slots are never freed: high-water mark of the table
static pthread_mutex_t fme_hostfn_lock = PTHREAD_MUTEX_INITIALIZER;

// Slots are 8 bytes apart; the first one is index 1.
static uint32_t fme_hostfn_addr(int i) { return FME_HOSTFN_BASE + FME_HOSTFN_SLOT_SIZE * (uint32_t)i; }

static uint32_t fme_hostfn_alloc(void (*fn)(CPU *), void (*fn_ctx)(CPU *, uintptr_t), uintptr_t ctx,
                                 const char *name) {
    const char *nm = name ? name : "?";
    pthread_mutex_lock(&fme_hostfn_lock);
    for (unsigned i = 1; i < fme_hostfn_used; i++) {
        FmeHostFn *h = fme_hostfns[i];
        // The same function under the same name keeps its address: the game compares execute
        // pointers, and a table entry must stay stable across runs.
        if (h && h->fn == fn && h->fn_ctx == fn_ctx && h->ctx == ctx && !strcmp(h->name, nm)) {
            pthread_mutex_unlock(&fme_hostfn_lock);
            return fme_hostfn_addr((int)i);
        }
    }
    if (fme_hostfn_used >= FME_HOSTFN_SLOTS) {
        pthread_mutex_unlock(&fme_hostfn_lock);
        fprintf(stderr, "[fme] out of host function slots (%u)\n", (unsigned)FME_HOSTFN_SLOTS);
        return 0;
    }
    FmeHostFn *h = calloc(1, sizeof *h);
    if (!h) {
        pthread_mutex_unlock(&fme_hostfn_lock);
        return 0;
    }
    h->fn = fn;
    h->fn_ctx = fn_ctx;
    h->ctx = ctx;
    snprintf(h->name, sizeof h->name, "%s", nm);
    unsigned i = fme_hostfn_used++;
    fme_hostfns[i] = h;   // slots are handed out in order and never freed, so i is the next free one
    pthread_mutex_unlock(&fme_hostfn_lock);
    return fme_hostfn_addr((int)i);
}

int fme_macbeth_is_hostfn(uint32_t a) {
    if (a < FME_HOSTFN_BASE || a >= FME_HOSTFN_END) return 0;
    if ((a - FME_HOSTFN_BASE) % FME_HOSTFN_SLOT_SIZE) return 0;
    return a != FME_HOSTFN_BASE;
}

void fme_macbeth_hostfn_call(CPU *c, uint32_t a) {
    unsigned i = (a - FME_HOSTFN_BASE) / FME_HOSTFN_SLOT_SIZE;
    FmeHostFn *h = (a >= FME_HOSTFN_BASE && a < FME_HOSTFN_END && i < FME_HOSTFN_SLOTS) ? fme_hostfns[i] : NULL;
    if (!h || (!h->fn && !h->fn_ctx)) {
        fprintf(stderr, "[fme] host function %#x (%s) is not bound\n", a, h ? h->name : "?");
        rt_trap(c, TRAP_NOFN, a);
    }
    if (h->fn_ctx) h->fn_ctx(c, h->ctx);
    else h->fn(c);
    // Called like a cdecl guest function: consume the return address the caller pushed.
    SETREG(c, R_ESP, REG(c, R_ESP) + 4u);
}

uint32_t rt_host_fn(gfn fn, const char *name) {
    if (!fn) return 0;
    return fme_hostfn_alloc(fn, NULL, 0, name);
}
uint32_t rt_host_fn_ctx(gfn_ctx fn, uintptr_t ctx, const char *name) {
    if (!fn) return 0;
    return fme_hostfn_alloc(NULL, fn, ctx, name);
}

// ---- guest calls ---------------------------------------------------------------------------------
// A guest function called on FME's behalf (a game function a command needs). Only ESP is saved and
// restored: a callee that returns a float leaves it on the x87 stack for fme_x87_pop(), which the
// copy-everything helper in script_bridge.c would discard.
uint32_t guest_call(CPU *c, uint32_t addr, int nargs, const uint32_t *args) {
    uint32_t saved_esp = REG(c, R_ESP);
    uint32_t sp = (saved_esp - 64u - 4u * (uint32_t)nargs) & ~15u;
    P32(sp, HOST_EXIT_THUNK);
    for (int i = 0; i < nargs; i++) P32(sp + 4u + 4u * (uint32_t)i, args ? args[i] : 0u);
    SETREG(c, R_ESP, sp);
    rt_call(c, addr);
    uint32_t r = REG(c, R_EAX);
    SETREG(c, R_ESP, saved_esp);
    return r;
}

// Pops the x87 stack in Ghidra's shift-register form: ST0 is at 4352, a pop shifts ST1..ST7 down 16
// bytes and advances TOP. (rt.h keeps no separate tag word, so a pop is just the shift.)
double fme_x87_pop(CPU *c) {
    double v;
    memcpy(&v, c->r + FME_O_ST0, 8);
    memmove(c->r + FME_O_ST0, c->r + FME_O_ST0 + 16, 16 * 7);
    memset(c->r + FME_O_ST0 + 16 * 7, 0, 16);
    TOPADJ(c->r, +1);
    return v;
}

// ---- per-thread CPU and TEB ----------------------------------------------------------------------
static _Thread_local RtThread fme_tls_thread;
static _Thread_local CPU *fme_tls_cpu;
static _Thread_local CPU fme_tls_unbound;

void fme_macbeth_thread_bind(CPU *c, uint32_t teb, uint32_t tid) {
    (void)tid;
    fme_tls_cpu = c;
    fme_tls_thread.teb = teb;
}
CPU *rt_cpu(void) {
    if (fme_tls_cpu) return fme_tls_cpu;
    // A host thread that reached guest code without host_thread_init(): FME only reads the TEB for the
    // console echo flag, so an empty record is enough to stay safe.
    static _Thread_local int warned;
    if (!warned) {
        warned = 1;
        fprintf(stderr, "[fme] rt_cpu() on a host thread that was never bound; using an empty state\n");
    }
    return &fme_tls_unbound;
}
RtThread *rt_thread(void) { return &fme_tls_thread; }

// ---- guest allocator -----------------------------------------------------------------------------
// gmalloc / gfree / grealloc are the runtime's (host/gheap.c). gcalloc and gstrdup are the two the
// FME sources additionally use; both live in the same guest heap so the game can free what FME hands
// it. Fixed reservations (e.g. FME_TABLE at 0x21000000) go through host_vm_reserve_fixed() so both
// VirtualAlloc (shims_kernel32.c) and gheap (gheap.c) know the range is occupied.
static struct { uint32_t addr, size; } fme_gvm_ranges[32];
static int fme_gvm_count;

uint32_t gvm_alloc(uint32_t addr, uint32_t size, int commit, int prot) {
    (void)prot;
    if (!size || addr + size < addr) return 0;
    // Re-committing an exact range already reserved by gvm_alloc (e.g. fme_window_hook + fme_init)
    // is idempotent, matching Recomp-Framework's gvm_alloc semantics.
    if (commit) {
        for (int i = 0; i < fme_gvm_count; i++) {
            if (fme_gvm_ranges[i].addr == addr && fme_gvm_ranges[i].size == size) return addr;
        }
    }
    if (!host_vm_reserve_fixed(addr, addr + size)) return 0;
    if (fme_gvm_count < 32) {
        fme_gvm_ranges[fme_gvm_count].addr = addr;
        fme_gvm_ranges[fme_gvm_count].size = size;
        fme_gvm_count++;
    }
    memset(MEM + addr, 0, size);   // the guest window is mapped: the reservation is the commit
    return addr;
}
uint32_t gcalloc(size_t count, size_t size) {
    if (!count || !size) return gmalloc(1);
    if (count > UINT32_MAX / size) return 0;
    return gmalloc((uint32_t)(count * size));   // gmalloc zeroes the block
}
uint32_t gstrdup(const char *s) {
    if (!s) return 0;
    size_t n = strlen(s) + 1;
    if (n > UINT32_MAX) return 0;
    uint32_t p = gmalloc((uint32_t)n);
    if (p) memcpy(MEM + p, s, n);
    return p;
}

// ---- logging -------------------------------------------------------------------------------------
static pthread_mutex_t fme_log_lock = PTHREAD_MUTEX_INITIALIZER;
void rt_log(const char *fmt, ...) {
    va_list ap;
    pthread_mutex_lock(&fme_log_lock);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
    pthread_mutex_unlock(&fme_log_lock);
}

// ---- keyboard, mouse and the game's folders ------------------------------------------------------
uint8_t rt_keys[256];

int rt_dinput_key_down(int dik) {
    if (dik < 0 || dik > 255) return 0;
    uint8_t k[256];
    input_keyboard_state(k);
    return k[dik] != 0;
}
void fnv_input_control(int key, int what, int on) {
    if (key < 0 || key >= 264) return;
    if (what == 0) {                       // hold / release
        if (on) input_script_hold_scancode(key);
        else input_script_release_scancode(key);
    } else if (what == 1) {                // tap: a polling read and the buffered queue both see it
        input_script_tap_buffered(key);
    } else {                               // disable / enable
        input_set_scancode_disabled(key, on);
    }
}
int fnv_input_disabled(int key) {
    if (key < 0 || key >= 264) return 0;
    return input_is_scancode_disabled(key);
}
// flags: 1 what the game sees (scripts' taps and holds, disabled keys left out), 2 the user's own,
// 4 the scripts' only, 8 / 16 the disabled ones. 256..263 are the mouse buttons.
int fnv_input_state(int key, int flags) {
    if (!flags) flags = 1;
    int dis = input_is_scancode_disabled(key);
    int held = key >= 0 && key < 264 && input_is_script_held(key);
    if (key >= 256 && key < 264) {
        uint8_t b[8];
        input_mouse_buttons(b);
        if (b[key - 256]) return (flags & 2) != 0 || ((flags & 1) && (!dis || (flags & 0x18)));
    } else if (key >= 0 && key < 256) {
        uint8_t raw[256];
        input_keyboard_state(raw);
        if (raw[key]) return (flags & 2) != 0 || ((flags & 1) && (!dis || (flags & 0x18)));
    } else {
        return 0;
    }
    if (held) return (flags & 4) != 0 || ((flags & 1) && (!dis || (flags & 0x18)));
    return (flags & 8) && dis;
}

char rt_game_dir[1024];
char rt_data_dir[1024];
char rt_exe_dir[1024];

static void fme_set_dirs(void) {
    const char *root = getenv("FNV_ROOT");
    if (!root || !root[0]) root = host_game_dir();
    snprintf(rt_game_dir, sizeof rt_game_dir, "%s", root && root[0] ? root : ".");
    for (size_t l = strlen(rt_game_dir); l > 1 && rt_game_dir[l - 1] == '/'; l--) rt_game_dir[l - 1] = 0;
    // FME's own files (fme_missing.tsv) belong with the port's other per-user state, so the install
    // stays untouched under the VFS.
    const char *user = getenv("FNV_USER_DIR");
    if (user && user[0]) snprintf(rt_data_dir, sizeof rt_data_dir, "%s/My Games/FalloutNV", user);
    else snprintf(rt_data_dir, sizeof rt_data_dir, "%s", rt_game_dir);
    snprintf(rt_exe_dir, sizeof rt_exe_dir, "%s", rt_game_dir);
}

// "C:\Users\Player\Documents\My Games\FalloutNV\Saves\x.fos" -> the saves folder in use (FNV_SAVES_DIR
// when a mod-manager profile set it, else the user tree); every other path goes through the port's own
// resolver, which already knows about FNV_ROOT, FNV_USER_DIR and the profile INI redirect.
void rt_host_path(const char *win, char *out, size_t n) {
    if (!out || !n) return;
    const char *p = win ? win : "";
    if (p[0] && p[1] == ':') p += 2;
    while (*p == '\\' || *p == '/') p++;
    char norm[1024];
    size_t k = 0;
    for (; *p && k + 1 < sizeof norm; p++) norm[k++] = (*p == '\\') ? '/' : *p;
    norm[k] = 0;
    static const char kSaves[] = "Users/Player/Documents/My Games/FalloutNV/Saves";
    const size_t kSavesLen = sizeof kSaves - 1;
    if (!strncasecmp(norm, kSaves, kSavesLen) && (norm[kSavesLen] == 0 || norm[kSavesLen] == '/')) {
        const char *rest = norm + kSavesLen;
        while (*rest == '/') rest++;
        const char *saves = getenv("FNV_SAVES_DIR");
        if (saves && saves[0]) {
            snprintf(out, n, *rest ? "%s/%s" : "%s", saves, rest);
            return;
        }
        const char *user = getenv("FNV_USER_DIR");
        if (user && user[0]) {
            snprintf(out, n, *rest ? "%s/My Games/FalloutNV/Saves/%s" : "%s/My Games/FalloutNV/Saves",
                     user, rest);
            return;
        }
    }
    host_path(win, out, n);
}

// ---- the VFS routing the FME sources see ----------------------------------------------------------
// The extension builds paths as "<rt_game_dir>/Data/<rel>" (older code: "<rt_game_dir>/<rel>"). Those
// under Data/ go through the overlay; everything else (its own fme_missing.tsv, the Saves folder, a
// plain host path) is left to libc.
static const char *fme_data_rel(const char *path, char *out, size_t n) {
    if (!path || !path[0]) return NULL;
    if (rt_game_dir[0]) {
        size_t g = strlen(rt_game_dir);
        if (!strncasecmp(path, rt_game_dir, g)) {
            const char *p = path + g;
            if (*p == '/') p++;
            if (!strncasecmp(p, "Data/", 5)) {
                snprintf(out, n, "%s", p + 5);
                return out;
            }
            if (!strncasecmp(p, "Data", 4) && !p[4]) {
                out[0] = 0;
                return out;
            }
            return NULL;
        }
    }
    const char *p = path;
    while (p[0] == '.' && p[1] == '/') p += 2;
    if (!strncasecmp(p, "Data/", 5)) {
        snprintf(out, n, "%s", p + 5);
        return out;
    }
    return NULL;
}

static int fme_wants_write(const char *mode) {
    return mode && (strchr(mode, 'w') || strchr(mode, 'a') || strchr(mode, '+'));
}

FILE *fme_vfs_fopen(const char *path, const char *mode) {
    char rel[1024], host_p[1400];
    if (fme_data_rel(path, rel, sizeof rel)) {
        if (fme_wants_write(mode)) {
            // Appending and read-modify-write both start from the file the game would have read.
            int copy = mode && (mode[0] == 'a' || strchr(mode, '+') != NULL);
            host_vfs_resolve_write(rel, host_p, sizeof host_p, copy);
        } else {
            host_vfs_resolve_read(rel, host_p, sizeof host_p);
        }
        return fopen(host_p, mode);
    }
    return fopen(path, mode);
}

int fme_vfs_stat(const char *path, struct stat *st) {
    char rel[1024], host_p[1400];
    if (fme_data_rel(path, rel, sizeof rel)) {
        host_vfs_resolve_read(rel, host_p, sizeof host_p);
        return stat(host_p, st);
    }
    return stat(path, st);
}

int fme_vfs_access(const char *path, int mode) {
    char rel[1024], host_p[1400];
    if (fme_data_rel(path, rel, sizeof rel)) {
        host_vfs_resolve_read(rel, host_p, sizeof host_p);
        return access(host_p, mode);
    }
    return access(path, mode);
}

// mode_t is `unsigned short` on this target, which is also how upstream/fme/fme_jip.c declares mkdir.
int fme_vfs_mkdir(const char *path, unsigned short mode) {
    char rel[1024], host_p[1400];
    if (fme_data_rel(path, rel, sizeof rel)) {
        host_vfs_resolve_write(rel, host_p, sizeof host_p, 0);
        return mkdir(host_p, (mode_t)mode);
    }
    return mkdir(path, (mode_t)mode);
}

void *fme_vfs_dlopen(const char *path, int flags) {
    char rel[1024], host_p[1400];
    if (fme_data_rel(path, rel, sizeof rel)) {
        host_vfs_resolve_read(rel, host_p, sizeof host_p);
        return dlopen(host_p, flags);
    }
    return dlopen(path, flags);
}

int fme_vfs_rename(const char *from, const char *to) {
    char rel_from[1024], rel_to[1024], host_from[1400], host_to[1400];
    const char *src = from;
    const char *dst = to;
    if (fme_data_rel(from, rel_from, sizeof rel_from)) {
        host_vfs_resolve_write(rel_from, host_from, sizeof host_from, 1);
        src = host_from;
    }
    if (fme_data_rel(to, rel_to, sizeof rel_to)) {
        host_vfs_resolve_write(rel_to, host_to, sizeof host_to, 0);
        dst = host_to;
    }
    return rename(src, dst);
}

int fme_vfs_remove(const char *path) {
    char rel[1024], host_p[1400];
    if (fme_data_rel(path, rel, sizeof rel)) {
        host_vfs_resolve_read(rel, host_p, sizeof host_p);
        return remove(host_p);
    }
    return remove(path);
}

int fme_vfs_unlink(const char *path) {
    char rel[1024], host_p[1400];
    if (fme_data_rel(path, rel, sizeof rel)) {
        host_vfs_resolve_read(rel, host_p, sizeof host_p);
        return unlink(host_p);
    }
    return unlink(path);
}

// A directory listing merged across the overlay's layers. The FME sources walk it with
// opendir/readdir/closedir, so the listing is snapshotted when the directory is opened.
// (rt32.h makes `FmeDir` a typedef name on the extension's side; here it stays a struct tag and the
// header that declares the prototypes spells it `struct FmeDir`.)
typedef struct {
    char **names;
    int count;
} FmeDirAcc;
struct FmeDir {
    struct dirent entry;   // what readdir() returns (d_name lives inside it)
    char **names;
    int count, cursor;
};

static void fme_dir_collect(const char *name, int is_dir, void *ctx) {
    (void)is_dir;
    FmeDirAcc *acc = ctx;
    if (acc->count >= 8192) return;
    char *copy = strdup(name);
    if (copy) acc->names[acc->count++] = copy;
}

struct FmeDir *fme_vfs_opendir(const char *path) {
    char rel[1024];
    enum { FME_DIR_MAX = 8192 };
    char **names = calloc(FME_DIR_MAX, sizeof *names);
    if (!names) return NULL;
    struct FmeDir *d = calloc(1, sizeof *d);
    if (!d) { free(names); return NULL; }
    int n = 0;
    if (fme_data_rel(path, rel, sizeof rel)) {
        FmeDirAcc acc = {names, 0};
        host_vfs_list_dir(rel, fme_dir_collect, &acc);
        n = acc.count;
        if (!n) {   // the Data/ subdirectory exists nowhere: as for the plain opendir, no listing
            free(names);
            free(d);
            errno = ENOENT;
            return NULL;
        }
    } else {
        DIR *raw = opendir(path);
        if (!raw) { free(names); free(d); return NULL; }
        struct dirent *e;
        while ((e = readdir(raw)) && n < FME_DIR_MAX) {
            char *copy = strdup(e->d_name);
            if (copy) names[n++] = copy;
        }
        closedir(raw);
    }
    d->names = names;
    d->count = n;
    return d;
}

struct dirent *fme_vfs_readdir(struct FmeDir *d) {
    if (!d || d->cursor >= d->count) return NULL;
    memset(&d->entry, 0, sizeof d->entry);
    snprintf(d->entry.d_name, sizeof d->entry.d_name, "%s", d->names[d->cursor++]);
    d->entry.d_type = DT_UNKNOWN;
    return &d->entry;
}

int fme_vfs_closedir(struct FmeDir *d) {
    if (!d) return -1;
    for (int i = 0; i < d->count; i++) free(d->names[i]);
    free(d->names);
    free(d);
    return 0;
}

// ---- start-up ------------------------------------------------------------------------------------
void fme_macbeth_post_init(CPU *c) {
    if (!fme_enabled()) return;
    fme_set_dirs();
    fme_macbeth_thread_bind(c, REG(c, 272), G32(REG(c, 272) + 0x24));
    fme_init();
    // Only switch the game onto FME's relocated table if FME actually populated it (e.g. FME=0 or
    // a failed table reservation leaves 0x21000000 empty, in which case vanilla table stays active).
    if (!G32(0x21000000u)) {
        fprintf(stderr, "[fme] extension inactive (table at 0x21000000 not populated); keeping vanilla table\n");
        return;
    }
    host_script_cmd_base = 0x21000000u;
    host_script_cmd_max_opcode = 0x8000u;
    host_script_cmd_count = 0x7000u;
    host_fme_hooks_enabled = 1;
    fprintf(stderr, "[fme] command table -> %#x (%u slots, max opcode %#x)\n", host_script_cmd_base,
            host_script_cmd_count, host_script_cmd_max_opcode);
}

// ---- mod compatibility (fme_compat.c) ------------------------------------------------------------
// The mod manager calls these from its own background queue; fme_compat_scan()'s registry() fills
// static tables on first use and the scan itself keeps a function-static `miss` array, so scans are
// serialised. Nothing here touches guest memory, so a scan may also run while the game is playing.
static pthread_mutex_t fme_compat_lock = PTHREAD_MUTEX_INITIALIZER;

int fme_macbeth_compat_available(void) { return 1; }

int fme_macbeth_compat_scan_plugin(const char *plugin_path, FmeMacbethCompat *out) {
    if (!out) return 0;
    if (!plugin_path || !plugin_path[0]) {
        memset(out, 0, sizeof *out);
        out->status = FME_MACBETH_COMPAT_UNAVAILABLE;
        return 0;
    }
    pthread_mutex_lock(&fme_compat_lock);
    int ok = fme_compat_scan(plugin_path, out);
    pthread_mutex_unlock(&fme_compat_lock);
    if (!ok) {
        // Unreadable/corrupt plugin: the scan already zeroed *out, so only the status needs a value
        // the UI can tell apart from PLAIN ("no extender commands").
        memset(out, 0, sizeof *out);
        out->status = FME_MACBETH_COMPAT_UNAVAILABLE;
        return 0;
    }
    return 1;
}

int fme_macbeth_compat_last_run(const char *tsv_path, const char *mod, char *report, size_t cap) {
    if (!report || !cap) return 0;
    report[0] = 0;
    if (!tsv_path || !tsv_path[0]) return 0;
    return fme_compat_last_run(tsv_path, mod, report, cap);
}

#else   // no WITH_FME, or a game other than Fallout: New Vegas

// Non-FME builds keep script_ext.c's own definitions of the table globals; these no-ops keep host.c,
// rt_dispatch.c and fallback.c free of #ifdefs. host_fme_hooks_enabled is still defined here so that
// a translation unit carrying gated hook blocks links (only FNV translations do).
int host_fme_hooks_enabled = 0;

int fme_macbeth_is_hostfn(uint32_t a) {
    (void)a;
    return 0;
}
void fme_macbeth_hostfn_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
void fme_macbeth_thread_bind(CPU *c, uint32_t teb, uint32_t tid) {
    (void)c;
    (void)teb;
    (void)tid;
}
void fme_macbeth_pre_load(uint8_t *mem, uint64_t size) {
    (void)mem;
    (void)size;
}
void fme_macbeth_post_init(CPU *c) { (void)c; }

// No WITH_FME: the mod manager keeps its plugin table exactly as it was (no compatibility column)
// and never scans. These stubs report that explicitly rather than silently pretending to succeed.
int fme_macbeth_compat_available(void) { return 0; }

int fme_macbeth_compat_scan_plugin(const char *plugin_path, FmeMacbethCompat *out) {
    (void)plugin_path;
    if (!out) return 0;
    memset(out, 0, sizeof *out);
    out->status = FME_MACBETH_COMPAT_UNAVAILABLE;
    return 0;
}

int fme_macbeth_compat_last_run(const char *tsv_path, const char *mod, char *report, size_t cap) {
    (void)tsv_path;
    (void)mod;
    if (report && cap) report[0] = 0;
    return 0;
}

#endif