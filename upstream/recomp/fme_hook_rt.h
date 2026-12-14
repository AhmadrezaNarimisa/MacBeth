// FME (declarative hook) runtime support, included by translated TUs that carry hooks.
//
// tools/translate/emit.py injects `if (__builtin_expect(host_fme_hooks_enabled, 0)) { ... }`
// blocks transcribed from hooks.txt. Those bodies are written in the hooks.txt dialect
// (R_EAX, c->eax, rd32(...), `return;`) and are expanded against the CPU register file here.
#pragma once
#include <string.h>
#include "rt.h"

// Non-zero when the host FME shim wants its hooks to run; the emitted branch is a cold path.
extern int host_fme_hooks_enabled;

// Guest GPR file slot: 0 = eax, 4 = ecx, ... 28 = edi.
#define RT_HREG(c, off) (*(uint32_t *)((c)->r + (off)))

// hooks.txt guest-memory accessors over the runtime's TSO-ordered LDM/STM primitives, matching the
// surface upstream/recomp/host/fme_shim/rt32.h gives the extension's own translation units.
static inline uint8_t rd8(uint32_t a) { return (uint8_t)LDM(a, 1); }
static inline uint16_t rd16(uint32_t a) { return (uint16_t)LDM(a, 2); }
static inline uint32_t rd32(uint32_t a) { return (uint32_t)LDM(a, 4); }
static inline uint64_t rd64(uint32_t a) { return (uint64_t)LDM(a, 8); }
// Bit-preserving float/double views (no x87 conversion: the guest stores IEEE-754 there).
static inline float rdf(uint32_t a) { uint32_t u = rd32(a); float v; memcpy(&v, &u, 4); return v; }
static inline double rdd(uint32_t a) { uint64_t u = rd64(a); double v; memcpy(&v, &u, 8); return v; }

static inline void wr8(uint32_t a, uint8_t v) { STM(a, (V)v, 1); }
static inline void wr16(uint32_t a, uint16_t v) { STM(a, (V)v, 2); }
static inline void wr32(uint32_t a, uint32_t v) { STM(a, (V)v, 4); }
static inline void wr64(uint32_t a, uint64_t v) { STM(a, (V)v, 8); }
static inline void wrf(uint32_t a, float v) { uint32_t u; memcpy(&u, &v, 4); wr32(a, u); }
static inline void wrd(uint32_t a, double v) { uint64_t u; memcpy(&u, &v, 8); wr64(a, u); }

// x87 register slots: hooks.txt (and the runtimes it was written against) spells an x87 register
// access as the lvalue `ST(i)`, so `ST(0) = t_;` stores into ST0. rt.h uses the name ST for its
// 3-argument guest-memory store, so dispatch on the argument count: one argument is the x87 slot
// (4352 + 16*i, the double layout rt.h's LDF/STF use), three are a memory store.
static inline void rt_hook_st_mem(uint8_t *p, U v, int n) { ST(p, v, n); }
// may_alias: the slot is written as a double through the register file's uint8_t r[], which every
// other accessor reaches via memcpy; without it the compiler may reorder a GPR store past it.
typedef F rt_hook_st_slot __attribute__((may_alias));
#define RT_HOOK_ST_SLOT(i) (*(rt_hook_st_slot *)(R + 4352 + 16 * (i)))
#define RT_HOOK_ST_PICK(_1, _2, _3, NAME, ...) NAME
#define ST(...) RT_HOOK_ST_PICK(__VA_ARGS__, rt_hook_st_mem, rt_hook_st_mem, RT_HOOK_ST_SLOT)(__VA_ARGS__)

// "s" = safe: a null object reads as 0 and swallows the write, the way the hook bodies probe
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
