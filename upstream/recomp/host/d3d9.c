// Direct3D 9 runtime. Every interface is a guest COM object whose vtable comes from the generated
// layout table (gen/d3d9_methods.h); methods not overridden here return D3D_OK and pop correctly.
// Resources live in guest memory so Lock() hands the game real pointers; state lives in the device.
// The backend (null now, Metal in M3) consumes resources + state at draw/present time.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "com.h"
#include "FNVDisplay.h"
#include "d3d9_backend.h"
#include "gen/d3d9_methods.h"

__attribute__((weak)) int d3d9_mtld3d_active(void) { return 0; }
__attribute__((weak)) void d3d9_mtld3d_create9(CPU *c) { (void)c; }
__attribute__((weak)) void d3d9_mtld3d_create9_ex(CPU *c) { (void)c; }
__attribute__((weak)) uint32_t d3d9_mtld3d_create_texture(uint32_t dev, int cube, uint32_t w, uint32_t h, uint32_t levels, uint32_t usage, uint32_t fmt, uint32_t pool) {
    (void)dev; (void)cube; (void)w; (void)h; (void)levels; (void)usage; (void)fmt; (void)pool; return 0;
}
__attribute__((weak)) uint32_t d3d9_mtld3d_texture_level_data(uint32_t tex, uint32_t face, uint32_t level, uint32_t *pitch, uint32_t *size) {
    (void)tex; (void)face; (void)level; (void)pitch; (void)size; return 0;
}
__attribute__((weak)) void d3d9_mtld3d_texture_dirty(uint32_t tex) { (void)tex; }
__attribute__((weak)) int d3d9_mtld3d_surface_load(uint32_t s, const uint8_t *src, uint32_t src_fmt, uint32_t src_pitch, uint32_t w, uint32_t h) {
    (void)s; (void)src; (void)src_fmt; (void)src_pitch; (void)w; (void)h; return 0;
}
__attribute__((weak)) int d3d9_mtld3d_load_surface_from_surface(uint32_t dst, uint32_t drect, uint32_t src, uint32_t srect, uint32_t filter, uint32_t caller) {
    (void)dst; (void)drect; (void)src; (void)srect; (void)filter; (void)caller; return 0;
}

#define D3D_OK 0
#define D3DERR_NOTAVAILABLE 0x8876086Au
#define D3DERR_INVALIDCALL 0x8876086Cu
#define E_NOINTERFACE 0x80004002u
#define S_FALSE 1

static int trace_d3d(void) { static int t = -1; if (t < 0) t = getenv("FNV_TRACE_D3D") != NULL; return t; }

// ---- generic method tables -----------------------------------------------------------------------
static void ok0(CPU *c) { RET(c, 0, 1); }
static void ok1(CPU *c) { RET(c, 0, 2); }
static void ok2(CPU *c) { RET(c, 0, 3); }
static void ok3(CPU *c) { RET(c, 0, 4); }
static void ok4(CPU *c) { RET(c, 0, 5); }
static void ok5(CPU *c) { RET(c, 0, 6); }
static void ok6(CPU *c) { RET(c, 0, 7); }
static void ok7(CPU *c) { RET(c, 0, 8); }
static void ok8(CPU *c) { RET(c, 0, 9); }
static void ok9(CPU *c) { RET(c, 0, 10); }
static void ok10(CPU *c) { RET(c, 0, 11); }
static void ok11(CPU *c) { RET(c, 0, 12); }
static void ok12(CPU *c) { RET(c, 0, 13); }
static const ShimFn okn[] = {ok0, ok1, ok2, ok3, ok4, ok5, ok6, ok7, ok8, ok9, ok10, ok11, ok12};

typedef struct { const char *name; ShimFn fn; } Ov;
static uint32_t build_vtable(const char *iface, const char *const *names, const unsigned char *nargs, int n, const Ov *ov, int nov) {
    ComMethod m[160];
    for (int i = 0; i < n; i++) {
        m[i].name = names[i]; m[i].nargs = nargs[i]; m[i].fn = nargs[i] < 13 ? okn[nargs[i]] : NULL;
        for (int k = 0; k < nov; k++) if (!strcmp(ov[k].name, names[i])) m[i].fn = ov[k].fn;
    }
    return com_vtable(iface, m, n);
}
#define VT(iface, ovs) build_vtable(#iface, iface##_names, iface##_nargs, iface##_COUNT, ovs, (int)(sizeof ovs / sizeof *ovs))

// ---- common IUnknown / resource helpers ------------------------------------------------------------
// every object: [vtbl][ref][kind][device][...kind data]
enum { K_TEX = 1, K_CUBE, K_VOL, K_SURF, K_VB, K_IB, K_DECL, K_VS, K_PS, K_QUERY, K_SB, K_SWAP, K_VOLUME };
#define OBJ_KIND(o) G32((o) + 8)
#define OBJ_DEV(o) G32((o) + 12)
#define OBJ_F(o, i) ((o) + 16 + 4 * (i))           // kind-specific fields

static uint32_t vt_d3d, vt_dev, vt_tex, vt_cube, vt_voltex, vt_surf, vt_vb, vt_ib, vt_decl, vt_vs, vt_ps, vt_query, vt_sb, vt_swap, vt_volume;
static uint32_t the_device;

static uint32_t newobj(uint32_t vt, int kind, uint32_t dev, int nfields) {
    uint32_t o = gmalloc(16 + 4u * (uint32_t)nfields);
    P32(o, vt); P32(o + 4, 1); P32(o + 8, (uint32_t)kind); P32(o + 12, dev);
    return o;
}
static void addref(uint32_t o) { if (o) __atomic_fetch_add((uint32_t *)(void *)(MEM + o + 4), 1, __ATOMIC_RELAXED); }
static void Unk_QueryInterface(CPU *c) { addref(COM_THIS(c)); P32(ARG(c, 2), COM_THIS(c)); RET(c, 0, 3); }
static void Unk_AddRef(CPU *c) { addref(COM_THIS(c)); RET(c, G32(COM_THIS(c) + 4), 1); }
// Device bindings own real references. Released resources are freed a few frames later because
// draws already encoded may still read the guest object. Shaders and
// declarations are never freed â€” the pipeline cache is keyed by their addresses.
static void bury(uint32_t o);
static uint32_t release(uint32_t o) {
    if (!o) return 0;
    uint32_t *ref = (uint32_t *)(void *)(MEM + o + 4), r = __atomic_load_n(ref, __ATOMIC_RELAXED);
    do { if (!r) return 0; } while (!__atomic_compare_exchange_n(ref, &r, r-1, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED));
    if (r == 1) { d3d_backend_release(o); bury(o); }
    return r-1;
}
static void Unk_Release(CPU *c) { RET(c, release(COM_THIS(c)), 1); }
static void bind_resource(uint32_t *slot, uint32_t o) {
    uint32_t old = *slot;
    if (old == o) return;
    addref(o); *slot = o; release(old);
}
static void Res_GetDevice(CPU *c) { uint32_t d = OBJ_DEV(COM_THIS(c)); addref(d); P32(ARG(c, 1), d); RET(c, 0, 2); }
static void Res_GetPriority(CPU *c) { RET(c, 0, 1); }
static void Res_GetType(CPU *c) {
    int k = (int)OBJ_KIND(COM_THIS(c));
    RET(c, k == K_SURF ? 1 : k == K_VOLUME ? 2 : k == K_TEX ? 3 : k == K_VOL ? 4 : k == K_CUBE ? 5 : k == K_VB ? 6 : 7, 1);
}

// ---- formats -------------------------------------------------------------------------------------
#define FOURCC(a, b, c_, d) ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c_) << 16) | ((uint32_t)(d) << 24))
int d3d_fmt_block(uint32_t f) {     // bytes per 4x4 block for compressed formats, else 0
    if (f == FOURCC('D', 'X', 'T', '1') || f == FOURCC('A', 'T', 'I', '1')) return 8;
    if (f == FOURCC('D', 'X', 'T', '2') || f == FOURCC('D', 'X', 'T', '3') || f == FOURCC('D', 'X', 'T', '4') ||
        f == FOURCC('D', 'X', 'T', '5') || f == FOURCC('A', 'T', 'I', '2')) return 16;
    return 0;
}
int d3d_fmt_bpp(uint32_t f) {       // bytes per pixel for uncompressed formats
    switch (f) {
    case 20: return 3;                                   // R8G8B8
    case 21: case 22: case 32: case 33: case 34: case 35: case 31: case 77: case 75: case 71: case 114: case 112:
    case 63: case 62: case 65: case 67: return 4;
    case 23: case 24: case 25: case 26: case 29: case 30: case 51: case 60: case 80: case 70: case 81: case 111:
    case 41: return 2;
    case 28: case 50: case 52: return 1;
    case 36: case 113: case 115: case 64: return 8;
    case 116: return 16;
    }
    if (f == FOURCC('I', 'N', 'T', 'Z')) return 4;
    if (f == FOURCC('N', 'U', 'L', 'L')) return 4;
    return 4;
}
static void level_layout(uint32_t fmt, uint32_t w, uint32_t h, uint32_t *pitch, uint32_t *size) {
    int blk = d3d_fmt_block(fmt);
    if (blk) { uint32_t bw = (w + 3) / 4, bh = (h + 3) / 4; *pitch = bw * (uint32_t)blk; *size = *pitch * bh; }
    else { *pitch = w * (uint32_t)d3d_fmt_bpp(fmt); *size = *pitch * h; }
}

// ---- surfaces ------------------------------------------------------------------------------------
// fields: 0 width, 1 height, 2 format, 3 usage, 4 pool, 5 data, 6 pitch, 7 container, 8 msaa, 9 level/face
enum { S_W, S_H, S_FMT, S_USAGE, S_POOL, S_DATA, S_PITCH, S_CONT, S_MS, S_LEVEL, S_DIRTY, S_HOST, S_LOCKS, S_EVICT, S_NF };

// ---- surface data eviction ------------------------------------------------------------------------
// Real D3D keeps texture contents in VRAM, outside the 32-bit address space. Here a surface's bytes
// live in guest memory only while something holds a pointer to them (LockRect..UnlockRect, d3dx
// fills, UpdateSurface): the first pin allocates them (zeroed), the last unpin moves them to host
// memory (S_EVICT = slot + 1, S_DATA = 0), and the backend uploads from wherever they are.
#include <pthread.h>
static pthread_mutex_t ev_lk = PTHREAD_MUTEX_INITIALIZER;
static struct { void *p; uint32_t n; } *ev_tab; static uint32_t ev_cap, ev_free_head;   // free list through n
static uint64_t ev_bytes, ev_count;
static void level_layout(uint32_t fmt, uint32_t w, uint32_t h, uint32_t *pitch, uint32_t *size);
static void surf_restore_locked(uint32_t s) {
    uint32_t e = G32(OBJ_F(s, S_EVICT));
    if (!e) {
        if (!G32(OBJ_F(s, S_DATA))) {                // never written: allocate on first use
            uint32_t pitch, sz; level_layout(G32(OBJ_F(s, S_FMT)), G32(OBJ_F(s, S_W)), G32(OBJ_F(s, S_H)), &pitch, &sz);
            P32(OBJ_F(s, S_DATA), gmalloc(sz ? sz : 4));
        }
        return;
    }
    uint32_t n = ev_tab[e - 1].n, d = gmalloc(n ? n : 4);
    memcpy(MEM + d, ev_tab[e - 1].p, n);
    free(ev_tab[e - 1].p); ev_tab[e - 1].p = NULL; ev_tab[e - 1].n = ev_free_head; ev_free_head = e;
    ev_bytes -= n; ev_count--;
    P32(OBJ_F(s, S_DATA), d); P32(OBJ_F(s, S_EVICT), 0);
}
static uint32_t surf_pin(uint32_t s) {
    pthread_mutex_lock(&ev_lk);
    surf_restore_locked(s);
    P32(OBJ_F(s, S_LOCKS), G32(OBJ_F(s, S_LOCKS)) + 1);
    uint32_t d = G32(OBJ_F(s, S_DATA));
    pthread_mutex_unlock(&ev_lk);
    return d;
}
static void surf_evict_locked(uint32_t s);
static void surf_unpin(uint32_t s) {
    pthread_mutex_lock(&ev_lk);
    uint32_t l = G32(OBJ_F(s, S_LOCKS)); if (l) P32(OBJ_F(s, S_LOCKS), l - 1);
    if (l <= 1) surf_evict_locked(s);
    pthread_mutex_unlock(&ev_lk);
}
static void surf_evict_locked(uint32_t s) {
    uint32_t d = G32(OBJ_F(s, S_DATA)), n = d ? gsize(d) : 0;
    if (d && n >= 4096 && !G32(OBJ_F(s, S_LOCKS)) && !G32(OBJ_F(s, S_EVICT))) {
        uint32_t e = ev_free_head;
        if (e) ev_free_head = ev_tab[e - 1].n;
        else {
            if (ev_cap % 4096 == 0) ev_tab = realloc(ev_tab, sizeof *ev_tab * (ev_cap + 4096));
            e = ++ev_cap;
        }
        ev_tab[e - 1].p = malloc(n); ev_tab[e - 1].n = n;
        memcpy(ev_tab[e - 1].p, MEM + d, n);
        gfree(d); ev_bytes += n; ev_count++;
        P32(OBJ_F(s, S_DATA), 0); P32(OBJ_F(s, S_EVICT), e);
    }
}
// backend: the bytes of a surface wherever they live (NULL: never written); holds the residency lock
// until d3d_surf_end, so a concurrent pin cannot free the host copy mid-upload
const uint8_t *d3d_surf_begin(uint32_t s) {
    pthread_mutex_lock(&ev_lk);
    uint32_t e = G32(OBJ_F(s, S_EVICT)), d = G32(OBJ_F(s, S_DATA));
    return e ? (const uint8_t *)ev_tab[e - 1].p : d ? MEM + d : NULL;
}
void d3d_surf_end(void) { pthread_mutex_unlock(&ev_lk); }
uint8_t *d3d_surf_write_begin(uint32_t s, uint32_t *pitch, uint32_t *size) {
    if (!s || OBJ_KIND(s) != K_SURF) return NULL;
    uint32_t d = surf_pin(s);
    if (pitch) *pitch = G32(OBJ_F(s, S_PITCH));
    if (size) *size = d ? gsize(d) : 0;
    return d ? MEM + d : NULL;
}
void d3d_surf_write_end(uint32_t s) {
    if (!s || OBJ_KIND(s) != K_SURF) return;
    surf_unpin(s);
}
static void surf_drop_evicted(uint32_t s) {          // free: discard a host copy
    pthread_mutex_lock(&ev_lk);
    uint32_t e = G32(OBJ_F(s, S_EVICT));
    if (e) { ev_bytes -= ev_tab[e - 1].n; ev_count--; free(ev_tab[e - 1].p); ev_tab[e - 1].p = NULL; ev_tab[e - 1].n = ev_free_head; ev_free_head = e; P32(OBJ_F(s, S_EVICT), 0); }
    pthread_mutex_unlock(&ev_lk);
}
static uint64_t d3d_surf_bytes, d3d_surf_live, d3d_buf_bytes, d3d_buf_live;   // accounting
static uint32_t new_surface(uint32_t dev, uint32_t w, uint32_t h, uint32_t fmt, uint32_t usage, uint32_t pool, uint32_t ms,
                            uint32_t container, uint32_t data, uint32_t pitch) {
    uint32_t s = newobj(vt_surf, K_SURF, dev, S_NF);
    uint32_t sz = 0;
    if (!data) { level_layout(fmt, w, h, &pitch, &sz); d3d_surf_bytes += sz; d3d_surf_live++; }   // bytes allocated on first pin
    P32(OBJ_F(s, S_W), w); P32(OBJ_F(s, S_H), h); P32(OBJ_F(s, S_FMT), fmt); P32(OBJ_F(s, S_USAGE), usage);
    P32(OBJ_F(s, S_POOL), pool); P32(OBJ_F(s, S_DATA), data); P32(OBJ_F(s, S_PITCH), pitch);
    P32(OBJ_F(s, S_CONT), container); P32(OBJ_F(s, S_MS), ms);
    d3d_backend_created(s);
    return s;
}
static void Surf_GetDesc(CPU *c) {
    uint32_t s = COM_THIS(c), d = ARG(c, 1);
    P32(d, G32(OBJ_F(s, S_FMT))); P32(d + 4, 1); P32(d + 8, G32(OBJ_F(s, S_USAGE))); P32(d + 12, G32(OBJ_F(s, S_POOL)));
    P32(d + 16, G32(OBJ_F(s, S_MS))); P32(d + 20, 0); P32(d + 24, G32(OBJ_F(s, S_W))); P32(d + 28, G32(OBJ_F(s, S_H)));
    RET(c, 0, 2);
}
static void Surf_LockRect(CPU *c) {
    uint32_t s = COM_THIS(c), lr = ARG(c, 1), rect = ARG(c, 2);
    uint32_t data = surf_pin(s), pitch = G32(OBJ_F(s, S_PITCH)), fmt = G32(OBJ_F(s, S_FMT));
    if (rect) {
        uint32_t x = G32(rect), y = G32(rect + 4); int blk = d3d_fmt_block(fmt);
        data += blk ? (y / 4) * pitch + (x / 4) * (uint32_t)blk : y * pitch + x * (uint32_t)d3d_fmt_bpp(fmt);
    }
    P32(lr, pitch); P32(lr + 4, data);
    RET(c, 0, 4);
}
static void Surf_UnlockRect(CPU *c) { surf_unpin(COM_THIS(c)); d3d_backend_dirty(COM_THIS(c)); RET(c, 0, 1); }
static void Surf_GetContainer(CPU *c) {
    uint32_t cont = G32(OBJ_F(COM_THIS(c), S_CONT));
    if (!cont) { P32(ARG(c, 2), 0); RET(c, E_NOINTERFACE, 3); return; }
    addref(cont); P32(ARG(c, 2), cont); RET(c, 0, 3);
}
static void Surf_GetDC(CPU *c) { P32(ARG(c, 1), 0); RET(c, D3DERR_INVALIDCALL, 2); }
static const Ov surf_ov[] = {
    {"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release}, {"GetDevice", Res_GetDevice},
    {"GetPriority", Res_GetPriority}, {"GetType", Res_GetType}, {"GetDesc", Surf_GetDesc}, {"LockRect", Surf_LockRect},
    {"UnlockRect", Surf_UnlockRect}, {"GetContainer", Surf_GetContainer}, {"GetDC", Surf_GetDC},
};

// ---- textures (2D, cube) -------------------------------------------------------------------------
// fields: 0 width, 1 height/edge, 2 levels, 3 format, 4 usage, 5 pool, 6 surfaces array ptr (levels*faces)
enum { T_W, T_H, T_LEVELS, T_FMT, T_USAGE, T_POOL, T_SURFS, T_FACES, T_LOD, T_DIRTY, T_HOST, T_NF };
void d3d9_texture_check(uint32_t tex,uint32_t caller,const char *stage);
extern D3DState g_d3d;
static uint32_t new_texture(uint32_t dev, int kind, uint32_t w, uint32_t h, uint32_t levels, uint32_t usage, uint32_t fmt, uint32_t pool) {
    if (!w) w = g_d3d.width ? g_d3d.width : 1;
    if (!h) h = g_d3d.height ? g_d3d.height : 1;
    uint32_t faces = kind == K_CUBE ? 6 : 1;
    if (!levels) { levels = 1; uint32_t m = w > h ? w : h; while (m > 1) { m >>= 1; levels++; } }
    if (usage & 0x400) levels = 1;              // D3DUSAGE_AUTOGENMIPMAP exposes one level
    uint32_t t = newobj(kind == K_CUBE ? vt_cube : vt_tex, kind, dev, T_NF);
    P32(OBJ_F(t, T_W), w); P32(OBJ_F(t, T_H), h); P32(OBJ_F(t, T_LEVELS), levels); P32(OBJ_F(t, T_FMT), fmt);
    P32(OBJ_F(t, T_USAGE), usage); P32(OBJ_F(t, T_POOL), pool); P32(OBJ_F(t, T_FACES), faces);
    uint32_t arr = gmalloc(4 * levels * faces);
    for (uint32_t f = 0; f < faces; f++)
        for (uint32_t l = 0; l < levels; l++) {
            uint32_t lw = w >> l ? w >> l : 1, lh = h >> l ? h >> l : 1;
            uint32_t s = new_surface(dev, lw, lh, fmt, usage, pool, 0, t, 0, 0);
            P32(OBJ_F(s, S_LEVEL), l | (f << 16));
            P32(arr + 4 * (f * levels + l), s);
        }
    P32(OBJ_F(t, T_SURFS), arr);
    d3d9_texture_check(t,0,"created");
    d3d_backend_created(t);
    return t;
}
void d3d9_texture_check(uint32_t t,uint32_t caller,const char *stage){
    if (d3d9_mtld3d_active()) return;
    const char *why=NULL;uint32_t bad=t,kind=OBJ_KIND(t),w=G32(OBJ_F(t,T_W)),h=G32(OBJ_F(t,T_H));
    uint32_t levels=G32(OBJ_F(t,T_LEVELS)),faces=G32(OBJ_F(t,T_FACES)),arr=G32(OBJ_F(t,T_SURFS)),fmt=G32(OBJ_F(t,T_FMT));
    if(gsize(t)<16+4*T_NF || (kind!=K_TEX&&kind!=K_CUBE)||G32(t)!=(kind==K_CUBE?vt_cube:vt_tex))why="texture-identity";
    else if(!w||!h||w>8192||h>8192||!levels||levels>14||faces!=(kind==K_CUBE?6u:1u))why="texture-geometry";
    else if(!arr||gsize(arr)<4*levels*faces)why="surface-array";
    else for(uint32_t f=0;!why&&f<faces;f++)for(uint32_t l=0;!why&&l<levels;l++){
        uint32_t s=G32(arr+4*(f*levels+l));bad=s;
        if(!s||gsize(s)<16+4*S_NF||OBJ_KIND(s)!=K_SURF||G32(s)!=vt_surf||G32(OBJ_F(s,S_CONT))!=t||
           G32(OBJ_F(s,S_W))!=(w>>l?w>>l:1)||G32(OBJ_F(s,S_H))!=(h>>l?h>>l:1)||G32(OBJ_F(s,S_FMT))!=fmt)why="surface-identity";
    }
    if(why){fprintf(stderr,"[resource-corruption] reason=%s stage=%s tex=%#x bad=%#x caller=%#x kind=%u vt=%#x expected_tex_vt=%#x surface_vt=%#x w=%u h=%u levels=%u faces=%u array=%#x fmt=%#x\n",why,stage,t,bad,caller,kind,G32(t),vt_tex,vt_surf,w,h,levels,faces,arr,fmt);fflush(stderr);abort();}
}
static uint32_t tex_surf(uint32_t t, uint32_t face, uint32_t level) {
    uint32_t levels = G32(OBJ_F(t, T_LEVELS));
    if (level >= levels) return 0;
    return G32(G32(OBJ_F(t, T_SURFS)) + 4 * (face * levels + level));
}
static void Tex_GetLevelCount(CPU *c) { RET(c, G32(OBJ_F(COM_THIS(c), T_LEVELS)), 1); }
static void Tex_SetLOD(CPU *c) { uint32_t o = G32(OBJ_F(COM_THIS(c), T_LOD)); P32(OBJ_F(COM_THIS(c), T_LOD), ARG(c, 1)); RET(c, o, 2); }
static void Tex_GetLOD(CPU *c) { RET(c, G32(OBJ_F(COM_THIS(c), T_LOD)), 1); }
static void Tex_GetLevelDesc(CPU *c) {
    uint32_t s = tex_surf(COM_THIS(c), 0, ARG(c, 1));
    if (!s) { RET(c, D3DERR_INVALIDCALL, 3); return; }
    uint32_t d = ARG(c, 2);
    P32(d, G32(OBJ_F(s, S_FMT))); P32(d + 4, 1); P32(d + 8, G32(OBJ_F(s, S_USAGE))); P32(d + 12, G32(OBJ_F(s, S_POOL)));
    P32(d + 16, 0); P32(d + 20, 0); P32(d + 24, G32(OBJ_F(s, S_W))); P32(d + 28, G32(OBJ_F(s, S_H)));
    RET(c, 0, 3);
}
static void Tex_GetSurfaceLevel(CPU *c) {
    uint32_t s = tex_surf(COM_THIS(c), 0, ARG(c, 1));
    if (!s) { RET(c, D3DERR_INVALIDCALL, 3); return; }
    addref(s); P32(ARG(c, 2), s); RET(c, 0, 3);
}
static void lock_level(CPU *c, uint32_t s, uint32_t lr, uint32_t rect) {
    uint32_t data = surf_pin(s), pitch = G32(OBJ_F(s, S_PITCH)), fmt = G32(OBJ_F(s, S_FMT));
    if (rect) { uint32_t x = G32(rect), y = G32(rect + 4); int blk = d3d_fmt_block(fmt);
        data += blk ? (y / 4) * pitch + (x / 4) * (uint32_t)blk : y * pitch + x * (uint32_t)d3d_fmt_bpp(fmt); }
    P32(lr, pitch); P32(lr + 4, data);
    (void)c;
}
static void Tex_LockRect(CPU *c) {
    uint32_t s = tex_surf(COM_THIS(c), 0, ARG(c, 1));
    if (!s) { RET(c, D3DERR_INVALIDCALL, 5); return; }
    lock_level(c, s, ARG(c, 2), ARG(c, 3)); RET(c, 0, 5);
}
static void Tex_UnlockRect(CPU *c) { uint32_t s = tex_surf(COM_THIS(c), 0, ARG(c, 1)); if (s) { surf_unpin(s); d3d_backend_dirty(s); } RET(c, 0, 2); }
static void Cube_GetCubeMapSurface(CPU *c) {
    uint32_t s = tex_surf(COM_THIS(c), ARG(c, 1), ARG(c, 2));
    if (!s) { RET(c, D3DERR_INVALIDCALL, 4); return; }
    addref(s); P32(ARG(c, 3), s); RET(c, 0, 4);
}
static void Cube_LockRect(CPU *c) {
    uint32_t s = tex_surf(COM_THIS(c), ARG(c, 1), ARG(c, 2));
    if (!s) { RET(c, D3DERR_INVALIDCALL, 6); return; }
    lock_level(c, s, ARG(c, 3), ARG(c, 4)); RET(c, 0, 6);
}
static void Cube_UnlockRect(CPU *c) { uint32_t s = tex_surf(COM_THIS(c), ARG(c, 1), ARG(c, 2)); if (s) { surf_unpin(s); d3d_backend_dirty(s); } RET(c, 0, 3); }
static void Tex_GetAutoGen(CPU *c) { RET(c, 2 /* D3DTEXF_LINEAR */, 1); }
static const Ov tex_ov[] = {
    {"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release}, {"GetDevice", Res_GetDevice},
    {"GetPriority", Res_GetPriority}, {"GetType", Res_GetType}, {"SetLOD", Tex_SetLOD}, {"GetLOD", Tex_GetLOD},
    {"GetLevelCount", Tex_GetLevelCount}, {"GetAutoGenFilterType", Tex_GetAutoGen}, {"GetLevelDesc", Tex_GetLevelDesc},
    {"GetSurfaceLevel", Tex_GetSurfaceLevel}, {"LockRect", Tex_LockRect}, {"UnlockRect", Tex_UnlockRect},
};
static const Ov cube_ov[] = {
    {"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release}, {"GetDevice", Res_GetDevice},
    {"GetPriority", Res_GetPriority}, {"GetType", Res_GetType}, {"SetLOD", Tex_SetLOD}, {"GetLOD", Tex_GetLOD},
    {"GetLevelCount", Tex_GetLevelCount}, {"GetAutoGenFilterType", Tex_GetAutoGen}, {"GetLevelDesc", Tex_GetLevelDesc},
    {"GetCubeMapSurface", Cube_GetCubeMapSurface}, {"LockRect", Cube_LockRect}, {"UnlockRect", Cube_UnlockRect},
};

// ---- vertex / index buffers ------------------------------------------------------------------------
enum { B_LEN, B_USAGE, B_FMT, B_POOL, B_DATA, B_HOST, B_DIRTY, B_UPS, B_NF };   // HOST/DIRTY/UPS: backend-owned
static uint32_t new_buffer(uint32_t dev, int kind, uint32_t len, uint32_t usage, uint32_t fmt, uint32_t pool) {
    uint32_t b = newobj(kind == K_VB ? vt_vb : vt_ib, kind, dev, B_NF);
    P32(OBJ_F(b, B_LEN), len); P32(OBJ_F(b, B_USAGE), usage); P32(OBJ_F(b, B_FMT), fmt); P32(OBJ_F(b, B_POOL), pool);
    P32(OBJ_F(b, B_DATA), gmalloc(len ? len : 4)); d3d_buf_bytes += len; d3d_buf_live++;
    d3d_backend_created(b);
    return b;
}
static void Buf_Lock(CPU *c) { uint32_t b = COM_THIS(c); P32(ARG(c, 3), G32(OBJ_F(b, B_DATA)) + ARG(c, 1)); RET(c, 0, 5); }
static void Buf_Unlock(CPU *c) { d3d_backend_dirty(COM_THIS(c)); RET(c, 0, 1); }
static void Buf_GetDesc(CPU *c) {
    uint32_t b = COM_THIS(c), d = ARG(c, 1);
    int vb = OBJ_KIND(b) == K_VB;
    P32(d, vb ? 100 : G32(OBJ_F(b, B_FMT))); P32(d + 4, vb ? 6 : 7); P32(d + 8, G32(OBJ_F(b, B_USAGE)));
    P32(d + 12, G32(OBJ_F(b, B_POOL))); P32(d + 16, G32(OBJ_F(b, B_LEN))); if (vb) P32(d + 20, G32(OBJ_F(b, B_FMT)));
    RET(c, 0, 2);
}
static const Ov buf_ov[] = {
    {"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release}, {"GetDevice", Res_GetDevice},
    {"GetPriority", Res_GetPriority}, {"GetType", Res_GetType}, {"Lock", Buf_Lock}, {"Unlock", Buf_Unlock}, {"GetDesc", Buf_GetDesc},
};

// ---- shaders, declarations, queries, state blocks, swap chain --------------------------------------
static uint32_t copy_tokens(uint32_t src, uint32_t *ntok) {     // shader bytecode ends with 0x0000FFFF
    uint32_t n = 0; while (G32(src + 4 * n) != 0x0000FFFFu && n < (1u << 20)) n++;
    n++;
    uint32_t dst = gmalloc(4 * n); memcpy(MEM + dst, MEM + src, 4 * n);
    *ntok = n; return dst;
}
static void Shader_GetFunction(CPU *c) {
    uint32_t o = COM_THIS(c), n = G32(OBJ_F(o, 1)), buf = ARG(c, 1);
    if (buf) memcpy(MEM + buf, MEM + G32(OBJ_F(o, 0)), 4 * n);
    P32(ARG(c, 2), 4 * n); RET(c, 0, 3);
}
static const Ov shader_ov[] = {{"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
                               {"GetDevice", Res_GetDevice}, {"GetFunction", Shader_GetFunction}};
static void Decl_GetDeclaration(CPU *c) {
    uint32_t o = COM_THIS(c), n = G32(OBJ_F(o, 1)), buf = ARG(c, 1);
    if (buf) memcpy(MEM + buf, MEM + G32(OBJ_F(o, 0)), 8 * n);
    P32(ARG(c, 2), n); RET(c, 0, 3);
}
static const Ov decl_ov[] = {{"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
                             {"GetDevice", Res_GetDevice}, {"GetDeclaration", Decl_GetDeclaration}};
static void Query_GetType(CPU *c) { RET(c, G32(OBJ_F(COM_THIS(c), 0)), 1); }
static void Query_GetDataSize(CPU *c) { uint32_t t = G32(OBJ_F(COM_THIS(c), 0)); RET(c, t == 9 ? 4 : t == 8 ? 4 : 4, 1); }
static void Query_Issue(CPU *c) {
    uint32_t q = COM_THIS(c), t = G32(OBJ_F(q, 0)), flags = ARG(c, 1);
    d3d_backend_query_issue(&g_d3d, q, t, flags);
    RET(c, 0, 2);
}
static void Query_GetData(CPU *c) {
    uint32_t q = COM_THIS(c), t = G32(OBJ_F(q, 0)), out = ARG(c, 1), n = ARG(c, 2), flags = ARG(c, 3);
    uint32_t val = 0;
    int rc = d3d_backend_query_getdata(&g_d3d, q, t, &val, flags);
    if (rc == 0 && out && n >= 4) P32(out, val);
    RET(c, rc == 0 ? D3D_OK : S_FALSE, 4);
}
static const Ov query_ov[] = {{"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
                              {"GetDevice", Res_GetDevice}, {"GetType", Query_GetType}, {"GetDataSize", Query_GetDataSize},
                              {"Issue", Query_Issue}, {"GetData", Query_GetData}};
static const Ov sb_ov[] = {{"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
                           {"GetDevice", Res_GetDevice}};

// ---- the device ------------------------------------------------------------------------------------
D3DState g_d3d;          // the one device's state (FNV creates a single device)

#include <pthread.h>
#define GRAVE_N 65536
static pthread_mutex_t grave_lk = PTHREAD_MUTEX_INITIALIZER;
static struct { uint32_t o; uint64_t frame; } grave[GRAVE_N];
static int ngrave;
static uint64_t grave_freed;
static void bury_locked(uint32_t o) {
    int k = (int)OBJ_KIND(o);
    if (k != K_TEX && k != K_CUBE && k != K_SURF && k != K_VB && k != K_IB && k != K_QUERY) return;
    if (k == K_SURF && G32(OBJ_F(o, S_CONT))) return;           // owned by a live texture
    if (ngrave < GRAVE_N) { grave[ngrave].o = o; grave[ngrave].frame = g_d3d.frames; ngrave++; }
}
static void bury(uint32_t o) { pthread_mutex_lock(&grave_lk); bury_locked(o); pthread_mutex_unlock(&grave_lk); }
static int is_bound(uint32_t o) {
    for (int i = 0; i < 32; i++) if (g_d3d.tex[i] == o) return 1;
    for (int i = 0; i < 16; i++) if (g_d3d.stream[i] == o) return 1;
    for (int i = 0; i < 4; i++) if (g_d3d.rt[i] == o) return 1;
    return g_d3d.indices == o || g_d3d.ds == o || g_d3d.backbuffer == o;
}
static void free_obj(uint32_t o) {
    int k = (int)OBJ_KIND(o);
    if (k == K_TEX || k == K_CUBE) {
        uint32_t arr = G32(OBJ_F(o, T_SURFS)), n = G32(OBJ_F(o, T_LEVELS)) * G32(OBJ_F(o, T_FACES));
        for (uint32_t i = 0; arr && i < n; i++) {
            uint32_t s = G32(arr + 4 * i);
            if (!s) continue;
            P32(OBJ_F(s, S_CONT), 0);                            // the texture's reference on its levels
            uint32_t r = G32(s + 4); if (r) r--; P32(s + 4, r);
            if (!r) { d3d_backend_release(s); bury_locked(s); }    // a level the game still holds stays alive
        }
        if (arr) gfree(arr);
    } else if (k == K_SURF) {
        d3d_surf_live--;
        surf_drop_evicted(o);
        if (G32(OBJ_F(o, S_DATA))) { d3d_surf_bytes -= gsize(G32(OBJ_F(o, S_DATA))); gfree(G32(OBJ_F(o, S_DATA))); }
    } else if (k == K_VB || k == K_IB) {
        if (G32(OBJ_F(o, B_DATA))) { d3d_buf_bytes -= G32(OBJ_F(o, B_LEN)); d3d_buf_live--; gfree(G32(OBJ_F(o, B_DATA))); }
    }
    P32(o + 8, 0);                                                 // kind 0: a stale pointer can't pass for a resource
    gfree(o);
    grave_freed++;
}
static void reap(void) {                                           // called once per Present
    pthread_mutex_lock(&grave_lk);
    // compacting in place; free_obj may append texture levels, which this loop then keeps (too young)
    int w = 0;
    for (int i = 0; i < ngrave; i++) {
        uint32_t o = grave[i].o;
        if (G32(o + 4) != 0) continue;                               // resurrected by an AddRef: not ours
        if (grave[i].frame + 3 <= g_d3d.frames && !is_bound(o)) free_obj(o);
        else grave[w++] = grave[i];
    }
    ngrave = w;
    if (g_d3d.frames % 3000 == 0)
        fprintf(stderr, "[d3d] surfaces %llu live (%llu evicted to host: %llu MB), buffers %llu live / %llu MB, freed %llu objects, %d waiting\n",
                (unsigned long long)d3d_surf_live, (unsigned long long)ev_count, (unsigned long long)(ev_bytes >> 20),
                (unsigned long long)d3d_buf_live, (unsigned long long)(d3d_buf_bytes >> 20), (unsigned long long)grave_freed, ngrave);
    pthread_mutex_unlock(&grave_lk);
}

static void Swap_GetBackBuffer(CPU *c) { uint32_t s = g_d3d.backbuffer; addref(s); P32(ARG(c, 3), s); RET(c, 0, 4); }
static void Swap_GetPresentParameters(CPU *c) { memcpy(MEM + ARG(c, 1), g_d3d.pp, 56); RET(c, 0, 2); }
#ifdef FNV_GAME_SKYRIM
// Dynamic Skyrim LE Havok Fix: locates INISettingCollection Setting structs for
// "fMaxTime:Havok" and "fMaxTimeComplex:Havok" in guest memory via PE sections and
// updates them per frame at any frame rate (60 FPS included, where the game's own 1/60
// limit leaves no slack so a frame slightly over 16.67 ms costs a second Havok step).
// Set FNV_NO_HAVOK_FIX=1 to disable.
// Non-static so d3d9_mtld3d.c's after_present_hooks() can drive it too (legacy submits from
// present_guest(), mtld3d from its own Present/SwapChain present paths).
static uint32_t skyrim_find_cstr(uint32_t start, uint32_t size, const char *needle, size_t nlen) {
    if (size < nlen) return 0;
    const uint8_t *base = MEM + start;
    // TESV.exe 1.9.32.0.8 stores these INI names upper-cased ("fMaxTime:HAVOK"), so fold ASCII
    // letters with |0x20 and require the needle's trailing NUL to match, exactly like
    // rt_tf_find_str() in rt_dispatch.c.
    for (uint32_t i = 0; i + nlen <= size; i++) {
        if ((base[i] | 0x20u) != (uint8_t)(needle[0] | 0x20)) continue;
        size_t k = 1;
        while (k < nlen && (base[i + k] | 0x20u) == (uint8_t)(needle[k] | 0x20)) k++;
        if (k == nlen && base[i + nlen - 1] == 0u) return start + i;
    }
    return 0;
}
void skyrim_havok_tick(void) {
    static int disabled = -1;
    if (disabled < 0) {
        const char *env = getenv("FNV_NO_HAVOK_FIX");
        disabled = (env && env[0] && env[0] != '0');
    }
    if (disabled) return;

    static int init = 0;
    static uint32_t addr_maxtime = 0, addr_complex = 0;
    static uint64_t last_ns = 0;
    if (!init) {
        init = 1;
        const uint32_t ib = 0x00400000u;
        if (MEM[ib] == 'M' && MEM[ib + 1] == 'Z') {
            uint32_t pe_off = G32(ib + 0x3cu);
            if (pe_off < 0x1000u && G32(ib + pe_off) == 0x00004550u) {
                uint16_t nsec = (uint16_t)(MEM[ib + pe_off + 6] | ((uint16_t)MEM[ib + pe_off + 7] << 8));
                uint16_t opt_sz = (uint16_t)(MEM[ib + pe_off + 20] | ((uint16_t)MEM[ib + pe_off + 21] << 8));
                uint32_t img_sz = G32(ib + pe_off + 80);
                uint32_t img_end = ib + img_sz;
                uint32_t sec_tab = ib + pe_off + 24u + opt_sz;
                uint32_t va_mt_str = 0, va_cx_str = 0;
                for (uint16_t s = 0; s < nsec && s < 32; s++) {
                    uint32_t sh = sec_tab + 40u * s;
                    uint32_t vsz = G32(sh + 8), rva = G32(sh + 12);
                    if (!vsz || rva + vsz > img_sz) continue;
                    if (!va_mt_str) va_mt_str = skyrim_find_cstr(ib + rva, vsz, "fMaxTime:HAVOK", 15);
                    if (!va_cx_str) va_cx_str = skyrim_find_cstr(ib + rva, vsz, "fMaxTimeComplex:HAVOK", 22);
                }
                for (uint16_t s = 0; s < nsec && s < 32 && (va_mt_str || va_cx_str); s++) {
                    uint32_t sh = sec_tab + 40u * s;
                    uint32_t vsz = G32(sh + 8), rva = G32(sh + 12), ch = G32(sh + 36);
                    if (!(ch & 0x80000000u) || vsz < 12 || rva + vsz > img_sz) continue;
                    uint32_t lo = ib + rva, hi = lo + vsz - 12u;
                    for (uint32_t a = (lo + 3u) & ~3u; a <= hi; a += 4u) {
                        uint32_t nptr = G32(a + 8u);
                        if (nptr != va_mt_str && nptr != va_cx_str) continue;
                        uint32_t vt = G32(a);
                        if (vt < ib || vt >= img_end) continue;
                        float fv = 0.0f;
                        memcpy(&fv, MEM + a + 4u, 4);
                        if (!(fv > 0.0005f && fv < 0.25f)) continue;
                        if (nptr == va_mt_str && !addr_maxtime) addr_maxtime = a + 4u;
                        if (nptr == va_cx_str && !addr_complex) addr_complex = a + 4u;
                    }
                }
            }
        }
        if (addr_maxtime) {
            float d1 = 0.0f, d2 = 0.0f;
            memcpy(&d1, MEM + addr_maxtime, 4);
            if (addr_complex) memcpy(&d2, MEM + addr_complex, 4);
            fprintf(stderr, "[havokfix] Skyrim dynamic Havok Fix active (fMaxTime=%#x default=%.6f, fMaxTimeComplex=%#x default=%.6f)\n",
                    addr_maxtime, d1, addr_complex, d2);
        } else {
            fprintf(stderr, "[havokfix] fMaxTime:HAVOK setting not found in guest image\n");
        }
    }
    if (!addr_maxtime) return;

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (last_ns != 0 && now_ns > last_ns) {
        double dt = (double)(now_ns - last_ns) / 1e9;
        // Havok truncates accumulated_dt / fMaxTime, so keep fMaxTime a hair below the frame delta
        // (0.995, same factor as rt_dispatch.c for Fallout & Oblivion) to guarantee one step/frame.
        double step = dt * 0.995;
        const double min_step = 1.0 / 300.0;
        const double max_step = 1.0 / 60.0;
        if (step < min_step) step = min_step;
        if (step > max_step) step = max_step;
        float fm = (float)step;
        memcpy(MEM + addr_maxtime, &fm, 4);
        if (addr_complex) {
            double cstep = step * 2.0;
            const double min_cstep = 1.0 / 150.0;
            const double max_cstep = 1.0 / 30.0;
            if (cstep < min_cstep) cstep = min_cstep;
            if (cstep > max_cstep) cstep = max_cstep;
            float fc = (float)cstep;
            memcpy(MEM + addr_complex, &fc, 4);
        }
    }
    last_ns = now_ns;
}
#endif

#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION)
// Fallout 3 / FNV Tick Fix, driven once per rendered frame from present_guest(). rt_dispatch.c
// supplies the real implementation; the weak no-op below is only a link stub for probe / standalone
// test builds, because ld64 refuses a weakly-undefined reference.
extern void rt_fallout_tickfix_present(void) __attribute__((weak));
__attribute__((weak)) void rt_fallout_tickfix_present(void) {}
#endif

// Probe omits synchronization shims; the game supplies the strong implementation.
__attribute__((weak)) void host_sync_diagnostics(CPU *c) { (void)c; }
static void present_guest(CPU *c, unsigned arguments, const char *interface) {
    static unsigned seen;
    unsigned first = !seen++;
    uint32_t caller = G32(REG(c,16));
    host_sync_diagnostics(c);
    if (first) fprintf(stderr,"[checkpoint] first Present entered interface=%s guest_return=%#x\n",interface,caller);
#ifdef FNV_GAME_SKYRIM
    skyrim_havok_tick();
#endif
    d3d_backend_present(&g_d3d); reap();
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION)
    if (rt_fallout_tickfix_present) rt_fallout_tickfix_present();
#endif
    RET(c, 0, arguments);
    if (first) fprintf(stderr,"[checkpoint] first Present returned hresult=0 guest_return=%#x\n",caller);
}
static void Swap_Present(CPU *c) { present_guest(c, 6, "swapchain"); }
static void Swap_GetDisplayMode(CPU *c) { uint32_t m = ARG(c, 1); P32(m, g_d3d.width); P32(m + 4, g_d3d.height); P32(m + 8, 60); P32(m + 12, 22); RET(c, 0, 2); }
static const Ov swap_ov[] = {{"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
                             {"Present", Swap_Present}, {"GetBackBuffer", Swap_GetBackBuffer}, {"GetDisplayMode", Swap_GetDisplayMode},
                             {"GetDevice", Res_GetDevice}, {"GetPresentParameters", Swap_GetPresentParameters}};

static void Dev_TestCooperativeLevel(CPU *c) { RET(c, 0, 1); }
static void Dev_GetAvailableTextureMem(CPU *c) { RET(c, 0x7FF00000u, 1); }
static void Dev_GetDirect3D(CPU *c) { addref(g_d3d.d3d); P32(ARG(c, 1), g_d3d.d3d); RET(c, 0, 2); }
static void Dev_GetDeviceCaps(CPU *c);
static void Dev_GetDisplayMode(CPU *c) { uint32_t m = ARG(c, 2); P32(m, g_d3d.width); P32(m + 4, g_d3d.height); P32(m + 8, 60); P32(m + 12, 22); RET(c, 0, 3); }
static void Dev_GetCreationParameters(CPU *c) { uint32_t p = ARG(c, 1); P32(p, 0); P32(p + 4, 1); P32(p + 8, g_d3d.hwnd); P32(p + 12, 0x40); RET(c, 0, 2); }
static void Dev_GetSwapChain(CPU *c) { addref(g_d3d.swapchain); P32(ARG(c, 2), g_d3d.swapchain); RET(c, 0, 3); }
static void Dev_GetNumberOfSwapChains(CPU *c) { RET(c, 1, 1); }
static void d3d_init_defaults(int has_auto_ds) {
    memset(g_d3d.rs, 0, sizeof(g_d3d.rs));
    memset(g_d3d.ss, 0, sizeof(g_d3d.ss));
    memset(g_d3d.clip_planes, 0, sizeof(g_d3d.clip_planes));
    g_d3d.rs[7] = has_auto_ds ? 1 : 0;   // D3DRS_ZENABLE
    g_d3d.rs[8] = 3;                     // D3DRS_FILLMODE = SOLID
    g_d3d.rs[9] = 2;                     // D3DRS_SHADEMODE = GOURAUD
    g_d3d.rs[14] = 1;                    // D3DRS_ZWRITEENABLE
    g_d3d.rs[15] = 0;                    // D3DRS_ALPHATESTENABLE
    g_d3d.rs[19] = 2;                    // D3DRS_SRCBLEND = ONE
    g_d3d.rs[20] = 1;                    // D3DRS_DESTBLEND = ZERO
    g_d3d.rs[22] = 3;                    // D3DRS_CULLMODE = CCW
    g_d3d.rs[23] = 4;                    // D3DRS_ZFUNC = LESSEQUAL
    g_d3d.rs[24] = 0;                    // D3DRS_ALPHAREF
    g_d3d.rs[25] = 8;                    // D3DRS_ALPHAFUNC = ALWAYS
    g_d3d.rs[27] = 0;                    // D3DRS_ALPHABLENDENABLE
    g_d3d.rs[52] = 0;                    // D3DRS_STENCILENABLE
    g_d3d.rs[53] = 1; g_d3d.rs[54] = 1; g_d3d.rs[55] = 1; // STENCILFAIL/ZFAIL/PASS = KEEP
    g_d3d.rs[56] = 8;                    // D3DRS_STENCILFUNC = ALWAYS
    g_d3d.rs[57] = 0;                    // D3DRS_STENCILREF
    g_d3d.rs[58] = 0xFFFFFFFFu;          // D3DRS_STENCILMASK
    g_d3d.rs[59] = 0xFFFFFFFFu;          // D3DRS_STENCILWRITEMASK
    g_d3d.rs[136] = 1;                   // D3DRS_CLIPPING
    g_d3d.rs[152] = 0;                   // D3DRS_CLIPPLANEENABLE
    g_d3d.rs[168] = 0xFu;                // D3DRS_COLORWRITEENABLE
    g_d3d.rs[171] = 1;                   // D3DRS_BLENDOP = ADD
    g_d3d.rs[174] = 0;                   // D3DRS_SCISSORTESTENABLE
    g_d3d.rs[185] = 0;                   // D3DRS_TWOSIDEDSTENCILMODE
    g_d3d.rs[186] = 1; g_d3d.rs[187] = 1; g_d3d.rs[188] = 1; // CCW_STENCILFAIL/ZFAIL/PASS = KEEP
    g_d3d.rs[189] = 8;                   // D3DRS_CCW_STENCILFUNC = ALWAYS
    g_d3d.rs[190] = 0xFu; g_d3d.rs[191] = 0xFu; g_d3d.rs[192] = 0xFu; // COLORWRITEENABLE1..3
    g_d3d.rs[193] = 0xFFFFFFFFu;         // D3DRS_BLENDFACTOR
    g_d3d.rs[194] = 0;                   // D3DRS_SRGBWRITEENABLE
    g_d3d.rs[206] = 0;                   // D3DRS_SEPARATEALPHABLENDENABLE
    g_d3d.rs[207] = 2;                   // D3DRS_SRCBLENDALPHA = ONE
    g_d3d.rs[208] = 1;                   // D3DRS_DESTBLENDALPHA = ZERO
    g_d3d.rs[209] = 1;                   // D3DRS_BLENDOPALPHA = ADD
    for (int s = 0; s < 32; s++) {
        g_d3d.ss[s][1] = 1; g_d3d.ss[s][2] = 1; g_d3d.ss[s][3] = 1; // ADDRESSU/V/W = WRAP
        g_d3d.ss[s][4] = 0;              // BORDERCOLOR
        g_d3d.ss[s][5] = 1; g_d3d.ss[s][6] = 1; // MAGFILTER/MINFILTER = POINT
        g_d3d.ss[s][7] = 0;              // MIPFILTER = NONE
        g_d3d.ss[s][8] = 0;              // MIPMAPLODBIAS = 0.0f
        g_d3d.ss[s][9] = 0;              // MAXMIPLEVEL = 0
        g_d3d.ss[s][10] = 1;             // MAXANISOTROPY = 1
        g_d3d.ss[s][11] = 0;             // SRGBTEXTURE = 0
    }
}

static void Dev_Reset(CPU *c) {
    uint32_t pp = ARG(c, 1);
    memcpy(g_d3d.pp, MEM + pp, 56);
    if (G32(pp)) g_d3d.width = G32(pp); if (G32(pp + 4)) g_d3d.height = G32(pp + 4);
    d3d_init_defaults(G32(pp + 36) != 0);
    fnv_display_client(g_d3d.width,g_d3d.height);
    fprintf(stderr, "[d3d9] Reset %ux%u\n", g_d3d.width, g_d3d.height);
    d3d_backend_resize(&g_d3d);
    RET(c, 0, 2);
}
static void Dev_Present(CPU *c) { present_guest(c, 5, "device"); }
static void Dev_GetBackBuffer(CPU *c) { uint32_t s = g_d3d.backbuffer; addref(s); P32(ARG(c, 4), s); RET(c, 0, 5); }
static void Dev_GetRasterStatus(CPU *c) { memset(MEM + ARG(c, 2), 0, 8); RET(c, 0, 3); }
static void Dev_CreateTexture(CPU *c) {
    uint32_t t = new_texture(COM_THIS(c), K_TEX, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), ARG(c, 5), ARG(c, 6));
    if (trace_d3d()) fprintf(stderr, "[d3d9] CreateTexture %ux%u lv%u fmt %#x usage %#x -> %#x\n", ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 5), ARG(c, 4), t);
    P32(ARG(c, 7), t); RET(c, 0, 9);
}
static void Dev_CreateVolumeTexture(CPU *c) {
    // rare in FNV; a 2D stand-in with depth folded into height keeps the object usable
    uint32_t t = new_texture(COM_THIS(c), K_TEX, ARG(c, 1), ARG(c, 2) * ARG(c, 3), ARG(c, 4), ARG(c, 5), ARG(c, 6), ARG(c, 7));
    P32(ARG(c, 8), t); RET(c, 0, 10);
}
static void Dev_CreateCubeTexture(CPU *c) {
    uint32_t t = new_texture(COM_THIS(c), K_CUBE, ARG(c, 1), ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), ARG(c, 5));
    P32(ARG(c, 6), t); RET(c, 0, 8);
}
static void Dev_CreateVertexBuffer(CPU *c) { P32(ARG(c, 5), new_buffer(COM_THIS(c), K_VB, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4))); RET(c, 0, 7); }
static void Dev_CreateIndexBuffer(CPU *c) { P32(ARG(c, 5), new_buffer(COM_THIS(c), K_IB, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4))); RET(c, 0, 7); }
static void Dev_CreateRenderTarget(CPU *c) {
    uint32_t s = new_surface(COM_THIS(c), ARG(c, 1), ARG(c, 2), ARG(c, 3), 1 /* RENDERTARGET */, 0, ARG(c, 4), 0, 0, 0);
    P32(ARG(c, 7), s); RET(c, 0, 9);
}
static void Dev_CreateDepthStencilSurface(CPU *c) {
    uint32_t s = new_surface(COM_THIS(c), ARG(c, 1), ARG(c, 2), ARG(c, 3), 2 /* DEPTHSTENCIL */, 0, ARG(c, 4), 0, 0, 0);
    P32(ARG(c, 7), s); RET(c, 0, 9);
}
static void Dev_CreateOffscreenPlainSurface(CPU *c) {
    uint32_t s = new_surface(COM_THIS(c), ARG(c, 1), ARG(c, 2), ARG(c, 3), 0, ARG(c, 4), 0, 0, 0, 0);
    P32(ARG(c, 5), s); RET(c, 0, 7);
}
static void Dev_SetRenderTarget(CPU *c) {
    uint32_t i = ARG(c, 1), s = ARG(c, 2);
    if (i < 4) bind_resource(&g_d3d.rt[i], s);
    if (i == 0 && s) {
        g_d3d.viewport[0] = 0; g_d3d.viewport[1] = 0;
        g_d3d.viewport[2] = G32(OBJ_F(s, S_W)); g_d3d.viewport[3] = G32(OBJ_F(s, S_H));
        float z0 = 0.0f, z1 = 1.0f;
        memcpy(&g_d3d.viewport[4], &z0, 4);
        memcpy(&g_d3d.viewport[5], &z1, 4);
    }
    RET(c, 0, 3);
}
static void Dev_GetRenderTarget(CPU *c) { uint32_t i = ARG(c, 1), s = i < 4 ? g_d3d.rt[i] : 0; addref(s); P32(ARG(c, 2), s); RET(c, s ? 0 : D3DERR_NOTAVAILABLE, 3); }
static void Dev_SetDepthStencilSurface(CPU *c) { bind_resource(&g_d3d.ds, ARG(c, 1)); RET(c, 0, 2); }
static void Dev_GetDepthStencilSurface(CPU *c) { addref(g_d3d.ds); P32(ARG(c, 1), g_d3d.ds); RET(c, g_d3d.ds ? 0 : D3DERR_NOTAVAILABLE, 2); }
static void Dev_BeginScene(CPU *c) { RET(c, 0, 1); }
static void Dev_EndScene(CPU *c) { RET(c, 0, 1); }
static void Dev_Clear(CPU *c) {
    float z; uint32_t zb = ARG(c, 5); memcpy(&z, &zb, 4);
    d3d_backend_clear(&g_d3d, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), z, ARG(c, 6));
    RET(c, 0, 7);
}
static void Dev_SetTransform(CPU *c) { uint32_t s = ARG(c, 1); if (s < 512) memcpy(g_d3d.transform[s], MEM + ARG(c, 2), 64); RET(c, 0, 3); }
static void Dev_GetTransform(CPU *c) { uint32_t s = ARG(c, 1); if (s < 512) memcpy(MEM + ARG(c, 2), g_d3d.transform[s], 64); RET(c, 0, 3); }
static void Dev_SetViewport(CPU *c) { memcpy(g_d3d.viewport, MEM + ARG(c, 1), 24); RET(c, 0, 2); }
static void Dev_GetViewport(CPU *c) { memcpy(MEM + ARG(c, 1), g_d3d.viewport, 24); RET(c, 0, 2); }
static void Dev_SetRenderState(CPU *c) {
    uint32_t s = ARG(c, 1), v = ARG(c, 2);
    if (s < 256) g_d3d.rs[s] = v;
#ifdef FNV_GAME_SKYRIM
    if (s == 154 && v == 0x7fa05000u && g_d3d.ds && g_d3d.tex[0]) {
        uint32_t k = OBJ_KIND(g_d3d.tex[0]);
        uint32_t dst = k == K_TEX ? tex_surf(g_d3d.tex[0], 0, 0) : k == K_SURF ? g_d3d.tex[0] : 0;
        if (dst) d3d_backend_stretch(&g_d3d, g_d3d.ds, 0, dst, 0, 0);
    }
#endif
    RET(c, 0, 3);
}
static void Dev_GetRenderState(CPU *c) { uint32_t s = ARG(c, 1); P32(ARG(c, 2), s < 256 ? g_d3d.rs[s] : 0); RET(c, 0, 3); }
static void Dev_CreateStateBlock(CPU *c) { P32(ARG(c, 2), newobj(vt_sb, K_SB, COM_THIS(c), 1)); RET(c, 0, 3); }
static void Dev_EndStateBlock(CPU *c) { P32(ARG(c, 1), newobj(vt_sb, K_SB, COM_THIS(c), 1)); RET(c, 0, 2); }
static void Dev_SetClipPlane(CPU *c) {
    uint32_t idx = ARG(c, 1), p = ARG(c, 2);
    if (idx < 6 && p) memcpy(g_d3d.clip_planes[idx], MEM + p, 16);
    RET(c, 0, 3);
}
static void Dev_GetClipPlane(CPU *c) {
    uint32_t idx = ARG(c, 1), p = ARG(c, 2);
    if (idx < 6 && p) memcpy(MEM + p, g_d3d.clip_planes[idx], 16);
    RET(c, 0, 3);
}
static void Dev_SetClipStatus(CPU *c) { RET(c, 0, 2); }
static uint32_t texture_stage(uint32_t s) { return s >= 257 ? s - 257 + 16 : s; }
static void Dev_GetTexture(CPU *c) { uint32_t s = texture_stage(ARG(c, 1)), t = s < 32 ? g_d3d.tex[s] : 0; addref(t); P32(ARG(c, 2), t); RET(c, 0, 3); }
static void Dev_SetTexture(CPU *c) { uint32_t s = texture_stage(ARG(c, 1)); if (s < 32) bind_resource(&g_d3d.tex[s], ARG(c, 2)); RET(c, 0, 3); }
static void Dev_GetTextureStageState(CPU *c) { uint32_t s = ARG(c, 1), t = ARG(c, 2); P32(ARG(c, 3), s < 8 && t < 33 ? g_d3d.tss[s][t] : 0); RET(c, 0, 4); }
static void Dev_SetTextureStageState(CPU *c) { uint32_t s = ARG(c, 1), t = ARG(c, 2); if (s < 8 && t < 33) g_d3d.tss[s][t] = ARG(c, 3); RET(c, 0, 4); }
static void Dev_GetSamplerState(CPU *c) { uint32_t s = ARG(c, 1), t = ARG(c, 2); if (s >= 257) s = s - 257 + 16; P32(ARG(c, 3), s < 32 && t < 14 ? g_d3d.ss[s][t] : 0); RET(c, 0, 4); }
static void Dev_SetSamplerState(CPU *c) { uint32_t s = ARG(c, 1), t = ARG(c, 2); if (s >= 257) s = s - 257 + 16; if (s < 32 && t < 14) g_d3d.ss[s][t] = ARG(c, 3); RET(c, 0, 4); }
static void Dev_ValidateDevice(CPU *c) { P32(ARG(c, 1), 1); RET(c, 0, 2); }
static void Dev_SetScissorRect(CPU *c) { memcpy(g_d3d.scissor, MEM + ARG(c, 1), 16); RET(c, 0, 2); }
static void Dev_GetScissorRect(CPU *c) { memcpy(MEM + ARG(c, 1), g_d3d.scissor, 16); RET(c, 0, 2); }
static void Dev_GetSoftwareVertexProcessing(CPU *c) { RET(c, 0, 1); }
static void Dev_GetNPatchMode(CPU *c) { RET(c, 0, 1); }
static void Dev_DrawPrimitive(CPU *c) { d3d_backend_draw(&g_d3d, ARG(c, 1), ARG(c, 2), ARG(c, 3), 0, 0, 0, 0); RET(c, 0, 4); }
static void Dev_DrawIndexedPrimitive(CPU *c) { d3d_backend_draw(&g_d3d, ARG(c, 1), ARG(c, 5), ARG(c, 6), 1, (int32_t)ARG(c, 2), ARG(c, 3), ARG(c, 4)); RET(c, 0, 7); }
static void Dev_DrawPrimitiveUP(CPU *c) { d3d_backend_draw_up(&g_d3d, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), 0, 0, 0, 0); g_d3d.stream[0] = 0; RET(c, 0, 5); }
static void Dev_DrawIndexedPrimitiveUP(CPU *c) {
    d3d_backend_draw_up(&g_d3d, ARG(c, 1), ARG(c, 4), ARG(c, 7), ARG(c, 8), ARG(c, 5), ARG(c, 6), ARG(c, 2), ARG(c, 3));
    g_d3d.stream[0] = 0; g_d3d.indices = 0; RET(c, 0, 9);
}
static void Dev_CreateVertexDeclaration(CPU *c) {
    uint32_t src = ARG(c, 1), n = 0;
    while ((G32(src + 8 * n) & 0xFFFF) != 0xFF) n++;
    n++;
    uint32_t o = newobj(vt_decl, K_DECL, COM_THIS(c), 2), copy = gmalloc(8 * n);
    memcpy(MEM + copy, MEM + src, 8 * n);
    P32(OBJ_F(o, 0), copy); P32(OBJ_F(o, 1), n);
    P32(ARG(c, 2), o); RET(c, 0, 3);
}
static void Dev_SetVertexDeclaration(CPU *c) { bind_resource(&g_d3d.decl, ARG(c, 1)); RET(c, 0, 2); }
static void Dev_GetVertexDeclaration(CPU *c) { addref(g_d3d.decl); P32(ARG(c, 1), g_d3d.decl); RET(c, 0, 2); }
static void Dev_SetFVF(CPU *c) { g_d3d.fvf = ARG(c, 1); bind_resource(&g_d3d.decl, 0); RET(c, 0, 2); }
static void Dev_GetFVF(CPU *c) { P32(ARG(c, 1), g_d3d.fvf); RET(c, 0, 2); }
static void Dev_CreateShader(CPU *c, uint32_t vt, int kind) {
    uint32_t n, code = copy_tokens(ARG(c, 1), &n);
    uint32_t o = newobj(vt, kind, COM_THIS(c), 3);       // code, ntok, host index
    P32(OBJ_F(o, 0), code); P32(OBJ_F(o, 1), n);
    d3d_backend_created(o);
    P32(ARG(c, 2), o); RET(c, 0, 3);
}
static void Dev_CreateVertexShader(CPU *c) { Dev_CreateShader(c, vt_vs, K_VS); }
static void Dev_CreatePixelShader(CPU *c) { Dev_CreateShader(c, vt_ps, K_PS); }
static void Dev_SetVertexShader(CPU *c) { bind_resource(&g_d3d.vs, ARG(c, 1)); RET(c, 0, 2); }
static void Dev_GetVertexShader(CPU *c) { addref(g_d3d.vs); P32(ARG(c, 1), g_d3d.vs); RET(c, 0, 2); }
static void Dev_SetPixelShader(CPU *c) { bind_resource(&g_d3d.ps, ARG(c, 1)); RET(c, 0, 2); }
static void Dev_GetPixelShader(CPU *c) { addref(g_d3d.ps); P32(ARG(c, 1), g_d3d.ps); RET(c, 0, 2); }
static void consts(float (*dst)[4], uint32_t cap, CPU *c, int set) {
    uint32_t start = ARG(c, 1), p = ARG(c, 2), n = ARG(c, 3);
    if (start + n > cap) n = start < cap ? cap - start : 0;
    if (set) memcpy(dst[start], MEM + p, 16 * n); else memcpy(MEM + p, dst[start], 16 * n);
}
static void Dev_SetVertexShaderConstantF(CPU *c) { consts(g_d3d.vsc, 256, c, 1); g_d3d.vsc_dirty = 1; RET(c, 0, 4); }
static void Dev_GetVertexShaderConstantF(CPU *c) { consts(g_d3d.vsc, 256, c, 0); RET(c, 0, 4); }
static void Dev_SetPixelShaderConstantF(CPU *c) { consts(g_d3d.psc, 224, c, 1); g_d3d.psc_dirty = 1; RET(c, 0, 4); }
static void Dev_GetPixelShaderConstantF(CPU *c) { consts(g_d3d.psc, 224, c, 0); RET(c, 0, 4); }
static void Dev_SetVertexShaderConstantB(CPU *c) { uint32_t s = ARG(c, 1), n = ARG(c, 3); for (uint32_t i = 0; i < n && s + i < 16; i++) g_d3d.vsb[s + i] = G32(ARG(c, 2) + 4 * i); RET(c, 0, 4); }
static void Dev_SetPixelShaderConstantB(CPU *c) { uint32_t s = ARG(c, 1), n = ARG(c, 3); for (uint32_t i = 0; i < n && s + i < 16; i++) g_d3d.psb[s + i] = G32(ARG(c, 2) + 4 * i); RET(c, 0, 4); }
static void Dev_SetVertexShaderConstantI(CPU *c) { uint32_t s = ARG(c, 1), n = ARG(c, 3); if (s + n <= 16) memcpy(g_d3d.vsi[s], MEM + ARG(c, 2), 16 * n); RET(c, 0, 4); }
static void Dev_SetPixelShaderConstantI(CPU *c) { uint32_t s = ARG(c, 1), n = ARG(c, 3); if (s + n <= 16) memcpy(g_d3d.psi[s], MEM + ARG(c, 2), 16 * n); RET(c, 0, 4); }
static void Dev_SetStreamSource(CPU *c) { uint32_t s = ARG(c, 1); if (s < 16) { bind_resource(&g_d3d.stream[s], ARG(c, 2)); g_d3d.stream_off[s] = ARG(c, 3); g_d3d.stream_stride[s] = ARG(c, 4); } RET(c, 0, 5); }
static void Dev_GetStreamSource(CPU *c) {
    uint32_t s = ARG(c, 1);
    if (s < 16) { addref(g_d3d.stream[s]); P32(ARG(c, 2), g_d3d.stream[s]); P32(ARG(c, 3), g_d3d.stream_off[s]); P32(ARG(c, 4), g_d3d.stream_stride[s]); }
    RET(c, 0, 5);
}
static void Dev_SetStreamSourceFreq(CPU *c) { uint32_t s = ARG(c, 1); if (s < 16) g_d3d.stream_freq[s] = ARG(c, 2); RET(c, 0, 3); }
static void Dev_GetStreamSourceFreq(CPU *c) { uint32_t s = ARG(c, 1); P32(ARG(c, 2), s < 16 ? g_d3d.stream_freq[s] : 1); RET(c, 0, 3); }
static void Dev_SetIndices(CPU *c) { bind_resource(&g_d3d.indices, ARG(c, 1)); RET(c, 0, 2); }
static void Dev_GetIndices(CPU *c) { addref(g_d3d.indices); P32(ARG(c, 1), g_d3d.indices); RET(c, 0, 2); }
static void Dev_CreateQuery(CPU *c) {
    uint32_t type = ARG(c, 1), out = ARG(c, 2);
    if (!out) { RET(c, (type == 8 || type == 9) ? 0 : D3DERR_NOTAVAILABLE, 3); return; }   // support probe
    uint32_t q = newobj(vt_query, K_QUERY, COM_THIS(c), 2);
    P32(OBJ_F(q, 0), type); P32(OBJ_F(q, 1), 0);
    P32(out, q); RET(c, 0, 3);
}
static void Dev_StretchRect(CPU *c) { d3d_backend_stretch(&g_d3d, ARG(c, 1), ARG(c, 2), ARG(c, 3), ARG(c, 4), ARG(c, 5)); RET(c, 0, 6); }
static int copy_surface_rects(uint32_t src, uint32_t x, uint32_t y, uint32_t right, uint32_t bottom,
                              uint32_t dst, uint32_t dx, uint32_t dy, uint32_t caller) {
    if (!src || !dst || src == dst || OBJ_KIND(src) != K_SURF || OBJ_KIND(dst) != K_SURF) return 0;
    uint32_t sw=G32(OBJ_F(src,S_W)),sh=G32(OBJ_F(src,S_H)),dw=G32(OBJ_F(dst,S_W)),dh=G32(OBJ_F(dst,S_H));
    uint32_t fmt=G32(OBJ_F(src,S_FMT)),sp=G32(OBJ_F(src,S_PITCH)),dp=G32(OBJ_F(dst,S_PITCH));
    if(fmt!=G32(OBJ_F(dst,S_FMT))||x>=right||y>=bottom||right>sw||bottom>sh||dx>dw||dy>dh||right-x>dw-dx||bottom-y>dh-dy)return 0;
    uint32_t width=right-x,height=bottom-y,block=(uint32_t)d3d_fmt_block(fmt),unit=block?block:(uint32_t)d3d_fmt_bpp(fmt);
    if(block && ((x|y|dx|dy)&3 || ((right&3)&&right!=sw) || ((bottom&3)&&bottom!=sh) || ((width&3)&&dx+width!=dw) || ((height&3)&&dy+height!=dh)))return 0;
    uint64_t row_bytes=(uint64_t)(block?(width+3)/4:width)*unit,rows=block?(height+3)/4:height;
    uint64_t so=(uint64_t)(block?y/4:y)*sp+(uint64_t)(block?x/4:x)*unit;
    uint64_t to=(uint64_t)(block?dy/4:dy)*dp+(uint64_t)(block?dx/4:dx)*unit;
    if(row_bytes>sp||row_bytes>dp)return 0;
    uint32_t a=surf_pin(src),b=surf_pin(dst);
    uint64_t se=so+(rows-1)*sp+row_bytes,de=to+(rows-1)*dp+row_bytes;
    int ok=se<=gsize(a)&&de<=gsize(b);
    if(ok)for(uint64_t row=0;row<rows;row++)memcpy(MEM+b+to+row*dp,MEM+a+so+row*sp,(size_t)row_bytes);
    else fprintf(stderr,"[d3d-copy] storage bounds failure src=%#x dst=%#x fmt=%#x read=%llu/%u write=%llu/%u caller=%#x\n",src,dst,fmt,(unsigned long long)se,gsize(a),(unsigned long long)de,gsize(b),caller);
    static unsigned traced;
    if(ok && block && __atomic_fetch_add(&traced,1,__ATOMIC_RELAXED)<16)
        fprintf(stderr,"[d3d-copy] compressed fmt=%#x %ux%u rows=%llu row_bytes=%llu src=%#x dst=%#x caller=%#x\n",fmt,width,height,(unsigned long long)rows,(unsigned long long)row_bytes,src,dst,caller);
    surf_unpin(src);surf_unpin(dst);if(ok)d3d_backend_dirty(dst);return ok;
}
static int copy_surface(uint32_t src, uint32_t rect, uint32_t dst, uint32_t point, uint32_t caller) {
    if (!src || !dst || src == dst || OBJ_KIND(src) != K_SURF || OBJ_KIND(dst) != K_SURF) return 0;
    uint32_t sw=G32(OBJ_F(src,S_W)),sh=G32(OBJ_F(src,S_H));
    uint32_t x=rect?G32(rect):0,y=rect?G32(rect+4):0,right=rect?G32(rect+8):sw,bottom=rect?G32(rect+12):sh;
    uint32_t dx=point?G32(point):0,dy=point?G32(point+4):0;
    return copy_surface_rects(src, x, y, right, bottom, dst, dx, dy, caller);
}
static void Dev_UpdateSurface(CPU *c) {
    int ok=copy_surface(ARG(c,1),ARG(c,2),ARG(c,3),ARG(c,4),G32(REG(c,R_ESP)));
    RET(c,ok?0:D3DERR_INVALIDCALL,5);
}
static void Dev_UpdateTexture(CPU *c) {
    uint32_t src = ARG(c, 1), dst = ARG(c, 2);
    if(!src||!dst||src==dst||OBJ_KIND(src)!=OBJ_KIND(dst)||
       (OBJ_KIND(src)!=K_TEX&&OBJ_KIND(src)!=K_CUBE)||G32(OBJ_F(src,T_FMT))!=G32(OBJ_F(dst,T_FMT))){RET(c,D3DERR_INVALIDCALL,3);return;}
    uint32_t sl=G32(OBJ_F(src,T_LEVELS)),lv=G32(OBJ_F(dst,T_LEVELS));
    if(sl<lv||!lv||sl>32||G32(OBJ_F(src,T_FACES))!=G32(OBJ_F(dst,T_FACES))){RET(c,D3DERR_INVALIDCALL,3);return;}
    uint32_t skip=sl-lv;
    // Match the bottom mip chains. Validate every level before making any writes.
    for (uint32_t f = 0; f < G32(OBJ_F(src, T_FACES)); f++)
        for (uint32_t l = 0; l < lv; l++) {
            uint32_t a=tex_surf(src,f,l+skip),b=tex_surf(dst,f,l);
            if(!a||!b||G32(OBJ_F(a,S_W))!=G32(OBJ_F(b,S_W))||G32(OBJ_F(a,S_H))!=G32(OBJ_F(b,S_H))){RET(c,D3DERR_INVALIDCALL,3);return;}
        }
    for(uint32_t f=0;f<G32(OBJ_F(src,T_FACES));f++)for(uint32_t l=0;l<lv;l++)
        if(!copy_surface(tex_surf(src,f,l+skip),0,tex_surf(dst,f,l),0,G32(REG(c,R_ESP)))){RET(c,D3DERR_INVALIDCALL,3);return;}
    RET(c, 0, 3);
}
static void Dev_GetRenderTargetData(CPU *c) { d3d_backend_readback(&g_d3d, ARG(c, 1), ARG(c, 2)); RET(c, 0, 3); }
static void Dev_ColorFill(CPU *c) { d3d_backend_colorfill(&g_d3d, ARG(c, 1), ARG(c, 2), ARG(c, 3)); RET(c, 0, 4); }
static void Dev_SetDialogBoxMode(CPU *c) { RET(c, 0, 2); }
static void Dev_SetGammaRamp(CPU *c) { RET(c, 0, 4); }
static void Dev_GetGammaRamp(CPU *c) { uint32_t r = ARG(c, 2); for (int i = 0; i < 256; i++) { uint16_t v = (uint16_t)(i * 257); for (int k = 0; k < 3; k++) memcpy(MEM + r + 512 * k + 2 * i, &v, 2); } RET(c, 0, 3); }

static const Ov dev_ov[] = {
    {"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"TestCooperativeLevel", Dev_TestCooperativeLevel}, {"GetAvailableTextureMem", Dev_GetAvailableTextureMem},
    {"GetDirect3D", Dev_GetDirect3D}, {"GetDeviceCaps", Dev_GetDeviceCaps}, {"GetDisplayMode", Dev_GetDisplayMode},
    {"GetCreationParameters", Dev_GetCreationParameters}, {"GetSwapChain", Dev_GetSwapChain},
    {"GetNumberOfSwapChains", Dev_GetNumberOfSwapChains}, {"Reset", Dev_Reset}, {"Present", Dev_Present},
    {"GetBackBuffer", Dev_GetBackBuffer}, {"GetRasterStatus", Dev_GetRasterStatus}, {"SetDialogBoxMode", Dev_SetDialogBoxMode},
    {"SetGammaRamp", Dev_SetGammaRamp}, {"GetGammaRamp", Dev_GetGammaRamp},
    {"CreateTexture", Dev_CreateTexture}, {"CreateVolumeTexture", Dev_CreateVolumeTexture}, {"CreateCubeTexture", Dev_CreateCubeTexture},
    {"CreateVertexBuffer", Dev_CreateVertexBuffer}, {"CreateIndexBuffer", Dev_CreateIndexBuffer},
    {"CreateRenderTarget", Dev_CreateRenderTarget}, {"CreateDepthStencilSurface", Dev_CreateDepthStencilSurface},
    {"UpdateSurface", Dev_UpdateSurface}, {"UpdateTexture", Dev_UpdateTexture}, {"GetRenderTargetData", Dev_GetRenderTargetData},
    {"StretchRect", Dev_StretchRect}, {"ColorFill", Dev_ColorFill}, {"CreateOffscreenPlainSurface", Dev_CreateOffscreenPlainSurface},
    {"SetRenderTarget", Dev_SetRenderTarget}, {"GetRenderTarget", Dev_GetRenderTarget},
    {"SetDepthStencilSurface", Dev_SetDepthStencilSurface}, {"GetDepthStencilSurface", Dev_GetDepthStencilSurface},
    {"BeginScene", Dev_BeginScene}, {"EndScene", Dev_EndScene}, {"Clear", Dev_Clear},
    {"SetTransform", Dev_SetTransform}, {"GetTransform", Dev_GetTransform},
    {"SetViewport", Dev_SetViewport}, {"GetViewport", Dev_GetViewport},
    {"SetRenderState", Dev_SetRenderState}, {"GetRenderState", Dev_GetRenderState},
    {"CreateStateBlock", Dev_CreateStateBlock}, {"EndStateBlock", Dev_EndStateBlock},
    {"SetClipPlane", Dev_SetClipPlane}, {"GetClipPlane", Dev_GetClipPlane}, {"SetClipStatus", Dev_SetClipStatus},
    {"GetTexture", Dev_GetTexture}, {"SetTexture", Dev_SetTexture},
    {"GetTextureStageState", Dev_GetTextureStageState}, {"SetTextureStageState", Dev_SetTextureStageState},
    {"GetSamplerState", Dev_GetSamplerState}, {"SetSamplerState", Dev_SetSamplerState}, {"ValidateDevice", Dev_ValidateDevice},
    {"SetScissorRect", Dev_SetScissorRect}, {"GetScissorRect", Dev_GetScissorRect},
    {"GetSoftwareVertexProcessing", Dev_GetSoftwareVertexProcessing}, {"GetNPatchMode", Dev_GetNPatchMode},
    {"DrawPrimitive", Dev_DrawPrimitive}, {"DrawIndexedPrimitive", Dev_DrawIndexedPrimitive},
    {"DrawPrimitiveUP", Dev_DrawPrimitiveUP}, {"DrawIndexedPrimitiveUP", Dev_DrawIndexedPrimitiveUP},
    {"CreateVertexDeclaration", Dev_CreateVertexDeclaration}, {"SetVertexDeclaration", Dev_SetVertexDeclaration},
    {"GetVertexDeclaration", Dev_GetVertexDeclaration}, {"SetFVF", Dev_SetFVF}, {"GetFVF", Dev_GetFVF},
    {"CreateVertexShader", Dev_CreateVertexShader}, {"SetVertexShader", Dev_SetVertexShader}, {"GetVertexShader", Dev_GetVertexShader},
    {"SetVertexShaderConstantF", Dev_SetVertexShaderConstantF}, {"GetVertexShaderConstantF", Dev_GetVertexShaderConstantF},
    {"SetVertexShaderConstantI", Dev_SetVertexShaderConstantI}, {"SetVertexShaderConstantB", Dev_SetVertexShaderConstantB},
    {"SetStreamSource", Dev_SetStreamSource}, {"GetStreamSource", Dev_GetStreamSource},
    {"SetStreamSourceFreq", Dev_SetStreamSourceFreq}, {"GetStreamSourceFreq", Dev_GetStreamSourceFreq},
    {"SetIndices", Dev_SetIndices}, {"GetIndices", Dev_GetIndices},
    {"CreatePixelShader", Dev_CreatePixelShader}, {"SetPixelShader", Dev_SetPixelShader}, {"GetPixelShader", Dev_GetPixelShader},
    {"SetPixelShaderConstantF", Dev_SetPixelShaderConstantF}, {"GetPixelShaderConstantF", Dev_GetPixelShaderConstantF},
    {"SetPixelShaderConstantI", Dev_SetPixelShaderConstantI}, {"SetPixelShaderConstantB", Dev_SetPixelShaderConstantB},
    {"CreateQuery", Dev_CreateQuery},
};

// ---- IDirect3D9 ----------------------------------------------------------------------------------
// TODO(M3): enumerate the real displays through CoreGraphics instead of a fixed list
static const struct { uint32_t w, h; } modes[] = {
    {640, 480}, {800, 600}, {1024, 768}, {1152, 864}, {1280, 720}, {1280, 800}, {1280, 960}, {1280, 1024},
    {1366, 768}, {1440, 900}, {1600, 900}, {1600, 1200}, {1680, 1050}, {1920, 1080}, {1920, 1200},
    {2560, 1440}, {2560, 1600}, {3024, 1964}, {3456, 1944}, {3456, 2234}, {3840, 2160}};
#define NMODES (sizeof modes / sizeof *modes)

static void D3D_GetAdapterCount(CPU *c) { RET(c, 1, 1); }
static void D3D_GetAdapterIdentifier(CPU *c) {
    uint32_t p = ARG(c, 3);
    memset(MEM + p, 0, 1100);
    strcpy((char *)MEM + p, "nvd3dum.dll");                  // Driver[512]
    strcpy((char *)MEM + p + 512, fnv_display_adapter_description()); // Description[512]
    strcpy((char *)MEM + p + 1024, "\\\\.\\DISPLAY1");         // DeviceName[32]
    P32(p + 1056, 0x0008000F); P32(p + 1060, 0x000D0C4A);     // DriverVersion (8.17.12.6658)
#ifdef FNV_GAME_SKYRIM
    P32(p + 1064, 0x1002); P32(p + 1068, 0x6798); P32(p + 1072, 0); P32(p + 1076, 0);   // vendor, device, subsys, rev
#else
    P32(p + 1064, 0x10DE); P32(p + 1068, 0x1080); P32(p + 1072, 0); P32(p + 1076, 0xA1);   // vendor, device, subsys, rev
#endif
    P32(p + 1080, 0xD7B71E3E); P32(p + 1084, 0x11CF5AE6); P32(p + 1088, 0x0B0A8160); P32(p + 1092, 0x35C2C9A0); // DeviceIdentifier
    P32(p + 1096, 1);                                         // WHQLLevel
    RET(c, 0, 4);
}
static void D3D_GetAdapterModeCount(CPU *c) { RET(c, (uint32_t)NMODES+1, 3); }
static void D3D_EnumAdapterModes(CPU *c) {
    uint32_t i = ARG(c, 3), m = ARG(c, 4);
    if (i > NMODES) { RET(c, D3DERR_INVALIDCALL, 5); return; }
    P32(m, i==0?fnv_display_width():modes[i-1].w); P32(m + 4, i==0?fnv_display_height():modes[i-1].h); P32(m + 8, 60); P32(m + 12, ARG(c, 2) ? ARG(c, 2) : 22);
    RET(c, 0, 5);
}
static void D3D_GetAdapterDisplayMode(CPU *c) { uint32_t m = ARG(c, 2); P32(m, fnv_display_width()); P32(m + 4, fnv_display_height()); P32(m + 8, 60); P32(m + 12, 22); RET(c, 0, 3); }
static void D3D_CheckDeviceMultiSampleType(CPU *c) { if (ARG(c, 6)) P32(ARG(c, 6), 1); RET(c, ARG(c, 5) <= 8 ? 0 : D3DERR_NOTAVAILABLE, 7); }
static void D3D_GetAdapterMonitor(CPU *c) { RET(c, 0x00070001, 2); }

static void fill_caps(uint32_t p) {
    memset(MEM + p, 0, 304);
    uint32_t *f = (uint32_t *)(void *)(MEM + p);
    f[0] = 1; f[2] = 0x20000; f[3] = 0xE0000000u; f[4] = 0x3A0; f[5] = 0x8000000F;
    f[6] = 1; f[7] = 0x001BBEF0; f[8] = 0x2FCEF2; f[9] = 0x7732191; f[10] = 0xFF; f[11] = 0x3FFF; f[12] = 0x3FFF;
    f[13] = 0xFF; f[14] = 0x42108; f[15] = 0x1EC45; f[16] = 0x3030700; f[17] = 0x3030300; f[18] = 0x3030300;
    f[19] = 0x3F; f[20] = 0x3F; f[21] = 0x1F;
    f[22] = 8192; f[23] = 8192; f[24] = 2048; f[25] = 8192; f[26] = 8192; f[27] = 16;
    float big = 1e10f; memcpy(&f[28], &big, 4);
    float gb = -1e8f, gbp = 1e8f; memcpy(&f[29], &gb, 4); memcpy(&f[30], &gb, 4); memcpy(&f[31], &gbp, 4); memcpy(&f[32], &gbp, 4);
    f[34] = 0x1FF; f[35] = 0x180008; f[36] = 0x3FEFFFF; f[37] = 8; f[38] = 8; f[39] = 0x17B;
    f[40] = 8; f[41] = 8; f[42] = 4; f[43] = 0;
    float ps = 8192.0f; memcpy(&f[44], &ps, 4);
    f[45] = 0xFFFFF; f[46] = 0xFFFFF; f[47] = 16; f[48] = 255;
    f[49] = 0xFFFE0300u;         // VertexShaderVersion 3.0
    f[50] = 256;                 // MaxVertexShaderConst
    f[51] = 0xFFFF0300u;         // PixelShaderVersion 3.0
    float pmax = 3.4e38f; memcpy(&f[52], &pmax, 4);
    f[53] = 0x351; f[56] = 0; f[57] = 0; f[58] = 1;
    f[59] = 0x30F;               // DeclTypes
    f[60] = 4;                   // NumSimultaneousRTs
    f[61] = 0x3000300;
    f[62] = 1; f[63] = 24; f[64] = 32; f[65] = 4;                  // VS20Caps
    f[66] = 0x1F; f[67] = 24; f[68] = 32; f[69] = 4; f[70] = 512;  // PS20Caps
    f[71] = 0x3000300; f[72] = 65535; f[73] = 65535; f[74] = 32768; f[75] = 32768;
}
static void D3D_GetDeviceCaps(CPU *c) { fill_caps(ARG(c, 3)); RET(c, 0, 4); }
static void Dev_GetDeviceCaps(CPU *c) { fill_caps(ARG(c, 1)); RET(c, 0, 2); }

static void make_vtables(void) {
    if (vt_dev) return;
    vt_surf = VT(IDirect3DSurface9, surf_ov);
    vt_tex = VT(IDirect3DTexture9, tex_ov);
    vt_cube = VT(IDirect3DCubeTexture9, cube_ov);
    vt_vb = VT(IDirect3DVertexBuffer9, buf_ov);
    vt_ib = VT(IDirect3DIndexBuffer9, buf_ov);
    vt_vs = VT(IDirect3DVertexShader9, shader_ov);
    vt_ps = VT(IDirect3DPixelShader9, shader_ov);
    vt_decl = VT(IDirect3DVertexDeclaration9, decl_ov);
    vt_query = VT(IDirect3DQuery9, query_ov);
    vt_sb = VT(IDirect3DStateBlock9, sb_ov);
    vt_swap = VT(IDirect3DSwapChain9, swap_ov);
    vt_dev = VT(IDirect3DDevice9, dev_ov);
}

static void D3D_CreateDevice(CPU *c) {
    make_vtables();
    uint32_t pp = ARG(c, 5);
    memcpy(g_d3d.pp, MEM + pp, 56);
    g_d3d.width = G32(pp) ? G32(pp) : fnv_display_width(); g_d3d.height = G32(pp + 4) ? G32(pp + 4) : fnv_display_height();
    fnv_display_client(g_d3d.width,g_d3d.height);
    g_d3d.hwnd = ARG(c, 3); g_d3d.d3d = COM_THIS(c);
    uint32_t dev = newobj(vt_dev, 0, 0, 0);
    P32(dev + 12, dev);
    the_device = dev;
    g_d3d.backbuffer = new_surface(dev, g_d3d.width, g_d3d.height, G32(pp + 8) ? G32(pp + 8) : 21, 1, 0, G32(pp + 16), 0, 0, 0);
    g_d3d.swapchain = newobj(vt_swap, K_SWAP, dev, 0);
    // EnableAutoDepthStencil is at +36; +40 is its D3DFORMAT and +44 is Flags. Reading +44 here
    // made Oblivion request a BGRA8 "depth" surface and Metal rejected the pipeline.
    if (G32(pp + 36)) g_d3d.ds = new_surface(dev, g_d3d.width, g_d3d.height, G32(pp + 40), 2, 0, G32(pp + 16), 0, 0, 0);  // auto depth
    d3d_init_defaults(G32(pp + 36) != 0);
    bind_resource(&g_d3d.rt[0], g_d3d.backbuffer);
    g_d3d.viewport[2] = g_d3d.width; g_d3d.viewport[3] = g_d3d.height; { float one = 1.0f; memcpy(&g_d3d.viewport[5], &one, 4); }
    for (int s = 0; s < 16; s++) g_d3d.stream_freq[s] = 1;
    fprintf(stderr, "[d3d9] CreateDevice %ux%u fmt %u windowed=%u msaa=%u -> %#x\n", g_d3d.width, g_d3d.height, G32(pp + 8), G32(pp + 32), G32(pp + 16), dev);
    d3d_backend_init(&g_d3d);
    uint32_t output=ARG(c,6), guest_return=G32(REG(c,R_ESP));
    P32(output, dev);
    RET(c, 0, 7);
    fprintf(stderr,"[d3d9-return] CreateDevice hresult=%#x output=%#x device=%#x vtable=%#x first_method=%#x guest_return=%#x esp_after=%#x\n",
        REG(c,R_EAX),output,G32(output),G32(dev),G32(G32(dev)),guest_return,REG(c,R_ESP));
}

static const Ov d3d_ov[] = {
    {"QueryInterface", Unk_QueryInterface}, {"AddRef", Unk_AddRef}, {"Release", Unk_Release},
    {"GetAdapterCount", D3D_GetAdapterCount}, {"GetAdapterIdentifier", D3D_GetAdapterIdentifier},
    {"GetAdapterModeCount", D3D_GetAdapterModeCount}, {"EnumAdapterModes", D3D_EnumAdapterModes},
    {"GetAdapterDisplayMode", D3D_GetAdapterDisplayMode}, {"CheckDeviceMultiSampleType", D3D_CheckDeviceMultiSampleType},
    {"GetDeviceCaps", D3D_GetDeviceCaps}, {"GetAdapterMonitor", D3D_GetAdapterMonitor}, {"CreateDevice", D3D_CreateDevice},
};

static void Direct3DCreate9_(CPU *c) {
    if (d3d9_mtld3d_active()) { d3d9_mtld3d_create9(c); return; }
    if (!vt_d3d) vt_d3d = VT(IDirect3D9, d3d_ov);
    fprintf(stderr, "[d3d9] Direct3DCreate9(sdk %#x)\n", ARG(c, 0));
    RET(c, newobj(vt_d3d, 0, 0, 0), 1);
}
static void Direct3DCreate9Ex_(CPU *c) {
    if (d3d9_mtld3d_active()) { d3d9_mtld3d_create9_ex(c); return; }
    RET(c, D3DERR_NOTAVAILABLE, 2);
}
static void D3DPERF_SetOptions_(CPU *c) { RET(c, 0, 1); }

const ShimTable d3d9_shims = { (const Shim[]){ {"Direct3DCreate9", Direct3DCreate9_}, {"Direct3DCreate9Ex", Direct3DCreate9Ex_}, {"D3DPERF_SetOptions", D3DPERF_SetOptions_} }, 3 };

// ---- entry points for d3dx9.c ------------------------------------------------------------------
uint32_t d3d9_create_texture(uint32_t dev, int cube, uint32_t w, uint32_t h, uint32_t levels, uint32_t usage, uint32_t fmt, uint32_t pool) {
    if (d3d9_mtld3d_active()) return d3d9_mtld3d_create_texture(dev, cube, w, h, levels, usage, fmt, pool);
    make_vtables();
    return new_texture(dev, cube ? K_CUBE : K_TEX, w, h, levels, usage, fmt, pool);
}
uint32_t d3d9_texture_level_data(uint32_t tex, uint32_t face, uint32_t level, uint32_t *pitch, uint32_t *size) {
    if (d3d9_mtld3d_active()) return d3d9_mtld3d_texture_level_data(tex, face, level, pitch, size);
    uint32_t s = tex_surf(tex, face, level);
    if (!s) return 0;
    *pitch = G32(OBJ_F(s, S_PITCH));
    uint32_t p, sz; level_layout(G32(OBJ_F(s, S_FMT)), G32(OBJ_F(s, S_W)), G32(OBJ_F(s, S_H)), &p, &sz);
    *size = sz;
    return surf_pin(s);                               // unpinned by d3d9_texture_dirty
}
void d3d9_texture_dirty(uint32_t tex) {
    if (d3d9_mtld3d_active()) { d3d9_mtld3d_texture_dirty(tex); return; }
    d3d9_texture_check(tex,0,"dirty-before");
    for (uint32_t f = 0; f < G32(OBJ_F(tex, T_FACES)); f++)
        for (uint32_t l = 0; l < G32(OBJ_F(tex, T_LEVELS)); l++) { surf_unpin(tex_surf(tex, f, l)); d3d_backend_dirty(tex_surf(tex, f, l)); }
}
static int surf_load_fmt_supported(uint32_t f) {
    return f == 20 || f == 21 || f == 22 || f == 23 || f == 32 || f == 33;
}
static int convert_surface_rows(uint8_t *dst, uint32_t dst_pitch, uint32_t dst_fmt,
                                const uint8_t *src, uint32_t src_pitch, uint32_t src_fmt,
                                uint32_t w, uint32_t h) {
    if (!surf_load_fmt_supported(src_fmt) || !surf_load_fmt_supported(dst_fmt) || dst_fmt == 23)
        return 0;
    uint32_t sbpp = (uint32_t)d3d_fmt_bpp(src_fmt), dbpp = (uint32_t)d3d_fmt_bpp(dst_fmt);
    if (!sbpp || !dbpp) return 0;
    if (src_pitch && w * sbpp > src_pitch) w = src_pitch / sbpp;
    if (dst_pitch && w * dbpp > dst_pitch) w = dst_pitch / dbpp;
    uint8_t stack_rgba[1024 * 4];
    uint8_t *rgba = w <= 1024 ? stack_rgba : (uint8_t *)malloc((size_t)w * 4);
    if (!rgba) return 0;
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *sp = src + (size_t)y * src_pitch;
        uint8_t *rp = rgba;
        if (src_fmt == 32) {
            memcpy(rp, sp, (size_t)w * 4);
        } else if (src_fmt == 33) {
            for (uint32_t x = 0; x < w; x++, sp += 4, rp += 4) {
                rp[0] = sp[0]; rp[1] = sp[1]; rp[2] = sp[2]; rp[3] = 255;
            }
        } else if (src_fmt == 21) {
            for (uint32_t x = 0; x < w; x++, sp += 4, rp += 4) {
                rp[0] = sp[2]; rp[1] = sp[1]; rp[2] = sp[0]; rp[3] = sp[3];
            }
        } else if (src_fmt == 22) {
            for (uint32_t x = 0; x < w; x++, sp += 4, rp += 4) {
                rp[0] = sp[2]; rp[1] = sp[1]; rp[2] = sp[0]; rp[3] = 255;
            }
        } else if (src_fmt == 23) {
            for (uint32_t x = 0; x < w; x++, sp += 2, rp += 4) {
                uint16_t c = (uint16_t)(sp[0] | ((uint16_t)sp[1] << 8));
                int r5 = (c >> 11) & 31, g6 = (c >> 5) & 63, b5 = c & 31;
                rp[0] = (uint8_t)((r5 << 3) | (r5 >> 2));
                rp[1] = (uint8_t)((g6 << 2) | (g6 >> 4));
                rp[2] = (uint8_t)((b5 << 3) | (b5 >> 2));
                rp[3] = 255;
            }
        } else {
            for (uint32_t x = 0; x < w; x++, sp += 3, rp += 4) {
                rp[0] = sp[2]; rp[1] = sp[1]; rp[2] = sp[0]; rp[3] = 255;
            }
        }
        uint8_t *dp = dst + (size_t)y * dst_pitch;
        rp = rgba;
        if (dst_fmt == 32) {
            memcpy(dp, rp, (size_t)w * 4);
        } else if (dst_fmt == 33) {
            for (uint32_t x = 0; x < w; x++, rp += 4, dp += 4) {
                dp[0] = rp[0]; dp[1] = rp[1]; dp[2] = rp[2]; dp[3] = 255;
            }
        } else if (dst_fmt == 21) {
            for (uint32_t x = 0; x < w; x++, rp += 4, dp += 4) {
                dp[0] = rp[2]; dp[1] = rp[1]; dp[2] = rp[0]; dp[3] = rp[3];
            }
        } else if (dst_fmt == 22) {
            for (uint32_t x = 0; x < w; x++, rp += 4, dp += 4) {
                dp[0] = rp[2]; dp[1] = rp[1]; dp[2] = rp[0]; dp[3] = 255;
            }
        } else {
            for (uint32_t x = 0; x < w; x++, rp += 4, dp += 3) {
                dp[0] = rp[2]; dp[1] = rp[1]; dp[2] = rp[0];
            }
        }
    }
    if (rgba != stack_rgba) free(rgba);
    return 1;
}
int d3d9_surface_load(uint32_t s, const uint8_t *src, uint32_t src_fmt, uint32_t src_pitch, uint32_t w, uint32_t h) {
    if (d3d9_mtld3d_active()) return d3d9_mtld3d_surface_load(s, src, src_fmt, src_pitch, w, h);
    if (!s || OBJ_KIND(s) != K_SURF || !src) return 0;
    uint32_t dst_w = G32(OBJ_F(s, S_W)), dst_h = G32(OBJ_F(s, S_H)), fmt = G32(OBJ_F(s, S_FMT));
    uint32_t dst_pitch = 0, dst_sz = 0;
    level_layout(fmt, dst_w, dst_h, &dst_pitch, &dst_sz);
    uint32_t d = surf_pin(s);
    if (!d) return 0;
    int blk = d3d_fmt_block(fmt);
    uint32_t copy_w = (w && w < dst_w) ? w : dst_w;
    uint32_t copy_h = (h && h < dst_h) ? h : dst_h;
    if (!blk && src_fmt && src_fmt != fmt &&
        convert_surface_rows(MEM + d, dst_pitch, fmt, src, src_pitch, src_fmt, copy_w, copy_h)) {
        surf_unpin(s);
        d3d_backend_dirty(s);
        return 1;
    }
    uint32_t rows = blk ? ((h ? h : dst_h) + 3) / 4 : copy_h;
    uint32_t dst_rows = blk ? (dst_h + 3) / 4 : dst_h;
    if (rows > dst_rows) rows = dst_rows;
    uint32_t row_bytes = src_pitch < dst_pitch ? src_pitch : dst_pitch;
    for (uint32_t r = 0; r < rows; r++)
        memcpy(MEM + d + (size_t)r * dst_pitch, src + (size_t)r * src_pitch, row_bytes);
    surf_unpin(s);
    d3d_backend_dirty(s);
    return 1;
}
static int clamp_u8(int v) { return v < 0 ? 0 : (v > 255 ? 255 : v); }

static uint16_t pack_rgb565(int r, int g, int b) {
    int r5 = (clamp_u8(r) * 31 + 127) / 255;
    int g6 = (clamp_u8(g) * 63 + 127) / 255;
    int b5 = (clamp_u8(b) * 31 + 127) / 255;
    return (uint16_t)((r5 << 11) | (g6 << 5) | b5);
}

static void unpack_rgb565(uint16_t c, int *r, int *g, int *b) {
    int r5 = (c >> 11) & 31, g6 = (c >> 5) & 63, b5 = c & 31;
    *r = (r5 << 3) | (r5 >> 2);
    *g = (g6 << 2) | (g6 >> 4);
    *b = (b5 << 3) | (b5 >> 2);
}

static int dxt_kind(uint32_t fmt) {
    if (fmt == FOURCC('D', 'X', 'T', '1')) return 1;
    if (fmt == FOURCC('D', 'X', 'T', '2')) return 2;
    if (fmt == FOURCC('D', 'X', 'T', '3')) return 3;
    if (fmt == FOURCC('D', 'X', 'T', '4')) return 4;
    if (fmt == FOURCC('D', 'X', 'T', '5')) return 5;
    return 0;
}

static void encode_bc1_block(const uint8_t rgba[16][4], uint8_t out[8], int allow_1bit_alpha) {
    int has_trans = 0;
    if (allow_1bit_alpha) {
        for (int i = 0; i < 16; i++) {
            if (rgba[i][3] < 128) { has_trans = 1; break; }
        }
    }
    int active[16], nact = 0;
    int minc[3] = {255, 255, 255}, maxc[3] = {0, 0, 0};
    double mean[3] = {0.0, 0.0, 0.0};
    for (int i = 0; i < 16; i++) {
        active[i] = !has_trans || rgba[i][3] >= 128;
        if (!active[i]) continue;
        nact++;
        for (int c = 0; c < 3; c++) {
            int v = rgba[i][c];
            if (v < minc[c]) minc[c] = v;
            if (v > maxc[c]) maxc[c] = v;
            mean[c] += (double)v;
        }
    }
    if (nact == 0) {
        memset(out, 0, 4);
        memset(out + 4, 0xFF, 4);
        return;
    }
    for (int c = 0; c < 3; c++) mean[c] /= (double)nact;

    double vx = (double)(maxc[0] - minc[0]);
    double vy = (double)(maxc[1] - minc[1]);
    double vz = (double)(maxc[2] - minc[2]);
    uint16_t c0, c1;
    if (vx == 0.0 && vy == 0.0 && vz == 0.0) {
        c0 = c1 = pack_rgb565(minc[0], minc[1], minc[2]);
    } else {
        for (int it = 0; it < 4; it++) {
            double len = sqrt(vx * vx + vy * vy + vz * vz);
            if (len > 1e-9) { vx /= len; vy /= len; vz /= len; }
            double nx = 0.0, ny = 0.0, nz = 0.0;
            for (int i = 0; i < 16; i++) {
                if (!active[i]) continue;
                double dx = (double)rgba[i][0] - mean[0];
                double dy = (double)rgba[i][1] - mean[1];
                double dz = (double)rgba[i][2] - mean[2];
                double d = dx * vx + dy * vy + dz * vz;
                nx += dx * d; ny += dy * d; nz += dz * d;
            }
            if (nx * nx + ny * ny + nz * nz > 1e-9) { vx = nx; vy = ny; vz = nz; }
        }
        double len = sqrt(vx * vx + vy * vy + vz * vz);
        if (len > 1e-9) { vx /= len; vy /= len; vz /= len; }
        double tmin = 1e9, tmax = -1e9;
        int i_min = -1, i_max = -1;
        for (int i = 0; i < 16; i++) {
            if (!active[i]) continue;
            double d = ((double)rgba[i][0] - mean[0]) * vx +
                       ((double)rgba[i][1] - mean[1]) * vy +
                       ((double)rgba[i][2] - mean[2]) * vz;
            if (d < tmin) { tmin = d; i_min = i; }
            if (d > tmax) { tmax = d; i_max = i; }
        }
        c0 = pack_rgb565(rgba[i_max][0], rgba[i_max][1], rgba[i_max][2]);
        c1 = pack_rgb565(rgba[i_min][0], rgba[i_min][1], rgba[i_min][2]);
    }

    if (has_trans) {
        if (c0 > c1) { uint16_t tmp = c0; c0 = c1; c1 = tmp; }
    } else {
        if (c0 < c1) { uint16_t tmp = c0; c0 = c1; c1 = tmp; }
    }

    int p[4][3];
    unpack_rgb565(c0, &p[0][0], &p[0][1], &p[0][2]);
    unpack_rgb565(c1, &p[1][0], &p[1][1], &p[1][2]);
    int n_opaque = has_trans ? 3 : 4;
    if (has_trans) {
        for (int c = 0; c < 3; c++) p[2][c] = (p[0][c] + p[1][c]) / 2;
    } else if (c0 != c1) {
        for (int c = 0; c < 3; c++) {
            p[2][c] = (2 * p[0][c] + p[1][c]) / 3;
            p[3][c] = (p[0][c] + 2 * p[1][c]) / 3;
        }
    } else {
        for (int c = 0; c < 3; c++) p[2][c] = p[3][c] = p[0][c];
    }

    uint32_t bits = 0;
    if (c0 == c1 && !has_trans) {
        bits = 0;
    } else {
        for (int i = 0; i < 16; i++) {
            uint32_t best = 3;
            if (!has_trans || rgba[i][3] >= 128) {
                int best_err = 0x7fffffff;
                best = 0;
                for (int k = 0; k < n_opaque; k++) {
                    int dr = (int)rgba[i][0] - p[k][0];
                    int dg = (int)rgba[i][1] - p[k][1];
                    int db = (int)rgba[i][2] - p[k][2];
                    int err = dr * dr + dg * dg + db * db;
                    if (err < best_err) { best_err = err; best = (uint32_t)k; }
                }
            }
            bits |= best << (2 * i);
        }
    }

    out[0] = (uint8_t)(c0 & 0xff); out[1] = (uint8_t)(c0 >> 8);
    out[2] = (uint8_t)(c1 & 0xff); out[3] = (uint8_t)(c1 >> 8);
    out[4] = (uint8_t)(bits & 0xff); out[5] = (uint8_t)((bits >> 8) & 0xff);
    out[6] = (uint8_t)((bits >> 16) & 0xff); out[7] = (uint8_t)((bits >> 24) & 0xff);
}

static void encode_bc2_alpha(const uint8_t rgba[16][4], uint8_t out[8]) {
    uint64_t bits = 0;
    for (int i = 0; i < 16; i++) {
        uint64_t a4 = (uint64_t)((rgba[i][3] * 15 + 127) / 255);
        bits |= (a4 & 0xfu) << (4 * i);
    }
    for (int i = 0; i < 8; i++) out[i] = (uint8_t)((bits >> (8 * i)) & 0xffu);
}

static uint64_t eval_bc3_alpha(const uint8_t rgba[16][4], uint8_t a0, uint8_t a1, uint64_t *out_err) {
    int pal[8];
    pal[0] = a0; pal[1] = a1;
    if (a0 > a1) {
        for (int k = 1; k <= 6; k++) pal[k + 1] = ((7 - k) * a0 + k * a1) / 7;
    } else {
        for (int k = 1; k <= 4; k++) pal[k + 1] = ((5 - k) * a0 + k * a1) / 5;
        pal[6] = 0;
        pal[7] = 255;
    }
    uint64_t bits = 0, err = 0;
    for (int i = 0; i < 16; i++) {
        int a = rgba[i][3], best_k = 0, best_d = 256;
        for (int k = 0; k < 8; k++) {
            int d = abs(a - pal[k]);
            if (d < best_d) { best_d = d; best_k = k; }
        }
        err += (uint64_t)(best_d * best_d);
        bits |= ((uint64_t)best_k) << (3 * i);
    }
    *out_err = err;
    return bits;
}

static void encode_bc3_alpha(const uint8_t rgba[16][4], uint8_t out[8]) {
    uint8_t amin = 255, amax = 0, in_min = 255, in_max = 0;
    for (int i = 0; i < 16; i++) {
        uint8_t a = rgba[i][3];
        if (a < amin) amin = a;
        if (a > amax) amax = a;
        if (a > 0 && a < 255) {
            if (a < in_min) in_min = a;
            if (a > in_max) in_max = a;
        }
    }
    if (amin == amax) {
        out[0] = amax; out[1] = amin;
        memset(out + 2, 0, 6);
        return;
    }
    uint8_t best_a0 = amax, best_a1 = amin;
    uint64_t best_err = 0;
    uint64_t best_bits = eval_bc3_alpha(rgba, best_a0, best_a1, &best_err);
    if ((amin == 0 || amax == 255) && in_min <= in_max) {
        uint64_t err6 = 0;
        uint64_t bits6 = eval_bc3_alpha(rgba, in_min, in_max, &err6);
        if (err6 < best_err) { best_a0 = in_min; best_a1 = in_max; best_bits = bits6; }
    }
    out[0] = best_a0;
    out[1] = best_a1;
    for (int i = 0; i < 6; i++) out[2 + i] = (uint8_t)((best_bits >> (8 * i)) & 0xffu);
}

static void compress_rgba_to_dxt(const uint8_t *rgba, uint32_t w, uint32_t h, uint32_t dfmt,
                                 uint8_t *dst_mem, uint32_t dst_pitch) {
    int kind = dxt_kind(dfmt);
    int premul = (kind == 2 || kind == 4);
    uint32_t bx_n = (w + 3) / 4, by_n = (h + 3) / 4;
    uint32_t bsz = (kind == 1) ? 8u : 16u;
    for (uint32_t by = 0; by < by_n; by++) {
        for (uint32_t bx = 0; bx < bx_n; bx++) {
            uint8_t block[16][4];
            for (uint32_t y = 0; y < 4; y++) {
                uint32_t py = (by * 4 + y < h) ? (by * 4 + y) : (h - 1);
                for (uint32_t x = 0; x < 4; x++) {
                    uint32_t px = (bx * 4 + x < w) ? (bx * 4 + x) : (w - 1);
                    const uint8_t *sp = rgba + ((size_t)py * w + px) * 4;
                    uint8_t *dp = block[y * 4 + x];
                    if (premul) {
                        uint32_t a = sp[3];
                        dp[0] = (uint8_t)((sp[0] * a + 127) / 255);
                        dp[1] = (uint8_t)((sp[1] * a + 127) / 255);
                        dp[2] = (uint8_t)((sp[2] * a + 127) / 255);
                        dp[3] = (uint8_t)a;
                    } else {
                        dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2]; dp[3] = sp[3];
                    }
                }
            }
            uint8_t *out = dst_mem + (size_t)by * dst_pitch + (size_t)bx * bsz;
            if (kind == 1) {
                encode_bc1_block(block, out, 1);
            } else if (kind == 2 || kind == 3) {
                encode_bc2_alpha(block, out);
                encode_bc1_block(block, out + 8, 0);
            } else {
                encode_bc3_alpha(block, out);
                encode_bc1_block(block, out + 8, 0);
            }
        }
    }
}

// Non-static wrappers so d3d9_mtld3d.c can reuse the encoder (texture_copy_test.c
// still includes this file directly and calls the static helpers above).
int d3d9_dxt_kind(uint32_t fmt) { return dxt_kind(fmt); }
void d3d9_compress_rgba_to_dxt(const uint8_t *rgba, uint32_t w, uint32_t h, uint32_t fmt,
                               uint8_t *dst_mem, uint32_t dst_pitch) {
    compress_rgba_to_dxt(rgba, w, h, fmt, dst_mem, dst_pitch);
}

static int unpack_cpu_surf_to_rgba(uint32_t src, uint32_t w, uint32_t h, uint8_t *rgba) {
    uint32_t fmt = G32(OBJ_F(src, S_FMT));
    if (fmt != 20 && fmt != 21 && fmt != 22 && fmt != 32 && fmt != 33) return 0;
    uint32_t bpp = (uint32_t)d3d_fmt_bpp(fmt), spitch = G32(OBJ_F(src, S_PITCH));
    uint32_t sptr = surf_pin(src);
    if (!sptr) return 0;
    uint64_t need = (uint64_t)(h - 1) * spitch + (uint64_t)w * bpp;
    int ok = need <= gsize(sptr);
    if (ok) {
        const uint8_t *base = MEM + sptr;
        for (uint32_t y = 0; y < h; y++) {
            const uint8_t *sp = base + (size_t)y * spitch;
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
            } else {
                for (uint32_t x = 0; x < w; x++, sp += 3, dp += 4) {
                    dp[0] = sp[2]; dp[1] = sp[1]; dp[2] = sp[0]; dp[3] = 255;
                }
            }
        }
    }
    surf_unpin(src);
    return ok;
}

int d3d9_load_surface_from_surface(uint32_t dst, uint32_t drect, uint32_t src, uint32_t srect, uint32_t filter, uint32_t caller) {
    if (d3d9_mtld3d_active()) return d3d9_mtld3d_load_surface_from_surface(dst, drect, src, srect, filter, caller);
    if (!src || !dst || OBJ_KIND(src) != K_SURF || OBJ_KIND(dst) != K_SURF) return 0;
    if (src == dst) return 1;
    uint32_t sfmt = G32(OBJ_F(src, S_FMT)), dfmt = G32(OBJ_F(dst, S_FMT));
    uint32_t sw = G32(OBJ_F(src, S_W)), sh = G32(OBJ_F(src, S_H));
    uint32_t dw = G32(OBJ_F(dst, S_W)), dh = G32(OBJ_F(dst, S_H));
    uint32_t susage = G32(OBJ_F(src, S_USAGE)), dusage = G32(OBJ_F(dst, S_USAGE));
    if (dusage & 1) {
        d3d_backend_stretch(&g_d3d, src, srect, dst, drect, filter);
        return 1;
    }
    uint32_t sx0 = srect ? G32(srect) : 0, sy0 = srect ? G32(srect + 4) : 0;
    uint32_t sx1 = srect ? G32(srect + 8) : sw, sy1 = srect ? G32(srect + 12) : sh;
    uint32_t dx0 = drect ? G32(drect) : 0, dy0 = drect ? G32(drect + 4) : 0;
    uint32_t dx1 = drect ? G32(drect + 8) : dw, dy1 = drect ? G32(drect + 12) : dh;
    if (!(susage & 1) && sfmt == dfmt && sx1 > sx0 && sy1 > sy0 && (sx1 - sx0) == (dx1 - dx0) && (sy1 - sy0) == (dy1 - dy0)) {
        return copy_surface_rects(src, sx0, sy0, sx1, sy1, dst, dx0, dy0, caller);
    }
    if (!d3d_fmt_block(dfmt)) {
        d3d_backend_readback(&g_d3d, src, dst);
        d3d_backend_dirty(dst);
        return 1;
    }
    if (dxt_kind(dfmt) && dw > 0 && dh > 0) {
        uint8_t *rgba = malloc((size_t)dw * dh * 4);
        if (!rgba) return 0;
        int have_rgba = 0;
        if (!(susage & 1) && sw == dw && sh == dh &&
            sx0 == 0 && sy0 == 0 && sx1 == sw && sy1 == sh &&
            dx0 == 0 && dy0 == 0 && dx1 == dw && dy1 == dh) {
            have_rgba = unpack_cpu_surf_to_rgba(src, dw, dh, rgba);
        }
        if (!have_rgba) {
            uint32_t tmp = new_surface(OBJ_DEV(dst), dw, dh, 32, 0, 2, 0, 0, 0, 0);
            if (tmp) {
                d3d_backend_readback(&g_d3d, src, tmp);
                have_rgba = unpack_cpu_surf_to_rgba(tmp, dw, dh, rgba);
                d3d_backend_release(tmp);
                free_obj(tmp);
            }
        }
        int ok = 0;
        if (have_rgba) {
            uint32_t dptr = surf_pin(dst), dpitch = G32(OBJ_F(dst, S_PITCH));
            uint64_t need = (uint64_t)(((dh + 3) / 4) - 1) * dpitch + (uint64_t)((dw + 3) / 4) * (uint32_t)d3d_fmt_block(dfmt);
            if (dptr && need <= gsize(dptr)) {
                compress_rgba_to_dxt(rgba, dw, dh, dfmt, MEM + dptr, dpitch);
                static unsigned ctraced;
                if (__atomic_fetch_add(&ctraced, 1, __ATOMIC_RELAXED) < 16)
                    fprintf(stderr, "[d3d-load] compress fmt=%#x <- %#x %ux%u caller=%#x\n", dfmt, sfmt, dw, dh, caller);
                ok = 1;
            }
            if (dptr) surf_unpin(dst);
            if (ok) d3d_backend_dirty(dst);
        }
        free(rgba);
        return ok;
    }
    return 0;
}
