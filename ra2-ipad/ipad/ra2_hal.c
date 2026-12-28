#define _POSIX_C_SOURCE 200809L
#include "ra2_hal.h"

#include <string.h>
#include <time.h>

static bool     g_hal_initialized = false;
static uint64_t g_hal_start_ns    = 0;

static uint64_t monotonic_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

void ra2_hal_default_config(ra2_hal_config_t *out_cfg) {
    if (!out_cfg) {
        return;
    }
    memset(out_cfg, 0, sizeof(*out_cfg));
    out_cfg->video_width            = 800;
    out_cfg->video_height           = 600;
    out_cfg->video_format           = RA2_PIXFMT_RGB565;
    out_cfg->audio_sample_rate      = RA2_AUDIO_DEFAULT_RATE;
    out_cfg->input_drag_deadzone_pt = 10.0f;
    out_cfg->input_long_press_ms    = 450;
    out_cfg->present_cb             = NULL;
    out_cfg->present_user_data      = NULL;
}

int ra2_hal_init(const ra2_hal_config_t *cfg) {
    ra2_hal_config_t local;
    if (cfg) {
        local = *cfg;
    } else {
        ra2_hal_default_config(&local);
    }

    if (g_hal_initialized) {
        ra2_hal_shutdown();
    }

    g_hal_start_ns = monotonic_now_ns();

    uint32_t vw = local.video_width  ? local.video_width  : 800u;
    uint32_t vh = local.video_height ? local.video_height : 600u;
    uint32_t sr = local.audio_sample_rate ? local.audio_sample_rate : RA2_AUDIO_DEFAULT_RATE;
    float    dz = local.input_drag_deadzone_pt > 0.0f ? local.input_drag_deadzone_pt : 10.0f;
    uint32_t lp = local.input_long_press_ms ? local.input_long_press_ms : 450u;

    if (ra2_video_init(vw, vh, local.video_format) != 0) {
        return -1;
    }
    if (local.present_cb) {
        ra2_video_set_present_callback(local.present_cb, local.present_user_data);
    }
    if (ra2_audio_init(sr) != 0) {
        ra2_video_shutdown();
        return -2;
    }
    if (ra2_input_init(dz, lp) != 0) {
        ra2_audio_shutdown();
        ra2_video_shutdown();
        return -3;
    }

    g_hal_initialized = true;
    return 0;
}

void ra2_hal_shutdown(void) {
    if (!g_hal_initialized) {
        return;
    }
    ra2_input_shutdown();
    ra2_audio_shutdown();
    ra2_video_shutdown();
    g_hal_initialized = false;
}

bool ra2_hal_is_initialized(void) {
    return g_hal_initialized;
}

void ra2_hal_tick(void) {
    if (!g_hal_initialized) {
        return;
    }
    ra2_input_tick(ra2_hal_time_ms());
}

uint64_t ra2_hal_time_ns(void) {
    uint64_t now = monotonic_now_ns();
    if (g_hal_start_ns == 0) {
        g_hal_start_ns = now;
    }
    return now - g_hal_start_ns;
}

uint64_t ra2_hal_time_us(void) {
    return ra2_hal_time_ns() / 1000ull;
}

uint32_t ra2_hal_time_ms(void) {
    return (uint32_t)(ra2_hal_time_ns() / 1000000ull);
}

uint64_t ra2_hal_perf_freq(void) {
    return 1000000000ull;
}

void ra2_hal_sleep_ms(uint32_t ms) {
    struct timespec ts;
    ts.tv_sec  = (time_t)(ms / 1000u);
    ts.tv_nsec = (long)((ms % 1000u) * 1000000u);
    nanosleep(&ts, NULL);
}
