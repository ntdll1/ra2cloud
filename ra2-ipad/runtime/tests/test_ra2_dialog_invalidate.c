#define _GNU_SOURCE
/* InvalidateRect propagation from a parent dialog to child controls. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "win32_dialog.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BASE_VA    0x00400000u
#define TMPL_VA    0x00030000u
#define SCRATCH_VA 0x00020000u
#define STACK_VA   0x00080000u
#define PROC_VA    0x00401000u
#define RECT_VA    (SCRATCH_VA + 0x100u)
#define WS_CLIPCHILDREN 0x02000000u
#define VISIBLE_CHILD   0x50000000u

static CPU c;
static uint32_t painted[64];
static int npainted;

static uint32_t api(const char *sym, int n, const uint32_t *args) {
    uint32_t sp = c.esp;
    for (int i = n - 1; i >= 0; --i) push32(&c, args[i]);
    push32(&c, 0x22222222u);
    assert(win32_dialog_handle_user32(&c, sym, 0u));
    assert(c.eip == 0x22222222u && c.esp == sp);
    return c.eax;
}
#define API(sym, ...) api((sym), \
    (int)(sizeof((uint32_t[]){__VA_ARGS__}) / sizeof(uint32_t)), \
    (uint32_t[]){__VA_ARGS__})

static void proc(CPU *cpu) {
    uint32_t ret = mem_r32(cpu, cpu->esp);
    uint32_t hwnd = mem_r32(cpu, cpu->esp + 4u);
    uint32_t msg = mem_r32(cpu, cpu->esp + 8u);
    if (msg == 0x000Fu) {
        assert(npainted < 64);
        painted[npainted++] = hwnd;
        API("ValidateRect", hwnd, 0u);
    }
    cpu->esp += 20u;
    cpu->eax = 1u;
    cpu->eip = ret;
}

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
const ra2_fn_entry_t ra2_fn_table[] = { { PROC_VA, proc } };
const size_t ra2_fn_table_count = sizeof(ra2_fn_table) / sizeof(ra2_fn_table[0]);

static uint32_t make_dialog(uint32_t parent, uint32_t style) {
    memset(c.mem + TMPL_VA, 0, 64u);
    mem_w32(&c, TMPL_VA, style);
    mem_w16(&c, TMPL_VA + 10u, 10u);  /* x: 15 px */
    mem_w16(&c, TMPL_VA + 12u, 8u);   /* y: 13 px */
    mem_w16(&c, TMPL_VA + 14u, 400u);
    mem_w16(&c, TMPL_VA + 16u, 300u);
    uint32_t d = API("CreateDialogIndirectParamA", BASE_VA, TMPL_VA, parent, PROC_VA, 0u);
    assert(d);
    return d;
}

static uint32_t make_child(uint32_t parent, const char *cls, uint32_t id, uint32_t style,
                           int x, int y, int w, int h) {
    strcpy((char *)c.mem + SCRATCH_VA + 0x400u, cls);
    uint32_t a[12] = {0u, SCRATCH_VA + 0x400u, 0u, style, (uint32_t)x, (uint32_t)y,
                      (uint32_t)w, (uint32_t)h, parent, id, BASE_VA, 0u};
    uint32_t r = api("CreateWindowExA", 12, a);
    assert(r);
    API("SetWindowLongA", r, (uint32_t)-4, PROC_VA);
    return r;
}

static void pump(void) {
    for (int i = 0; i < 64; ++i) {
        uint32_t h = 0u, m = 0u, w = 0u, l = 0u;
        if (!win32_dialog_poll_synthetic_msg(0u, 0u, 0u, true, &h, &m, &w, &l)) return;
        API("SendMessageA", h, m, w, l);
    }
    assert(!"message pump did not drain");
}

static int paints(uint32_t h) {
    int n = 0;
    for (int i = 0; i < npainted; ++i) if (painted[i] == h) n++;
    return n;
}

static uint32_t update_rect(uint32_t h, int32_t out[4]) {
    uint32_t has = API("GetUpdateRect", h, RECT_VA, 0u);
    for (int i = 0; i < 4; ++i) out[i] = (int32_t)mem_r32(&c, RECT_VA + 4u * (uint32_t)i);
    return has;
}

static void expect_rect(uint32_t h, int32_t l, int32_t t, int32_t r, int32_t b) {
    int32_t got[4];
    assert(update_rect(h, got) == 1u);
    if (got[0] != l || got[1] != t || got[2] != r || got[3] != b) {
        fprintf(stderr, "hwnd=0x%x rect=(%d,%d,%d,%d), expected=(%d,%d,%d,%d)\n",
                h, got[0], got[1], got[2], got[3], l, t, r, b);
        assert(0);
    }
}

static void invalidate(uint32_t h, int32_t l, int32_t t, int32_t r, int32_t b) {
    int32_t v[4] = {l, t, r, b};
    for (int i = 0; i < 4; ++i) mem_w32(&c, RECT_VA + 0x20u + 4u * (uint32_t)i, (uint32_t)v[i]);
    API("InvalidateRect", h, RECT_VA + 0x20u, 1u);
}

static void clear_all(const uint32_t *hs, int n) {
    for (int i = 0; i < n; ++i) API("ValidateRect", hs[i], 0u);
    npainted = 0;
}

static void run(uint32_t clip) {
    win32_dialog_reset();
    npainted = 0;
    uint32_t d = make_dialog(0x00060001u, 0x40000000u | clip);
    uint32_t st = make_child(d, "Static", 0x69du, VISIBLE_CHILD, 20, 30, 100, 40);
    uint32_t lb = make_child(d, "ListBox", 0x100u, VISIBLE_CHILD, 200, 30, 100, 80);
    uint32_t hidden = make_child(d, "Static", 0x101u, 0x40000000u, 20, 30, 100, 40);
    uint32_t grand = make_child(st, "Static", 0x102u, VISIBLE_CHILD, 10, 5, 30, 20);
    uint32_t outside = make_child(d, "Static", 0x103u, VISIBLE_CHILD, 900, 900, 50, 50);
    uint32_t all[] = {d, st, lb, hidden, grand, outside};
    const int n = (int)(sizeof(all) / sizeof(all[0]));

    API("ShowWindow", d, 1u);
    pump(); /* Initial ShowWindow paints are independent of InvalidateRect. */
    clear_all(all, n);

    API("InvalidateRect", d, 0u, 1u);
    pump();
    assert(paints(d) == 1);
    assert(paints(hidden) == 0);
    assert(paints(outside) == 0);
    if (clip) {
        assert(paints(st) == 0 && paints(lb) == 0 && paints(grand) == 0);
        int32_t r[4];
        assert(!update_rect(st, r) && !update_rect(lb, r));
    } else {
        assert(paints(st) == 1 && paints(lb) == 1 && paints(grand) == 1);
    }

    /* Explicitly invalidating a child still works in either mode. */
    clear_all(all, n);
    API("InvalidateRect", st, 0u, 1u);
    API("UpdateWindow", st);
    assert(paints(st) == 1);

    clear_all(all, n);
    /* Partial rectangle: parent (25,32)-(60,50) -> child (5,2)-(40,20). */
    invalidate(d, 25, 32, 60, 50);
    if (clip) {
        int32_t r[4];
        assert(!update_rect(st, r) && !update_rect(grand, r));
    } else {
        expect_rect(st, 5, 2, 40, 20);
        expect_rect(grand, 0, 0, 30, 15);

        /* UpdateWindow paints only the specified window; children stay queued. */
        API("UpdateWindow", d);
        assert(paints(d) == 1 && paints(st) == 0);
        API("UpdateWindow", st);
        assert(paints(st) == 1);
        pump();
        assert(paints(st) == 1 && paints(grand) == 1 && paints(lb) == 0);
    }
    pump();

    clear_all(all, n);
    invalidate(d, 120, 30, 200, 70); /* touches adjacent edges, no intersection */
    pump();
    assert(paints(st) == 0 && paints(lb) == 0);

    if (!clip) {
        /* A child with WS_CLIPCHILDREN repaints itself but stops recursion. */
        clear_all(all, n);
        API("SetWindowLongA", st, (uint32_t)-16, VISIBLE_CHILD | WS_CLIPCHILDREN);
        API("InvalidateRect", d, 0u, 1u);
        expect_rect(st, 0, 0, 100, 40);
        pump();
        assert(paints(st) == 1 && paints(lb) == 1 && paints(grand) == 0);
    }

    API("DestroyWindow", d);
    printf("invalidate: WS_CLIPCHILDREN=%s passed\n", clip ? "on" : "off");
}

int main(void) {
    alarm(20);
    c.mem = calloc(1, 0x00500000u);
    assert(c.mem);
    c.esp = STACK_VA;
    unsetenv("RA2_AUTO_DISMISS_SCORE");
    ra2_dispatch_init();
    run(0u);
    run(WS_CLIPCHILDREN);
    free(c.mem);
    puts("DIALOG INVALIDATE TEST PASSED");
    return 0;
}
