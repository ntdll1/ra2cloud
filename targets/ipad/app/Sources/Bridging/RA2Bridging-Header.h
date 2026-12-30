#ifndef RA2_BRIDGING_HEADER_H
#define RA2_BRIDGING_HEADER_H

#include <stdint.h>
#include "ra2_hal.h"
#include "ra2_bridge_client.h"
#include "ra2_aot.h"

/* Implemented in Sources/Bridge/RA2AOTShim.c. Calls the linked AOT library. */
int ra2_shell_aot_run(const ra2_aot_config_t *cfg);
void ra2_shell_aot_request_stop(int32_t exit_code);

#include "../Bridge/RA2ShellDiag.h"
#include "../Bridge/RA2CursorQuery.h"

#endif /* RA2_BRIDGING_HEADER_H */
