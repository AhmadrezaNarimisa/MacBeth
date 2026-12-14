#pragma once
#include <sys/mman.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

// Base of the 4 GiB guest window. Generated code built with -DRT_FIXED_MEM folds this constant into
// every guest access (see upstream/recomp/rt.h), so the window MUST live here at run time; without
// the constant the runtime keeps the base in a global (MEM) and any address is acceptable.
#ifndef RT_MEM_BASE
#define RT_MEM_BASE 0x300000000000ULL
#endif

// Reserves the 4 GiB guest address space (lazily committed, zero-filled by the OS).
// Returns MAP_FAILED on failure, like mmap().
static inline uint8_t *fnv_reserve_guest(void) {
#ifdef RT_FIXED_MEM
    // No MAP_FIXED: a hint only, so a collision with an existing mapping fails loudly instead of
    // silently replacing someone else's memory. A mapping placed elsewhere is not usable by the
    // fixed-address generated code, so it is released and reported as an error.
    void *p = mmap((void *)RT_MEM_BASE, (size_t)1 << 32, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return MAP_FAILED;
    if (p != (void *)RT_MEM_BASE) {
        munmap(p, (size_t)1 << 32);
        fprintf(stderr, "[host] guest window mapped at %p, not the required %p (RT_FIXED_MEM)\n",
                p, (void *)RT_MEM_BASE);
        return MAP_FAILED;
    }
    return (uint8_t *)p;
#else
    // Standalone hosts/tests: the base is a plain global, so any address works.
    return mmap(NULL, (size_t)1 << 32, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
#endif
}
