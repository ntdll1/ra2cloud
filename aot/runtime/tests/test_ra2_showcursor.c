#define _GNU_SOURCE
/* USER32!ShowCursor display counter. gamemd 0x7b9a33 loops on
 * while (ShowCursor(FALSE) >= 0). No game files needed. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

#define IAT_SHOWCURSOR 0x007e13dcu
#define STACK_VA       0x00080000u

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static void unused_fn(CPU *c) { c->eip = pop32(c); }
const ra2_fn_entry_t ra2_fn_table[] = { { 0x00500010u, unused_fn } };
const size_t ra2_fn_table_count = 1u;

static CPU cpu;

static int32_t show_cursor(uint32_t bshow) {
    uint32_t sp = cpu.esp;
    push32(&cpu, bshow);
    push32(&cpu, 0x12345678u);
    win32_call_iat_slot(&cpu, IAT_SHOWCURSOR);
    assert(!cpu.halted);
    assert(cpu.eip == 0x12345678u && cpu.esp == sp);
    return (int32_t)cpu.eax;
}

static int hide_loop(void) {
    int n = 0;
    while (n < 100) {
        n++;
        if (show_cursor(0u) < 0) return n;
    }
    return -1;
}

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    assert(arena != MAP_FAILED);
    cpu.mem = arena;
    cpu.esp = STACK_VA;
    ra2_dispatch_init();
    win32_init(&cpu, "", "gamemd.exe");

    assert(show_cursor(0u) == -1);
    assert(show_cursor(0u) == -2);
    assert(show_cursor(1u) == -1);
    assert(show_cursor(1u) == 0);
    assert(show_cursor(2u) == 1); /* any nonzero value increments */

    assert(hide_loop() == 2); /* 1 -> 0 -> -1 */
    assert(hide_loop() == 1); /* already hidden */

    win32_init(&cpu, "", "gamemd.exe");
    assert(show_cursor(0u) == -1);

    /* Reset also clears a positive count left by the previous run. */
    assert(show_cursor(1u) == 0);
    assert(show_cursor(1u) == 1);
    assert(show_cursor(1u) == 2);
    win32_init(&cpu, "", "gamemd.exe");
    assert(hide_loop() == 1);

    win32_init(&cpu, "", "gamemd.exe");
    assert(show_cursor(1u) == 1);

    munmap(arena, (size_t)1ULL << 32);
    puts("SHOWCURSOR TEST PASSED");
    return 0;
}
