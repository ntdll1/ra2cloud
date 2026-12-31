#define _GNU_SOURCE
/* Unit test for ToolTipManager (0x54544950) lifecycle & synthetic WM_TIMER:
 *  1. Main-window CreateWindowExA dispatches WM_NCCREATE + WM_CREATE (where
 *     gamemd-spawn.exe 0x0077778d constructs CCToolTip @ [0x00887368]) and
 *     still returns 0x00060001u when WM_CREATE returns 0 (or 0u on -1).
 *  2. Stationary duplicate WM_MOUSEMOVE coalescing so sub-pixel hover/trackpad
 *     jitter at the same game pixel does not reset the 0x54544950 hover timer.
 *  3. Synthetic WM_TIMER delivery via 0x5d4d50-style PeekMessageA(PM_NOREMOVE +
 *     PM_REMOVE) loop, GetCursorPos + ScreenToClient(0x00060001u) hit-testing,
 *     MSG.pt population, SetTimer re-arm clearing fired_epoch, and single-fire
 *     per drain epoch (score-screen 0x695 drain termination).
 *  4. Non-empty input/posted queue fairness so continuous input never starves
 *     expired WM_TIMERs, plus GetMessageA synthetic WM_TIMER support. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "win32_dialog.h"
#include "ra2_hal.h"
#include "ra2_hal_video.h"
#include "ra2_hal_input.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define IAT_GETMODULEHANDLEA 0x007e1240u
#define IAT_GETPROCADDRESS   0x007e1250u
#define IAT_REGISTERCLASSA   0x007e14d8u
#define IAT_CREATEWINDOWEXA  0x007e14d4u
#define IAT_DEFWINDOWPROCA   0x007e1394u
#define IAT_SETTIMER         0x007e1494u
#define IAT_KILLTIMER        0x007e148cu
#define IAT_PEEKMESSAGEA     0x007e1484u
#define IAT_POSTMESSAGEA     0x007e14acu
#define IAT_GETCURSORPOS     0x007e13c0u
#define IAT_SCREENTOCLIENT   0x007e1458u

#define MAIN_HWND            0x00060001u
#define TTIP_TIMER_ID        0x54544950u
#define CCTOOLTIP_PTR_VA     0x00887368u
#define CCTOOLTIP_OBJ_VA     0x00210000u
#define MAINPROC_VA          0x00403000u
#define STACK_VA             0x00080000u
#define WC_VA                0x00030000u
#define CLS_NAME_VA          0x00030100u
#define WIN_NAME_VA          0x00030140u
#define MSG_VA               0x00030200u
#define PT_VA                0x00030240u

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

static CPU cpu;
static int g_nccreate_seen = 0;
static int g_create_seen = 0;
static int g_fail_create = 0;
static uint32_t g_create_lp_param = 0;
static uint32_t g_create_w = 0, g_create_h = 0;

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

/* Mirrors gamemd-spawn.exe main WndProc 0x007775c0 on WM_NCCREATE / WM_CREATE. */
static void fake_main_wndproc(CPU *c) {
    uint32_t ret  = mem_r32(c, c->esp);
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t msg  = mem_r32(c, c->esp + 8u);
    uint32_t wp   = mem_r32(c, c->esp + 12u);
    uint32_t lp   = mem_r32(c, c->esp + 16u);
    uint32_t res  = 0u;

    if (msg == 0x0081u /* WM_NCCREATE */) {
        g_nccreate_seen++;
        /* Forward to DefWindowProcA like 0x00777a70 -> must return TRUE (1). */
        res = IAT(IAT_DEFWINDOWPROCA, hwnd, msg, wp, lp);
        assert(res == 1u);
    } else if (msg == 0x0001u /* WM_CREATE */) {
        g_create_seen++;
        assert(lp != 0u);
        g_create_lp_param = mem_r32(c, lp + 0u);
        g_create_h        = mem_r32(c, lp + 16u);
        g_create_w        = mem_r32(c, lp + 20u);
        if (g_fail_create) {
            res = 0xFFFFFFFFu;
        } else {
            /* Construct CCToolTip instance at [0x00887368], storing hwnd @ +8 */
            mem_w32(c, CCTOOLTIP_OBJ_VA + 8u, hwnd);
            mem_w8(c,  CCTOOLTIP_OBJ_VA + 12u, 1u); /* active = true */
            mem_w32(c, CCTOOLTIP_PTR_VA, CCTOOLTIP_OBJ_VA);
            res = 0u;
        }
    } else {
        res = IAT(IAT_DEFWINDOWPROCA, hwnd, msg, wp, lp);
    }

    c->esp += 20u;
    c->eax = res;
    c->eip = ret;
}

const ra2_fn_entry_t ra2_fn_table[] = {
    { MAINPROC_VA, fake_main_wndproc },
};
const size_t ra2_fn_table_count = 1u;

/* Simulates ToolTipManager::MessageHandler (0x00724200) for cameo rect [930..990, 200..248]. */
static int g_tooltip_shown = 0;
static int g_tooltip_hidden = 0;
static int g_timer_arm_count = 0;
static uint32_t g_hover_delay_ms = 25u;
static uint32_t g_autohide_ms = 25u;
static int g_tooltip_active = 0;

static void simulate_tooltip_msg_handler(uint32_t msg_va) {
    uint32_t tt = mem_r32(&cpu, CCTOOLTIP_PTR_VA);
    if (!tt || mem_r8(&cpu, tt + 12u) != 1u) return;
    uint32_t thwnd = mem_r32(&cpu, tt + 8u);
    uint32_t msg = mem_r32(&cpu, msg_va + 4u);
    uint32_t wp  = mem_r32(&cpu, msg_va + 8u);

    if (msg == 0x0200u /* WM_MOUSEMOVE */) {
        (void)IAT(IAT_KILLTIMER, thwnd, TTIP_TIMER_ID);
        assert(IAT(IAT_SETTIMER, thwnd, TTIP_TIMER_ID, g_hover_delay_ms, 0u) == TTIP_TIMER_ID);
        g_timer_arm_count++;
        if (g_tooltip_active) {
            g_tooltip_active = 0;
            g_tooltip_hidden++;
        }
    } else if (msg == 0x0113u /* WM_TIMER */ && wp == TTIP_TIMER_ID) {
        (void)IAT(IAT_KILLTIMER, thwnd, TTIP_TIMER_ID);
        if (g_tooltip_active) {
            g_tooltip_active = 0;
            g_tooltip_hidden++;
            return;
        }
        assert(IAT(IAT_GETCURSORPOS, PT_VA) == 1u);
        assert(IAT(IAT_SCREENTOCLIENT, thwnd, PT_VA) == 1u);
        int32_t cx = (int32_t)mem_r32(&cpu, PT_VA);
        int32_t cy = (int32_t)mem_r32(&cpu, PT_VA + 4u);
        if (cx >= 930 && cx <= 990 && cy >= 200 && cy <= 248) {
            g_tooltip_active = 1;
            g_tooltip_shown++;
            /* Re-arm same timer ID for auto-hide (0x007243e7). */
            assert(IAT(IAT_SETTIMER, thwnd, TTIP_TIMER_ID, g_autohide_ms, 0u) == TTIP_TIMER_ID);
        }
    }
}

/* Simulates gamemd 0x005d4d50 message pump drain loop (PM_NOREMOVE -> PM_REMOVE). */
static int pump_005d4d50(void) {
    int count = 0;
    if (!IAT(IAT_PEEKMESSAGEA, MSG_VA, 0u, 0u, 0u, 0u /* PM_NOREMOVE */)) {
        return 0;
    }
    do {
        uint32_t got = IAT(IAT_PEEKMESSAGEA, MSG_VA, 0u, 0u, 0u, 1u /* PM_REMOVE */);
        assert(got == 1u);
        simulate_tooltip_msg_handler(MSG_VA);
        count++;
        assert(count < 64); /* must always terminate */
    } while (IAT(IAT_PEEKMESSAGEA, MSG_VA, 0u, 0u, 0u, 0u /* PM_NOREMOVE */));
    return count;
}

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    assert(arena != MAP_FAILED);
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = arena;
    cpu.esp = STACK_VA;

    ra2_hal_config_t hcfg;
    ra2_hal_default_config(&hcfg);
    hcfg.video_width = 1024u;
    hcfg.video_height = 768u;
    assert(ra2_hal_init(&hcfg) == 0);
    ra2_viewport_t vp = { 1024.0f, 768.0f, 1.0f, 0.0f, 0.0f };
    ra2_video_set_viewport(&vp);

    ra2_dispatch_init();
    win32_init(&cpu, "", "gamemd-spawn.exe");

    /* 1. Main-window RegisterClassA + CreateWindowExA -> WM_NCCREATE + WM_CREATE */
    strcpy((char *)(cpu.mem + CLS_NAME_VA), "Red Alert 2");
    strcpy((char *)(cpu.mem + WIN_NAME_VA), "Red Alert 2");
    memset(cpu.mem + WC_VA, 0, 40u);
    mem_w32(&cpu, WC_VA + 4u, MAINPROC_VA);
    mem_w32(&cpu, WC_VA + 36u, CLS_NAME_VA);
    assert(IAT(IAT_REGISTERCLASSA, WC_VA) == 0xC001u);
    assert(mem_r32(&cpu, CCTOOLTIP_PTR_VA) == 0u);

    uint32_t hwnd = IAT(IAT_CREATEWINDOWEXA, 8u, CLS_NAME_VA, WIN_NAME_VA,
                        0x82000000u, 0u, 0u, 1024u, 768u, 0u, 0u, 0x00400000u, 0xCAFEBABEu);
    assert(hwnd == MAIN_HWND);
    assert(g_nccreate_seen == 1 && g_create_seen == 1);
    assert(g_create_lp_param == 0xCAFEBABEu && g_create_w == 1024u && g_create_h == 768u);
    assert(mem_r32(&cpu, CCTOOLTIP_PTR_VA) == CCTOOLTIP_OBJ_VA);
    assert(mem_r32(&cpu, CCTOOLTIP_OBJ_VA + 8u) == MAIN_HWND);

    /* WM_CREATE returning -1 aborts CreateWindowExA with NULL HWND. */
    g_fail_create = 1;
    assert(IAT(IAT_CREATEWINDOWEXA, 8u, CLS_NAME_VA, WIN_NAME_VA,
               0x82000000u, 0u, 0u, 1024u, 768u, 0u, 0u, 0x00400000u, 0u) == 0u);
    g_fail_create = 0;

    /* 2. Hover move + stationary sub-pixel jitter coalescing */
    ra2_input_mouse_move(950.1f, 220.2f);
    assert(pump_005d4d50() == 1);
    assert(g_timer_arm_count == 1 && g_tooltip_shown == 0);

    /* Sub-pixel hover jitter mapping to the exact same integer pixel (950, 220)
     * must be coalesced so 0x54544950 is NOT reset before expiring. */
    usleep(10000);
    ra2_input_mouse_move(950.4f, 220.4f);
    ra2_input_mouse_move(950.2f, 220.1f);
    assert(pump_005d4d50() == 0);
    assert(g_timer_arm_count == 1);

    /* Wait past remaining hover delay: WM_TIMER fires, hit-tests (950, 220),
     * shows tooltip, populates MSG.pt, and re-arms 0x54544950 for auto-hide. */
    usleep(25000);
    assert(pump_005d4d50() == 1);
    assert(g_tooltip_shown == 1 && g_tooltip_active == 1);
    assert((int32_t)mem_r32(&cpu, MSG_VA + 20u) == 950);
    assert((int32_t)mem_r32(&cpu, MSG_VA + 24u) == 220);

    /* Stationary jitter while tooltip is open must NOT hide it prematurely. */
    ra2_input_mouse_move(950.3f, 220.3f);
    assert(pump_005d4d50() == 0);
    assert(g_tooltip_active == 1 && g_tooltip_hidden == 0);

    /* Auto-hide timer (re-armed via SetTimer inside WM_TIMER handler) fires once due. */
    usleep(35000);
    assert(pump_005d4d50() == 1);
    assert(g_tooltip_active == 0 && g_tooltip_hidden == 1);

    /* Moving to a new integer pixel delivers WM_MOUSEMOVE and re-arms timer. */
    ra2_input_mouse_move(960.0f, 225.0f);
    assert(pump_005d4d50() == 1);
    assert(g_timer_arm_count == 2);

    /* 3. Non-empty queue fairness: continuous stream of input/posted messages
     * must NOT starve an expired 0x54544950 WM_TIMER. */
    usleep(35000); /* 0x54544950 @ (960, 225) is now expired */
    int saw_timer_under_load = 0;
    for (int i = 0; i < 20; ++i) {
        /* Keep both input and posted queues permanently non-empty! */
        ra2_input_key_event(0x10u /* VK_SHIFT */, (i & 1) == 0, 0u);
        (void)IAT(IAT_POSTMESSAGEA, MAIN_HWND, 0x0400u + (uint32_t)i, 0u, 0u);
        assert(IAT(IAT_PEEKMESSAGEA, MSG_VA, 0u, 0u, 0u, 1u /* PM_REMOVE */) == 1u);
        simulate_tooltip_msg_handler(MSG_VA);
        if (mem_r32(&cpu, MSG_VA + 4u) == 0x0113u &&
            mem_r32(&cpu, MSG_VA + 8u) == TTIP_TIMER_ID) {
            saw_timer_under_load = 1;
            break;
        }
    }
    assert(saw_timer_under_load == 1 && g_tooltip_shown == 2);

    /* Drain remaining queued messages and clean up tooltip timer. */
    while (IAT(IAT_PEEKMESSAGEA, MSG_VA, 0u, 0u, 0u, 1u)) {}
    (void)IAT(IAT_KILLTIMER, MAIN_HWND, TTIP_TIMER_ID);

    /* 4. GetMessageA (resolved via GetProcAddress) delivers synthetic WM_TIMER with cursor MSG.pt. */
    strcpy((char *)(cpu.mem + PT_VA + 16u), "USER32.dll");
    strcpy((char *)(cpu.mem + PT_VA + 48u), "GetMessageA");
    uint32_t huser = IAT(IAT_GETMODULEHANDLEA, PT_VA + 16u);
    uint32_t getmsg_stub = IAT(IAT_GETPROCADDRESS, huser, PT_VA + 48u);
    assert(getmsg_stub >= 0x7E000000u && getmsg_stub < 0x7E010000u);
    assert(IAT(IAT_SETTIMER, MAIN_HWND, 0x77u, 15u, 0u) == 0x77u);
    usleep(25000);
    {
        uint32_t sp = cpu.esp;
        push32(&cpu, 0u);
        push32(&cpu, 0u);
        push32(&cpu, 0u);
        push32(&cpu, MSG_VA);
        push32(&cpu, 0x12345678u);
        ra2_dispatch_call(&cpu, getmsg_stub);
        assert(!cpu.halted && cpu.eip == 0x12345678u && cpu.esp == sp && cpu.eax == 1u);
    }
    assert(mem_r32(&cpu, MSG_VA + 0u) == MAIN_HWND);
    assert(mem_r32(&cpu, MSG_VA + 4u) == 0x0113u);
    assert(mem_r32(&cpu, MSG_VA + 8u) == 0x77u);
    assert((int32_t)mem_r32(&cpu, MSG_VA + 20u) == 960);
    assert((int32_t)mem_r32(&cpu, MSG_VA + 24u) == 225);
    assert(IAT(IAT_KILLTIMER, MAIN_HWND, 0x77u) == 1u);

    ra2_hal_shutdown();
    munmap(arena, (size_t)1ULL << 32);
    puts("TOOLTIP TIMER TEST PASSED");
    return 0;
}
