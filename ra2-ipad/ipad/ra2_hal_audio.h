#ifndef RA2_HAL_AUDIO_H
#define RA2_HAL_AUDIO_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RA2_AUDIO_MAX_BUFFERS     32
#define RA2_AUDIO_DEFAULT_RATE    44100u

/* DirectSound-compatible play & status flags */
#define RA2_AUDIO_PLAY_LOOPING    0x00000001u
#define RA2_AUDIO_STATUS_PLAYING  0x00000001u
#define RA2_AUDIO_STATUS_LOOPING  0x00000004u

/* DirectSound volume (hundredths of dB) and pan ranges */
#define RA2_AUDIO_VOL_MIN         (-10000)
#define RA2_AUDIO_VOL_MAX         0
#define RA2_AUDIO_PAN_LEFT        (-10000)
#define RA2_AUDIO_PAN_CENTER      0
#define RA2_AUDIO_PAN_RIGHT       10000

typedef int32_t ra2_audio_buf_t;

typedef struct {
    uint32_t sample_rate;     /* e.g. 22050 or 44100 Hz */
    uint16_t channels;        /* 1 (mono) or 2 (stereo) */
    uint16_t bits_per_sample; /* 8 (unsigned) or 16 (signed LE) */
    uint32_t buffer_bytes;    /* Total PCM ring-buffer size in bytes */
} ra2_audio_desc_t;

/* Exact IDirectSoundBuffer::Lock two-region ring-buffer layout */
typedef struct {
    void    *ptr1;
    uint32_t bytes1;
    void    *ptr2;
    uint32_t bytes2;
} ra2_audio_lock_t;

int  ra2_audio_init(uint32_t output_sample_rate);
void ra2_audio_shutdown(void);

uint32_t ra2_audio_get_output_rate(void);
void     ra2_audio_set_master_volume(int32_t vol_db_hundredths);

/* Secondary buffer lifecycle (returns handle >= 0 on success, -1 on error) */
ra2_audio_buf_t ra2_audio_create_buffer(const ra2_audio_desc_t *desc);
void            ra2_audio_destroy_buffer(ra2_audio_buf_t handle);

/* Ring-buffer write access */
int  ra2_audio_lock(ra2_audio_buf_t handle, uint32_t offset, uint32_t bytes, ra2_audio_lock_t *out_lock);
void ra2_audio_unlock(ra2_audio_buf_t handle, const ra2_audio_lock_t *lock);
int  ra2_audio_write(ra2_audio_buf_t handle, uint32_t offset, const void *data, uint32_t bytes);

/* Transport & parameters */
int      ra2_audio_play(ra2_audio_buf_t handle, uint32_t flags);
int      ra2_audio_stop(ra2_audio_buf_t handle);
int      ra2_audio_set_position(ra2_audio_buf_t handle, uint32_t byte_offset);
int      ra2_audio_get_position(ra2_audio_buf_t handle, uint32_t *out_play_cursor, uint32_t *out_write_cursor);
uint32_t ra2_audio_get_status(ra2_audio_buf_t handle);

int  ra2_audio_set_volume(ra2_audio_buf_t handle, int32_t vol_db_hundredths);
int  ra2_audio_set_pan(ra2_audio_buf_t handle, int32_t pan_db_hundredths);
int  ra2_audio_set_frequency(ra2_audio_buf_t handle, uint32_t sample_rate);

/*
 * Real-time software mixer callback invoked by CoreAudio AudioUnit / AVAudioSourceNode.
 * Renders frame_count interleaved stereo S16LE frames (frame_count * 2 int16_t samples).
 * Performs zero heap allocations.
 */
void ra2_audio_render_frames(int16_t *out_interleaved_stereo, uint32_t frame_count);

#ifdef __cplusplus
}
#endif

#endif /* RA2_HAL_AUDIO_H */
