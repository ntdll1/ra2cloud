#ifndef RA2_HAL_H
#define RA2_HAL_H

#include <stdbool.h>
#include <stdint.h>

#include "ra2_hal_video.h"
#include "ra2_hal_audio.h"
#include "ra2_hal_input.h"

#ifdef __cplusplus
extern "C" {
#endif

/*
 * RA2 iPadOS Platform Abstraction Layer (C11 HAL)
 *
 * Thread-safety contract:
 *  - Video: Game/AOT thread calls lock/unlock/present/set_mode/set_palette.
 *    Metal render thread calls acquire_frame/release_frame or receives present_cb.
 *    UI thread calls set_viewport/adjust_zoom_pan/screen_to_game.
 *    All video APIs are internally synchronized with a mutex + double-buffered
 *    BGRA8888 presentation buffers so Metal never observes a tearing frame.
 *  - Audio: Game/AOT thread creates/locks/writes/plays/stops/configures buffers.
 *    CoreAudio real-time thread calls ra2_audio_render_frames() with zero heap
 *    allocations inside the render path.
 *  - Input: UIKit / GameController main thread pushes touch, key, and mouse
 *    events. Game/AOT thread polls ra2_input_peek_message(),
 *    ra2_input_get_async_key_state(), and ra2_input_get_cursor_pos().
 *  - Lifecycle: Call ra2_hal_init() once before spawning the AOT thread, and
 *    ra2_hal_shutdown() after the AOT thread and audio/video callbacks stop.
 */

typedef struct {
    uint32_t           video_width;
    uint32_t           video_height;
    ra2_pixel_format_t video_format;
    uint32_t           audio_sample_rate;       /* 0 -> RA2_AUDIO_DEFAULT_RATE (44100) */
    float              input_drag_deadzone_pt;  /* <=0 -> 10.0 pt */
    uint32_t           input_long_press_ms;     /* 0 -> 450 ms */
    ra2_video_present_cb present_cb;
    void              *present_user_data;
} ra2_hal_config_t;

/* Populate config with sensible RA2 defaults (800x600 RGB565, 44.1 kHz audio). */
void ra2_hal_default_config(ra2_hal_config_t *out_cfg);

/* Initialize all HAL subsystems (video, audio, input, monotonic clock). Returns 0 on success. */
int ra2_hal_init(const ra2_hal_config_t *cfg);

/* Shut down all HAL subsystems and free resources. */
void ra2_hal_shutdown(void);

/* Returns true if HAL is currently initialized. */
bool ra2_hal_is_initialized(void);

/* Periodic tick (call from display link / main loop or game loop) to advance gesture timers. */
void ra2_hal_tick(void);

/* Monotonic clock helpers (backing QueryPerformanceCounter / GetTickCount / timeGetTime). */
uint64_t ra2_hal_time_ns(void);
uint64_t ra2_hal_time_us(void);
uint32_t ra2_hal_time_ms(void);
uint64_t ra2_hal_perf_freq(void);
void     ra2_hal_sleep_ms(uint32_t ms);

#ifdef __cplusplus
}
#endif

#endif /* RA2_HAL_H */
