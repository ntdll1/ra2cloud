#ifndef RA2_BRIDGING_HEADER_H
#define RA2_BRIDGING_HEADER_H

#include "ra2_hal.h"
#include "ra2_bridge_client.h"
#include "ra2_aot.h"

/* Implemented in Sources/Bridge/RA2AOTShim.c (weak-linked AOT entry points). */
int ra2_shell_aot_available(void);
int ra2_shell_aot_run(const ra2_aot_config_t *cfg);
int ra2_shell_aot_request_stop(int32_t exit_code);

#endif /* RA2_BRIDGING_HEADER_H */
