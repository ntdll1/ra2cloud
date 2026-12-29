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
#include "ra2_aot.h"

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
