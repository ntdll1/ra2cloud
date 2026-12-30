#define _GNU_SOURCE
/* KERNEL32!WaitForMultipleObjects with unknown handles: reproduction of the
 * current behaviour. No game files needed. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

#define IAT_WAITFORMULTIPLE 0x007e113cu
#define STACK_VA 0x00080000u
#define ARR_VA   0x00030000u

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static void unused_fn(CPU *c) { c->eip = pop32(c); }
const ra2_fn_entry_t ra2_fn_table[] = { { 0x00500010u, unused_fn } };
const size_t ra2_fn_table_count = 1u;

static CPU cpu;

static uint32_t wfmo(uint32_t n, const uint32_t *hs, uint32_t wait_all, uint32_t timeout) {
    for (uint32_t i = 0; i < n; i++) mem_w32(&cpu, ARR_VA + 4u * i, hs[i]);
    uint32_t sp = cpu.esp;
    push32(&cpu, timeout);
    push32(&cpu, wait_all);
    push32(&cpu, ARR_VA);
    push32(&cpu, n);
    push32(&cpu, 0x12345678u);
    win32_call_iat_slot(&cpu, IAT_WAITFORMULTIPLE);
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

    /* CURRENT behaviour (guest_threads.c ra2_kobj_wait): if any handle is not
     * a live kernel object, the wait returns WAIT_OBJECT_0 (0) immediately,
     * ignoring the timeout.
     *
     * EXPECTED correct semantics (not implemented yet, do not change this
     * test to match until the fix lands): an invalid handle makes
     * WaitForMultipleObjects fail with WAIT_FAILED (0xFFFFFFFF) and
     * GetLastError() == ERROR_INVALID_HANDLE (6). A loop that keeps waiting
     * while the result is WAIT_TIMEOUT (0x102), e.g. gamemd fn_00787770 at
     * 0x787d4c and fn_00788b00 at 0x788bfd / 0x788c13, would then see the
     * failure instead of a spurious "signaled". */
    uint32_t unknown = 0x0000abcdu;
    assert(wfmo(1u, &unknown, 0u, 0u) == 0u);
    assert(wfmo(1u, &unknown, 0u, 50u) == 0u);
    uint32_t bogus = 0xffffffffu;
    assert(wfmo(1u, &bogus, 0u, 10u) == 0u);

    /* Mixed list: a real unsignaled event plus an unknown handle. Currently
     * the unknown handle short-circuits the whole wait to success, even with
     * bWaitAll = TRUE. Correct: WAIT_FAILED. */
    uint32_t ev = 0u;
    {
        push32(&cpu, 0u); push32(&cpu, 0u); push32(&cpu, 0u); push32(&cpu, 0u);
        push32(&cpu, 0x12345678u);
        win32_call_iat_slot(&cpu, 0x007e1168u); /* CreateEventA */
        ev = cpu.eax;
    }
    if (ev >= 0x00050000u && ev < 0x00050200u) {
        uint32_t hs[2] = { ev, unknown };
        assert(wfmo(2u, hs, 0u, 0u) == 0u);
        assert(wfmo(2u, hs, 1u, 0u) == 0u);
        /* Known unsignaled event alone times out, as expected. */
        assert(wfmo(1u, &ev, 0u, 0u) == 0x102u);
    } else {
        assert(!"CreateEventA did not return a kernel object handle");
    }

    puts("WAITFORMULTIPLEOBJECTS REPRO TEST PASSED (documents current behaviour)");
    return 0;
}
