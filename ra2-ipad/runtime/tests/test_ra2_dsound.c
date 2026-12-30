#define _GNU_SOURCE
#include "ra2_aot.h"
#include "cpu_state.h"
#include "mem.h"
#include "com_hle.h"
#include "win32_shim.h"
#include "../ipad/ra2_hal.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static int g_fail, g_ran;
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "check failed line %d: %s\n", __LINE__, #x); g_fail = 1; } } while (0)

static uint32_t com(CPU *c, uint32_t obj, uint32_t off, int n, ...) {
    uint32_t a[8];
    va_list ap; va_start(ap, n);
    for (int i = 0; i < n; i++) a[i] = va_arg(ap, uint32_t);
    va_end(ap);
    for (int i = n - 1; i >= 0; i--) push32(c, a[i]);
    push32(c, obj);
    push32(c, 0xDEADBEE0u);
    ra2_dispatch_call(c, mem_r32(c, mem_r32(c, obj) + off));
    return c->eax;
}

static uint32_t status(CPU *c, uint32_t buf, uint32_t out) {
    com(c, buf, 0x24, 1, out);
    return mem_r32(c, out);
}

static void fake_entry(CPU *c) {
    uint32_t ds = com_create_directsound(c);
    uint32_t desc = win32_guest_alloc(c, 64, 1), out = desc + 32, st = desc + 36;
    mem_w32(c, desc, 20); mem_w32(c, desc + 4, 0xe8); mem_w32(c, desc + 8, 4096);
    uint32_t prev = 0;
    for (int i = 0; i < 100; i++) {
        mem_w32(c, out, 0);
        CHECK(com(c, ds, 0x0c, 3, desc, out, 0u) == 0);
        uint32_t buf = mem_r32(c, out);
        if (!buf) break;
        com(c, buf, 0x30, 3, 0u, 0u, 1u);
        CHECK(status(c, buf, st) & 1u);
        if (prev) { /* a stale object must not touch the reused slot */
            com(c, prev, 0x08, 0);
            com(c, prev, 0x48, 0);
            CHECK(status(c, buf, st) & 1u);
        }
        com(c, buf, 0x04, 0);
        CHECK(com(c, buf, 0x08, 0) == 1);
        CHECK(status(c, buf, st) & 1u);
        CHECK(com(c, buf, 0x08, 0) == 0);
        CHECK(status(c, buf, st) == 0);
        prev = buf;
    }
    g_ran = 1;
    c->exit_code = 0;
}

const ra2_fn_entry_t ra2_fn_table[] = { { 0x007CD80Fu, fake_entry } };
const size_t ra2_fn_table_count = 1u;

int main(void) {
    ra2_hal_config_t hc;
    ra2_hal_default_config(&hc);
    ra2_hal_init(&hc);
    char dir[] = "/tmp/ra2ut_dsXXXXXX", cmd[256];
    if (!mkdtemp(dir)) return 1;
    snprintf(cmd, sizeof cmd, "head -c 4096 /dev/zero > %s/gamemd_baked.bin && head -c 4096 /dev/zero > %s/htesport_baked.bin", dir, dir);
    if (system(cmd) != 0) return 1;
    ra2_aot_config_t cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.struct_size = sizeof cfg;
    cfg.game_dir = cfg.user_dir = cfg.baked_dir = dir;
    int rc = ra2_aot_run(&cfg);
    ra2_hal_shutdown();
    snprintf(cmd, sizeof cmd, "rm -rf %s", dir);
    if (system(cmd) != 0) return 1;
    if (rc != 0 || !g_ran || g_fail) { fprintf(stderr, "DSOUND TEST FAILED rc=%d\n", rc); return 1; }
    printf("DSOUND TEST PASSED\n");
    return 0;
}
