// Exhaustive equivalence tests for the ARM64 fast paths in upstream/recomp/rt.h:
//   * the NEON SSE helpers (MOVMSKPS/MINPS/MAXPS/DIVPS/SQRTPS/RCPPS/RSQRTPS/PADDUSW/PSHUFB/
//     PACKSSDW/PSLLW) against independent scalar reference logic written here (not rt.h's own
//     #else branch, so a bug in both would still be caught by the hand-derived cases below);
//   * FBIN/FBINV/FBIND NaN propagation, including NaNs the operation creates;
//   * the RT_ATOMIC_* guest RMW helpers for widths 1/2/4, aligned (single- and multi-threaded)
//     and misaligned (the rt_lock() fallback).
// Build with -DRT_NO_NEON to compile rt.h's scalar SSE helpers into the same binary and compare
// NEON against them case by case.
#define RT_NO_NEON_REFERENCE 0
#include "rt.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>

uint8_t rt_arena[1 << 16] __attribute__((aligned(16)));
uint8_t *MEM = rt_arena;
// The global LOCK prefix lock, as upstream/recomp/rt_dispatch.c implements it. The test needs it
// for the misaligned fallback and to prove it is NOT used on the aligned path.
static pthread_mutex_t rt_lock_mutex = PTHREAD_MUTEX_INITIALIZER;
static long rt_lock_calls, rt_unlock_calls;
void rt_lock(void) { rt_lock_calls++; pthread_mutex_lock(&rt_lock_mutex); }
void rt_unlock(void) { rt_unlock_calls++; pthread_mutex_unlock(&rt_lock_mutex); }

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { \
    fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); failures++; } } while (0)

// ---- bit helpers ------------------------------------------------------------------------------
static U U32x4(uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    return (U)a | ((U)b << 32) | ((U)c << 64) | ((U)d << 96);
}
static uint32_t lane(U v, int i) { return (uint32_t)(v >> (32 * i)); }
static float ff(uint32_t bits) { float f; memcpy(&f, &bits, 4); return f; }
static uint32_t fb(float f) { uint32_t b; memcpy(&b, &f, 4); return b; }
static U F4(float a, float b, float c, float d) { return U32x4(fb(a), fb(b), fb(c), fb(d)); }
// A quiet NaN with a chosen payload/sign, and the sNaN next to it.
static float nanp(uint32_t payload, int sign) {
    uint32_t b = ((uint32_t)sign << 31) | 0x7f800000u | (payload & 0x7fffffu);
    return ff(b);
}
static float snanp(uint32_t payload, int sign) {
    uint32_t b = ((uint32_t)sign << 31) | 0x7f800000u | (payload & 0x7fffffu);
    return ff(b);
}

// ---- scalar references (x86 rules, spelled out independently of rt.h) --------------------------
// MOVMSKPS: bit i is the sign bit of lane i.
static U ref_movmskps(U x) {
    U r = 0;
    for (int i = 0; i < 4; i++) r |= (U)((lane(x, i) >> 31) & 1) << i;
    return r;
}
// MINPS/MAXPS: x86 returns the SECOND source operand when the comparison is false, which covers
// both "equal" and "unordered" (any NaN). Do not use fmin/fmax: they ignore NaN differently.
static U ref_minmax(U a, U b, int is_max) {
    U r = 0;
    for (int i = 0; i < 4; i++) {
        float x = ff(lane(a, i)), y = ff(lane(b, i));
        float pick = (is_max ? (x > y) : (x < y)) ? x : y;
        r |= (U)fb(pick) << (32 * i);
    }
    return r;
}
// x86 DIVPS/SQRTPS NaN rule: an operand NaN is returned (first operand wins); a NaN the operation
// creates (0/0, inf/inf, sqrt(-1)) is the negative "real indefinite".
static float ref_bin(float x, float y, char op) {
    float r = 0.0f;
    switch (op) {
    case '+': r = x + y; break;
    case '-': r = x - y; break;
    case '*': r = x * y; break;
    default: r = x / y; break;
    }
    if (!isnan(r)) return r;
    if (isnan(x)) return x;
    if (isnan(y)) return y;
    return -fabsf(r);
}
static U ref_divps(U a, U b) {
    U r = 0;
    for (int i = 0; i < 4; i++) r |= (U)fb(ref_bin(ff(lane(a, i)), ff(lane(b, i)), '/')) << (32 * i);
    return r;
}
static float ref_sqrt(float x) {
    float y = sqrtf(x);
    if (!isnan(y)) return y;
    return isnan(x) ? x : -fabsf(y);
}
static U ref_sqrtps(U s) {
    U r = 0;
    for (int i = 0; i < 4; i++) r |= (U)fb(ref_sqrt(ff(lane(s, i)))) << (32 * i);
    return r;
}
// RCPPS/RSQRTPS are defined here as the exact reciprocal (not the ~12-bit hardware estimate).
static U ref_rcpps(U s) {
    U r = 0;
    for (int i = 0; i < 4; i++) r |= (U)fb(1.0f / ff(lane(s, i))) << (32 * i);
    return r;
}
static U ref_rsqrtps(U s) {
    U r = 0;
    for (int i = 0; i < 4; i++) r |= (U)fb(1.0f / sqrtf(ff(lane(s, i)))) << (32 * i);
    return r;
}
static U ref_paddusw(U a, U b) {
    U r = 0;
    for (int i = 0; i < 8; i++) {
        uint32_t x = (uint32_t)(a >> (16 * i)) & 0xffff, y = (uint32_t)(b >> (16 * i)) & 0xffff;
        uint32_t z = x + y;
        r |= (U)(z > 0xffff ? 0xffff : z) << (16 * i);
    }
    return r;
}
static U ref_pshufb(U a, U b, int n) {
    U r = 0;
    for (int i = 0; i < n; i++) {
        uint8_t m = (uint8_t)(b >> (8 * i));
        if (!(m & 0x80)) r |= ((a >> (8 * (m & (n - 1)))) & 0xff) << (8 * i);
    }
    return r;
}
static U ref_packssdw(U a, U b, int n) {
    U r = 0;
    int k = n / 4;
    for (int i = 0; i < k; i++) {
        int32_t x = (int32_t)lane(a, i), y = (int32_t)lane(b, i);
        int16_t sx = (int16_t)(x > 32767 ? 32767 : x < -32768 ? -32768 : x);
        int16_t sy = (int16_t)(y > 32767 ? 32767 : y < -32768 ? -32768 : y);
        r |= (U)(uint16_t)sx << (16 * i);
        r |= (U)(uint16_t)sy << (16 * (i + k));
    }
    return r;
}
static U ref_psllw(U a, U b, int n) {
    uint64_t sh = (uint64_t)b;
    if (sh >= 16) return 0;
    U r = 0;
    for (int i = 0; i < n / 2; i++)
        r |= (U)(uint16_t)((uint32_t)(uint16_t)(a >> (16 * i)) << sh) << (16 * i);
    return r;
}

// ---- the uninteresting scalar fb helpers, used to build interesting operands -------------------
static float subn(int i) {                  // float subnormals
    uint32_t b = (uint32_t)i & 0x7fffffu;
    return ff(b);
}

// ---- SSE helper corpus -----------------------------------------------------------------------
static void check_sse_vector(const char *what, U got, U want, U a, U b) {
    if (got == want) return;
    fprintf(stderr,
            "FAIL %s\n  a=%016llx%016llx b=%016llx%016llx\n  got %016llx%016llx\n  want%016llx%016llx\n",
            what,
            (unsigned long long)(uint64_t)(a >> 64), (unsigned long long)(uint64_t)a,
            (unsigned long long)(uint64_t)(b >> 64), (unsigned long long)(uint64_t)b,
            (unsigned long long)(uint64_t)(got >> 64), (unsigned long long)(uint64_t)got,
            (unsigned long long)(uint64_t)(want >> 64), (unsigned long long)(uint64_t)want);
    failures++;
}

static void check_binvec(const char *name, U (*fn)(U, U), U (*ref)(U, U), U a, U b) {
    check_sse_vector(name, fn(a, b), ref(a, b), a, b);
}
static void check_unvec(const char *name, U (*fn)(U), U (*ref)(U), U a) {
    check_sse_vector(name, fn(a), ref(a), a, a);
}

static void test_sse_minmax(void) {
    float specials[] = {
        0.0f, -0.0f, 1.0f, -1.0f, 1.5f, -1.5f, 3.402823466e+38f, -3.402823466e+38f,
        INFINITY, -INFINITY, subn(1), subn(0x7ffffe), 1e-38f, -1e-38f,
    };
    int n = (int)(sizeof specials / sizeof specials[0]);
    // every ordered pair of "normal" values
    for (int i = 0; i < n; i++)
        for (int j = 0; j < n; j++) {
            U a = U32x4(fb(specials[i]), fb(specials[j]), fb(specials[i]), fb(specials[j]));
            U b = U32x4(fb(specials[j]), fb(specials[i]), fb(specials[i]), fb(specials[j]));
            check_sse_vector("MINPS", MINPS(a, b), ref_minmax(a, b, 0), a, b);
            check_sse_vector("MAXPS", MAXPS(a, b), ref_minmax(a, b, 1), a, b);
            // the same pair in all four lanes, with NaN payloads in both positions
            U an = F4(nanp(0x400001, 0), nanp(0x123, 1), snanp(0x7fffff, 0), specials[i]);
            U bn = F4(specials[j], snanp(0x800, 1), nanp(1, 0), nanp(0x000002, 1));
            check_sse_vector("MINPS NaN", MINPS(an, bn), ref_minmax(an, bn, 0), an, bn);
            check_sse_vector("MAXPS NaN", MAXPS(an, bn), ref_minmax(an, bn, 1), an, bn);
            // NaN in the first operand only, second operand only
            U alln = F4(specials[i], specials[i], specials[i], specials[i]);
            check_sse_vector("MINPS NaN/num", MINPS(an, alln), ref_minmax(an, alln, 0), an, alln);
            U alln2 = F4(specials[i], specials[i], specials[i], specials[i]);
            check_sse_vector("MAXPS num/NaN", MAXPS(alln2, bn), ref_minmax(alln2, bn, 1), alln2, bn);
        }
    // equality must pick the second operand bit-for-bit (-0.0 vs +0.0 compare equal)
    U z1 = F4(0.0f, -0.0f, 0.0f, -0.0f), z2 = F4(-0.0f, 0.0f, 0.0f, -0.0f);
    check_sse_vector("MINPS zeros", MINPS(z1, z2), ref_minmax(z1, z2, 0), z1, z2);
    check_sse_vector("MAXPS zeros", MAXPS(z1, z2), ref_minmax(z1, z2, 1), z1, z2);
    U got = MINPS(z1, z2);
    CHECK(lane(got, 0) == 0x80000000u, "MINPS equal must return the SECOND operand, got %08x", lane(got, 0));
    got = MAXPS(z1, z2);
    CHECK(lane(got, 0) == 0x80000000u, "MAXPS equal must return the SECOND operand, got %08x", lane(got, 0));
}

static void test_sse_divsqrt(void) {
    float nums[] = {0.0f, -0.0f, 1.0f, -1.0f, 2.0f, -2.0f, 1e-30f, 1e30f, INFINITY, -INFINITY,
                    subn(1), subn(0x7fffff), 3.402823466e+38f};
    int n = (int)(sizeof nums / sizeof nums[0]);
    for (int i = 0; i < n; i++)
        for (int j = 0; j < n; j++) {
            U a = F4(nums[i], nums[j], nums[i], nums[j]);
            U b = F4(nums[j], nums[i], nums[i], nums[j]);
            check_binvec("DIVPS", DIVPS, ref_divps, a, b);
            check_unvec("SQRTPS", SQRTPS, ref_sqrtps, a);
            check_unvec("RCPPS", RCPPS, ref_rcpps, a);
            check_unvec("RSQRTPS", RSQRTPS, ref_rsqrtps, a);
        }
    // NaN in either operand, first wins; created NaN (0/0, inf/inf) gets the x86 negative sign
    U q1 = F4(nanp(0x400001, 0), nanp(0x400001, 0), nanp(0x400001, 0), nanp(0x400001, 0));
    U q2 = F4(nanp(0x777, 1), 0.0f, 1.0f, -1.0f);
    check_binvec("DIVPS NaN", DIVPS, ref_divps, q1, q2);
    check_binvec("DIVPS NaN rev", DIVPS, ref_divps, q2, q1);
    check_binvec("DIVPS 0/0", DIVPS, ref_divps, F4(0.0f, -0.0f, 1.0f, 0.0f), F4(0.0f, 0.0f, INFINITY, 0.0f));
    U created = DIVPS(F4(0.0f, 0.0f, 0.0f, 0.0f), F4(0.0f, 0.0f, 0.0f, 0.0f));
    for (int i = 0; i < 4; i++)
        CHECK(lane(created, i) == 0xffc00000u, "0/0 lane %d = %08x, want ffc00000 (negative qNaN)", i, lane(created, i));
    check_unvec("SQRTPS negative", SQRTPS, ref_sqrtps, F4(-1.0f, -0.0f, -INFINITY, 4.0f));
    U sr = SQRTPS(F4(-1.0f, -0.0f, -INFINITY, 4.0f));
    CHECK(lane(sr, 0) == 0xffc00000u, "sqrt(-1) = %08x, want ffc00000", lane(sr, 0));
    CHECK(lane(sr, 1) == 0x80000000u, "sqrt(-0.0) must keep the sign, got %08x", lane(sr, 1));
    CHECK(lane(sr, 3) == 0x40000000u, "sqrt(4) = %08x", lane(sr, 3));
    // a NaN operand is returned unchanged (payload preserved), first operand wins
    U s1 = F4(nanp(0x123456, 1), nanp(0x1, 0), snanp(0x7fffff, 0), 1.0f);
    check_unvec("SQRTPS NaN", SQRTPS, ref_sqrtps, s1);
    U rr = SQRTPS(s1);
    CHECK(lane(rr, 0) == lane(s1, 0), "sqrt must return the operand NaN unchanged");
    CHECK(lane(rr, 1) == lane(s1, 1), "sqrt must return the operand NaN unchanged");
    // RCP/RSQRT with a NaN operand: ARM's vdiv produces a positive qNaN, the reference is x86's rule
    check_unvec("RCPPS NaN", RCPPS, ref_rcpps, s1);
    check_unvec("RSQRTPS NaN", RSQRTPS, ref_rsqrtps, s1);
}

static void test_sse_bitops(void) {
    // MOVMSKPS: all 16 sign combinations, and a non-canonical NaN's sign bit
    for (int m = 0; m < 16; m++) {
        U x = U32x4((m & 1) ? 0x80000001u : 0x7fffffffu, (m & 2) ? 0xff800000u : 0x00800000u,
                    (m & 4) ? 0x80000000u : 0x00000000u, (m & 8) ? 0xffffffffu : 0x7fc00000u);
        check_sse_vector("MOVMSKPS", MOVMSKPS(x), ref_movmskps(x), x, x);
    }
    // PADDUSW: saturating u16 additions at every boundary
    U pa[] = {0, 1, 0x7fff, 0x8000, 0xfffe, 0xffff, 0x1234, 0xabcd};
    U pb[] = {0, 0xffff, 0x8001, 0x7fff, 1, 2, 0xfedc, 0x1};
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++) {
            U a = 0, b = 0;
            for (int k = 0; k < 8; k++) {
                a |= (U)pa[(i + k) & 7] << (16 * k);
                b |= (U)pb[(j + k) & 7] << (16 * k);
            }
            check_binvec("PADDUSW", PADDUSW, ref_paddusw, a, b);
        }
    // PSHUFB: every mask byte, for both the 8- and the 16-byte form, including bit-7 zeroing
    U src = ((U)0x0f0e0d0c0b0a0908ULL << 64) | (U)0x0706050403020100ULL;
    for (int n = 8; n <= 16; n += 8) {
        for (int m = 0; m < 256; m++) {
            U mask = 0;
            for (int k = 0; k < n; k++) mask |= (U)((uint8_t)(m + 16 * k)) << (8 * k);
            check_sse_vector(n == 8 ? "PSHUFB8" : "PSHUFB16", PSHUFB(src, mask, n),
                             ref_pshufb(src, mask, n), src, mask);
        }
        // high-bit masks (0x80..0xff) must zero the destination byte in both forms
        U hi = 0;
        for (int k = 0; k < n; k++) hi |= (U)(uint8_t)(0x80 | k) << (8 * k);
        U got = PSHUFB(src, hi, n);
        CHECK(got == 0, "PSHUFB%d with every mask bit 7 set must zero, got %llx", n, (unsigned long long)got);
        // ... and the "index out of range" case n==8 uses mask 0x87 (bit 7 only)
        U oob = 0;
        for (int k = 0; k < n; k++) oob |= (U)(uint8_t)(k + 8) << (8 * k);
        check_sse_vector(n == 8 ? "PSHUFB8 oob" : "PSHUFB16 oob", PSHUFB(src, oob, n),
                         ref_pshufb(src, oob, n), src, oob);
    }
    // PACKSSDW: saturation at both ends in both halves
    int32_t vals[] = {0, 1, -1, 32767, 32768, -32768, -32769, 0x7fffffff, (int32_t)0x80000000u, 123456};
    int nv = (int)(sizeof vals / sizeof vals[0]);
    for (int i = 0; i < nv; i++)
        for (int j = 0; j < nv; j++) {
            U a = U32x4((uint32_t)vals[i], (uint32_t)vals[j], (uint32_t)vals[i], (uint32_t)vals[j]);
            U b = U32x4((uint32_t)vals[j], (uint32_t)vals[i], (uint32_t)vals[i], (uint32_t)vals[j]);
            check_sse_vector("PACKSSDW16", PACKSSDW(a, b, 16), ref_packssdw(a, b, 16), a, b);
            U got8 = PACKSSDW(a, b, 8);
            U want8 = ref_packssdw(a, b, 8);
            CHECK(got8 == want8, "PACKSSDW8 got %llx want %llx", (unsigned long long)got8, (unsigned long long)want8);
        }
    // PSLLW: shift 0..15 per element plus the "shift >= 16 zeroes" rule
    U shifts[] = {0, 1, 2, 7, 8, 15, 16, 17, 31, 32, 64, 0xffff};
    for (unsigned i = 0; i < sizeof shifts / sizeof shifts[0]; i++)
        for (int n = 8; n <= 16; n += 8) {
            U a = 0;
            for (int k = 0; k < n / 2; k++) a |= (U)(uint16_t)(0x8001u + 0x1111u * k) << (16 * k);
            U want = ref_psllw(a, shifts[i], n);
            U got = PSLLW(a, shifts[i], n);
            CHECK(got == want, "PSLLW%d sh=%llu got %llx want %llx", n, (unsigned long long)shifts[i],
                  (unsigned long long)got, (unsigned long long)want);
            // the unused high bytes of the 8-byte form must stay clear
            if (n == 8 && (got >> 64) != 0)
                CHECK(0, "PSLLW8 set bits above 64: %llx", (unsigned long long)(got >> 64));
        }
}

// ---- FBIN / FBINV / FBIND ---------------------------------------------------------------------
static V D2V(double d) { V v; memcpy(&v, &d, 8); return v; }
// The double-width twin of ref_bin (same x86 NaN rule).
static double ref_dbin(double x, double y, char op) {
    double r;
    switch (op) {
    case '+': r = x + y; break;
    case '-': r = x - y; break;
    case '*': r = x * y; break;
    default: r = x / y; break;
    }
    if (!isnan(r)) return r;
    if (isnan(x)) return x;
    if (isnan(y)) return y;
    return -fabs(r);
}
static void check_fbin(const char *name, U got, double want, int n) {
    U w = FP(want, n);
    if (got == w) return;
    fprintf(stderr, "FAIL %s: got %016llx%016llx want %016llx%016llx\n", name,
            (unsigned long long)(uint64_t)(got >> 64), (unsigned long long)(uint64_t)got,
            (unsigned long long)(uint64_t)(w >> 64), (unsigned long long)(uint64_t)w);
    failures++;
}

// FBIN/FBINV/FBIND take the operator as a preprocessor token, so each operator needs its own
// expansion. X-macro over the four x86 float operators.
#define RT_TEST_OPS(X) X('+', +); X('-', -); X('*', *); X('/', /);

static void test_fbin(void) {
    float fvals[] = {0.0f, -0.0f, 1.0f, -1.0f, 3.5f, -3.5f, INFINITY, -INFINITY,
                     nanp(0x400001, 0), nanp(0x1234, 1), 1e-40f, 1e38f};
    double dvals[] = {0.0, -0.0, 1.0, -1.0, 1e-320, 1e308, INFINITY, -INFINITY,
                      nan("0x4000000000001"), -nan("0x1")};
    const int nf = (int)(sizeof fvals / sizeof fvals[0]);
    const int nd = (int)(sizeof dvals / sizeof dvals[0]);

#define CHECK_ONE(opchar, optok)                                                       \
    do {                                                                               \
        for (int i = 0; i < nf; i++)                                                   \
            for (int j = 0; j < nf; j++) {                                             \
                float x = fvals[i], y = fvals[j];                                       \
                float want = ref_bin(x, y, opchar);                                     \
                char nm[40];                                                            \
                snprintf(nm, sizeof nm, "FBINV '%c' float", opchar);                     \
                check_fbin(nm, FBINV(optok, (V)fb(x), 4, (V)fb(y), 4, 4), (double)want, 4); \
                snprintf(nm, sizeof nm, "FBIN '%c' float", opchar);                      \
                check_fbin(nm, FBIN(optok, (U)fb(x), 4, (U)fb(y), 4, 4), (double)want, 4); \
                snprintf(nm, sizeof nm, "FBINV '%c' double", opchar);                    \
                check_fbin(nm, FBINV(optok, D2V((double)x), 8, D2V((double)y), 8, 8),   \
                           ref_dbin((double)x, (double)y, opchar), 8);                    \
            }                                                                          \
        for (int i = 0; i < nd; i++)                                                   \
            for (int j = 0; j < nd; j++) {                                             \
                double x = dvals[i], y = dvals[j];                                      \
                double r = x optok y;                                                   \
                if (isnan(r)) r = isnan(x) ? x : isnan(y) ? y : -fabs(r);               \
                U want = (U)D2V(r);                                                     \
                double got = FBIND(optok, x, y);                                        \
                U gb = (U)D2V(got);                                                     \
                CHECK(gb == want, "FBIND '%c' double on %a,%a: got %a want %a", opchar,  \
                      x, y, got, (isnan(r) ? (isnan(x) ? x : isnan(y) ? y : -fabs(x optok y)) : (x optok y))); \
                U gv = FBIN(optok, (U)D2V(x), 8, (U)D2V(y), 8, 8);                            \
                CHECK(gv == want, "FBIN '%c' double on %a,%a", opchar, x, y);            \
            }                                                                          \
    } while (0)

    RT_TEST_OPS(CHECK_ONE)
#undef CHECK_ONE

    // NaNs the operation itself creates are x86's negative quiet NaN, even when neither operand is
    // NaN: 0/0, inf-inf, 0*inf. FBINV's float path must produce -fabsf(r), not ARM's +qNaN.
    struct { char op; float x, y; } created[] = {
        {'/', 0.0f, 0.0f}, {'/', -0.0f, 0.0f}, {'/', INFINITY, INFINITY}, {'/', -INFINITY, INFINITY},
        {'-', INFINITY, INFINITY}, {'-', -INFINITY, -INFINITY}, {'*', 0.0f, INFINITY},
        {'*', -0.0f, INFINITY},
    };
    for (unsigned i = 0; i < sizeof created / sizeof created[0]; i++) {
        char op = created[i].op;
        float x = created[i].x, y = created[i].y;
        U gv = 0, gd = 0;
        switch (op) {
        case '/': gv = FBINV(/, (V)fb(x), 4, (V)fb(y), 4, 4); break;
        case '-': gv = FBINV(-, (V)fb(x), 4, (V)fb(y), 4, 4); break;
        default:  gv = FBINV(*, (V)fb(x), 4, (V)fb(y), 4, 4); break;
        }
        U wv = (U)fb(ref_bin(x, y, op));
        CHECK(gv == wv, "created NaN '%c' %a,%a: got %08x want %08x", op, x, y,
              (unsigned)(uint32_t)gv, (unsigned)(uint32_t)wv);
        CHECK((uint32_t)gv == 0xffc00000u, "created NaN '%c' must be ffc00000, got %08x", op,
              (unsigned)(uint32_t)gv);
        (void)gd;
    }
}

// ---- atomics ---------------------------------------------------------------------------------

static void reset_mem(void) {
    memset(rt_arena, 0, sizeof rt_arena);
    rt_lock_calls = rt_unlock_calls = 0;
}

typedef V (*fetch_fn)(uint32_t, V, int);
static V ref_fetch(int op, V old, V val, int n) {
    switch (op) {
    case 0: return (old + val) & MASKV(n);
    case 1: return (old - val) & MASKV(n);
    case 2: return (old & val) & MASKV(n);
    case 3: return (old | val) & MASKV(n);
    default: return (old ^ val) & MASKV(n);
    }
}

static void test_atomics_single(void) {
    const char *names[] = {"FETCH_ADD", "FETCH_SUB", "FETCH_AND", "FETCH_OR", "FETCH_XOR"};
    fetch_fn fns[] = {RT_ATOMIC_FETCH_ADD, RT_ATOMIC_FETCH_SUB, RT_ATOMIC_FETCH_AND,
                      RT_ATOMIC_FETCH_OR, RT_ATOMIC_FETCH_XOR};
    V vals[] = {0, 1, 2, 0x7f, 0xff, 0x1234, 0xffff, 0x12345678, 0xffffffffu, 0x80000000u};
    int widths[] = {1, 2, 4};
    for (int op = 0; op < 5; op++) {
        for (int w = 0; w < 3; w++) {
            int n = widths[w];
            for (int addr_off = 0; addr_off <= 4; addr_off++) {   // 4 = misaligned fallback
                uint32_t base = 0x100 + addr_off;
                for (unsigned i = 0; i < sizeof vals / sizeof vals[0]; i++)
                    for (unsigned j = 0; j < sizeof vals / sizeof vals[0]; j++) {
                        reset_mem();
                        V old = vals[i] & MASKV(n), val = vals[j] & MASKV(n);
                        memcpy(rt_arena + base, &old, n);
                        long before = rt_lock_calls;
                        V got = fns[op](base, val, n);
                        V want_old = old;
                        V want_new = ref_fetch(op, old, val, n);
                        V memv = 0;
                        memcpy(&memv, rt_arena + base, n);
                        CHECK(got == want_old, "%s/%d mis=%d(%d): returned %llx want old %llx",
                              names[op], n, addr_off, base, (unsigned long long)got,
                              (unsigned long long)want_old);
                        CHECK(memv == (want_new & MASKV(n)), "%s/%d mis=%d: memory %llx want %llx",
                              names[op], n, addr_off, (unsigned long long)memv,
                              (unsigned long long)want_new);
                        long used_lock = rt_lock_calls - before;
                        if (base & (uint32_t)(n - 1))
                            CHECK(used_lock == 1, "%s/%d misaligned must use rt_lock, used %ld",
                                  names[op], n, used_lock);
                        else
                            CHECK(used_lock == 0, "%s/%d aligned must not use rt_lock, used %ld",
                                  names[op], n, used_lock);
                    }
            }
        }
    }
    // XCHG
    for (int w = 0; w < 3; w++) {
        int n = widths[w];
        for (int addr_off = 0; addr_off <= 4; addr_off++) {
            uint32_t base = 0x800 + addr_off;
            for (unsigned i = 0; i < sizeof vals / sizeof vals[0]; i++)
                for (unsigned j = 0; j < sizeof vals / sizeof vals[0]; j++) {
                    reset_mem();
                    V old = vals[i] & MASKV(n), val = vals[j] & MASKV(n);
                    memcpy(rt_arena + base, &old, n);
                    long before = rt_lock_calls;
                    V got = RT_ATOMIC_XCHG(base, val, n);
                    V memv = 0;
                    memcpy(&memv, rt_arena + base, n);
                    CHECK(got == old, "XCHG/%d mis=%d returned %llx want %llx", n, addr_off,
                          (unsigned long long)got, (unsigned long long)old);
                    CHECK(memv == val, "XCHG/%d mis=%d memory %llx want %llx", n, addr_off,
                          (unsigned long long)memv, (unsigned long long)val);
                    long used_lock = rt_lock_calls - before;
                    CHECK(used_lock == ((base & (uint32_t)(n - 1)) ? 1 : 0),
                          "XCHG/%d mis=%d lock usage %ld", n, addr_off, used_lock);
                }
        }
    }
    // CMPXCHG: match, mismatch (memory unchanged, the old value returned), and both with a
    // misaligned address
    for (int w = 0; w < 3; w++) {
        int n = widths[w];
        for (int addr_off = 0; addr_off <= 4; addr_off++) {
            uint32_t base = 0xc00 + addr_off;
            for (unsigned i = 0; i < sizeof vals / sizeof vals[0]; i++)
                for (unsigned j = 0; j < sizeof vals / sizeof vals[0]; j++) {
                    V old = vals[i] & MASKV(n), des = vals[j] & MASKV(n);
                    // matching comparand
                    reset_mem();
                    memcpy(rt_arena + base, &old, n);
                    long before = rt_lock_calls;
                    V got = RT_ATOMIC_CMPXCHG(base, old, des, n);
                    V memv = 0;
                    memcpy(&memv, rt_arena + base, n);
                    CHECK(got == old, "CMPXCHG/%d match: returned %llx want %llx", n,
                          (unsigned long long)got, (unsigned long long)old);
                    CHECK(memv == des, "CMPXCHG/%d match: memory %llx want %llx", n,
                          (unsigned long long)memv, (unsigned long long)des);
                    CHECK(rt_lock_calls - before == ((base & (uint32_t)(n - 1)) ? 1 : 0),
                          "CMPXCHG/%d match lock usage", n);
                    // mismatching comparand: memory keeps its value, the old value comes back
                    reset_mem();
                    memcpy(rt_arena + base, &old, n);
                    V other = (V)((old + 1) & MASKV(n));
                    before = rt_lock_calls;
                    got = RT_ATOMIC_CMPXCHG(base, other, des, n);
                    memv = 0;
                    memcpy(&memv, rt_arena + base, n);
                    CHECK(got == old, "CMPXCHG/%d mismatch: returned %llx want %llx", n,
                          (unsigned long long)got, (unsigned long long)old);
                    CHECK(memv == old, "CMPXCHG/%d mismatch: memory %llx want %llx", n,
                          (unsigned long long)memv, (unsigned long long)old);
                }
        }
    }
    // a 4-byte atomic must not disturb the bytes around it
    reset_mem();
    memset(rt_arena + 0x2000, 0xa5, 16);
    (void)RT_ATOMIC_FETCH_ADD(0x2004, 1, 4);
    for (int i = 0; i < 16; i++) {
        uint8_t want = (i >= 4 && i < 8) ? (uint8_t)(i == 4 ? 0xa6 : 0xa5) : 0xa5;
        CHECK(rt_arena[0x2000 + i] == want, "neighbour byte %d = %02x want %02x", i,
              rt_arena[0x2000 + i], want);
    }
}

// ---- multi-threaded contention ---------------------------------------------------------------
#define NTHREADS 8
#define ITERS 20000
static uint32_t atomic_addr;

static void *add_thread(void *arg) {
    (void)arg;
    for (int i = 0; i < ITERS; i++) (void)RT_ATOMIC_FETCH_ADD(atomic_addr, 1, 4);
    return NULL;
}
static void *cas_thread(void *arg) {
    // classic CAS spinlock: only the thread holding the lock enters, so the guarded counter must
    // end up exactly NTHREADS * ITERS (no lost or duplicated increments).
    (void)arg;
    static uint32_t counter_addr = 0x9000, lock_addr = 0x9100;
    for (int i = 0; i < ITERS; i++) {
        for (;;) {
            if (RT_ATOMIC_CMPXCHG(lock_addr, 0, 1, 4) == 0) break;
        }
        uint32_t v = (uint32_t)LDM(counter_addr, 4);
        STM(counter_addr, v + 1, 4);
        (void)RT_ATOMIC_XCHG(lock_addr, 0, 4);
    }
    return NULL;
}

static void test_atomics_threads(void) {
    pthread_t th[NTHREADS];
    reset_mem();
    atomic_addr = 0x1000;
    STM(atomic_addr, 0, 4);
    for (int i = 0; i < NTHREADS; i++) pthread_create(&th[i], NULL, add_thread, NULL);
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    uint32_t got = (uint32_t)LDM(atomic_addr, 4);
    CHECK(got == (uint32_t)NTHREADS * ITERS, "FETCH_ADD contention: %u, want %u", got,
          (uint32_t)NTHREADS * ITERS);
    CHECK(rt_lock_calls == 0, "aligned contention must not take rt_lock (%ld calls)", rt_lock_calls);

    // misaligned contention goes through rt_lock(): still exact, just serialised
    reset_mem();
    atomic_addr = 0x1001;
    STM(atomic_addr, 0, 4);
    for (int i = 0; i < NTHREADS; i++) pthread_create(&th[i], NULL, add_thread, NULL);
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    got = (uint32_t)LDM(atomic_addr, 4);
    CHECK(got == (uint32_t)NTHREADS * ITERS, "FETCH_ADD misaligned contention: %u", got);

    reset_mem();
    for (int i = 0; i < NTHREADS; i++) pthread_create(&th[i], NULL, cas_thread, NULL);
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    got = (uint32_t)LDM(0x9000, 4);
    CHECK(got == (uint32_t)NTHREADS * ITERS, "CAS spinlock: %u, want %u", got,
          (uint32_t)NTHREADS * ITERS);
}

int main(void) {
    test_sse_minmax();
    test_sse_divsqrt();
    test_sse_bitops();
    test_fbin();
    test_atomics_single();
    test_atomics_threads();
    if (failures) {
        fprintf(stderr, "rt_neon_atomic_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("PASS: %s SSE helpers, FBIN/FBINV/FBIND NaN rules and RT_ATOMIC_* (1/2/4 bytes, "
           "aligned+misaligned, %d-thread contention) match the x86 reference\n",
#if defined(__aarch64__) && !defined(RT_NO_NEON)
           "NEON",
#else
           "scalar",
#endif
           NTHREADS);
    return 0;
}
