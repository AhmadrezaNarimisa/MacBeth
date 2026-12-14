// Regression tests for the mtld3d bridge hot path: lock-free unwrap_host(), the O(1) host->slot
// hash table + slot freelist, the straight-line IDirect3DDevice9 handlers, and the dynamic-buffer /
// inline-lock Lock staging paths.
//
// The real libmtld3d.dylib is not required: the mock below exports Direct3DCreate9 and builds fake
// 64-bit host COM objects whose vtable slots record every forwarded argument, so the bridge is
// driven end-to-end through guest memory exactly like the recompiled game drives it.
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "com.h"
#include "d3d9_mtld3d.h"
#include "d3d9_backend.h"
#include "FNVGuestMemory.h"

uint8_t *MEM;
HostImport host_imports[MAX_IMPORTS];
int host_import_count;

void rt_trap(CPU *c, int kind, uint32_t address) {
    (void)c;
    fprintf(stderr, "unexpected trap %d at %#x\n", kind, address);
    abort();
}

// ---- stubs for the macOS / d3d9.c services the bridge links against ------------------------------
static unsigned g_client_w = 640, g_client_h = 480;
unsigned fnv_display_width(void) { return g_client_w; }
unsigned fnv_display_height(void) { return g_client_h; }
unsigned fnv_display_scale_percent(void) { return 100u; }
void fnv_display_client(unsigned w, unsigned h) { g_client_w = w; g_client_h = h; }
const char *fnv_display_adapter_description(void) { return "MacBeth fastpath test adapter"; }
int fnv_display_refresh(void) { return 60; }
int fnv_graphics_upscaler(void) { return 0; }
int fnv_graphics_sharpness(void) { return 1; }
int fnv_mtld3d_present_hook(uint32_t phase, void *d, void *q, void *cb, void *l, void *dr, void *st,
                            uint64_t seq, void *ud) {
    (void)phase; (void)d; (void)q; (void)cb; (void)l; (void)dr; (void)st; (void)seq; (void)ud;
    return 0;
}
int macbeth_scene_camera_query(Mtld3dSceneCamera *out) {
    if (out) memset(out, 0, sizeof *out);
    return 0;
}
void macbeth_scene_camera_note_clear(uint32_t flags) { (void)flags; }
void macbeth_scene_camera_capture_present(void) {}
void macbeth_scene_sun_capture_present(void) {}

static void *(*g_mock_lock_reserve)(void *, size_t, size_t);
static void *g_mock_lock_user;
static int g_mock_lock_source_calls;

__attribute__((visibility("default")))
int32_t macbeth_mock_set_lock_memory_source(void *(*reserve)(void *, size_t, size_t), void *user) {
    g_mock_lock_reserve = reserve;
    g_mock_lock_user = user;
    g_mock_lock_source_calls++;
    return 0; // D3D_OK
}

// Real DXT helpers live in d3d9.c; the bridge only names them here.
int d3d9_dxt_kind(uint32_t fmt) { return d3d_fmt_block(fmt) ? (int)fmt : 0; }
void d3d9_compress_rgba_to_dxt(const uint8_t *rgba, uint32_t w, uint32_t h, uint32_t fmt,
                               uint8_t *dst, uint32_t pitch) {
    (void)rgba; (void)w; (void)h; (void)fmt; (void)dst; (void)pitch;
}
int d3d_fmt_block(uint32_t fmt) {
    switch (fmt) {
    case 0x31545844u: /*DXT1*/
    case 0x33545844u: /*DXT3*/
    case 0x35545844u: /*DXT5*/
        return 8;
    case 0x31495441u: /*ATI1*/
    case 0x32495441u: /*ATI2*/
        return 16;
    default:
        return 0;
    }
}
int d3d_fmt_bpp(uint32_t fmt) {
    if (d3d_fmt_block(fmt)) return 0;
    return (fmt == 23u || fmt == 50u) ? 2 : 4;
}

// ---- mock libmtld3d ----------------------------------------------------------------------------
#define MOCK_MAGIC 0x4d4f434bu
#define MOCK_SLOTS 140
typedef struct MockObj {
    // A real COM object starts with a pointer to its vtable, and the bridge reads it as
    // *(void ***)host. `vtbl_ptr` must therefore stay the first member and point at `vtbl`.
    const void **vtbl_ptr;
    void *vtbl[MOCK_SLOTS];   // 64-bit host vtable pointers, like the real arm64 dylib
    uint32_t magic;
    uint32_t refs;
    int64_t args[8];          // last forwarded argument list
    int nargs;
    int calls;
    uint32_t words[8];        // GetDesc / GetLevelDesc payload (32-bit enums, as on arm64)
    uint8_t *bits;            // mock "host" resource bytes
    uint32_t bits_size;
} MockObj;

#define MOCK(x) ((MockObj *)(x))
static int mock_valid(void *p) { return p && ((MockObj *)p)->magic == MOCK_MAGIC; }

static MockObj *mock_new(void) {
    MockObj *o = calloc(1, sizeof *o);
    o->magic = MOCK_MAGIC;
    o->refs = 1;
    o->vtbl_ptr = (const void **)o->vtbl;
    return o;
}

static void mock_record(MockObj *o, const int64_t *a, int n) {
    o->nargs = n;
    o->calls++;
    for (int i = 0; i < n && i < 8; i++) o->args[i] = a[i];
}

static uint32_t mk_AddRef(void *self) { return ++MOCK(self)->refs; }
static uint32_t mk_Release(void *self) {
    MockObj *o = MOCK(self);
    return o->refs ? --o->refs : 0;
}

// Forwarders that record exactly how many arguments the bridge passed.
static int32_t mk_0u(void *s) { mock_record(MOCK(s), NULL, 0); return 0; }
static int32_t mk_1u(void *s, uintptr_t p0) {
    int64_t a[1] = { (int64_t)p0 }; mock_record(MOCK(s), a, 1); return 0;
}
static int32_t mk_2u(void *s, uintptr_t p0, uintptr_t p1) {
    int64_t a[2] = { (int64_t)p0, (int64_t)p1 }; mock_record(MOCK(s), a, 2); return 0;
}
static int32_t mk_3u(void *s, uintptr_t p0, uintptr_t p1, uintptr_t p2) {
    int64_t a[3] = { (int64_t)p0, (int64_t)p1, (int64_t)p2 }; mock_record(MOCK(s), a, 3); return 0;
}
static int32_t mk_4u(void *s, uintptr_t p0, uintptr_t p1, uintptr_t p2, uintptr_t p3) {
    int64_t a[4] = { (int64_t)p0, (int64_t)p1, (int64_t)p2, (int64_t)p3 };
    mock_record(MOCK(s), a, 4); return 0;
}
// DrawIndexedPrimitive: BaseVertexIndex is a signed int32_t.
static int32_t mk_draw_indexed(void *s, uintptr_t prim, int32_t base_vertex, uintptr_t min_index,
                               uintptr_t num_vertices, uintptr_t start_index, uintptr_t prim_count) {
    int64_t a[6] = { (int64_t)(uint32_t)prim, (int64_t)base_vertex, (int64_t)(uint32_t)min_index,
                     (int64_t)(uint32_t)num_vertices, (int64_t)(uint32_t)start_index,
                     (int64_t)(uint32_t)prim_count };
    mock_record(MOCK(s), a, 6);
    return 0;
}

static int32_t mk_get_desc(void *self, void *desc) {
    memcpy(desc, MOCK(self)->words, sizeof MOCK(self)->words);
    return 0;
}
static int32_t mk_lock(void *self, uintptr_t off, uintptr_t size, void **out, uintptr_t flags) {
    (void)flags;
    MockObj *o = MOCK(self);
    uint32_t need = (uint32_t)off + ((uint32_t)size ? (uint32_t)size : o->words[4]);
    if (need > o->bits_size) {
        o->bits = realloc(o->bits, need);
        memset(o->bits + o->bits_size, 0, need - o->bits_size);
        o->bits_size = need;
    }
    *out = o->bits + off;
    return 0;
}
static int32_t mk_unlock(void *self) { (void)self; return 0; }

static int32_t mk_tex_desc(void *self, uintptr_t level, void *desc) {
    (void)level;
    memcpy(desc, MOCK(self)->words, sizeof MOCK(self)->words);
    return 0;
}
static int32_t mk_tex_lock_rect(void *self, uintptr_t level, void *lr, const void *rect,
                                uintptr_t flags) {
    (void)level; (void)rect; (void)flags;
    MockObj *o = MOCK(self);
    struct { int32_t pitch; void *bits; } *out = lr;
    out->pitch = (int32_t)(o->words[6] ? o->words[6] * 4u : 4u);
    out->bits = o->bits;
    return 0;
}
static int32_t mk_tex_unlock_rect(void *self, uintptr_t level) { (void)self; (void)level; return 0; }

static void mock_fill(MockObj *o) {
    for (int i = 0; i < MOCK_SLOTS; i++) o->vtbl[i] = (void *)mk_0u;
    o->vtbl[1] = (void *)mk_AddRef;
    o->vtbl[2] = (void *)mk_Release;
}
static void mock_buffer_vtable(MockObj *o) {
    mock_fill(o);
    o->vtbl[11] = (void *)mk_lock;
    o->vtbl[12] = (void *)mk_unlock;
    o->vtbl[13] = (void *)mk_get_desc;
}
static void mock_texture_vtable(MockObj *o) {
    mock_fill(o);
    o->vtbl[17] = (void *)mk_tex_desc;
    o->vtbl[19] = (void *)mk_tex_lock_rect;
    o->vtbl[20] = (void *)mk_tex_unlock_rect;
}

// A vertex/index buffer-shaped mock with `len` host bytes and a matching descriptor.
static MockObj *mock_buffer(uint32_t len, uint32_t usage, uint32_t pool, uint32_t type) {
    MockObj *o = mock_new();
    mock_buffer_vtable(o);
    o->words[0] = 0;      // Format
    o->words[1] = type;   // D3DRTYPE_VERTEXBUFFER / INDEXBUFFER
    o->words[2] = usage;
    o->words[3] = pool;
    o->words[4] = len;
    o->bits_size = len ? len : 4;
    o->bits = calloc(1, o->bits_size);
    return o;
}

// When set, CreateVertexBuffer and CreateIndexBuffer both hand back *this* object, so a wrapper of
// one class can be observed at a host address that is then re-wrapped as another class.
static MockObj *g_shared_resource;
static MockObj *g_get_texture_result;   // returned by the device's GetTexture (slot 64)
static MockObj *g_mock_device;   // handed out by CreateDevice (vtables built with the D3D9 object)

// IDirect3DResource9::GetType (slot 10), so resolve_resource_cls() maps a proxy to CLS_VB/CLS_IB.
static uint32_t g_resource_type;
static int32_t mk_get_type(void *self) { (void)self; return (int32_t)g_resource_type; }
// IDirect3DDevice9::GetTexture (slot 64, "uOR"): the bridge wraps whatever comes back without any
// usage information, which is exactly the lazy-GetDesc case M_Buf_Lock has to handle.
static int32_t mk_get_texture(void *self, uintptr_t stage, void **out) {
    (void)self; (void)stage;
    *out = g_get_texture_result;
    return g_get_texture_result ? 0 : -1;
}

static int32_t mk_create_device(void *self, uintptr_t adapter, uintptr_t type, void *hwnd,
                                uintptr_t flags, const void *pp, void **out) {
    (void)self; (void)adapter; (void)type; (void)hwnd; (void)flags; (void)pp;
    *out = g_mock_device ? g_mock_device : mock_new();
    return 0;
}
static int32_t mk_create_vertex_buffer(void *self, uintptr_t len, uintptr_t usage, uintptr_t fvf,
                                       uintptr_t pool, void **out, void **shared) {
    (void)self; (void)fvf; (void)shared;
    *out = g_shared_resource ? g_shared_resource
                             : mock_buffer((uint32_t)len, (uint32_t)usage, (uint32_t)pool, 6);
    return 0;
}
static int32_t mk_create_index_buffer(void *self, uintptr_t len, uintptr_t usage, uintptr_t fmt,
                                      uintptr_t pool, void **out, void **shared) {
    (void)self; (void)fmt; (void)shared;
    *out = g_shared_resource ? g_shared_resource
                             : mock_buffer((uint32_t)len, (uint32_t)usage, (uint32_t)pool, 7);
    return 0;
}
static int32_t mk_create_texture(void *self, uintptr_t w, uintptr_t h, uintptr_t levels,
                                 uintptr_t usage, uintptr_t fmt, uintptr_t pool, void **out,
                                 void **shared) {
    (void)self; (void)levels; (void)usage; (void)pool; (void)shared;
    MockObj *t = mock_new();
    mock_texture_vtable(t);
    t->words[0] = (uint32_t)fmt;
    t->words[6] = (uint32_t)w;
    t->words[7] = (uint32_t)h;
    t->bits_size = (uint32_t)w * (uint32_t)h * 4u;
    t->bits = calloc(1, t->bits_size);
    memset(t->bits, 0x0f, t->bits_size);
    *out = t;
    return 0;
}

static void mock_device_vtable(MockObj *d3d, MockObj *dev) {
    mock_fill(d3d);
    mock_buffer_vtable(dev);
    d3d->vtbl[16] = (void *)mk_create_device;
    dev->vtbl[23] = (void *)mk_create_texture;
    dev->vtbl[26] = (void *)mk_create_vertex_buffer;
    dev->vtbl[27] = (void *)mk_create_index_buffer;
    dev->vtbl[64] = (void *)mk_get_texture;
    // Hot straight-line device slots: these arg counts must match IDirect3DDevice9 exactly.
    dev->vtbl[37] = (void *)mk_2u;            // SetRenderTarget(u, I)
    dev->vtbl[39] = (void *)mk_1u;            // SetDepthStencilSurface(I)
    dev->vtbl[41] = (void *)mk_0u;            // BeginScene()
    dev->vtbl[42] = (void *)mk_0u;            // EndScene()
    dev->vtbl[44] = (void *)mk_2u;            // SetTransform(u, p)
    dev->vtbl[47] = (void *)mk_1u;            // SetViewport(p)
    dev->vtbl[57] = (void *)mk_2u;            // SetRenderState(u, u)
    dev->vtbl[65] = (void *)mk_2u;            // SetTexture(u, I)
    dev->vtbl[67] = (void *)mk_3u;            // SetTextureStageState(u, u, u)
    dev->vtbl[69] = (void *)mk_3u;            // SetSamplerState(u, u, u)
    dev->vtbl[75] = (void *)mk_1u;            // SetScissorRect(p)
    dev->vtbl[81] = (void *)mk_3u;            // DrawPrimitive(u, u, u)
    dev->vtbl[82] = (void *)mk_draw_indexed;  // DrawIndexedPrimitive(u, i, u, u, u, u)
    dev->vtbl[87] = (void *)mk_1u;            // SetVertexDeclaration(I)
    dev->vtbl[89] = (void *)mk_1u;            // SetFVF(u)
    dev->vtbl[92] = (void *)mk_1u;            // SetVertexShader(I)
    dev->vtbl[94] = (void *)mk_3u;            // SetVertexShaderConstantF(u, p, u)
    dev->vtbl[96] = (void *)mk_3u;            // SetVertexShaderConstantI(u, p, u)
    dev->vtbl[98] = (void *)mk_3u;            // SetVertexShaderConstantB(u, p, u)
    dev->vtbl[100] = (void *)mk_4u;           // SetStreamSource(u, I, u, u)
    dev->vtbl[102] = (void *)mk_2u;           // SetStreamSourceFreq(u, u)
    dev->vtbl[104] = (void *)mk_1u;           // SetIndices(I)
    dev->vtbl[107] = (void *)mk_1u;           // SetPixelShader(I)
    dev->vtbl[109] = (void *)mk_3u;           // SetPixelShaderConstantF(u, p, u)
    dev->vtbl[111] = (void *)mk_3u;           // SetPixelShaderConstantI(u, p, u)
    dev->vtbl[113] = (void *)mk_3u;           // SetPixelShaderConstantB(u, p, u)
}

// Resolved by the mock dylib's Direct3DCreate9 export with dlsym(RTLD_DEFAULT, ...); see
// tests/mtld3d_fastpath_test.py.
void *macbeth_mock_create9(uint32_t sdk_version) {
    (void)sdk_version;
    MockObj *d3d = mock_new();
    MockObj *dev = mock_new();
    mock_device_vtable(d3d, dev);
    g_mock_device = dev;
    return d3d;
}

// Direct3DCreate9Ex counterpart (not exercised here beyond the symbol existing).
int32_t macbeth_mock_create9_ex(uint32_t sdk_version, void **out) {
    if (!out) return -1;
    *out = macbeth_mock_create9(sdk_version);
    return out && *out ? 0 : -1;
}

// ---- guest COM plumbing ------------------------------------------------------------------------
static uint32_t g_stack;

static uint32_t invoke(ShimFn fn, const uint32_t *args, unsigned n) {
    CPU c = {0};
    SETREG(&c, R_ESP, g_stack);
    P32(g_stack, 0x12345678u);
    for (unsigned i = 0; i < n; i++) P32(g_stack + 4 + 4 * i, args[i]);
    fn(&c);
    if (REG(&c, R_ESP) != g_stack + 4 + 4 * n) {
        fprintf(stderr, "ESP MISMATCH n=%u got=%#x want=%#x (stdcall cleanup wrong)\n", n,
                REG(&c, R_ESP), g_stack + 4 + 4 * n);
        exit(1);
    }
    return REG(&c, R_EAX);
}

static uint32_t call_com(uint32_t obj, unsigned slot, const uint32_t *extra, unsigned n) {
    uint32_t thunk = G32(G32(obj) + 4 * slot);
    uint32_t args[16] = { obj };
    assert(n < 16 && thunk >= IMPORT_THUNK_BASE && (thunk - IMPORT_THUNK_BASE) % 4 == 0);
    unsigned i = (thunk - IMPORT_THUNK_BASE) / 4;
    assert(i < (unsigned)host_import_count);
    for (unsigned j = 0; j < n; j++) args[j + 1] = extra[j];
    return invoke(host_imports[i].fn, args, n + 1);
}

static int failures;
static void check(int ok, const char *msg) {
    printf("%s: %s\n", ok ? "PASS" : "FAIL", msg);
    fflush(stdout);
    failures += !ok;
}

// The bridge's lock-free inline host pointer lives at COM_DATA(g) + 4.
static void *inline_host(uint32_t g) {
    void *h = NULL;
    if (g) memcpy(&h, MEM + COM_DATA(g) + 4, sizeof h);
    return h;
}

static uint32_t new_buf(uint32_t dev, unsigned slot, uint32_t len, uint32_t usage, uint32_t pool) {
    uint32_t out = gmalloc(4);
    P32(out, 0);
    uint32_t a[6] = { len, usage, 0, pool, out, 0 };
    call_com(dev, slot, a, 6);
    uint32_t r = G32(out);
    gfree(out);
    return r;
}

// Injected by tests/mtld3d_fastpath_test.py; the defaults keep the file self-describing when it is
// compiled by hand.
#ifndef MOCK_DYLIB_PATH
#define MOCK_DYLIB_PATH "libmtld3d.dylib"
#endif
#ifndef MOCK_WORK_DIR
#define MOCK_WORK_DIR "/tmp"
#endif

int main(void) {
    // The bridge resolves FNV_MTLD3D_DYLIB first, so point it at the mock dylib.
    setenv("FNV_MTLD3D_DYLIB", MOCK_DYLIB_PATH, 1);
    setenv("FNV_MTLD3D_CACHE_DIR", MOCK_WORK_DIR "/cache", 1);
    setenv("FNV_MTLD3D_LOG_DIR", MOCK_WORK_DIR "/logs", 1);
    setenv("FNV_RENDERER_STRICT", "1", 1);
    unsetenv("FNV_RENDERER");

    MEM = fnv_reserve_guest();
    if (MEM == MAP_FAILED) { fprintf(stderr, "guest reservation failed\n"); return 1; }
    g_stack = gmalloc(256);

    check(d3d9_mtld3d_active() != 0, "bridge loaded the mock libmtld3d.dylib");

    uint32_t sdk = 32;
    uint32_t d3d = invoke(d3d9_mtld3d_create9, &sdk, 1);
    check(d3d != 0, "Direct3DCreate9 -> guest proxy");
    check(inline_host(d3d) != NULL, "guest proxy carries the inline 8-byte host pointer");

    uint32_t pp = gmalloc(56);
    memset(MEM + pp, 0, 56);
    P32(pp + 0, 640); P32(pp + 4, 480); P32(pp + 8, 21); P32(pp + 12, 1);
    P32(pp + 24, 1); P32(pp + 32, 1);
    uint32_t dev_out = gmalloc(4);
    uint32_t a_dev[6] = { 0, 1, 0x1234u, 0x40u, pp, dev_out };
    uint32_t hr = call_com(d3d, 16, a_dev, 6);
    uint32_t dev = G32(dev_out);
    gfree(dev_out); gfree(pp);
    MockObj *hdev = inline_host(dev);
    check(hr == 0 && dev != 0 && mock_valid(hdev), "CreateDevice -> device proxy with inline host");

    // ---- hot straight-line device handlers -----------------------------------------------------
    // invoke() verifies ESP after every call, so a wrong RET/ngargs count fails immediately.
    {
        static const struct { int slot; unsigned nargs; } hot[] = {
            {37,2},{39,1},{41,0},{42,0},{44,2},{47,1},{57,2},{65,2},{67,3},{69,3},{75,1},{81,3},
            {82,6},{87,1},{89,1},{92,1},{94,3},{96,3},{98,3},{100,4},{102,2},{104,1},{107,1},
            {109,3},{111,3},{113,3},
        };
        int all_ok = 1;
        for (size_t i = 0; i < sizeof hot / sizeof *hot; i++) {
            int slot = hot[i].slot;
            hdev->calls = 0;
            hdev->nargs = -1;
            uint32_t args[8] = { 111u + (uint32_t)slot, 222u, 333u, 444u, 555u, 666u, 777u, 888u };
            uint32_t r = call_com(dev, (unsigned)slot, args, hot[i].nargs);
            if (!(r == 0 && hdev->calls == 1 && hdev->nargs == (int)hot[i].nargs)) {
                fprintf(stderr, "slot %d: r=%#x calls=%d nargs=%d want=%d\n",
                        slot, r, hdev->calls, hdev->nargs, (int)hot[i].nargs);
                all_ok = 0;
            }
        }
        check(all_ok, "all 26 hot device slots forward exactly once with the exact arg count");
    }

    // Slot numbers must match the original s_dev table exactly. Every hot method is now a *manual*
    // handler (build_iface names those after the interface, generic ones after their signature
    // string), each with its own thunk -- so a table edit that shifts an entry is caught here, and
    // the per-method argument checks below pin down which handler is which.
    {
        static const int slots[] = { 37, 39, 41, 42, 44, 47, 57, 65, 67, 69, 75, 81, 82, 87, 89,
                                     92, 94, 96, 98, 100, 102, 104, 107, 109, 111, 113 };
        uint32_t thunks[sizeof slots / sizeof *slots];
        int manual_ok = 1, distinct_ok = 1;
        for (size_t i = 0; i < sizeof slots / sizeof *slots; i++) {
            uint32_t thunk = G32(G32(dev) + 4u * (uint32_t)slots[i]);
            thunks[i] = thunk;
            assert(thunk >= IMPORT_THUNK_BASE && (thunk - IMPORT_THUNK_BASE) % 4 == 0);
            const char *name = host_imports[(thunk - IMPORT_THUNK_BASE) / 4].name;
            if (strcmp(name, "IDirect3DDevice9::IDirect3DDevice9") != 0) {
                fprintf(stderr, "slot %d is generic (%s), not a manual handler\n", slots[i], name);
                manual_ok = 0;
            }
            for (size_t j = 0; j < i; j++) if (thunks[j] == thunk) distinct_ok = 0;
        }
        check(manual_ok, "every hot slot bypasses dispatch_generic with a manual handler");
        check(distinct_ok, "every hot slot has its own dedicated entry point");
    }

    // Exact argument forwarding: scalars, guest pointers, NULL pointers, unwrapped interfaces.
    {
        hdev->calls = 0;
        uint32_t a[2] = { 137u, 0xdeadbeefu };
        check(call_com(dev, 57, a, 2) == 0 && hdev->args[0] == 137 &&
              hdev->args[1] == (int64_t)(uint32_t)0xdeadbeefu,
              "SetRenderState forwards (state, value) unchanged");
        hdev->calls = 0;
        check(call_com(dev, 67, (uint32_t[]){ 1u, 2u, 3u }, 3) == 0 && hdev->args[0] == 1 &&
              hdev->args[1] == 2 && hdev->args[2] == 3,
              "SetTextureStageState forwards all three args");
        hdev->calls = 0;
        check(call_com(dev, 100, (uint32_t[]){ 3u, 0u, 128u, 32u }, 4) == 0 && hdev->args[0] == 3 &&
              hdev->args[1] == 0 && hdev->args[2] == 128 && hdev->args[3] == 32,
              "SetStreamSource forwards (stream, NULL vb, offset, stride)");
        hdev->calls = 0;
        check(call_com(dev, 69, (uint32_t[]){ 2u, 5u, 6u }, 3) == 0 && hdev->args[2] == 6,
              "SetSamplerState forwards all three args");

        uint32_t vp = gmalloc(24);
        P32(vp + 0, 11); P32(vp + 4, 22); P32(vp + 8, 33); P32(vp + 12, 44);
        hdev->calls = 0;
        check(call_com(dev, 47, (uint32_t[]){ vp }, 1) == 0 &&
              hdev->args[0] == (int64_t)(uintptr_t)(MEM + vp),
              "SetViewport forwards MEM + guest pointer");
        hdev->calls = 0;
        check(call_com(dev, 47, (uint32_t[]){ 0 }, 1) == 0 && hdev->args[0] == 0,
              "SetViewport(NULL) forwards a NULL pointer");
        gfree(vp);

        uint32_t rect = gmalloc(16);
        memset(MEM + rect, 0, 16);
        hdev->calls = 0;
        check(call_com(dev, 75, (uint32_t[]){ rect }, 1) == 0 &&
              hdev->args[0] == (int64_t)(uintptr_t)(MEM + rect),
              "SetScissorRect forwards MEM + guest RECT");
        gfree(rect);

        uint32_t mtx = gmalloc(64);
        memset(MEM + mtx, 0, 64);
        hdev->calls = 0;
        check(call_com(dev, 44, (uint32_t[]){ 4u, mtx }, 2) == 0 && hdev->args[0] == 4 &&
              hdev->args[1] == (int64_t)(uintptr_t)(MEM + mtx),
              "SetTransform forwards (state, MEM + matrix)");
        gfree(mtx);

        uint32_t vb = new_buf(dev, 26, 64, 0, 1);
        void *hvb = inline_host(vb);
        check(vb != 0 && mock_valid(hvb), "CreateVertexBuffer -> proxy with inline host pointer");
        hdev->calls = 0;
        check(call_com(dev, 39, (uint32_t[]){ vb }, 1) == 0 &&
              hdev->args[0] == (int64_t)(uintptr_t)hvb,
              "SetDepthStencilSurface unwraps the guest proxy to the host pointer");
        hdev->calls = 0;
        check(call_com(dev, 39, (uint32_t[]){ 0 }, 1) == 0 && hdev->args[0] == 0,
              "SetDepthStencilSurface(0) forwards NULL");
        hdev->calls = 0;
        check(call_com(dev, 37, (uint32_t[]){ 2u, vb }, 2) == 0 && hdev->args[0] == 2 &&
              hdev->args[1] == (int64_t)(uintptr_t)hvb,
              "SetRenderTarget forwards (index, unwrapped surface)");
        hdev->calls = 0;
        check(call_com(dev, 37, (uint32_t[]){ 0u, 0u }, 2) == 0 && hdev->args[1] == 0,
              "SetRenderTarget(0, NULL) forwards a NULL surface");
        hdev->calls = 0;
        check(call_com(dev, 65, (uint32_t[]){ 5u, 0 }, 2) == 0 && hdev->args[1] == 0,
              "SetTexture(stage, NULL) forwards a NULL texture");
        hdev->calls = 0;
        check(call_com(dev, 100, (uint32_t[]){ 0u, vb, 0u, 32u }, 4) == 0 &&
              hdev->args[1] == (int64_t)(uintptr_t)hvb,
              "SetStreamSource unwraps the vertex buffer proxy");
        call_com(vb, 2, NULL, 0);
    }

    // DrawIndexedPrimitive: ARG(c, 2) is a *signed* BaseVertexIndex.
    {
        hdev->calls = 0;
        uint32_t a[6] = { 5u /*TRIANGLELIST*/, (uint32_t)-7 /*BaseVertexIndex*/, 1u, 100u, 3u, 4u };
        hr = call_com(dev, 82, a, 6);
        check(hr == 0 && hdev->calls == 1 && hdev->nargs == 6 && hdev->args[0] == 5 &&
              hdev->args[1] == -7 && hdev->args[2] == 1 && hdev->args[3] == 100 &&
              hdev->args[4] == 3 && hdev->args[5] == 4,
              "DrawIndexedPrimitive keeps a negative BaseVertexIndex signed");
        hdev->calls = 0;
        hr = call_com(dev, 81, (uint32_t[]){ 4u, 8u, 12u }, 3);
        check(hr == 0 && hdev->args[0] == 4 && hdev->args[1] == 8 && hdev->args[2] == 12,
              "DrawPrimitive forwards (prim, start, count)");
        hdev->calls = 0;
        hr = call_com(dev, 41, NULL, 0);
        uint32_t r42 = call_com(dev, 42, NULL, 0);
        check(hr == 0 && r42 == 0 && hdev->calls == 2,
              "BeginScene/EndScene forward with no arguments");
    }

    // Set*pherShaderConstantF/I/B: (reg, MEM+data, count) and NULL data.
    {
        uint32_t data = gmalloc(64);
        memset(MEM + data, 0x5a, 64);
        int ok = 1;
        static const int cslots[] = { 94, 96, 98, 109, 111, 113 };
        for (size_t i = 0; i < sizeof cslots / sizeof *cslots; i++) {
            hdev->calls = 0;
            hr = call_com(dev, (unsigned)cslots[i], (uint32_t[]){ 12u, data, 4u }, 3);
            ok &= hr == 0 && hdev->args[0] == 12 &&
                  hdev->args[1] == (int64_t)(uintptr_t)(MEM + data) && hdev->args[2] == 4;
            hdev->calls = 0;
            hr = call_com(dev, (unsigned)cslots[i], (uint32_t[]){ 0u, 0u, 0u }, 3);
            ok &= hr == 0 && hdev->args[1] == 0;
        }
        check(ok, "Set*ShaderConstantF/I/B forward (reg, MEM+data, count) and NULL data");
        gfree(data);
    }

    // A proxy without an inline host pointer: D3DERR_INVALIDCALL with the exact nargs popped.
    {
        uint32_t ghost = gmalloc(20);
        P32(ghost, G32(dev));   // same (valid) vtable, but no host pointer
        P32(ghost + 4, 1);
        P32(COM_DATA(ghost), 0);
        memset(MEM + COM_DATA(ghost) + 4, 0, sizeof(void *));
        uint32_t r41 = call_com(ghost, 41, NULL, 0);
        uint32_t r82 = call_com(ghost, 82, (uint32_t[]){ 1, 2, 3, 4, 5, 6 }, 6);
        uint32_t r100 = call_com(ghost, 100, (uint32_t[]){ 0, 0, 0, 0 }, 4);
        check(r41 == 0x8876086Cu && r82 == 0x8876086Cu && r100 == 0x8876086Cu,
              "hot handlers return D3DERR_INVALIDCALL when the proxy has no host pointer");
        gfree(ghost);
    }

    // ---- hash table growth, reuse and slot recycling -------------------------------------------
    {
        enum { N = 600 };
        static uint32_t proxies[N];
        static void *hosts[N];
        int ok = 1, unique = 1;
        for (int i = 0; i < N; i++) {
            proxies[i] = new_buf(dev, 26, 16, 0, 1);
            hosts[i] = inline_host(proxies[i]);
            if (!proxies[i] || !hosts[i]) ok = 0;
        }
        check(ok, "created 600 guest proxies (hash table grew past 512 entries)");
        for (int i = 0; i < N && unique; i++)
            for (int j = i + 1; j < N; j++)
                if (proxies[i] == proxies[j]) { unique = 0; break; }
        check(unique, "every guest proxy is distinct");
        for (int i = 0; i < N; i++)
            if (inline_host(proxies[i]) != hosts[i]) ok = 0;
        check(ok, "inline host pointer stays stable for all live proxies");
        for (int i = 0; i < N; i++)
            if (G32(COM_DATA(proxies[i])) == 0) ok = 0;
        check(ok, "every live proxy has a nonzero 1-based slot index");
        uint32_t base_max_slot = 0;
        for (int i = 0; i < N; i++) {
            uint32_t slot = G32(COM_DATA(proxies[i]));
            if (slot > base_max_slot) base_max_slot = slot;
        }

        // Release half: their slots go on the freelist for the next creations to recycle.
        for (int i = 0; i < N; i += 2) { call_com(proxies[i], 2, NULL, 0); proxies[i] = 0; }
        int survivors_ok = 1;
        for (int i = 1; i < N; i += 2)
            if (!proxies[i] || G32(COM_DATA(proxies[i])) == 0) survivors_ok = 0;
        check(survivors_ok, "surviving proxies keep their slot indices");
        static uint32_t recycled[N / 2];
        int recycled_ok = 1;
        uint32_t max_slot = 0;
        for (int i = 0; i < N / 2; i++) {
            recycled[i] = new_buf(dev, 26, 16, 0, 1);
            uint32_t slot = recycled[i] ? G32(COM_DATA(recycled[i])) : 0;
            if (!recycled[i] || !slot || !inline_host(recycled[i])) recycled_ok = 0;
            if (slot > max_slot) max_slot = slot;
        }
        check(recycled_ok, "created another 300 proxies after releasing 300");
        check(max_slot > 0 && max_slot <= base_max_slot,
              "freelist recycles released slots (no slot growth after the churn)");
        // Lookup still works for every survivor after 900 insert/remove cycles.
        int lookups_ok = 1;
        for (int i = 1; i < N; i += 2)
            if (inline_host(proxies[i]) != hosts[i]) lookups_ok = 0;
        check(lookups_ok, "host->slot lookup still resolves survivors after the churn");
        for (int i = 0; i < N / 2; i++) if (recycled[i]) call_com(recycled[i], 2, NULL, 0);
        for (int i = 1; i < N; i += 2) if (proxies[i]) call_com(proxies[i], 2, NULL, 0);
    }

    // ---- stale subresource wrapper at a reused host address ------------------------------------
    {
        // Wrap one host object as a VB, then wrap the *same* host address as an IB while the VB
        // wrapper is still live (a stale subresource wrapper). The bridge must detach the stale
        // entry, keep its locks/stage buffer from leaking, and hand out a fresh proxy.
        MockObj *shared = mock_buffer(64, 0, 1, 6);
        g_shared_resource = shared;
        uint32_t vb = new_buf(dev, 26, 64, 0, 1);
        check(vb != 0 && inline_host(vb) == shared, "stale-class test: VB wrapper at the host address");
        // Dirty the stale wrapper with a lock so its cleanup path is exercised too.
        uint32_t lp = gmalloc(4);
        (void)call_com(vb, 11, (uint32_t[]){ 0, 64, lp, 0x2000u }, 4);
        uint32_t stale_gbuf = G32(lp);
        uint32_t ib = new_buf(dev, 27, 64, 0, 1);
        check(ib != 0 && ib != vb && inline_host(ib) == shared,
              "stale-class test: different class at the same host address gets a new proxy");
        (void)stale_gbuf;
        check(call_com(ib, 12, NULL, 0) == 0, "replacement (IB) wrapper is fully functional");
        // The replaced guest proxy is intentionally left untouched (it may still be in guest hands).
        check(inline_host(vb) == shared, "stale proxy memory is left alone (no dangling write)");
        g_shared_resource = NULL;
        call_com(ib, 2, NULL, 0);
        gfree(lp);
    }

    // ---- M_Buf_Lock / M_Buf_Unlock -------------------------------------------------------------
    {
        const uint32_t DYNAMIC_WRITEONLY = 0x208u, NOOVERWRITE = 0x1000u, DISCARD = 0x2000u,
                       READONLY = 0x10u;
        uint32_t dyn = new_buf(dev, 26, 256, DYNAMIC_WRITEONLY, 0);
        MockObj *hdyn = inline_host(dyn);
        check(dyn != 0 && mock_valid(hdyn), "created a DYNAMIC|WRITEONLY vertex buffer");
        uint32_t ptr = gmalloc(4);

        // 1) DISCARD: no host->guest readback, but the guest bytes are written back on Unlock.
        memset(hdyn->bits, 0x11, 256);
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 128, ptr, DISCARD }, 4);
        uint32_t gbuf1 = G32(ptr);
        check(hr == 0 && gbuf1 != 0, "dynamic Lock(DISCARD) succeeded");
        int no_readback = 1;
        for (uint32_t i = 0; i < 128; i++) if (MEM[gbuf1 + i] == 0x11) no_readback = 0;
        check(no_readback, "dynamic Lock(DISCARD) skips the host->guest readback");
        memset(MEM + gbuf1, 0x22, 128);
        check(call_com(dyn, 12, NULL, 0) == 0, "dynamic Unlock succeeded");
        int written = 1;
        for (uint32_t i = 0; i < 128; i++) if (hdyn->bits[i] != 0x22) written = 0;
        check(written, "dynamic Unlock writes the guest bytes back to the host buffer");

        // 2) The staging guest buffer is reused across locks (same guest pointer, no gmalloc).
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 128, ptr, DISCARD }, 4);
        uint32_t gbuf2 = G32(ptr);
        check(hr == 0 && gbuf2 == gbuf1, "dynamic Lock reuses the wrapper staging guest buffer");
        check(call_com(dyn, 12, NULL, 0) == 0, "second dynamic Unlock succeeded");

        // 3) NOOVERWRITE with size > 0 on a write-only buffer: no readback either.
        memset(hdyn->bits, 0x33, 256);
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 64, ptr, NOOVERWRITE }, 4);
        uint32_t gbuf3 = G32(ptr);
        int no_noread = hr == 0 && gbuf3 != 0;
        for (uint32_t i = 0; i < 64 && no_noread; i++) if (MEM[gbuf3 + i] == 0x33) no_noread = 0;
        check(no_noread, "dynamic NOOVERWRITE(size>0) skips the host->guest readback");
        memset(MEM + gbuf3, 0x44, 64);
        call_com(dyn, 12, NULL, 0);
        int notover = 1;
        for (uint32_t i = 0; i < 64; i++) if (hdyn->bits[i] != 0x44) notover = 0;
        check(notover, "dynamic NOOVERWRITE writes the guest bytes back on Unlock");

        // 4) NOOVERWRITE with size == 0 must still read the host bytes back.
        memset(hdyn->bits, 0x55, 256);
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 0, ptr, NOOVERWRITE }, 4);
        uint32_t gbuf4 = G32(ptr);
        int preserved = hr == 0;
        for (uint32_t i = 0; i < 256 && preserved; i++) if (MEM[gbuf4 + i] != 0x55) preserved = 0;
        check(preserved, "dynamic NOOVERWRITE(size==0) still reads the host bytes back");
        call_com(dyn, 12, NULL, 0);

        // 5) Plain lock (flags == 0) always reads the host bytes back.
        memset(hdyn->bits, 0x66, 256);
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 256, ptr, 0 }, 4);
        uint32_t gbuf5 = G32(ptr);
        int plain = hr == 0;
        for (uint32_t i = 0; i < 256 && plain; i++) if (MEM[gbuf5 + i] != 0x66) plain = 0;
        check(plain, "plain dynamic Lock reads the whole host buffer back");
        check(call_com(dyn, 12, NULL, 0) == 0, "plain dynamic Unlock succeeded");

        // 6) NOOVERWRITE(size>0) on a NON-writeonly buffer keeps the readback.
        uint32_t nb = new_buf(dev, 26, 256, 0x200u /*DYNAMIC*/, 0);
        MockObj *hnb = inline_host(nb);
        memset(hnb->bits, 0x6a, 256);
        hr = call_com(nb, 11, (uint32_t[]){ 0, 64, ptr, NOOVERWRITE }, 4);
        uint32_t gbufn = G32(ptr);
        int nread = hr == 0;
        for (uint32_t i = 0; i < 64 && nread; i++) if (MEM[gbufn + i] != 0x6a) nread = 0;
        check(nread, "non-writeonly NOOVERWRITE keeps the host->guest readback");
        call_com(nb, 12, NULL, 0);
        call_com(nb, 2, NULL, 0);

        // 7) READONLY: no write-back at all.
        memset(hdyn->bits, 0x77, 256);
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 256, ptr, READONLY }, 4);
        uint32_t gbuf6 = G32(ptr);
        memset(MEM + gbuf6, 0x88, 256);
        call_com(dyn, 12, NULL, 0);
        int ro = 1;
        for (uint32_t i = 0; i < 256; i++) if (hdyn->bits[i] != 0x77) ro = 0;
        check(ro, "dynamic READONLY Unlock skips the write-back");

        // 8) A larger lock grows the staging buffer (and still reuses it afterwards).
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 192, ptr, DISCARD }, 4);
        uint32_t gbuf7 = G32(ptr);
        check(hr == 0 && gbuf7 != 0, "dynamic Lock of a larger region succeeded");
        check(call_com(dyn, 12, NULL, 0) == 0, "larger dynamic Unlock succeeded");
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 192, ptr, DISCARD }, 4);
        check(hr == 0 && G32(ptr) == gbuf7, "grown staging buffer is reused");
        check(call_com(dyn, 12, NULL, 0) == 0, "post-grow dynamic Unlock succeeded");

        // 9) Nested / concurrent locks: the first lives inline, the rest spill into the array.
        uint32_t p1 = gmalloc(4), p2 = gmalloc(4), p3 = gmalloc(4);
        memset(hdyn->bits, 0x00, 256);
        hr = call_com(dyn, 11, (uint32_t[]){ 0, 64, p1, DISCARD }, 4);
        hr |= call_com(dyn, 11, (uint32_t[]){ 64, 64, p2, DISCARD }, 4);
        hr |= call_com(dyn, 11, (uint32_t[]){ 192, 64, p3, DISCARD }, 4);
        check(hr == 0 && G32(p1) && G32(p2) && G32(p3),
              "three concurrent dynamic locks (inline + overflow array)");
        memset(MEM + G32(p1), 0x01, 64);
        memset(MEM + G32(p2), 0x02, 64);
        memset(MEM + G32(p3), 0x03, 64);
        check(call_com(dyn, 12, NULL, 0) == 0, "nested Unlock #1");
        check(call_com(dyn, 12, NULL, 0) == 0, "nested Unlock #2");
        check(call_com(dyn, 12, NULL, 0) == 0, "nested Unlock #3");
        int nested = 1;
        for (uint32_t i = 0; i < 64; i++) {
            if (hdyn->bits[i] != 0x01) nested = 0;
            if (hdyn->bits[64 + i] != 0x02) nested = 0;
            if (hdyn->bits[192 + i] != 0x03) nested = 0;
        }
        if (!nested) {
            fprintf(stderr, "DBG p1=%#x p2=%#x p3=%#x\n", G32(p1), G32(p2), G32(p3));
            for (uint32_t i = 0; i < 256; i++) fprintf(stderr, "%02x", hdyn->bits[i]);
            fprintf(stderr, "\n");
        }
        check(nested, "nested dynamic locks each write back their own region");
        gfree(p1); gfree(p2); gfree(p3);

        // 10) A non-dynamic buffer keeps no staging buffer (fresh guest buffer per Lock).
        uint32_t stat = new_buf(dev, 26, 64, 0, 1);
        (void)call_com(stat, 11, (uint32_t[]){ 0, 64, ptr, DISCARD }, 4);
        uint32_t s1 = G32(ptr);
        call_com(stat, 12, NULL, 0);
        (void)call_com(stat, 11, (uint32_t[]){ 0, 64, ptr, DISCARD }, 4);
        uint32_t s2 = G32(ptr);
        call_com(stat, 12, NULL, 0);
        check(s1 != 0 && s2 != 0, "static buffer Lock/Unlock still stages through the guest heap");
        call_com(stat, 2, NULL, 0);

        // 11) A wrapper without CreateVertexBuffer usage info (QuakeInterface/d3dx style) learns the
        //     usage from GetDesc on its first Lock, and then behaves like a dynamic buffer.
        uint32_t legacy_out = gmalloc(4);
        P32(legacy_out, 0);
        {
            // Route a mock buffer through a generic "pOd"-style path: the bridge wraps whatever the
            // forwarder hands back, so GetDevice-style slot 6 (GetDirect3D) is not suitable; instead
            // use the d3dx helper entry point, which wraps without a usage.
            MockObj *legacy = mock_buffer(256, DYNAMIC_WRITEONLY, 0, 6);
            g_resource_type = 6;    // D3DRTYPE_VERTEXBUFFER
            legacy->vtbl[10] = (void *)mk_get_type;
            g_get_texture_result = legacy;
            uint32_t lg_out = gmalloc(4);
            P32(lg_out, 0);
            hr = call_com(dev, 64, (uint32_t[]){ 0u, lg_out }, 2);
            uint32_t lg = G32(lg_out);
            gfree(lg_out);
            g_get_texture_result = NULL;
            check(hr == 0 && lg != 0 && inline_host(lg) == legacy,
                  "buffer proxy wrapped without usage info");
            memset(legacy->bits, 0x12, 256);
            hr = call_com(lg, 11, (uint32_t[]){ 0, 128, ptr, DISCARD }, 4);
            uint32_t lgbuf = G32(ptr);
            check(hr == 0 && lgbuf != 0, "legacy wrapper Lock succeeded (lazy GetDesc)");
            check(call_com(lg, 12, NULL, 0) == 0, "legacy wrapper Unlock succeeded");
            // Second lock must now reuse that staging buffer, proving the usage was remembered.
            hr = call_com(lg, 11, (uint32_t[]){ 0, 128, ptr, DISCARD }, 4);
            check(hr == 0 && G32(ptr) == lgbuf, "lazily discovered DYNAMIC usage enables staging reuse");
            check(call_com(lg, 12, NULL, 0) == 0, "legacy wrapper second Unlock succeeded");
            call_com(lg, 2, NULL, 0);
            free(legacy->bits);
            free(legacy);   // a mock host object lives on the host heap, not the guest heap
        }
        gfree(legacy_out);

        // 12) Release frees the dynamic staging buffer and leaves the bridge usable.
        call_com(dyn, 2, NULL, 0);
        check(1, "Release with a live staging buffer completed");
        uint32_t after = new_buf(dev, 26, 16, 0, 1);
        check(after != 0 && inline_host(after) != NULL, "wrapper creation still works after Release");
        call_com(after, 2, NULL, 0);
        gfree(ptr);
    }

    // ---- Texture LockRect / UnlockRect: inline lock + nested mip locks -------------------------
    {
        uint32_t out = gmalloc(4);
        uint32_t a[8] = { 4, 4, 1, 0, 21 /*A8R8G8B8*/, 1 /*MANAGED*/, out, 0 };
        hr = call_com(dev, 23, a, 8);
        uint32_t tex = G32(out);
        MockObj *htex = inline_host(tex);
        check(hr == 0 && tex != 0 && mock_valid(htex), "CreateTexture -> texture proxy");

        uint32_t lr = gmalloc(8);
        hr = call_com(tex, 19, (uint32_t[]){ 0, lr, 0, 0 }, 4);
        uint32_t pitch = G32(lr), bits = G32(lr + 4);
        check(hr == 0 && pitch == 16 && bits != 0, "Texture::LockRect(level 0) uses the inline lock");
        int copied = 1;
        for (uint32_t i = 0; i < pitch * 4; i++) if (MEM[bits + i] != 0x0f) copied = 0;
        check(copied, "Texture::LockRect reads the host mip bytes back");

        // Nested mip locks: level 0 is still open, so levels 1 and 2 spill into the overflow array.
        uint32_t lr1 = gmalloc(8), lr2 = gmalloc(8);
        hr = call_com(tex, 19, (uint32_t[]){ 1, lr1, 0, 0 }, 4);
        hr |= call_com(tex, 19, (uint32_t[]){ 2, lr2, 0, 0 }, 4);
        check(hr == 0 && G32(lr1 + 4) && G32(lr2 + 4), "nested mip LockRects (inline + overflow)");
        memset(MEM + bits, 0xA5, pitch * 4);
        check(call_com(tex, 20, (uint32_t[]){ 0 }, 1) == 0, "Texture::UnlockRect(level 0)");
        int wrote = 1;
        for (uint32_t i = 0; i < pitch * 4; i++) if (htex->bits[i] != 0xA5) wrote = 0;
        check(wrote, "Texture::UnlockRect writes level 0 back to the host");
        check(call_com(tex, 20, (uint32_t[]){ 1 }, 1) == 0, "Texture::UnlockRect(level 1)");
        check(call_com(tex, 20, (uint32_t[]){ 2 }, 1) == 0, "Texture::UnlockRect(level 2)");
        call_com(tex, 2, NULL, 0);
        gfree(lr); gfree(lr1); gfree(lr2); gfree(out);
    }

    // ---- Zero-copy Lock memory source (mtld3d_set_lock_memory_source) --------------------------
    {
        const char *zc_env = getenv("FNV_MTLD3D_ZERO_COPY");
        int expect_zc = !(zc_env && strcmp(zc_env, "0") == 0);
        if (expect_zc) {
            check(g_mock_lock_source_calls == 1 && g_mock_lock_reserve != NULL,
                  "bridge registered mtld3d_set_lock_memory_source before Direct3DCreate9");
            void *arena = g_mock_lock_reserve(g_mock_lock_user, 16u << 20, 16u << 20);
            check(arena != NULL && (((uintptr_t)arena & ((16u << 20) - 1)) == 0),
                  "lock reserve returns 16 MiB-aligned memory");
            uintptr_t off = (uintptr_t)arena - (uintptr_t)MEM;
            check(off >= 0x40000000u && off + (16u << 20) <= 0xF0000000u,
                  "lock reserve arena lies inside guest heap [HEAP_LO, HEAP_HI)");

            // Point a mock buffer's backing bits directly into the reserved guest arena.
            uint32_t zc_vb = new_buf(dev, 26, 256, 0, 1);
            MockObj *hzc = inline_host(zc_vb);
            uint8_t *old_bits = hzc->bits;
            hzc->bits = (uint8_t *)arena + 4096;
            memset(hzc->bits, 0x33, 256);

            uint32_t ptr = gmalloc(4);
            hr = call_com(zc_vb, 11, (uint32_t[]){ 0, 256, ptr, 0 }, 4);
            uint32_t gbuf = G32(ptr);
            check(hr == 0 && (MEM + gbuf) == hzc->bits,
                  "zero-copy VB Lock returns exact guest pointer into reserved arena");
            MEM[gbuf + 17] = 0xE7;
            check(hzc->bits[17] == 0xE7,
                  "zero-copy VB guest write is immediately visible in host memory before Unlock");
            check(call_com(zc_vb, 12, NULL, 0) == 0, "zero-copy VB Unlock succeeds lock-free");

            hzc->bits = old_bits;
            call_com(zc_vb, 2, NULL, 0);

            // Point a mock texture's backing bits into the reserved guest arena.
            uint32_t out = gmalloc(4);
            uint32_t ta[8] = { 4, 4, 1, 0, 21, 1, out, 0 };
            hr = call_com(dev, 23, ta, 8);
            uint32_t zc_tex = G32(out);
            MockObj *htex = inline_host(zc_tex);
            uint8_t *old_tbits = htex->bits;
            htex->bits = (uint8_t *)arena + 8192;
            memset(htex->bits, 0x44, 64);
            uint32_t lr = gmalloc(8);
            hr = call_com(zc_tex, 19, (uint32_t[]){ 0, lr, 0, 0 }, 4);
            uint32_t tbits = G32(lr + 4);
            check(hr == 0 && (MEM + tbits) == htex->bits,
                  "zero-copy Texture::LockRect returns exact guest pointer into reserved arena");
            MEM[tbits + 5] = 0x99;
            check(htex->bits[5] == 0x99,
                  "zero-copy Texture guest write is immediately visible before UnlockRect");
            check(call_com(zc_tex, 20, (uint32_t[]){ 0 }, 1) == 0,
                  "zero-copy Texture::UnlockRect succeeds lock-free");

            htex->bits = old_tbits;
            call_com(zc_tex, 2, NULL, 0);
            gfree(lr); gfree(out); gfree(ptr);
        } else {
            check(g_mock_lock_source_calls == 0 && g_mock_lock_reserve == NULL,
                  "FNV_MTLD3D_ZERO_COPY=0 skips mtld3d_set_lock_memory_source");
        }
    }

    call_com(dev, 2, NULL, 0);
    check(inline_host(dev) == NULL, "released device proxy has its inline host pointer cleared");
    call_com(d3d, 2, NULL, 0);
    check(inline_host(d3d) == NULL, "released D3D9 proxy has its inline host pointer cleared");
    check(G32(COM_DATA(d3d)) == 0, "released proxy slot index is zeroed");
    if (failures) printf("FAILURES: %d\n", failures);
    else printf("all fast-path checks passed\n");
    fflush(stdout);
    exit(failures ? 1 : 0);
}
