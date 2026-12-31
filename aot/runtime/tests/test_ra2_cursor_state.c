#define _GNU_SOURCE
/* Cursor display state: LoadCursorA distinct handles, SetCursor returns the
 * previous handle, ra2_cursor_get_state(), and synthetic WM_NCHITTEST /
 * WM_SETCURSOR before mouse messages. No game files needed. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "win32_dialog.h"
#include "ra2_aot.h"
#include "ra2_hal.h"
#include "ra2_hal_input.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define IAT_LOADCURSORA     0x007e143cu
#define IAT_SETCURSOR       0x007e1440u
#define IAT_SHOWCURSOR      0x007e13dcu
#define IAT_DISPATCHMESSAGE 0x007e14c0u
#define IAT_ISDIALOGMESSAGE 0x007e14f4u
#define IAT_REGISTERCLASSA  0x007e14d8u
#define IAT_CREATEDIALOGIND 0x007e1450u
#define IAT_SETCAPTURE      0x007e13fcu
#define STACK_VA 0x00080000u
#define MAINPROC_VA 0x00402000u
#define DLGPROC_VA  0x00402100u
#define MSG_VA   0x00030000u
#define WC_VA    0x00030100u
#define TMPL_VA  0x00030200u
#define MAIN_HWND 0x00060001u

#define IDC_ARROW_ 32512u
#define IDC_WAIT_  32514u

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

typedef struct { uint32_t hwnd, msg, wp, lp; } rec_t;
static rec_t g_rec[64];
static int g_nrec = 0;

static void record(CPU *c) {
    uint32_t ret  = mem_r32(c, c->esp);
    if (g_nrec < 64) {
        g_rec[g_nrec].hwnd = mem_r32(c, c->esp + 4u);
        g_rec[g_nrec].msg  = mem_r32(c, c->esp + 8u);
        g_rec[g_nrec].wp   = mem_r32(c, c->esp + 12u);
        g_rec[g_nrec].lp   = mem_r32(c, c->esp + 16u);
        g_nrec++;
    }
    c->esp += 20u;
    c->eax = (mem_r32(c, c->esp - 12u) == 0x0084u) ? 1u : 0u; /* HTCLIENT */
    c->eip = ret;
}

const ra2_fn_entry_t ra2_fn_table[] = {
    { MAINPROC_VA, record },
    { DLGPROC_VA, record },
};
const size_t ra2_fn_table_count = 2u;

static CPU cpu;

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

static void fill_msg(uint32_t hwnd, uint32_t msg, int32_t x, int32_t y) {
    memset(cpu.mem + MSG_VA, 0, 28u);
    mem_w32(&cpu, MSG_VA + 0u, hwnd);
    mem_w32(&cpu, MSG_VA + 4u, msg);
    mem_w32(&cpu, MSG_VA + 12u, ((uint32_t)(uint16_t)x) | ((uint32_t)(uint16_t)y << 16));
    mem_w32(&cpu, MSG_VA + 20u, (uint32_t)x);
    mem_w32(&cpu, MSG_VA + 24u, (uint32_t)y);
}

static ra2_cursor_state_t state(void) {
    ra2_cursor_state_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = sizeof(s);
    ra2_cursor_get_state(&s);
    return s;
}

static int g_hook_mouse = 1;
static int hook(void) { return g_hook_mouse; }

/* Capture the provider that win32_init() registers with HAL (linker --wrap),
 * while still forwarding registration to the real HAL. */
static ra2_cursor_state_provider_fn g_registered_provider;
void __real_ra2_input_set_cursor_state_provider(ra2_cursor_state_provider_fn fn);
void __wrap_ra2_input_set_cursor_state_provider(ra2_cursor_state_provider_fn fn);
void __wrap_ra2_input_set_cursor_state_provider(ra2_cursor_state_provider_fn fn) {
    g_registered_provider = fn;
    __real_ra2_input_set_cursor_state_provider(fn);
}

static void check_registered_provider(void) {
    assert(g_registered_provider);
    ra2_cursor_state_t s = state();
    ra2_cursor_display_state_t d;
    memset(&d, 0, sizeof(d));
    d.idc = 0xffffffffu;
    d.game_x = -999;
    d.game_y = -999;
    d.show_count = -999;
    d.win32_visible = s.win32_visible == 0u;
    assert(g_registered_provider(&d));
    assert(d.idc == s.idc);
    assert(d.game_x == s.x);
    assert(d.game_y == s.y);
    assert(d.show_count == s.show_count);
    assert(d.win32_visible == (s.win32_visible != 0u));

    ra2_host_cursor_overlay_t o;
    ra2_input_get_host_cursor_overlay(&o);
    assert(o.idc == s.idc && o.game_x == s.x && o.game_y == s.y);
    assert(o.visible == (s.win32_visible != 0u &&
                         ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE));
}

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    assert(arena != MAP_FAILED);
    cpu.mem = arena;
    cpu.esp = STACK_VA;
    ra2_hal_config_t hcfg;
    ra2_hal_default_config(&hcfg);
    ra2_hal_init(&hcfg);
    ra2_dispatch_init();
    win32_init(&cpu, "", "gamemd.exe");
    ra2_cursor_set_synth_messages(1);

    /* LoadCursorA: distinct handles per IDC_*, stable on reload, arrow keeps
     * the legacy value 0x00050002. */
    uint32_t arrow = IAT(IAT_LOADCURSORA, 0u, IDC_ARROW_);
    uint32_t wait = IAT(IAT_LOADCURSORA, 0u, IDC_WAIT_);
    assert(arrow == 0x00050002u);
    assert(wait != 0u && wait != arrow);
    assert(IAT(IAT_LOADCURSORA, 0u, IDC_WAIT_) == wait);
    assert(IAT(IAT_LOADCURSORA, 0u, 0u) == 0u);

    /* Initial current cursor is the arrow. SetCursor returns the previous. */
    ra2_cursor_state_t s = state();
    assert(s.handle == arrow && s.idc == IDC_ARROW_);
    assert(s.show_count == 0 && s.win32_visible == 1u && s.visible == 1u);
    assert(IAT(IAT_SETCURSOR, wait) == arrow);
    s = state();
    assert(s.handle == wait && s.idc == IDC_WAIT_);
    assert(IAT(IAT_SETCURSOR, arrow) == wait);
    assert(IAT(IAT_SETCURSOR, 0u) == arrow); /* NULL cursor */
    s = state();
    assert(s.handle == 0u && s.win32_visible == 0u && s.visible == 0u);
    assert(IAT(IAT_SETCURSOR, arrow) == 0u);

    /* ShowCursor count drives win32_visible; counter semantics unchanged. */
    assert((int32_t)IAT(IAT_SHOWCURSOR, 0u) == -1);
    s = state();
    assert(s.show_count == -1 && s.win32_visible == 0u);
    assert((int32_t)IAT(IAT_SHOWCURSOR, 1u) == 0);
    s = state();
    assert(s.show_count == 0 && s.win32_visible == 1u);

    /* Position matches GetCursorPos. */
    ra2_input_set_cursor_pos(123, 45);
    s = state();
    assert(s.x == 123 && s.y == 45);

    /* Pointer-device hook: touch hides, mouse shows. */
    ra2_aot_set_pointer_device_hook(hook);
    g_hook_mouse = 0;
    s = state();
    assert(s.win32_visible == 1u && s.visible == 0u);
    g_hook_mouse = 1;
    s = state();
    assert(s.visible == 1u);
    ra2_aot_set_pointer_device_hook(NULL);

    /* Main window: RegisterClassA records the main wndproc. */
    mem_w32(&cpu, WC_VA + 4u, MAINPROC_VA);
    IAT(IAT_REGISTERCLASSA, WC_VA);

    g_nrec = 0;
    fill_msg(MAIN_HWND, 0x0200u, 123, 45);
    IAT(IAT_DISPATCHMESSAGE, MSG_VA);
    assert(g_nrec == 3);
    assert(g_rec[0].msg == 0x0084u && g_rec[0].hwnd == MAIN_HWND);
    assert(g_rec[0].lp == (((uint32_t)45 << 16) | 123u));
    assert(g_rec[1].msg == 0x0020u && g_rec[1].hwnd == MAIN_HWND);
    assert(g_rec[1].wp == MAIN_HWND);
    assert(g_rec[1].lp == ((0x0200u << 16) | 1u)); /* MAKELPARAM(HTCLIENT, WM_MOUSEMOVE) */
    assert(g_rec[2].msg == 0x0200u);

    /* Button message: high word of WM_SETCURSOR lParam is that message. */
    g_nrec = 0;
    fill_msg(MAIN_HWND, 0x0201u, 10, 20);
    IAT(IAT_DISPATCHMESSAGE, MSG_VA);
    assert(g_nrec == 3 && g_rec[1].msg == 0x0020u && g_rec[1].lp == ((0x0201u << 16) | 1u));

    /* Non-mouse message: nothing synthesized. */
    g_nrec = 0;
    fill_msg(MAIN_HWND, 0x0100u, 0, 0);
    IAT(IAT_DISPATCHMESSAGE, MSG_VA);
    assert(g_nrec == 1 && g_rec[0].msg == 0x0100u);

    /* Disabled: original behaviour. */
    ra2_cursor_set_synth_messages(0);
    g_nrec = 0;
    fill_msg(MAIN_HWND, 0x0200u, 1, 2);
    IAT(IAT_DISPATCHMESSAGE, MSG_VA);
    assert(g_nrec == 1 && g_rec[0].msg == 0x0200u);
    ra2_cursor_set_synth_messages(1);

    /* Synthesized messages do not change the ShowCursor count. */
    int32_t before = state().show_count;
    for (int i = 0; i < 5; ++i) {
        fill_msg(MAIN_HWND, 0x0200u, 5, 5);
        IAT(IAT_DISPATCHMESSAGE, MSG_VA);
    }
    assert(state().show_count == before);

    /* Dialog: IsDialogMessageA delivers mouse messages to the dialog. */
    memset(cpu.mem + TMPL_VA, 0, 64u);
    mem_w32(&cpu, TMPL_VA, 0x90000000u /* WS_POPUP|WS_VISIBLE */);
    mem_w16(&cpu, TMPL_VA + 8u, 0u);
    mem_w16(&cpu, TMPL_VA + 10u, 10u);
    mem_w16(&cpu, TMPL_VA + 12u, 8u);
    mem_w16(&cpu, TMPL_VA + 14u, 200u);
    mem_w16(&cpu, TMPL_VA + 16u, 100u);
    uint32_t dlg = IAT(IAT_CREATEDIALOGIND, 0x00400000u, TMPL_VA, MAIN_HWND, DLGPROC_VA, 0u);
    assert(dlg && win32_dialog_is_managed_hwnd(dlg));
    g_nrec = 0;
    fill_msg(MAIN_HWND, 0x0200u, 30, 40);
    assert(IAT(IAT_ISDIALOGMESSAGE, dlg, MSG_VA) == 1u);
    assert(g_nrec == 3);
    assert(g_rec[0].msg == 0x0084u && g_rec[1].msg == 0x0020u && g_rec[2].msg == 0x0200u);
    assert(g_rec[0].lp == (((uint32_t)40 << 16) | 30u));
    assert(g_rec[1].lp == ((0x0200u << 16) | 1u));
    assert(g_rec[2].hwnd == dlg);

    /* Captured mouse: WM_NCHITTEST still sent, WM_SETCURSOR not. */
    IAT(IAT_SETCAPTURE, dlg);
    assert(win32_dialog_mouse_captured());
    g_nrec = 0;
    fill_msg(MAIN_HWND, 0x0200u, 30, 40);
    assert(IAT(IAT_ISDIALOGMESSAGE, dlg, MSG_VA) == 1u);
    assert(g_nrec == 2);
    assert(g_rec[0].msg == 0x0084u && g_rec[1].msg == 0x0200u);

    check_registered_provider();

    /* Reset between runs restores the arrow cursor. */
    IAT(IAT_SETCURSOR, wait);
    /* Initialization must register the runtime provider again. */
    ra2_input_set_cursor_state_provider(NULL);
    win32_init(&cpu, "", "gamemd.exe");
    s = state();
    assert(s.handle == arrow && s.show_count == 0);

    check_registered_provider();

    IAT(IAT_SETCURSOR, wait);
    ra2_input_set_cursor_pos(217, 89);
    check_registered_provider();

    IAT(IAT_SHOWCURSOR, 0u);
    check_registered_provider();
    IAT(IAT_SHOWCURSOR, 0u);
    check_registered_provider();
    IAT(IAT_SHOWCURSOR, 1u);
    IAT(IAT_SHOWCURSOR, 1u);

    IAT(IAT_SETCURSOR, 0u);
    check_registered_provider();
    IAT(IAT_SETCURSOR, arrow);

    /* The provider reports Win32 visibility; HAL decides based on the device. */
    ra2_input_set_default_device(RA2_INPUT_DEVICE_TOUCH);
    s = state();
    assert(s.visible == 0u && s.win32_visible == 1u);
    check_registered_provider();
    ra2_input_set_default_device(RA2_INPUT_DEVICE_MOUSE);
    s = state();
    assert(s.visible == 1u);
    check_registered_provider();

    puts("CURSOR PROVIDER TEST PASSED");
    munmap(arena, (size_t)1ULL << 32);
    puts("CURSOR STATE TEST PASSED");
    return 0;
}
