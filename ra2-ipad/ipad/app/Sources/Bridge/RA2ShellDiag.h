#ifndef RA2_SHELL_DIAG_H
#define RA2_SHELL_DIAG_H

#include <stdint.h>

/* Host diagnostics for Documents/ra2_host.log and ra2_runtime.log
 * (implemented in RA2AOTShim.c, used by RA2HostLog.swift). */
typedef struct {
    uint64_t aot_presented;
    uint64_t aot_nonblack;
    uint64_t metal_draws;
    uint64_t metal_uploads;
    uint64_t metal_skips;
    uint64_t avail_mem;
    uint64_t resident;
    uint64_t phys_footprint;
    double   cpu_percent;
} ra2_shell_diag_t;

/* Frame-time statistics from the game's present calls (ms between presents). */
typedef struct {
    uint64_t frames;   /* intervals in this window */
    double   avg_ms;
    double   p50_ms;
    double   p99_ms;
    double   max_ms;
} ra2_shell_frame_stats_t;

void ra2_shell_diag_note_draw(int32_t presented, int32_t uploaded);
void ra2_shell_diag_snapshot(ra2_shell_diag_t *out);
int  ra2_shell_host_log_open(const char *path);
void ra2_shell_log_line(const char *line);

/* Installs the host present callback that records frame times. Call once
 * after ra2_hal_init(); ra2_aot_run() chains it. */
void ra2_shell_frame_timing_install(void);
/* Frame times since the previous window call; resets the window. */
void ra2_shell_frame_stats_window(ra2_shell_frame_stats_t *out);
/* Frame times since the last reset_total (e.g. one match). */
void ra2_shell_frame_stats_total(ra2_shell_frame_stats_t *out);
void ra2_shell_frame_stats_reset_total(void);

#endif /* RA2_SHELL_DIAG_H */
