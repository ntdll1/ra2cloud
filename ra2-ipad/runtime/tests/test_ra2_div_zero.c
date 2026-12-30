/* Guest integer divide by zero must be logged and end ra2_aot_run() with
 * RA2_AOT_ERR_GUEST_FATAL instead of leaving the guest spinning. No game files. */
#define _GNU_SOURCE
#include "ra2_aot.h"
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "guest_threads.h"
#include "../ipad/ra2_hal.h"
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

enum { DIV8, DIV16, DIV32, IDIV8, IDIV16, IDIV32, CORO, OLD_CALL, OLD_IAT, OLD_RET, CLEAN };
static const char *const names[] = { "div8", "div16", "div32", "idiv8", "idiv16", "idiv32",
                                     "coroutine", "prebuilt+call", "prebuilt+iat", "prebuilt+return", "clean" };
static int g_case;

static void legacy_div0(CPU *c) { c->halted = 1; c->exit_code = 0xC0000094u; }

static void worker(CPU *c) { alu_idiv32(c, 0); for (;;) pause(); }

static void fake_entry(CPU *c) {
    c->eax = 84; c->edx = 0;
    alu_div32(c, 2);
    alu_idiv32(c, 2);
    if (c->eax != 21 || c->halted) { c->exit_code = 99; return; }
    switch (g_case) {
    case DIV8: alu_div8(c, 0); break;
    case DIV16: alu_div16(c, 0); break;
    case DIV32: alu_div32(c, 0); break;
    case IDIV8: alu_idiv8(c, 0); break;
    case IDIV16: alu_idiv16(c, 0); break;
    case IDIV32: alu_idiv32(c, 0); break;
    case CORO: ra2_thread_create(c, 0, 0x004095B0u, 0, 0, 0); ra2_thread_yield(); break;
    case OLD_CALL: legacy_div0(c); ra2_dispatch_call(c, 0x004095B0u); break;
    case OLD_IAT: legacy_div0(c); ra2_call_iat(c, 0x007e1000u); break;
    case OLD_RET: legacy_div0(c); return;
    default: c->exit_code = 3; return;
    }
    for (;;) pause(); /* the old silent hang */
}

const ra2_fn_entry_t ra2_fn_table[] = { { 0x007CD80Fu, fake_entry }, { 0x004095B0u, worker } };
const size_t ra2_fn_table_count = 2u;

static void on_alarm(int sig) {
    static const char msg[] = "DIV ZERO TEST FAILED: guest hung\n";
    (void)sig;
    if (write(1, msg, sizeof msg - 1) < 0) _exit(2);
    _exit(1);
}

static void touch(const char *dir, const char *name) {
    char p[PATH_MAX];
    snprintf(p, sizeof p, "%s/%s", dir, name);
    FILE *f = fopen(p, "wb");
    if (!f || ftruncate(fileno(f), 4096) != 0) { perror(p); exit(2); }
    fclose(f);
}

int main(void) {
    char dir[] = "/tmp/ra2ut_div0_XXXXXX", cmd[128];
    if (!mkdtemp(dir)) { perror("mkdtemp"); return 2; }
    touch(dir, "gamemd_baked.bin");
    touch(dir, "htesport_baked.bin");
    ra2_hal_config_t hc;
    ra2_hal_default_config(&hc);
    ra2_hal_init(&hc);
    ra2_aot_config_t cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.struct_size = sizeof cfg;
    cfg.game_dir = cfg.user_dir = cfg.baked_dir = dir;
    signal(SIGALRM, on_alarm);

    int fails = 0, saved = dup(2);
    for (g_case = DIV8; g_case <= CLEAN; g_case++) {
        FILE *log = tmpfile();
        fflush(stderr);
        dup2(fileno(log), 2);
        alarm(10);
        int rc = ra2_aot_run(&cfg);
        alarm(0);
        fflush(stderr);
        dup2(saved, 2);
        char buf[8192] = "";
        rewind(log);
        buf[fread(buf, 1, sizeof buf - 1, log)] = 0;
        fclose(log);
        int logged = strstr(buf, "[DIV0]") && strstr(buf, "[HALT] integer divide by zero (code=0xc0000094");
        int ok = g_case == CLEAN ? (rc == 3 && !logged) : (rc == RA2_AOT_ERR_GUEST_FATAL && logged);
        printf("%s %s rc=%d\n", ok ? "PASS" : "FAIL", names[g_case], rc);
        if (!ok) { fails++; fputs(buf, stderr); }
    }
    ra2_hal_shutdown();
    snprintf(cmd, sizeof cmd, "rm -rf %s", dir);
    if (system(cmd) != 0) fails++;
    puts(fails ? "DIV ZERO TEST FAILED" : "DIV ZERO TEST PASSED");
    return fails ? 1 : 0;
}
