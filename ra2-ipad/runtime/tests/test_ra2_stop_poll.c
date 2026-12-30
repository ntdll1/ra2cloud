#define _GNU_SOURCE
#include "ra2_aot.h"
#include "ra2_aot_internal.h"
#include "cpu_state.h"
#include "mem.h"
#include "../ipad/ra2_hal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* A stop request must end a guest loop that never reaches a yield point. */
typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

static int g_mode;
static int g_spun_out;

static void leaf(CPU *c) { c->eip = pop32(c); }

static void fake_entry(CPU *c) {
    ra2_aot_request_stop_async(9);
    for (int i = 0; i < 100000; i++) {
        push32(c, 0x00500000u);
        if (g_mode == 0) ra2_call_iat(c, 0x007e1530u); /* timeGetTime */
        else ra2_dispatch_call(c, 0x00500010u);
    }
    g_spun_out = 1;
    c->exit_code = 1;
}

const ra2_fn_entry_t ra2_fn_table[] = { { 0x00500010u, leaf }, { 0x007CD80Fu, fake_entry } };
const size_t ra2_fn_table_count = 2u;

int main(void) {
    ra2_hal_config_t hc;
    ra2_hal_default_config(&hc);
    ra2_hal_init(&hc);
    if (system("rm -rf /tmp/ra2ut_sp && mkdir -p /tmp/ra2ut_sp/game /tmp/ra2ut_sp/user /tmp/ra2ut_sp/baked "
               "&& head -c 4096 /dev/zero > /tmp/ra2ut_sp/baked/gamemd_baked.bin "
               "&& head -c 4096 /dev/zero > /tmp/ra2ut_sp/baked/htesport_baked.bin") != 0) return 2;
    ra2_aot_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.struct_size = sizeof(cfg);
    cfg.game_dir = "/tmp/ra2ut_sp/game";
    cfg.user_dir = "/tmp/ra2ut_sp/user";
    cfg.baked_dir = "/tmp/ra2ut_sp/baked";
    int fail = 0;
    for (g_mode = 0; g_mode < 2; g_mode++) {
        int rc = ra2_aot_run(&cfg);
        printf("mode=%d rc=%d spun_out=%d\n", g_mode, rc, g_spun_out);
        if (rc != 9 || g_spun_out) fail = 1;
    }
    ra2_hal_shutdown();
    printf(fail ? "STOP POLL TEST FAILED\n" : "STOP POLL TEST PASSED\n");
    return fail;
}
