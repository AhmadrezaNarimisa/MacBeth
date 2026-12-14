// MacBeth host port: the bridge between upstream/fme/ (the FNV-Mac-Extension sources) and this
// recompiler's runtime.
//
// upstream/fme/*.c are compiled in isolation against upstream/recomp/host/fme_shim/rt32.h and
// cpu32.h (their own view of the guest), while this file is built with rt.h, host.h and input.h like
// every other MacBeth host source. Everything the two sides share lives here: the host-function
// table, the CPU/thread bindings, the guest allocator, the DirectInput state and the VFS routing.
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>
#include "../rt.h"
#include "host.h"
#include "input.h"

// The script command table the translated game indexes. These names are also defined by
// script_ext.c (the pre-FME "--legacy-script-ext" build); fme_macbeth_shim.c only defines them when
// WITH_FME is set, and script_ext.c is left out of FME builds, so exactly one of the two provides
// them. Non-FNV games never compile either.
extern uint32_t host_script_cmd_base;
extern uint32_t host_script_cmd_max_opcode;
extern uint32_t host_script_cmd_count;
extern int host_fme_hooks_enabled;   // read by the gated hook blocks emit.py writes into the TUs

// Guest address range handed out to FME's host functions: [FME_HOSTFN_BASE, FME_HOSTFN_END).
#define FME_HOSTFN_BASE 0xFF000000u
#define FME_HOSTFN_END  0xFF100000u    // 16 * 65536 bytes: 65536 / 2 slots at 8 bytes each

// ---- the extension-facing surface ----------------------------------------------------------------
// The mirror of fme_shim/rt32.h, spelled for this side. The two headers are never included together
// (rt32.h is for upstream/fme/*.c only), so keeping both in sync here is what makes the two halves
// link; fme_shim_test.c checks them against each other.
typedef void (*gfn)(CPU *);
typedef void (*gfn_ctx)(CPU *, uintptr_t);
typedef struct RtThread {
    uint32_t teb;   // the guest thread's TEB (FS base)
} RtThread;

CPU *rt_cpu(void);
RtThread *rt_thread(void);
void rt_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
uint32_t guest_call(CPU *c, uint32_t addr, int nargs, const uint32_t *args);
uint32_t rt_host_fn(gfn fn, const char *name);
uint32_t rt_host_fn_ctx(gfn_ctx fn, uintptr_t ctx, const char *name);
extern void (*rt_guest_window_hook)(void *, uint64_t);

double fme_x87_pop(CPU *c);   // pop ST0 (cpu32.h declares it for the extension side)

uint32_t gvm_alloc(uint32_t addr, uint32_t size, int commit, int prot);
uint32_t gcalloc(size_t count, size_t size);
uint32_t gstrdup(const char *s);

// The keyboard the DirectInput shims see (rt32.h declares these for the extension side).
extern uint8_t rt_keys[256];
int rt_dinput_key_down(int dik);
void fnv_input_control(int key, int what, int on);
int fnv_input_disabled(int key);
int fnv_input_state(int key, int flags);

// The game's folders, filled in before the extension starts.
extern char rt_game_dir[1024];
extern char rt_data_dir[1024];
extern char rt_exe_dir[1024];
void rt_host_path(const char *win, char *out, size_t n);

// The Data/-relative VFS routing the extension's fopen/stat/opendir/dlopen go through.
struct FmeDir;
FILE *fme_vfs_fopen(const char *path, const char *mode);
int fme_vfs_stat(const char *path, struct stat *st);
int fme_vfs_access(const char *path, int mode);
int fme_vfs_mkdir(const char *path, unsigned short mode);
struct FmeDir *fme_vfs_opendir(const char *path);
struct dirent *fme_vfs_readdir(struct FmeDir *d);
int fme_vfs_closedir(struct FmeDir *d);
void *fme_vfs_dlopen(const char *path, int flags);
int fme_vfs_rename(const char *from, const char *to);
int fme_vfs_remove(const char *path);
int fme_vfs_unlink(const char *path);

int fme_macbeth_is_hostfn(uint32_t a);              // is `a` one of FME's callable host functions?
void fme_macbeth_hostfn_call(CPU *c, uint32_t a);   // run it (and pop its argument list)

// Tell FME which guest thread is running on this host thread. Every host thread that may enter guest
// code calls this (host_thread_init does).
void fme_macbeth_thread_bind(CPU *c, uint32_t teb, uint32_t tid);

// Called by host.c around the guest's life: before the PE is mapped, and once the heap/TEB exist.
void fme_macbeth_pre_load(uint8_t *mem, uint64_t size);
void fme_macbeth_post_init(CPU *c);

// ---- in-process mod compatibility bridge ---------------------------------------------------------
// upstream/fme/fme_compat.c scans a plugin's compiled scripts for script-extender commands without
// a game running; the mod manager runs that scan inside this process (no subprocess, no .app hop).
// The layout below mirrors upstream/fme/fme_compat.h (FMECompat) field for field, because
// fme_macbeth_compat_scan_plugin() hands its `out` straight to fme_compat_scan(). Status values add
// FME_MACBETH_COMPAT_UNAVAILABLE (-1) in front of FME's own FME_COMPAT_PLAIN..FME_COMPAT_NO; the
// three values therefore line up numerically and need no translation.
enum {
    FME_MACBETH_COMPAT_UNAVAILABLE = -1,   // no WITH_FME build: the scan cannot run at all
    FME_MACBETH_COMPAT_PLAIN = 0,          // no script-extender commands: plain vanilla
    FME_MACBETH_COMPAT_OK = 1,             // every command the scripts use is implemented
    FME_MACBETH_COMPAT_PARTIAL = 2,        // some commands missing, but under a quarter of the calls
    FME_MACBETH_COMPAT_NO = 3,             // a quarter or more of the calls are not implemented
};
typedef struct {
    int status;                     // FME_MACBETH_COMPAT_* (FME_COMPAT_* when produced by the scan)
    int scripts, commands, calls;   // compiled scripts; distinct extender commands used; their calls
    int missing, missing_calls;     // of those, not implemented by FME yet
    char report[4096];              // the details, as text
} FmeMacbethCompat;

// 1 when the extension's compatibility scanner is compiled in (Fallout: New Vegas without
// --legacy-script-ext), 0 otherwise: Fallout 3, Oblivion, Skyrim and legacy-script-ext builds.
int fme_macbeth_compat_available(void);

// Scans one .esp/.esm for the extender commands its compiled scripts call. Returns 1 on success (and
// fills *out), 0 when the file could not be read. Safe to call from a background thread: the scan's
// lazily built command registry is serialised. Without WITH_FME *out is zeroed and its status set to
// FME_MACBETH_COMPAT_UNAVAILABLE.
int fme_macbeth_compat_scan_plugin(const char *plugin_path, FmeMacbethCompat *out);

// Reads what unimplemented commands scripts actually called during the last run, from FME's
// fme_missing.tsv, filtered to `mod` (NULL: every mod). Returns the number of commands found; the
// report is empty when the file is absent or nothing matched.
int fme_macbeth_compat_last_run(const char *tsv_path, const char *mod, char *report, size_t cap);