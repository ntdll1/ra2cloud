#define _GNU_SOURCE
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "ra2_aot.h"
#include "ra2_aot_internal.h"
#include "ra2_hal_input.h"
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static int g_blit_calls;

/* Stand-in for the lifted WWMouse blit (0x007b93f0): records the call and
 * returns like the original (ret 0xc, thiscall with 3 stack args). */
static void fake_blit(CPU *c) {
    g_blit_calls++;
    c->eip = pop32(c);
    c->esp += 0xcu;
}
static void fake_other(CPU *c) {
    c->eax = 0x1234u;
    c->eip = pop32(c);
}

const ra2_fn_entry_t ra2_fn_table[] = {
    { 0x007b93f0u, fake_blit },
    { 0x00500010u, fake_other },
};
const size_t ra2_fn_table_count = 2u;

static int g_hook_is_mouse = 0;
static int fake_ptr_hook(void) { return g_hook_is_mouse; }

static uint32_t call_blit(CPU *c) {
    uint32_t esp0 = c->esp;
    push32(c, 0x11111111u);
    push32(c, 0x22222222u);
    push32(c, 0x33333333u);
    push32(c, 0x007b8c0au);
    ra2_dispatch_call(c, 0x007b93f0u);
    uint32_t used = c->esp - esp0;
    c->esp = esp0;
    return used;
}

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    CPU cpu;
    int fail = 0;
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = arena;
    cpu.esp = 0x0018FFF0u;
    ra2_dispatch_init();
    ra2_halt_set_cpu(&cpu);

    /* Default device is mouse: the original blit runs. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    uint32_t d1 = call_blit(&cpu);
    if (g_blit_calls != 1 || d1 != 0u || cpu.eip != 0x007b8c0au) fail |= 1;

    /* Touch: blit skipped, stack cleaned exactly like ret 0xc. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    uint32_t d2 = call_blit(&cpu);
    if (g_blit_calls != 1 || d2 != 0u || cpu.eip != 0x007b8c0au || cpu.esp != 0x0018FFF0u) fail |= 2;

    /* Back to mouse: blit runs again. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    call_blit(&cpu);
    if (g_blit_calls != 2) fail |= 4;

    /* Pointer device hook overrides HAL last_device consistently with cursor state. */
    ra2_aot_set_pointer_device_hook(fake_ptr_hook);
    g_hook_is_mouse = 0;
    call_blit(&cpu);
    if (g_blit_calls != 2) fail |= 8;
    g_hook_is_mouse = 1;
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    call_blit(&cpu);
    if (g_blit_calls != 3) fail |= 0x10;
    ra2_aot_set_pointer_device_hook(NULL);

    /* Other functions are untouched in touch mode. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    push32(&cpu, 0x00500020u);
    ra2_dispatch_call(&cpu, 0x00500010u);
    if (cpu.eax != 0x1234u || cpu.esp != 0x0018FFF0u) fail |= 0x20;

    munmap(arena, (size_t)1ULL << 32);
    printf(fail ? "TOUCH HIDE CURSOR TEST FAILED (0x%x)\n" : "TOUCH HIDE CURSOR TEST PASSED\n", fail);
    return fail != 0;
}
