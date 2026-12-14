// Direct3D 9 32-bit guest -> 64-bit native mtld3d COM bridge (default when bundled; FNV_RENDERER=legacy for fallback).
//
// Loads libmtld3d.dylib (built from mtld3d feat/native-d3d) lazily via dlopen,
// wraps every 64-bit host COM object in a 32-bit guest COM proxy (via com.c),
// marshals the 5 structs whose layout differs between i386 and arm64, forces
// Windowed=TRUE with the host NSView* (fnv_host_view), and stages Lock/LockRect/
// LockBox pointers transiently in guest memory.
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include "d3d9_mtld3d.h"
#include "d3d9_backend.h"
#include "FNVDisplay.h"

#define D3D_OK 0u
#define D3DERR_NOTAVAILABLE 0x8876086Au
#define D3DERR_INVALIDCALL  0x8876086Cu
#define E_NOINTERFACE       0x80004002u
#define E_NOTIMPL           0x80004001u
#define D3DLOCK_READONLY    0x00000010u
#define D3DLOCK_NOOVERWRITE 0x00001000u
#define D3DLOCK_DISCARD     0x00002000u
#define D3DUSAGE_WRITEONLY  0x00000008u
#define D3DUSAGE_DYNAMIC    0x00000200u

// Weak host hooks so standalone C unit tests link without AppKit.
__attribute__((weak)) void *fnv_host_view(void) { return NULL; }
__attribute__((weak)) void fnv_wait_active(void) {}
__attribute__((weak)) int fnv_display_max_fps(void) { return 0; }
__attribute__((weak)) int fnv_display_vsync(void) { return -1; }
__attribute__((weak)) void input_frame_draws(uint64_t n) { (void)n; }
__attribute__((weak)) void input_script_tick(uint64_t f) { (void)f; }
extern int fnv_mtld3d_present_hook(uint32_t, void *, void *, void *, void *, void *, void *, uint64_t, void *) __attribute__((weak));
// Optional pre-HUD scene hook (macos/FNVSceneFX.m) and its enable flag (macos/FNVDisplay.c).
// Weakly-undefined, and with the same local no-op stub pattern as rt_fallout_tickfix_present below:
// ld64 refuses a weakly-undefined reference, so there has to be a definition in this TU for the probe
// and standalone bridge test builds, and a real definition elsewhere in the binary overrides it.
extern void fnv_mtld3d_scene_hook(void *, void *, void *, void *, void *, const Mtld3dSceneHookInfo *, void *) __attribute__((weak));
__attribute__((weak)) void fnv_mtld3d_scene_hook(void *d, void *cb, void *c, void *dz, void *fz,
                                                 const Mtld3dSceneHookInfo *i, void *ud) {
    (void)d; (void)cb; (void)c; (void)dz; (void)fz; (void)i; (void)ud;
}
extern int fnv_graphics_scene_fx_active(void) __attribute__((weak));
__attribute__((weak)) int fnv_graphics_scene_fx_active(void) { return 0; }
// SceneFX's toggle snapshot (macos/FNVDisplay.c). Same weak-stub pattern: the stub reports "nothing
// enabled", which is also the correct answer for every standalone / probe build.
extern void fnv_graphics_get_scene_fx(FNVSceneFXConfig *) __attribute__((weak));
__attribute__((weak)) void fnv_graphics_get_scene_fx(FNVSceneFXConfig *out) {
    (void)out;
}
#ifdef FNV_GAME_SKYRIM
// Defined in d3d9.c (same binary, except in the standalone mtld3d bridge test build).
extern void skyrim_havok_tick(void) __attribute__((weak));
#elif !defined(FNV_GAME_OBLIVION)
// Fallout 3 / FNV Tick Fix, driven once per rendered frame from after_present_hooks() (defined in
// rt_dispatch.c). The weak no-op is only a link stub for probe / standalone test builds: ld64
// refuses a weakly-undefined reference, and a real definition overrides it.
extern void rt_fallout_tickfix_present(void) __attribute__((weak));
__attribute__((weak)) void rt_fallout_tickfix_present(void) {}
#endif

// ---- host dylib loader & MTLD3D_CONFIG ---------------------------------------------------------
typedef void *(*Direct3DCreate9Fn)(uint32_t sdk_version);
typedef int32_t (*Direct3DCreate9ExFn)(uint32_t sdk_version, void **out);
typedef int (*MtlD3DPresentHookFn)(uint32_t, void *, void *, void *, void *, void *, void *, uint64_t, void *);
typedef void (*MtlD3DSetPresentHookFn)(MtlD3DPresentHookFn, void *);
typedef void (*MtlD3DSetDepthCaptureFn)(int);
typedef void *(*MtlD3DGetPresentDepthFn)(void);
typedef void (*MtlD3DSetTemporalConfigFn)(const Mtld3dTemporalConfig *);
typedef void (*MtlD3DSetCameraProviderFn)(Mtld3dCameraProviderFn);
typedef int (*MtlD3DGetSceneCasActiveFn)(void);
typedef int (*MtlD3DGetPresentTemporalInfoFn)(Mtld3dPresentTemporalInfo *);
typedef void (*MtlD3DSetSceneHookFn)(MtlD3DSceneHookFn, void *);
typedef void *(*MtlD3DLockReserveFn)(void *user, size_t len, size_t align);
typedef int32_t (*MtlD3DSetLockMemorySourceFn)(MtlD3DLockReserveFn, void *);

static pthread_mutex_t g_init_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_mode_state = -1; // -1 = unknown, 0 = legacy, 1 = mtld3d
static int g_zero_copy_enabled;
static uint32_t g_staged_locks_live; // atomic count of live non-zero-copy LockRecs

static void *mtld3d_lock_reserve(void *user, size_t len, size_t align) {
    (void)user;
    return gheap_reserve_host_aligned(len, align);
}

static inline int host_ptr_to_guest(const void *p, uint32_t *out_g) {
    if (!p || !MEM) return 0;
    uintptr_t u = (uintptr_t)p;
    uintptr_t b = (uintptr_t)MEM;
    if (u >= b + 0x10000u && u < b + 0x100000000ULL) {
        *out_g = (uint32_t)(u - b);
        return 1;
    }
    return 0;
}
static void *g_dylib;
static Direct3DCreate9Fn g_host_create9;
static Direct3DCreate9ExFn g_host_create9_ex;
// Optional scene depth & pre-HUD scene color exports (NULL when the dylib predates them).
static MtlD3DSetDepthCaptureFn g_host_set_depth_capture;
static MtlD3DGetPresentDepthFn g_host_get_present_depth;
static MtlD3DSetDepthCaptureFn g_host_set_scene_color_capture;
static MtlD3DGetPresentDepthFn g_host_get_present_scene_color;
// Optional temporal exports (NULL when the dylib predates them).
static MtlD3DSetTemporalConfigFn g_host_set_temporal_config;
static MtlD3DSetCameraProviderFn g_host_set_camera_provider;
static MtlD3DGetSceneCasActiveFn g_host_get_scene_cas_active;
static MtlD3DGetPresentTemporalInfoFn g_host_get_present_temporal_info;
// Optional pre-HUD scene hook export (NULL when the dylib predates SceneFX).
static MtlD3DSetSceneHookFn g_host_set_scene_hook;
static int g_scene_hook_synced;    // 0 = cleared, 1 = registered
static int g_scene_color_for_fg;   // 1 when Apple Frame Gen wants pre-HUD scene color
static int g_scene_color_sent = -1;// last value pushed to g_host_set_scene_color_capture (-1 = unsent)
static int g_scene_camera_capture_needed;
// God rays / screen-space contact shadows are the only consumers of the engine sun direction. Set from
// d3d9_mtld3d_sync_scene_hook() and read on the render thread, so the Skyrim RTTI scan never runs for a
// user who has both off (GitHub Issue #13 invariant).
static int g_scene_sun_capture_needed;
static uint64_t g_present_frames;

static const char *game_tag(void) {
#if defined(FNV_GAME_SKYRIM)
    return "skyrim";
#elif defined(FNV_GAME_FALLOUT3)
    return "fallout3";
#elif defined(FNV_GAME_OBLIVION)
    return "oblivion";
#else
    return "fnv";
#endif
}

static void ensure_dir_p(const char *path) {
    char tmp[512];
    snprintf(tmp, sizeof tmp, "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) break;
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

static void configure_mtld3d_env(void) {
    static int configured;
    if (configured) return;
    configured = 1;

    const char *home = getenv("HOME");
    if (!home || !home[0]) home = "/tmp";
    const char *tag = game_tag();
    char cache_dir[512], log_dir[512];
    const char *env_cache = getenv("FNV_MTLD3D_CACHE_DIR");
    const char *env_log = getenv("FNV_MTLD3D_LOG_DIR");
    if (env_cache && env_cache[0]) {
        snprintf(cache_dir, sizeof cache_dir, "%s", env_cache);
    } else {
#ifdef FNV_PROBE
        snprintf(cache_dir, sizeof cache_dir, "/tmp/mtld3d-probe-cache");
#else
        snprintf(cache_dir, sizeof cache_dir, "%s/Library/Caches/fnv-macos/mtld3d/%s", home, tag);
#endif
    }
    if (env_log && env_log[0]) {
        snprintf(log_dir, sizeof log_dir, "%s", env_log);
    } else {
#ifdef FNV_PROBE
        snprintf(log_dir, sizeof log_dir, "/tmp/mtld3d-probe-logs");
#else
        snprintf(log_dir, sizeof log_dir, "%s/Library/Logs/mtld3d-%s", home, tag);
#endif
    }
    ensure_dir_p(cache_dir);
    ensure_dir_p(log_dir);
#ifdef FNV_GAME_SKYRIM
    const char *spoof = "amd";
#else
    const char *spoof = "nvidia";
#endif
    int max_fps = fnv_display_max_fps ? fnv_display_max_fps() : 0;
    const char *headless = getenv("FNV_HEADLESS");
    const char *user_cfg = getenv("MTLD3D_CONFIG");

    char cfg[2048];
    // color.space=accurate: D3D9 games author sRGB; tag the CAMetalLayer with kCGColorSpaceSRGB so
    // macOS color management maps it correctly instead of passthrough-stretching into P3/HDR primaries.
    int n = snprintf(cfg, sizeof cfg,
        "adapter.spoof=%s;shaderCache.dir=%s;log.dir=%s;color.hdr.enable=false;color.space=accurate;"
        "memory.pageboxPoolCapMB=64;memory.vbibRetentionCapMB=192",
        spoof, cache_dir, log_dir);
    if (max_fps > 0 && n > 0 && (size_t)n < sizeof cfg)
        n += snprintf(cfg + n, sizeof cfg - (size_t)n, ";present.maxFps=%d", max_fps);
    if (headless && headless[0] && n > 0 && (size_t)n < sizeof cfg)
        n += snprintf(cfg + n, sizeof cfg - (size_t)n, ";debug.presentOccluded=true");
    if (user_cfg && user_cfg[0] && n > 0 && (size_t)n < sizeof cfg)
        snprintf(cfg + n, sizeof cfg - (size_t)n, ";%s", user_cfg);
    setenv("MTLD3D_CONFIG", cfg, 1);
}

// Temporal upscaling (MetalFX Temporal) is scene-only: the scene is rendered at fnv_display_scale_percent()
// while the guest keeps the native output size. Anything else pushes enabled=0 so a stale config never leaks.
static void push_temporal_config(void) {
    static const float sharpness_cas[4] = {0.0f, 0.50f, 0.75f, 1.00f};
    Mtld3dTemporalConfig cfg = {0};
    cfg.scale_percent = 100u;
    if (fnv_graphics_upscaler() == FNV_UPSCALER_TEMPORAL && fnv_display_scale_percent() < 100u &&
        d3d9_mtld3d_supports_temporal()) {
        int sharpness = fnv_graphics_sharpness();
        if (sharpness < 0) sharpness = 0;
        if (sharpness > 3) sharpness = 3;
        cfg.enabled = 1;
        cfg.scale_percent = fnv_display_scale_percent();
        cfg.reactive_enabled = 1;
        cfg.reactive_radius = 6;
        cfg.reactive_value = 0.8f;
        cfg.mip_bias_offset = -0.9f;
        cfg.cas_sharpness = sharpness_cas[sharpness];
        cfg.mv_sign = 1.0f;
        cfg.jitter_sign_x = 1.0f;
        cfg.jitter_sign_y = 1.0f;
    }
    d3d9_mtld3d_set_temporal_config(&cfg);
}

static int ensure_loaded(void) {
    pthread_mutex_lock(&g_init_mu);
    if (g_host_create9) { pthread_mutex_unlock(&g_init_mu); return 1; }

    configure_mtld3d_env();
    const char *candidates[4];
    int nc = 0;
    const char *env_path = getenv("FNV_MTLD3D_DYLIB");
    if (env_path && env_path[0]) candidates[nc++] = env_path;
    candidates[nc++] = "@executable_path/../Frameworks/libmtld3d.dylib";
    candidates[nc++] = "@rpath/libmtld3d.dylib";
    candidates[nc++] = "libmtld3d.dylib";

    for (int i = 0; i < nc && !g_dylib; i++) {
        g_dylib = dlopen(candidates[i], RTLD_NOW | RTLD_LOCAL);
        if (g_dylib) {
            fprintf(stderr, "[mtld3d-bridge] loaded %s\n", candidates[i]);
        }
    }
    if (!g_dylib) {
        fprintf(stderr, "[mtld3d-bridge] failed to load libmtld3d.dylib (%s)\n", dlerror());
        if (getenv("FNV_RENDERER_STRICT")) abort();
        g_mode_state = 0;
        pthread_mutex_unlock(&g_init_mu);
        return 0;
    }
    g_host_create9 = (Direct3DCreate9Fn)dlsym(g_dylib, "Direct3DCreate9");
    g_host_create9_ex = (Direct3DCreate9ExFn)dlsym(g_dylib, "Direct3DCreate9Ex");
    if (!g_host_create9) {
        fprintf(stderr, "[mtld3d-bridge] missing Direct3DCreate9 export in dylib\n");
        if (getenv("FNV_RENDERER_STRICT")) abort();
        g_mode_state = 0;
        pthread_mutex_unlock(&g_init_mu);
        return 0;
    }
    MtlD3DSetPresentHookFn set_hook = (MtlD3DSetPresentHookFn)dlsym(g_dylib, "mtld3d_set_present_hook");
    if (set_hook && fnv_mtld3d_present_hook) {
        set_hook(fnv_mtld3d_present_hook, NULL);
        fprintf(stderr, "[mtld3d-bridge] registered post-process present hook\n");
    }
    const char *zc_env = getenv("FNV_MTLD3D_ZERO_COPY");
    int want_zc = !(zc_env && (strcmp(zc_env, "0") == 0 || strcasecmp(zc_env, "false") == 0 ||
                               strcasecmp(zc_env, "off") == 0));
    MtlD3DSetLockMemorySourceFn set_lock_mem =
        (MtlD3DSetLockMemorySourceFn)dlsym(g_dylib, "mtld3d_set_lock_memory_source");
    if (want_zc && set_lock_mem) {
        if (set_lock_mem(mtld3d_lock_reserve, NULL) == (int32_t)D3D_OK) {
            g_zero_copy_enabled = 1;
            fprintf(stderr, "[mtld3d-bridge] registered zero-copy guest Lock memory source\n");
        }
    }
    g_host_set_depth_capture = (MtlD3DSetDepthCaptureFn)dlsym(g_dylib, "mtld3d_set_depth_capture_enabled");
    g_host_get_present_depth = (MtlD3DGetPresentDepthFn)dlsym(g_dylib, "mtld3d_get_present_depth");
    g_host_set_scene_color_capture = (MtlD3DSetDepthCaptureFn)dlsym(g_dylib, "mtld3d_set_scene_color_capture_enabled");
    g_host_get_present_scene_color = (MtlD3DGetPresentDepthFn)dlsym(g_dylib, "mtld3d_get_present_scene_color");
    g_host_set_temporal_config = (MtlD3DSetTemporalConfigFn)dlsym(g_dylib, "mtld3d_set_temporal_config");
    g_host_set_camera_provider = (MtlD3DSetCameraProviderFn)dlsym(g_dylib, "mtld3d_set_camera_provider");
    g_host_get_scene_cas_active = (MtlD3DGetSceneCasActiveFn)dlsym(g_dylib, "mtld3d_get_scene_cas_active");
    g_host_get_present_temporal_info = (MtlD3DGetPresentTemporalInfoFn)dlsym(g_dylib, "mtld3d_get_present_temporal_info");
    // SceneFX's pre-HUD hook. Optional: an older dylib leaves it NULL and SceneFX stays off.
    g_host_set_scene_hook = (MtlD3DSetSceneHookFn)dlsym(g_dylib, "mtld3d_set_scene_hook");
    if (g_host_set_camera_provider) g_host_set_camera_provider(macbeth_scene_camera_query);
    push_temporal_config();
    d3d9_mtld3d_sync_scene_hook();
    pthread_mutex_unlock(&g_init_mu);
    return 1;
}

void d3d9_mtld3d_set_depth_capture(int enabled) {
    if (!g_dylib || !g_host_set_depth_capture) return;
    g_host_set_depth_capture(enabled != 0);
}

void *d3d9_mtld3d_get_present_depth(void) {
    if (!g_dylib || !g_host_get_present_depth) return NULL;
    return g_host_get_present_depth();
}

// Keep mtld3d's pre-HUD overlay boundary detector active whenever EITHER Apple Frame Gen OR the
// SceneFX scene hook is enabled. Inside mtld3d, track_overlay_start() (which emits CaptureSceneColorOp
// so scene_hook fires before the first HUD draw rather than falling back to the post-HUD present
// texture) is gated on scene_color_capture_enabled(). Keeping both owners separate ensures
// FNVPostProcess.m turning capture off for non-FG frames cannot disable SceneFX's pre-HUD split,
// while leaving g_scene_camera_capture_needed off unless Apple FG actually needs the camera FIFO.
static void sync_host_scene_color_capture(void) {
    if (!g_dylib || !g_host_set_scene_color_capture) return;
    int want = (__atomic_load_n(&g_scene_color_for_fg, __ATOMIC_ACQUIRE) ||
                __atomic_load_n(&g_scene_hook_synced, __ATOMIC_ACQUIRE)) ? 1 : 0;
    int prev = __atomic_exchange_n(&g_scene_color_sent, want, __ATOMIC_ACQ_REL);
    if (prev != want) {
        g_host_set_scene_color_capture(want);
    }
}

void d3d9_mtld3d_set_scene_color_capture(int enabled) {
    int on = enabled != 0 ? 1 : 0;
    __atomic_store_n(&g_scene_color_for_fg, on, __ATOMIC_RELEASE);
    __atomic_store_n(&g_scene_camera_capture_needed, on, __ATOMIC_RELEASE);
    sync_host_scene_color_capture();
}

void d3d9_mtld3d_sync_scene_hook(void) {
    // fnv_graphics_scene_fx_active() / fnv_graphics_get_scene_fx() read the config and the FNV_SCENE_*
    // overrides, so this can be re-synced from the main thread after a settings change without
    // touching the dylib loader. The sun gate is updated before the early-outs below so it always
    // follows the current toggles.
    FNVSceneFXConfig cfg;
    memset(&cfg, 0, sizeof cfg);
    if (fnv_graphics_get_scene_fx) fnv_graphics_get_scene_fx(&cfg);
    // Only god rays and screen-space contact shadows consume the engine sun direction, and the scan is
    // pointless when the dylib has no scene hook to draw through.
    int sun_want = g_host_set_scene_hook && (cfg.godrays != 0 || cfg.contact_shadows != 0);
    __atomic_store_n(&g_scene_sun_capture_needed, sun_want ? 1 : 0, __ATOMIC_RELEASE);

    if (!g_host_set_scene_hook) return;
    int want = (fnv_graphics_scene_fx_active && fnv_graphics_scene_fx_active()) ? 1 : 0;
    int prev = __atomic_exchange_n(&g_scene_hook_synced, want, __ATOMIC_ACQ_REL);
    if (prev != want) {
        g_host_set_scene_hook(want ? fnv_mtld3d_scene_hook : NULL, NULL);
        fprintf(stderr, "[mtld3d-bridge] scene hook %s\n", want ? "registered" : "cleared");
    }
    sync_host_scene_color_capture();
}

void *d3d9_mtld3d_get_present_scene_color(void) {
    if (!g_dylib || !g_host_get_present_scene_color) return NULL;
    return g_host_get_present_scene_color();
}

int d3d9_mtld3d_get_present_temporal_info(Mtld3dPresentTemporalInfo *out) {
    if (!out) return 0;
    memset(out, 0, sizeof *out);
    if (!g_dylib || !g_host_get_present_temporal_info) return 0;
    return g_host_get_present_temporal_info(out) != 0;
}

int d3d9_mtld3d_supports_temporal(void) {
    return g_dylib && g_host_set_temporal_config && g_host_set_camera_provider && g_host_get_scene_cas_active;
}

void d3d9_mtld3d_set_temporal_config(const Mtld3dTemporalConfig *cfg) {
    if (!g_dylib || !g_host_set_temporal_config) return;
    g_host_set_temporal_config(cfg);
}

int d3d9_mtld3d_scene_cas_active(void) {
    if (!g_dylib || !g_host_get_scene_cas_active) return 0;
    return g_host_get_scene_cas_active() != 0;
}

int d3d9_mtld3d_active(void) {
    int st = __atomic_load_n(&g_mode_state, __ATOMIC_ACQUIRE);
    if (st >= 0) return st;
    const char *env = getenv("FNV_RENDERER");
    // Default to mtld3d whenever libmtld3d.dylib is available; FNV_RENDERER=legacy opts into legacy.
    int want = (env && strcasecmp(env, "legacy") == 0) ? 0 : 1;
    if (want && !ensure_loaded()) want = 0;
    __atomic_store_n(&g_mode_state, want, __ATOMIC_RELEASE);
    return want;
}

// ---- interface classes & proxy table -----------------------------------------------------------
enum {
    CLS_NONE = 0,
    CLS_D3D9, CLS_D3D9EX,
    CLS_DEV, CLS_DEVEX,
    CLS_SWAP, CLS_SWAPEX,
    CLS_TEX, CLS_CUBE, CLS_VOLTEX,
    CLS_SURF, CLS_VOL,
    CLS_VB, CLS_IB,
    CLS_DECL, CLS_VS, CLS_PS,
    CLS_SB, CLS_QUERY,
    CLS_COUNT,
    // pseudo-classes resolved via GetType()
    CLS_RESOURCE = 100,
    CLS_BASETEXTURE = 101
};

typedef struct LockRec {
    uint32_t guest_buf;
    void *host_ptr;
    uint32_t size;
    uint32_t face;
    uint32_t level;
    int readonly;
    int from_d3dx;
    uint8_t is_stage;   // guest_buf is the Wrap's reusable dynamic-buffer staging buffer
} LockRec;

typedef struct Wrap {
    int in_use;
    uint32_t guest;
    void *host;
    int cls;
    uint32_t buf_len;
    uint32_t saved_hwnd;
    uint32_t usage;                     // D3DUSAGE_* of a vertex/index buffer
    uint8_t usage_known;                // usage came from Create*; skip the lazy GetDesc
    LockRec *locks;                     // overflow array for 2nd..Nth active lock
    uint32_t nlocks, caplocks;
    LockRec inline_lock;                // 1st active lock: no malloc for the common case
    uint8_t has_inline_lock;
    uint32_t stage_buf, stage_cap;      // reusable D3DUSAGE_DYNAMIC Lock() staging buffer
    uint8_t stage_in_use;
    uint32_t next_free;                 // freelist link (1-based slot index, 0 = end)
} Wrap;

static pthread_mutex_t g_wrap_mu = PTHREAD_MUTEX_INITIALIZER;
static Wrap *g_wraps;
static uint32_t g_wrap_cap;        // allocated length of g_wraps
static uint32_t g_wrap_n;          // slots ever handed out (high-water mark)
static uint32_t g_wrap_free_head;  // 1-based index of the first free slot, 0 = none
static uint32_t g_vtbl[CLS_COUNT];
static int g_vtbls_ready;

static void init_vtables(void);

static inline void **host_vtbl(void *host) { return *(void ***)host; }

static Wrap *wrap_from_guest(uint32_t g) {
    if (!g) return NULL;
    uint32_t idx = G32(COM_DATA(g));
    if (!idx || idx > g_wrap_n) return NULL;
    Wrap *w = &g_wraps[idx - 1];
    return (w->in_use && w->guest == g) ? w : NULL;
}

// Lock-free unwrap: the host pointer lives in the guest proxy itself (COM_DATA(g) + 4), so the hot
// path never touches g_wrap_mu. Allocated by wrap_host_ex() and cleared before the proxy is freed.
static inline void *unwrap_host_fast(uint32_t g) {
    if (!g) return NULL;
    void *h = NULL;
    memcpy(&h, MEM + COM_DATA(g) + 4, sizeof h);
    return h;
}

static void *unwrap_host(uint32_t g) { return unwrap_host_fast(g); }

// ---- host pointer -> 1-based wrap slot index (open addressing, power-of-two) --------------------
#define HT_TOMB 0xFFFFFFFFu
static uint32_t *g_ht;
static uint32_t g_ht_mask;   // capacity - 1 (0 while g_ht is NULL)
static uint32_t g_ht_live;   // live entries
static uint32_t g_ht_used;   // live entries + tombstones

static inline uint32_t ht_hash(const void *p, uint32_t mask) {
    uint64_t v = (uint64_t)(uintptr_t)p;
    v ^= v >> 33; v *= 0xff51afd7ed558ccdULL;
    v ^= v >> 33; v *= 0xc4ceb9fe1a85ec53ULL;
    v ^= v >> 33;
    return (uint32_t)v & mask;
}

static void ht_place(uint32_t slot) {   // g_wrap_mu held; caller ensured room
    uint32_t i = ht_hash(g_wraps[slot - 1].host, g_ht_mask);
    while (g_ht[i] && g_ht[i] != HT_TOMB) i = (i + 1) & g_ht_mask;
    g_ht[i] = slot;
}

static void ht_rebuild(uint32_t new_cap) {   // g_wrap_mu held
    uint32_t *old = g_ht;
    uint32_t old_cap = g_ht ? g_ht_mask + 1 : 0;
    uint32_t *nt = calloc(new_cap, sizeof *nt);
    if (!nt) abort();
    g_ht = nt;
    g_ht_mask = new_cap - 1;
    g_ht_live = 0;
    g_ht_used = 0;
    for (uint32_t i = 0; i < old_cap; i++) {
        uint32_t s = old[i];
        if (!s || s == HT_TOMB) continue;
        ht_place(s);
        g_ht_live++;
        g_ht_used++;
    }
    free(old);
}

static void ht_reserve(void) {   // g_wrap_mu held: keep load factor <= 0.5, compact tombstones
    if (!g_ht) { ht_rebuild(1024); return; }
    uint32_t cap = g_ht_mask + 1;
    if ((g_ht_live + 1) * 2 > cap) ht_rebuild(cap * 2);
    else if ((g_ht_used + 1) * 4 > cap * 3) ht_rebuild(cap);
}

static uint32_t ht_find(void *host) {   // g_wrap_mu held; 1-based slot or 0
    if (!g_ht || !host) return 0;
    uint32_t i = ht_hash(host, g_ht_mask);
    for (uint32_t n = 0; n <= g_ht_mask; n++) {
        uint32_t s = g_ht[i];
        if (!s) return 0;
        if (s != HT_TOMB && g_wraps[s - 1].in_use && g_wraps[s - 1].host == host) return s;
        i = (i + 1) & g_ht_mask;
    }
    return 0;
}

static void ht_remove(void *host) {   // g_wrap_mu held
    if (!g_ht || !host) return;
    uint32_t i = ht_hash(host, g_ht_mask);
    for (uint32_t n = 0; n <= g_ht_mask; n++) {
        uint32_t s = g_ht[i];
        if (!s) return;
        if (s != HT_TOMB && g_wraps[s - 1].host == host) {
            g_ht[i] = HT_TOMB;
            g_ht_live--;
            return;
        }
        i = (i + 1) & g_ht_mask;
    }
}

// ---- slot allocator (freelist, O(1)) ----------------------------------------------------------
static uint32_t wrap_alloc_slot(void) {   // g_wrap_mu held
    if (g_wrap_free_head) {
        uint32_t slot = g_wrap_free_head;
        g_wrap_free_head = g_wraps[slot - 1].next_free;
        memset(&g_wraps[slot - 1], 0, sizeof *g_wraps);
        return slot;
    }
    if (g_wrap_n == g_wrap_cap) {
        uint32_t ncap = g_wrap_cap ? g_wrap_cap * 2 : 256;
        Wrap *nw = realloc(g_wraps, (size_t)ncap * sizeof *nw);
        if (!nw) abort();
        memset(&nw[g_wrap_cap], 0, (size_t)(ncap - g_wrap_cap) * sizeof *nw);
        g_wraps = nw;
        g_wrap_cap = ncap;
    }
    return ++g_wrap_n;
}

// Everything a detached wrapper owned, freed outside g_wrap_mu (gheap has its own lock).
typedef struct WrapTrash {
    uint32_t stage_buf;    // reusable dynamic staging buffer
    LockRec inline_rec;
    int has_inline;
    LockRec *overflow;
    uint32_t noverflow;
} WrapTrash;

// Detach every resource of w (guest staging buffers, locks, stage buffer), drop it from the host
// index and push its slot on the freelist. The returned trash is freed by wrap_trash_free() once
// g_wrap_mu has been released.
static void wrap_detach_locked(Wrap *w, WrapTrash *t) {
    uint32_t slot = (uint32_t)(w - g_wraps) + 1;
    ht_remove(w->host);
    t->stage_buf = w->stage_buf;
    w->stage_buf = 0;
    w->stage_cap = 0;
    w->stage_in_use = 0;
    uint32_t detached_locks = (w->has_inline_lock ? 1u : 0u) + w->nlocks;
    if (detached_locks) __atomic_fetch_sub(&g_staged_locks_live, detached_locks, __ATOMIC_RELEASE);
    t->overflow = w->locks;
    t->noverflow = w->nlocks;
    w->locks = NULL;
    w->nlocks = w->caplocks = 0;
    if (w->has_inline_lock) {
        t->inline_rec = w->inline_lock;
        t->has_inline = 1;
    }
    memset(&w->inline_lock, 0, sizeof w->inline_lock);
    w->has_inline_lock = 0;
    w->in_use = 0;
    w->host = NULL;
    w->next_free = g_wrap_free_head;
    g_wrap_free_head = slot;
}

static void wrap_trash_free(WrapTrash *t) {
    if (t->has_inline && t->inline_rec.guest_buf && !t->inline_rec.is_stage)
        gfree(t->inline_rec.guest_buf);
    for (uint32_t i = 0; i < t->noverflow; i++)
        if (t->overflow[i].guest_buf && !t->overflow[i].is_stage) gfree(t->overflow[i].guest_buf);
    free(t->overflow);
    if (t->stage_buf) gfree(t->stage_buf);
    memset(t, 0, sizeof *t);
}

static int resolve_resource_cls(void *host) {
    // IDirect3DResource9::GetType is slot 10
    typedef uint32_t (*GetTypeFn)(void *);
    uint32_t rtype = ((GetTypeFn)host_vtbl(host)[10])(host);
    switch (rtype) {
    case 1: return CLS_SURF;
    case 2: return CLS_VOL;
    case 3: return CLS_TEX;
    case 4: return CLS_VOLTEX;
    case 5: return CLS_CUBE;
    case 6: return CLS_VB;
    case 7: return CLS_IB;
    default: return CLS_TEX;
    }
}

// wrap_host_ex() usage argument: the caller knows the real D3DUSAGE_* (CreateVertexBuffer /
// CreateIndexBuffer) or does not (every other proxy, where M_Buf_Lock reads GetDesc once).
#define WRAP_USAGE_UNKNOWN 0xFFFFFFFFu

static uint32_t wrap_host_ex(void *host, int cls, uint32_t buf_len, uint32_t usage) {
    if (!host) return 0;
    if (!g_vtbls_ready) init_vtables();
    if (cls == CLS_RESOURCE || cls == CLS_BASETEXTURE) cls = resolve_resource_cls(host);
    if (cls <= CLS_NONE || cls >= CLS_COUNT) return 0;

    uint32_t g = 0;
    WrapTrash trash;
    memset(&trash, 0, sizeof trash);
    pthread_mutex_lock(&g_wrap_mu);
    // O(1) host pointer lookup: reuse the existing wrapper if the class still matches
    uint32_t slot = ht_find(host);
    if (slot) {
        Wrap *w = &g_wraps[slot - 1];
        if (w->cls == cls) {
            g = w->guest;
            if (buf_len && !w->buf_len) w->buf_len = buf_len;
            if (usage != WRAP_USAGE_UNKNOWN) { w->usage = usage; w->usage_known = 1; }
            pthread_mutex_unlock(&g_wrap_mu);
            return g;
        }
        // Stale subresource wrapper at a reused host address (e.g. a GetSurfaceLevel proxy that was
        // never Released). Detach it -- freeing its locks and staging buffer -- and hand the caller a
        // brand-new guest proxy for the new class. The old guest proxy is intentionally left alone:
        // it may still be in guest hands, and it is not the object the caller asked for.
        wrap_detach_locked(w, &trash);
    }
    ht_reserve();
    slot = wrap_alloc_slot();
    g = com_new(g_vtbl[cls], 16);   // [vtable][refcount][slot][host ptr (8 bytes on arm64)]
    P32(COM_DATA(g), slot);
    memcpy(MEM + COM_DATA(g) + 4, &host, sizeof host);
    Wrap *w = &g_wraps[slot - 1];
    w->in_use = 1;
    w->guest = g;
    w->host = host;
    w->cls = cls;
    w->buf_len = buf_len;
    w->usage_known = usage != WRAP_USAGE_UNKNOWN;
    w->usage = w->usage_known ? usage : 0;
    ht_place(slot);
    g_ht_live++;
    g_ht_used++;
    pthread_mutex_unlock(&g_wrap_mu);
    wrap_trash_free(&trash);
    return g;
}

static uint32_t wrap_host(void *host, int cls) { return wrap_host_ex(host, cls, 0, WRAP_USAGE_UNKNOWN); }

// ---- GUID -> class mapping for QueryInterface / GetContainer -----------------------------------
typedef struct { uint8_t b[16]; int cls; } GuidMap;
static const GuidMap g_guids[] = {
    {{0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0xC0,0x00,0x00,0x00,0x00,0x00,0x00,0x46}, CLS_NONE},     // IUnknown (keep caller cls)
    {{0xCA,0xCB,0xBD,0x81,0xD4,0x64,0x6D,0x42,0xAE,0x8D,0xAD,0x01,0x47,0xF4,0x27,0x5C}, CLS_D3D9},     // IDirect3D9
    {{0x41,0x72,0x17,0x02,0xFC,0x69,0x0C,0x40,0x8F,0xF1,0x93,0xA4,0x4D,0xF6,0x86,0x1D}, CLS_D3D9EX},   // IDirect3D9Ex
    {{0x96,0x3B,0x22,0xD0,0x7A,0xBF,0xFD,0x43,0x92,0xBD,0xA4,0x3B,0x0D,0x82,0xB9,0xEB}, CLS_DEV},      // IDirect3DDevice9
    {{0xCE,0x10,0x8B,0xB1,0x49,0x26,0x5A,0x40,0x87,0x0F,0x95,0xF7,0x77,0xD4,0x31,0x3A}, CLS_DEVEX},    // IDirect3DDevice9Ex
    {{0xF2,0x50,0x49,0x79,0xFC,0xAD,0x8A,0x45,0x90,0x5E,0x10,0xA1,0x0B,0x0B,0x50,0x3B}, CLS_SWAP},     // IDirect3DSwapChain9
    {{0xAF,0x86,0x88,0x91,0x3D,0x1C,0x2E,0x4D,0xA0,0xAB,0x3E,0x4C,0x7D,0x8D,0x33,0x03}, CLS_SWAPEX},   // IDirect3DSwapChain9Ex
    {{0x27,0x12,0xC3,0x85,0xE5,0x3D,0x00,0x4F,0x9B,0x3A,0xF1,0x1A,0xC3,0x8C,0x18,0xB5}, CLS_TEX},      // IDirect3DTexture9
    {{0x81,0x2F,0xF3,0xFF,0x53,0xD9,0x3A,0x47,0x92,0x23,0x93,0xD6,0x52,0xAB,0xA9,0x3F}, CLS_CUBE},     // IDirect3DCubeTexture9
    {{0x6C,0x52,0x18,0x25,0x89,0xE7,0x11,0x41,0xA7,0xB9,0x47,0xEF,0x32,0x8D,0x13,0xE6}, CLS_VOLTEX},   // IDirect3DVolumeTexture9
    {{0x3A,0xAF,0xFB,0x0C,0xF6,0x9F,0x9A,0x42,0x99,0xB3,0xA2,0x79,0x6A,0xF8,0xB8,0x9B}, CLS_SURF},     // IDirect3DSurface9
    {{0xE6,0x16,0xF4,0x24,0x67,0x1F,0xA7,0x4A,0xB8,0x8E,0xD3,0x3F,0x6F,0x31,0x28,0xA1}, CLS_VOL},      // IDirect3DVolume9
    {{0xB5,0xB1,0x4B,0xB6,0x70,0xFD,0xF6,0x4D,0xBF,0x91,0x19,0xD0,0xA1,0x24,0x55,0xE3}, CLS_VB},       // IDirect3DVertexBuffer9
    {{0x5E,0x65,0x9D,0x7C,0xF7,0xD3,0x29,0x45,0xAC,0xEE,0x78,0x58,0x30,0xAC,0xDE,0x35}, CLS_IB},       // IDirect3DIndexBuffer9
    {{0x9C,0xC5,0x13,0xDD,0xFA,0x36,0x98,0x40,0xA8,0xFB,0xC7,0xED,0x39,0xDC,0x85,0x46}, CLS_DECL},     // IDirect3DVertexDeclaration9
    {{0x7E,0x55,0xC5,0xEF,0x65,0x62,0x13,0x46,0x8A,0x94,0x43,0x85,0x78,0x89,0xEB,0x36}, CLS_VS},       // IDirect3DVertexShader9
    {{0xDC,0xBD,0x3B,0x6D,0x02,0x5B,0x15,0x44,0x8B,0x52,0xCE,0x5E,0x8B,0xCC,0xB2,0x89}, CLS_PS},       // IDirect3DPixelShader9
    {{0xE5,0x4F,0x7C,0xB0,0x0D,0x31,0xA8,0x4B,0xA2,0x3C,0x4F,0x0F,0x20,0x6F,0x21,0x8B}, CLS_SB},       // IDirect3DStateBlock9
    {{0x60,0x14,0x77,0xD9,0x95,0xA6,0x26,0x4F,0xBB,0xD3,0x27,0xB8,0x40,0xB5,0x41,0xCC}, CLS_QUERY},    // IDirect3DQuery9
    {{0x5D,0xC0,0xEE,0x05,0x7D,0x8F,0x62,0x43,0xB9,0x99,0xD1,0xBA,0xF3,0x57,0xC7,0x04}, CLS_RESOURCE}, // IDirect3DResource9
    {{0x7E,0xA8,0x0C,0x58,0x3C,0x1D,0x54,0x4D,0x99,0x1D,0xB7,0xD3,0xE3,0xC2,0x98,0xCE}, CLS_BASETEXTURE}, // IDirect3DBaseTexture9
};

static int cls_from_guid(const uint8_t *g, int fallback_cls) {
    for (size_t i = 0; i < sizeof g_guids / sizeof *g_guids; i++) {
        if (!memcmp(g, g_guids[i].b, 16))
            return g_guids[i].cls == CLS_NONE ? fallback_cls : g_guids[i].cls;
    }
    return fallback_cls;
}

// ---- host 64-bit struct layouts that differ from 32-bit guest ----------------------------------
typedef struct {
    uint32_t BackBufferWidth;
    uint32_t BackBufferHeight;
    uint32_t BackBufferFormat;
    uint32_t BackBufferCount;
    uint32_t MultiSampleType;
    uint32_t MultiSampleQuality;
    uint32_t SwapEffect;
    void *hDeviceWindow;
    uint32_t Windowed;
    uint32_t EnableAutoDepthStencil;
    uint32_t AutoDepthStencilFormat;
    uint32_t Flags;
    uint32_t FullScreen_RefreshRateInHz;
    uint32_t PresentationInterval;
} HostPresentParams;
_Static_assert(sizeof(HostPresentParams) == 64, "HostPresentParams size");

typedef struct {
    int32_t Pitch;
    void *pBits;
} HostLockedRect;
_Static_assert(sizeof(HostLockedRect) == 16, "HostLockedRect size");

typedef struct {
    int32_t RowPitch;
    int32_t SlicePitch;
    void *pBits;
} HostLockedBox;
_Static_assert(sizeof(HostLockedBox) == 16, "HostLockedBox size");

typedef struct {
    uint32_t AdapterOrdinal;
    uint32_t DeviceType;
    void *hFocusWindow;
    uint32_t BehaviorFlags;
} HostCreationParams;
_Static_assert(sizeof(HostCreationParams) == 24, "HostCreationParams size");

static void pp_guest_to_host(uint32_t g, HostPresentParams *h, uint32_t *out_guest_hwnd) {
    memset(h, 0, sizeof *h);
    h->BackBufferWidth        = G32(g + 0);
    h->BackBufferHeight       = G32(g + 4);
    h->BackBufferFormat       = G32(g + 8);
    h->BackBufferCount        = G32(g + 12);
    h->MultiSampleType        = G32(g + 16);
    h->MultiSampleQuality     = G32(g + 20);
    h->SwapEffect             = G32(g + 24) ? G32(g + 24) : 1; // default D3DSWAPEFFECT_DISCARD for synthetic callers
    if (out_guest_hwnd) *out_guest_hwnd = G32(g + 28);
    h->hDeviceWindow          = fnv_host_view();
    h->Windowed               = 1; // mtld3d native refuses Windowed=FALSE
    h->EnableAutoDepthStencil = G32(g + 36);
    h->AutoDepthStencilFormat = G32(g + 40);
    h->Flags                  = G32(g + 44);
    h->FullScreen_RefreshRateInHz = 0;
    h->PresentationInterval   = G32(g + 52);
    int host_vsync = fnv_display_vsync();
    if (host_vsync == 0) h->PresentationInterval = 0x80000000u; /* D3DPRESENT_INTERVAL_IMMEDIATE */
    else if (host_vsync > 0 && h->PresentationInterval == 0x80000000u) h->PresentationInterval = 1u;
}

static void pp_host_to_guest(const HostPresentParams *h, uint32_t g, uint32_t saved_hwnd) {
    P32(g + 0,  h->BackBufferWidth);
    P32(g + 4,  h->BackBufferHeight);
    P32(g + 8,  h->BackBufferFormat);
    P32(g + 12, h->BackBufferCount);
    P32(g + 16, h->MultiSampleType);
    P32(g + 20, h->MultiSampleQuality);
    P32(g + 24, h->SwapEffect);
    if (saved_hwnd) P32(g + 28, saved_hwnd);
    P32(g + 36, h->EnableAutoDepthStencil);
    P32(g + 40, h->AutoDepthStencilFormat);
    P32(g + 44, h->Flags);
    P32(g + 52, h->PresentationInterval);
}

// ---- Lock staging helpers ----------------------------------------------------------------------
// The 1st active lock lives inline in the Wrap; further (nested / concurrent) locks spill into a
// heap overflow array. None of this allocates for the common single-lock case.
static LockRec *wrap_lock_at(Wrap *w, uint32_t i) {
    return w->has_inline_lock ? (i == 0 ? &w->inline_lock : &w->locks[i - 1]) : &w->locks[i];
}

static void wrap_push_lock(Wrap *w, LockRec rec) {
    __atomic_fetch_add(&g_staged_locks_live, 1u, __ATOMIC_RELAXED);
    if (!w->has_inline_lock) {
        w->inline_lock = rec;
        w->has_inline_lock = 1;
        return;
    }
    if (w->nlocks == w->caplocks) {
        uint32_t nc = w->caplocks ? w->caplocks * 2 : 4;
        LockRec *nl = realloc(w->locks, (size_t)nc * sizeof *nl);
        if (!nl) abort();
        w->locks = nl;
        w->caplocks = nc;
    }
    w->locks[w->nlocks++] = rec;
}

static uint32_t wrap_lock_count(const Wrap *w) { return w->has_inline_lock ? 1u + w->nlocks : 0u; }

static int wrap_pop_lock(Wrap *w, uint32_t face, uint32_t level, LockRec *out) {
    uint32_t total = wrap_lock_count(w);
    for (uint32_t p = total; p > 0; p--) {          // newest matching lock first
        LockRec *rec = wrap_lock_at(w, p - 1);
        if (rec->face != face || rec->level != level) continue;
        *out = *rec;
        // Shift the newer records down into the hole. Because wrap_lock_at() maps index 0 to
        // inline_lock, this also promotes locks[0] into the inline slot when index 0 is popped.
        for (uint32_t j = p - 1; j + 1 < total; j++) *wrap_lock_at(w, j) = *wrap_lock_at(w, j + 1);
        if (total >= 2) {
            w->nlocks = total - 2;                  // last overflow slot is now stale
        } else {
            memset(&w->inline_lock, 0, sizeof w->inline_lock);
            w->has_inline_lock = 0;
        }
        __atomic_fetch_sub(&g_staged_locks_live, 1u, __ATOMIC_RELEASE);
        return 1;
    }
    return 0;
}

// ---- IUnknown manual handlers ------------------------------------------------------------------
static void M_QueryInterface(CPU *c) {
    uint32_t g = COM_THIS(c), riid_g = ARG(c, 1), out_g = ARG(c, 2);
    pthread_mutex_lock(&g_wrap_mu);
    Wrap *w = wrap_from_guest(g);
    void *host = w ? w->host : NULL;
    int cur_cls = w ? w->cls : CLS_NONE;
    pthread_mutex_unlock(&g_wrap_mu);
    if (!host || !riid_g || !out_g) {
        if (out_g) P32(out_g, 0);
        RET(c, E_NOINTERFACE, 3);
        return;
    }
    typedef int32_t (*QIFn)(void *, const void *, void **);
    void *out_host = NULL;
    int32_t hr = ((QIFn)host_vtbl(host)[0])(host, MEM + riid_g, &out_host);
    if (hr >= 0 && out_host) {
        int cls = cls_from_guid(MEM + riid_g, cur_cls);
        P32(out_g, wrap_host(out_host, cls));
    } else {
        P32(out_g, 0);
    }
    RET(c, (uint32_t)hr, 3);
}

static void M_AddRef(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    if (!host) { RET(c, 0, 1); return; }
    typedef uint32_t (*AddRefFn)(void *);
    RET(c, ((AddRefFn)host_vtbl(host)[1])(host), 1);
}

static void M_Release(CPU *c) {
    uint32_t g = COM_THIS(c);
    void *host = unwrap_host(g);
    if (!host) { RET(c, 0, 1); return; }
    typedef uint32_t (*ReleaseFn)(void *);
    uint32_t r = ((ReleaseFn)host_vtbl(host)[2])(host);
    if (r == 0) {
        WrapTrash trash;
        memset(&trash, 0, sizeof trash);
        pthread_mutex_lock(&g_wrap_mu);
        Wrap *w = wrap_from_guest(g);
        if (w) {
            // Clear the inline host pointer first so no concurrent unwrap can reach the dead object.
            P32(COM_DATA(g), 0);
            memset(MEM + COM_DATA(g) + 4, 0, sizeof(void *));
            wrap_detach_locked(w, &trash);
        }
        pthread_mutex_unlock(&g_wrap_mu);
        wrap_trash_free(&trash);
        gfree(g);
    }
    RET(c, r, 1);
}

// ---- IDirect3D9 / Ex manual handlers -----------------------------------------------------------
static void M_D3D_GetAdapterIdentifier(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), flags = ARG(c, 2), out_g = ARG(c, 3);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 4); return; }
    uint8_t buf[1104] __attribute__((aligned(8)));
    memset(buf, 0, sizeof buf);
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, void *);
    int32_t hr = ((Fn)host_vtbl(host)[5])(host, adapter, flags, buf);
    if (hr >= 0) {
        // Keep Description aligned with sD3DDevice written by the macOS launcher
        // (FNVDisplay.c). Bethesda's startup check compares Description against
        // sD3DDevice and, on mismatch, tears down the BSWin32TaskletManager
        // worker thread pool and tries to ShellExecute FalloutLauncher.exe.
        const char *desc = fnv_display_adapter_description();
        if (desc && desc[0]) {
            memset(buf + 512, 0, 512);
            snprintf((char *)(buf + 512), 512, "%s", desc);
        }
        memcpy(MEM + out_g, buf, 1100);
    }
    RET(c, (uint32_t)hr, 4);
}

// ---- display mode enumeration (Render Scale) ----------------------------------------------------
// libmtld3d only reports native CoreGraphics panel modes. When the launcher configures a scaled
// render resolution (Render Scale < 100%, e.g. 1714x1072 for MetalFX Spatial), Bethesda's startup
// check compares the INI iSize against this enumeration and aborts with "Your display doesn't
// support the selected resolution". Mirror the legacy renderer (d3d9.c): synthesize the configured
// render resolution as mode 0 and report it in GetAdapterDisplayMode.
static uint32_t display_mode_refresh(void) {
    int hz = fnv_display_refresh();
    return hz > 0 ? (uint32_t)hz : 60u;
}

static void M_D3D_GetAdapterModeCount(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), format = ARG(c, 2);
    if (!host) { RET(c, 0, 3); return; }
    typedef uint32_t (*Fn)(void *, uint32_t, uint32_t);
    uint32_t count = ((Fn)host_vtbl(host)[6])(host, adapter, format);
    if (adapter == 0 && count > 0 && fnv_display_width() && fnv_display_height()) count++;
    RET(c, count, 3);
}

static void M_D3D_EnumAdapterModes(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), format = ARG(c, 2), mode = ARG(c, 3), out_g = ARG(c, 4);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 5); return; }
    typedef uint32_t (*CountFn)(void *, uint32_t, uint32_t);
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t, void *);
    if (adapter == 0 && fnv_display_width() && fnv_display_height() &&
        ((CountFn)host_vtbl(host)[6])(host, adapter, format) > 0) {
        if (mode == 0) {
            P32(out_g + 0, fnv_display_width());
            P32(out_g + 4, fnv_display_height());
            P32(out_g + 8, display_mode_refresh());
            P32(out_g + 12, format ? format : 22u); // D3DFMT_X8R8G8B8
            RET(c, D3D_OK, 5);
            return;
        }
        int32_t hr = ((Fn)host_vtbl(host)[7])(host, adapter, format, mode - 1, MEM + out_g);
        RET(c, (uint32_t)hr, 5);
        return;
    }
    int32_t hr = ((Fn)host_vtbl(host)[7])(host, adapter, format, mode, MEM + out_g);
    RET(c, (uint32_t)hr, 5);
}

static void M_D3D_GetAdapterDisplayMode(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), out_g = ARG(c, 2);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 3); return; }
    typedef int32_t (*Fn)(void *, uint32_t, void *);
    int32_t hr = ((Fn)host_vtbl(host)[8])(host, adapter, MEM + out_g);
    if (hr >= 0 && adapter == 0 && fnv_display_width() && fnv_display_height()) {
        P32(out_g + 0, fnv_display_width());
        P32(out_g + 4, fnv_display_height());
        P32(out_g + 8, display_mode_refresh());
        if (!G32(out_g + 12)) P32(out_g + 12, 22u);
    }
    RET(c, (uint32_t)hr, 3);
}

static void M_D3D_GetAdapterModeCountEx(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), filter_g = ARG(c, 2);
    if (!host || !filter_g) { RET(c, 0, 3); return; }
    typedef uint32_t (*Fn)(void *, uint32_t, const void *);
    uint32_t count = ((Fn)host_vtbl(host)[17])(host, adapter, MEM + filter_g);
    if (adapter == 0 && count > 0 && fnv_display_width() && fnv_display_height()) count++;
    RET(c, count, 3);
}

static void M_D3D_EnumAdapterModesEx(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), filter_g = ARG(c, 2), mode = ARG(c, 3), out_g = ARG(c, 4);
    if (!host || !filter_g || !out_g) { RET(c, D3DERR_INVALIDCALL, 5); return; }
    typedef uint32_t (*CountFn)(void *, uint32_t, const void *);
    typedef int32_t (*Fn)(void *, uint32_t, const void *, uint32_t, void *);
    if (adapter == 0 && fnv_display_width() && fnv_display_height() &&
        ((CountFn)host_vtbl(host)[17])(host, adapter, MEM + filter_g) > 0) {
        if (mode == 0) {
            if (G32(out_g) != 24u) { RET(c, D3DERR_INVALIDCALL, 5); return; }
            uint32_t fmt = G32(filter_g + 4); // D3DDISPLAYMODEFILTER{Size, Format, ScanLineOrdering}
            P32(out_g + 0, 24u);               // D3DDISPLAYMODEEX.Size
            P32(out_g + 4, fnv_display_width());
            P32(out_g + 8, fnv_display_height());
            P32(out_g + 12, display_mode_refresh());
            P32(out_g + 16, fmt ? fmt : 22u); // D3DFMT_X8R8G8B8
            P32(out_g + 20, 1u);              // D3DSCANLINEORDERING_PROGRESSIVE
            RET(c, D3D_OK, 5);
            return;
        }
        int32_t hr = ((Fn)host_vtbl(host)[18])(host, adapter, MEM + filter_g, mode - 1, MEM + out_g);
        RET(c, (uint32_t)hr, 5);
        return;
    }
    int32_t hr = ((Fn)host_vtbl(host)[18])(host, adapter, MEM + filter_g, mode, MEM + out_g);
    RET(c, (uint32_t)hr, 5);
}

static void M_D3D_GetAdapterDisplayModeEx(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), out_g = ARG(c, 2), rot_g = ARG(c, 3);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 4); return; }
    typedef int32_t (*Fn)(void *, uint32_t, void *, void *);
    int32_t hr = ((Fn)host_vtbl(host)[19])(host, adapter, MEM + out_g, rot_g ? MEM + rot_g : NULL);
    if (hr >= 0 && adapter == 0 && fnv_display_width() && fnv_display_height()) {
        P32(out_g + 4, fnv_display_width());
        P32(out_g + 8, fnv_display_height());
        P32(out_g + 12, display_mode_refresh());
    }
    RET(c, (uint32_t)hr, 4);
}

static void M_D3D_CreateDevice_common(CPU *c, int is_ex) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t adapter = ARG(c, 1), devtype = ARG(c, 2), hwnd_g = ARG(c, 3), flags = ARG(c, 4), pp_g = ARG(c, 5);
    uint32_t mode_g = is_ex ? ARG(c, 6) : 0;
    uint32_t out_g  = is_ex ? ARG(c, 7) : ARG(c, 6);
    int nargs = is_ex ? 8 : 7;
    if (!host || !pp_g || !out_g) { RET(c, D3DERR_INVALIDCALL, nargs); return; }

    HostPresentParams hpp;
    uint32_t saved_hwnd = 0;
    pp_guest_to_host(pp_g, &hpp, &saved_hwnd);
    if (!hpp.BackBufferWidth) hpp.BackBufferWidth = fnv_display_width() ? fnv_display_width() : 960;
    if (!hpp.BackBufferHeight) hpp.BackBufferHeight = fnv_display_height() ? fnv_display_height() : 540;
    void *view = fnv_host_view();
    hpp.hDeviceWindow = view;

    void *out_dev = NULL;
    int32_t hr;
    if (is_ex) {
        typedef int32_t (*Fn)(void *, uint32_t, uint32_t, void *, uint32_t, HostPresentParams *, void *, void **);
        hr = ((Fn)host_vtbl(host)[20])(host, adapter, devtype, view, flags, &hpp, mode_g ? MEM + mode_g : NULL, &out_dev);
    } else {
        typedef int32_t (*Fn)(void *, uint32_t, uint32_t, void *, uint32_t, HostPresentParams *, void **);
        hr = ((Fn)host_vtbl(host)[16])(host, adapter, devtype, view, flags, &hpp, &out_dev);
    }
    if (hr >= 0 && out_dev) {
        pp_host_to_guest(&hpp, pp_g, saved_hwnd);
        fnv_display_client(hpp.BackBufferWidth, hpp.BackBufferHeight);
        uint32_t gdev = wrap_host(out_dev, is_ex ? CLS_DEVEX : CLS_DEV);
        pthread_mutex_lock(&g_wrap_mu);
        Wrap *w = wrap_from_guest(gdev);
        if (w) w->saved_hwnd = saved_hwnd ? saved_hwnd : hwnd_g;
        pthread_mutex_unlock(&g_wrap_mu);
        P32(out_g, gdev);
        fprintf(stderr, "[mtld3d-bridge] CreateDevice%s %ux%u -> %#x (host=%p)\n",
                is_ex ? "Ex" : "", hpp.BackBufferWidth, hpp.BackBufferHeight, gdev, out_dev);
    } else {
        fprintf(stderr, "[mtld3d-bridge] CreateDevice%s failed hr=%#x\n", is_ex ? "Ex" : "", (uint32_t)hr);
        P32(out_g, 0);
    }
    RET(c, (uint32_t)hr, nargs);
}

static void M_D3D_CreateDevice(CPU *c)   { M_D3D_CreateDevice_common(c, 0); }
static void M_D3D_CreateDeviceEx(CPU *c) { M_D3D_CreateDevice_common(c, 1); }

// ---- IDirect3DDevice9 / Ex manual handlers -----------------------------------------------------
static void M_Dev_GetDisplayMode(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t swap = ARG(c, 1), out_g = ARG(c, 2);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 3); return; }
    typedef int32_t (*Fn)(void *, uint32_t, void *);
    int32_t hr = ((Fn)host_vtbl(host)[8])(host, swap, MEM + out_g);
    if (hr >= 0 && swap == 0 && fnv_display_width() && fnv_display_height()) {
        P32(out_g + 0, fnv_display_width());
        P32(out_g + 4, fnv_display_height());
        P32(out_g + 8, display_mode_refresh());
    }
    RET(c, (uint32_t)hr, 3);
}

static void M_Dev_GetCreationParameters(CPU *c) {
    uint32_t g = COM_THIS(c), out_g = ARG(c, 1);
    pthread_mutex_lock(&g_wrap_mu);
    Wrap *w = wrap_from_guest(g);
    void *host = w ? w->host : NULL;
    uint32_t saved_hwnd = w ? w->saved_hwnd : 0;
    pthread_mutex_unlock(&g_wrap_mu);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 2); return; }
    HostCreationParams hcp;
    memset(&hcp, 0, sizeof hcp);
    typedef int32_t (*Fn)(void *, HostCreationParams *);
    int32_t hr = ((Fn)host_vtbl(host)[9])(host, &hcp);
    if (hr >= 0) {
        P32(out_g + 0, hcp.AdapterOrdinal);
        P32(out_g + 4, hcp.DeviceType);
        P32(out_g + 8, saved_hwnd);
        P32(out_g + 12, hcp.BehaviorFlags);
    }
    RET(c, (uint32_t)hr, 2);
}

static void M_Dev_CreateAdditionalSwapChain(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t pp_g = ARG(c, 1), out_g = ARG(c, 2);
    if (!host || !pp_g || !out_g) { RET(c, D3DERR_INVALIDCALL, 3); return; }
    HostPresentParams hpp; uint32_t saved_hwnd = 0;
    pp_guest_to_host(pp_g, &hpp, &saved_hwnd);
    void *out_sc = NULL;
    typedef int32_t (*Fn)(void *, HostPresentParams *, void **);
    int32_t hr = ((Fn)host_vtbl(host)[13])(host, &hpp, &out_sc);
    if (hr >= 0 && out_sc) {
        pp_host_to_guest(&hpp, pp_g, saved_hwnd);
        P32(out_g, wrap_host(out_sc, CLS_SWAP));
    } else {
        P32(out_g, 0);
    }
    RET(c, (uint32_t)hr, 3);
}

static void M_Dev_Reset_common(CPU *c, int is_ex) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t pp_g = ARG(c, 1), mode_g = is_ex ? ARG(c, 2) : 0;
    int nargs = is_ex ? 3 : 2;
    if (!host || !pp_g) { RET(c, D3DERR_INVALIDCALL, nargs); return; }
    HostPresentParams hpp; uint32_t saved_hwnd = 0;
    pp_guest_to_host(pp_g, &hpp, &saved_hwnd);
    int32_t hr;
    if (is_ex) {
        typedef int32_t (*Fn)(void *, HostPresentParams *, void *);
        hr = ((Fn)host_vtbl(host)[132])(host, &hpp, mode_g ? MEM + mode_g : NULL);
    } else {
        typedef int32_t (*Fn)(void *, HostPresentParams *);
        hr = ((Fn)host_vtbl(host)[16])(host, &hpp);
    }
    if (hr >= 0) {
        pp_host_to_guest(&hpp, pp_g, saved_hwnd);
        fnv_display_client(hpp.BackBufferWidth, hpp.BackBufferHeight);
    }
    RET(c, (uint32_t)hr, nargs);
}

static void M_Dev_Reset(CPU *c)   { M_Dev_Reset_common(c, 0); }
static void M_Dev_ResetEx(CPU *c) { M_Dev_Reset_common(c, 1); }

static void after_present_hooks(void) {
    g_present_frames++;
    if (g_present_frames == 1 || g_present_frames == 60 || (g_present_frames % 300) == 0) {
        fprintf(stderr, "[mtld3d-bridge] frame=%llu\n", (unsigned long long)g_present_frames);
    }
#ifdef FNV_GAME_SKYRIM
    // The legacy d3d9.c backend drives its Skyrim Havok Fix from present_guest(); mtld3d presents
    // through its own Present/PresentEx/SwapChain::Present paths, so it has to tick here instead.
    // Weak so standalone bridge tests can link without d3d9.c.
    if (skyrim_havok_tick) skyrim_havok_tick();
#endif
    if (input_script_tick) input_script_tick(g_present_frames);
    if (fnv_wait_active) fnv_wait_active();
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION)
    if (rt_fallout_tickfix_present) rt_fallout_tickfix_present();
#endif
}

static void M_Dev_Present(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    if (!host) { RET(c, D3DERR_INVALIDCALL, 5); return; }
    uint32_t sr = ARG(c, 1), dr = ARG(c, 2);
    if (__atomic_load_n(&g_scene_camera_capture_needed, __ATOMIC_ACQUIRE))
        macbeth_scene_camera_capture_present();
    if (__atomic_load_n(&g_scene_sun_capture_needed, __ATOMIC_ACQUIRE))
        macbeth_scene_sun_capture_present();
    typedef int32_t (*Fn)(void *, const void *, const void *, void *, const void *);
    int32_t hr = ((Fn)host_vtbl(host)[17])(host, sr ? MEM + sr : NULL, dr ? MEM + dr : NULL, NULL, NULL);
    after_present_hooks();
    RET(c, (uint32_t)hr, 5);
}

static void M_Dev_PresentEx(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    if (!host) { RET(c, D3DERR_INVALIDCALL, 6); return; }
    uint32_t sr = ARG(c, 1), dr = ARG(c, 2), flags = ARG(c, 5);
    if (__atomic_load_n(&g_scene_camera_capture_needed, __ATOMIC_ACQUIRE))
        macbeth_scene_camera_capture_present();
    if (__atomic_load_n(&g_scene_sun_capture_needed, __ATOMIC_ACQUIRE))
        macbeth_scene_sun_capture_present();
    typedef int32_t (*Fn)(void *, const void *, const void *, void *, const void *, uint32_t);
    int32_t hr = ((Fn)host_vtbl(host)[121])(host, sr ? MEM + sr : NULL, dr ? MEM + dr : NULL, NULL, NULL, flags);
    after_present_hooks();
    RET(c, (uint32_t)hr, 6);
}

static void M_Swap_Present(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    if (!host) { RET(c, D3DERR_INVALIDCALL, 6); return; }
    uint32_t sr = ARG(c, 1), dr = ARG(c, 2), flags = ARG(c, 5);
    if (__atomic_load_n(&g_scene_camera_capture_needed, __ATOMIC_ACQUIRE))
        macbeth_scene_camera_capture_present();
    if (__atomic_load_n(&g_scene_sun_capture_needed, __ATOMIC_ACQUIRE))
        macbeth_scene_sun_capture_present();
    typedef int32_t (*Fn)(void *, const void *, const void *, void *, const void *, uint32_t);
    int32_t hr = ((Fn)host_vtbl(host)[3])(host, sr ? MEM + sr : NULL, dr ? MEM + dr : NULL, NULL, NULL, flags);
    after_present_hooks();
    RET(c, (uint32_t)hr, 6);
}

static void M_Swap_GetPresentParameters(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t pp_g = ARG(c, 1);
    if (!host || !pp_g) { RET(c, D3DERR_INVALIDCALL, 2); return; }
    HostPresentParams hpp;
    memset(&hpp, 0, sizeof hpp);
    typedef int32_t (*Fn)(void *, HostPresentParams *);
    int32_t hr = ((Fn)host_vtbl(host)[9])(host, &hpp);
    if (hr >= 0) pp_host_to_guest(&hpp, pp_g, 0);
    RET(c, (uint32_t)hr, 2);
}

static void M_Dev_Clear(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    if (!host) { RET(c, D3DERR_INVALIDCALL, 7); return; }
    uint32_t count = ARG(c, 1), rects = ARG(c, 2), flags = ARG(c, 3), color = ARG(c, 4), zb = ARG(c, 5), stencil = ARG(c, 6);
    if (__atomic_load_n(&g_scene_camera_capture_needed, __ATOMIC_ACQUIRE))
        macbeth_scene_camera_note_clear(flags);
    float z = 0.0f; memcpy(&z, &zb, 4);
    typedef int32_t (*Fn)(void *, uint32_t, const void *, uint32_t, uint32_t, float, uint32_t);
    int32_t hr = ((Fn)host_vtbl(host)[43])(host, count, rects ? MEM + rects : NULL, flags, color, z, stencil);
    RET(c, (uint32_t)hr, 7);
}

static void M_Dev_SetNPatchMode(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    if (!host) { RET(c, D3DERR_INVALIDCALL, 2); return; }
    uint32_t fb = ARG(c, 1); float f = 0.0f; memcpy(&f, &fb, 4);
    typedef int32_t (*Fn)(void *, float);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[79])(host, f), 2);
}

static void M_Dev_GetNPatchMode(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    float f = 0.0f;
    if (host) {
        typedef float (*Fn)(void *);
        f = ((Fn)host_vtbl(host)[80])(host);
    }
    uint32_t bits = 0; memcpy(&bits, &f, 4);
    RET(c, bits, 1);
}

static void M_Dev_CreateVertexBuffer(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t len = ARG(c, 1), usage = ARG(c, 2), fvf = ARG(c, 3), pool = ARG(c, 4), out_g = ARG(c, 5);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 7); return; }
    void *out_vb = NULL;
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, void **, void **);
    int32_t hr = ((Fn)host_vtbl(host)[26])(host, len, usage, fvf, pool, &out_vb, NULL);
    P32(out_g, (hr >= 0 && out_vb) ? wrap_host_ex(out_vb, CLS_VB, len, usage) : 0);
    RET(c, (uint32_t)hr, 7);
}

static void M_Dev_CreateIndexBuffer(CPU *c) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t len = ARG(c, 1), usage = ARG(c, 2), fmt = ARG(c, 3), pool = ARG(c, 4), out_g = ARG(c, 5);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 7); return; }
    void *out_ib = NULL;
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, void **, void **);
    int32_t hr = ((Fn)host_vtbl(host)[27])(host, len, usage, fmt, pool, &out_ib, NULL);
    P32(out_g, (hr >= 0 && out_ib) ? wrap_host_ex(out_ib, CLS_IB, len, usage) : 0);
    RET(c, (uint32_t)hr, 7);
}

// ---- Buffer Lock / Unlock (VB & IB) ------------------------------------------------------------
// Buffer descriptor ([0] Format/[1] Type/[2] Usage/[3] Pool/[4] Size, then [5] FVF / [6] Format
// for VB / IB). The enums are 32-bit in the 64-bit host layout too, so `desc` is packed exactly like
// D3DVERTEXBUFFER_DESC. Queried lazily, and only when the wrapper has no usage yet.
#define D3D_DESC_WORDS 8
static void buf_desc_words(void *host, uint32_t desc[D3D_DESC_WORDS]) {
    memset(desc, 0, D3D_DESC_WORDS * 4);
    typedef int32_t (*DescFn)(void *, void *);
    ((DescFn)host_vtbl(host)[13])(host, desc);
}

static void M_Buf_Lock(CPU *c) {
    uint32_t g = COM_THIS(c), off = ARG(c, 1), size = ARG(c, 2), out_g = ARG(c, 3), flags = ARG(c, 4);
    void *host = unwrap_host_fast(g);
    if (!host || !out_g) { RET(c, D3DERR_INVALIDCALL, 5); return; }

    typedef int32_t (*LockFn)(void *, uint32_t, uint32_t, void **, uint32_t);
    void *host_ptr = NULL;
    int32_t hr;
    if (g_zero_copy_enabled) {
        hr = ((LockFn)host_vtbl(host)[11])(host, off, size, &host_ptr, flags);
        if (hr < 0 || !host_ptr) { P32(out_g, 0); RET(c, (uint32_t)hr, 5); return; }
        uint32_t zc_gbuf = 0;
        if (host_ptr_to_guest(host_ptr, &zc_gbuf)) {
            P32(out_g, zc_gbuf);
            RET(c, (uint32_t)hr, 5);
            return;
        }
    }

    // buf_len/usage normally come straight from the wrapper (CreateVertexBuffer/CreateIndexBuffer).
    uint32_t buf_len = 0, usage = 0;
    int usage_known = 0;
    pthread_mutex_lock(&g_wrap_mu);
    Wrap *w = wrap_from_guest(g);
    if (w) {
        buf_len = w->buf_len;
        usage = w->usage;
        usage_known = w->usage_known;
    }
    pthread_mutex_unlock(&g_wrap_mu);
    if (!buf_len || !usage_known) {
        // Only for a buffer whose wrapper was not created by CreateVertexBuffer/CreateIndexBuffer
        // (QueryInterface, a d3dx helper): ask GetDesc once, then remember it in the wrapper.
        uint32_t desc[D3D_DESC_WORDS];
        buf_desc_words(host, desc);
        if (!buf_len) buf_len = desc[4];
        usage = desc[2];
    }

    if (!g_zero_copy_enabled) {
        hr = ((LockFn)host_vtbl(host)[11])(host, off, size, &host_ptr, flags);
        if (hr < 0 || !host_ptr) { P32(out_g, 0); RET(c, (uint32_t)hr, 5); return; }
    }

    uint32_t eff = size ? size : (buf_len > off ? buf_len - off : 0);
    uint32_t need = eff ? eff : 4;
    int want_stage = (usage & D3DUSAGE_DYNAMIC) != 0;
    int standalone = 0;   // staging buffer not owned by the Wrap (another lock holds the cached one)
    uint32_t gbuf;

    if (want_stage) {
        // Reuse the wrapper's guest staging buffer: no gmalloc/gfree for a steady-state dynamic
        // buffer. gheap has its own lock, so never hold g_wrap_mu across the allocator calls.
        uint32_t reuse = 0, old_buf = 0;
        pthread_mutex_lock(&g_wrap_mu);
        w = wrap_from_guest(g);
        if (w && !w->stage_in_use && w->stage_buf && w->stage_cap >= need) {
            w->stage_in_use = 1;
            reuse = w->stage_buf;
        }
        pthread_mutex_unlock(&g_wrap_mu);
        if (reuse) {
            gbuf = reuse;
        } else {
            gbuf = gmalloc_uninit(need);
            if (!gbuf) { P32(out_g, 0); RET(c, D3DERR_INVALIDCALL, 5); return; }
            int installed = 0;
            pthread_mutex_lock(&g_wrap_mu);
            w = wrap_from_guest(g);
            if (w && !w->stage_in_use) {
                old_buf = w->stage_buf;   // larger lock: swap in the grown buffer
                w->stage_buf = gbuf;
                w->stage_cap = need;
                w->stage_in_use = 1;
                installed = 1;
            }
            pthread_mutex_unlock(&g_wrap_mu);
            // The old buffer is only unreferenced when we could install over it.
            if (old_buf) gfree(old_buf);
            if (!w) {
                // The proxy was released while we were locking: nothing can own this buffer.
                gfree(gbuf);
                P32(out_g, 0);
                RET(c, D3DERR_INVALIDCALL, 5);
                return;
            }
            // A concurrent lock already owns the cached buffer: use this one for this lock only.
            standalone = !installed;
        }
    } else {
        gbuf = gmalloc_uninit(need);
        if (!gbuf) { P32(out_g, 0); RET(c, D3DERR_INVALIDCALL, 5); return; }
    }

    // Skip the host->guest readback only where the guest cannot observe the old contents: a full
    // DISCARD, or a write-only NOOVERWRITE append of a non-empty region.
    int skip_copy = (flags & D3DLOCK_DISCARD) != 0 ||
                    ((flags & D3DLOCK_NOOVERWRITE) && size > 0 && (usage & D3DUSAGE_WRITEONLY));
    if (eff && !skip_copy) memcpy(MEM + gbuf, host_ptr, eff);

    LockRec rec;
    memset(&rec, 0, sizeof rec);
    rec.guest_buf = gbuf;
    rec.host_ptr = host_ptr;
    rec.size = eff;
    rec.readonly = (flags & D3DLOCK_READONLY) != 0;
    rec.is_stage = (uint8_t)(want_stage && !standalone);
    int stored = 0;
    pthread_mutex_lock(&g_wrap_mu);
    w = wrap_from_guest(g);
    if (w) {
        if (!w->buf_len) w->buf_len = buf_len;
        w->usage = usage;
        w->usage_known = 1;
        wrap_push_lock(w, rec);
        stored = 1;
    }
    pthread_mutex_unlock(&g_wrap_mu);
    if (!stored) {
        // Released under us: this Lock can never be Unlocked by the guest, so free its staging
        // buffer unless the wrapper machinery still owns it.
        if (rec.guest_buf && !rec.is_stage) gfree(rec.guest_buf);
        P32(out_g, 0);
        RET(c, D3DERR_INVALIDCALL, 5);
        return;
    }
    P32(out_g, gbuf);
    RET(c, (uint32_t)hr, 5);
}

static void M_Buf_Unlock(CPU *c) {
    uint32_t g = COM_THIS(c);
    void *host = unwrap_host_fast(g);
    if (!host) { RET(c, D3DERR_INVALIDCALL, 1); return; }
    typedef int32_t (*UnlockFn)(void *);
    if (__atomic_load_n(&g_staged_locks_live, __ATOMIC_ACQUIRE) == 0) {
        RET(c, (uint32_t)((UnlockFn)host_vtbl(host)[12])(host), 1);
        return;
    }
    LockRec rec;
    int found = 0;
    memset(&rec, 0, sizeof rec);
    pthread_mutex_lock(&g_wrap_mu);
    Wrap *w = wrap_from_guest(g);
    if (w) {
        host = w->host;
        found = wrap_pop_lock(w, 0, 0, &rec);
    }
    pthread_mutex_unlock(&g_wrap_mu);
    if (found) {
        if (!rec.readonly && rec.size && rec.host_ptr) memcpy(rec.host_ptr, MEM + rec.guest_buf, rec.size);
        if (rec.is_stage) {
            // Release the reusable staging buffer only after the writeback copy finishes so a
            // concurrent Lock() cannot overwrite it mid-memcpy.
            pthread_mutex_lock(&g_wrap_mu);
            w = wrap_from_guest(g);
            if (w && w->stage_buf == rec.guest_buf) w->stage_in_use = 0;
            pthread_mutex_unlock(&g_wrap_mu);
        } else if (rec.guest_buf) {
            gfree(rec.guest_buf);
        }
    }
    RET(c, (uint32_t)((UnlockFn)host_vtbl(host)[12])(host), 1);
}

// ---- Surface / Texture / CubeTexture LockRect & UnlockRect -------------------------------------
static uint32_t calc_rect_bytes(uint32_t fmt, uint32_t full_h, uint32_t rect_g, int32_t pitch) {
    uint32_t rh = full_h;
    if (rect_g) {
        uint32_t top = G32(rect_g + 4), bot = G32(rect_g + 12);
        if (bot > top) rh = bot - top;
    }
    uint32_t rows = d3d_fmt_block(fmt) ? (rh + 3u) / 4u : rh;
    if (!rows) rows = 1;
    uint32_t p = pitch > 0 ? (uint32_t)pitch : 0;
    return p * rows;
}

static int32_t do_lock_rect(uint32_t g, int kind, uint32_t face, uint32_t level,
                            uint32_t lr_g, uint32_t rect_g, uint32_t flags,
                            int from_d3dx, uint32_t *out_pitch, uint32_t *out_size, uint32_t *out_gbuf) {
    void *host = unwrap_host(g);
    if (!host) return (int32_t)D3DERR_INVALIDCALL;

    HostLockedRect hlr = {0, NULL};
    int32_t hr;
    if (kind == CLS_SURF) {
        typedef int32_t (*Fn)(void *, HostLockedRect *, const void *, uint32_t);
        hr = ((Fn)host_vtbl(host)[13])(host, &hlr, rect_g ? MEM + rect_g : NULL, flags);
    } else if (kind == CLS_TEX) {
        typedef int32_t (*Fn)(void *, uint32_t, HostLockedRect *, const void *, uint32_t);
        hr = ((Fn)host_vtbl(host)[19])(host, level, &hlr, rect_g ? MEM + rect_g : NULL, flags);
    } else {
        typedef int32_t (*Fn)(void *, uint32_t, uint32_t, HostLockedRect *, const void *, uint32_t);
        hr = ((Fn)host_vtbl(host)[19])(host, face, level, &hlr, rect_g ? MEM + rect_g : NULL, flags);
    }
    if (hr < 0 || !hlr.pBits) return hr;

    uint32_t zc_gbuf = 0;
    if (g_zero_copy_enabled && host_ptr_to_guest(hlr.pBits, &zc_gbuf)) {
        if (lr_g) { P32(lr_g, (uint32_t)hlr.Pitch); P32(lr_g + 4, zc_gbuf); }
        if (out_pitch) *out_pitch = (uint32_t)hlr.Pitch;
        if (out_size) {
            uint32_t desc[8] = {0};
            if (kind == CLS_SURF) {
                typedef int32_t (*DescFn)(void *, void *);
                ((DescFn)host_vtbl(host)[12])(host, desc);
            } else {
                typedef int32_t (*DescFn)(void *, uint32_t, void *);
                ((DescFn)host_vtbl(host)[17])(host, level, desc);
            }
            *out_size = calc_rect_bytes(desc[0], desc[7] ? desc[7] : 1, rect_g, hlr.Pitch);
        }
        if (out_gbuf) *out_gbuf = zc_gbuf;
        return hr;
    }

    uint32_t desc[8] = {0}; // Format=0, Type=1, Usage=2, Pool=3, MS=4, MQ=5, Width=6, Height=7
    if (kind == CLS_SURF) {
        typedef int32_t (*DescFn)(void *, void *);
        ((DescFn)host_vtbl(host)[12])(host, desc);
    } else {
        typedef int32_t (*DescFn)(void *, uint32_t, void *);
        ((DescFn)host_vtbl(host)[17])(host, level, desc);
    }

    uint32_t total = calc_rect_bytes(desc[0], desc[7] ? desc[7] : 1, rect_g, hlr.Pitch);
    // Transient Lock() staging buffer: the guest writes every byte before Unlock copies it back.
    uint32_t gbuf = gmalloc_uninit(total ? total : 4);
    if (total && !(flags & D3DLOCK_DISCARD)) memcpy(MEM + gbuf, hlr.pBits, total);

    pthread_mutex_lock(&g_wrap_mu);
    Wrap *w = wrap_from_guest(g);
    if (w) {
        LockRec rec = {gbuf, hlr.pBits, total, face, level, (flags & D3DLOCK_READONLY) != 0, from_d3dx, 0};
        wrap_push_lock(w, rec);
    }
    pthread_mutex_unlock(&g_wrap_mu);

    if (lr_g) { P32(lr_g, (uint32_t)hlr.Pitch); P32(lr_g + 4, gbuf); }
    if (out_pitch) *out_pitch = (uint32_t)hlr.Pitch;
    if (out_size) *out_size = total;
    if (out_gbuf) *out_gbuf = gbuf;
    return hr;
}

static int32_t do_unlock_rect(uint32_t g, int kind, uint32_t face, uint32_t level) {
    void *host = unwrap_host_fast(g);
    if (__atomic_load_n(&g_staged_locks_live, __ATOMIC_ACQUIRE) != 0) {
        LockRec rec; int found = 0;
        pthread_mutex_lock(&g_wrap_mu);
        Wrap *w = wrap_from_guest(g);
        if (w) { host = w->host; found = wrap_pop_lock(w, face, level, &rec); }
        pthread_mutex_unlock(&g_wrap_mu);
        if (!host) return (int32_t)D3DERR_INVALIDCALL;
        if (found) {
            if (!rec.readonly && rec.size && rec.host_ptr) memcpy(rec.host_ptr, MEM + rec.guest_buf, rec.size);
            if (rec.guest_buf) gfree(rec.guest_buf);
        }
    } else if (!host) {
        return (int32_t)D3DERR_INVALIDCALL;
    }
    if (kind == CLS_SURF) {
        typedef int32_t (*Fn)(void *);
        return ((Fn)host_vtbl(host)[14])(host);
    } else if (kind == CLS_TEX) {
        typedef int32_t (*Fn)(void *, uint32_t);
        return ((Fn)host_vtbl(host)[20])(host, level);
    } else {
        typedef int32_t (*Fn)(void *, uint32_t, uint32_t);
        return ((Fn)host_vtbl(host)[20])(host, face, level);
    }
}

static void M_Surf_LockRect(CPU *c) {
    RET(c, (uint32_t)do_lock_rect(COM_THIS(c), CLS_SURF, 0, 0, ARG(c, 1), ARG(c, 2), ARG(c, 3), 0, NULL, NULL, NULL), 4);
}
static void M_Surf_UnlockRect(CPU *c) {
    RET(c, (uint32_t)do_unlock_rect(COM_THIS(c), CLS_SURF, 0, 0), 1);
}
static void M_Tex_LockRect(CPU *c) {
    RET(c, (uint32_t)do_lock_rect(COM_THIS(c), CLS_TEX, 0, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), 0, NULL, NULL, NULL), 5);
}
static void M_Tex_UnlockRect(CPU *c) {
    RET(c, (uint32_t)do_unlock_rect(COM_THIS(c), CLS_TEX, 0, ARG(c, 1)), 2);
}
static void M_Cube_LockRect(CPU *c) {
    RET(c, (uint32_t)do_lock_rect(COM_THIS(c), CLS_CUBE, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), ARG(c, 5), 0, NULL, NULL, NULL), 6);
}
static void M_Cube_UnlockRect(CPU *c) {
    RET(c, (uint32_t)do_unlock_rect(COM_THIS(c), CLS_CUBE, ARG(c, 1), ARG(c, 2)), 3);
}

// ---- Volume / VolumeTexture LockBox & UnlockBox ------------------------------------------------
static int32_t do_lock_box(uint32_t g, int is_tex, uint32_t level, uint32_t lb_g, uint32_t box_g, uint32_t flags) {
    void *host = unwrap_host(g);
    if (!host) return (int32_t)D3DERR_INVALIDCALL;
    HostLockedBox hlb = {0, 0, NULL};
    int32_t hr;
    if (is_tex) {
        typedef int32_t (*Fn)(void *, uint32_t, HostLockedBox *, const void *, uint32_t);
        hr = ((Fn)host_vtbl(host)[19])(host, level, &hlb, box_g ? MEM + box_g : NULL, flags);
    } else {
        typedef int32_t (*Fn)(void *, HostLockedBox *, const void *, uint32_t);
        hr = ((Fn)host_vtbl(host)[9])(host, &hlb, box_g ? MEM + box_g : NULL, flags);
    }
    if (hr < 0 || !hlb.pBits) return hr;
    uint32_t zc_gbuf = 0;
    if (g_zero_copy_enabled && host_ptr_to_guest(hlb.pBits, &zc_gbuf)) {
        if (lb_g) { P32(lb_g, (uint32_t)hlb.RowPitch); P32(lb_g + 4, (uint32_t)hlb.SlicePitch); P32(lb_g + 8, zc_gbuf); }
        return hr;
    }
    uint32_t desc[7] = {0}; // Format=0..Width=4, Height=5, Depth=6
    if (is_tex) {
        typedef int32_t (*Fn)(void *, uint32_t, void *);
        ((Fn)host_vtbl(host)[17])(host, level, desc);
    } else {
        typedef int32_t (*Fn)(void *, void *);
        ((Fn)host_vtbl(host)[8])(host, desc);
    }
    uint32_t depth = desc[6] ? desc[6] : 1;
    if (box_g) { uint32_t f = G32(box_g + 16), b = G32(box_g + 20); if (b > f) depth = b - f; }
    uint32_t total = (hlb.SlicePitch > 0 ? (uint32_t)hlb.SlicePitch : 0) * depth;
    // Transient LockBox() staging buffer (see do_lock_rect).
    uint32_t gbuf = gmalloc_uninit(total ? total : 4);
    if (total && !(flags & D3DLOCK_DISCARD)) memcpy(MEM + gbuf, hlb.pBits, total);
    pthread_mutex_lock(&g_wrap_mu);
    Wrap *w = wrap_from_guest(g);
    if (w) {
        LockRec rec = {gbuf, hlb.pBits, total, 0, level, (flags & D3DLOCK_READONLY) != 0, 0, 0};
        wrap_push_lock(w, rec);
    }
    pthread_mutex_unlock(&g_wrap_mu);
    if (lb_g) { P32(lb_g, (uint32_t)hlb.RowPitch); P32(lb_g + 4, (uint32_t)hlb.SlicePitch); P32(lb_g + 8, gbuf); }
    return hr;
}

static int32_t do_unlock_box(uint32_t g, int is_tex, uint32_t level) {
    void *host = unwrap_host_fast(g);
    if (__atomic_load_n(&g_staged_locks_live, __ATOMIC_ACQUIRE) != 0) {
        LockRec rec; int found = 0;
        pthread_mutex_lock(&g_wrap_mu);
        Wrap *w = wrap_from_guest(g);
        if (w) { host = w->host; found = wrap_pop_lock(w, 0, level, &rec); }
        pthread_mutex_unlock(&g_wrap_mu);
        if (!host) return (int32_t)D3DERR_INVALIDCALL;
        if (found) {
            if (!rec.readonly && rec.size && rec.host_ptr) memcpy(rec.host_ptr, MEM + rec.guest_buf, rec.size);
            if (rec.guest_buf) gfree(rec.guest_buf);
        }
    } else if (!host) {
        return (int32_t)D3DERR_INVALIDCALL;
    }
    if (is_tex) {
        typedef int32_t (*Fn)(void *, uint32_t);
        return ((Fn)host_vtbl(host)[20])(host, level);
    } else {
        typedef int32_t (*Fn)(void *);
        return ((Fn)host_vtbl(host)[10])(host);
    }
}

static void M_VolTex_LockBox(CPU *c)   { RET(c, (uint32_t)do_lock_box(COM_THIS(c), 1, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4)), 5); }
static void M_VolTex_UnlockBox(CPU *c) { RET(c, (uint32_t)do_unlock_box(COM_THIS(c), 1, ARG(c, 1)), 2); }
static void M_Vol_LockBox(CPU *c)      { RET(c, (uint32_t)do_lock_box(COM_THIS(c), 0, 0, ARG(c, 1), ARG(c, 2), ARG(c, 3)), 4); }
static void M_Vol_UnlockBox(CPU *c)    { RET(c, (uint32_t)do_unlock_box(COM_THIS(c), 0, 0), 1); }

static void M_GetContainer_common(CPU *c, int slot) {
    void *host = unwrap_host(COM_THIS(c));
    uint32_t riid_g = ARG(c, 1), out_g = ARG(c, 2);
    if (!host || !riid_g || !out_g) { RET(c, E_NOINTERFACE, 3); return; }
    void *out_host = NULL;
    typedef int32_t (*Fn)(void *, const void *, void **);
    int32_t hr = ((Fn)host_vtbl(host)[slot])(host, MEM + riid_g, &out_host);
    if (hr >= 0 && out_host) P32(out_g, wrap_host(out_host, cls_from_guid(MEM + riid_g, CLS_RESOURCE)));
    else P32(out_g, 0);
    RET(c, (uint32_t)hr, 3);
}
static void M_Surf_GetContainer(CPU *c) { M_GetContainer_common(c, 11); }
static void M_Vol_GetContainer(CPU *c)  { M_GetContainer_common(c, 7); }

static void M_Stub_NotImpl1(CPU *c) { RET(c, E_NOTIMPL, 2); }
static void M_Stub_NotImpl2(CPU *c) { RET(c, E_NOTIMPL, 3); }
static void M_Stub_NotImpl3(CPU *c) { RET(c, E_NOTIMPL, 4); }
static void M_D3D_GetAdapterMonitor(CPU *c) { RET(c, 0x00070001u, 2); }
// ---- hot IDirect3DDevice9 straight-line handlers -----------------------------------------------
// These bypass dispatch_generic()'s signature-string parser and 10-way switch: each one unwraps the
// device interface lock-free (unwrap_host_fast), forwards the exact argument list and pops the exact
// stdcall count. Everything mirrors the `s_dev` signature it replaces, including signed arguments.
#define DEV_FAST(NAME, NARGS)                                                     \
    void *host = unwrap_host_fast(COM_THIS(c));                                   \
    if (!host) { RET(c, D3DERR_INVALIDCALL, NARGS); return; }

static void M_Dev_SetRenderTarget(CPU *c) {          // s_dev[37] "uI"
    DEV_FAST(M_Dev_SetRenderTarget, 3)
    uint32_t rt = ARG(c, 1);
    void *surf = unwrap_host_fast(ARG(c, 2));
    typedef int32_t (*Fn)(void *, uint32_t, void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[37])(host, rt, surf), 3);
}

static void M_Dev_SetDepthStencilSurface(CPU *c) {   // s_dev[39] "I"
    DEV_FAST(M_Dev_SetDepthStencilSurface, 2)
    typedef int32_t (*Fn)(void *, void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[39])(host, unwrap_host_fast(ARG(c, 1))), 2);
}

static void M_Dev_BeginScene(CPU *c) {               // s_dev[41] ""
    DEV_FAST(M_Dev_BeginScene, 1)
    typedef int32_t (*Fn)(void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[41])(host), 1);
}

static void M_Dev_EndScene(CPU *c) {                 // s_dev[42] ""
    DEV_FAST(M_Dev_EndScene, 1)
    typedef int32_t (*Fn)(void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[42])(host), 1);
}

static void M_Dev_SetTransform(CPU *c) {             // s_dev[44] "up"
    DEV_FAST(M_Dev_SetTransform, 3)
    uint32_t state = ARG(c, 1), mtx = ARG(c, 2);
    typedef int32_t (*Fn)(void *, uint32_t, const void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[44])(host, state, mtx ? MEM + mtx : NULL), 3);
}

static void M_Dev_SetViewport(CPU *c) {              // s_dev[47] "p"
    DEV_FAST(M_Dev_SetViewport, 2)
    uint32_t vp = ARG(c, 1);
    typedef int32_t (*Fn)(void *, const void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[47])(host, vp ? MEM + vp : NULL), 2);
}

static void M_Dev_SetRenderState(CPU *c) {           // s_dev[57] "uu"
    DEV_FAST(M_Dev_SetRenderState, 3)
    uint32_t state = ARG(c, 1), value = ARG(c, 2);
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[57])(host, state, value), 3);
}

static void M_Dev_SetTexture(CPU *c) {               // s_dev[65] "uI"
    DEV_FAST(M_Dev_SetTexture, 3)
    uint32_t stage = ARG(c, 1);
    void *tex = unwrap_host_fast(ARG(c, 2));
    typedef int32_t (*Fn)(void *, uint32_t, void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[65])(host, stage, tex), 3);
}

static void M_Dev_SetTextureStageState(CPU *c) {     // s_dev[67] "uuu"
    DEV_FAST(M_Dev_SetTextureStageState, 4)
    uint32_t stage = ARG(c, 1), type = ARG(c, 2), value = ARG(c, 3);
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[67])(host, stage, type, value), 4);
}

static void M_Dev_SetSamplerState(CPU *c) {          // s_dev[69] "uuu"
    DEV_FAST(M_Dev_SetSamplerState, 4)
    uint32_t sampler = ARG(c, 1), type = ARG(c, 2), value = ARG(c, 3);
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[69])(host, sampler, type, value), 4);
}

static void M_Dev_SetScissorRect(CPU *c) {           // s_dev[75] "p"
    DEV_FAST(M_Dev_SetScissorRect, 2)
    uint32_t rect = ARG(c, 1);
    typedef int32_t (*Fn)(void *, const void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[75])(host, rect ? MEM + rect : NULL), 2);
}

static void M_Dev_DrawPrimitive(CPU *c) {            // s_dev[81] "uuu"
    DEV_FAST(M_Dev_DrawPrimitive, 4)
    uint32_t prim = ARG(c, 1), start = ARG(c, 2), count = ARG(c, 3);
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[81])(host, prim, start, count), 4);
}

static void M_Dev_DrawIndexedPrimitive(CPU *c) {     // s_dev[82] "uiuuuu"
    DEV_FAST(M_Dev_DrawIndexedPrimitive, 7)
    uint32_t prim = ARG(c, 1), base_vertex = ARG(c, 2), min_index = ARG(c, 3);
    uint32_t num_vertices = ARG(c, 4), start_index = ARG(c, 5), prim_count = ARG(c, 6);
    typedef int32_t (*Fn)(void *, uint32_t, int32_t, uint32_t, uint32_t, uint32_t, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[82])(host, prim, (int32_t)base_vertex, min_index,
                                               num_vertices, start_index, prim_count), 7);
}

static void M_Dev_SetVertexDeclaration(CPU *c) {     // s_dev[87] "I"
    DEV_FAST(M_Dev_SetVertexDeclaration, 2)
    typedef int32_t (*Fn)(void *, void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[87])(host, unwrap_host_fast(ARG(c, 1))), 2);
}

static void M_Dev_SetFVF(CPU *c) {                   // s_dev[89] "u"
    DEV_FAST(M_Dev_SetFVF, 2)
    uint32_t fvf = ARG(c, 1);
    typedef int32_t (*Fn)(void *, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[89])(host, fvf), 2);
}

static void M_Dev_SetVertexShader(CPU *c) {          // s_dev[92] "I"
    DEV_FAST(M_Dev_SetVertexShader, 2)
    typedef int32_t (*Fn)(void *, void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[92])(host, unwrap_host_fast(ARG(c, 1))), 2);
}

static void dev_set_shader_const(CPU *c, int slot, int nargs) {
    void *host = unwrap_host_fast(COM_THIS(c));
    if (!host) { RET(c, D3DERR_INVALIDCALL, nargs); return; }
    uint32_t reg = ARG(c, 1), data = ARG(c, 2), count = ARG(c, 3);
    typedef int32_t (*Fn)(void *, uint32_t, const void *, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[slot])(host, reg, data ? MEM + data : NULL, count), nargs);
}
static void M_Dev_SetVertexShaderConstantF(CPU *c) { dev_set_shader_const(c, 94, 4); }
static void M_Dev_SetVertexShaderConstantI(CPU *c) { dev_set_shader_const(c, 96, 4); }
static void M_Dev_SetVertexShaderConstantB(CPU *c) { dev_set_shader_const(c, 98, 4); }
static void M_Dev_SetPixelShaderConstantF(CPU *c)  { dev_set_shader_const(c, 109, 4); }
static void M_Dev_SetPixelShaderConstantI(CPU *c)  { dev_set_shader_const(c, 111, 4); }
static void M_Dev_SetPixelShaderConstantB(CPU *c)  { dev_set_shader_const(c, 113, 4); }

static void M_Dev_SetStreamSource(CPU *c) {          // s_dev[100] "uIuu"
    DEV_FAST(M_Dev_SetStreamSource, 5)
    uint32_t stream = ARG(c, 1);
    void *vb = unwrap_host_fast(ARG(c, 2));
    uint32_t offset = ARG(c, 3), stride = ARG(c, 4);
    typedef int32_t (*Fn)(void *, uint32_t, void *, uint32_t, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[100])(host, stream, vb, offset, stride), 5);
}

static void M_Dev_SetStreamSourceFreq(CPU *c) {      // s_dev[102] "uu"
    DEV_FAST(M_Dev_SetStreamSourceFreq, 3)
    uint32_t stream = ARG(c, 1), setting = ARG(c, 2);
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[102])(host, stream, setting), 3);
}

static void M_Dev_SetIndices(CPU *c) {               // s_dev[104] "I"
    DEV_FAST(M_Dev_SetIndices, 2)
    typedef int32_t (*Fn)(void *, void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[104])(host, unwrap_host_fast(ARG(c, 1))), 2);
}

static void M_Dev_SetPixelShader(CPU *c) {           // s_dev[107] "I"
    DEV_FAST(M_Dev_SetPixelShader, 2)
    typedef int32_t (*Fn)(void *, void *);
    RET(c, (uint32_t)((Fn)host_vtbl(host)[107])(host, unwrap_host_fast(ARG(c, 1))), 2);
}

#undef DEV_FAST


// ---- generic signature-driven forwarder --------------------------------------------------------
typedef struct {
    int slot;
    const char *sig;
    int nargs;
} GenDesc;

static GenDesc g_gen_descs[1024];
static int g_gen_count;

static int cls_from_char(char ch) {
    switch (ch) {
    case '9': return CLS_D3D9;
    case 'D': return CLS_DEV;
    case 'X': return CLS_DEVEX;
    case 'W': return CLS_SWAP;
    case 'w': return CLS_SWAPEX;
    case 'T': return CLS_TEX;
    case 'C': return CLS_CUBE;
    case 'V': return CLS_VOLTEX;
    case 'S': return CLS_SURF;
    case 'v': return CLS_VOL;
    case 'B': return CLS_VB;
    case 'x': return CLS_IB;
    case 'd': return CLS_DECL;
    case 's': return CLS_VS;
    case 'f': return CLS_PS;
    case 'b': return CLS_SB;
    case 'q': return CLS_QUERY;
    case 'R': return CLS_RESOURCE;
    default:  return CLS_NONE;
    }
}

static void dispatch_generic(CPU *c, int desc_idx) {
    const GenDesc *d = &g_gen_descs[desc_idx];
    void *host = unwrap_host(COM_THIS(c));
    if (!host) { RET(c, D3DERR_INVALIDCALL, d->nargs + 1); return; }

    uintptr_t a[10] = {0};
    void *out_ptrs[4] = {NULL};
    uint32_t out_guest[4] = {0};
    int out_cls[4] = {0};
    int nout = 0;

    const char *p = d->sig;
    int ai = 0;
    while (*p && ai < 10) {
        uint32_t gv = ARG(c, ai + 1);
        char k = *p++;
        switch (k) {
        case 'u': a[ai] = (uintptr_t)gv; break;
        case 'i': a[ai] = (uintptr_t)(intptr_t)(int32_t)gv; break;
        case 'p': a[ai] = gv ? (uintptr_t)(MEM + gv) : 0; break;
        case 'I': a[ai] = (uintptr_t)unwrap_host(gv); break;
        case 'W': a[ai] = gv ? (uintptr_t)fnv_host_view() : 0; break;
        case 'n': a[ai] = 0; break;
        case 'O': {
            char cc = *p ? *p++ : 'R';
            if (gv && nout < 4) {
                out_guest[nout] = gv;
                out_cls[nout] = cls_from_char(cc);
                a[ai] = (uintptr_t)&out_ptrs[nout];
                nout++;
            } else {
                a[ai] = 0;
            }
            break;
        }
        default: a[ai] = (uintptr_t)gv; break;
        }
        ai++;
    }

    void *fn = host_vtbl(host)[d->slot];
    uint32_t r = 0;
    switch (ai) {
    case 0: r = ((uint32_t(*)(void*))fn)(host); break;
    case 1: r = ((uint32_t(*)(void*,uintptr_t))fn)(host,a[0]); break;
    case 2: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t))fn)(host,a[0],a[1]); break;
    case 3: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t,uintptr_t))fn)(host,a[0],a[1],a[2]); break;
    case 4: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t,uintptr_t,uintptr_t))fn)(host,a[0],a[1],a[2],a[3]); break;
    case 5: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t))fn)(host,a[0],a[1],a[2],a[3],a[4]); break;
    case 6: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t))fn)(host,a[0],a[1],a[2],a[3],a[4],a[5]); break;
    case 7: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t))fn)(host,a[0],a[1],a[2],a[3],a[4],a[5],a[6]); break;
    case 8: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t))fn)(host,a[0],a[1],a[2],a[3],a[4],a[5],a[6],a[7]); break;
    case 9: r = ((uint32_t(*)(void*,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t,uintptr_t))fn)(host,a[0],a[1],a[2],a[3],a[4],a[5],a[6],a[7],a[8]); break;
    default: r = D3DERR_INVALIDCALL; break;
    }

    for (int i = 0; i < nout; i++) {
        if ((int32_t)r >= 0 && out_ptrs[i]) P32(out_guest[i], wrap_host(out_ptrs[i], out_cls[i]));
        else P32(out_guest[i], 0);
    }
    RET(c, r, d->nargs + 1);
}

// Generate 400 static thunk entry points for generic descriptors (1##N - 1000 avoids octal literals)
#define GEN_DEF(N) static void gt_##N(CPU *c) { dispatch_generic(c, 1##N - 1000); }
#define GD10(B) GEN_DEF(B##0) GEN_DEF(B##1) GEN_DEF(B##2) GEN_DEF(B##3) GEN_DEF(B##4) \
                GEN_DEF(B##5) GEN_DEF(B##6) GEN_DEF(B##7) GEN_DEF(B##8) GEN_DEF(B##9)
#define GR10(B) gt_##B##0, gt_##B##1, gt_##B##2, gt_##B##3, gt_##B##4, \
                gt_##B##5, gt_##B##6, gt_##B##7, gt_##B##8, gt_##B##9
#define GD100(P) GD10(P##0) GD10(P##1) GD10(P##2) GD10(P##3) GD10(P##4) \
                 GD10(P##5) GD10(P##6) GD10(P##7) GD10(P##8) GD10(P##9)
#define GR100(P) GR10(P##0), GR10(P##1), GR10(P##2), GR10(P##3), GR10(P##4), \
                 GR10(P##5), GR10(P##6), GR10(P##7), GR10(P##8), GR10(P##9)

GD100(0) GD100(1) GD100(2) GD100(3)
static const ShimFn g_gen_thunks[400] = { GR100(0), GR100(1), GR100(2), GR100(3) };

static int sig_nargs(const char *sig) {
    int n = 0;
    for (const char *p = sig; *p; p++) {
        if (*p == 'O' && p[1]) p++;
        n++;
    }
    return n;
}

static ShimFn make_gen(int slot, const char *sig) {
    for (int i = 0; i < g_gen_count; i++) {
        if (g_gen_descs[i].slot == slot && !strcmp(g_gen_descs[i].sig, sig))
            return g_gen_thunks[i];
    }
    if (g_gen_count >= 400) { fprintf(stderr, "[mtld3d-bridge] out of generic thunks\n"); abort(); }
    int idx = g_gen_count++;
    g_gen_descs[idx].slot = slot;
    g_gen_descs[idx].sig = sig;
    g_gen_descs[idx].nargs = sig_nargs(sig);
    return g_gen_thunks[idx];
}

typedef struct { const char *sig; ShimFn manual; } SlotSpec;

static uint32_t build_iface(const char *name, const SlotSpec *specs, int n) {
    ComMethod m[140];
    for (int i = 0; i < n; i++) {
        m[i].name = name;
        if (specs[i].manual) {
            m[i].fn = specs[i].manual;
            m[i].nargs = 0;
        } else {
            m[i].fn = make_gen(i, specs[i].sig);
            m[i].nargs = sig_nargs(specs[i].sig);
        }
    }
    return com_vtable(name, m, n);
}

#define M(fn) {NULL, fn}
#define G(s)  {s, NULL}

static void init_vtables(void) {
    if (g_vtbls_ready) return;
    g_vtbls_ready = 1;

    static const SlotSpec s_d3d9[22] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        M(M_Stub_NotImpl1),            // 3: RegisterSoftwareDevice
        G(""),                         // 4: GetAdapterCount
        M(M_D3D_GetAdapterIdentifier), // 5: GetAdapterIdentifier
        M(M_D3D_GetAdapterModeCount),  // 6: GetAdapterModeCount
        M(M_D3D_EnumAdapterModes),     // 7: EnumAdapterModes
        M(M_D3D_GetAdapterDisplayMode), // 8: GetAdapterDisplayMode
        G("uuuuu"),                    // 9: CheckDeviceType
        G("uuuuuu"),                   // 10: CheckDeviceFormat
        G("uuuuup"),                   // 11: CheckDeviceMultiSampleType
        G("uuuuu"),                    // 12: CheckDepthStencilMatch
        G("uuuu"),                     // 13: CheckDeviceFormatConversion
        G("uup"),                      // 14: GetDeviceCaps
        M(M_D3D_GetAdapterMonitor),    // 15: GetAdapterMonitor
        M(M_D3D_CreateDevice),         // 16: CreateDevice
        // IDirect3D9Ex
        M(M_D3D_GetAdapterModeCountEx),// 17: GetAdapterModeCountEx
        M(M_D3D_EnumAdapterModesEx),   // 18: EnumAdapterModesEx
        M(M_D3D_GetAdapterDisplayModeEx),// 19: GetAdapterDisplayModeEx
        M(M_D3D_CreateDeviceEx),       // 20: CreateDeviceEx
        G("up"),                       // 21: GetAdapterLUID
    };
    g_vtbl[CLS_D3D9]   = build_iface("IDirect3D9", s_d3d9, 17);
    g_vtbl[CLS_D3D9EX] = build_iface("IDirect3D9Ex", s_d3d9, 22);

    static const SlotSpec s_dev[134] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        G(""),                         // 3: TestCooperativeLevel
        G(""),                         // 4: GetAvailableTextureMem
        G(""),                         // 5: EvictManagedResources
        G("O9"),                       // 6: GetDirect3D
        G("p"),                        // 7: GetDeviceCaps
        M(M_Dev_GetDisplayMode),       // 8: GetDisplayMode
        M(M_Dev_GetCreationParameters),// 9: GetCreationParameters
        G("uuI"),                      // 10: SetCursorProperties
        G("iiu"),                      // 11: SetCursorPosition
        G("u"),                        // 12: ShowCursor
        M(M_Dev_CreateAdditionalSwapChain), // 13: CreateAdditionalSwapChain
        G("uOW"),                      // 14: GetSwapChain
        G(""),                         // 15: GetNumberOfSwapChains
        M(M_Dev_Reset),                // 16: Reset
        M(M_Dev_Present),              // 17: Present
        G("uuuOS"),                    // 18: GetBackBuffer
        G("up"),                       // 19: GetRasterStatus
        G("u"),                        // 20: SetDialogBoxMode
        G("uup"),                      // 21: SetGammaRamp
        G("up"),                       // 22: GetGammaRamp
        G("uuuuuuOTn"),                // 23: CreateTexture
        G("uuuuuuuOVn"),               // 24: CreateVolumeTexture
        G("uuuuuOCn"),                 // 25: CreateCubeTexture
        M(M_Dev_CreateVertexBuffer),   // 26: CreateVertexBuffer
        M(M_Dev_CreateIndexBuffer),    // 27: CreateIndexBuffer
        G("uuuuuuOSn"),                // 28: CreateRenderTarget
        G("uuuuuuOSn"),                // 29: CreateDepthStencilSurface
        G("IpIp"),                     // 30: UpdateSurface
        G("II"),                       // 31: UpdateTexture
        G("II"),                       // 32: GetRenderTargetData
        G("uI"),                       // 33: GetFrontBufferData
        G("IpIpu"),                    // 34: StretchRect
        G("Ipu"),                      // 35: ColorFill
        G("uuuuOSn"),                  // 36: CreateOffscreenPlainSurface
        M(M_Dev_SetRenderTarget),      // 37: SetRenderTarget
        G("uOS"),                      // 38: GetRenderTarget
        M(M_Dev_SetDepthStencilSurface),// 39: SetDepthStencilSurface
        G("OS"),                       // 40: GetDepthStencilSurface
        M(M_Dev_BeginScene),           // 41: BeginScene
        M(M_Dev_EndScene),             // 42: EndScene
        M(M_Dev_Clear),                // 43: Clear
        M(M_Dev_SetTransform),         // 44: SetTransform
        G("up"),                       // 45: GetTransform
        G("up"),                       // 46: MultiplyTransform
        M(M_Dev_SetViewport),          // 47: SetViewport
        G("p"),                        // 48: GetViewport
        G("p"),                        // 49: SetMaterial
        G("p"),                        // 50: GetMaterial
        G("up"),                       // 51: SetLight
        G("up"),                       // 52: GetLight
        G("uu"),                       // 53: LightEnable
        G("up"),                       // 54: GetLightEnable
        G("up"),                       // 55: SetClipPlane
        G("up"),                       // 56: GetClipPlane
        M(M_Dev_SetRenderState),       // 57: SetRenderState
        G("up"),                       // 58: GetRenderState
        G("uOb"),                      // 59: CreateStateBlock
        G(""),                         // 60: BeginStateBlock
        G("Ob"),                       // 61: EndStateBlock
        G("p"),                        // 62: SetClipStatus
        G("p"),                        // 63: GetClipStatus
        G("uOR"),                      // 64: GetTexture
        M(M_Dev_SetTexture),           // 65: SetTexture
        G("uup"),                      // 66: GetTextureStageState
        M(M_Dev_SetTextureStageState), // 67: SetTextureStageState
        G("uup"),                      // 68: GetSamplerState
        M(M_Dev_SetSamplerState),      // 69: SetSamplerState
        G("p"),                        // 70: ValidateDevice
        G("up"),                       // 71: SetPaletteEntries
        G("up"),                       // 72: GetPaletteEntries
        G("u"),                        // 73: SetCurrentTexturePalette
        G("p"),                        // 74: GetCurrentTexturePalette
        M(M_Dev_SetScissorRect),       // 75: SetScissorRect
        G("p"),                        // 76: GetScissorRect
        G("u"),                        // 77: SetSoftwareVertexProcessing
        G(""),                         // 78: GetSoftwareVertexProcessing
        M(M_Dev_SetNPatchMode),        // 79: SetNPatchMode
        M(M_Dev_GetNPatchMode),        // 80: GetNPatchMode
        M(M_Dev_DrawPrimitive),        // 81: DrawPrimitive
        M(M_Dev_DrawIndexedPrimitive), // 82: DrawIndexedPrimitive
        G("uupu"),                     // 83: DrawPrimitiveUP
        G("uuuupupu"),                 // 84: DrawIndexedPrimitiveUP
        G("uuuIIu"),                   // 85: ProcessVertices
        G("pOd"),                      // 86: CreateVertexDeclaration
        M(M_Dev_SetVertexDeclaration), // 87: SetVertexDeclaration
        G("Od"),                       // 88: GetVertexDeclaration
        M(M_Dev_SetFVF),               // 89: SetFVF
        G("p"),                        // 90: GetFVF
        G("pOs"),                      // 91: CreateVertexShader
        M(M_Dev_SetVertexShader),      // 92: SetVertexShader
        G("Os"),                       // 93: GetVertexShader
        M(M_Dev_SetVertexShaderConstantF), // 94: SetVertexShaderConstantF
        G("upu"),                      // 95: GetVertexShaderConstantF
        M(M_Dev_SetVertexShaderConstantI), // 96: SetVertexShaderConstantI
        G("upu"),                      // 97: GetVertexShaderConstantI
        M(M_Dev_SetVertexShaderConstantB), // 98: SetVertexShaderConstantB
        G("upu"),                      // 99: GetVertexShaderConstantB
        M(M_Dev_SetStreamSource),      // 100: SetStreamSource
        G("uOBpp"),                    // 101: GetStreamSource
        M(M_Dev_SetStreamSourceFreq),  // 102: SetStreamSourceFreq
        G("up"),                       // 103: GetStreamSourceFreq
        M(M_Dev_SetIndices),           // 104: SetIndices
        G("Ox"),                       // 105: GetIndices
        G("pOf"),                      // 106: CreatePixelShader
        M(M_Dev_SetPixelShader),       // 107: SetPixelShader
        G("Of"),                       // 108: GetPixelShader
        M(M_Dev_SetPixelShaderConstantF),  // 109: SetPixelShaderConstantF
        G("upu"),                      // 110: GetPixelShaderConstantF
        M(M_Dev_SetPixelShaderConstantI),  // 111: SetPixelShaderConstantI
        G("upu"),                      // 112: GetPixelShaderConstantI
        M(M_Dev_SetPixelShaderConstantB),  // 113: SetPixelShaderConstantB
        G("upu"),                      // 114: GetPixelShaderConstantB
        M(M_Stub_NotImpl3),            // 115: DrawRectPatch
        M(M_Stub_NotImpl3),            // 116: DrawTriPatch
        G("u"),                        // 117: DeletePatch
        G("uOq"),                      // 118: CreateQuery
        // IDirect3DDevice9Ex
        G("uupp"),                     // 119: SetConvolutionMonoKernel
        G("IIIuIIii"),                 // 120: ComposeRects
        M(M_Dev_PresentEx),            // 121: PresentEx
        G("p"),                        // 122: GetGPUThreadPriority
        G("i"),                        // 123: SetGPUThreadPriority
        G("u"),                        // 124: WaitForVBlank
        M(M_Stub_NotImpl2),            // 125: CheckResourceResidency
        G("u"),                        // 126: SetMaximumFrameLatency
        G("p"),                        // 127: GetMaximumFrameLatency
        G("W"),                        // 128: CheckDeviceState
        G("uuuuuuOSnu"),               // 129: CreateRenderTargetEx
        G("uuuuOSnu"),                 // 130: CreateOffscreenPlainSurfaceEx
        G("uuuuuuOSnu"),               // 131: CreateDepthStencilSurfaceEx
        M(M_Dev_ResetEx),              // 132: ResetEx
        G("upp"),                      // 133: GetDisplayModeEx
    };
    g_vtbl[CLS_DEV]   = build_iface("IDirect3DDevice9", s_dev, 119);
    g_vtbl[CLS_DEVEX] = build_iface("IDirect3DDevice9Ex", s_dev, 134);

    static const SlotSpec s_swap[13] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        M(M_Swap_Present),             // 3: Present
        G("I"),                        // 4: GetFrontBufferData
        G("uuOS"),                     // 5: GetBackBuffer
        G("p"),                        // 6: GetRasterStatus
        G("p"),                        // 7: GetDisplayMode
        G("OD"),                       // 8: GetDevice
        M(M_Swap_GetPresentParameters),// 9: GetPresentParameters
        // IDirect3DSwapChain9Ex
        G("p"),                        // 10: GetLastPresentCount
        M(M_Stub_NotImpl1),            // 11: GetPresentStats
        G("pp"),                       // 12: GetDisplayModeEx
    };
    g_vtbl[CLS_SWAP]   = build_iface("IDirect3DSwapChain9", s_swap, 10);
    g_vtbl[CLS_SWAPEX] = build_iface("IDirect3DSwapChain9Ex", s_swap, 13);

    static const SlotSpec s_tex[22] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        G("OD"), G("ppuu"), G("ppp"), G("p"), G("u"), G(""), G(""), G(""),
        G("u"), G(""), G(""), G("u"), G(""), G(""),
        G("up"),                       // 17: GetLevelDesc
        G("uOS"),                      // 18: GetSurfaceLevel
        M(M_Tex_LockRect),             // 19: LockRect
        M(M_Tex_UnlockRect),           // 20: UnlockRect
        G("p"),                        // 21: AddDirtyRect
    };
    g_vtbl[CLS_TEX] = build_iface("IDirect3DTexture9", s_tex, 22);

    static const SlotSpec s_cube[22] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        G("OD"), G("ppuu"), G("ppp"), G("p"), G("u"), G(""), G(""), G(""),
        G("u"), G(""), G(""), G("u"), G(""), G(""),
        G("up"),                       // 17: GetLevelDesc
        G("uuOS"),                     // 18: GetCubeMapSurface
        M(M_Cube_LockRect),            // 19: LockRect
        M(M_Cube_UnlockRect),          // 20: UnlockRect
        G("up"),                       // 21: AddDirtyRect
    };
    g_vtbl[CLS_CUBE] = build_iface("IDirect3DCubeTexture9", s_cube, 22);

    static const SlotSpec s_voltex[22] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        G("OD"), G("ppuu"), G("ppp"), G("p"), G("u"), G(""), G(""), G(""),
        G("u"), G(""), G(""), G("u"), G(""), G(""),
        G("up"),                       // 17: GetLevelDesc
        G("uOv"),                      // 18: GetVolumeLevel
        M(M_VolTex_LockBox),           // 19: LockBox
        M(M_VolTex_UnlockBox),         // 20: UnlockBox
        G("p"),                        // 21: AddDirtyBox
    };
    g_vtbl[CLS_VOLTEX] = build_iface("IDirect3DVolumeTexture9", s_voltex, 22);

    static const SlotSpec s_surf[17] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        G("OD"), G("ppuu"), G("ppp"), G("p"), G("u"), G(""), G(""), G(""),
        M(M_Surf_GetContainer),        // 11: GetContainer
        G("p"),                        // 12: GetDesc
        M(M_Surf_LockRect),            // 13: LockRect
        M(M_Surf_UnlockRect),          // 14: UnlockRect
        M(M_Stub_NotImpl1),            // 15: GetDC
        M(M_Stub_NotImpl1),            // 16: ReleaseDC
    };
    g_vtbl[CLS_SURF] = build_iface("IDirect3DSurface9", s_surf, 17);

    static const SlotSpec s_vol[11] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        G("OD"), G("ppuu"), G("ppp"), G("p"),
        M(M_Vol_GetContainer),         // 7: GetContainer
        G("p"),                        // 8: GetDesc
        M(M_Vol_LockBox),              // 9: LockBox
        M(M_Vol_UnlockBox),            // 10: UnlockBox
    };
    g_vtbl[CLS_VOL] = build_iface("IDirect3DVolume9", s_vol, 11);

    static const SlotSpec s_buf[14] = {
        M(M_QueryInterface), M(M_AddRef), M(M_Release),
        G("OD"), G("ppuu"), G("ppp"), G("p"), G("u"), G(""), G(""), G(""),
        M(M_Buf_Lock),                 // 11: Lock
        M(M_Buf_Unlock),               // 12: Unlock
        G("p"),                        // 13: GetDesc
    };
    g_vtbl[CLS_VB] = build_iface("IDirect3DVertexBuffer9", s_buf, 14);
    g_vtbl[CLS_IB] = build_iface("IDirect3DIndexBuffer9", s_buf, 14);

    static const SlotSpec s_decl[5] = { M(M_QueryInterface), M(M_AddRef), M(M_Release), G("OD"), G("pp") };
    static const SlotSpec s_vs[5]   = { M(M_QueryInterface), M(M_AddRef), M(M_Release), G("OD"), G("pp") };
    static const SlotSpec s_ps[5]   = { M(M_QueryInterface), M(M_AddRef), M(M_Release), G("OD"), G("pp") };
    static const SlotSpec s_sb[6]   = { M(M_QueryInterface), M(M_AddRef), M(M_Release), G("OD"), G(""), G("") };
    static const SlotSpec s_q[8]    = { M(M_QueryInterface), M(M_AddRef), M(M_Release), G("OD"), G(""), G(""), G("u"), G("puu") };
    g_vtbl[CLS_DECL]  = build_iface("IDirect3DVertexDeclaration9", s_decl, 5);
    g_vtbl[CLS_VS]    = build_iface("IDirect3DVertexShader9", s_vs, 5);
    g_vtbl[CLS_PS]    = build_iface("IDirect3DPixelShader9", s_ps, 5);
    g_vtbl[CLS_SB]    = build_iface("IDirect3DStateBlock9", s_sb, 6);
    g_vtbl[CLS_QUERY] = build_iface("IDirect3DQuery9", s_q, 8);
}

// ---- factory entry points ----------------------------------------------------------------------
void d3d9_mtld3d_create9(CPU *c) {
    uint32_t sdk = ARG(c, 0);
    if (!ensure_loaded()) { RET(c, 0, 1); return; }
    void *h = g_host_create9(sdk);
    fprintf(stderr, "[mtld3d-bridge] Direct3DCreate9(sdk %#x) -> host=%p\n", sdk, h);
    RET(c, wrap_host(h, CLS_D3D9), 1);
}

void d3d9_mtld3d_create9_ex(CPU *c) {
    uint32_t sdk = ARG(c, 0), out_g = ARG(c, 1);
    if (!ensure_loaded() || !g_host_create9_ex || !out_g) {
        if (out_g) P32(out_g, 0);
        RET(c, D3DERR_NOTAVAILABLE, 2);
        return;
    }
    void *h = NULL;
    int32_t hr = g_host_create9_ex(sdk, &h);
    P32(out_g, (hr >= 0 && h) ? wrap_host(h, CLS_D3D9EX) : 0);
    RET(c, (uint32_t)hr, 2);
}

// ---- d3dx9.c helpers ---------------------------------------------------------------------------
uint32_t d3d9_mtld3d_create_texture(uint32_t dev, int cube, uint32_t w, uint32_t h,
                                    uint32_t levels, uint32_t usage, uint32_t fmt, uint32_t pool) {
    void *hdev = unwrap_host(dev);
    if (!hdev) return 0;
    void *out_tex = NULL;
    int32_t hr;
    if (cube) {
        typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, void **, void **);
        hr = ((Fn)host_vtbl(hdev)[25])(hdev, w, levels, usage, fmt, pool, &out_tex, NULL);
    } else {
        typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, void **, void **);
        hr = ((Fn)host_vtbl(hdev)[23])(hdev, w, h, levels, usage, fmt, pool, &out_tex, NULL);
    }
    return (hr >= 0 && out_tex) ? wrap_host(out_tex, cube ? CLS_CUBE : CLS_TEX) : 0;
}

uint32_t d3d9_mtld3d_texture_level_data(uint32_t tex, uint32_t face, uint32_t level,
                                        uint32_t *pitch, uint32_t *size) {
    pthread_mutex_lock(&g_wrap_mu);
    Wrap *w = wrap_from_guest(tex);
    int cls = w ? w->cls : CLS_NONE;
    pthread_mutex_unlock(&g_wrap_mu);
    if (cls != CLS_TEX && cls != CLS_CUBE) return 0;
    uint32_t gbuf = 0;
    int32_t hr = do_lock_rect(tex, cls, face, level, 0, 0, 0, 1, pitch, size, &gbuf);
    return hr >= 0 ? gbuf : 0;
}

void d3d9_mtld3d_texture_dirty(uint32_t tex) {
    for (;;) {
        uint32_t face = 0, level = 0; int cls = CLS_NONE, found = 0;
        pthread_mutex_lock(&g_wrap_mu);
        Wrap *w = wrap_from_guest(tex);
        if (w) {
            cls = w->cls;
            uint32_t n = wrap_lock_count(w);
            for (uint32_t i = 0; i < n; i++) {
                LockRec *rec = wrap_lock_at(w, i);
                if (rec->from_d3dx) {
                    face = rec->face;
                    level = rec->level;
                    found = 1;
                    break;
                }
            }
        }
        pthread_mutex_unlock(&g_wrap_mu);
        if (!found) break;
        do_unlock_rect(tex, cls, face, level);
    }
}

static int surf_fmt_cpu(uint32_t f);
static int unpack_bits_to_rgba(const uint8_t *bits, int32_t pitch, uint32_t fmt,
                               uint32_t x0, uint32_t y0, uint32_t w, uint32_t h, uint8_t *rgba);
static int pack_rgba_to_bits(uint8_t *bits, int32_t pitch, uint32_t fmt,
                             uint32_t x0, uint32_t y0, uint32_t w, uint32_t h, const uint8_t *rgba);

int d3d9_mtld3d_surface_load(uint32_t s, const uint8_t *src, uint32_t src_fmt, uint32_t src_pitch, uint32_t w, uint32_t h) {
    void *hs = unwrap_host(s);
    if (!hs || !src) return 0;
    uint32_t desc[8] = {0};
    typedef int32_t (*DescFn)(void *, void *);
    if (((DescFn)host_vtbl(hs)[12])(hs, desc) < 0) return 0;

    typedef int32_t (*LockFn)(void *, HostLockedRect *, const void *, uint32_t);
    typedef int32_t (*UnlockFn)(void *);
    HostLockedRect hlr = {0, NULL};
    void *hdev = NULL, *tmp_sys = NULL;
    void *target = hs;
    if (((LockFn)host_vtbl(hs)[13])(hs, &hlr, NULL, 0) < 0 || !hlr.pBits) {
        // Non-dynamic D3DPOOL_DEFAULT texture surfaces cannot be locked directly in D3D9 / mtld3d
        // (e.g. Scaleform gradient textures loaded via D3DXLoadSurfaceFromMemory). Stage through
        // a temporary D3DPOOL_SYSTEMMEM offscreen-plain surface and upload via UpdateSurface.
        typedef int32_t (*GetDevFn)(void *, void **);
        typedef int32_t (*PlainFn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, void **, void **);
        typedef uint32_t (*RelFn)(void *);
        if (((GetDevFn)host_vtbl(hs)[3])(hs, &hdev) < 0 || !hdev) return 0;
        uint32_t dw = desc[6] ? desc[6] : 1, dh = desc[7] ? desc[7] : 1;
        if (((PlainFn)host_vtbl(hdev)[36])(hdev, dw, dh, desc[0], 2 /* D3DPOOL_SYSTEMMEM */, &tmp_sys, NULL) < 0 || !tmp_sys) {
            ((RelFn)host_vtbl(hdev)[2])(hdev);
            return 0;
        }
        hlr.Pitch = 0;
        hlr.pBits = NULL;
        if (((LockFn)host_vtbl(tmp_sys)[13])(tmp_sys, &hlr, NULL, 0) < 0 || !hlr.pBits) {
            ((RelFn)host_vtbl(tmp_sys)[2])(tmp_sys);
            ((RelFn)host_vtbl(hdev)[2])(hdev);
            return 0;
        }
        target = tmp_sys;
    }

    uint32_t dst_fmt = desc[0];
    int blk = d3d_fmt_block(dst_fmt);
    uint32_t dst_w = desc[6] ? desc[6] : 1;
    uint32_t dst_h = desc[7] ? desc[7] : 1;
    uint32_t copy_w = (w && w < dst_w) ? w : dst_w;
    uint32_t copy_h = (h && h < dst_h) ? h : dst_h;
    uint32_t dst_pitch = hlr.Pitch > 0 ? (uint32_t)hlr.Pitch : src_pitch;

    int converted = 0;
    if (!blk && src_fmt && src_fmt != dst_fmt && surf_fmt_cpu(src_fmt) && surf_fmt_cpu(dst_fmt) && dst_fmt != 23) {
        uint32_t sbpp = (uint32_t)d3d_fmt_bpp(src_fmt), dbpp = (uint32_t)d3d_fmt_bpp(dst_fmt);
        uint32_t cw = copy_w;
        if (sbpp && src_pitch && cw * sbpp > src_pitch) cw = src_pitch / sbpp;
        if (dbpp && dst_pitch && cw * dbpp > dst_pitch) cw = dst_pitch / dbpp;
        uint8_t stack_rgba[1024 * 4];
        uint8_t *rgba = cw <= 1024 ? stack_rgba : (uint8_t *)malloc((size_t)cw * 4);
        if (rgba) {
            int ok_conv = 1;
            for (uint32_t r = 0; r < copy_h && ok_conv; r++) {
                ok_conv = unpack_bits_to_rgba(src + (size_t)r * src_pitch, (int32_t)(src_pitch ? src_pitch : cw * sbpp),
                                              src_fmt, 0, 0, cw, 1, rgba) &&
                          pack_rgba_to_bits((uint8_t *)hlr.pBits + (size_t)r * dst_pitch, (int32_t)dst_pitch,
                                            dst_fmt, 0, 0, cw, 1, rgba);
            }
            if (rgba != stack_rgba) free(rgba);
            converted = ok_conv;
        }
    }
    if (!converted) {
        uint32_t rows = blk ? ((h ? h : dst_h) + 3u) / 4u : copy_h;
        uint32_t dst_rows = blk ? (dst_h + 3u) / 4u : dst_h;
        if (rows > dst_rows) rows = dst_rows;
        uint32_t row_bytes = src_pitch < dst_pitch ? src_pitch : dst_pitch;
        for (uint32_t r = 0; r < rows; r++)
            memcpy((uint8_t *)hlr.pBits + (size_t)r * dst_pitch, src + (size_t)r * src_pitch, row_bytes);
    }

    ((UnlockFn)host_vtbl(target)[14])(target);
    int ok = 1;
    if (tmp_sys) {
        typedef int32_t (*UpdateFn)(void *, void *, const void *, void *, const void *);
        typedef uint32_t (*RelFn)(void *);
        ok = ((UpdateFn)host_vtbl(hdev)[30])(hdev, tmp_sys, NULL, hs, NULL) >= 0;
        ((RelFn)host_vtbl(tmp_sys)[2])(tmp_sys);
        ((RelFn)host_vtbl(hdev)[2])(hdev);
    }
    return ok;
}

// ---- CPU helpers for the general (readback / convert / resize / compress) copy path -------------
static int host_surf_lock(void *h, HostLockedRect *lr, uint32_t flags) {
    typedef int32_t (*LockFn)(void *, HostLockedRect *, const void *, uint32_t);
    if (!lr) return (int32_t)D3DERR_INVALIDCALL;
    lr->Pitch = 0; lr->pBits = NULL;
    return (int32_t)((LockFn)host_vtbl(h)[13])(h, lr, NULL, flags);
}

static void host_surf_unlock(void *h) {
    typedef int32_t (*UnlockFn)(void *);
    ((UnlockFn)host_vtbl(h)[14])(h);
}

// Uncompressed D3D9 formats the CPU path understands.
static int surf_fmt_cpu(uint32_t f) {
    return f == 20 || f == 21 || f == 22 || f == 23 || f == 32 || f == 33;
}

// Unpack src_w x src_h pixels starting at (x0, y0) from a locked host surface into RGBA8.
static int unpack_bits_to_rgba(const uint8_t *bits, int32_t pitch, uint32_t fmt,
                               uint32_t x0, uint32_t y0, uint32_t w, uint32_t h, uint8_t *rgba) {
    if (!bits || pitch <= 0 || !surf_fmt_cpu(fmt)) return 0;
    uint32_t bpp = (uint32_t)d3d_fmt_bpp(fmt);
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *sp = bits + (size_t)(y0 + y) * (size_t)pitch + (size_t)x0 * bpp;
        uint8_t *dp = rgba + (size_t)y * w * 4;
        if (fmt == 32) {
            memcpy(dp, sp, (size_t)w * 4);
        } else if (fmt == 33) {
            for (uint32_t x = 0; x < w; x++, sp += 4, dp += 4) {
                dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2]; dp[3] = 255;
            }
        } else if (fmt == 21) {
            for (uint32_t x = 0; x < w; x++, sp += 4, dp += 4) {
                dp[0] = sp[2]; dp[1] = sp[1]; dp[2] = sp[0]; dp[3] = sp[3];
            }
        } else if (fmt == 22) {
            for (uint32_t x = 0; x < w; x++, sp += 4, dp += 4) {
                dp[0] = sp[2]; dp[1] = sp[1]; dp[2] = sp[0]; dp[3] = 255;
            }
        } else if (fmt == 23) {
            for (uint32_t x = 0; x < w; x++, sp += 2, dp += 4) {
                uint16_t c = (uint16_t)(sp[0] | ((uint16_t)sp[1] << 8));
                int r5 = (c >> 11) & 31, g6 = (c >> 5) & 63, b5 = c & 31;
                dp[0] = (uint8_t)((r5 << 3) | (r5 >> 2));
                dp[1] = (uint8_t)((g6 << 2) | (g6 >> 4));
                dp[2] = (uint8_t)((b5 << 3) | (b5 >> 2));
                dp[3] = 255;
            }
        } else { // 20: R8G8B8 stored as BGR
            for (uint32_t x = 0; x < w; x++, sp += 3, dp += 4) {
                dp[0] = sp[2]; dp[1] = sp[1]; dp[2] = sp[0]; dp[3] = 255;
            }
        }
    }
    return 1;
}

// Pack RGBA8 into a locked host surface region.
static int pack_rgba_to_bits(uint8_t *bits, int32_t pitch, uint32_t fmt,
                             uint32_t x0, uint32_t y0, uint32_t w, uint32_t h, const uint8_t *rgba) {
    if (!bits || pitch <= 0) return 0;
    uint32_t bpp = (uint32_t)d3d_fmt_bpp(fmt);
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *sp = rgba + (size_t)y * w * 4;
        uint8_t *dp = bits + (size_t)(y0 + y) * (size_t)pitch + (size_t)x0 * bpp;
        if (fmt == 32) {
            memcpy(dp, sp, (size_t)w * 4);
        } else if (fmt == 33) {
            for (uint32_t x = 0; x < w; x++, sp += 4, dp += 4) {
                dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2]; dp[3] = 255;
            }
        } else if (fmt == 21) {
            for (uint32_t x = 0; x < w; x++, sp += 4, dp += 4) {
                dp[0] = sp[2]; dp[1] = sp[1]; dp[2] = sp[0]; dp[3] = sp[3];
            }
        } else if (fmt == 22) {
            for (uint32_t x = 0; x < w; x++, sp += 4, dp += 4) {
                dp[0] = sp[2]; dp[1] = sp[1]; dp[2] = sp[0]; dp[3] = 255;
            }
        } else if (fmt == 20) {
            for (uint32_t x = 0; x < w; x++, sp += 4, dp += 3) {
                dp[0] = sp[2]; dp[1] = sp[1]; dp[2] = sp[0];
            }
        } else {
            return 0;
        }
    }
    return 1;
}

// Bilinear resample (used for mip levels and cross-size copies).
static void resample_rgba(const uint8_t *src, uint32_t sw, uint32_t sh,
                          uint8_t *dst, uint32_t dw, uint32_t dh) {
    if (!sw || !sh || !dw || !dh) return;
    for (uint32_t y = 0; y < dh; y++) {
        double fy = ((double)y + 0.5) * (double)sh / (double)dh - 0.5;
        if (fy < 0.0) fy = 0.0;
        uint32_t y0 = (uint32_t)fy;
        if (y0 >= sh) y0 = sh - 1;
        uint32_t y1 = (y0 + 1u < sh) ? y0 + 1u : y0;
        double wy = fy - (double)y0;
        for (uint32_t x = 0; x < dw; x++) {
            double fx = ((double)x + 0.5) * (double)sw / (double)dw - 0.5;
            if (fx < 0.0) fx = 0.0;
            uint32_t x0 = (uint32_t)fx;
            if (x0 >= sw) x0 = sw - 1;
            uint32_t x1 = (x0 + 1u < sw) ? x0 + 1u : x0;
            double wx = fx - (double)x0;
            const uint8_t *p00 = src + ((size_t)y0 * sw + x0) * 4;
            const uint8_t *p10 = src + ((size_t)y0 * sw + x1) * 4;
            const uint8_t *p01 = src + ((size_t)y1 * sw + x0) * 4;
            const uint8_t *p11 = src + ((size_t)y1 * sw + x1) * 4;
            uint8_t *d = dst + ((size_t)y * dw + x) * 4;
            for (int c = 0; c < 4; c++) {
                double v = (1.0 - wy) * ((1.0 - wx) * (double)p00[c] + wx * (double)p10[c]) +
                           wy * ((1.0 - wx) * (double)p01[c] + wx * (double)p11[c]);
                int iv = (int)(v + 0.5);
                d[c] = (uint8_t)(iv < 0 ? 0 : iv > 255 ? 255 : iv);
            }
        }
    }
}

static int32_t host_create_plain(void *hdev, uint32_t w, uint32_t h, uint32_t fmt, uint32_t pool, void **out) {
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, void **, void **);
    *out = NULL;
    return ((Fn)host_vtbl(hdev)[36])(hdev, w, h, fmt, pool, out, NULL);
}

static int32_t host_create_rt(void *hdev, uint32_t w, uint32_t h, uint32_t fmt, void **out) {
    typedef int32_t (*Fn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, void **, void **);
    *out = NULL;
    return ((Fn)host_vtbl(hdev)[28])(hdev, w, h, fmt, 0, 0, 0, out, NULL);
}

static int32_t host_get_rt_data(void *hdev, void *rt, void *dst) {
    typedef int32_t (*Fn)(void *, void *, void *);
    return ((Fn)host_vtbl(hdev)[32])(hdev, rt, dst);
}

static int32_t host_update_surface(void *hdev, void *src, void *dst) {
    typedef int32_t (*Fn)(void *, void *, const void *, void *, const void *);
    return ((Fn)host_vtbl(hdev)[30])(hdev, src, NULL, dst, NULL);
}

static void host_release(void *obj) {
    typedef uint32_t (*RelFn)(void *);
    if (obj) ((RelFn)host_vtbl(obj)[2])(obj);
}

// Read (x0,y0,w,h) of hsrc into RGBA8. LockRect first; render targets and default-pool
// textures fall back to a SYSTEMMEM staging copy, then to an A8R8G8B8 resolve via StretchRect.
static int readback_host_surface(void *hdev, void *hsrc, const uint32_t *sdesc, uint32_t fmt,
                                 uint32_t sw, uint32_t sh,
                                 uint32_t x0, uint32_t y0, uint32_t w, uint32_t h, uint8_t *rgba) {
    if (surf_fmt_cpu(fmt)) {
        HostLockedRect slr;
        if (host_surf_lock(hsrc, &slr, D3DLOCK_READONLY) >= 0 && slr.pBits) {
            int ok = unpack_bits_to_rgba((const uint8_t *)slr.pBits, slr.Pitch, fmt, x0, y0, w, h, rgba);
            host_surf_unlock(hsrc);
            if (ok) return 1;
        }
        void *staging = NULL;
        if (host_create_plain(hdev, sw, sh, fmt, 2 /*SYSTEMMEM*/, &staging) >= 0 && staging) {
            int ok = 0;
            if (host_get_rt_data(hdev, hsrc, staging) >= 0) {
                HostLockedRect lr;
                if (host_surf_lock(staging, &lr, D3DLOCK_READONLY) >= 0 && lr.pBits) {
                    ok = unpack_bits_to_rgba((const uint8_t *)lr.pBits, lr.Pitch, fmt, x0, y0, w, h, rgba);
                    host_surf_unlock(staging);
                }
            }
            host_release(staging);
            if (ok) return 1;
        }
    }
    (void)sdesc;
    // Last resort: resolve into a non-MSAA A8R8G8B8 render target, then read that back.
    void *tmp_rt = NULL, *staging = NULL;
    int ok = 0;
    if (host_create_rt(hdev, sw, sh, 21, &tmp_rt) >= 0 && tmp_rt) {
        typedef int32_t (*StretchFn)(void *, void *, const void *, void *, const void *, uint32_t);
        if (((StretchFn)host_vtbl(hdev)[34])(hdev, hsrc, NULL, tmp_rt, NULL, 1) >= 0) {
            if (host_create_plain(hdev, sw, sh, 21, 2, &staging) >= 0 && staging) {
                if (host_get_rt_data(hdev, tmp_rt, staging) >= 0) {
                    HostLockedRect lr;
                    if (host_surf_lock(staging, &lr, D3DLOCK_READONLY) >= 0 && lr.pBits) {
                        ok = unpack_bits_to_rgba((const uint8_t *)lr.pBits, lr.Pitch, 21, x0, y0, w, h, rgba);
                        host_surf_unlock(staging);
                    }
                }
                host_release(staging);
            }
        }
        host_release(tmp_rt);
    }
    return ok;
}

int d3d9_mtld3d_load_surface_from_surface(uint32_t dst, uint32_t drect, uint32_t src,
                                          uint32_t srect, uint32_t filter, uint32_t caller) {
    void *hdst = unwrap_host(dst), *hsrc = unwrap_host(src);
    if (!hdst || !hsrc) return 0;
    if (hdst == hsrc) return 1;

    typedef int32_t (*GetDevFn)(void *, void **);
    typedef int32_t (*DescFn)(void *, void *);
    typedef int32_t (*StretchFn)(void *, void *, const void *, void *, const void *, uint32_t);

    void *hdev = NULL;
    if (((GetDevFn)host_vtbl(hdst)[3])(hdst, &hdev) < 0 || !hdev) return 0;

    uint32_t sdesc[8] = {0}, ddesc[8] = {0};
    if (((DescFn)host_vtbl(hsrc)[12])(hsrc, sdesc) < 0) { host_release(hdev); return 0; }
    if (((DescFn)host_vtbl(hdst)[12])(hdst, ddesc) < 0) { host_release(hdev); return 0; }
    uint32_t sfmt = sdesc[0], dfmt = ddesc[0];
    uint32_t sw = sdesc[6], sh = sdesc[7], dw = ddesc[6], dh = ddesc[7];

    // Fast path 1: the host can do it natively (full surface-to-surface blits).
    if (((StretchFn)host_vtbl(hdev)[34])(hdev, hsrc, srect ? MEM + srect : NULL,
                                         hdst, drect ? MEM + drect : NULL, filter) >= 0) {
        host_release(hdev);
        return 1;
    }

    uint32_t sx0 = srect ? G32(srect + 0) : 0, sy0 = srect ? G32(srect + 4) : 0;
    uint32_t sx1 = srect ? G32(srect + 8) : sw, sy1 = srect ? G32(srect + 12) : sh;
    uint32_t dx0 = drect ? G32(drect + 0) : 0, dy0 = drect ? G32(drect + 4) : 0;
    uint32_t dx1 = drect ? G32(drect + 8) : dw, dy1 = drect ? G32(drect + 12) : dh;
    if (sx1 > sw) sx1 = sw;
    if (sy1 > sh) sy1 = sh;
    if (dx1 > dw) dx1 = dw;
    if (dy1 > dh) dy1 = dh;
    if (sx1 <= sx0 || sy1 <= sy0 || dx1 <= dx0 || dy1 <= dy0) { host_release(hdev); return 0; }
    uint32_t src_w = sx1 - sx0, src_h = sy1 - sy0;
    uint32_t dst_w = dx1 - dx0, dst_h = dy1 - dy0;

    // Fast path 2: same format & size, both lockable -> straight row copy.
    if (sfmt == dfmt && src_w == dst_w && src_h == dst_h) {
        HostLockedRect slr, dlr;
        if (host_surf_lock(hsrc, &slr, D3DLOCK_READONLY) >= 0 && slr.pBits) {
            if (host_surf_lock(hdst, &dlr, 0) >= 0 && dlr.pBits) {
                int blk = d3d_fmt_block(sfmt);
                uint32_t rows = blk ? (src_h + 3u) / 4u : src_h;
                uint32_t unit = blk ? (uint32_t)blk : (uint32_t)d3d_fmt_bpp(sfmt);
                uint32_t row_bytes = blk ? ((src_w + 3u) / 4u) * unit : src_w * unit;
                uint32_t s_yoff = blk ? (sy0 / 4u) : sy0;
                uint32_t d_yoff = blk ? (dy0 / 4u) : dy0;
                uint32_t s_xoff = blk ? (sx0 / 4u) * unit : sx0 * unit;
                uint32_t d_xoff = blk ? (dx0 / 4u) * unit : dx0 * unit;
                for (uint32_t r = 0; r < rows; r++) {
                    const uint8_t *sp = (const uint8_t *)slr.pBits + (size_t)(s_yoff + r) * (size_t)slr.Pitch + s_xoff;
                    uint8_t *dp = (uint8_t *)dlr.pBits + (size_t)(d_yoff + r) * (size_t)dlr.Pitch + d_xoff;
                    memcpy(dp, sp, row_bytes);
                }
                host_surf_unlock(hdst);
                host_surf_unlock(hsrc);
                host_release(hdev);
                return 1;
            }
            host_surf_unlock(hsrc);
        }
    }

    // General path: GPU readback -> (resample) -> convert/compress into the destination.
    int result = 0;
    uint8_t *src_rgba = calloc((size_t)src_w * src_h, 4);
    uint8_t *dst_rgba = src_rgba;
    void *tmp_sys = NULL;
    if (!src_rgba) { host_release(hdev); return 0; }
    if (!readback_host_surface(hdev, hsrc, sdesc, sfmt, sw, sh, sx0, sy0, src_w, src_h, src_rgba)) goto done;
    if (src_w != dst_w || src_h != dst_h) {
        dst_rgba = malloc((size_t)dst_w * dst_h * 4);
        if (!dst_rgba) goto done;
        resample_rgba(src_rgba, src_w, src_h, dst_rgba, dst_w, dst_h);
    }

    {
        int kind = d3d9_dxt_kind(dfmt);
        HostLockedRect dlr;
        int locked = 0;
        if (host_surf_lock(hdst, &dlr, 0) >= 0 && dlr.pBits) {
            locked = 1;
        } else if (host_create_plain(hdev, dw, dh, dfmt, 2 /*SYSTEMMEM*/, &tmp_sys) >= 0 && tmp_sys) {
            if (host_surf_lock(tmp_sys, &dlr, 0) >= 0 && dlr.pBits) locked = 1;
        }
        if (locked) {
            int wrote = 0;
            if (kind) {
                if ((dx0 & 3u) == 0 && (dy0 & 3u) == 0) {
                    int blk = d3d_fmt_block(dfmt);
                    uint8_t *base = (uint8_t *)dlr.pBits + (size_t)(dy0 / 4u) * (size_t)dlr.Pitch +
                                    (size_t)(dx0 / 4u) * (size_t)blk;
                    d3d9_compress_rgba_to_dxt(dst_rgba, dst_w, dst_h, dfmt, base, (uint32_t)dlr.Pitch);
                    static unsigned ctraced;
                    if (__atomic_fetch_add(&ctraced, 1, __ATOMIC_RELAXED) < 16)
                        fprintf(stderr, "[mtld3d-load] compress fmt=%#x <- %#x %ux%u caller=%#x\n",
                                dfmt, sfmt, dst_w, dst_h, caller);
                    wrote = 1;
                }
            } else if (surf_fmt_cpu(dfmt)) {
                wrote = pack_rgba_to_bits((uint8_t *)dlr.pBits, dlr.Pitch, dfmt, dx0, dy0, dst_w, dst_h, dst_rgba);
            }
            if (tmp_sys) {
                host_surf_unlock(tmp_sys);
                result = (wrote && host_update_surface(hdev, tmp_sys, hdst) >= 0) ? 1 : 0;
            } else {
                host_surf_unlock(hdst);
                result = wrote;
            }
        }
    }

done:
    if (tmp_sys) host_release(tmp_sys);
    if (dst_rgba != src_rgba) free(dst_rgba);
    free(src_rgba);
    host_release(hdev);
    return result;
}
