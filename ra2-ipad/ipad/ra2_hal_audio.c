#define _POSIX_C_SOURCE 200809L
#include "ra2_hal_audio.h"

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    bool     in_use;
    uint8_t *data;
    uint32_t size_bytes;
    uint32_t base_rate;
    uint32_t cur_rate;
    uint16_t channels;
    uint16_t bits_per_sample;
    uint32_t frame_bytes;
    uint32_t total_frames;

    bool     playing;
    bool     looping;
    double   pos_frames;

    int32_t  vol_db;
    int32_t  pan_db;
    float    gain_l;
    float    gain_r;
} ra2_audio_voice_t;

typedef struct {
    pthread_mutex_t   lock;
    bool              mutex_ready;
    bool              initialized;
    uint32_t          output_rate;
    float             master_gain;
    ra2_audio_voice_t voices[RA2_AUDIO_MAX_BUFFERS];
} ra2_audio_state_t;

static ra2_audio_state_t g_aud;

static float db_hundredths_to_gain(int32_t db_hundredths) {
    if (db_hundredths <= RA2_AUDIO_VOL_MIN) {
        return 0.0f;
    }
    if (db_hundredths >= RA2_AUDIO_VOL_MAX) {
        return 1.0f;
    }
    return (float)pow(10.0, (double)db_hundredths / 2000.0);
}

static void update_voice_gains(ra2_audio_voice_t *v) {
    float vol = db_hundredths_to_gain(v->vol_db);
    float pan_l = 1.0f;
    float pan_r = 1.0f;
    if (v->pan_db < 0) {
        pan_r = db_hundredths_to_gain(v->pan_db);
    } else if (v->pan_db > 0) {
        pan_l = db_hundredths_to_gain(-v->pan_db);
    }
    v->gain_l = vol * pan_l;
    v->gain_r = vol * pan_r;
}

static ra2_audio_voice_t *get_voice_locked(ra2_audio_buf_t handle) {
    if (!g_aud.initialized || handle < 0 || handle >= RA2_AUDIO_MAX_BUFFERS) {
        return NULL;
    }
    ra2_audio_voice_t *v = &g_aud.voices[handle];
    return v->in_use ? v : NULL;
}

int ra2_audio_init(uint32_t output_sample_rate) {
    if (!g_aud.mutex_ready) {
        if (pthread_mutex_init(&g_aud.lock, NULL) != 0) {
            return -1;
        }
        g_aud.mutex_ready = true;
    }
    pthread_mutex_lock(&g_aud.lock);
    for (int i = 0; i < RA2_AUDIO_MAX_BUFFERS; ++i) {
        free(g_aud.voices[i].data);
        memset(&g_aud.voices[i], 0, sizeof(g_aud.voices[i]));
    }
    g_aud.output_rate = output_sample_rate ? output_sample_rate : RA2_AUDIO_DEFAULT_RATE;
    g_aud.master_gain = 1.0f;
    g_aud.initialized = true;
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

void ra2_audio_shutdown(void) {
    if (!g_aud.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_aud.lock);
    for (int i = 0; i < RA2_AUDIO_MAX_BUFFERS; ++i) {
        free(g_aud.voices[i].data);
        memset(&g_aud.voices[i], 0, sizeof(g_aud.voices[i]));
    }
    g_aud.initialized = false;
    pthread_mutex_unlock(&g_aud.lock);
}

uint32_t ra2_audio_get_output_rate(void) {
    return g_aud.output_rate ? g_aud.output_rate : RA2_AUDIO_DEFAULT_RATE;
}

void ra2_audio_set_master_volume(int32_t vol_db_hundredths) {
    if (!g_aud.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_aud.lock);
    g_aud.master_gain = db_hundredths_to_gain(vol_db_hundredths);
    pthread_mutex_unlock(&g_aud.lock);
}

ra2_audio_buf_t ra2_audio_create_buffer(const ra2_audio_desc_t *desc) {
    if (!desc || !g_aud.mutex_ready) {
        return -1;
    }
    if (desc->sample_rate == 0 ||
        (desc->channels != 1u && desc->channels != 2u) ||
        (desc->bits_per_sample != 8u && desc->bits_per_sample != 16u)) {
        return -1;
    }
    uint32_t frame_bytes = (uint32_t)desc->channels * ((uint32_t)desc->bits_per_sample / 8u);
    if (desc->buffer_bytes < frame_bytes || (desc->buffer_bytes % frame_bytes) != 0u) {
        return -1;
    }

    uint8_t *pcm = (uint8_t *)calloc(1, desc->buffer_bytes);
    if (!pcm) {
        return -1;
    }
    if (desc->bits_per_sample == 8u) {
        memset(pcm, 128, desc->buffer_bytes);
    }

    pthread_mutex_lock(&g_aud.lock);
    if (!g_aud.initialized) {
        pthread_mutex_unlock(&g_aud.lock);
        free(pcm);
        return -1;
    }
    ra2_audio_buf_t slot = -1;
    for (int i = 0; i < RA2_AUDIO_MAX_BUFFERS; ++i) {
        if (!g_aud.voices[i].in_use) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        pthread_mutex_unlock(&g_aud.lock);
        free(pcm);
        return -1;
    }

    ra2_audio_voice_t *v = &g_aud.voices[slot];
    memset(v, 0, sizeof(*v));
    v->in_use          = true;
    v->data            = pcm;
    v->size_bytes      = desc->buffer_bytes;
    v->base_rate       = desc->sample_rate;
    v->cur_rate        = desc->sample_rate;
    v->channels        = desc->channels;
    v->bits_per_sample = desc->bits_per_sample;
    v->frame_bytes     = frame_bytes;
    v->total_frames    = desc->buffer_bytes / frame_bytes;
    v->vol_db          = RA2_AUDIO_VOL_MAX;
    v->pan_db          = RA2_AUDIO_PAN_CENTER;
    update_voice_gains(v);

    pthread_mutex_unlock(&g_aud.lock);
    return slot;
}

void ra2_audio_destroy_buffer(ra2_audio_buf_t handle) {
    if (!g_aud.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (v) {
        free(v->data);
        memset(v, 0, sizeof(*v));
    }
    pthread_mutex_unlock(&g_aud.lock);
}

int ra2_audio_lock(ra2_audio_buf_t handle, uint32_t offset, uint32_t bytes, ra2_audio_lock_t *out_lock) {
    if (!out_lock || !g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v || bytes == 0 || bytes > v->size_bytes) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    uint32_t off = offset % v->size_bytes;
    uint32_t first = v->size_bytes - off;
    if (first > bytes) {
        first = bytes;
    }
    uint32_t second = bytes - first;

    out_lock->ptr1   = v->data + off;
    out_lock->bytes1 = first;
    out_lock->ptr2   = second > 0 ? v->data : NULL;
    out_lock->bytes2 = second;
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

void ra2_audio_unlock(ra2_audio_buf_t handle, const ra2_audio_lock_t *lock) {
    (void)handle;
    (void)lock;
}

int ra2_audio_write(ra2_audio_buf_t handle, uint32_t offset, const void *data, uint32_t bytes) {
    if (!data || !g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v || bytes == 0 || bytes > v->size_bytes) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    uint32_t off = offset % v->size_bytes;
    uint32_t first = v->size_bytes - off;
    if (first > bytes) {
        first = bytes;
    }
    uint32_t second = bytes - first;
    const uint8_t *src = (const uint8_t *)data;
    memcpy(v->data + off, src, first);
    if (second > 0) {
        memcpy(v->data, src + first, second);
    }
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

int ra2_audio_play(ra2_audio_buf_t handle, uint32_t flags) {
    if (!g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    v->playing = true;
    v->looping = (flags & RA2_AUDIO_PLAY_LOOPING) != 0u;
    if (v->pos_frames >= (double)v->total_frames) {
        v->pos_frames = 0.0;
    }
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

int ra2_audio_stop(ra2_audio_buf_t handle) {
    if (!g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    v->playing = false;
    v->looping = false;
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

int ra2_audio_set_position(ra2_audio_buf_t handle, uint32_t byte_offset) {
    if (!g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    uint32_t off = byte_offset % v->size_bytes;
    v->pos_frames = (double)(off / v->frame_bytes);
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

int ra2_audio_get_position(ra2_audio_buf_t handle, uint32_t *out_play_cursor, uint32_t *out_write_cursor) {
    if (!g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    uint32_t frame_idx = (uint32_t)v->pos_frames;
    if (frame_idx >= v->total_frames) {
        frame_idx %= v->total_frames;
    }
    uint32_t play_bytes = frame_idx * v->frame_bytes;
    /* DirectSound write cursor leads play cursor by ~15ms of safe headroom */
    uint32_t lead_frames = (v->cur_rate * 15u) / 1000u;
    if (lead_frames >= v->total_frames) {
        lead_frames = v->total_frames / 4u;
    }
    uint32_t write_bytes = ((frame_idx + lead_frames) % v->total_frames) * v->frame_bytes;
    pthread_mutex_unlock(&g_aud.lock);

    if (out_play_cursor)  *out_play_cursor  = play_bytes;
    if (out_write_cursor) *out_write_cursor = write_bytes;
    return 0;
}

uint32_t ra2_audio_get_status(ra2_audio_buf_t handle) {
    if (!g_aud.mutex_ready) {
        return 0u;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    uint32_t status = 0u;
    if (v && v->playing) {
        status |= RA2_AUDIO_STATUS_PLAYING;
        if (v->looping) {
            status |= RA2_AUDIO_STATUS_LOOPING;
        }
    }
    pthread_mutex_unlock(&g_aud.lock);
    return status;
}

int ra2_audio_set_volume(ra2_audio_buf_t handle, int32_t vol_db_hundredths) {
    if (!g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    if (vol_db_hundredths < RA2_AUDIO_VOL_MIN) vol_db_hundredths = RA2_AUDIO_VOL_MIN;
    if (vol_db_hundredths > RA2_AUDIO_VOL_MAX) vol_db_hundredths = RA2_AUDIO_VOL_MAX;
    v->vol_db = vol_db_hundredths;
    update_voice_gains(v);
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

int ra2_audio_set_pan(ra2_audio_buf_t handle, int32_t pan_db_hundredths) {
    if (!g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    if (pan_db_hundredths < RA2_AUDIO_PAN_LEFT)  pan_db_hundredths = RA2_AUDIO_PAN_LEFT;
    if (pan_db_hundredths > RA2_AUDIO_PAN_RIGHT) pan_db_hundredths = RA2_AUDIO_PAN_RIGHT;
    v->pan_db = pan_db_hundredths;
    update_voice_gains(v);
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

int ra2_audio_set_frequency(ra2_audio_buf_t handle, uint32_t sample_rate) {
    if (!g_aud.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_aud.lock);
    ra2_audio_voice_t *v = get_voice_locked(handle);
    if (!v) {
        pthread_mutex_unlock(&g_aud.lock);
        return -1;
    }
    v->cur_rate = sample_rate ? sample_rate : v->base_rate;
    pthread_mutex_unlock(&g_aud.lock);
    return 0;
}

static inline void read_sample_frame(const ra2_audio_voice_t *v, uint32_t idx, float *out_l, float *out_r) {
    if (v->bits_per_sample == 16u) {
        const int16_t *s = (const int16_t *)(const void *)v->data;
        if (v->channels == 2u) {
            *out_l = (float)s[idx * 2u];
            *out_r = (float)s[idx * 2u + 1u];
        } else {
            float m = (float)s[idx];
            *out_l = m;
            *out_r = m;
        }
    } else {
        const uint8_t *s = v->data;
        if (v->channels == 2u) {
            *out_l = (float)(((int32_t)s[idx * 2u]      - 128) << 8);
            *out_r = (float)(((int32_t)s[idx * 2u + 1u] - 128) << 8);
        } else {
            float m = (float)(((int32_t)s[idx] - 128) << 8);
            *out_l = m;
            *out_r = m;
        }
    }
}

void ra2_audio_render_frames(int16_t *out_interleaved_stereo, uint32_t frame_count) {
    if (!out_interleaved_stereo || frame_count == 0u) {
        return;
    }
    if (!g_aud.mutex_ready) {
        memset(out_interleaved_stereo, 0, (size_t)frame_count * 2u * sizeof(int16_t));
        return;
    }

    pthread_mutex_lock(&g_aud.lock);
    if (!g_aud.initialized) {
        pthread_mutex_unlock(&g_aud.lock);
        memset(out_interleaved_stereo, 0, (size_t)frame_count * 2u * sizeof(int16_t));
        return;
    }

    const double out_rate = (double)g_aud.output_rate;
    const float  master   = g_aud.master_gain;

    for (uint32_t f = 0; f < frame_count; ++f) {
        float acc_l = 0.0f;
        float acc_r = 0.0f;

        for (int i = 0; i < RA2_AUDIO_MAX_BUFFERS; ++i) {
            ra2_audio_voice_t *v = &g_aud.voices[i];
            if (!v->in_use || !v->playing || v->total_frames == 0u) {
                continue;
            }

            if (v->pos_frames >= (double)v->total_frames) {
                if (v->looping) {
                    v->pos_frames = fmod(v->pos_frames, (double)v->total_frames);
                } else {
                    v->playing = false;
                    continue;
                }
            }

            uint32_t idx0 = (uint32_t)v->pos_frames;
            float    frac = (float)(v->pos_frames - (double)idx0);
            uint32_t idx1 = idx0 + 1u;
            if (idx1 >= v->total_frames) {
                idx1 = v->looping ? 0u : (v->total_frames - 1u);
            }

            float l0, r0, l1, r1;
            read_sample_frame(v, idx0, &l0, &r0);
            read_sample_frame(v, idx1, &l1, &r1);

            float sl = l0 + (l1 - l0) * frac;
            float sr = r0 + (r1 - r0) * frac;

            acc_l += sl * v->gain_l;
            acc_r += sr * v->gain_r;

            v->pos_frames += (double)v->cur_rate / out_rate;
            if (v->pos_frames >= (double)v->total_frames) {
                if (v->looping) {
                    v->pos_frames = fmod(v->pos_frames, (double)v->total_frames);
                } else {
                    v->pos_frames = (double)v->total_frames;
                    v->playing    = false;
                }
            }
        }

        acc_l *= master;
        acc_r *= master;

        if (acc_l >  32767.0f) acc_l =  32767.0f;
        if (acc_l < -32768.0f) acc_l = -32768.0f;
        if (acc_r >  32767.0f) acc_r =  32767.0f;
        if (acc_r < -32768.0f) acc_r = -32768.0f;

        out_interleaved_stereo[f * 2u]      = (int16_t)lrintf(acc_l);
        out_interleaved_stereo[f * 2u + 1u] = (int16_t)lrintf(acc_r);
    }

    pthread_mutex_unlock(&g_aud.lock);
}
