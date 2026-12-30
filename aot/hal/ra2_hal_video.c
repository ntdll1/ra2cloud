#define _POSIX_C_SOURCE 200809L
#include "ra2_hal_video.h"

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define RA2_VIDEO_MAX_DIM 4096u
#define RA2_ZOOM_MIN      1.0f
#define RA2_ZOOM_MAX      4.0f

typedef struct {
    pthread_mutex_t      lock;
    bool                 mutex_ready;
    bool                 initialized;

    uint32_t             width;
    uint32_t             height;
    ra2_pixel_format_t   format;
    uint32_t             src_pitch;
    uint32_t             bgra_pitch;

    uint8_t             *src_buf;       /* Native game surface (INDEX8 / RGB565 / XRGB1555 / BGRA8888) */
    uint8_t             *bgra_buf[2];   /* Double-buffered BGRA8888 for tear-free Metal presentation */
    int                  front_idx;     /* Currently published buffer index (0 or 1) */
    uint64_t             frame_seq;     /* Sequence of the published, acquirable frame */
    uint64_t             submitted_seq; /* Sequence assigned to the latest present */
    ra2_frame_view_t     published;
    bool                 pending;       /* Back buffer holds a frame waiting for release */
    ra2_frame_view_t     pending_view;

    bool                 reader_held;
    bool                 reader_detached;
    ra2_frame_view_t     reader_view;
    bool                 callback_held;
    bool                 callback_detached;
    const uint8_t       *callback_ptr;

    bool                 surface_locked;
    bool                 has_dirty;
    bool                 full_sync_needed[2];
    ra2_rect_t           buffer_dirty[2]; /* Changes not yet converted into each buffer */
    ra2_rect_t           dirty_rect;

    uint32_t             palette[256];  /* 0xAARRGGBB -> bytes [B, G, R, A] on little-endian */

    ra2_video_present_cb present_cb;
    void                *present_user_data;

    ra2_viewport_t       viewport;
} ra2_video_state_t;

static ra2_video_state_t g_vid;

static uint32_t bpp_for_format(ra2_pixel_format_t fmt) {
    switch (fmt) {
        case RA2_PIXFMT_INDEX8:   return 1u;
        case RA2_PIXFMT_RGB565:   return 2u;
        case RA2_PIXFMT_XRGB1555: return 2u;
        case RA2_PIXFMT_BGRA8888: return 4u;
        default:                  return 0u;
    }
}

static ra2_rect_t clamp_rect(ra2_rect_t r, uint32_t w, uint32_t h) {
    int32_t x0 = r.x < 0 ? 0 : r.x;
    int32_t y0 = r.y < 0 ? 0 : r.y;
    int32_t x1 = r.x + r.w;
    int32_t y1 = r.y + r.h;
    if (x1 > (int32_t)w) x1 = (int32_t)w;
    if (y1 > (int32_t)h) y1 = (int32_t)h;
    if (x1 < x0) x1 = x0;
    if (y1 < y0) y1 = y0;
    ra2_rect_t out = { x0, y0, x1 - x0, y1 - y0 };
    return out;
}

static ra2_rect_t union_rect(ra2_rect_t a, ra2_rect_t b) {
    if (a.w <= 0 || a.h <= 0) return b;
    if (b.w <= 0 || b.h <= 0) return a;
    int32_t x0 = a.x < b.x ? a.x : b.x;
    int32_t y0 = a.y < b.y ? a.y : b.y;
    int32_t ax1 = a.x + a.w, ay1 = a.y + a.h;
    int32_t bx1 = b.x + b.w, by1 = b.y + b.h;
    int32_t x1 = ax1 > bx1 ? ax1 : bx1;
    int32_t y1 = ay1 > by1 ? ay1 : by1;
    ra2_rect_t out = { x0, y0, x1 - x0, y1 - y0 };
    return out;
}

static void clamp_viewport_locked(void) {
    if (g_vid.viewport.screen_width <= 0.0f)  g_vid.viewport.screen_width  = (float)g_vid.width;
    if (g_vid.viewport.screen_height <= 0.0f) g_vid.viewport.screen_height = (float)g_vid.height;
    if (g_vid.viewport.zoom < RA2_ZOOM_MIN)   g_vid.viewport.zoom = RA2_ZOOM_MIN;
    if (g_vid.viewport.zoom > RA2_ZOOM_MAX)   g_vid.viewport.zoom = RA2_ZOOM_MAX;

    float max_pan = 0.5f * (1.0f - (1.0f / g_vid.viewport.zoom));
    if (g_vid.viewport.pan_x < -max_pan) g_vid.viewport.pan_x = -max_pan;
    if (g_vid.viewport.pan_x >  max_pan) g_vid.viewport.pan_x =  max_pan;
    if (g_vid.viewport.pan_y < -max_pan) g_vid.viewport.pan_y = -max_pan;
    if (g_vid.viewport.pan_y >  max_pan) g_vid.viewport.pan_y =  max_pan;
}

static bool buffer_held_locked(const uint8_t *buf) {
    if (!buf) return false;
    return (g_vid.reader_held && g_vid.reader_view.bgra_pixels == buf) ||
           (g_vid.callback_held && g_vid.callback_ptr == buf);
}

/* Free a buffer now, or leave it alive until its last holder releases it. */
static void retire_buffer_locked(uint8_t *buf) {
    if (!buf) return;
    bool held = false;
    if (g_vid.reader_held && g_vid.reader_view.bgra_pixels == buf) {
        g_vid.reader_detached = true;
        held = true;
    }
    if (g_vid.callback_held && g_vid.callback_ptr == buf) {
        g_vid.callback_detached = true;
        held = true;
    }
    if (!held) free(buf);
}

static void publish_pending_locked(void) {
    if (g_vid.pending && !buffer_held_locked(g_vid.bgra_buf[g_vid.front_idx])) {
        g_vid.front_idx = 1 - g_vid.front_idx;
        g_vid.published = g_vid.pending_view;
        g_vid.frame_seq = g_vid.published.frame_seq;
        g_vid.pending = false;
    }
}

static int alloc_surfaces_locked(uint32_t width, uint32_t height, ra2_pixel_format_t fmt) {
    uint32_t bpp = bpp_for_format(fmt);
    if (bpp == 0 || width == 0 || height == 0 || width > RA2_VIDEO_MAX_DIM || height > RA2_VIDEO_MAX_DIM) {
        return -1;
    }

    uint32_t src_pitch  = width * bpp;
    uint32_t bgra_pitch = width * 4u;
    size_t   src_bytes  = (size_t)src_pitch * (size_t)height;
    size_t   bgra_bytes = (size_t)bgra_pitch * (size_t)height;

    uint8_t *new_src   = (uint8_t *)calloc(1, src_bytes);
    uint8_t *new_bgra0 = (uint8_t *)calloc(1, bgra_bytes);
    uint8_t *new_bgra1 = (uint8_t *)calloc(1, bgra_bytes);
    if (!new_src || !new_bgra0 || !new_bgra1) {
        free(new_src);
        free(new_bgra0);
        free(new_bgra1);
        return -2;
    }

    free(g_vid.src_buf);
    retire_buffer_locked(g_vid.bgra_buf[0]);
    retire_buffer_locked(g_vid.bgra_buf[1]);

    g_vid.width        = width;
    g_vid.height       = height;
    g_vid.format       = fmt;
    g_vid.src_pitch    = src_pitch;
    g_vid.bgra_pitch   = bgra_pitch;
    g_vid.src_buf      = new_src;
    g_vid.bgra_buf[0]  = new_bgra0;
    g_vid.bgra_buf[1]  = new_bgra1;
    g_vid.front_idx    = 0;
    g_vid.pending      = false;
    g_vid.surface_locked = false;
    g_vid.has_dirty    = true;
    g_vid.dirty_rect   = (ra2_rect_t){ 0, 0, (int32_t)width, (int32_t)height };
    g_vid.full_sync_needed[0] = true;
    g_vid.full_sync_needed[1] = true;
    g_vid.buffer_dirty[0] = (ra2_rect_t){ 0, 0, 0, 0 };
    g_vid.buffer_dirty[1] = (ra2_rect_t){ 0, 0, 0, 0 };
    g_vid.published = (ra2_frame_view_t){
        .bgra_pixels = new_bgra0,
        .pitch = bgra_pitch,
        .width = width,
        .height = height,
        .frame_seq = g_vid.frame_seq,
        .dirty_rect = g_vid.dirty_rect
    };
    return 0;
}

int ra2_video_init(uint32_t width, uint32_t height, ra2_pixel_format_t fmt) {
    if (!g_vid.mutex_ready) {
        if (pthread_mutex_init(&g_vid.lock, NULL) != 0) {
            return -1;
        }
        g_vid.mutex_ready = true;
    }

    pthread_mutex_lock(&g_vid.lock);
    if (alloc_surfaces_locked(width, height, fmt) != 0) {
        pthread_mutex_unlock(&g_vid.lock);
        return -1;
    }

    /* Default grayscale palette for INDEX8 */
    for (uint32_t i = 0; i < 256u; ++i) {
        g_vid.palette[i] = 0xFF000000u | (i << 16) | (i << 8) | i;
    }

    g_vid.frame_seq         = 0;
    g_vid.submitted_seq     = 0;
    g_vid.published.frame_seq = 0;
    g_vid.present_cb        = NULL;
    g_vid.present_user_data = NULL;
    g_vid.viewport.screen_width  = (float)width;
    g_vid.viewport.screen_height = (float)height;
    g_vid.viewport.zoom          = 1.0f;
    g_vid.viewport.pan_x         = 0.0f;
    g_vid.viewport.pan_y         = 0.0f;
    g_vid.initialized = true;
    pthread_mutex_unlock(&g_vid.lock);
    return 0;
}

void ra2_video_shutdown(void) {
    if (!g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    free(g_vid.src_buf);
    retire_buffer_locked(g_vid.bgra_buf[0]);
    retire_buffer_locked(g_vid.bgra_buf[1]);
    g_vid.src_buf           = NULL;
    g_vid.bgra_buf[0]       = NULL;
    g_vid.bgra_buf[1]       = NULL;
    g_vid.pending           = false;
    memset(&g_vid.published, 0, sizeof(g_vid.published));
    g_vid.present_cb        = NULL;
    g_vid.present_user_data = NULL;
    g_vid.initialized       = false;
    pthread_mutex_unlock(&g_vid.lock);
}

int ra2_video_set_mode(uint32_t width, uint32_t height, ra2_pixel_format_t fmt) {
    if (!g_vid.mutex_ready) {
        return ra2_video_init(width, height, fmt);
    }
    pthread_mutex_lock(&g_vid.lock);
    if (!g_vid.initialized) {
        pthread_mutex_unlock(&g_vid.lock);
        return ra2_video_init(width, height, fmt);
    }
    int rc = alloc_surfaces_locked(width, height, fmt);
    clamp_viewport_locked();
    pthread_mutex_unlock(&g_vid.lock);
    return rc;
}

void ra2_video_get_size(uint32_t *out_w, uint32_t *out_h, ra2_pixel_format_t *out_fmt) {
    if (!g_vid.mutex_ready) {
        if (out_w) *out_w = 0;
        if (out_h) *out_h = 0;
        if (out_fmt) *out_fmt = RA2_PIXFMT_RGB565;
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    if (out_w) *out_w = g_vid.width;
    if (out_h) *out_h = g_vid.height;
    if (out_fmt) *out_fmt = g_vid.format;
    pthread_mutex_unlock(&g_vid.lock);
}

void ra2_video_set_palette(uint32_t start_index, uint32_t count, const uint32_t *bgra_entries) {
    if (!bgra_entries || !g_vid.mutex_ready || start_index >= 256u) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    uint32_t end = start_index + count;
    if (end > 256u) end = 256u;
    for (uint32_t i = start_index; i < end; ++i) {
        g_vid.palette[i] = bgra_entries[i - start_index] | 0xFF000000u;
    }
    g_vid.has_dirty = true;
    g_vid.dirty_rect = (ra2_rect_t){ 0, 0, (int32_t)g_vid.width, (int32_t)g_vid.height };
    g_vid.full_sync_needed[0] = true;
    g_vid.full_sync_needed[1] = true;
    pthread_mutex_unlock(&g_vid.lock);
}

void ra2_video_set_palette_rgb(uint32_t start_index, uint32_t count, const uint8_t *rgba_entries) {
    if (!rgba_entries || !g_vid.mutex_ready || start_index >= 256u) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    uint32_t end = start_index + count;
    if (end > 256u) end = 256u;
    for (uint32_t i = start_index; i < end; ++i) {
        const uint8_t *e = rgba_entries + (i - start_index) * 4u;
        uint32_t r = e[0], g = e[1], b = e[2];
        g_vid.palette[i] = 0xFF000000u | (r << 16) | (g << 8) | b;
    }
    g_vid.has_dirty = true;
    g_vid.dirty_rect = (ra2_rect_t){ 0, 0, (int32_t)g_vid.width, (int32_t)g_vid.height };
    g_vid.full_sync_needed[0] = true;
    g_vid.full_sync_needed[1] = true;
    pthread_mutex_unlock(&g_vid.lock);
}

int ra2_video_lock(ra2_surface_lock_t *out_lock) {
    if (!out_lock || !g_vid.mutex_ready) {
        return -1;
    }
    pthread_mutex_lock(&g_vid.lock);
    if (!g_vid.initialized || !g_vid.src_buf || g_vid.surface_locked) {
        pthread_mutex_unlock(&g_vid.lock);
        return -1;
    }
    g_vid.surface_locked = true;
    out_lock->pixels = g_vid.src_buf;
    out_lock->pitch  = g_vid.src_pitch;
    out_lock->width  = g_vid.width;
    out_lock->height = g_vid.height;
    out_lock->format = g_vid.format;
    pthread_mutex_unlock(&g_vid.lock);
    return 0;
}

void ra2_video_unlock(const ra2_rect_t *dirty_rect) {
    if (!g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    if (!g_vid.initialized || !g_vid.surface_locked) {
        pthread_mutex_unlock(&g_vid.lock);
        return;
    }
    g_vid.surface_locked = false;
    ra2_rect_t r = dirty_rect
        ? clamp_rect(*dirty_rect, g_vid.width, g_vid.height)
        : (ra2_rect_t){ 0, 0, (int32_t)g_vid.width, (int32_t)g_vid.height };
    if (r.w > 0 && r.h > 0) {
        g_vid.dirty_rect = g_vid.has_dirty ? union_rect(g_vid.dirty_rect, r) : r;
        g_vid.has_dirty = true;
    }
    pthread_mutex_unlock(&g_vid.lock);
}

/*
 * Pixel conversion. SIMD paths (SSE2 on x86_64, NEON on aarch64) handle 8 pixels
 * per step for the 16-bit formats; the scalar loops below are the reference and
 * the tail/fallback. Define RA2_VIDEO_NO_SIMD to force the scalar path.
 * Output is byte-identical to the scalar path (tests/test_hal.c checks this).
 */
#if !defined(RA2_VIDEO_NO_SIMD) && (defined(__SSE2__) || defined(_M_X64))
#  include <emmintrin.h>
#  define RA2_VIDEO_SSE2 1
#elif !defined(RA2_VIDEO_NO_SIMD) && (defined(__ARM_NEON) || defined(__ARM_NEON__))
#  include <arm_neon.h>
#  define RA2_VIDEO_NEON 1
#endif

static inline void conv565_scalar(const uint16_t *s, uint8_t *d, int32_t n) {
    for (int32_t x = 0; x < n; ++x) {
        uint16_t px = s[x];
        uint8_t r5 = (uint8_t)((px >> 11) & 0x1Fu);
        uint8_t g6 = (uint8_t)((px >>  5) & 0x3Fu);
        uint8_t b5 = (uint8_t)( px        & 0x1Fu);
        d[0] = (uint8_t)((b5 << 3) | (b5 >> 2)); /* B */
        d[1] = (uint8_t)((g6 << 2) | (g6 >> 4)); /* G */
        d[2] = (uint8_t)((r5 << 3) | (r5 >> 2)); /* R */
        d[3] = 0xFFu;                            /* A */
        d += 4;
    }
}

static inline void conv1555_scalar(const uint16_t *s, uint8_t *d, int32_t n) {
    for (int32_t x = 0; x < n; ++x) {
        uint16_t px = s[x];
        uint8_t r5 = (uint8_t)((px >> 10) & 0x1Fu);
        uint8_t g5 = (uint8_t)((px >>  5) & 0x1Fu);
        uint8_t b5 = (uint8_t)( px        & 0x1Fu);
        d[0] = (uint8_t)((b5 << 3) | (b5 >> 2)); /* B */
        d[1] = (uint8_t)((g5 << 3) | (g5 >> 2)); /* G */
        d[2] = (uint8_t)((r5 << 3) | (r5 >> 2)); /* R */
        d[3] = 0xFFu;                            /* A */
        d += 4;
    }
}

/* g_bits = 6 for RGB565 (shift 11), 5 for XRGB1555 (shift 10). Returns pixels done. */
static inline int32_t conv16_simd(const uint16_t *s, uint8_t *d, int32_t n, int is565) {
    int32_t x = 0;
#if defined(RA2_VIDEO_SSE2)
    const __m128i m5 = _mm_set1_epi16(0x1F);
    const __m128i m6 = _mm_set1_epi16(0x3F);
    const __m128i a  = _mm_set1_epi16((short)0xFF00);
    for (; x + 8 <= n; x += 8) {
        __m128i px = _mm_loadu_si128((const __m128i *)(const void *)(s + x));
        __m128i b = _mm_and_si128(px, m5);
        __m128i g, r;
        if (is565) {
            g = _mm_and_si128(_mm_srli_epi16(px, 5), m6);
            g = _mm_or_si128(_mm_slli_epi16(g, 2), _mm_srli_epi16(g, 4));
            r = _mm_srli_epi16(px, 11);
        } else {
            g = _mm_and_si128(_mm_srli_epi16(px, 5), m5);
            g = _mm_or_si128(_mm_slli_epi16(g, 3), _mm_srli_epi16(g, 2));
            r = _mm_and_si128(_mm_srli_epi16(px, 10), m5);
        }
        b = _mm_or_si128(_mm_slli_epi16(b, 3), _mm_srli_epi16(b, 2));
        r = _mm_or_si128(_mm_slli_epi16(r, 3), _mm_srli_epi16(r, 2));
        __m128i bg = _mm_or_si128(b, _mm_slli_epi16(g, 8));
        __m128i ra = _mm_or_si128(r, a);
        _mm_storeu_si128((__m128i *)(void *)(d + (size_t)x * 4u),      _mm_unpacklo_epi16(bg, ra));
        _mm_storeu_si128((__m128i *)(void *)(d + (size_t)x * 4u + 16), _mm_unpackhi_epi16(bg, ra));
    }
#elif defined(RA2_VIDEO_NEON)
    const uint16x8_t m5 = vdupq_n_u16(0x1F);
    const uint16x8_t m6 = vdupq_n_u16(0x3F);
    const uint16x8_t a  = vdupq_n_u16(0xFF00);
    for (; x + 8 <= n; x += 8) {
        uint16x8_t px = vld1q_u16(s + x);
        uint16x8_t b = vandq_u16(px, m5);
        uint16x8_t g, r;
        if (is565) {
            g = vandq_u16(vshrq_n_u16(px, 5), m6);
            g = vorrq_u16(vshlq_n_u16(g, 2), vshrq_n_u16(g, 4));
            r = vshrq_n_u16(px, 11);
        } else {
            g = vandq_u16(vshrq_n_u16(px, 5), m5);
            g = vorrq_u16(vshlq_n_u16(g, 3), vshrq_n_u16(g, 2));
            r = vandq_u16(vshrq_n_u16(px, 10), m5);
        }
        b = vorrq_u16(vshlq_n_u16(b, 3), vshrq_n_u16(b, 2));
        r = vorrq_u16(vshlq_n_u16(r, 3), vshrq_n_u16(r, 2));
        uint16x8x2_t out;
        out.val[0] = vorrq_u16(b, vshlq_n_u16(g, 8)); /* B | G<<8 */
        out.val[1] = vorrq_u16(r, a);                 /* R | A<<8 */
        vst2q_u16((uint16_t *)(void *)(d + (size_t)x * 4u), out);
    }
#else
    (void)s; (void)d; (void)n; (void)is565;
#endif
    return x;
}

void ra2_video_convert_rect(
    const uint8_t     *src,
    uint32_t           src_pitch,
    ra2_pixel_format_t src_fmt,
    const uint32_t    *palette_bgra,
    uint8_t           *dst_bgra,
    uint32_t           dst_pitch,
    ra2_rect_t         rect) {

    if (!src || !dst_bgra || rect.w <= 0 || rect.h <= 0) {
        return;
    }

    for (int32_t row = 0; row < rect.h; ++row) {
        int32_t y = rect.y + row;
        uint8_t *dst_row = dst_bgra + (size_t)y * dst_pitch + (size_t)rect.x * 4u;

        if (src_fmt == RA2_PIXFMT_BGRA8888) {
            const uint8_t *src_row = src + (size_t)y * src_pitch + (size_t)rect.x * 4u;
            memcpy(dst_row, src_row, (size_t)rect.w * 4u);
        } else if (src_fmt == RA2_PIXFMT_RGB565 || src_fmt == RA2_PIXFMT_XRGB1555) {
            const uint16_t *src_row = (const uint16_t *)(const void *)(src + (size_t)y * src_pitch) + rect.x;
            int is565 = (src_fmt == RA2_PIXFMT_RGB565);
            int32_t done = conv16_simd(src_row, dst_row, rect.w, is565);
            if (is565) conv565_scalar(src_row + done, dst_row + (size_t)done * 4u, rect.w - done);
            else       conv1555_scalar(src_row + done, dst_row + (size_t)done * 4u, rect.w - done);
        } else if (src_fmt == RA2_PIXFMT_INDEX8 && palette_bgra) {
            const uint8_t *src_row = src + (size_t)y * src_pitch + (size_t)rect.x;
#if defined(__BYTE_ORDER__) && (__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)
            /* palette entry 0xAARRGGBB stored little-endian is exactly B,G,R,A */
            for (int32_t x = 0; x < rect.w; ++x) {
                uint32_t c = palette_bgra[src_row[x]];
                memcpy(dst_row + (size_t)x * 4u, &c, 4);
            }
#else
            for (int32_t x = 0; x < rect.w; ++x) {
                uint32_t c = palette_bgra[src_row[x]];
                uint8_t *d = dst_row + (size_t)x * 4u;
                d[0] = (uint8_t)( c        & 0xFFu); /* B */
                d[1] = (uint8_t)((c >>  8) & 0xFFu); /* G */
                d[2] = (uint8_t)((c >> 16) & 0xFFu); /* R */
                d[3] = (uint8_t)((c >> 24) & 0xFFu); /* A */
            }
#endif
        }
    }
}

int ra2_video_present(void) {
    if (!g_vid.mutex_ready) {
        return -1;
    }

    ra2_video_present_cb cb = NULL;
    void *cb_ud = NULL;
    ra2_frame_view_t view;

    pthread_mutex_lock(&g_vid.lock);
    if (!g_vid.initialized || !g_vid.src_buf || g_vid.surface_locked) {
        pthread_mutex_unlock(&g_vid.lock);
        return -1;
    }

    int back_idx = 1 - g_vid.front_idx;
    ra2_rect_t full = { 0, 0, (int32_t)g_vid.width, (int32_t)g_vid.height };
    ra2_rect_t conv_rect;

    /* Only a callback that is still running can hold the back buffer. */
    if (buffer_held_locked(g_vid.bgra_buf[back_idx])) {
        pthread_mutex_unlock(&g_vid.lock);
        return -1;
    }

    ra2_rect_t reported_dirty = g_vid.has_dirty ? g_vid.dirty_rect : (ra2_rect_t){ 0, 0, 0, 0 };
    if (g_vid.has_dirty) {
        for (int i = 0; i < 2; ++i) {
            g_vid.buffer_dirty[i] = union_rect(g_vid.buffer_dirty[i], g_vid.dirty_rect);
        }
    }
    if (g_vid.full_sync_needed[back_idx]) {
        conv_rect = full;
        g_vid.full_sync_needed[back_idx] = false;
    } else {
        conv_rect = g_vid.buffer_dirty[back_idx];
    }

    ra2_video_convert_rect(
        g_vid.src_buf,
        g_vid.src_pitch,
        g_vid.format,
        g_vid.palette,
        g_vid.bgra_buf[back_idx],
        g_vid.bgra_pitch,
        conv_rect);

    g_vid.buffer_dirty[back_idx] = (ra2_rect_t){ 0, 0, 0, 0 };
    g_vid.has_dirty = false;
    g_vid.dirty_rect = (ra2_rect_t){ 0, 0, 0, 0 };

    g_vid.submitted_seq++;
    view.bgra_pixels = g_vid.bgra_buf[back_idx];
    view.pitch       = g_vid.bgra_pitch;
    view.width       = g_vid.width;
    view.height      = g_vid.height;
    view.frame_seq   = g_vid.submitted_seq;
    view.dirty_rect  = reported_dirty;

    if (buffer_held_locked(g_vid.bgra_buf[g_vid.front_idx])) {
        /* Keep the held frame unchanged; publish the latest frame on release. */
        if (g_vid.pending) {
            view.dirty_rect = union_rect(g_vid.pending_view.dirty_rect, reported_dirty);
        }
        g_vid.pending = true;
        g_vid.pending_view = view;
    } else {
        g_vid.front_idx = back_idx;
        g_vid.published = view;
        g_vid.frame_seq = view.frame_seq;
        g_vid.pending = false;
    }

    cb    = g_vid.present_cb;
    cb_ud = g_vid.present_user_data;
    if (cb) {
        g_vid.callback_held = true;
        g_vid.callback_detached = false;
        g_vid.callback_ptr = view.bgra_pixels;
    }
    pthread_mutex_unlock(&g_vid.lock);

    if (cb) {
        cb(&view, cb_ud);
        pthread_mutex_lock(&g_vid.lock);
        const uint8_t *released = g_vid.callback_ptr;
        bool detached = g_vid.callback_detached;
        g_vid.callback_held = false;
        g_vid.callback_detached = false;
        g_vid.callback_ptr = NULL;
        if (detached && !buffer_held_locked(released)) {
            free((void *)released);
        }
        publish_pending_locked();
        pthread_mutex_unlock(&g_vid.lock);
    }
    return 0;
}

void ra2_video_get_present_callback(ra2_video_present_cb *out_cb, void **out_user_data) {
    ra2_video_present_cb cb = NULL;
    void *ud = NULL;
    if (g_vid.mutex_ready) {
        pthread_mutex_lock(&g_vid.lock);
        cb = g_vid.present_cb;
        ud = g_vid.present_user_data;
        pthread_mutex_unlock(&g_vid.lock);
    }
    if (out_cb) *out_cb = cb;
    if (out_user_data) *out_user_data = ud;
}

void ra2_video_set_present_callback(ra2_video_present_cb cb, void *user_data) {
    if (!g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    g_vid.present_cb        = cb;
    g_vid.present_user_data = user_data;
    pthread_mutex_unlock(&g_vid.lock);
}

bool ra2_video_acquire_frame(ra2_frame_view_t *out_frame) {
    if (!out_frame || !g_vid.mutex_ready) {
        return false;
    }
    pthread_mutex_lock(&g_vid.lock);
    if (g_vid.reader_held) {
        /* Preserve the existing hold; each acquire is expected to be paired with a release. */
        *out_frame = g_vid.reader_view;
        pthread_mutex_unlock(&g_vid.lock);
        return true;
    }
    if (!g_vid.initialized || !g_vid.published.bgra_pixels) {
        pthread_mutex_unlock(&g_vid.lock);
        return false;
    }
    g_vid.reader_held = true;
    g_vid.reader_detached = false;
    g_vid.reader_view = g_vid.published;
    *out_frame = g_vid.reader_view;
    pthread_mutex_unlock(&g_vid.lock);
    return true;
}

void ra2_video_release_frame(void) {
    if (!g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    if (g_vid.reader_held) {
        const uint8_t *released = g_vid.reader_view.bgra_pixels;
        bool detached = g_vid.reader_detached;
        g_vid.reader_held = false;
        g_vid.reader_detached = false;
        memset(&g_vid.reader_view, 0, sizeof(g_vid.reader_view));
        if (detached && !buffer_held_locked(released)) {
            free((void *)released);
        }
        publish_pending_locked();
    }
    pthread_mutex_unlock(&g_vid.lock);
}

void ra2_video_set_viewport(const ra2_viewport_t *vp) {
    if (!vp || !g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    g_vid.viewport = *vp;
    clamp_viewport_locked();
    pthread_mutex_unlock(&g_vid.lock);
}

void ra2_video_get_viewport(ra2_viewport_t *out_vp) {
    if (!out_vp || !g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    *out_vp = g_vid.viewport;
    pthread_mutex_unlock(&g_vid.lock);
}

void ra2_video_adjust_zoom_pan(float zoom_multiplier, float delta_pan_x_norm, float delta_pan_y_norm) {
    if (!g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    if (zoom_multiplier > 0.0f) {
        g_vid.viewport.zoom *= zoom_multiplier;
    }
    g_vid.viewport.pan_x += delta_pan_x_norm;
    g_vid.viewport.pan_y += delta_pan_y_norm;
    clamp_viewport_locked();
    pthread_mutex_unlock(&g_vid.lock);
}

void ra2_video_reset_viewport(void) {
    if (!g_vid.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    g_vid.viewport.zoom  = 1.0f;
    g_vid.viewport.pan_x = 0.0f;
    g_vid.viewport.pan_y = 0.0f;
    pthread_mutex_unlock(&g_vid.lock);
}

static void compute_aspect_fit_locked(float *fx, float *fy, float *fw, float *fh) {
    float sw = g_vid.viewport.screen_width  > 0.0f ? g_vid.viewport.screen_width  : (float)g_vid.width;
    float sh = g_vid.viewport.screen_height > 0.0f ? g_vid.viewport.screen_height : (float)g_vid.height;
    float gw = (float)(g_vid.width  ? g_vid.width  : 1u);
    float gh = (float)(g_vid.height ? g_vid.height : 1u);

    float sx = sw / gw;
    float sy = sh / gh;
    float scale = sx < sy ? sx : sy;
    *fw = gw * scale;
    *fh = gh * scale;
    *fx = (sw - *fw) * 0.5f;
    *fy = (sh - *fh) * 0.5f;
}

bool ra2_video_screen_to_game(float screen_x, float screen_y, int32_t *out_game_x, int32_t *out_game_y) {
    if (!g_vid.mutex_ready) {
        if (out_game_x) *out_game_x = 0;
        if (out_game_y) *out_game_y = 0;
        return false;
    }
    pthread_mutex_lock(&g_vid.lock);
    if (!g_vid.initialized || g_vid.width == 0 || g_vid.height == 0) {
        pthread_mutex_unlock(&g_vid.lock);
        if (out_game_x) *out_game_x = 0;
        if (out_game_y) *out_game_y = 0;
        return false;
    }

    float fx, fy, fw, fh;
    compute_aspect_fit_locked(&fx, &fy, &fw, &fh);

    float nx = (screen_x - fx) / fw;
    float ny = (screen_y - fy) / fh;
    bool inside = (nx >= 0.0f && nx <= 1.0f && ny >= 0.0f && ny <= 1.0f);

    float u = (nx - 0.5f) / g_vid.viewport.zoom + 0.5f + g_vid.viewport.pan_x;
    float v = (ny - 0.5f) / g_vid.viewport.zoom + 0.5f + g_vid.viewport.pan_y;

    int32_t gx = (int32_t)floorf(u * (float)g_vid.width);
    int32_t gy = (int32_t)floorf(v * (float)g_vid.height);

    if (gx < 0) gx = 0;
    if (gy < 0) gy = 0;
    if (gx >= (int32_t)g_vid.width)  gx = (int32_t)g_vid.width  - 1;
    if (gy >= (int32_t)g_vid.height) gy = (int32_t)g_vid.height - 1;

    pthread_mutex_unlock(&g_vid.lock);

    if (out_game_x) *out_game_x = gx;
    if (out_game_y) *out_game_y = gy;
    return inside;
}

void ra2_video_game_to_screen(int32_t game_x, int32_t game_y, float *out_screen_x, float *out_screen_y) {
    float sx = 0.0f, sy = 0.0f;
    if (g_vid.mutex_ready) {
        pthread_mutex_lock(&g_vid.lock);
        if (g_vid.initialized && g_vid.width > 0 && g_vid.height > 0) {
            float fx, fy, fw, fh;
            compute_aspect_fit_locked(&fx, &fy, &fw, &fh);
            float zoom = g_vid.viewport.zoom >= 1.0f ? g_vid.viewport.zoom : 1.0f;
            float u = ((float)game_x + 0.5f) / (float)g_vid.width;
            float v = ((float)game_y + 0.5f) / (float)g_vid.height;
            float nx = (u - 0.5f - g_vid.viewport.pan_x) * zoom + 0.5f;
            float ny = (v - 0.5f - g_vid.viewport.pan_y) * zoom + 0.5f;
            sx = fx + nx * fw;
            sy = fy + ny * fh;
        }
        pthread_mutex_unlock(&g_vid.lock);
    }
    if (out_screen_x) *out_screen_x = sx;
    if (out_screen_y) *out_screen_y = sy;
}

void ra2_video_get_aspect_fit_norm(float *out_x, float *out_y, float *out_w, float *out_h) {
    if (!g_vid.mutex_ready) {
        if (out_x) *out_x = 0.0f;
        if (out_y) *out_y = 0.0f;
        if (out_w) *out_w = 1.0f;
        if (out_h) *out_h = 1.0f;
        return;
    }
    pthread_mutex_lock(&g_vid.lock);
    float sw = g_vid.viewport.screen_width  > 0.0f ? g_vid.viewport.screen_width  : 1.0f;
    float sh = g_vid.viewport.screen_height > 0.0f ? g_vid.viewport.screen_height : 1.0f;
    float fx, fy, fw, fh;
    compute_aspect_fit_locked(&fx, &fy, &fw, &fh);
    pthread_mutex_unlock(&g_vid.lock);

    if (out_x) *out_x = fx / sw;
    if (out_y) *out_y = fy / sh;
    if (out_w) *out_w = fw / sw;
    if (out_h) *out_h = fh / sh;
}
