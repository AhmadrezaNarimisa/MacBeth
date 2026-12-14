// DirectSound PCM buffers mixed into native float stereo with DSFX (ParamEq, Distortion)
// and DS3D spatial attenuation/panning. Lock-free real-time CoreAudio callback: the audio
// thread never acquires a mutex and never calls malloc/free.
#include "FNVNativeMedia.h"
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define MAX_VOICES 4096
#define DS_CMD_CAP 4096
#define DS_CMD_MASK (DS_CMD_CAP - 1)
#define DS_RETIRE_CAP 4096
#define DS_RETIRE_MASK (DS_RETIRE_CAP - 1)

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

typedef struct {
    float b0, b1, b2, a1, a2;
    float z1[2], z2[2];
    int valid;
} Biquad;

typedef struct {
    int enabled;
    float center_hz, bw_semitones, gain_db;
    double coeff_rate;
    Biquad bq;
} FxParamEq;

typedef struct {
    int enabled;
    float gain_db, edge_pct, post_center_hz, post_bw_hz, pre_lp_hz;
    float post_gain, drive, norm;
    double coeff_rate;
    Biquad pre_lp;
    Biquad post_bp;
} FxDistortion;

typedef struct {
    uint8_t *data;
    uint32_t bytes, refs;
    unsigned channels, rate, bits, format, alignment;
} PCM;

// Guest-owned voice shadow (protected solely by ds_guest_lock; never touched by CoreAudio).
typedef struct {
    int used;
    PCM *pcm;
    unsigned frequency;
    int volume, pan;
    int is_3d;
    uint32_t mode_3d; // 0=NORMAL, 1=HEADRELATIVE, 2=DISABLE
    float pos[3];
    float min_dist, max_dist;
    uint32_t gen;
} GuestVoice;

// Shared per-voice atomic scalars & published cursor/state (wait-free between guest and audio).
typedef struct {
    _Atomic float left;
    _Atomic float right;
    _Atomic float spatial_l;
    _Atomic float spatial_r;
    _Atomic uint32_t frequency;
    _Atomic uint32_t pub_cursor;
    _Atomic int pub_playing;
    _Atomic int pub_loop;
    _Atomic uint32_t cmd_gen;
    _Atomic int active_slot;
} DSAtomicParams;

// Audio-thread-owned voice state (touched exclusively by fnv_audio_mix).
typedef struct {
    PCM *pcm;
    double frame;
    int playing, loop;
    uint32_t seen_gen;
    FxParamEq fx_eq;
    FxDistortion fx_dist;
} MixVoice;

enum {
    DS_CMD_CREATE = 1,
    DS_CMD_DESTROY,
    DS_CMD_PLAY,
    DS_CMD_STOP,
    DS_CMD_SEEK,
    DS_CMD_FX_CLEAR,
    DS_CMD_FX_EQ,
    DS_CMD_FX_DIST,
};

typedef struct {
    uint32_t type;
    uint32_t id;
    uint32_t gen;
    int loop;
    double frame;
    PCM *pcm;           // CREATE: voice PCM; DESTROY: final-ref PCM to retire (or NULL)
    FxParamEq fx_eq;
    FxDistortion fx_dist;
} DSCommand;

static pthread_mutex_t ds_guest_lock = PTHREAD_MUTEX_INITIALIZER;
static GuestVoice gvoices[MAX_VOICES];
static DSAtomicParams ds_atom[MAX_VOICES];
static MixVoice mvoices[MAX_VOICES];

// Compact list of 3D voices on guest side so fnv_audio_listener_commit() is O(N_3D), not O(4096).
static uint32_t g_3d_ids[MAX_VOICES];
static uint32_t g_3d_pos[MAX_VOICES]; // 1-based index into g_3d_ids, 0 = not in list
static uint32_t g_3d_count;

// Compact list of playing voices on audio side so fnv_audio_mix() is O(N_active), not O(4096).
static uint32_t ds_active_ids[MAX_VOICES];
static uint32_t ds_active_pos[MAX_VOICES]; // 1-based index into ds_active_ids, 0 = not active
static uint32_t ds_active_count;

// Lock-free SPSC command ring (guest producers serialized by ds_guest_lock -> single CoreAudio consumer).
static DSCommand ds_cmd_q[DS_CMD_CAP];
static _Atomic uint32_t ds_cmd_head;
static _Atomic uint32_t ds_cmd_tail;

// Lock-free SPSC retire ring (single CoreAudio producer -> guest consumer frees PCM off audio thread).
static PCM *ds_retire_q[DS_RETIRE_CAP];
static _Atomic uint32_t ds_ret_head;
static _Atomic uint32_t ds_ret_tail;

static _Atomic float ds_master_gain = 1.0f;
static _Atomic uint32_t ds_last_rate_hz = 48000u;
static _Atomic uint64_t ds_mix_calls;

static struct {
    float pos[3];
    float front[3];
    float top[3];
    float rolloff;
} g_listener = {
    {0.0f, 0.0f, 0.0f},
    {0.0f, 0.0f, 1.0f},
    {0.0f, 1.0f, 0.0f},
    1.0f,
};

static float clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static float gain(int db) {
    return db <= -10000 ? 0.0f : powf(10.0f, fminf(0.0f, (float)db) / 2000.0f);
}

static void publish_gains(uint32_t id, const GuestVoice *v) {
    float l = gain(v->volume) * gain(v->pan > 0 ? -v->pan : 0);
    float r = gain(v->volume) * gain(v->pan < 0 ? v->pan : 0);
    atomic_store_explicit(&ds_atom[id].left, l, memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].right, r, memory_order_relaxed);
}

static void update_3d_locked(uint32_t id, const GuestVoice *v) {
    if (!v->is_3d || v->mode_3d == 2u) {
        atomic_store_explicit(&ds_atom[id].spatial_l, 1.0f, memory_order_relaxed);
        atomic_store_explicit(&ds_atom[id].spatial_r, 1.0f, memory_order_relaxed);
        return;
    }
    float rx, ry, rz;
    if (v->mode_3d == 1u) { // DS3DMODE_HEADRELATIVE
        rx = v->pos[0]; ry = v->pos[1]; rz = v->pos[2];
    } else {
        rx = v->pos[0] - g_listener.pos[0];
        ry = v->pos[1] - g_listener.pos[1];
        rz = v->pos[2] - g_listener.pos[2];
    }
    float dist = sqrtf(rx * rx + ry * ry + rz * rz);
    float min_d = v->min_dist > 0.001f ? v->min_dist : 1.0f;
    float max_d = v->max_dist > min_d ? v->max_dist : 1e9f;
    float rolloff = g_listener.rolloff >= 0.0f ? g_listener.rolloff : 1.0f;

    float att = 1.0f;
    if (dist >= max_d) {
        att = 0.0f;
    } else if (dist > min_d && rolloff > 0.0f) {
        float eff = min_d + (dist - min_d) * rolloff;
        att = min_d / eff;
    }
    att = clampf(att, 0.0f, 1.0f);

    float fx = g_listener.front[0], fy = g_listener.front[1], fz = g_listener.front[2];
    float tx = g_listener.top[0],   ty = g_listener.top[1],   tz = g_listener.top[2];
    float ux = ty * fz - tz * fy;
    float uy = tz * fx - tx * fz;
    float uz = tx * fy - ty * fx;
    float ulen = sqrtf(ux * ux + uy * uy + uz * uz);
    float pan = 0.0f;
    if (dist > 1e-4f && ulen > 1e-4f) {
        pan = (rx * ux + ry * uy + rz * uz) / (dist * ulen);
        pan = clampf(pan, -1.0f, 1.0f);
    }
    float pl = sqrtf(clampf(1.0f - pan, 0.0f, 2.0f));
    float pr = sqrtf(clampf(1.0f + pan, 0.0f, 2.0f));
    pl = 0.25f + 0.75f * pl;
    pr = 0.25f + 0.75f * pr;
    atomic_store_explicit(&ds_atom[id].spatial_l, att * fminf(pl, 1.25f), memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].spatial_r, att * fminf(pr, 1.25f), memory_order_relaxed);
}

static void g_3d_add_locked(uint32_t id) {
    if (g_3d_pos[id] == 0) {
        g_3d_ids[g_3d_count] = id;
        g_3d_pos[id] = ++g_3d_count;
    }
}

static void g_3d_remove_locked(uint32_t id) {
    uint32_t pos = g_3d_pos[id];
    if (pos == 0) return;
    uint32_t idx = pos - 1;
    uint32_t last_id = g_3d_ids[--g_3d_count];
    if (idx < g_3d_count) {
        g_3d_ids[idx] = last_id;
        g_3d_pos[last_id] = idx + 1;
    }
    g_3d_pos[id] = 0;
}

static inline float bq_process(Biquad *bq, float x, int ch) {
    if (!bq->valid) return x;
    float y = bq->b0 * x + bq->z1[ch];
    bq->z1[ch] = bq->b1 * x - bq->a1 * y + bq->z2[ch];
    bq->z2[ch] = bq->b2 * x - bq->a2 * y;
    return isfinite(y) ? y : 0.0f;
}

static void bq_peaking(Biquad *bq, double fs, float fc, float bw_oct, float gain_db) {
    fc = clampf(fc, 20.0f, (float)(fs * 0.45));
    bw_oct = clampf(bw_oct, 0.05f, 4.0f);
    gain_db = clampf(gain_db, -15.0f, 15.0f);
    double A = pow(10.0, (double)gain_db / 40.0);
    double w0 = 2.0 * M_PI * (double)fc / fs;
    double sw = sin(w0), cw = cos(w0);
    double alpha = sw * sinh((log(2.0) * 0.5) * (double)bw_oct * (w0 / (sw > 1e-6 ? sw : 1e-6)));
    double a0 = 1.0 + alpha / A;
    bq->b0 = (float)((1.0 + alpha * A) / a0);
    bq->b1 = (float)((-2.0 * cw) / a0);
    bq->b2 = (float)((1.0 - alpha * A) / a0);
    bq->a1 = (float)((-2.0 * cw) / a0);
    bq->a2 = (float)((1.0 - alpha / A) / a0);
    bq->valid = 1;
}

static void bq_lowpass(Biquad *bq, double fs, float fc) {
    fc = clampf(fc, 60.0f, (float)(fs * 0.45));
    double w0 = 2.0 * M_PI * (double)fc / fs;
    double sw = sin(w0), cw = cos(w0);
    double alpha = sw / (2.0 * 0.70710678);
    double a0 = 1.0 + alpha;
    bq->b0 = (float)(((1.0 - cw) * 0.5) / a0);
    bq->b1 = (float)((1.0 - cw) / a0);
    bq->b2 = (float)(((1.0 - cw) * 0.5) / a0);
    bq->a1 = (float)((-2.0 * cw) / a0);
    bq->a2 = (float)((1.0 - alpha) / a0);
    bq->valid = 1;
}

static void bq_bandpass(Biquad *bq, double fs, float fc, float bw_hz) {
    fc = clampf(fc, 80.0f, (float)(fs * 0.45));
    bw_hz = clampf(bw_hz, 40.0f, (float)(fs * 0.45));
    double Q = clampf(fc / bw_hz, 0.25f, 16.0f);
    double w0 = 2.0 * M_PI * (double)fc / fs;
    double sw = sin(w0), cw = cos(w0);
    double alpha = sw / (2.0 * Q);
    double a0 = 1.0 + alpha;
    bq->b0 = (float)(alpha / a0);
    bq->b1 = 0.0f;
    bq->b2 = (float)(-alpha / a0);
    bq->a1 = (float)((-2.0 * cw) / a0);
    bq->a2 = (float)((1.0 - alpha) / a0);
    bq->valid = 1;
}

static void ensure_fx_coeffs(MixVoice *v, double rate) {
    if (v->fx_eq.enabled && v->fx_eq.coeff_rate != rate) {
        bq_peaking(&v->fx_eq.bq, rate, v->fx_eq.center_hz, v->fx_eq.bw_semitones / 12.0f, v->fx_eq.gain_db);
        v->fx_eq.coeff_rate = rate;
    }
    if (v->fx_dist.enabled && v->fx_dist.coeff_rate != rate) {
        bq_lowpass(&v->fx_dist.pre_lp, rate, v->fx_dist.pre_lp_hz);
        bq_bandpass(&v->fx_dist.post_bp, rate, v->fx_dist.post_center_hz, v->fx_dist.post_bw_hz);
        float edge = clampf(v->fx_dist.edge_pct / 100.0f, 0.0f, 1.0f);
        v->fx_dist.drive = 5.0f + edge * 25.0f;
        v->fx_dist.norm = 1.0f;
        v->fx_dist.post_gain = powf(10.0f, clampf(v->fx_dist.gain_db, -60.0f, 0.0f) / 20.0f);
        v->fx_dist.coeff_rate = rate;
    }
}

// Guest-side: free retired PCM buffers returned by the audio thread.
static void ds_drain_retire_locked(void) {
    uint32_t head = atomic_load_explicit(&ds_ret_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&ds_ret_tail, memory_order_acquire);
    while (head != tail) {
        PCM *p = ds_retire_q[head & DS_RETIRE_MASK];
        head++;
        atomic_store_explicit(&ds_ret_head, head, memory_order_release);
        if (p) {
            free(p->data);
            free(p);
        }
    }
}

// Guest-side: push command to lock-free SPSC ring (caller holds ds_guest_lock).
static void ds_push_cmd_locked(const DSCommand *cmd) {
    uint32_t tail = atomic_load_explicit(&ds_cmd_tail, memory_order_relaxed);
    for (int tries = 0; tries < 2000; tries++) {
        uint32_t head = atomic_load_explicit(&ds_cmd_head, memory_order_acquire);
        if ((uint32_t)(tail - head) < DS_CMD_CAP) {
            ds_cmd_q[tail & DS_CMD_MASK] = *cmd;
            atomic_store_explicit(&ds_cmd_tail, tail + 1u, memory_order_release);
            return;
        }
        if (atomic_load_explicit(&ds_mix_calls, memory_order_relaxed) == 0) return;
        sched_yield();
    }
}

// Audio-side: push retired PCM to guest for deferred free (never calls free on audio thread).
static void ds_retire_pcm_audio(PCM *p) {
    if (!p) return;
    uint32_t tail = atomic_load_explicit(&ds_ret_tail, memory_order_relaxed);
    uint32_t head = atomic_load_explicit(&ds_ret_head, memory_order_acquire);
    if ((uint32_t)(tail - head) < DS_RETIRE_CAP) {
        ds_retire_q[tail & DS_RETIRE_MASK] = p;
        atomic_store_explicit(&ds_ret_tail, tail + 1u, memory_order_release);
    }
}

static void ds_active_add_audio(uint32_t id) {
    if (ds_active_pos[id] == 0) {
        ds_active_ids[ds_active_count] = id;
        ds_active_pos[id] = ++ds_active_count;
    }
}

static void ds_active_remove_audio(uint32_t id) {
    uint32_t pos = ds_active_pos[id];
    if (pos == 0) return;
    uint32_t idx = pos - 1;
    uint32_t last_id = ds_active_ids[--ds_active_count];
    if (idx < ds_active_count) {
        ds_active_ids[idx] = last_id;
        ds_active_pos[last_id] = idx + 1;
    }
    ds_active_pos[id] = 0;
}

static uint32_t alloc_slot_locked(void) {
    for (uint32_t i = 1; i < MAX_VOICES; i++) {
        if (!gvoices[i].used) return i;
    }
    return 0;
}

static GuestVoice *gget_locked(uint32_t id) {
    return (id > 0 && id < MAX_VOICES && gvoices[id].used) ? &gvoices[id] : NULL;
}

uint32_t fnv_audio_voice_create(uint32_t bytes, unsigned channels, unsigned rate, unsigned bits, unsigned format) {
    if (!bytes || bytes > 64u * 1024 * 1024 || channels < 1 || channels > 2 || rate < 100 || rate > 200000 ||
        !((format == 1 && (bits == 8 || bits == 16 || bits == 24 || bits == 32)) || (format == 3 && bits == 32)))
        return 0;
    PCM *p = calloc(1, sizeof *p);
    if (!p) return 0;
    p->data = calloc(1, bytes);
    if (!p->data) { free(p); return 0; }
    p->bytes = bytes; p->refs = 1; p->channels = channels; p->rate = rate; p->bits = bits; p->format = format;
    p->alignment = channels * (bits / 8);
    if (format == 1 && bits == 8) memset(p->data, 128, bytes);

    pthread_mutex_lock(&ds_guest_lock);
    ds_drain_retire_locked();
    uint32_t id = alloc_slot_locked();
    if (!id) {
        pthread_mutex_unlock(&ds_guest_lock);
        free(p->data);
        free(p);
        return 0;
    }
    GuestVoice *v = &gvoices[id];
    memset(v, 0, sizeof *v);
    v->used = 1;
    v->pcm = p;
    v->frequency = rate;
    v->min_dist = 1.0f;
    v->max_dist = 1e9f;
    v->gen = 1;

    publish_gains(id, v);
    atomic_store_explicit(&ds_atom[id].spatial_l, 1.0f, memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].spatial_r, 1.0f, memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].frequency, rate, memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].pub_cursor, 0u, memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].pub_playing, 0, memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].pub_loop, 0, memory_order_relaxed);
    atomic_store_explicit(&ds_atom[id].cmd_gen, v->gen, memory_order_release);
    atomic_store_explicit(&ds_atom[id].active_slot, 1, memory_order_release);

    DSCommand cmd;
    memset(&cmd, 0, sizeof cmd);
    cmd.type = DS_CMD_CREATE;
    cmd.id = id;
    cmd.gen = v->gen;
    cmd.pcm = p;
    ds_push_cmd_locked(&cmd);
    pthread_mutex_unlock(&ds_guest_lock);
    return id;
}

uint32_t fnv_audio_voice_duplicate(uint32_t id) {
    uint32_t copy = 0;
    pthread_mutex_lock(&ds_guest_lock);
    ds_drain_retire_locked();
    GuestVoice *old = gget_locked(id);
    if (old) {
        copy = alloc_slot_locked();
        if (copy) {
            GuestVoice *v = &gvoices[copy];
            *v = *old;
            v->used = 1;
            v->gen = 1;
            v->pcm->refs++;
            if (v->is_3d) g_3d_add_locked(copy);

            publish_gains(copy, v);
            update_3d_locked(copy, v);
            atomic_store_explicit(&ds_atom[copy].frequency, v->frequency, memory_order_relaxed);
            atomic_store_explicit(&ds_atom[copy].pub_cursor, 0u, memory_order_relaxed);
            atomic_store_explicit(&ds_atom[copy].pub_playing, 0, memory_order_relaxed);
            atomic_store_explicit(&ds_atom[copy].pub_loop, 0, memory_order_relaxed);
            atomic_store_explicit(&ds_atom[copy].cmd_gen, v->gen, memory_order_release);
            atomic_store_explicit(&ds_atom[copy].active_slot, 1, memory_order_release);

            DSCommand cmd;
            memset(&cmd, 0, sizeof cmd);
            cmd.type = DS_CMD_CREATE;
            cmd.id = copy;
            cmd.gen = v->gen;
            cmd.pcm = v->pcm;
            ds_push_cmd_locked(&cmd);
        }
    }
    pthread_mutex_unlock(&ds_guest_lock);
    return copy;
}

int fnv_audio_voice_destroy(uint32_t id) {
    int last = 0;
    pthread_mutex_lock(&ds_guest_lock);
    ds_drain_retire_locked();
    GuestVoice *v = gget_locked(id);
    if (v) {
        PCM *retire = NULL;
        if (!--v->pcm->refs) {
            retire = v->pcm;
            last = 1;
        }
        g_3d_remove_locked(id);
        v->used = 0;
        v->pcm = NULL;
        atomic_store_explicit(&ds_atom[id].active_slot, 0, memory_order_release);
        atomic_store_explicit(&ds_atom[id].pub_playing, 0, memory_order_relaxed);
        atomic_store_explicit(&ds_atom[id].pub_loop, 0, memory_order_relaxed);
        atomic_store_explicit(&ds_atom[id].pub_cursor, 0u, memory_order_relaxed);

        DSCommand cmd;
        memset(&cmd, 0, sizeof cmd);
        cmd.type = DS_CMD_DESTROY;
        cmd.id = id;
        cmd.pcm = retire;
        ds_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&ds_guest_lock);
    return last;
}

void fnv_audio_voice_write(uint32_t id, uint32_t offset, const void *data, uint32_t bytes) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v && v->pcm && offset < v->pcm->bytes) {
        if (bytes > v->pcm->bytes - offset) bytes = v->pcm->bytes - offset;
        memcpy(v->pcm->data + offset, data, bytes);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_play(uint32_t id, int loop) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v) {
        uint32_t gen = ++v->gen;
        atomic_store_explicit(&ds_atom[id].pub_playing, 1, memory_order_relaxed);
        atomic_store_explicit(&ds_atom[id].pub_loop, !!loop, memory_order_relaxed);
        atomic_store_explicit(&ds_atom[id].cmd_gen, gen, memory_order_release);

        DSCommand cmd;
        memset(&cmd, 0, sizeof cmd);
        cmd.type = DS_CMD_PLAY;
        cmd.id = id;
        cmd.gen = gen;
        cmd.loop = !!loop;
        ds_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_stop(uint32_t id) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v) {
        uint32_t gen = ++v->gen;
        atomic_store_explicit(&ds_atom[id].pub_playing, 0, memory_order_relaxed);
        atomic_store_explicit(&ds_atom[id].cmd_gen, gen, memory_order_release);

        DSCommand cmd;
        memset(&cmd, 0, sizeof cmd);
        cmd.type = DS_CMD_STOP;
        cmd.id = id;
        cmd.gen = gen;
        ds_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_seek(uint32_t id, uint32_t offset) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v && v->pcm && v->pcm->bytes && v->pcm->alignment) {
        uint32_t frame = (offset % v->pcm->bytes) / v->pcm->alignment;
        uint32_t gen = ++v->gen;
        atomic_store_explicit(&ds_atom[id].pub_cursor, frame * v->pcm->alignment, memory_order_relaxed);
        atomic_store_explicit(&ds_atom[id].cmd_gen, gen, memory_order_release);

        DSCommand cmd;
        memset(&cmd, 0, sizeof cmd);
        cmd.type = DS_CMD_SEEK;
        cmd.id = id;
        cmd.gen = gen;
        cmd.frame = (double)frame;
        ds_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

uint32_t fnv_audio_voice_cursor(uint32_t id, int *playing, int *loop) {
    if (id == 0 || id >= MAX_VOICES || !atomic_load_explicit(&ds_atom[id].active_slot, memory_order_acquire)) {
        if (playing) *playing = 0;
        if (loop) *loop = 0;
        return 0;
    }
    if (playing) *playing = atomic_load_explicit(&ds_atom[id].pub_playing, memory_order_relaxed);
    if (loop) *loop = atomic_load_explicit(&ds_atom[id].pub_loop, memory_order_relaxed);
    return atomic_load_explicit(&ds_atom[id].pub_cursor, memory_order_relaxed);
}

void fnv_audio_voice_volume(uint32_t id, int db) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v) { v->volume = db; publish_gains(id, v); }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_pan(uint32_t id, int db) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v) { v->pan = db; publish_gains(id, v); }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_frequency(uint32_t id, unsigned hz) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v && v->pcm) {
        v->frequency = hz ? hz : v->pcm->rate;
        atomic_store_explicit(&ds_atom[id].frequency, v->frequency, memory_order_relaxed);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_master_volume(int db) {
    atomic_store_explicit(&ds_master_gain, gain(db), memory_order_relaxed);
}

// ---- DSFX setters (precompute biquad coefficients off the audio thread) ------------------------
void fnv_audio_voice_fx_clear(uint32_t id) {
    pthread_mutex_lock(&ds_guest_lock);
    if (gget_locked(id)) {
        DSCommand cmd;
        memset(&cmd, 0, sizeof cmd);
        cmd.type = DS_CMD_FX_CLEAR;
        cmd.id = id;
        ds_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_fx_parameq(uint32_t id, float center_hz, float bandwidth_semitones, float gain_db) {
    pthread_mutex_lock(&ds_guest_lock);
    if (gget_locked(id)) {
        double rate = (double)atomic_load_explicit(&ds_last_rate_hz, memory_order_relaxed);
        if (rate <= 0.0) rate = 48000.0;
        DSCommand cmd;
        memset(&cmd, 0, sizeof cmd);
        cmd.type = DS_CMD_FX_EQ;
        cmd.id = id;
        cmd.fx_eq.enabled = 1;
        cmd.fx_eq.center_hz = center_hz;
        cmd.fx_eq.bw_semitones = bandwidth_semitones;
        cmd.fx_eq.gain_db = gain_db;
        cmd.fx_eq.coeff_rate = rate;
        bq_peaking(&cmd.fx_eq.bq, rate, center_hz, bandwidth_semitones / 12.0f, gain_db);
        ds_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_fx_distortion(uint32_t id, float gain_db, float edge_pct,
                                   float post_eq_center_hz, float post_eq_bw_hz, float pre_lowpass_hz) {
    pthread_mutex_lock(&ds_guest_lock);
    if (gget_locked(id)) {
        double rate = (double)atomic_load_explicit(&ds_last_rate_hz, memory_order_relaxed);
        if (rate <= 0.0) rate = 48000.0;
        DSCommand cmd;
        memset(&cmd, 0, sizeof cmd);
        cmd.type = DS_CMD_FX_DIST;
        cmd.id = id;
        cmd.fx_dist.enabled = 1;
        cmd.fx_dist.gain_db = gain_db;
        cmd.fx_dist.edge_pct = edge_pct;
        cmd.fx_dist.post_center_hz = post_eq_center_hz;
        cmd.fx_dist.post_bw_hz = post_eq_bw_hz;
        cmd.fx_dist.pre_lp_hz = pre_lowpass_hz;
        cmd.fx_dist.coeff_rate = rate;
        bq_lowpass(&cmd.fx_dist.pre_lp, rate, pre_lowpass_hz);
        bq_bandpass(&cmd.fx_dist.post_bp, rate, post_eq_center_hz, post_eq_bw_hz);
        float edge = clampf(edge_pct / 100.0f, 0.0f, 1.0f);
        cmd.fx_dist.drive = 5.0f + edge * 25.0f;
        cmd.fx_dist.norm = 1.0f;
        cmd.fx_dist.post_gain = powf(10.0f, clampf(gain_db, -60.0f, 0.0f) / 20.0f);
        ds_push_cmd_locked(&cmd);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

// ---- DS3D setters ------------------------------------------------------------------------------
void fnv_audio_voice_set_3d_enable(uint32_t id, int is_3d) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v) {
        v->is_3d = !!is_3d;
        if (v->is_3d) g_3d_add_locked(id);
        else g_3d_remove_locked(id);
        update_3d_locked(id, v);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_set_3d_pos(uint32_t id, float x, float y, float z) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v && isfinite(x) && isfinite(y) && isfinite(z)) {
        v->pos[0] = x; v->pos[1] = y; v->pos[2] = z;
        update_3d_locked(id, v);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_set_3d_distances(uint32_t id, float min_dist, float max_dist) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v) {
        if (isfinite(min_dist) && min_dist > 0.0f) v->min_dist = min_dist;
        if (isfinite(max_dist) && max_dist > 0.0f) v->max_dist = max_dist;
        update_3d_locked(id, v);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_voice_set_3d_mode(uint32_t id, uint32_t mode) {
    pthread_mutex_lock(&ds_guest_lock);
    GuestVoice *v = gget_locked(id);
    if (v) { v->mode_3d = mode; update_3d_locked(id, v); }
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_listener_set_pos(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return;
    pthread_mutex_lock(&ds_guest_lock);
    g_listener.pos[0] = x; g_listener.pos[1] = y; g_listener.pos[2] = z;
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_listener_set_orientation(float fx, float fy, float fz, float tx, float ty, float tz) {
    if (!isfinite(fx) || !isfinite(fy) || !isfinite(fz) || !isfinite(tx) || !isfinite(ty) || !isfinite(tz)) return;
    pthread_mutex_lock(&ds_guest_lock);
    g_listener.front[0] = fx; g_listener.front[1] = fy; g_listener.front[2] = fz;
    g_listener.top[0]   = tx; g_listener.top[1]   = ty; g_listener.top[2]   = tz;
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_listener_set_rolloff(float rolloff) {
    if (!isfinite(rolloff) || rolloff < 0.0f) return;
    pthread_mutex_lock(&ds_guest_lock);
    g_listener.rolloff = rolloff;
    pthread_mutex_unlock(&ds_guest_lock);
}

void fnv_audio_listener_commit(void) {
    pthread_mutex_lock(&ds_guest_lock);
    for (uint32_t i = 0; i < g_3d_count; i++) {
        uint32_t id = g_3d_ids[i];
        GuestVoice *v = &gvoices[id];
        if (v->used && v->is_3d) update_3d_locked(id, v);
    }
    pthread_mutex_unlock(&ds_guest_lock);
}

// ---- CoreAudio real-time thread (100% lock-free, zero malloc/free) -----------------------------
static void ds_drain_cmds_audio(void) {
    uint32_t head = atomic_load_explicit(&ds_cmd_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&ds_cmd_tail, memory_order_acquire);
    while (head != tail) {
        DSCommand cmd = ds_cmd_q[head & DS_CMD_MASK];
        head++;
        atomic_store_explicit(&ds_cmd_head, head, memory_order_release);
        if (cmd.id == 0 || cmd.id >= MAX_VOICES) continue;
        MixVoice *m = &mvoices[cmd.id];
        switch (cmd.type) {
        case DS_CMD_CREATE:
            memset(m, 0, sizeof *m);
            m->pcm = cmd.pcm;
            m->seen_gen = cmd.gen;
            ds_active_remove_audio(cmd.id);
            break;
        case DS_CMD_DESTROY:
            ds_active_remove_audio(cmd.id);
            memset(m, 0, sizeof *m);
            if (cmd.pcm) ds_retire_pcm_audio(cmd.pcm);
            break;
        case DS_CMD_PLAY:
            m->seen_gen = cmd.gen;
            if (m->pcm) {
                m->playing = 1;
                m->loop = cmd.loop;
                ds_active_add_audio(cmd.id);
            }
            break;
        case DS_CMD_STOP:
            m->seen_gen = cmd.gen;
            m->playing = 0;
            ds_active_remove_audio(cmd.id);
            break;
        case DS_CMD_SEEK:
            m->seen_gen = cmd.gen;
            m->frame = cmd.frame;
            break;
        case DS_CMD_FX_CLEAR:
            memset(&m->fx_eq, 0, sizeof m->fx_eq);
            memset(&m->fx_dist, 0, sizeof m->fx_dist);
            break;
        case DS_CMD_FX_EQ: {
            float z10 = m->fx_eq.bq.z1[0], z11 = m->fx_eq.bq.z1[1];
            float z20 = m->fx_eq.bq.z2[0], z21 = m->fx_eq.bq.z2[1];
            m->fx_eq = cmd.fx_eq;
            m->fx_eq.bq.z1[0] = z10; m->fx_eq.bq.z1[1] = z11;
            m->fx_eq.bq.z2[0] = z20; m->fx_eq.bq.z2[1] = z21;
            break;
        }
        case DS_CMD_FX_DIST: {
            Biquad old_lp = m->fx_dist.pre_lp;
            Biquad old_bp = m->fx_dist.post_bp;
            m->fx_dist = cmd.fx_dist;
            m->fx_dist.pre_lp.z1[0] = old_lp.z1[0]; m->fx_dist.pre_lp.z1[1] = old_lp.z1[1];
            m->fx_dist.pre_lp.z2[0] = old_lp.z2[0]; m->fx_dist.pre_lp.z2[1] = old_lp.z2[1];
            m->fx_dist.post_bp.z1[0] = old_bp.z1[0]; m->fx_dist.post_bp.z1[1] = old_bp.z1[1];
            m->fx_dist.post_bp.z2[0] = old_bp.z2[0]; m->fx_dist.post_bp.z2[1] = old_bp.z2[1];
            break;
        }
        }
    }
}

static inline float sample(const PCM *p, uint32_t frame, unsigned channel) {
    const uint8_t *s = p->data + (size_t)frame * p->alignment + (channel < p->channels ? channel : 0) * (p->bits / 8);
    if (p->format == 3) { float f; memcpy(&f, s, 4); return isfinite(f) ? f : 0.0f; }
    if (p->bits == 8) return ((int)*s - 128) / 128.0f;
    if (p->bits == 16) { int16_t v; memcpy(&v, s, 2); return v / 32768.0f; }
    if (p->bits == 24) { int32_t v = (int32_t)((uint32_t)s[0] << 8 | (uint32_t)s[1] << 16 | (uint32_t)s[2] << 24); return v / 2147483648.0f; }
    int32_t v; memcpy(&v, s, 4); return v / 2147483648.0f;
}

void fnv_audio_mix(float *left, float *right, unsigned frames, double rate) {
    memset(left, 0, frames * sizeof *left);
    memset(right, 0, frames * sizeof *right);
    if (rate <= 0.0 || frames == 0) return;

    atomic_fetch_add_explicit(&ds_mix_calls, 1u, memory_order_relaxed);
    atomic_store_explicit(&ds_last_rate_hz, (uint32_t)rate, memory_order_relaxed);
    ds_drain_cmds_audio();

    const float mg = atomic_load_explicit(&ds_master_gain, memory_order_relaxed);
    for (uint32_t k = 0; k < ds_active_count; ) {
        uint32_t id = ds_active_ids[k];
        MixVoice *v = &mvoices[id];
        PCM *p = v->pcm;
        if (!v->playing || !p || !p->alignment) {
            ds_active_remove_audio(id);
            continue;
        }
        uint32_t total = p->bytes / p->alignment;
        if (!total) {
            v->playing = 0;
            ds_active_remove_audio(id);
            if (v->seen_gen == atomic_load_explicit(&ds_atom[id].cmd_gen, memory_order_acquire))
                atomic_store_explicit(&ds_atom[id].pub_playing, 0, memory_order_relaxed);
            continue;
        }

        const DSAtomicParams *ap = &ds_atom[id];
        unsigned freq = atomic_load_explicit(&ap->frequency, memory_order_relaxed);
        double step = (double)(freq ? freq : p->rate) / rate;
        float gl = atomic_load_explicit(&ap->left, memory_order_relaxed) *
                   atomic_load_explicit(&ap->spatial_l, memory_order_relaxed) * mg;
        float gr = atomic_load_explicit(&ap->right, memory_order_relaxed) *
                   atomic_load_explicit(&ap->spatial_r, memory_order_relaxed) * mg;
        int has_fx = v->fx_eq.enabled || v->fx_dist.enabled;

        if (!has_fx && p->format == 1 && p->bits == 16) {
            const int16_t *pcm16 = (const int16_t *)(const void *)p->data;
            const float inv16 = 1.0f / 32768.0f;
            const float sgl = gl * inv16, sgr = gr * inv16;
            if (p->channels == 1) {
                for (unsigned i = 0; i < frames; i++) {
                    if (v->frame >= total) {
                        if (v->loop) v->frame = fmod(v->frame, (double)total);
                        else { v->playing = 0; v->frame = 0.0; break; }
                    }
                    uint32_t a = (uint32_t)v->frame;
                    uint32_t b = (a + 1 < total) ? (a + 1) : (v->loop ? 0u : a);
                    float frac = (float)(v->frame - (double)a);
                    float s = (float)pcm16[a] + ((float)pcm16[b] - (float)pcm16[a]) * frac;
                    left[i] += s * sgl;
                    right[i] += s * sgr;
                    v->frame += step;
                }
            } else {
                for (unsigned i = 0; i < frames; i++) {
                    if (v->frame >= total) {
                        if (v->loop) v->frame = fmod(v->frame, (double)total);
                        else { v->playing = 0; v->frame = 0.0; break; }
                    }
                    uint32_t a = (uint32_t)v->frame;
                    uint32_t b = (a + 1 < total) ? (a + 1) : (v->loop ? 0u : a);
                    float frac = (float)(v->frame - (double)a);
                    float l0 = (float)pcm16[(size_t)a * 2u], r0 = (float)pcm16[(size_t)a * 2u + 1u];
                    float l1 = (float)pcm16[(size_t)b * 2u], r1 = (float)pcm16[(size_t)b * 2u + 1u];
                    left[i] += (l0 + (l1 - l0) * frac) * sgl;
                    right[i] += (r0 + (r1 - r0) * frac) * sgr;
                    v->frame += step;
                }
            }
        } else {
            if (has_fx) ensure_fx_coeffs(v, rate);
            for (unsigned i = 0; i < frames; i++) {
                if (v->frame >= total) {
                    if (v->loop) v->frame = fmod(v->frame, (double)total);
                    else { v->playing = 0; v->frame = 0.0; break; }
                }
                uint32_t a = (uint32_t)v->frame, b = a + 1 < total ? a + 1 : v->loop ? 0 : a;
                float fraction = (float)(v->frame - a);
                float l = sample(p, a, 0), r = sample(p, a, p->channels == 1 ? 0 : 1);
                l += (sample(p, b, 0) - l) * fraction;
                r += (sample(p, b, p->channels == 1 ? 0 : 1) - r) * fraction;
                if (has_fx) {
                    if (v->fx_eq.enabled) {
                        l = bq_process(&v->fx_eq.bq, l, 0);
                        r = (p->channels == 1) ? l : bq_process(&v->fx_eq.bq, r, 1);
                    }
                    if (v->fx_dist.enabled) {
                        float dl = bq_process(&v->fx_dist.pre_lp, l, 0);
                        dl = tanhf(dl * v->fx_dist.drive);
                        dl = (0.85f * dl + 1.25f * bq_process(&v->fx_dist.post_bp, dl, 0)) * v->fx_dist.post_gain;
                        l = dl;
                        if (p->channels == 1) {
                            r = dl;
                        } else {
                            float dr = bq_process(&v->fx_dist.pre_lp, r, 1);
                            dr = tanhf(dr * v->fx_dist.drive);
                            dr = (0.85f * dr + 1.25f * bq_process(&v->fx_dist.post_bp, dr, 1)) * v->fx_dist.post_gain;
                            r = dr;
                        }
                    }
                }
                left[i] += l * gl;
                right[i] += r * gr;
                v->frame += step;
            }
        }

        if (v->frame >= total) {
            if (v->loop) v->frame = fmod(v->frame, (double)total);
            else { v->playing = 0; v->frame = 0.0; }
        }

        if (v->seen_gen == atomic_load_explicit(&ds_atom[id].cmd_gen, memory_order_acquire)) {
            atomic_store_explicit(&ds_atom[id].pub_cursor, (uint32_t)v->frame * p->alignment, memory_order_relaxed);
            atomic_store_explicit(&ds_atom[id].pub_playing, v->playing, memory_order_relaxed);
        }

        if (!v->playing) {
            ds_active_remove_audio(id);
        } else {
            k++;
        }
    }

#ifdef FNV_GAME_SKYRIM
    xa2_audio_mix(left, right, frames, rate, mg);
#else
    (void)mg;
#endif
    for (unsigned i = 0; i < frames; i++) {
        left[i] = fmaxf(-1.0f, fminf(1.0f, left[i]));
        right[i] = fmaxf(-1.0f, fminf(1.0f, right[i]));
    }
}
