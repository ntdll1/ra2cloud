#define _GNU_SOURCE
#include "ra2_aot.h"
#include "ra2_aot_internal.h"
#include "cpu_state.h"
#include "com_hle.h"
#include "win32_shim.h"
#include "guest_threads.h"
#include "../ipad/ra2_hal.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

static int g_run_idx = 0;
static uint32_t g_first_alloc_va = 0;
static int g_alloc_reset_ok = 0;
static int g_queue_clean_ok = 0;
static atomic_int g_in_entry = 0;
static atomic_int g_concurrent_rc = 0;
static ra2_aot_config_t g_cfg;

static void *concurrent_caller(void *arg) {
    (void)arg;
    while (!atomic_load_explicit(&g_in_entry, memory_order_acquire)) {
        usleep(1000);
    }
    int rc = ra2_aot_run(&g_cfg);
    atomic_store_explicit(&g_concurrent_rc, rc, memory_order_release);
    ra2_aot_request_stop(7);
    return NULL;
}

static void fake_entry(CPU *c) {
    g_run_idx++;
    uint32_t va = win32_guest_alloc(c, 4096, 1);
    if (g_run_idx == 1) {
        g_first_alloc_va = va;
        atomic_store_explicit(&g_in_entry, 1, memory_order_release);
        /* Wait until concurrent_caller tries to re-enter and requests stop. */
        while (!ra2_aot_stop_requested()) {
            ra2_thread_sleep(2);
        }
        ra2_aot_check_stop();
    } else {
        if (va == g_first_alloc_va && va != 0) g_alloc_reset_ok = 1;
        if (ra2_input_queue_count() == 0) g_queue_clean_ok = 1;
        c->exit_code = (uint32_t)(g_run_idx == 2 ? 0 : 3);
    }
}

const ra2_fn_entry_t ra2_fn_table[] = {
    { 0x007CD80Fu, fake_entry },
};
const size_t ra2_fn_table_count = 1u;

int main(void) {
    ra2_hal_config_t hc;
    ra2_hal_default_config(&hc);
    ra2_hal_init(&hc);

    system("rm -rf /tmp/ra2ut_mr && mkdir -p /tmp/ra2ut_mr/game /tmp/ra2ut_mr/user /tmp/ra2ut_mr/baked "
           "&& head -c 4096 /dev/zero > /tmp/ra2ut_mr/baked/gamemd_baked.bin "
           "&& head -c 4096 /dev/zero > /tmp/ra2ut_mr/baked/htesport_baked.bin");

    memset(&g_cfg, 0, sizeof(g_cfg));
    g_cfg.struct_size = sizeof(g_cfg);
    g_cfg.game_dir = "/tmp/ra2ut_mr/game";
    g_cfg.user_dir = "/tmp/ra2ut_mr/user";
    g_cfg.baked_dir = "/tmp/ra2ut_mr/baked";

    pthread_t th;
    pthread_create(&th, NULL, concurrent_caller, NULL);
    int rc1 = ra2_aot_run(&g_cfg);
    pthread_join(th, NULL);
    int conc_rc = atomic_load_explicit(&g_concurrent_rc, memory_order_acquire);

    int rc2 = ra2_aot_run(&g_cfg);
    int rc3 = ra2_aot_run(&g_cfg);

    printf("run1=%d concurrent=%d run2=%d run3=%d alloc_reset=%d queue_clean=%d\n",
           rc1, conc_rc, rc2, rc3, g_alloc_reset_ok, g_queue_clean_ok);

    ra2_hal_shutdown();
    if (rc1 != 7 || conc_rc != RA2_AOT_ERR_ALREADY_RUN || rc2 != 0 || rc3 != 3 ||
        !g_alloc_reset_ok || !g_queue_clean_ok) {
        fprintf(stderr, "MULTIRUN TEST FAILED\n");
        return 1;
    }
    printf("MULTIRUN TEST PASSED\n");
    return 0;
}
