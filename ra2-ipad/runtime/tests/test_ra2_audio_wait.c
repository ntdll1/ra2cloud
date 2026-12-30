#define _GNU_SOURCE
#include "guest_threads.h"
#include "win32_shim.h"
#include "cpu_state.h"
#include "mem.h"
#include "ra2_aot_internal.h"
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static int g_worker_runs, g_idle_calls;

static void worker(CPU *c) {
    for (;;) { g_worker_runs++; ra2_thread_sleep(10); }
    (void)c;
}
static void idle(CPU *c) { g_idle_calls++; c->eip = pop32(c); }

const ra2_fn_entry_t ra2_fn_table[] = { { 0x004095B0u, worker }, { 0x0048d080u, idle } };
const size_t ra2_fn_table_count = 2u;

static long now_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}
static void spin(CPU *c, uint32_t ret, long ms) {
    long end = now_ms() + ms;
    while (now_ms() < end) { push32(c, ret); ra2_dispatch_call(c, 0x0048d080u); }
}

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    CPU cpu;
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = arena;
    cpu.esp = 0x0018FFF0u;
    ra2_dispatch_init();
    ra2_threads_init(&cpu);
    ra2_halt_set_cpu(&cpu);
    ra2_thread_create(&cpu, 0, 0x004095B0u, 0, 0, 0);

    spin(&cpu, 0x0060d417u, 50);
    int other = g_worker_runs;
    spin(&cpu, 0x004f8777u, 300);
    int waited = g_worker_runs;
    int fail = other != 0 || waited < 3 || !g_idle_calls || cpu.esp != 0x0018FFF0u;
    ra2_threads_shutdown();
    munmap(arena, (size_t)1ULL << 32);
    printf(fail ? "AUDIO WAIT TEST FAILED (%d, %d)\n" : "AUDIO WAIT TEST PASSED\n", other, waited);
    return fail;
}
