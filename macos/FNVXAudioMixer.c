// XAudio2 voice queue and mixer for native CoreAudio float stereo output.
// Lock-free real-time CoreAudio callback: xa2_audio_mix() never acquires a mutex and
// never calls malloc/free (consumed PCM buffers are returned to guest threads via a
// lock-free SPSC retire ring).
#include "FNVNativeMedia.h"
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MAX_XA2_VOICES 512
#define XA2_QUEUE_CAP 64
#define XA2_QUEUE_MASK (XA2_QUEUE_CAP - 1)
#define XA2_MAX_CH 8
#define XA2_CMD_CAP 4096
#define XA2_CMD_MASK (XA2_CMD_CAP - 1)
#define XA2_RETIRE_CAP 4096
#define XA2_RETIRE_MASK (XA2_RETIRE_CAP - 1)

typedef struct {
    float *pcm;
    unsigned frames, channels;
    unsigned play_begin, play_end;
    unsigned loop_begin, loop_end;
    unsigned loop_count, loops_done;
    _Atomic int exit_loop;
    uint32_t context;
    double pos;
} XA2Buffer;

enum {
    XA2_SLOT_FREE = 0,
    XA2_SLOT_LIVE = 1,
    XA2_SLOT_RETIRING = 2,
};

typedef struct {
    // Guest-owned lifecycle state (protected by xa2_guest_lock).
    int g_state;
    // Audio-owned playback state (touched only by audio thread or headless CAS owner).
    int a_used;
    int a_playing;
    uint64_t last_step_ns;
    double samples_frac;

    // Shared atomic scalar parameters.
    _Atomic unsigned channels;
    _Atomic unsigned sample_rate;
    _Atomic float volume;
    _Atomic float freq_ratio;
    _Atomic float ch_vol[XA2_MAX_CH];
    _Atomic float mat_l[XA2_MAX_CH];
    _Atomic float mat_r[XA2_MAX_CH];

    // Lock-free SPSC per-voice buffer queue: guest advances q_tail, audio advances q_head.
    _Atomic uint32_t q_head;
    _Atomic uint32_t q_tail;
    _Atomic uint32_t flush_target;
    _Atomic uint64_t pub_samples_played;
    XA2Buffer q[XA2_QUEUE_CAP];
} XA2Voice;

enum {
    XA2_CMD_ALLOC = 1,
    XA2_CMD_FREE,
    XA2_CMD_START,
    XA2_CMD_STOP,
    XA2_CMD_FLUSH,
};

typedef struct {
    uint32_t type;
    int id;
    uint32_t arg;
    uint64_t ts_ns;
} XA2Command;

static XA2Voice xa2_voices[MAX_XA2_VOICES];
static pthread_mutex_t xa2_guest_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic float xa2_master_vol = 1.0f;
static _Atomic uint64_t xa2_last_mix_ns = 0;
static _Atomic int xa2_mix_busy = 0;

// Active-voice compact list owned by audio thread.
static int xa2_active_ids[MAX_XA2_VOICES];
static int xa2_active_pos[MAX_XA2_VOICES]; // 1-based index into xa2_active_ids, 0 = not active
static int xa2_active_count;

// Lock-free SPSC command ring (guest -> audio).
static XA2Command xa2_cmd_q[XA2_CMD_CAP];
static _Atomic uint32_t xa2_cmd_head;
static _Atomic uint32_t xa2_cmd_tail;

// Lock-free SPSC retire rings (audio -> guest): freed PCM buffers & retired voice slot IDs.
static float *xa2_retire_pcm_q[XA2_RETIRE_CAP];
static _Atomic uint32_t xa2_ret_pcm_head;
static _Atomic uint32_t xa2_ret_pcm_tail;

static int xa2_retire_slot_q[MAX_XA2_VOICES * 2];
static _Atomic uint32_t xa2_ret_slot_head;
static _Atomic uint32_t xa2_ret_slot_tail;

static uint64_t monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static void xa2_set_default_matrix(XA2Voice *v, unsigned ch) {
    for (unsigned i = 0; i < XA2_MAX_CH; i++) {
        atomic_store_explicit(&v->ch_vol[i], 1.0f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_l[i], 0.0f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[i], 0.0f, memory_order_relaxed);
    }
    if (ch == 1) {
        atomic_store_explicit(&v->mat_l[0], 0.707107f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[0], 0.707107f, memory_order_relaxed);
    } else if (ch == 2) {
        atomic_store_explicit(&v->mat_l[0], 1.0f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[1], 1.0f, memory_order_relaxed);
    } else if (ch >= 6) {
        atomic_store_explicit(&v->mat_l[0], 1.0f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[1], 1.0f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_l[2], 0.707107f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[2], 0.707107f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_l[3], 0.5f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[3], 0.5f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_l[4], 0.707107f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[5], 0.707107f, memory_order_relaxed);
    } else {
        for (unsigned i = 0; i < ch && i < XA2_MAX_CH; i++) {
            atomic_store_explicit(&v->mat_l[i], (i & 1) ? 0.0f : 0.707107f, memory_order_relaxed);
            atomic_store_explicit(&v->mat_r[i], (i & 1) ? 0.707107f : 0.0f, memory_order_relaxed);
        }
    }
}

static void xa2_retire_pcm_audio(float *pcm) {
    if (!pcm) return;
    uint32_t tail = atomic_load_explicit(&xa2_ret_pcm_tail, memory_order_relaxed);
    uint32_t head = atomic_load_explicit(&xa2_ret_pcm_head, memory_order_acquire);
    if ((uint32_t)(tail - head) < XA2_RETIRE_CAP) {
        xa2_retire_pcm_q[tail & XA2_RETIRE_MASK] = pcm;
        atomic_store_explicit(&xa2_ret_pcm_tail, tail + 1u, memory_order_release);
    }
}

static void xa2_retire_slot_audio(int id) {
    uint32_t tail = atomic_load_explicit(&xa2_ret_slot_tail, memory_order_relaxed);
    uint32_t head = atomic_load_explicit(&xa2_ret_slot_head, memory_order_acquire);
    if ((uint32_t)(tail - head) < (uint32_t)(MAX_XA2_VOICES * 2)) {
        xa2_retire_slot_q[tail & (MAX_XA2_VOICES * 2 - 1)] = id;
        atomic_store_explicit(&xa2_ret_slot_tail, tail + 1u, memory_order_release);
    }
}

static void xa2_drain_retire_locked(void) {
    uint32_t head = atomic_load_explicit(&xa2_ret_pcm_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&xa2_ret_pcm_tail, memory_order_acquire);
    while (head != tail) {
        float *pcm = xa2_retire_pcm_q[head & XA2_RETIRE_MASK];
        head++;
        atomic_store_explicit(&xa2_ret_pcm_head, head, memory_order_release);
        free(pcm);
    }
    uint32_t sh = atomic_load_explicit(&xa2_ret_slot_head, memory_order_relaxed);
    uint32_t st = atomic_load_explicit(&xa2_ret_slot_tail, memory_order_acquire);
    while (sh != st) {
        int id = xa2_retire_slot_q[sh & (MAX_XA2_VOICES * 2 - 1)];
        sh++;
        atomic_store_explicit(&xa2_ret_slot_head, sh, memory_order_release);
        if (id >= 0 && id < MAX_XA2_VOICES && xa2_voices[id].g_state == XA2_SLOT_RETIRING) {
            xa2_voices[id].g_state = XA2_SLOT_FREE;
        }
    }
}

static void xa2_push_cmd_locked(const XA2Command *cmd) {
    uint32_t tail = atomic_load_explicit(&xa2_cmd_tail, memory_order_relaxed);
    for (int tries = 0; tries < 2000; tries++) {
        uint32_t head = atomic_load_explicit(&xa2_cmd_head, memory_order_acquire);
        if ((uint32_t)(tail - head) < XA2_CMD_CAP) {
            xa2_cmd_q[tail & XA2_CMD_MASK] = *cmd;
            atomic_store_explicit(&xa2_cmd_tail, tail + 1u, memory_order_release);
            return;
        }
        if (atomic_load_explicit(&xa2_last_mix_ns, memory_order_relaxed) == 0) return;
        sched_yield();
    }
}

static void xa2_active_add_audio(int id) {
    if (xa2_active_pos[id] == 0) {
        xa2_active_ids[xa2_active_count] = id;
        xa2_active_pos[id] = ++xa2_active_count;
    }
}

static void xa2_active_remove_audio(int id) {
    int pos = xa2_active_pos[id];
    if (pos == 0) return;
    int idx = pos - 1;
    int last_id = xa2_active_ids[--xa2_active_count];
    if (idx < xa2_active_count) {
        xa2_active_ids[idx] = last_id;
        xa2_active_pos[last_id] = idx + 1;
    }
    xa2_active_pos[id] = 0;
}

static void xa2_pop_head_audio(XA2Voice *v) {
    uint32_t head = atomic_load_explicit(&v->q_head, memory_order_relaxed);
    XA2Buffer *b = &v->q[head & XA2_QUEUE_MASK];
    float *pcm = b->pcm;
    b->pcm = NULL;
    atomic_store_explicit(&v->q_head, head + 1u, memory_order_release);
    xa2_retire_pcm_audio(pcm);
}

static void xa2_flush_to_audio(XA2Voice *v, uint32_t target) {
    uint32_t head = atomic_load_explicit(&v->q_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&v->q_tail, memory_order_acquire);
    while (head != tail && (int32_t)(target - head) > 0) {
        xa2_pop_head_audio(v);
        head = atomic_load_explicit(&v->q_head, memory_order_relaxed);
    }
}

static int xa2_buf_can_loop(const XA2Buffer *b) {
    return b->loop_count > 0 &&
           !atomic_load_explicit(&b->exit_loop, memory_order_relaxed) &&
           (b->loop_count == 255 || b->loops_done < b->loop_count) &&
           b->loop_end > b->loop_begin;
}

static int xa2_advance_head_audio(XA2Voice *v) {
    uint32_t tail = atomic_load_explicit(&v->q_tail, memory_order_acquire);
    for (;;) {
        uint32_t head = atomic_load_explicit(&v->q_head, memory_order_relaxed);
        if (head == tail) return 0;
        XA2Buffer *b = &v->q[head & XA2_QUEUE_MASK];
        if (!b->pcm || b->frames == 0 || b->play_begin >= b->play_end) {
            xa2_pop_head_audio(v);
            continue;
        }
        int loop = xa2_buf_can_loop(b);
        double end_pos = loop ? (double)b->loop_end : (double)b->play_end;
        if (b->pos >= end_pos) {
            if (loop) {
                double span = (double)(b->loop_end - b->loop_begin);
                b->pos = (double)b->loop_begin + fmod(b->pos - end_pos, span);
                b->loops_done++;
                continue;
            }
            if (b->pos >= (double)b->play_end) {
                xa2_pop_head_audio(v);
                continue;
            }
        }
        return 1;
    }
}

static void xa2_drain_cmds_audio(uint64_t now_ns) {
    uint32_t head = atomic_load_explicit(&xa2_cmd_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&xa2_cmd_tail, memory_order_acquire);
    while (head != tail) {
        XA2Command cmd = xa2_cmd_q[head & XA2_CMD_MASK];
        head++;
        atomic_store_explicit(&xa2_cmd_head, head, memory_order_release);
        if (cmd.id < 0 || cmd.id >= MAX_XA2_VOICES) continue;
        XA2Voice *v = &xa2_voices[cmd.id];
        switch (cmd.type) {
        case XA2_CMD_ALLOC:
            v->a_used = 1;
            v->a_playing = 0;
            v->last_step_ns = now_ns;
            v->samples_frac = 0.0;
            xa2_active_remove_audio(cmd.id);
            break;
        case XA2_CMD_FREE:
            xa2_active_remove_audio(cmd.id);
            xa2_flush_to_audio(v, atomic_load_explicit(&v->q_tail, memory_order_acquire));
            v->a_used = 0;
            v->a_playing = 0;
            v->samples_frac = 0.0;
            xa2_retire_slot_audio(cmd.id);
            break;
        case XA2_CMD_START:
            if (v->a_used) {
                v->a_playing = 1;
                v->last_step_ns = cmd.ts_ns ? cmd.ts_ns : now_ns;
                xa2_active_add_audio(cmd.id);
            }
            break;
        case XA2_CMD_STOP:
            v->a_playing = 0;
            xa2_active_remove_audio(cmd.id);
            break;
        case XA2_CMD_FLUSH:
            if (v->a_used) xa2_flush_to_audio(v, cmd.arg);
            break;
        }
    }
}

static void xa2_advance_voice_audio(XA2Voice *v, unsigned mix_frames, double mix_rate,
                                    float *left, float *right, uint64_t now_ns,
                                    float master_gain) {
    v->last_step_ns = now_ns;
    if (!v->a_used || !v->a_playing || mix_rate <= 0.0 || mix_frames == 0)
        return;

    unsigned sr = atomic_load_explicit(&v->sample_rate, memory_order_relaxed);
    float fr = atomic_load_explicit(&v->freq_ratio, memory_order_relaxed);
    double rate = (double)(sr ? sr : 48000u);
    double ratio = (double)(fr > 0.0f ? fr : 1.0f);
    double step = (rate * ratio) / mix_rate;
    if (step <= 0.0) return;

    float vgain = atomic_load_explicit(&v->volume, memory_order_relaxed) *
                  atomic_load_explicit(&xa2_master_vol, memory_order_relaxed) * master_gain;
    float gl[XA2_MAX_CH], gr[XA2_MAX_CH];
    if (left && right) {
        for (unsigned c = 0; c < XA2_MAX_CH; c++) {
            float cv = atomic_load_explicit(&v->ch_vol[c], memory_order_relaxed) * vgain;
            gl[c] = cv * atomic_load_explicit(&v->mat_l[c], memory_order_relaxed);
            gr[c] = cv * atomic_load_explicit(&v->mat_r[c], memory_order_relaxed);
        }
    }

    uint64_t played = atomic_load_explicit(&v->pub_samples_played, memory_order_relaxed);
    unsigned i = 0;
    while (i < mix_frames) {
        if (!xa2_advance_head_audio(v)) break;
        uint32_t head = atomic_load_explicit(&v->q_head, memory_order_relaxed);
        XA2Buffer *b = &v->q[head & XA2_QUEUE_MASK];
        int loop = xa2_buf_can_loop(b);
        unsigned end_u = loop ? b->loop_end : b->play_end;
        if (end_u > b->frames) end_u = b->frames;
        double end_pos = (double)end_u;
        unsigned rem = mix_frames - i;
        double dist = end_pos - b->pos;
        unsigned run = (dist > 0.0) ? (unsigned)ceil(dist / step) : 1u;
        if (run == 0) run = 1u;
        if (run > rem) run = rem;

        if (left && right) {
            const float *pcm = b->pcm;
            unsigned ch = b->channels < XA2_MAX_CH ? b->channels : XA2_MAX_CH;
            if (b->channels == 1) {
                const float g0l = gl[0], g0r = gr[0];
                for (unsigned k = 0; k < run; k++, i++) {
                    unsigned a = (unsigned)b->pos;
                    if (a >= b->frames) a = b->frames - 1;
                    unsigned a1 = (a + 1 < end_u) ? (a + 1) : (loop ? b->loop_begin : a);
                    if (a1 >= b->frames) a1 = a;
                    float frac = (float)(b->pos - (double)a);
                    if (frac < 0.0f) frac = 0.0f;
                    else if (frac > 1.0f) frac = 1.0f;
                    float s = pcm[a] + (pcm[a1] - pcm[a]) * frac;
                    left[i] += s * g0l;
                    right[i] += s * g0r;
                    b->pos += step;
                }
            } else if (b->channels == 2) {
                const float g0l = gl[0], g0r = gr[0], g1l = gl[1], g1r = gr[1];
                for (unsigned k = 0; k < run; k++, i++) {
                    unsigned a = (unsigned)b->pos;
                    if (a >= b->frames) a = b->frames - 1;
                    unsigned a1 = (a + 1 < end_u) ? (a + 1) : (loop ? b->loop_begin : a);
                    if (a1 >= b->frames) a1 = a;
                    float frac = (float)(b->pos - (double)a);
                    if (frac < 0.0f) frac = 0.0f;
                    else if (frac > 1.0f) frac = 1.0f;
                    size_t i0 = (size_t)a * 2u, i1 = (size_t)a1 * 2u;
                    float s0 = pcm[i0] + (pcm[i1] - pcm[i0]) * frac;
                    float s1 = pcm[i0 + 1u] + (pcm[i1 + 1u] - pcm[i0 + 1u]) * frac;
                    left[i] += s0 * g0l + s1 * g1l;
                    right[i] += s0 * g0r + s1 * g1r;
                    b->pos += step;
                }
            } else {
                for (unsigned k = 0; k < run; k++, i++) {
                    unsigned a = (unsigned)b->pos;
                    if (a >= b->frames) a = b->frames - 1;
                    unsigned a1 = (a + 1 < end_u) ? (a + 1) : (loop ? b->loop_begin : a);
                    if (a1 >= b->frames) a1 = a;
                    float frac = (float)(b->pos - (double)a);
                    if (frac < 0.0f) frac = 0.0f;
                    else if (frac > 1.0f) frac = 1.0f;
                    float l = 0.0f, r = 0.0f;
                    for (unsigned c = 0; c < ch; c++) {
                        float s0 = pcm[(size_t)a * b->channels + c];
                        float s1 = pcm[(size_t)a1 * b->channels + c];
                        float s = s0 + (s1 - s0) * frac;
                        l += s * gl[c];
                        r += s * gr[c];
                    }
                    left[i] += l;
                    right[i] += r;
                    b->pos += step;
                }
            }
        } else {
            b->pos += step * (double)run;
            i += run;
        }

        v->samples_frac += step * (double)run;
        if (v->samples_frac >= 1.0) {
            uint64_t whole = (uint64_t)v->samples_frac;
            played += whole;
            v->samples_frac -= (double)whole;
        }
    }
    xa2_advance_head_audio(v);
    atomic_store_explicit(&v->pub_samples_played, played, memory_order_relaxed);
}

int xa2_voice_alloc(unsigned channels, unsigned sample_rate) {
    if (channels < 1) channels = 1;
    if (channels > XA2_MAX_CH) channels = XA2_MAX_CH;
    if (sample_rate < 100 || sample_rate > 384000) sample_rate = 48000;

    pthread_mutex_lock(&xa2_guest_lock);
    xa2_drain_retire_locked();
    int found = -1;
    for (int i = 0; i < MAX_XA2_VOICES; i++) {
        if (xa2_voices[i].g_state == XA2_SLOT_FREE) {
            XA2Voice *v = &xa2_voices[i];
            v->g_state = XA2_SLOT_LIVE;
            atomic_store_explicit(&v->channels, channels, memory_order_relaxed);
            atomic_store_explicit(&v->sample_rate, sample_rate, memory_order_relaxed);
            atomic_store_explicit(&v->volume, 1.0f, memory_order_relaxed);
            atomic_store_explicit(&v->freq_ratio, 1.0f, memory_order_relaxed);
            atomic_store_explicit(&v->q_head, 0u, memory_order_relaxed);
            atomic_store_explicit(&v->q_tail, 0u, memory_order_relaxed);
            atomic_store_explicit(&v->flush_target, 0u, memory_order_relaxed);
            atomic_store_explicit(&v->pub_samples_played, 0u, memory_order_relaxed);
            xa2_set_default_matrix(v, channels);

            XA2Command cmd = { XA2_CMD_ALLOC, i, 0u, 0u };
            xa2_push_cmd_locked(&cmd);
            found = i;
            break;
        }
    }
    pthread_mutex_unlock(&xa2_guest_lock);
    return found;
}

void xa2_voice_free(int id) {
    if (id < 0 || id >= MAX_XA2_VOICES) return;
    pthread_mutex_lock(&xa2_guest_lock);
    xa2_drain_retire_locked();
    XA2Voice *v = &xa2_voices[id];
    if (v->g_state == XA2_SLOT_LIVE) {
        v->g_state = XA2_SLOT_RETIRING;
        XA2Command cmd = { XA2_CMD_FREE, id, 0u, 0u };
        xa2_push_cmd_locked(&cmd);
        // In headless mode (no CoreAudio running), drain immediately so slots & PCM don't accumulate.
        if (atomic_load_explicit(&xa2_last_mix_ns, memory_order_relaxed) == 0) {
            int expected = 0;
            if (atomic_compare_exchange_strong_explicit(&xa2_mix_busy, &expected, 1,
                                                        memory_order_acquire, memory_order_relaxed)) {
                xa2_drain_cmds_audio(monotonic_ns());
                atomic_store_explicit(&xa2_mix_busy, 0, memory_order_release);
                xa2_drain_retire_locked();
            }
        }
    }
    pthread_mutex_unlock(&xa2_guest_lock);
}

void xa2_voice_set_volume(int id, float vol) {
    if (id < 0 || id >= MAX_XA2_VOICES || !isfinite(vol)) return;
    atomic_store_explicit(&xa2_voices[id].volume, vol, memory_order_relaxed);
}

void xa2_voice_set_master_volume(float vol) {
    if (!isfinite(vol)) return;
    atomic_store_explicit(&xa2_master_vol, vol, memory_order_relaxed);
}

void xa2_voice_set_channel_volumes(int id, unsigned channels, const float *vols) {
    if (id < 0 || id >= MAX_XA2_VOICES || !vols) return;
    XA2Voice *v = &xa2_voices[id];
    unsigned n = channels < XA2_MAX_CH ? channels : XA2_MAX_CH;
    for (unsigned i = 0; i < n; i++)
        if (isfinite(vols[i])) atomic_store_explicit(&v->ch_vol[i], vols[i], memory_order_relaxed);
}

void xa2_voice_set_matrix(int id, unsigned src_ch, unsigned dst_ch, const float *matrix) {
    if (id < 0 || id >= MAX_XA2_VOICES || !matrix || src_ch == 0 || dst_ch == 0) return;
    XA2Voice *v = &xa2_voices[id];
    unsigned s_max = src_ch < XA2_MAX_CH ? src_ch : XA2_MAX_CH;
    for (unsigned s = 0; s < s_max; s++) {
        float l = 0.0f, r = 0.0f;
        if (dst_ch == 1) {
            l = r = matrix[s];
        } else if (dst_ch == 2) {
            l = matrix[0 * src_ch + s];
            r = matrix[1 * src_ch + s];
        } else if (dst_ch == 4) {
            l = matrix[0 * src_ch + s] + 0.707107f * matrix[2 * src_ch + s];
            r = matrix[1 * src_ch + s] + 0.707107f * matrix[3 * src_ch + s];
        } else if (dst_ch >= 6) {
            l = matrix[0 * src_ch + s] + 0.707107f * matrix[2 * src_ch + s] +
                0.5f * matrix[3 * src_ch + s] + 0.707107f * matrix[4 * src_ch + s];
            r = matrix[1 * src_ch + s] + 0.707107f * matrix[2 * src_ch + s] +
                0.5f * matrix[3 * src_ch + s] + 0.707107f * matrix[5 * src_ch + s];
        } else {
            l = matrix[0 * src_ch + s];
            r = matrix[1 * src_ch + s];
        }
        atomic_store_explicit(&v->mat_l[s], isfinite(l) ? l : 0.0f, memory_order_relaxed);
        atomic_store_explicit(&v->mat_r[s], isfinite(r) ? r : 0.0f, memory_order_relaxed);
    }
}

void xa2_voice_set_freq_ratio(int id, float ratio) {
    if (id < 0 || id >= MAX_XA2_VOICES || !isfinite(ratio) || ratio <= 0.0f) return;
    atomic_store_explicit(&xa2_voices[id].freq_ratio, ratio, memory_order_relaxed);
}

void xa2_voice_set_sample_rate(int id, unsigned sample_rate) {
    if (id < 0 || id >= MAX_XA2_VOICES || sample_rate < 100 || sample_rate > 384000) return;
    atomic_store_explicit(&xa2_voices[id].sample_rate, sample_rate, memory_order_relaxed);
}

void xa2_voice_start(int id) {
    if (id < 0 || id >= MAX_XA2_VOICES) return;
    pthread_mutex_lock(&xa2_guest_lock);
    if (xa2_voices[id].g_state == XA2_SLOT_LIVE) {
        XA2Command cmd = { XA2_CMD_START, id, 0u, monotonic_ns() };
        xa2_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&xa2_guest_lock);
}

void xa2_voice_stop(int id) {
    if (id < 0 || id >= MAX_XA2_VOICES) return;
    pthread_mutex_lock(&xa2_guest_lock);
    if (xa2_voices[id].g_state == XA2_SLOT_LIVE) {
        XA2Command cmd = { XA2_CMD_STOP, id, 0u, 0u };
        xa2_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&xa2_guest_lock);
}

void xa2_voice_flush(int id) {
    if (id < 0 || id >= MAX_XA2_VOICES) return;
    pthread_mutex_lock(&xa2_guest_lock);
    xa2_drain_retire_locked();
    XA2Voice *v = &xa2_voices[id];
    if (v->g_state == XA2_SLOT_LIVE) {
        uint32_t tail = atomic_load_explicit(&v->q_tail, memory_order_relaxed);
        atomic_store_explicit(&v->flush_target, tail, memory_order_release);
        XA2Command cmd = { XA2_CMD_FLUSH, id, tail, 0u };
        xa2_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&xa2_guest_lock);
}

void xa2_voice_exit_loop(int id) {
    if (id < 0 || id >= MAX_XA2_VOICES) return;
    XA2Voice *v = &xa2_voices[id];
    uint32_t head = atomic_load_explicit(&v->q_head, memory_order_acquire);
    uint32_t tail = atomic_load_explicit(&v->q_tail, memory_order_acquire);
    if (head != tail) {
        atomic_store_explicit(&v->q[head & XA2_QUEUE_MASK].exit_loop, 1, memory_order_relaxed);
    }
}

int xa2_voice_submit(int id, const float *pcm, unsigned frames, unsigned channels,
                     unsigned play_begin, unsigned play_length,
                     unsigned loop_begin, unsigned loop_length,
                     unsigned loop_count, uint32_t context) {
    if (id < 0 || id >= MAX_XA2_VOICES) return -1;
    if (channels < 1) channels = 1;
    if (channels > XA2_MAX_CH) channels = XA2_MAX_CH;

    float *copy = NULL;
    if (pcm && frames > 0) {
        size_t bytes = (size_t)frames * channels * sizeof(float);
        copy = (float *)malloc(bytes);
        if (!copy) return -1;
        memcpy(copy, pcm, bytes);
    }

    unsigned p_begin = play_begin < frames ? play_begin : frames;
    unsigned p_end = (play_length == 0 || p_begin + play_length > frames) ? frames : (p_begin + play_length);
    unsigned l_begin = loop_begin < frames ? loop_begin : 0;
    unsigned l_end = (loop_length == 0 || l_begin + loop_length > p_end) ? p_end : (l_begin + loop_length);

    pthread_mutex_lock(&xa2_guest_lock);
    xa2_drain_retire_locked();
    XA2Voice *v = &xa2_voices[id];
    uint32_t tail = atomic_load_explicit(&v->q_tail, memory_order_relaxed);
    uint32_t head = atomic_load_explicit(&v->q_head, memory_order_acquire);
    if (v->g_state != XA2_SLOT_LIVE || (uint32_t)(tail - head) >= XA2_QUEUE_CAP) {
        pthread_mutex_unlock(&xa2_guest_lock);
        free(copy);
        return -1;
    }
    XA2Buffer *b = &v->q[tail & XA2_QUEUE_MASK];
    memset(b, 0, sizeof *b);
    b->pcm = copy;
    b->frames = copy ? frames : 0;
    b->channels = channels;
    b->play_begin = p_begin;
    b->play_end = p_end;
    b->loop_begin = l_begin;
    b->loop_end = l_end;
    b->loop_count = loop_count;
    atomic_store_explicit(&b->exit_loop, 0, memory_order_relaxed);
    b->context = context;
    b->pos = (double)p_begin;
    atomic_store_explicit(&v->q_tail, tail + 1u, memory_order_release);
    pthread_mutex_unlock(&xa2_guest_lock);
    return 0;
}

void xa2_voice_get_state(int id, uint32_t *out_context, uint32_t *out_queued, uint64_t *out_samples_played) {
    uint32_t ctx = 0, queued = 0;
    uint64_t played = 0;
    if (id >= 0 && id < MAX_XA2_VOICES) {
        XA2Voice *v = &xa2_voices[id];
        uint64_t now = monotonic_ns();
        uint64_t last_mix = atomic_load_explicit(&xa2_last_mix_ns, memory_order_relaxed);
        if (last_mix == 0 || (now > last_mix && now - last_mix > 80000000ULL)) {
            // Headless / no-CoreAudio fallback: advance voice time under xa2_mix_busy CAS.
            pthread_mutex_lock(&xa2_guest_lock);
            int expected = 0;
            if (atomic_compare_exchange_strong_explicit(&xa2_mix_busy, &expected, 1,
                                                        memory_order_acquire, memory_order_relaxed)) {
                xa2_drain_cmds_audio(now);
                if (v->a_used && v->a_playing &&
                    atomic_load_explicit(&v->q_head, memory_order_relaxed) !=
                    atomic_load_explicit(&v->q_tail, memory_order_acquire)) {
                    uint64_t dt_ns = now > v->last_step_ns ? (now - v->last_step_ns) : 0;
                    if (dt_ns > 50000000ULL) dt_ns = 50000000ULL;
                    unsigned sim_frames = (unsigned)((dt_ns * 48000ULL) / 1000000000ULL);
                    if (sim_frames > 0)
                        xa2_advance_voice_audio(v, sim_frames, 48000.0, NULL, NULL, now, 1.0f);
                }
                atomic_store_explicit(&xa2_mix_busy, 0, memory_order_release);
            }
            xa2_drain_retire_locked();
            pthread_mutex_unlock(&xa2_guest_lock);
        }
        uint32_t head = atomic_load_explicit(&v->q_head, memory_order_acquire);
        uint32_t tail = atomic_load_explicit(&v->q_tail, memory_order_acquire);
        uint32_t flt = atomic_load_explicit(&v->flush_target, memory_order_acquire);
        uint32_t eff_head = ((int32_t)(flt - head) > 0) ? flt : head;
        if ((int32_t)(tail - eff_head) > 0) {
            queued = (uint32_t)(tail - eff_head);
            ctx = v->q[eff_head & XA2_QUEUE_MASK].context;
        }
        played = atomic_load_explicit(&v->pub_samples_played, memory_order_relaxed);
    }
    if (out_context) *out_context = ctx;
    if (out_queued) *out_queued = queued;
    if (out_samples_played) *out_samples_played = played;
}

void xa2_audio_mix(float *left, float *right, unsigned frames, double rate, float master_gain) {
    if (rate <= 0.0 || frames == 0) return;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&xa2_mix_busy, &expected, 1,
                                                 memory_order_acquire, memory_order_relaxed)) {
        return;
    }
    uint64_t now = monotonic_ns();
    atomic_store_explicit(&xa2_last_mix_ns, now, memory_order_relaxed);
    xa2_drain_cmds_audio(now);
    for (int k = 0; k < xa2_active_count; ) {
        int id = xa2_active_ids[k];
        XA2Voice *v = &xa2_voices[id];
        if (!v->a_used || !v->a_playing) {
            xa2_active_remove_audio(id);
            continue;
        }
        xa2_advance_voice_audio(v, frames, rate, left, right, now, master_gain);
        k++;
    }
    atomic_store_explicit(&xa2_mix_busy, 0, memory_order_release);
}
