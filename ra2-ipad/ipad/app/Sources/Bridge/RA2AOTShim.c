/*
 * Direct access to the AOT library entry points (runtime/ra2_aot.h).
 *
 * The shell links RA2AOT.xcframework, which contains the strong definitions
 * of ra2_aot_run() and ra2_aot_request_stop(). These wrappers call them
 * directly, so a missing library is a link error instead of a silent fallback.
 */
#include <stdint.h>
#include "ra2_aot.h"

int ra2_shell_aot_run(const ra2_aot_config_t *cfg) {
    return ra2_aot_run(cfg);
}

void ra2_shell_aot_request_stop(int32_t exit_code) {
    ra2_aot_request_stop(exit_code);
}
