#define _GNU_SOURCE
#include "ra2_aot.h"
#include "../ipad/ra2_hal.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
int main(void) {
    ra2_hal_config_t hc;
    ra2_hal_default_config(&hc);
    ra2_hal_init(&hc);
    system("rm -rf /tmp/ra2ut_baked && mkdir -p /tmp/ra2ut_baked && head -c 4096 /dev/zero > /tmp/ra2ut_baked/gamemd_baked.bin && head -c 4096 /dev/zero > /tmp/ra2ut_baked/htesport_baked.bin");
    ra2_aot_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.struct_size = sizeof(cfg);
    cfg.game_dir = "/tmp/ra2ut/game";
    cfg.baked_dir = "/tmp/ra2ut_baked";
    cfg.user_dir = "/tmp/ra2ut/user";
    int rc = ra2_aot_run(&cfg);
    printf("fatal run -> %d (process still alive)\n", rc);
    int rc2 = ra2_aot_run(&cfg);
    printf("second fatal run -> %d (teardown allowed re-entry)\n", rc2);
    return (rc == RA2_AOT_ERR_GUEST_FATAL && rc2 == RA2_AOT_ERR_GUEST_FATAL) ? 0 : 1;
}
