#ifndef RA2_LINUX_SDL2_H
#define RA2_LINUX_SDL2_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Linux / ARM64 QEMU Interactive SDL2 Frontend for RA2 C11 HAL
 *
 * Connects libra2_ipad_hal.a directly to an SDL2 window, audio device,
 * and keyboard/mouse event loop without modifying any HAL headers or ABI.
 *
 * Usage from an AOT runner (x86_64 or aarch64 under qemu-aarch64):
 *   1. ra2_hal_init(&hal_cfg);
 *   2. ra2_linux_sdl2_start(&sdl_cfg);
 *   3. Call ra2_linux_sdl2_poll() periodically from the main thread (or
 *      from the Win32 PeekMessageA / Present hook on single-threaded runs).
 *      Returns false once the user closes the window or WM_QUIT is posted.
 *   4. ra2_linux_sdl2_stop();
 */

typedef struct {
    const char *title;            /* NULL -> "RA2 iPad HAL (Linux/QEMU SDL2)" */
    uint32_t    window_width;     /* 0 -> match HAL video width (or 1024) */
    uint32_t    window_height;    /* 0 -> match HAL video height (or 768) */
    bool        enable_audio;     /* true -> open SDL2 stereo S16LE audio pull */
    bool        resizable;        /* true -> allow window resize with aspect-fit */
    const char *dump_first_ppm;   /* optional path to write first non-empty frame as PPM */
} ra2_linux_sdl2_config_t;

/* Populate sensible defaults (window matches HAL, audio enabled, resizable). */
void ra2_linux_sdl2_default_config(ra2_linux_sdl2_config_t *out_cfg);

/* Initialize SDL2 video/audio/input frontend. Returns 0 on success, <0 on error. */
int  ra2_linux_sdl2_start(const ra2_linux_sdl2_config_t *cfg);

/*
 * Pump SDL2 events -> ra2_hal_input, tick HAL, and present latest BGRA8888
 * frame from ra2_hal_video if frame_seq advanced.
 * Returns true while running, false if quit was requested.
 */
bool ra2_linux_sdl2_poll(void);

/* Shut down SDL2 audio/window/renderer cleanly. */
void ra2_linux_sdl2_stop(void);

/* True if the frontend is currently started. */
bool ra2_linux_sdl2_is_running(void);

/* Snapshot the current HAL frontbuffer to a binary P6 PPM file. Returns 0 on success. */
int  ra2_linux_sdl2_dump_ppm(const char *path);

/* Total frames presented to SDL2 since start. */
uint64_t ra2_linux_sdl2_presented_frames(void);

#ifdef __cplusplus
}
#endif

#endif /* RA2_LINUX_SDL2_H */
