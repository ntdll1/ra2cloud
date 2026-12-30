#define _GNU_SOURCE
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static void unused_fn(CPU *c) { c->eip = pop32(c); }
const ra2_fn_entry_t ra2_fn_table[] = { { 0x00500010u, unused_fn } };
const size_t ra2_fn_table_count = 1u;

static CPU cpu;
#define STACK_VA 0x00080000u

/* Call an import through its IAT slot, i.e. the real dispatch path
 * (USER32 goes through win32_dialog first, then falls back to the shim). */
static uint32_t iat(uint32_t slot, int n, const uint32_t *args) {
    uint32_t sp = cpu.esp;
    for (int i = n - 1; i >= 0; --i) push32(&cpu, args[i]);
    push32(&cpu, 0x12345678u);
    win32_call_iat_slot(&cpu, slot);
    assert(!cpu.halted);
    assert(cpu.eip == 0x12345678u && cpu.esp == sp);
    return cpu.eax;
}
#define IAT(slot, ...) iat((slot), \
    (int)(sizeof((uint32_t[]){__VA_ARGS__}) / sizeof(uint32_t)), \
    (uint32_t[]){__VA_ARGS__})
#define IAT0(slot) iat((slot), 0, NULL)

static void setup(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    assert(arena != MAP_FAILED);
    cpu.mem = arena;
    cpu.esp = STACK_VA;
    ra2_dispatch_init();
    win32_init(&cpu, "", "gamemd.exe");
}

/* USER32!GetForegroundWindow / GetTopWindow (gamemd fn_0077dc90 loop). */
#define IAT_GETTOPWINDOW        0x007e141cu
#define IAT_GETFOREGROUNDWINDOW 0x007e1420u
#define IAT_GETACTIVEWINDOW     0x007e13acu
#define IAT_CREATEDIALOGIND     0x007e1450u
#define IAT_CREATEWINDOWEXA     0x007e14d4u
#define IAT_DESTROYWINDOW       0x007e13f4u
#define IAT_SHOWWINDOW          0x007e1498u
#define MAIN_HWND 0x00060001u
#define TMPL_VA   0x00030000u

static uint32_t make_dialog(uint32_t style) {
    memset(cpu.mem + TMPL_VA, 0, 64u);
    mem_w32(&cpu, TMPL_VA, style);
    mem_w16(&cpu, TMPL_VA + 8u, 0u);   /* cdit = 0 */
    mem_w16(&cpu, TMPL_VA + 10u, 10u);
    mem_w16(&cpu, TMPL_VA + 12u, 8u);
    mem_w16(&cpu, TMPL_VA + 14u, 200u);
    mem_w16(&cpu, TMPL_VA + 16u, 100u);
    uint32_t d = IAT(IAT_CREATEDIALOGIND, 0x00400000u, TMPL_VA, MAIN_HWND, 0u, 0u);
    assert(d);
    return d;
}

int main(void) {
    setup();
    uint32_t active = IAT0(IAT_GETACTIVEWINDOW);
    assert(active == MAIN_HWND);
    assert(IAT0(IAT_GETFOREGROUNDWINDOW) == active);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == MAIN_HWND);
    assert(IAT(IAT_GETTOPWINDOW, MAIN_HWND) == 0u); /* main window has no children */

    /* Visible dialog becomes the top-level top window; foreground stays main. */
    uint32_t d1 = make_dialog(0x90000000u /* WS_POPUP|WS_VISIBLE */);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == d1);
    assert(IAT0(IAT_GETFOREGROUNDWINDOW) == MAIN_HWND);
    assert(IAT(IAT_GETTOPWINDOW, d1) == 0u);

    /* Hidden dialog is not on top. */
    IAT(IAT_SHOWWINDOW, d1, 0u);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == MAIN_HWND);
    IAT(IAT_SHOWWINDOW, d1, 5u);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == d1);

    /* Children: GetTopWindow(dlg) returns the dialog's top child. */
    strcpy((char *)cpu.mem + TMPL_VA + 0x200u, "Button");
    uint32_t c1 = IAT(IAT_CREATEWINDOWEXA, 0u, TMPL_VA + 0x200u, 0u, 0x50000000u, 0u, 0u, 10u, 10u, d1, 100u, 0x00400000u, 0u);
    uint32_t c2 = IAT(IAT_CREATEWINDOWEXA, 0u, TMPL_VA + 0x200u, 0u, 0x50000000u, 0u, 20u, 10u, 10u, d1, 101u, 0x00400000u, 0u);
    assert(c1 && c2 && c1 != c2);
    assert(IAT(IAT_GETTOPWINDOW, d1) == c1);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == d1); /* children do not affect top-level */

    /* Second dialog goes above the first. */
    uint32_t d2 = make_dialog(0x90000000u);
    assert(d2 != d1);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == d2);

    IAT(IAT_DESTROYWINDOW, d2);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == d1);
    IAT(IAT_DESTROYWINDOW, d1);
    assert(IAT(IAT_GETTOPWINDOW, 0u) == MAIN_HWND);

    /* Unknown parent -> NULL. */
    assert(IAT(IAT_GETTOPWINDOW, 0x0006fff0u) == 0u);

    /* Reset between runs clears dialogs. */
    make_dialog(0x90000000u);
    win32_init(&cpu, "", "gamemd.exe");
    assert(IAT(IAT_GETTOPWINDOW, 0u) == MAIN_HWND);
    assert(IAT0(IAT_GETFOREGROUNDWINDOW) == MAIN_HWND);

    puts("FOREGROUND/TOPWINDOW TEST PASSED");
    return 0;
}
