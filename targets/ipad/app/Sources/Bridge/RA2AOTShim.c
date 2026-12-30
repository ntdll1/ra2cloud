/*
 * Direct access to the AOT library entry points (runtime/ra2_aot.h).
 *
 * The shell links RA2AOT.xcframework, which contains the strong definitions
 * of ra2_aot_run() and ra2_aot_request_stop(). These wrappers call them
 * directly, so a missing library is a link error instead of a silent fallback.
 *
 * Also holds small host diagnostics used by RA2HostLog.swift.
 */
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <os/proc.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "ra2_aot.h"
#include "ra2_hal.h"
#include "ra2_hal_video.h"
#include "RA2ShellDiag.h"

/* Frame counters maintained by runtime/ra2_aot.c (plain globals). */
extern uint64_t ra2_host_frames_presented;
extern uint64_t ra2_host_frames_nonblack;

static _Atomic uint64_t g_metal_draws;
static _Atomic uint64_t g_metal_uploads;
static _Atomic uint64_t g_metal_skips;

int ra2_shell_aot_run(const ra2_aot_config_t *cfg) {
    return ra2_aot_run(cfg);
}

void ra2_shell_aot_request_stop(int32_t exit_code) {
    ra2_aot_request_stop(exit_code);
}

void ra2_shell_diag_note_draw(int32_t presented, int32_t uploaded) {
    if (presented) atomic_fetch_add_explicit(&g_metal_draws, 1, memory_order_relaxed);
    else atomic_fetch_add_explicit(&g_metal_skips, 1, memory_order_relaxed);
    if (uploaded) atomic_fetch_add_explicit(&g_metal_uploads, 1, memory_order_relaxed);
}

static double sample_cpu_percent(void) {
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) {
        return -1.0;
    }
    double total = 0.0;
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        thread_basic_info_data_t info;
        mach_msg_type_number_t info_count = THREAD_BASIC_INFO_COUNT;
        if (thread_info(threads[i], THREAD_BASIC_INFO,
                        (thread_info_t)&info, &info_count) == KERN_SUCCESS) {
            if (!(info.flags & TH_FLAGS_IDLE)) {
                total += (double)info.cpu_usage / (double)TH_USAGE_SCALE * 100.0;
            }
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    if (threads && count > 0) {
        vm_deallocate(mach_task_self(), (vm_address_t)threads,
                      (vm_size_t)count * sizeof(thread_act_t));
    }
    return total;
}

void ra2_shell_diag_snapshot(ra2_shell_diag_t *out) {
    if (!out) return;
    out->aot_presented = ra2_host_frames_presented;
    out->aot_nonblack = ra2_host_frames_nonblack;
    out->metal_draws = atomic_load_explicit(&g_metal_draws, memory_order_relaxed);
    out->metal_uploads = atomic_load_explicit(&g_metal_uploads, memory_order_relaxed);
    out->metal_skips = atomic_load_explicit(&g_metal_skips, memory_order_relaxed);
    out->avail_mem = (uint64_t)os_proc_available_memory();
    out->resident = 0;
    out->phys_footprint = 0;
    task_vm_info_data_t vm;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &n) == KERN_SUCCESS) {
        out->resident = vm.resident_size;
        out->phys_footprint = vm.phys_footprint;
    }
    out->cpu_percent = sample_cpu_percent();
}

static FILE *g_host_log;

int ra2_shell_host_log_open(const char *path) {
    if (!path) return -1;
    FILE *f = fopen(path, "a");
    if (!f) return -1;
    setvbuf(f, NULL, _IONBF, 0);
    g_host_log = f;
    return 0;
}

/* Host lines go to ra2_host.log; falls back to stderr (ra2_runtime.log). */
void ra2_shell_log_line(const char *line) {
    if (!line) return;
    FILE *f = g_host_log ? g_host_log : stderr;
    fputs(line, f);
    fflush(f);
}

/* ---- Frame timing (present-to-present interval) ---- */

#define RA2_FT_WINDOW_CAP 8192u
#define RA2_FT_HIST_BUCKETS 1001u /* 0..999 ms in 1 ms buckets, last = >=1000 ms */

static pthread_mutex_t g_ft_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_ft_last_ns;
static float    g_ft_window[RA2_FT_WINDOW_CAP];
static uint32_t g_ft_window_n;
static uint64_t g_ft_window_total;  /* intervals incl. ones beyond the cap */
static double   g_ft_window_sum;
static double   g_ft_window_max;
static uint32_t g_ft_hist[RA2_FT_HIST_BUCKETS];
static uint64_t g_ft_total_n;
static double   g_ft_total_sum;
static double   g_ft_total_max;

static void ft_present_cb(const ra2_frame_view_t *frame, void *user_data) {
    (void)frame; (void)user_data;
    uint64_t now = ra2_hal_time_ns();
    pthread_mutex_lock(&g_ft_lock);
    if (g_ft_last_ns != 0 && now > g_ft_last_ns) {
        double ms = (double)(now - g_ft_last_ns) / 1e6;
        if (g_ft_window_n < RA2_FT_WINDOW_CAP) g_ft_window[g_ft_window_n++] = (float)ms;
        g_ft_window_total++;
        g_ft_window_sum += ms;
        if (ms > g_ft_window_max) g_ft_window_max = ms;
        uint32_t b = ms >= 1000.0 ? RA2_FT_HIST_BUCKETS - 1u : (uint32_t)ms;
        g_ft_hist[b]++;
        g_ft_total_n++;
        g_ft_total_sum += ms;
        if (ms > g_ft_total_max) g_ft_total_max = ms;
    }
    g_ft_last_ns = now;
    pthread_mutex_unlock(&g_ft_lock);
}

void ra2_shell_frame_timing_install(void) {
    ra2_video_set_present_callback(ft_present_cb, NULL);
}

static int cmp_float(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

void ra2_shell_frame_stats_window(ra2_shell_frame_stats_t *out) {
    static float tmp[RA2_FT_WINDOW_CAP];
    if (!out) return;
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&g_ft_lock);
    uint32_t n = g_ft_window_n;
    memcpy(tmp, g_ft_window, n * sizeof(float));
    out->frames = g_ft_window_total;
    out->avg_ms = g_ft_window_total ? g_ft_window_sum / (double)g_ft_window_total : 0.0;
    out->max_ms = g_ft_window_max;
    g_ft_window_n = 0;
    g_ft_window_total = 0;
    g_ft_window_sum = 0.0;
    g_ft_window_max = 0.0;
    pthread_mutex_unlock(&g_ft_lock);
    if (n) {
        qsort(tmp, n, sizeof(float), cmp_float);
        out->p50_ms = tmp[n / 2u];
        out->p99_ms = tmp[(uint32_t)((double)n * 0.99)];
    }
}

void ra2_shell_frame_stats_total(ra2_shell_frame_stats_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&g_ft_lock);
    out->frames = g_ft_total_n;
    out->avg_ms = g_ft_total_n ? g_ft_total_sum / (double)g_ft_total_n : 0.0;
    out->max_ms = g_ft_total_max;
    if (g_ft_total_n) {
        uint64_t want50 = g_ft_total_n / 2u, want99 = (uint64_t)((double)g_ft_total_n * 0.99), acc = 0;
        int have50 = 0;
        for (uint32_t b = 0; b < RA2_FT_HIST_BUCKETS; b++) {
            acc += g_ft_hist[b];
            if (!have50 && acc > want50) { out->p50_ms = (double)b + 0.5; have50 = 1; }
            if (acc > want99) { out->p99_ms = (double)b + 0.5; break; }
        }
    }
    pthread_mutex_unlock(&g_ft_lock);
}

void ra2_shell_frame_stats_reset_total(void) {
    pthread_mutex_lock(&g_ft_lock);
    memset(g_ft_hist, 0, sizeof(g_ft_hist));
    g_ft_total_n = 0;
    g_ft_total_sum = 0.0;
    g_ft_total_max = 0.0;
    g_ft_last_ns = 0;
    g_ft_window_n = 0;
    g_ft_window_total = 0;
    g_ft_window_sum = 0.0;
    g_ft_window_max = 0.0;
    pthread_mutex_unlock(&g_ft_lock);
}
