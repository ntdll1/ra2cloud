/*
 * Weak-linked access to the AOT library entry points (runtime/ra2_aot.h).
 *
 * The shell must keep running its standby test pattern when the AOT
 * XCFramework is not linked. The entry points are therefore referenced only
 * through weak symbols: when the library is absent they resolve to NULL and
 * the app still links. When the XCFramework is linked, the strong definitions
 * satisfy these references.
 */
#include <stdint.h>
#include <stddef.h>
#include "ra2_aot.h"

extern int  ra2_aot_run(const ra2_aot_config_t *cfg) __attribute__((weak));
extern void ra2_aot_request_stop(int32_t exit_code) __attribute__((weak));

int ra2_shell_aot_available(void) {
    return ra2_aot_run != NULL;
}

int ra2_shell_aot_run(const ra2_aot_config_t *cfg) {
    if (ra2_aot_run == NULL) {
        return RA2_AOT_ERR_BAD_CONFIG;
    }
    return ra2_aot_run(cfg);
}

/* Returns 1 if the library stop function was called, 0 if it is not linked. */
int ra2_shell_aot_request_stop(int32_t exit_code) {
    if (ra2_aot_request_stop == NULL) {
        return 0;
    }
    ra2_aot_request_stop(exit_code);
    return 1;
}
