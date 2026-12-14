// fnv-re recomp runtime — shared by every generated translation unit.
//
// Value model (M0, correctness first): every P-code value is an unsigned __int128 holding the
// varnode's little-endian bytes; ops mask results to the output size. Floats are converted from /
// to their storage format (4 = float, 8 = double, 10 = x87 extended) around each operation.
// x87 arithmetic runs in double — the MSVC CRT sets precision control to 53 bits, so this matches
// the hardware as the game actually runs it.
#pragma once
#include <stdint.h>
#include <string.h>
#include <math.h>
#if defined(__aarch64__)
#include <arm_neon.h>   // MOVMSKPS/MINPS/... SIMD fast paths (scalar fallbacks below)
#endif

// RT_MUSTTAIL: a direct guest tail jump compiles to a plain `b` (no stack frame growth) when the
// target has the same CPU* signature. Clang-only; other compilers just use a normal call + return.
#ifndef RT_MUSTTAIL
#if defined(__has_attribute)
#if __has_attribute(musttail) && defined(__clang__)
#define RT_MUSTTAIL __attribute__((musttail))
#else
#define RT_MUSTTAIL
#endif
#else
#define RT_MUSTTAIL
#endif
#endif

typedef unsigned __int128 U;
typedef __int128 S;

#define REGFILE_SIZE 8960
typedef struct CPU { uint8_t r[REGFILE_SIZE]; } CPU;
// Ghidra's x86 model shifts ST0..ST7 instead of tracking the x87 TOP field. The emitter keeps TOP
// in this spare register-file byte and merges it into FPUStatusWord before anything reads it.
#define REG_TOP 8900
#define REG_FPUSW 4258
#define TOPADJ(R, d) ((R)[REG_TOP] = (uint8_t)(((R)[REG_TOP] + (d)) & 7))
#define SYNC_FPUSW(R) ST((R) + REG_FPUSW, (LD((R) + REG_FPUSW, 2) & ~(U)0x3800) | ((U)(R)[REG_TOP] << 11), 2)

// Base of the 4 GB guest address space. The host maps it at RT_MEM_BASE; generated code built with
// -DRT_FIXED_MEM uses that constant instead of loading the pointer (a byte store could alias the
// global, so the compiler would otherwise reload it before nearly every guest access).
#define RT_MEM_BASE 0x300000000000ULL
#ifdef RT_FIXED_MEM
#define MEM ((uint8_t *)RT_MEM_BASE)
#else
extern uint8_t *MEM;
#endif
extern int64_t rt_budget;     // loop guard: decremented on every taken branch
typedef void (*GuestFn)(CPU *);

void rt_trap(CPU *c, int code, uint32_t addr) __attribute__((noreturn));
enum { TRAP_BUDGET = 1, TRAP_BRANCHIND = 2, TRAP_DIV0 = 3, TRAP_FALLOUT = 4, TRAP_UNSUPPORTED = 5 };

static inline U MASK(int n) { return n >= 16 ? ~(U)0 : (((U)1 << (8 * n)) - 1); }
static inline U LD(const uint8_t *p, int n) { U v = 0; memcpy(&v, p, n); return v; }
static inline void ST(uint8_t *p, U v, int n) { memcpy(p, &v, n); }
static inline uint8_t *GM(U addr) { return MEM + (uint32_t)addr; }
static inline S SX(U v, int n) { int s = 128 - 8 * n; return (S)(v << s) >> s; }

static inline double f80_get(const uint8_t *p) {
    uint64_t m; uint16_t se; memcpy(&m, p, 8); memcpy(&se, p + 8, 2);
    int e = se & 0x7fff;
    uint64_t sign = (uint64_t)(se >> 15) << 63;
    if (e == 0x7fff) {                         // inf / NaN (payload kept: top fraction bits map 1:1)
        uint64_t b = sign | (0x7ffULL << 52) | ((m >> 11) & ((1ULL << 52) - 1));
        if (m << 1) b |= 1ULL << 51;
        double r; memcpy(&r, &b, 8); return r;
    }
    if (m == 0) { double r; memcpy(&r, &sign, 8); return r; }
    int de = e - 16383 + 1023;
    if (de > 0 && de < 0x7ff && (m >> 63)) {   // normal fast path: round the 64-bit mantissa to 53 bits
        uint64_t frac = m << 1;                // drop the explicit integer bit
        uint64_t keep = frac >> 12, rest = frac & 0xfff;
        if (rest > 0x800 || (rest == 0x800 && (keep & 1))) keep++;   // round to nearest even
        uint64_t b = sign + (((uint64_t)de << 52) + keep);           // a carry rolls into the exponent
        double r; memcpy(&r, &b, 8); return r;
    }
    double r = ldexp((double)m, e - 16383 - 63);   // denormal / overflow / unnormal: slow but exact
    return sign ? -r : r;
}
static inline void f80_put(uint8_t *p, double d) {
    uint64_t b; memcpy(&b, &d, 8);
    uint16_t se = (uint16_t)((b >> 63) << 15);
    uint64_t e = (b >> 52) & 0x7ff, f = b & ((1ULL << 52) - 1), m;
    if (e == 0) {
        if (f == 0) m = 0;
        else { int msb = 63 - __builtin_clzll(f); m = f << (63 - msb); se |= (uint16_t)(msb - 1074 + 16383); }
    } else if (e == 0x7ff) { se |= 0x7fff; m = f ? (0xC000000000000000ULL | (f << 11)) : 0x8000000000000000ULL; }
    else { se |= (uint16_t)(e - 1023 + 16383); m = (1ULL << 63) | (f << 11); }
    memcpy(p, &m, 8); memcpy(p + 8, &se, 2);
}
static inline double FG(U v, int n) {
    uint8_t b[16]; memcpy(b, &v, 16);
    if (n == 4) { float f; memcpy(&f, b, 4); return f; }
    if (n == 8) { double d; memcpy(&d, b, 8); return d; }
    return f80_get(b);
}
static inline U FP(double d, int n) {
    U v = 0;
    if (n == 4) { float f = (float)d; memcpy(&v, &f, 4); }
    else if (n == 8) memcpy(&v, &d, 8);
    else { uint8_t b[16] = {0}; f80_put(b, d); memcpy(&v, b, 16); }
    return v;
}
// x86 float->int truncation: out-of-range and NaN give the "integer indefinite" (MIN_INT).
static inline U FTRUNC(double d, int n) {
    double lim = ldexp(1.0, 8 * n - 1);
    if (!(d >= -lim && d < lim)) return ((U)1 << (8 * n - 1)) & MASK(n);
    return (U)(S)(int64_t)d & MASK(n);
}
// x87 FPUControlWord rounding control (bits 10..11 at R+4256) and SSE MXCSR (bits 13..14 at R+4244).
static inline double FRND(const uint8_t *R, double d) {
    switch ((R[4257] >> 2) & 3) {
    case 0: return nearbyint(d);
    case 1: return floor(d);
    case 2: return ceil(d);
    default: return trunc(d);
    }
}
static inline double MXRND(const uint8_t *R, double d) {
    switch ((R[4245] >> 5) & 3) {
    case 0: return nearbyint(d);
    case 1: return floor(d);
    case 2: return ceil(d);
    default: return trunc(d);
    }
}
// x86 NaN propagation: a NaN operand is returned (quieted) instead of the host's default NaN;
// the first operand wins when both are NaN (SSE rule).
// A NaN *created* by an operation (inf-inf, 0*inf, ...) is x86's "real indefinite": negative quiet
// NaN. ARM's default NaN is positive, so it is re-signed.
static inline double XNAN(double r) { return isnan(r) ? -fabs(r) : r; }
// ONE branch per operation: by IEEE-754 a NaN operand always produces a NaN result, so a
// non-NaN _r proves neither operand was NaN and no NaN was created. Only the cold NaN path
// re-examines the operands (first NaN wins, otherwise x86's negative "real indefinite").
#define FBIN(OP, a, na, b, nb, n) ({ double _x = FG(a, na), _y = FG(b, nb); \
    double _r = _x OP _y; \
    U _rv = __builtin_expect(!isnan(_r), 1) ? FP(_r, n) \
           : FP(isnan(_x) ? _x : isnan(_y) ? _y : -fabs(_r), n); \
    _rv; })
static inline U POPC(U v) { return (U)(__builtin_popcountll((uint64_t)v) + __builtin_popcountll((uint64_t)(v >> 64))); }
static inline U SHL(U a, U b, int n) { return b >= (U)(8 * n) ? 0 : (a << (int)b) & MASK(n); }
static inline U SHR(U a, U b, int n) { return b >= (U)(8 * n) ? 0 : (a & MASK(n)) >> (int)b; }
static inline U SAR(U a, U b, int n) { int s = b >= (U)(8 * n) ? 8 * n - 1 : (int)b; return (U)(SX(a, n) >> s) & MASK(n); }
static inline U SCARRY(U a, U b, int n) { S r = SX(a, n) + SX(b, n); return r != SX((U)r, n); }
static inline U SBORROW(U a, U b, int n) { S r = SX(a, n) - SX(b, n); return r != SX((U)r, n); }

// ---- call trace (debug builds: -DRT_CALLTRACE) ------------------------------------------------
#ifdef RT_CALLTRACE
extern _Thread_local uint32_t rt_ct_ring[256];
extern _Thread_local uint32_t rt_ct_pos;
#define RT_ENTER(a) (rt_ct_ring[rt_ct_pos++ & 255] = (a))
#else
#define RT_ENTER(a) ((void)0)
#endif
void rt_calltrace_dump(void);

// ---- whole-program support (M1) ------------------------------------------------------------
enum { TRAP_NOFN = 6, TRAP_INT3 = 7 };
void rt_call(CPU *c, uint32_t guest_addr);   // dispatch an indirect call / tail jump
void rt_fallback(CPU *c, uint32_t guest_addr);   // no native code: interpret (host) or trap (tests)
uint64_t rt_rdtsc(void);
void rt_cpuid(CPU *c);

// SSE lane helpers. Lanes are little-endian 4 x f32 / 8 x u16 inside a U.
static inline float LANEF(U v, int i) { uint32_t b = (uint32_t)(v >> (32 * i)); float f; memcpy(&f, &b, 4); return f; }
static inline U SETF(U v, int i, float f) { uint32_t b; memcpy(&b, &f, 4); U m = (U)0xffffffffu << (32 * i); return (v & ~m) | ((U)b << (32 * i)); }
static inline uint16_t SAT16(int32_t x) { return (uint16_t)(int16_t)(x > 32767 ? 32767 : x < -32768 ? -32768 : x); }
#if defined(__aarch64__) && !defined(RT_NO_NEON)
// NEON fast paths: bit-exact with the scalar reference below (same rounding, same x86 NaN rule).
// -DRT_NO_NEON selects the scalar versions on an arm64 host so tests can compare the two.
static inline float32x4_t RT_F32(U v) { float32x4_t r; memcpy(&r, &v, 16); return r; }
static inline U RT_U32(float32x4_t x) { U v; memset(&v, 0, sizeof v); memcpy(&v, &x, 16); return v; }
static inline uint16x8_t RT_U16(U v) { uint16x8_t r; memcpy(&r, &v, 16); return r; }
static inline U RT_16U(uint16x8_t x) { U v; memset(&v, 0, sizeof v); memcpy(&v, &x, 16); return v; }
static inline uint8x16_t RT_U8(U v) { uint8x16_t r; memcpy(&r, &v, 16); return r; }
static inline U RT_8U(uint8x16_t x) { U v; memset(&v, 0, sizeof v); memcpy(&v, &x, 16); return v; }
static inline U MOVMSKPS(U x) {
    uint32x4_t s = vshrq_n_u32(vreinterpretq_u32_f32(RT_F32(x)), 31);
    return (U)vaddvq_u32(vmulq_u32(s, (uint32x4_t){1u, 2u, 4u, 8u}));
}
// x86 MINPS/MAXPS: dest = (a OP b) ? a : b — returns the SECOND operand on NaN or equal.
static inline U MINPS(U a, U b) {
    float32x4_t va = RT_F32(a), vb = RT_F32(b);
    return RT_U32(vbslq_f32(vcltq_f32(va, vb), va, vb));
}
static inline U MAXPS(U a, U b) {
    float32x4_t va = RT_F32(a), vb = RT_F32(b);
    return RT_U32(vbslq_f32(vcgtq_f32(va, vb), va, vb));
}
static inline U DIVPS(U a, U b) {
    float32x4_t r = vdivq_f32(RT_F32(a), RT_F32(b));
    if (__builtin_expect(vminvq_u32(vceqq_f32(r, r)) != 0, 1)) return RT_U32(r);
    U out = a;                        // cold: at least one lane is NaN, apply the x86 rule
    for (int i = 0; i < 4; i++) {
        float x = LANEF(a, i), y = LANEF(b, i), z = x / y;
        out = SETF(out, i, isnan(z) ? (isnan(x) ? x : isnan(y) ? y : -fabsf(z)) : z);
    }
    return out;
}
// RSQRT/RCP: hardware gives a ~12-bit approximation that differs between CPU vendors; the exact
// value is a legal result and is what the reference emulator produces.
static inline U RSQRTPS(U s) { return RT_U32(vdivq_f32(vdupq_n_f32(1.0f), vsqrtq_f32(RT_F32(s)))); }
static inline U RCPPS(U s) { return RT_U32(vdivq_f32(vdupq_n_f32(1.0f), RT_F32(s))); }
static inline U SQRTPS(U s) {
    float32x4_t r = vsqrtq_f32(RT_F32(s));
    if (__builtin_expect(vminvq_u32(vceqq_f32(r, r)) != 0, 1)) return RT_U32(r);
    U out = s;                        // cold: negative/NaN lanes need the x86 NaN sign
    for (int i = 0; i < 4; i++) {
        float x = LANEF(s, i), y = sqrtf(x);
        out = SETF(out, i, isnan(x) ? x : (isnan(y) ? -fabsf(y) : y));
    }
    return out;
}
static inline U PADDUSW(U a, U b) { return RT_16U(vqaddq_u16(RT_U16(a), RT_U16(b))); }
static inline U PSHUFB(U a, U b, int n) {
    if (n == 16) return RT_8U(vqtbl1q_u8(RT_U8(a), vandq_u8(RT_U8(b), vdupq_n_u8(0x8f))));
    uint8x8_t idx = vand_u8(vget_low_u8(RT_U8(b)), vdup_n_u8(0x87));   // bit7 => zero byte
    return (U)vget_lane_u64(vreinterpret_u64_u8(vtbl1_u8(vget_low_u8(RT_U8(a)), idx)), 0);
}
static inline U PSLLW(U a, U b, int n) {
    uint64_t sh = (uint64_t)b;
    if (sh >= 16) return 0;           // x86 PSLLW zeroes when the count exceeds the element width
    if (n == 16) return RT_16U(vshlq_u16(RT_U16(a), vdupq_n_s16((int16_t)sh)));
    uint16x4_t r = vshl_u16(vget_low_u16(RT_U16(a)), vdup_n_s16((int16_t)sh));
    return (U)vget_lane_u64(vreinterpret_u64_u16(r), 0);
}
static inline U PACKSSDW(U a, U b, int n) {
    uint32x4_t ua = vreinterpretq_u32_f32(RT_F32(a)), ub = vreinterpretq_u32_f32(RT_F32(b));
    if (n == 16)
        return RT_16U(vreinterpretq_u16_s16(vcombine_s16(vqmovn_s32(vreinterpretq_s32_u32(ua)),
                                                        vqmovn_s32(vreinterpretq_s32_u32(ub)))));
    int32x4_t w = vcombine_s32(vget_low_s32(vreinterpretq_s32_u32(ua)), vget_low_s32(vreinterpretq_s32_u32(ub)));
    return (U)vget_lane_u64(vreinterpret_u64_s16(vqmovn_s32(w)), 0);
}
#else
static inline U MOVMSKPS(U x) { U r = 0; for (int i = 0; i < 4; i++) r |= ((x >> (32 * i + 31)) & 1) << i; return r; }
// x86 MINPS/MAXPS: dest = (a OP b) ? a : b — returns the SECOND operand on NaN or equal.
static inline U MINPS(U a, U b) { U r = a; for (int i = 0; i < 4; i++) { float x = LANEF(a, i), y = LANEF(b, i); r = SETF(r, i, x < y ? x : y); } return r; }
static inline U MAXPS(U a, U b) { U r = a; for (int i = 0; i < 4; i++) { float x = LANEF(a, i), y = LANEF(b, i); r = SETF(r, i, x > y ? x : y); } return r; }
static inline U DIVPS(U a, U b) { U r = a; for (int i = 0; i < 4; i++) r = SETF(r, i, (float)FG(FBIN(/, (U)(uint32_t)(a >> (32 * i)), 4, (U)(uint32_t)(b >> (32 * i)), 4, 4), 4)); return r; }
// RSQRT/RCP: hardware gives a ~12-bit approximation that differs between CPU vendors; the exact
// value is a legal result and is what the reference emulator produces.
static inline U RSQRTPS(U s) { U r = s; for (int i = 0; i < 4; i++) r = SETF(r, i, 1.0f / sqrtf(LANEF(s, i))); return r; }
static inline U RCPPS(U s) { U r = s; for (int i = 0; i < 4; i++) r = SETF(r, i, 1.0f / LANEF(s, i)); return r; }
static inline U SQRTPS(U s) { U r = 0; for (int i = 0; i < 4; i++) { float x = LANEF(s, i), y = sqrtf(x); r = SETF(r, i, isnan(x) ? x : (isnan(y) ? -fabsf(y) : y)); } return r; }
static inline U PADDUSW(U a, U b) { U r = 0; for (int i = 0; i < 8; i++) { uint32_t x = (uint32_t)(a >> (16 * i)) & 0xffff, y = (uint32_t)(b >> (16 * i)) & 0xffff, z = x + y; r |= (U)(z > 0xffff ? 0xffff : z) << (16 * i); } return r; }
static inline U PSHUFB(U a, U b, int n) { U r = 0; for (int i = 0; i < n; i++) { uint8_t m = (uint8_t)(b >> (8 * i)); if (!(m & 0x80)) r |= ((a >> (8 * (m & (n - 1)))) & 0xff) << (8 * i); } return r; }
static inline U PSLLW(U a, U b, int n) { uint64_t sh = (uint64_t)b; if (sh >= 16) return 0; U r = 0; for (int i = 0; i < n / 2; i++) r |= (U)(uint16_t)((uint32_t)(uint16_t)(a >> (16 * i)) << sh) << (16 * i); return r; }
static inline U PACKSSDW(U a, U b, int n) { U r = 0; int k = n / 4; for (int i = 0; i < k; i++) { r |= (U)SAT16((int32_t)(uint32_t)(a >> (32 * i))) << (16 * i); r |= (U)SAT16((int32_t)(uint32_t)(b >> (32 * i))) << (16 * (i + k)); } return r; }
#endif
static inline U RSQRTSS(U d, U s) { return SETF(d, 0, 1.0f / sqrtf(LANEF(s, 0))); }
static inline U PSHUFLW(U s, U imm) { U r = s & (~(U)0 << 64); for (int i = 0; i < 4; i++) r |= ((s >> (16 * ((int)(imm >> (2 * i)) & 3))) & 0xffff) << (16 * i); return r; }

// ---- fast path (narrow values, cached registers) ----------------------------------------------
typedef uint64_t V;
typedef int64_t SV;
static inline V MASKV(int n) { return n >= 8 ? ~(V)0 : (((V)1 << (8 * n)) - 1); }
static inline V LDV(const uint8_t *p, int n) { V v = 0; memcpy(&v, p, n); return v; }
static inline void STV(uint8_t *p, V v, int n) { memcpy(p, &v, n); }
static inline SV SXV(V v, int n) { int s = 64 - 8 * n; return (SV)(v << s) >> s; }
static inline V SHLV(V a, V b, int n) { return b >= (V)(8 * n) ? 0 : (a << b) & MASKV(n); }
static inline V SHRV(V a, V b, int n) { return b >= (V)(8 * n) ? 0 : (a & MASKV(n)) >> b; }
static inline V SARV(V a, V b, int n) { int s = b >= (V)(8 * n) ? 8 * n - 1 : (int)b; return (V)(SXV(a, n) >> s) & MASKV(n); }
static inline V SCARRYV(V a, V b, int n) { if (n == 8) { int64_t r; return __builtin_add_overflow((int64_t)a, (int64_t)b, &r); } SV r = SXV(a, n) + SXV(b, n); return r != SXV((V)r, n); }
static inline V SBORROWV(V a, V b, int n) { if (n == 8) { int64_t r; return __builtin_sub_overflow((int64_t)a, (int64_t)b, &r); } SV r = SXV(a, n) - SXV(b, n); return r != SXV((V)r, n); }
static inline double FGV(V v, int n) { if (n == 4) { float f; uint32_t b = (uint32_t)v; memcpy(&f, &b, 4); return f; } double d; memcpy(&d, &v, 8); return d; }
static inline V FPV(double d, int n) { if (n == 4) { float f = (float)d; uint32_t b; memcpy(&b, &f, 4); return b; } V v; memcpy(&v, &d, 8); return v; }
static inline float FG4(V v) { float f; uint32_t b = (uint32_t)v; memcpy(&f, &b, 4); return f; }
static inline V FP4(float f) { uint32_t b; memcpy(&b, &f, 4); return b; }
static inline V FTRUNCV(double d, int n) {
    double lim = n == 8 ? 9223372036854775808.0 : n == 4 ? 2147483648.0 : 32768.0;
    if (!(d >= -lim && d < lim)) return ((V)1 << (8 * n - 1)) & MASKV(n);
    return (V)(int64_t)d & MASKV(n);
}
// Single-precision in, single-precision out: when both operands and the result are 4 bytes (a
// compile-time constant for generated code) the operation runs directly in float. Rounding to
// float after double is innocuous for +,-,*,/ and sqrt when the double has 53 >= 2*24+2 bits, so
// this is bit-identical to the double-widened form and skips two conversions per operand.
#define FBINV(OP, a, na, b, nb, n) ({ \
    V _rv; \
    if ((na) == 4 && (nb) == 4 && (n) == 4) { \
        float _x = FG4(a), _y = FG4(b), _r = _x OP _y; \
        _rv = __builtin_expect(!isnan(_r), 1) ? FP4(_r) \
             : FP4(isnan(_x) ? _x : isnan(_y) ? _y : -fabsf(_r)); \
    } else { \
        double _x = FGV(a, na), _y = FGV(b, nb), _r = _x OP _y; \
        _rv = __builtin_expect(!isnan(_r), 1) ? FPV(_r, n) \
             : FPV(isnan(_x) ? _x : isnan(_y) ? _y : -fabs(_r), n); \
    } \
    _rv; })
#ifdef RT_TEST
#define RT_BRANCH(a) do { if (--rt_budget < 0) rt_trap(c, TRAP_BUDGET, (a)); } while (0)
#else
#define RT_BRANCH(a) ((void)0)
#endif

// ---- guest memory with x86 (TSO) ordering ------------------------------------------------------
// Every guest load is an acquire, every guest store a release (LDAPR / STLR on Apple Silicon), so
// the game's lock-free code sees stores in program order like on x86, and spin-loops re-read
// memory. Misaligned and wide accesses use a plain copy bracketed by full fences.
#ifdef RT_NO_TSO   // measurement only: plain accesses (unsafe for the game's lock-free code)
static inline V LDM(uint32_t a, int n) { V v = 0; memcpy(&v, MEM + a, n); return v; }
static inline void STM(uint32_t a, V v, int n) { memcpy(MEM + a, &v, n); }
#else
#if defined(RT_TSO_RELAXED_LOADS)   // measurement: loads plain (still re-read: relaxed atomics)
static inline V LDM(uint32_t a, int n) {
    uint8_t *p = MEM + a;
    switch (n) {
    case 1: return __atomic_load_n(p, __ATOMIC_RELAXED);
    case 2: return __atomic_load_n((uint16_t *)(void *)p, __ATOMIC_RELAXED);
    case 4: return __atomic_load_n((uint32_t *)(void *)p, __ATOMIC_RELAXED);
    case 8: return __atomic_load_n((uint64_t *)(void *)p, __ATOMIC_RELAXED);
    }
    V v = 0; memcpy(&v, p, n); return v;
}
#else
static inline V LDM(uint32_t a, int n) {
    uint8_t *p = MEM + a;
    switch (n) {
    case 1: return __atomic_load_n(p, __ATOMIC_ACQUIRE);
    case 2: if (!(a & 1)) return __atomic_load_n((uint16_t *)(void *)p, __ATOMIC_ACQUIRE); break;
    case 4: if (!(a & 3)) return __atomic_load_n((uint32_t *)(void *)p, __ATOMIC_ACQUIRE); break;
    case 8: if (!(a & 7)) return __atomic_load_n((uint64_t *)(void *)p, __ATOMIC_ACQUIRE); break;
    }
    V v = 0; memcpy(&v, p, n); __atomic_thread_fence(__ATOMIC_ACQUIRE); return v;
}
#endif
#if defined(RT_TSO_RELAXED_STORES)   // measurement: stores plain
static inline void STM(uint32_t a, V v, int n) {
    uint8_t *p = MEM + a;
    switch (n) {
    case 1: __atomic_store_n(p, (uint8_t)v, __ATOMIC_RELAXED); return;
    case 2: __atomic_store_n((uint16_t *)(void *)p, (uint16_t)v, __ATOMIC_RELAXED); return;
    case 4: __atomic_store_n((uint32_t *)(void *)p, (uint32_t)v, __ATOMIC_RELAXED); return;
    case 8: __atomic_store_n((uint64_t *)(void *)p, (uint64_t)v, __ATOMIC_RELAXED); return;
    }
    memcpy(p, &v, n);
}
#else
static inline void STM(uint32_t a, V v, int n) {
    uint8_t *p = MEM + a;
    switch (n) {
    case 1: __atomic_store_n(p, (uint8_t)v, __ATOMIC_RELEASE); return;
    case 2: if (!(a & 1)) { __atomic_store_n((uint16_t *)(void *)p, (uint16_t)v, __ATOMIC_RELEASE); return; } break;
    case 4: if (!(a & 3)) { __atomic_store_n((uint32_t *)(void *)p, (uint32_t)v, __ATOMIC_RELEASE); return; } break;
    case 8: if (!(a & 7)) { __atomic_store_n((uint64_t *)(void *)p, (uint64_t)v, __ATOMIC_RELEASE); return; } break;
    }
    __atomic_thread_fence(__ATOMIC_RELEASE); memcpy(p, &v, n);
}
#endif
#endif
static inline U LDMW(uint32_t a, int n) { U v = 0; memcpy(&v, MEM + a, n); __atomic_thread_fence(__ATOMIC_ACQUIRE); return v; }
static inline void STMW(uint32_t a, U v, int n) { __atomic_thread_fence(__ATOMIC_RELEASE); memcpy(MEM + a, &v, n); }
void rt_lock(void);
// RT_X87CHECK: report calls / returns made with more x87 values live than the ABI allows
#ifdef RT_X87CHECK
void rt_x87_violation(uint32_t at, int depth, int allowed);
#define X87CHK(at, allowed) do { int _d = (8 - R[REG_TOP]) & 7; if (_d > (allowed)) rt_x87_violation((at), _d, (allowed)); } while (0)
#else
#define X87CHK(at, allowed) ((void)0)
#endif
void rt_unlock(void);

// ---- atomic guest read-modify-write (x86 LOCK-prefixed instructions) ------------------------
// The generated code for a LOCK ADD/SUB/AND/OR/XOR/INC/DEC/XCHG/CMPXCHG calls these instead of
// taking the global rt_lock(). Aligned 1/2/4-byte accesses compile to the ARM64 LSE instructions
// at any -O level (ldaddal/ldclral/ldsetal/ldeoral/swpal/casal) and are atomic without a lock, so
// threads running guest spinlocks make progress. Misaligned (and any other size) still uses the
// old global lock around a plain read-modify-write.
static inline V rt_atomic_rmw(uint32_t a, V val, int n, int op) {
    uint8_t *p = MEM + a;
    if (__builtin_expect(!(a & (uint32_t)(n - 1)) && n <= 4, 1)) {
        switch (n) {
        case 1: {
            uint8_t *q = (uint8_t *)(void *)p; uint8_t e = (uint8_t)val;
            switch (op) {
            case 0: return __atomic_fetch_add(q, e, __ATOMIC_SEQ_CST);
            case 1: return __atomic_fetch_sub(q, e, __ATOMIC_SEQ_CST);
            case 2: return __atomic_fetch_and(q, e, __ATOMIC_SEQ_CST);
            case 3: return __atomic_fetch_or(q, e, __ATOMIC_SEQ_CST);
            default: return __atomic_fetch_xor(q, e, __ATOMIC_SEQ_CST);
            }
        }
        case 2: {
            uint16_t *q = (uint16_t *)(void *)p; uint16_t e = (uint16_t)val;
            switch (op) {
            case 0: return __atomic_fetch_add(q, e, __ATOMIC_SEQ_CST);
            case 1: return __atomic_fetch_sub(q, e, __ATOMIC_SEQ_CST);
            case 2: return __atomic_fetch_and(q, e, __ATOMIC_SEQ_CST);
            case 3: return __atomic_fetch_or(q, e, __ATOMIC_SEQ_CST);
            default: return __atomic_fetch_xor(q, e, __ATOMIC_SEQ_CST);
            }
        }
        case 4: {
            uint32_t *q = (uint32_t *)(void *)p; uint32_t e = (uint32_t)val;
            switch (op) {
            case 0: return __atomic_fetch_add(q, e, __ATOMIC_SEQ_CST);
            case 1: return __atomic_fetch_sub(q, e, __ATOMIC_SEQ_CST);
            case 2: return __atomic_fetch_and(q, e, __ATOMIC_SEQ_CST);
            case 3: return __atomic_fetch_or(q, e, __ATOMIC_SEQ_CST);
            default: return __atomic_fetch_xor(q, e, __ATOMIC_SEQ_CST);
            }
        }
        default: break;
        }
    }
    rt_lock();
    V old = 0; memcpy(&old, p, n);
    V nv = old;
    switch (op) {
    case 0: nv = old + val; break;
    case 1: nv = old - val; break;
    case 2: nv = old & val; break;
    case 3: nv = old | val; break;
    default: nv = old ^ val; break;
    }
    memcpy(p, &nv, n);
    rt_unlock();
    return old;
}
static inline V RT_ATOMIC_FETCH_ADD(uint32_t a, V val, int n) { return rt_atomic_rmw(a, val, n, 0); }
static inline V RT_ATOMIC_FETCH_SUB(uint32_t a, V val, int n) { return rt_atomic_rmw(a, val, n, 1); }
static inline V RT_ATOMIC_FETCH_AND(uint32_t a, V val, int n) { return rt_atomic_rmw(a, val, n, 2); }
static inline V RT_ATOMIC_FETCH_OR(uint32_t a, V val, int n) { return rt_atomic_rmw(a, val, n, 3); }
static inline V RT_ATOMIC_FETCH_XOR(uint32_t a, V val, int n) { return rt_atomic_rmw(a, val, n, 4); }
static inline V RT_ATOMIC_XCHG(uint32_t a, V val, int n) {
    uint8_t *p = MEM + a;
    if (__builtin_expect(!(a & (uint32_t)(n - 1)) && n <= 4, 1)) {
        switch (n) {
        case 1: return __atomic_exchange_n((uint8_t *)(void *)p, (uint8_t)val, __ATOMIC_SEQ_CST);
        case 2: return __atomic_exchange_n((uint16_t *)(void *)p, (uint16_t)val, __ATOMIC_SEQ_CST);
        case 4: return __atomic_exchange_n((uint32_t *)(void *)p, (uint32_t)val, __ATOMIC_SEQ_CST);
        default: break;
        }
    }
    rt_lock();
    V old = 0; memcpy(&old, p, n);
    memcpy(p, &val, n);
    rt_unlock();
    return old;
}
// Returns the value that was in memory; *ok (when non-NULL) receives whether the exchange
// happened, the way __atomic_compare_exchange_n reports it.
static inline V rt_atomic_cas(uint32_t a, V expected, V desired, int n, int *ok) {
    uint8_t *p = MEM + a;
    if (__builtin_expect(!(a & (uint32_t)(n - 1)) && n <= 4, 1)) {
        int done;
        switch (n) {
        case 1: { uint8_t e = (uint8_t)expected;
            done = __atomic_compare_exchange_n((uint8_t *)(void *)p, &e, (uint8_t)desired, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
            if (ok) *ok = done; return e; }
        case 2: { uint16_t e = (uint16_t)expected;
            done = __atomic_compare_exchange_n((uint16_t *)(void *)p, &e, (uint16_t)desired, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
            if (ok) *ok = done; return e; }
        case 4: { uint32_t e = (uint32_t)expected;
            done = __atomic_compare_exchange_n((uint32_t *)(void *)p, &e, (uint32_t)desired, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
            if (ok) *ok = done; return e; }
        default: break;
        }
    }
    rt_lock();
    V old = 0; memcpy(&old, p, n);
    int done = old == (expected & MASKV(n));
    if (done) memcpy(p, &desired, n);
    rt_unlock();
    if (ok) *ok = done;
    return old;
}
static inline V RT_ATOMIC_CMPXCHG(uint32_t a, V expected, V desired, int n) {
    return rt_atomic_cas(a, expected, desired, n, NULL);
}

// ---- x87 registers as doubles ----------------------------------------------------------------
// ST0..ST7 live in the register file as 8-byte doubles (offsets 4352 + 16*i). 80-bit extended
// format exists only where x87 data meets guest memory (FLD/FSTP tbyte, FSAVE...).
typedef double F;
static inline F LDF(const uint8_t *p) { F d; memcpy(&d, p, 8); return d; }
static inline void STF(uint8_t *p, F d) { memcpy(p, &d, 8); }
static inline F LDMF(uint32_t a) { F d = f80_get(MEM + a); __atomic_thread_fence(__ATOMIC_ACQUIRE); return d; }
static inline void STMF(uint32_t a, F d) { __atomic_thread_fence(__ATOMIC_RELEASE); f80_put(MEM + a, d); }
static inline U F2U(F d) { U v = 0; uint8_t b[16] = {0}; f80_put(b, d); memcpy(&v, b, 16); return v; }
static inline F U2F(U v) { uint8_t b[16]; memcpy(b, &v, 16); return f80_get(b); }
#define FBIND(OP, x, y) ({ F _x = (x), _y = (y), _r = _x OP _y; \
    __builtin_expect(!isnan(_r), 1) ? _r : isnan(_x) ? _x : isnan(_y) ? _y : -fabs(_r); })
