#define _GNU_SOURCE
/* Score dialog 0x108: auto-dismiss sends WM_COMMAND(0x6d1) synchronously
 * inside ShowWindow. The closing animation runs a nested message drain. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "win32_dialog.h"
#include "../ipad/ra2_hal.h"

#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BASE_VA       0x00400000u
#define TMPL_VA       0x00030000u
#define SCRATCH_VA    0x00020000u
#define STACK_VA      0x00080000u
#define DLGPROC_VA    0x00401000u
#define SUBPROC_VA    0x00401200u
#define FLAG_VA       (SCRATCH_VA + 0x80u)
#define TIMER_MS      10u
#define PUMP_LIMIT    20

static uint32_t dlg, button, stat;
static uint32_t dlg_prev, stat_prev;
static int cmd_calls, sub_cmd_calls, timer_calls, paint_calls;
static int pump_msgs, drained, destroyed, ncdestroyed;
static int in_close;

static uint32_t api(CPU *c, const char *sym, int n, const uint32_t *args) {
    uint32_t sp = c->esp;
    for (int i = n - 1; i >= 0; --i) push32(c, args[i]);
    push32(c, 0x22222222u);
    assert(win32_dialog_handle_user32(c, sym, 0u));
    assert(c->eip == 0x22222222u && c->esp == sp);
    return c->eax;
}
#define API(c, sym, ...) api((c), (sym), \
    (int)(sizeof((uint32_t[]){__VA_ARGS__}) / sizeof(uint32_t)), \
    (uint32_t[]){__VA_ARGS__})

static void finish(CPU *c, uint32_t result) {
    uint32_t ret = mem_r32(c, c->esp);
    c->esp += 20u;
    c->eax = result;
    c->eip = ret;
}

static void wait_ms(uint32_t ms) {
    uint64_t start = ra2_hal_time_ns();
    while (ra2_hal_time_ns() - start <= (uint64_t)ms * 1000000ull) { }
}

static uint32_t child(CPU *c, uint32_t parent, const char *cls, uint32_t id,
                      uint32_t style, int x, int y, int w, int h) {
    strcpy((char *)c->mem + SCRATCH_VA + 0x400u, cls);
    uint32_t a[12] = { 0u, SCRATCH_VA + 0x400u, 0u, style, (uint32_t)x, (uint32_t)y,
                       (uint32_t)w, (uint32_t)h, parent, id, BASE_VA, 0u };
    uint32_t r = api(c, "CreateWindowExA", 12, a);
    assert(r != 0u);
    return r;
}

static uint32_t create_score(CPU *c) {
    memset(c->mem + TMPL_VA, 0, 64u);
    mem_w16(c, TMPL_VA + 0u, 1u);
    mem_w16(c, TMPL_VA + 2u, 0xFFFFu);       /* DLGTEMPLATEEX */
    mem_w32(c, TMPL_VA + 12u, 0x40000000u);
    mem_w16(c, TMPL_VA + 18u, 10u);
    mem_w16(c, TMPL_VA + 20u, 20u);
    mem_w16(c, TMPL_VA + 22u, 533u);
    mem_w16(c, TMPL_VA + 24u, 369u);
    mem_w16(c, SCRATCH_VA, 0x108u);
    mem_w16(c, SCRATCH_VA + 2u, 0u);
    uint32_t d = API(c, "CreateDialogIndirectParamA", BASE_VA, TMPL_VA, 0x00060001u,
                     DLGPROC_VA, SCRATCH_VA);
    assert(d != 0u);
    return d;
}

static void subproc(CPU *c) {
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t msg  = mem_r32(c, c->esp + 8u);
    uint32_t wp   = mem_r32(c, c->esp + 12u);
    uint32_t lp   = mem_r32(c, c->esp + 16u);
    uint32_t res = 0u;
    bool handled = false;
    if (hwnd == dlg && msg == 0x0111u && wp == 0x6d1u) sub_cmd_calls++;
    if (hwnd == stat && msg == 0x0113u) {
        timer_calls++;
        API(c, "InvalidateRect", stat, 0u, 1u);
        handled = true;
    } else if (msg == 0x000Fu) {
        API(c, "ValidateRect", hwnd, 0u);
        if (in_close && hwnd == stat) {
            paint_calls++;
            wait_ms(TIMER_MS + 2u); /* presenting takes longer than the timer interval */
        }
        handled = true;
    }
    if (!handled) {
        res = API(c, "CallWindowProcA", hwnd == dlg ? dlg_prev : stat_prev, hwnd, msg, wp, lp);
    }
    finish(c, res);
}

static void dlgproc(CPU *c) {
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t msg  = mem_r32(c, c->esp + 8u);
    uint32_t wp   = mem_r32(c, c->esp + 12u);
    uint32_t lp   = mem_r32(c, c->esp + 16u);
    if (msg == 0x0111u && wp == 0x6d1u) {
        assert(lp == button);
        cmd_calls++;
        uint32_t flag = API(c, "GetWindowLongA", hwnd, 8u);
        assert(flag == FLAG_VA);
        mem_w32(c, flag, 1u);
        in_close = 1;
        wait_ms(TIMER_MS + 2u); /* make the first timer due */
        while (pump_msgs < PUMP_LIMIT) {
            uint32_t h = 0u, m = 0u, w = 0u, l = 0u;
            if (!win32_dialog_poll_synthetic_msg(0u, 0u, 0u, true, &h, &m, &w, &l)) {
                drained = 1;
                break;
            }
            pump_msgs++;
            API(c, "SendMessageA", h, m, w, l);
        }
        in_close = 0;
        /* The game score screen is modeless and closes with DestroyWindow. */
        API(c, "DestroyWindow", hwnd);
    } else if (msg == 0x0002u) {
        destroyed++;
    } else if (msg == 0x0082u) {
        ncdestroyed++;
    }
    finish(c, 1u);
}

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
const ra2_fn_entry_t ra2_fn_table[] = {
    { DLGPROC_VA, dlgproc },
    { SUBPROC_VA, subproc },
};
const size_t ra2_fn_table_count = sizeof(ra2_fn_table) / sizeof(ra2_fn_table[0]);

int main(void) {
    alarm(20);
    CPU c;
    memset(&c, 0, sizeof(c));
    c.mem = calloc(1, 0x00500000u);
    assert(c.mem);
    c.esp = STACK_VA;
    ra2_dispatch_init();
    win32_dialog_reset();
    setenv("RA2_AUTO_DISMISS_SCORE", "1", 1);

    dlg = create_score(&c);
    button = child(&c, dlg, "Button", 0x6d1u, 0x5000000Bu, 425, 326, 108, 23);
    stat = child(&c, dlg, "Static", 0x695u, 0x50000200u, 10, 10, 100, 20);
    dlg_prev = API(&c, "SetWindowLongA", dlg, (uint32_t)-4, SUBPROC_VA);
    stat_prev = API(&c, "SetWindowLongA", stat, (uint32_t)-4, SUBPROC_VA);
    assert(dlg_prev && stat_prev);
    API(&c, "SetWindowLongA", dlg, 8u, FLAG_VA);
    assert(API(&c, "SetTimer", stat, 1u, TIMER_MS, 0u) == 1u);
    assert(API(&c, "SetTimer", dlg, 2u, 250u, 0u) == 2u);

    API(&c, "ShowWindow", dlg, 1u);

    printf("score dismiss: commands=%d subclass=%d pump=%d drained=%d timers=%d paints=%d\n",
           cmd_calls, sub_cmd_calls, pump_msgs, drained, timer_calls, paint_calls);
    fflush(stdout);
    assert(c.esp == STACK_VA);
    assert(cmd_calls == 1 && sub_cmd_calls == 1);
    assert(mem_r32(&c, FLAG_VA) == 1u);
    if (!drained) {
        fprintf(stderr, "score dismiss: nested message pump hit limit of %d messages\n", PUMP_LIMIT);
        return 1;
    }
    assert(pump_msgs < PUMP_LIMIT);
    assert(timer_calls > 0 && paint_calls > 0);
    assert(win32_dialog_is_dead_hwnd(dlg));
    assert(win32_dialog_is_dead_hwnd(button));
    assert(win32_dialog_is_dead_hwnd(stat));
    assert(destroyed == 1 && ncdestroyed == 1);
    assert(API(&c, "KillTimer", stat, 1u) == 0u);
    assert(API(&c, "KillTimer", dlg, 2u) == 0u);
    wait_ms(TIMER_MS + 2u);
    for (int i = 0; i < 2; ++i) {
        uint32_t h = 0u, m = 0u, w = 0u, l = 0u;
        assert(!win32_dialog_poll_synthetic_msg(0u, 0u, 0u, true, &h, &m, &w, &l));
    }
    unsetenv("RA2_AUTO_DISMISS_SCORE");
    free(c.mem);
    puts("SCORE DISMISS TEST PASSED");
    return 0;
}
