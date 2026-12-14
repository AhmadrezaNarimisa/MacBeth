// Lock-free real-time audio verification for FNVAudioMixer.c (DirectSound) and
// FNVXAudioMixer.c (XAudio2): verifies zero dropouts under heavy multi-thread guest
// contention, synchronous cursor/state visibility, and headless fallback.
#include "FNVNativeMedia.h"
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures;
static void check(int ok, const char *msg) {
    printf("%s: %s\n", ok ? "PASS" : "FAIL", msg);
    if (!ok) failures++;
}

static _Atomic int g_stop;

static void *ds_hammer_thread(void *arg) {
    unsigned seed = (unsigned)(uintptr_t)arg + 1u;
    int16_t buf[128];
    for (int i = 0; i < 128; i++) buf[i] = (int16_t)((i & 1) ? 1000 : -1000);
    while (!atomic_load_explicit(&g_stop, memory_order_relaxed)) {
        uint32_t v = fnv_audio_voice_create(sizeof buf, 1, 48000, 16, 1);
        if (v) {
            fnv_audio_voice_write(v, 0, buf, sizeof buf);
            fnv_audio_voice_volume(v, -3000);
            fnv_audio_voice_set_3d_enable(v, 1);
            fnv_audio_voice_set_3d_pos(v, (float)(seed & 7), 1.0f, 2.0f);
            fnv_audio_listener_set_pos(0.0f, 0.0f, 0.0f);
            fnv_audio_listener_commit();
            fnv_audio_voice_fx_parameq(v, 1000.0f, 12.0f, 3.0f);
            fnv_audio_voice_play(v, 0);
            int pl = 0, lp = 0;
            (void)fnv_audio_voice_cursor(v, &pl, &lp);
            fnv_audio_voice_destroy(v);
        }
        seed = seed * 1664525u + 1013904223u;
    }
    return NULL;
}

static void *xa2_hammer_thread(void *arg) {
    (void)arg;
    float pcm[128];
    for (int i = 0; i < 128; i++) pcm[i] = 0.01f;
    while (!atomic_load_explicit(&g_stop, memory_order_relaxed)) {
        int v = xa2_voice_alloc(1, 48000);
        if (v >= 0) {
            xa2_voice_set_volume(v, 0.05f);
            float mat[2] = { 0.5f, 0.5f };
            xa2_voice_set_matrix(v, 1, 2, mat);
            xa2_voice_submit(v, pcm, 128, 1, 0, 0, 0, 0, 0, 0x1234u);
            xa2_voice_start(v);
            uint32_t ctx = 0, q = 0;
            uint64_t played = 0;
            xa2_voice_get_state(v, &ctx, &q, &played);
            xa2_voice_flush(v);
            xa2_voice_free(v);
        }
    }
    return NULL;
}

int main(void) {
    // 1. Synchronous API visibility (before any mix callback runs)
    {
        uint32_t v = fnv_audio_voice_create(1024, 1, 48000, 16, 1);
        check(v != 0, "DS voice created");
        fnv_audio_voice_seek(v, 256);
        fnv_audio_voice_play(v, 1);
        int pl = 0, lp = 0;
        uint32_t cur = fnv_audio_voice_cursor(v, &pl, &lp);
        check(pl == 1 && lp == 1 && cur == 256, "DS play/seek visible immediately in cursor()");
        fnv_audio_voice_stop(v);
        (void)fnv_audio_voice_cursor(v, &pl, &lp);
        check(pl == 0, "DS stop visible immediately in cursor()");
        fnv_audio_voice_destroy(v);
    }

    // 2. XAudio2 synchronous API + headless time advancement (before xa2_audio_mix ever runs)
    {
        int v = xa2_voice_alloc(1, 48000);
        check(v >= 0, "XA2 voice allocated");
        float pcm[4800];
        for (int i = 0; i < 4800; i++) pcm[i] = 0.25f;
        check(xa2_voice_submit(v, pcm, 4800, 1, 0, 0, 0, 0, 0, 0xCAFEu) == 0, "XA2 submit ok");
        uint32_t ctx = 0, q = 0; uint64_t played = 0;
        xa2_voice_get_state(v, &ctx, &q, &played);
        check(q == 1 && ctx == 0xCAFEu, "XA2 submit immediately visible in get_state()");
        xa2_voice_start(v);
        usleep(20000); // 20 ms headless
        xa2_voice_get_state(v, &ctx, &q, &played);
        check(played > 0, "XA2 headless mode advances samples_played without CoreAudio");
        xa2_voice_flush(v);
        xa2_voice_get_state(v, &ctx, &q, &played);
        check(q == 0, "XA2 flush immediately reports queued==0");
        xa2_voice_free(v);
    }

    // 3. DirectSound zero-dropout stress test under 4 hammering guest threads
    {
        enum { SINE_N = 4800 };
        int16_t sine[SINE_N];
        for (int i = 0; i < SINE_N; i++)
            sine[i] = (int16_t)(16000.0 * sin(2.0 * M_PI * 440.0 * (double)i / 48000.0));
        uint32_t tone = fnv_audio_voice_create(sizeof sine, 1, 48000, 16, 1);
        fnv_audio_voice_write(tone, 0, sine, sizeof sine);
        fnv_audio_voice_play(tone, 1);

        atomic_store(&g_stop, 0);
        pthread_t th[4];
        for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, ds_hammer_thread, (void *)(uintptr_t)i);

        float L[256], R[256];
        int dropouts = 0, bad_fp = 0;
        for (int iter = 0; iter < 400; iter++) {
            fnv_audio_mix(L, R, 256, 48000.0);
            double energy = 0.0;
            for (int i = 0; i < 256; i++) {
                if (!isfinite(L[i]) || !isfinite(R[i])) bad_fp++;
                energy += (double)L[i] * (double)L[i];
            }
            if (energy < 1.0) dropouts++;
        }
        atomic_store(&g_stop, 1);
        for (int i = 0; i < 4; i++) pthread_join(th[i], NULL);
        fnv_audio_voice_destroy(tone);
        // Drain final retire
        fnv_audio_mix(L, R, 16, 48000.0);
        check(dropouts == 0 && bad_fp == 0, "DS 400-callback stress under 4 guest threads: 0 dropouts, 0 NaN/Inf");
    }

    // 4. XAudio2 zero-dropout stress test under 4 hammering guest threads
    {
        enum { SINE_N = 4800 };
        float sine[SINE_N];
        for (int i = 0; i < SINE_N; i++)
            sine[i] = 0.5f * (float)sin(2.0 * M_PI * 440.0 * (double)i / 48000.0);
        int tone = xa2_voice_alloc(1, 48000);
        xa2_voice_submit(tone, sine, SINE_N, 1, 0, SINE_N, 0, SINE_N, 255, 0xBEEFu);
        xa2_voice_start(tone);

        atomic_store(&g_stop, 0);
        pthread_t th[4];
        for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, xa2_hammer_thread, (void *)(uintptr_t)i);

        float L[256], R[256];
        int dropouts = 0, bad_fp = 0;
        for (int iter = 0; iter < 400; iter++) {
            memset(L, 0, sizeof L);
            memset(R, 0, sizeof R);
            xa2_audio_mix(L, R, 256, 48000.0, 1.0f);
            double energy = 0.0;
            for (int i = 0; i < 256; i++) {
                if (!isfinite(L[i]) || !isfinite(R[i])) bad_fp++;
                energy += (double)L[i] * (double)L[i];
            }
            if (energy < 1.0) dropouts++;
        }
        atomic_store(&g_stop, 1);
        for (int i = 0; i < 4; i++) pthread_join(th[i], NULL);
        xa2_voice_free(tone);
        memset(L, 0, sizeof L);
        memset(R, 0, sizeof R);
        xa2_audio_mix(L, R, 16, 48000.0, 1.0f);
        check(dropouts == 0 && bad_fp == 0, "XA2 400-callback stress under 4 guest threads: 0 dropouts, 0 NaN/Inf");
    }

    if (failures) {
        printf("FAILURES: %d\n", failures);
        return 1;
    }
    printf("all lock-free audio checks passed\n");
    return 0;
}
