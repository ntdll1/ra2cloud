#ifndef RA2_HAL_VIDEO_H
#define RA2_HAL_VIDEO_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    RA2_PIXFMT_INDEX8   = 0, /* 8-bit paletted (256-entry BGRA palette) */
    RA2_PIXFMT_RGB565   = 1, /* 16-bit R5G6B5 little-endian (RA2 default) */
    RA2_PIXFMT_XRGB1555 = 2, /* 16-bit X1R5G5B5 little-endian */
    RA2_PIXFMT_BGRA8888 = 3  /* 32-bit B8G8R8A8 (matches MTLPixelFormatBGRA8Unorm) */
} ra2_pixel_format_t;

typedef struct {
    int32_t x;
    int32_t y;
    int32_t w;
    int32_t h;
} ra2_rect_t;

typedef struct {
    void              *pixels;
    uint32_t           pitch;
    uint32_t           width;
    uint32_t           height;
    ra2_pixel_format_t format;
} ra2_surface_lock_t;

typedef struct {
    const uint8_t *bgra_pixels; /* Always BGRA8888 (4 bytes/pixel) */
    uint32_t       pitch;       /* width * 4 */
    uint32_t       width;
    uint32_t       height;
    uint64_t       frame_seq;   /* Monotonically increasing frame counter */
    ra2_rect_t     dirty_rect;  /* Bounding box updated on this frame */
} ra2_frame_view_t;

typedef void (*ra2_video_present_cb)(const ra2_frame_view_t *frame, void *user_data);

/*
 * Viewport mapping between iPad logical points and the game framebuffer.
 * Aspect-fit letterboxing is applied automatically; zoom >= 1.0 magnifies
 * around center + (pan_x, pan_y) in normalized game-UV space, clamped so
 * edges never pull inside the aspect-fit rectangle.
 */
typedef struct {
    float screen_width;   /* iPad view width in logical points */
    float screen_height;  /* iPad view height in logical points */
    float zoom;           /* [1.0, 4.0] */
    float pan_x;          /* Normalized UV offset, clamped to +/- 0.5*(1 - 1/zoom) */
    float pan_y;          /* Normalized UV offset, clamped to +/- 0.5*(1 - 1/zoom) */
} ra2_viewport_t;

int  ra2_video_init(uint32_t width, uint32_t height, ra2_pixel_format_t fmt);
void ra2_video_shutdown(void);

/* Reconfigure surface resolution / pixel format (DirectDraw SetDisplayMode).
 * A previously acquired frame remains valid until ra2_video_release_frame(). */
int  ra2_video_set_mode(uint32_t width, uint32_t height, ra2_pixel_format_t fmt);
void ra2_video_get_size(uint32_t *out_w, uint32_t *out_h, ra2_pixel_format_t *out_fmt);

/* Update 256-entry palette for RA2_PIXFMT_INDEX8. Entries are 0xAARRGGBB (little-endian BGRA). */
void ra2_video_set_palette(uint32_t start_index, uint32_t count, const uint32_t *bgra_entries);
/* Win32 PALETTEENTRY layout: 4 bytes per entry [R, G, B, flags]. */
void ra2_video_set_palette_rgb(uint32_t start_index, uint32_t count, const uint8_t *rgba_entries);

/* Lock/unlock game backbuffer (DirectDraw Surface::Lock / Unlock). */
int  ra2_video_lock(ra2_surface_lock_t *out_lock);
void ra2_video_unlock(const ra2_rect_t *dirty_rect);

/* Convert dirty region to BGRA8888, atomically publish front buffer, and invoke present_cb. */
int  ra2_video_present(void);

/* Register optional push callback fired on every ra2_video_present(). */
void ra2_video_set_present_callback(ra2_video_present_cb cb, void *user_data);
/* Read back the currently registered present callback (NULL if none). */
void ra2_video_get_present_callback(ra2_video_present_cb *out_cb, void **out_user_data);

/* Pull API for Metal MTKView draw(in:): pair every acquire with release.
 * Frames presented while a frame is held are coalesced; the latest one is
 * published when the held frame is released. */
bool ra2_video_acquire_frame(ra2_frame_view_t *out_frame);
void ra2_video_release_frame(void);

/* Viewport & coordinate mapping (iPad logical points <-> game framebuffer pixels). */
void ra2_video_set_viewport(const ra2_viewport_t *vp);
void ra2_video_get_viewport(ra2_viewport_t *out_vp);
void ra2_video_adjust_zoom_pan(float zoom_multiplier, float delta_pan_x_norm, float delta_pan_y_norm);
void ra2_video_reset_viewport(void);

/*
 * Convert an iPad view point (screen_x, screen_y) to game framebuffer pixels.
 * Returns true if the point lies within the active aspect-fit game area;
 * always writes clamped coordinates in [0..width-1, 0..height-1].
 */
bool ra2_video_screen_to_game(float screen_x, float screen_y, int32_t *out_game_x, int32_t *out_game_y);

/*
 * Inverse of ra2_video_screen_to_game: view point (logical points) of the
 * centre of game pixel (game_x, game_y), honouring aspect-fit letterboxing and
 * zoom/pan. A host cursor drawn with its hotspot at this point sits on the
 * pixel the game reports through GetCursorPos. May fall outside the view when
 * zoom/pan moves that pixel off screen.
 */
void ra2_video_game_to_screen(int32_t game_x, int32_t game_y, float *out_screen_x, float *out_screen_y);

/* Normalized [0..1] aspect-fit rectangle inside the MTKView for Metal shader uniforms. */
void ra2_video_get_aspect_fit_norm(float *out_x, float *out_y, float *out_w, float *out_h);

/* Pure pixel conversion helper (also directly unit-testable). */
void ra2_video_convert_rect(
    const uint8_t     *src,
    uint32_t           src_pitch,
    ra2_pixel_format_t src_fmt,
    const uint32_t    *palette_bgra,
    uint8_t           *dst_bgra,
    uint32_t           dst_pitch,
    ra2_rect_t         rect);

#ifdef __cplusplus
}
#endif

#endif /* RA2_HAL_VIDEO_H */
