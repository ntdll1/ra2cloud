#define _GNU_SOURCE
#include "guest_threads.h"
#include "win32_shim.h"
#include "cpu_state.h"
#include "ra2_aot_internal.h"
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

static int g_stage = 0;

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    CPU cpu;
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = arena;
    cpu.esp = 0x0018FFF0u;
    ra2_threads_init(&cpu);
    ra2_halt_set_cpu(&cpu);
    int rc;
    ra2_halt_jmp_valid = 1;
    if (setjmp(ra2_halt_jmp) == 0) {
        ra2_thread_create(&cpu, 0, 0x004095B0u, 0, 0, 0);
        g_stage = 1;
        ra2_thread_yield();
        printf("returned from yield without halt (stage=%d)\n", g_stage);
        rc = 1;
    } else {
        rc = ra2_halt_is_fatal ? 0 : 1;
        printf("longjmp back on host stack: fatal=%d stage=%d\n", ra2_halt_is_fatal, g_stage);
    }
    ra2_halt_jmp_valid = 0;
    ra2_threads_shutdown();
    munmap(arena, (size_t)1ULL << 32);
    printf(rc ? "COROUTINE FATAL TEST FAILED\n" : "COROUTINE FATAL TEST PASSED\n");
    return rc;
}
