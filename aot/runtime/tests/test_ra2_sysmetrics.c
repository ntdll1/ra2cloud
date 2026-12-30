#define _GNU_SOURCE
/* USER32!GetSystemMetrics: SM_MOUSEPRESENT must report a pointing device.
 * Unverified whether this is related to missing hover tooltips.
 * No game files needed. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"

#include <assert.h>
#include <stdio.h>
#include <sys/mman.h>

#define IAT_GETSYSTEMMETRICS 0x007e13ecu
#define STACK_VA 0x00080000u

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static void unused_fn(CPU *c) { c->eip = pop32(c); }
const ra2_fn_entry_t ra2_fn_table[] = { { 0x00500010u, unused_fn } };
const size_t ra2_fn_table_count = 1u;

static CPU cpu;

static uint32_t metric(uint32_t idx) {
    uint32_t sp = cpu.esp;
    push32(&cpu, idx);
    push32(&cpu, 0x12345678u);
    win32_call_iat_slot(&cpu, IAT_GETSYSTEMMETRICS);
    assert(!cpu.halted);
    assert(cpu.eip == 0x12345678u && cpu.esp == sp);
    return cpu.eax;
}

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    assert(arena != MAP_FAILED);
    cpu.mem = arena;
    cpu.esp = STACK_VA;
    ra2_dispatch_init();
    win32_init(&cpu, "", "gamemd.exe");

    assert(metric(0u) == 1024u);  /* SM_CXSCREEN */
    assert(metric(1u) == 768u);   /* SM_CYSCREEN */
    assert(metric(19u) == 1u);    /* SM_MOUSEPRESENT */
    assert(metric(43u) == 0u);    /* SM_CMOUSEBUTTONS unchanged */

    munmap(arena, (size_t)1ULL << 32);
    puts("SYSMETRICS TEST PASSED");
    return 0;
}
