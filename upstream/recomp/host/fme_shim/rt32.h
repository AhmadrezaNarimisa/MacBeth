// SPDX-License-Identifier: GPL-3.0-or-later
// MacBeth host port: what the upstream FME sources expect from the recompiler's runtime.
//
// upstream/fme/*.c is written against a different runtime's rt32.h. This file is that runtime's
// surface, rebuilt on MacBeth's guest memory model, so the 18 FME translation units compile
// unchanged. It is included ONLY by those TUs (never together with rt.h / host.h): the CPU layout
// comes from cpu32.h, and the host side that provides every symbol here is
// upstream/recomp/host/fme_macbeth_shim.c.
//
// Standard headers come first, before the file/directory redirection macros below rewrite names.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <ctype.h>
#include <time.h>
#include <math.h>
#include <dirent.h>
#include <sys/stat.h>
#include <dlfcn.h>
#include <unistd.h>
#include <pthread.h>
#include <regex.h>
#include "cpu32.h"

// ---- guest memory -------------------------------------------------------------------------------
// The 4 GiB guest window; guest addresses are plain 32-bit offsets into it.
#ifdef RT_FIXED_MEM
#define MEM ((uint8_t *)0x300000000000ULL)   // fixed window: fold the base into every access
#else
extern uint8_t *MEM;
#endif

static inline void *gp(uint32_t a) { return a ? (void *)(MEM + a) : NULL; }
static inline uint32_t hg(const void *p) { return p ? (uint32_t)((const uint8_t *)p - MEM) : 0u; }

static inline uint8_t rd8(uint32_t a) { uint8_t v; memcpy(&v, MEM + a, 1); return v; }
static inline uint16_t rd16(uint32_t a) { uint16_t v; memcpy(&v, MEM + a, 2); return v; }
static inline uint32_t rd32(uint32_t a) { uint32_t v; memcpy(&v, MEM + a, 4); return v; }
static inline uint64_t rd64(uint32_t a) { uint64_t v; memcpy(&v, MEM + a, 8); return v; }
static inline float rdf(uint32_t a) { float v; memcpy(&v, MEM + a, 4); return v; }
static inline double rdd(uint32_t a) { double v; memcpy(&v, MEM + a, 8); return v; }

static inline void wr8(uint32_t a, uint8_t v) { memcpy(MEM + a, &v, 1); }
static inline void wr16(uint32_t a, uint16_t v) { memcpy(MEM + a, &v, 2); }
static inline void wr32(uint32_t a, uint32_t v) { memcpy(MEM + a, &v, 4); }
static inline void wr64(uint32_t a, uint64_t v) { memcpy(MEM + a, &v, 8); }
static inline void wrf(uint32_t a, float v) { memcpy(MEM + a, &v, 4); }
static inline void wrd(uint32_t a, double v) { memcpy(MEM + a, &v, 8); }

// "s" = safe: the read of a null object reports 0 and the write to one is dropped, which is how the
// extender's sources probe optional game pointers.
static inline uint8_t rds8(uint32_t a) { return a ? rd8(a) : 0; }
static inline uint16_t rds16(uint32_t a) { return a ? rd16(a) : 0; }
static inline uint32_t rds32(uint32_t a) { return a ? rd32(a) : 0; }
static inline uint64_t rds64(uint32_t a) { return a ? rd64(a) : 0; }
static inline float rdsf(uint32_t a) { return a ? rdf(a) : 0.0f; }
static inline double rdsd(uint32_t a) { return a ? rdd(a) : 0.0; }
static inline void wrs8(uint32_t a, uint8_t v) { if (a) wr8(a, v); }
static inline void wrs16(uint32_t a, uint16_t v) { if (a) wr16(a, v); }
static inline void wrs32(uint32_t a, uint32_t v) { if (a) wr32(a, v); }
static inline void wrs64(uint32_t a, uint64_t v) { if (a) wr64(a, v); }
static inline void wrsf(uint32_t a, float v) { if (a) wrf(a, v); }
static inline void wrsd(uint32_t a, double v) { if (a) wrd(a, v); }

// Argument i of the guest function `c` is currently in: the return address sits at [esp].
#define ARG(i) rds32(c->esp + 4u + 4u * (uint32_t)(i))

// ---- the running guest -------------------------------------------------------------------------
typedef struct RtThread {
    uint32_t teb;   // the guest thread's TEB (FS base)
} RtThread;

CPU *rt_cpu(void);              // this host thread's CPU state
RtThread *rt_thread(void);      // this host thread's guest thread record

void rt_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

// Runs a guest function with `nargs` cdecl arguments and returns EAX. Only ESP is saved and restored,
// so an x87 value the callee leaves on the stack survives for fme_x87_pop().
uint32_t guest_call(CPU *c, uint32_t addr, int nargs, const uint32_t *args);

// Host functions the guest can call through an address: fn(c) or fn(c, ctx).
uint32_t rt_host_fn(gfn fn, const char *name);
typedef void (*gfn_ctx)(CPU *, uintptr_t);
uint32_t rt_host_fn_ctx(gfn_ctx fn, uintptr_t ctx, const char *name);

// Called with the guest window's base and size before the image is mapped, so an extension can carve
// out memory the guest heap and the image then keep away from.
extern void (*rt_guest_window_hook)(void *, uint64_t);

// Guest memory handed to an extension (inside the 4 GiB window).
uint32_t gvm_alloc(uint32_t addr, uint32_t size, int commit, int prot);
uint32_t gmalloc(uint32_t size);
uint32_t gcalloc(size_t count, size_t size);
uint32_t grealloc(uint32_t p, uint32_t size);
void gfree(uint32_t p);
uint32_t gstrdup(const char *s);

// The game's folders, filled in before the extension starts.
extern char rt_game_dir[1024];   // the install folder (holds Data/)
extern char rt_data_dir[1024];   // the folder FME writes its own files to
extern char rt_exe_dir[1024];    // the folder the executable is in
void rt_host_path(const char *win, char *out, size_t n);

// The keyboard as the DirectInput shims see it.
extern uint8_t rt_keys[256];
int rt_dinput_key_down(int dik);
void fnv_input_control(int key, int what, int on);   // what: 0 hold, 1 tap, 2 disable
int fnv_input_disabled(int key);
int fnv_input_state(int key, int flags);

// ---- file and directory redirection -------------------------------------------------------------
// Everything the extension opens under the game's Data/ goes through MacBeth's VFS overlay (the mod
// layers, the overwrite directory, plugin load order), while everything else (the Saves folder, its
// own fme_missing.tsv) uses the plain host path. The host side is fme_macbeth_shim.c, on top of
// host_vfs_resolve_read / host_vfs_resolve_write / host_vfs_list_dir in shims_files.c.
typedef struct FmeDir FmeDir;

FILE *fme_vfs_fopen(const char *path, const char *mode);
int fme_vfs_stat(const char *path, struct stat *st);
int fme_vfs_access(const char *path, int mode);
int fme_vfs_mkdir(const char *path, unsigned short mode);   // mode_t
FmeDir *fme_vfs_opendir(const char *path);
struct dirent *fme_vfs_readdir(FmeDir *d);
int fme_vfs_closedir(FmeDir *d);
void *fme_vfs_dlopen(const char *path, int flags);
int fme_vfs_rename(const char *from, const char *to);
int fme_vfs_remove(const char *path);
int fme_vfs_unlink(const char *path);

// Function-like macros, so `struct stat` / `DIR` in a declaration is never mangled.
// mkdir() is not redirected: upstream/fme/fme_jip.c declares it itself
// (`extern int mkdir(const char *, unsigned short);`), which a macro would rewrite into nonsense.
// Its paths are `$rt_game_dir/Data/Config`, i.e. never a Data/-relative path the overlay owns.
#define fopen(p, m) fme_vfs_fopen((p), (m))
#define stat(p, s) fme_vfs_stat((p), (s))
#define access(p, m) fme_vfs_access((p), (m))
#define dlopen(p, f) fme_vfs_dlopen((p), (f))
#define rename(a, b) fme_vfs_rename((a), (b))
#define remove(p) fme_vfs_remove((p))
#define unlink(p) fme_vfs_unlink((p))
#define DIR FmeDir
#define opendir(p) fme_vfs_opendir((p))
#define readdir(d) fme_vfs_readdir((d))
#define closedir(d) fme_vfs_closedir((d))