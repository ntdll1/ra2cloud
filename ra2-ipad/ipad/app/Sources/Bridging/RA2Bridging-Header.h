#ifndef RA2_BRIDGING_HEADER_H
#define RA2_BRIDGING_HEADER_H

#include <stdint.h>
#include "ra2_hal.h"
#include "ra2_bridge_client.h"
#include "ra2_aot.h"

/* Implemented in Sources/Bridge/RA2AOTShim.c. Calls the linked AOT library. */
int ra2_shell_aot_run(const ra2_aot_config_t *cfg);
void ra2_shell_aot_request_stop(int32_t exit_code);

/* Host diagnostics: Documents/ra2_host.log and ra2_runtime.log (RA2HostLog.swift). */
typedef struct {
    uint64_t aot_presented;
    uint64_t aot_nonblack;
    uint64_t metal_draws;
    uint64_t metal_uploads;
    uint64_t metal_skips;
    uint64_t avail_mem;
    uint64_t resident;
    uint64_t phys_footprint;
} ra2_shell_diag_t;

void ra2_shell_diag_note_draw(int32_t presented, int32_t uploaded);
void ra2_shell_diag_snapshot(ra2_shell_diag_t *out);
int ra2_shell_host_log_open(const char *path);
void ra2_shell_log_line(const char *line);

#endif /* RA2_BRIDGING_HEADER_H */
