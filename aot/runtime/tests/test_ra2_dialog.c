#define _GNU_SOURCE
/* Unit test for Win32 PE .rsrc resource lookup and modeless dialog/child-window APIs. */
#include "cpu_state.h"
#include "mem.h"
#include "cpu_state.h"
#include "win32_shim.h"
#include "win32_dialog.h"

#include <assert.h>
#include <stdio.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>

#define BASE_VA      0x00400000u
#define RSRC_RVA     0x00010000u
#define RSRC_VA      (BASE_VA + RSRC_RVA)
#define SCRATCH_VA   0x00020000u
#define STACK_VA     0x00080000u
#define DLGPROC_VA   0x00401000u
#define ENUMCB_VA    0x00401100u
#define SUBPROC_VA   0x00401200u
#define CHKPROC_VA   0x00401300u
#define DROPPROC_VA  0x00401400u

static uint32_t g_last_dlg_hwnd = 0;
static int g_initdlg_calls = 0;
static uint32_t g_initdlg_lparam = 0;
static int g_cmd_calls = 0;
static uint32_t g_last_cmd_wp = 0;
static uint32_t g_last_cmd_lp = 0;
static int g_destroy_calls = 0;
static uint32_t g_paint_calls = 0;
static int g_ncdestroy_calls = 0;
typedef struct { uint32_t hwnd; uint32_t msg; } dlog_t;
static dlog_t g_dlog[16];
static int g_dlog_n = 0;
static void dlog_push(uint32_t h, uint32_t m) {
    if (g_dlog_n < 16) { g_dlog[g_dlog_n].hwnd = h; g_dlog[g_dlog_n].msg = m; g_dlog_n++; }
}
static int g_enum_count = 0;
static uint32_t g_enum_hwnds[16];
static int g_subproc_calls = 0;
static uint32_t g_prev_btn_proc = 0;

static void fake_dlgproc(CPU *c) {
    uint32_t ret  = mem_r32(c, c->esp);
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t msg  = mem_r32(c, c->esp + 8u);
    uint32_t wp   = mem_r32(c, c->esp + 12u);
    uint32_t lp   = mem_r32(c, c->esp + 16u);
    g_last_dlg_hwnd = hwnd;
    if (msg == 0x0110u /* WM_INITDIALOG */) { g_initdlg_calls++; g_initdlg_lparam = lp; }
    if (msg == 0x0111u /* WM_COMMAND */)    { g_cmd_calls++; g_last_cmd_wp = wp; g_last_cmd_lp = lp; }
    if (msg == 0x000Fu /* WM_PAINT */)      { g_paint_calls++; }
    if (msg == 0x0002u /* WM_DESTROY */)    { g_destroy_calls++; dlog_push(hwnd, msg); }
    if (msg == 0x0082u /* WM_NCDESTROY */)  { g_ncdestroy_calls++; dlog_push(hwnd, msg); }
    c->esp += 20u;
    c->eax = 1u;
    c->eip = ret;
}

static void fake_enumcb(CPU *c) {
    uint32_t ret  = mem_r32(c, c->esp);
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t lp   = mem_r32(c, c->esp + 8u);
    assert(lp == 0xCAFEu);
    if (g_enum_count < 16) g_enum_hwnds[g_enum_count++] = hwnd;
    c->esp += 12u;
    c->eax = 1u;
    c->eip = ret;
}

static void fake_subproc(CPU *c) {
    uint32_t ret  = mem_r32(c, c->esp);
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t msg  = mem_r32(c, c->esp + 8u);
    uint32_t wp   = mem_r32(c, c->esp + 12u);
    uint32_t lp   = mem_r32(c, c->esp + 16u);
    g_subproc_calls++;
    if (msg == 0x0002u || msg == 0x0082u) dlog_push(hwnd, msg);
    /* Forward to previous button proc via CallWindowProcA */
    push32(c, lp);
    push32(c, wp);
    push32(c, msg);
    push32(c, hwnd);
    push32(c, g_prev_btn_proc);
    push32(c, 0xDEADBEEFu);
    assert(win32_dialog_handle_user32(c, "CallWindowProcA", 0u));
    uint32_t res = c->eax;
    c->esp += 20u;
    c->eax = res;
    c->eip = ret;
}

/* Mimics game checkbox proc 0x6163a0: notifies the parent on press, then forwards. */
static uint32_t g_chk_parent = 0;
static int g_chk_swallow_down = 0;
static void fake_chkproc(CPU *c) {
    uint32_t ret  = mem_r32(c, c->esp);
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t msg  = mem_r32(c, c->esp + 8u);
    uint32_t wp   = mem_r32(c, c->esp + 12u);
    uint32_t lp   = mem_r32(c, c->esp + 16u);
    uint32_t res = 0u;
    if (msg == 0x0201u) {
        push32(c, hwnd); push32(c, 1670u); push32(c, 0x0111u); push32(c, g_chk_parent);
        push32(c, 0xDEADBEEFu);
        assert(win32_dialog_handle_user32(c, "SendMessageA", 0u));
    }
    if (!(msg == 0x0201u && g_chk_swallow_down)) {
        push32(c, lp); push32(c, wp); push32(c, msg); push32(c, hwnd); push32(c, g_prev_btn_proc);
        push32(c, 0xDEADBEEFu);
        assert(win32_dialog_handle_user32(c, "CallWindowProcA", 0u));
        res = c->eax;
    }
    c->esp += 20u;
    c->eax = res;
    c->eip = ret;
}

static int g_drop_nccreate = 0;
static int g_drop_create = 0;
static uint32_t g_drop_create_param = 0;
static int g_drop_create_fail = 0;
static int g_drop_lbuttondown = 0;
static int g_drop_destroy = 0;
static int g_drop_ncdestroy = 0;

static void fake_dropproc(CPU *c) {
    uint32_t ret  = mem_r32(c, c->esp);
    uint32_t hwnd = mem_r32(c, c->esp + 4u);
    uint32_t msg  = mem_r32(c, c->esp + 8u);
    uint32_t wp   = mem_r32(c, c->esp + 12u);
    uint32_t lp   = mem_r32(c, c->esp + 16u);
    (void)hwnd; (void)wp;
    uint32_t res = 0u;
    if (msg == 0x0081u /* WM_NCCREATE */) { g_drop_nccreate++; res = 1u; }
    else if (msg == 0x0001u /* WM_CREATE */) {
        g_drop_create++;
        if (lp) g_drop_create_param = mem_r32(c, lp);
        res = g_drop_create_fail ? 0xFFFFFFFFu : 0u;
    } else if (msg == 0x0201u /* WM_LBUTTONDOWN */) { g_drop_lbuttondown++; res = 0u; }
    else if (msg == 0x0002u /* WM_DESTROY */) { g_drop_destroy++; res = 0u; }
    else if (msg == 0x0082u /* WM_NCDESTROY */) { g_drop_ncdestroy++; res = 0u; }
    c->esp += 20u;
    c->eax = res;
    c->eip = ret;
}

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
const ra2_fn_entry_t ra2_fn_table[] = {
    { DLGPROC_VA,  fake_dlgproc  },
    { ENUMCB_VA,   fake_enumcb   },
    { SUBPROC_VA,  fake_subproc  },
    { CHKPROC_VA,  fake_chkproc  },
    { DROPPROC_VA, fake_dropproc },
};
const size_t ra2_fn_table_count = sizeof(ra2_fn_table) / sizeof(ra2_fn_table[0]);

static uint32_t call_k32(CPU *c, const char *sym, int n, const uint32_t *args) {
    for (int i = n - 1; i >= 0; --i) push32(c, args[i]);
    push32(c, 0x11111111u);
    assert(win32_dialog_handle_kernel32(c, sym));
    assert(c->eip == 0x11111111u);
    return c->eax;
}

static uint32_t call_u32(CPU *c, const char *sym, int n, const uint32_t *args) {
    for (int i = n - 1; i >= 0; --i) push32(c, args[i]);
    push32(c, 0x22222222u);
    assert(win32_dialog_handle_user32(c, sym, 0u));
    assert(c->eip == 0x22222222u);
    return c->eax;
}

static uint32_t write_u16_str(CPU *c, uint32_t va, const char *s) {
    while (*s) { mem_w16(c, va, (uint16_t)(unsigned char)*s++); va += 2u; }
    mem_w16(c, va, 0u);
    return va + 2u;
}

/* Build a minimal synthetic PE header + .rsrc directory with:
 *   RT_DIALOG (5) -> ID 181 (STD, 1 Button + 1 Static, 533x369 DLU)
 *                 -> ID 264 (EX,  1 Button, 533x369 DLU) */
static void build_synthetic_pe(CPU *c) {
    mem_w16(c, BASE_VA + 0x00u, 0x5A4Du); /* MZ */
    mem_w32(c, BASE_VA + 0x3Cu, 0x80u);   /* e_lfanew */
    mem_w32(c, BASE_VA + 0x80u, 0x00004550u); /* PE\0\0 */
    mem_w32(c, BASE_VA + 0x80u + 24u + 112u, RSRC_RVA);
    mem_w32(c, BASE_VA + 0x80u + 24u + 116u, 0x2000u);

    /* Root dir @ RSRC_VA + 0x000: 1 ID entry (type=5 -> dir @ +0x100) */
    mem_w16(c, RSRC_VA + 0x00Eu, 1u);
    mem_w32(c, RSRC_VA + 0x010u, 5u);
    mem_w32(c, RSRC_VA + 0x014u, 0x80000100u);

    /* Type=5 dir @ +0x100: 2 ID entries (181 -> +0x200, 264 -> +0x280) */
    mem_w16(c, RSRC_VA + 0x10Eu, 2u);
    mem_w32(c, RSRC_VA + 0x110u, 181u);
    mem_w32(c, RSRC_VA + 0x114u, 0x80000200u);
    mem_w32(c, RSRC_VA + 0x118u, 264u);
    mem_w32(c, RSRC_VA + 0x11Cu, 0x80000280u);

    /* Lang dir for 181 @ +0x200 -> data entry @ +0x300 -> payload @ +0x400 */
    mem_w16(c, RSRC_VA + 0x20Eu, 1u);
    mem_w32(c, RSRC_VA + 0x210u, 0x0409u);
    mem_w32(c, RSRC_VA + 0x214u, 0x00000300u);
    mem_w32(c, RSRC_VA + 0x300u, RSRC_RVA + 0x400u);
    mem_w32(c, RSRC_VA + 0x304u, 0x200u);

    /* Lang dir for 264 @ +0x280 -> data entry @ +0x320 -> payload @ +0x600 */
    mem_w16(c, RSRC_VA + 0x28Eu, 1u);
    mem_w32(c, RSRC_VA + 0x290u, 0x0409u);
    mem_w32(c, RSRC_VA + 0x294u, 0x00000320u);
    mem_w32(c, RSRC_VA + 0x320u, RSRC_RVA + 0x600u);
    mem_w32(c, RSRC_VA + 0x324u, 0x200u);

    /* STD DLGTEMPLATE for ID 181 @ RSRC_VA + 0x400 */
    uint32_t p = RSRC_VA + 0x400u;
    mem_w32(c, p + 0u,  0x40000040u); /* DS_SETFONT */
    mem_w32(c, p + 4u,  0u);
    mem_w16(c, p + 8u,  2u);          /* 2 items */
    mem_w16(c, p + 10u, 0u); mem_w16(c, p + 12u, 0u);
    mem_w16(c, p + 14u, 533u); mem_w16(c, p + 16u, 369u);
    p += 18u;
    mem_w16(c, p, 0u); p += 2u; /* menu */
    mem_w16(c, p, 0u); p += 2u; /* class */
    p = write_u16_str(c, p, "Options");
    mem_w16(c, p, 8u); p += 2u; /* font pt */
    p = write_u16_str(c, p, "MS Sans Serif");

    /* Item 0: Button id=1670 (GUI:ResumeMission) at (400, 320, 100, 20) DLU */
    p = (p + 3u) & ~3u;
    mem_w32(c, p + 0u, 0x5001000Bu); /* WS_CHILD|WS_VISIBLE|WS_TABSTOP|BS_OWNERDRAW */
    mem_w32(c, p + 4u, 0u);
    mem_w16(c, p + 8u,  400u); mem_w16(c, p + 10u, 320u);
    mem_w16(c, p + 12u, 100u); mem_w16(c, p + 14u, 20u);
    mem_w16(c, p + 16u, 1670u);
    p += 18u;
    mem_w16(c, p, 0xFFFFu); mem_w16(c, p + 2u, 0x0080u); p += 4u; /* Button */
    p = write_u16_str(c, p, "GUI:ResumeMission");
    mem_w16(c, p, 0u); p += 2u;

    /* Item 1: Static id=1684 at (10, 10, 100, 10) DLU */
    p = (p + 3u) & ~3u;
    mem_w32(c, p + 0u, 0x50020001u);
    mem_w32(c, p + 4u, 0u);
    mem_w16(c, p + 8u,  10u);  mem_w16(c, p + 10u, 10u);
    mem_w16(c, p + 12u, 100u); mem_w16(c, p + 14u, 10u);
    mem_w16(c, p + 16u, 1684u);
    p += 18u;
    mem_w16(c, p, 0xFFFFu); mem_w16(c, p + 2u, 0x0082u); p += 4u; /* Static */
    p = write_u16_str(c, p, "GUI:GameOptions");
    mem_w16(c, p, 0u); p += 2u;

    /* EX DLGTEMPLATEEX for ID 264 @ RSRC_VA + 0x600 */
    p = RSRC_VA + 0x600u;
    mem_w16(c, p + 0u, 1u); mem_w16(c, p + 2u, 0xFFFFu); /* DLGTEMPLATEEX */
    mem_w32(c, p + 4u, 0u); mem_w32(c, p + 8u, 0u);
    mem_w32(c, p + 12u, 0x40000040u);
    mem_w16(c, p + 16u, 1u); /* 1 item */
    mem_w16(c, p + 18u, 0u); mem_w16(c, p + 20u, 0u);
    mem_w16(c, p + 22u, 533u); mem_w16(c, p + 24u, 369u);
    p += 26u;
    mem_w16(c, p, 0u); p += 2u; /* menu */
    mem_w16(c, p, 0u); p += 2u; /* class */
    mem_w16(c, p, 0u); p += 2u; /* title */
    mem_w16(c, p, 8u); mem_w16(c, p + 2u, 400u); mem_w16(c, p + 4u, 0u); p += 6u;
    p = write_u16_str(c, p, "MS Sans Serif");
    p = (p + 3u) & ~3u;
    mem_w32(c, p + 0u, 0u); mem_w32(c, p + 4u, 0u);
    mem_w32(c, p + 8u, 0x5000000Bu);
    mem_w16(c, p + 12u, 425u); mem_w16(c, p + 14u, 326u);
    mem_w16(c, p + 16u, 108u); mem_w16(c, p + 18u, 23u);
    mem_w32(c, p + 20u, 1745u);
    p += 24u;
    mem_w16(c, p, 0xFFFFu); mem_w16(c, p + 2u, 0x0080u); p += 4u;
    p = write_u16_str(c, p, "GUI:Continue");
    mem_w16(c, p, 0u);
}


static uint32_t send4(CPU *c, uint32_t h, uint32_t m, uint32_t wp, uint32_t lp) {
    uint32_t a[4] = { h, m, wp, lp };
    return call_u32(c, "SendMessageA", 4, a);
}

/* Template class names are reported with their registered spelling. */
static void test_common_control_classes(CPU *c) {
    static const char *const tmpl_names[] = { "MSCTLS_TRACKBAR32", "MSCTLS_HOTKEY32", "MSCTLS_PROGRESS32", "MyCustom" };
    static const char *const want[] = { "msctls_trackbar32", "msctls_hotkey32", "msctls_progress32", "MyCustom" };
    uint32_t t = SCRATCH_VA + 0x1000u;
    memset(c->mem + t, 0, 0x400);
    mem_w32(c, t, 0x40000000u);
    mem_w16(c, t + 8u, 4u);
    mem_w16(c, t + 14u, 533u); mem_w16(c, t + 16u, 369u);
    uint32_t p = t + 24u;
    for (uint32_t i = 0; i < 4u; ++i) {
        p = (p + 3u) & ~3u;
        mem_w32(c, p, 0x50000000u);
        mem_w16(c, p + 8u, 10u); mem_w16(c, p + 10u, (uint16_t)(10u + 30u * i));
        mem_w16(c, p + 12u, 100u); mem_w16(c, p + 14u, 20u);
        mem_w16(c, p + 16u, (uint16_t)(100u + i));
        p = write_u16_str(c, p + 18u, tmpl_names[i]);
        p = write_u16_str(c, p, "Slider1");
        mem_w16(c, p, 0u); p += 2u;
    }
    uint32_t cd[5] = { BASE_VA, t, 0x00060001u, DLGPROC_VA, 0u };
    uint32_t dlg = call_u32(c, "CreateDialogIndirectParamA", 5, cd);
    assert(dlg != 0u);
    uint32_t buf = SCRATCH_VA + 0x1800u, ctl[4];
    for (uint32_t i = 0; i < 4u; ++i) {
        uint32_t gi[2] = { dlg, 100u + i };
        ctl[i] = call_u32(c, "GetDlgItem", 2, gi);
        assert(ctl[i] != 0u);
        uint32_t gc[3] = { ctl[i], buf, 64u };
        call_u32(c, "GetClassNameA", 3, gc);
        assert(strcmp((const char *)(c->mem + buf), want[i]) == 0);
    }
    /* Game trackbar proc 0x61d950 divides by max - min read from the default proc. */
    assert(send4(c, ctl[0], 0x0401u, 0u, 0u) == 0u);
    assert(send4(c, ctl[0], 0x0402u, 0u, 0u) == 100u);
    send4(c, ctl[0], 0x0406u, 1u, (6u << 16) | 1u);
    send4(c, ctl[0], 0x0405u, 1u, 9u);
    assert(send4(c, ctl[0], 0x0401u, 0u, 0u) == 1u);
    assert(send4(c, ctl[0], 0x0402u, 0u, 0u) == 6u);
    assert(send4(c, ctl[0], 0x0400u, 0u, 0u) == 6u);
    assert(send4(c, ctl[1], 0x0402u, 0u, 0u) == 0u); /* HKM_GETHOTKEY stays 0 */

    strcpy((char *)(c->mem + buf), "MSCTLS_TRACKBAR32");
    uint32_t cw[12] = { 0u, buf, 0u, 0x50000000u, 0u, 0u, 50u, 20u, dlg, 200u, BASE_VA, 0u };
    uint32_t h2 = call_u32(c, "CreateWindowExA", 12, cw);
    uint32_t gc2[3] = { h2, buf + 0x100u, 64u };
    call_u32(c, "GetClassNameA", 3, gc2);
    assert(strcmp((const char *)(c->mem + buf + 0x100u), "msctls_trackbar32") == 0);
    assert(send4(c, h2, 0x0402u, 0u, 0u) == 100u);
    /* TBM_SETRANGEMIN / TBM_SETRANGEMAX / clamping */
    send4(c, h2, 0x0407u /* TBM_SETRANGEMIN */, 1u, 10u);
    send4(c, h2, 0x0408u /* TBM_SETRANGEMAX */, 1u, 20u);
    assert(send4(c, h2, 0x0400u /* TBM_GETPOS */, 0u, 0u) == 10u);
    send4(c, h2, 0x0405u /* TBM_SETPOS */, 1u, 15u);
    assert(send4(c, h2, 0x0400u, 0u, 0u) == 15u);
    send4(c, h2, 0x0405u, 1u, 5u);
    assert(send4(c, h2, 0x0400u, 0u, 0u) == 10u);
    send4(c, h2, 0x0405u, 1u, 99u);
    assert(send4(c, h2, 0x0400u, 0u, 0u) == 20u);
    call_u32(c, "DestroyWindow", 1, &dlg);
}

static void test_combobox_and_dropdown(CPU *c) {
    uint32_t scratch = SCRATCH_VA + 0x2000u;
    uint32_t cls_cb = scratch + 0x00u;
    uint32_t s1     = scratch + 0x40u;
    uint32_t s2     = scratch + 0x80u;
    uint32_t s3     = scratch + 0xC0u;
    uint32_t s4     = scratch + 0x100u;
    uint32_t out    = scratch + 0x140u;
    strcpy((char *)(c->mem + cls_cb), "COMBOBOX");
    strcpy((char *)(c->mem + s1), "800x600");
    strcpy((char *)(c->mem + s2), "1024x768");
    strcpy((char *)(c->mem + s3), "640x480");
    strcpy((char *)(c->mem + s4), "1024");

    /* Create a host dialog to test ComboBox + ComboDropWin popup interaction */
    uint32_t t = scratch + 0x200u;
    memset(c->mem + t, 0, 0x200);
    mem_w32(c, t, 0x40000000u);
    mem_w16(c, t + 8u, 1u);
    mem_w16(c, t + 14u, 400u); mem_w16(c, t + 16u, 300u);
    uint32_t p = (t + 24u + 3u) & ~3u;
    mem_w32(c, p, 0x50010003u /* WS_CHILD|WS_VISIBLE|WS_TABSTOP|BS_AUTOCHECKBOX */);
    mem_w16(c, p + 8u, 10u); mem_w16(c, p + 10u, 10u);
    mem_w16(c, p + 12u, 80u); mem_w16(c, p + 14u, 20u);
    mem_w16(c, p + 16u, 301u);
    p = write_u16_str(c, p + 18u, "Button");
    p = write_u16_str(c, p, "Opt1");
    mem_w16(c, p, 0u);

    uint32_t cd[5] = { BASE_VA, t, 0x00060001u, DLGPROC_VA, 0u };
    uint32_t dlg = call_u32(c, "CreateDialogIndirectParamA", 5, cd);
    assert(dlg != 0u);
    uint32_t swd[2] = { dlg, 1u };
    call_u32(c, "ShowWindow", 2, swd);

    /* 1) Unsorted ComboBox item storage */
    uint32_t cw[12] = { 0u, cls_cb, 0u, 0x50010003u /* WS_CHILD|WS_VISIBLE|WS_TABSTOP|CBS_DROPDOWNLIST */,
                        20u, 40u, 160u, 24u, dlg, 302u, BASE_VA, 0u };
    uint32_t hcb = call_u32(c, "CreateWindowExA", 12, cw);
    assert(hcb != 0u && hcb != 0x00060001u);

    /* Empty defaults: nonzero item height (prevents DIV0), CB_ERR for cursel/delete/get */
    assert(send4(c, hcb, 0x0146u /* CB_GETCOUNT */, 0u, 0u) == 0u);
    assert(send4(c, hcb, 0x0147u /* CB_GETCURSEL */, 0u, 0u) == 0xFFFFFFFFu);
    assert(send4(c, hcb, 0x0154u /* CB_GETITEMHEIGHT */, 0u, 0u) > 0u);
    assert(send4(c, hcb, 0x0154u /* CB_GETITEMHEIGHT */, 0xFFFFFFFFu, 0u) > 0u);
    assert(send4(c, hcb, 0x0153u /* CB_SETITEMHEIGHT */, 0u, 0u) == 0xFFFFFFFFu);
    assert(send4(c, hcb, 0x0154u /* CB_GETITEMHEIGHT */, 0u, 0u) > 0u);
    assert(send4(c, hcb, 0x0144u /* CB_DELETESTRING */, 0u, 0u) == 0xFFFFFFFFu);
    assert(send4(c, hcb, 0x0149u /* CB_GETLBTEXTLEN */, 0u, 0u) == 0xFFFFFFFFu);
    assert(send4(c, hcb, 0x0150u /* CB_GETITEMDATA */, 0u, 0u) == 0xFFFFFFFFu);
    assert(send4(c, hcb, 0x0157u /* CB_GETDROPPEDSTATE */, 0u, 0u) == 0u);

    /* Add / insert / read / item data */
    assert(send4(c, hcb, 0x0143u /* CB_ADDSTRING */, 0u, s1) == 0u);
    assert(send4(c, hcb, 0x0143u /* CB_ADDSTRING */, 0u, s2) == 1u);
    assert(send4(c, hcb, 0x014Au /* CB_INSERTSTRING */, 0u, s3) == 0u); /* [640x480, 800x600, 1024x768] */
    assert(send4(c, hcb, 0x014Au /* CB_INSERTSTRING */, 99u, s1) == 0xFFFFFFFFu);
    assert(send4(c, hcb, 0x0146u /* CB_GETCOUNT */, 0u, 0u) == 3u);
    assert(send4(c, hcb, 0x0149u /* CB_GETLBTEXTLEN */, 2u, 0u) == 8u);
    assert(send4(c, hcb, 0x0148u /* CB_GETLBTEXT */, 2u, out) == 8u);
    assert(strcmp((const char *)(c->mem + out), "1024x768") == 0);
    assert(send4(c, hcb, 0x0151u /* CB_SETITEMDATA */, 1u, 0xCAFEBABEu) == 0u);
    assert(send4(c, hcb, 0x0150u /* CB_GETITEMDATA */, 1u, 0u) == 0xCAFEBABEu);

    /* Selection, WM_GETTEXT sync, FindString / FindStringExact / SelectString */
    assert(send4(c, hcb, 0x014Eu /* CB_SETCURSEL */, 1u, 0u) == 1u);
    assert(send4(c, hcb, 0x0147u /* CB_GETCURSEL */, 0u, 0u) == 1u);
    assert(send4(c, hcb, 0x000Du /* WM_GETTEXT */, 64u, out) == 7u);
    assert(strcmp((const char *)(c->mem + out), "800x600") == 0);
    assert(send4(c, hcb, 0x014Cu /* CB_FINDSTRING */, 0xFFFFFFFFu, s4) == 2u);
    assert(send4(c, hcb, 0x0158u /* CB_FINDSTRINGEXACT */, 0xFFFFFFFFu, s4) == 0xFFFFFFFFu);
    assert(send4(c, hcb, 0x0158u /* CB_FINDSTRINGEXACT */, 0xFFFFFFFFu, s2) == 2u);
    assert(send4(c, hcb, 0x014Du /* CB_SELECTSTRING */, 0xFFFFFFFFu, s4) == 2u);
    assert(send4(c, hcb, 0x0147u /* CB_GETCURSEL */, 0u, 0u) == 2u);
    assert(send4(c, hcb, 0x000Du /* WM_GETTEXT */, 64u, out) == 8u);
    assert(strcmp((const char *)(c->mem + out), "1024x768") == 0);

    /* Dropdown state, rect, height, extended UI, top index, dropped width */
    assert(send4(c, hcb, 0x014Fu /* CB_SHOWDROPDOWN */, 1u, 0u) == 1u);
    assert(send4(c, hcb, 0x0157u /* CB_GETDROPPEDSTATE */, 0u, 0u) == 1u);
    assert(send4(c, hcb, 0x014Fu /* CB_SHOWDROPDOWN */, 0u, 0u) == 1u);
    assert(send4(c, hcb, 0x0157u /* CB_GETDROPPEDSTATE */, 0u, 0u) == 0u);
    assert(send4(c, hcb, 0x0152u /* CB_GETDROPPEDCONTROLRECT */, 0u, out) == 1u);
    assert((int32_t)mem_r32(c, out + 8u) - (int32_t)mem_r32(c, out + 0u) == 160);
    assert(send4(c, hcb, 0x0153u /* CB_SETITEMHEIGHT */, 0u, 18u) == 0u);
    assert(send4(c, hcb, 0x0154u /* CB_GETITEMHEIGHT */, 0u, 0u) == 18u);
    assert(send4(c, hcb, 0x0155u /* CB_SETEXTENDEDUI */, 1u, 0u) == 0u);
    assert(send4(c, hcb, 0x0156u /* CB_GETEXTENDEDUI */, 0u, 0u) == 1u);
    assert(send4(c, hcb, 0x015Cu /* CB_SETTOPINDEX */, 1u, 0u) == 0u);
    assert(send4(c, hcb, 0x015Bu /* CB_GETTOPINDEX */, 0u, 0u) == 1u);
    assert(send4(c, hcb, 0x0160u /* CB_SETDROPPEDWIDTH */, 220u, 0u) == 220u);
    assert(send4(c, hcb, 0x015Fu /* CB_GETDROPPEDWIDTH */, 0u, 0u) == 220u);

    /* Delete adjusts cursel; deleting all items terminates cleanly */
    assert(send4(c, hcb, 0x0144u /* CB_DELETESTRING */, 0u, 0u) == 2u); /* cursel 2 -> 1 */
    assert(send4(c, hcb, 0x0147u /* CB_GETCURSEL */, 0u, 0u) == 1u);
    assert(send4(c, hcb, 0x0150u /* CB_GETITEMDATA */, 0u, 0u) == 0xCAFEBABEu);
    uint32_t del_guard = 0u;
    while (send4(c, hcb, 0x0144u /* CB_DELETESTRING */, 0u, 0u) != 0xFFFFFFFFu) {
        assert(++del_guard < 16u);
    }
    assert(send4(c, hcb, 0x0146u /* CB_GETCOUNT */, 0u, 0u) == 0u);
    assert(send4(c, hcb, 0x0147u /* CB_GETCURSEL */, 0u, 0u) == 0xFFFFFFFFu);

    /* ResetContent */
    assert(send4(c, hcb, 0x0143u, 0u, s1) == 0u);
    assert(send4(c, hcb, 0x014Eu, 0u, 0u) == 0u);
    assert(send4(c, hcb, 0x014Bu /* CB_RESETCONTENT */, 0u, 0u) == 0u);
    assert(send4(c, hcb, 0x0146u, 0u, 0u) == 0u);
    assert(send4(c, hcb, 0x0147u, 0u, 0u) == 0xFFFFFFFFu);

    /* 2) Owner-drawn ComboBox without CBS_HASSTRINGS stores opaque 32-bit lParam safely */
    uint32_t cw_od[12] = { 0u, cls_cb, 0u, 0x50000013u /* WS_CHILD|WS_VISIBLE|CBS_OWNERDRAWFIXED|CBS_DROPDOWNLIST */,
                           20u, 80u, 160u, 24u, dlg, 303u, BASE_VA, 0u };
    uint32_t hod = call_u32(c, "CreateWindowExA", 12, cw_od);
    assert(hod != 0u);
    assert(send4(c, hod, 0x0143u, 0u, 42u) == 0u); /* small integer, NOT a string pointer */
    assert(send4(c, hod, 0x0149u, 0u, 0u) == 4u);
    assert(send4(c, hod, 0x0148u, 0u, out) == 4u);
    assert(mem_r32(c, out) == 42u);
    assert(send4(c, hod, 0x0150u, 0u, 0u) == 42u);

    /* 3) ComboDropWin top-level WS_POPUP with parent==0: must NOT return main window 0x00060001 */
    uint32_t wc_va = scratch + 0x440u, nm_va = scratch + 0x480u;
    strcpy((char *)(c->mem + nm_va), "ComboDropWin");
    mem_w32(c, wc_va + 4u, DROPPROC_VA);
    mem_w32(c, wc_va + 36u, nm_va);
    push32(c, wc_va);
    push32(c, 0x11111111u);
    assert(win32_dialog_handle_user32(c, "RegisterClassA", 0x00501000u));
    uint32_t drop_atom = c->eax;
    assert(drop_atom >= 0xC002u);

    g_drop_nccreate = g_drop_create = g_drop_lbuttondown = g_drop_destroy = g_drop_ncdestroy = 0;
    g_drop_create_param = 0u;
    g_drop_create_fail = 0;
    uint32_t cw_drop[12] = { 0x00000008u /* WS_EX_TOPMOST */, nm_va, 0u,
                             0x90000000u /* WS_POPUP|WS_VISIBLE */,
                             120u, 140u, 160u, 96u, 0u /* parent == NULL */, 0u, BASE_VA, 0x13572468u };
    uint32_t hdrop = call_u32(c, "CreateWindowExA", 12, cw_drop);
    assert(hdrop != 0u && hdrop != 0x00060001u);
    assert(win32_dialog_is_managed_hwnd(hdrop));
    assert(g_drop_nccreate == 1 && g_drop_create == 1 && g_drop_create_param == 0x13572468u);

    /* Popup uses screen coordinates directly and receives WindowFromPoint + IsDialogMessageA clicks */
    uint32_t r_drop[2] = { hdrop, out };
    call_u32(c, "GetWindowRect", 2, r_drop);
    assert(mem_r32(c, out + 0u) == 120u && mem_r32(c, out + 4u) == 140u &&
           mem_r32(c, out + 8u) == 280u && mem_r32(c, out + 12u) == 236u);
    uint32_t wfp_a[2] = { 150u, 160u };
    assert(call_u32(c, "WindowFromPoint", 2, wfp_a) == hdrop);
    uint32_t mva = scratch + 0x4C0u;
    mem_w32(c, mva + 0u, 0x00060001u);
    mem_w32(c, mva + 4u, 0x0201u /* WM_LBUTTONDOWN */);
    mem_w32(c, mva + 8u, 0u);
    mem_w32(c, mva + 12u, (160u << 16) | 150u);
    mem_w32(c, mva + 20u, 150u);
    mem_w32(c, mva + 24u, 160u);
    uint32_t idm_a[2] = { dlg, mva };
    assert(call_u32(c, "IsDialogMessageA", 2, idm_a) == 1u);
    assert(g_drop_lbuttondown == 1);

    /* Destroying ComboDropWin runs WM_DESTROY/WM_NCDESTROY on popup only; dialog stays alive */
    assert(call_u32(c, "DestroyWindow", 1, &hdrop) == 1u);
    assert(g_drop_destroy == 1 && g_drop_ncdestroy == 1);
    assert(!win32_dialog_is_managed_hwnd(hdrop));
    assert(win32_dialog_is_managed_hwnd(dlg));

    /* Creating via class atom when WM_CREATE returns -1 aborts cleanly */
    g_drop_create_fail = 1;
    uint32_t cw_atom[12] = { 0u, drop_atom, 0u, 0x80000000u, 10u, 10u, 50u, 50u, 0u, 0u, BASE_VA, 0u };
    assert(call_u32(c, "CreateWindowExA", 12, cw_atom) == 0u);
    g_drop_create_fail = 0;

    /* 4) Additional dialog/dropdown USER32 APIs (must not hit unimplemented IAT) */
    uint32_t chk_a[3] = { dlg, 301u, 1u };
    assert(call_u32(c, "CheckDlgButton", 3, chk_a) == 1u);
    uint32_t ichk_a[2] = { dlg, 301u };
    assert(call_u32(c, "IsDlgButtonChecked", 2, ichk_a) == 1u);
    uint32_t bp_a[2] = { dlg, out };
    assert(call_u32(c, "BeginPaint", 2, bp_a) == 0x00070001u);
    assert(call_u32(c, "EndPaint", 2, bp_a) == 1u);
    uint32_t gdc_a[1] = { dlg };
    uint32_t hdc = call_u32(c, "GetDC", 1, gdc_a);
    assert(hdc == 0x00070001u);
    uint32_t rdc_a[2] = { dlg, hdc };
    assert(call_u32(c, "ReleaseDC", 2, rdc_a) == 1u);
    uint32_t rw_a[4] = { dlg, 0u, 0u, 0x0105u };
    assert(call_u32(c, "RedrawWindow", 4, rw_a) == 1u);
    uint32_t lwu_a[1] = { dlg };
    assert(call_u32(c, "LockWindowUpdate", 1, lwu_a) == 1u);
    uint32_t saw_a[1] = { dlg };
    assert(call_u32(c, "SetActiveWindow", 1, saw_a) != 0u);
    uint32_t gsc_a[1] = { 5u };
    assert(call_u32(c, "GetSysColor", 1, gsc_a) == 0u);
    uint32_t awr_a[3] = { out, 0u, 0u };
    assert(call_u32(c, "AdjustWindowRect", 3, awr_a) == 1u);
    uint32_t awrx_a[4] = { out, 0u, 0u, 0u };
    assert(call_u32(c, "AdjustWindowRectEx", 4, awrx_a) == 1u);
    uint32_t tab_a[3] = { dlg, 0u, 0u };
    uint32_t tab1 = call_u32(c, "GetNextDlgTabItem", 3, tab_a);
    assert(tab1 != 0u);
    tab_a[1] = tab1;
    uint32_t tab2 = call_u32(c, "GetNextDlgTabItem", 3, tab_a);
    assert(tab2 == hcb);

    /* CBS_DROPDOWNLIST closed height vs CB_GETDROPPEDCONTROLRECT */
    uint32_t mv_a[6] = { hcb, 10u, 20u, 150u, 200u, 1u };
    assert(call_u32(c, "MoveWindow", 6, mv_a) == 1u);
    uint32_t gr_a[2] = { hcb, out };
    assert(call_u32(c, "GetClientRect", 2, gr_a) == 1u);
    assert(mem_r32(c, out + 8u) == 150u && mem_r32(c, out + 12u) == 22u);
    assert(send4(c, hcb, 0x0152u /* CB_GETDROPPEDCONTROLRECT */, 0u, out) == 1u);
    assert((int32_t)mem_r32(c, out + 12u) - (int32_t)mem_r32(c, out + 4u) == 200);

    call_u32(c, "DestroyWindow", 1, &dlg);
}


static void drain_paints(void) {
    uint32_t h, m, wp, lp;
    int guard = 0;
    while (win32_dialog_poll_synthetic_msg(0u, 0u, 0u, true, &h, &m, &wp, &lp)) {
        if (++guard > 256) break;
    }
}

static bool paint_pending(uint32_t hwnd) {
    uint32_t h = 0u, m = 0u, wp = 0u, lp = 0u;
    return win32_dialog_poll_synthetic_msg(hwnd, 0x000Fu, 0x000Fu, false, &h, &m, &wp, &lp) && h == hwnd && m == 0x000Fu;
}

static void test_listbox_and_dropdown_invalidate(CPU *c) {
    uint32_t scratch = SCRATCH_VA + 0x3000u;
    uint32_t cls = scratch;
    uint32_t s1 = scratch + 0x40u;
    uint32_t s2 = scratch + 0x80u;
    uint32_t s3 = scratch + 0xC0u;
    uint32_t out = scratch + 0x100u;
    strcpy((char *)(c->mem + cls), "ListBox");
    strcpy((char *)(c->mem + s1), "bravo");
    strcpy((char *)(c->mem + s2), "alpha");
    strcpy((char *)(c->mem + s3), "charlie");

    uint32_t t = scratch + 0x200u;
    memset(c->mem + t, 0, 0x200);
    mem_w32(c, t, 0x40000000u);
    mem_w16(c, t + 8u, 1u);
    mem_w16(c, t + 14u, 400u); mem_w16(c, t + 16u, 300u);
    uint32_t p = (t + 24u + 3u) & ~3u;
    mem_w32(c, p, 0x50000000u);
    mem_w16(c, p + 8u, 10u); mem_w16(c, p + 10u, 10u);
    mem_w16(c, p + 12u, 80u); mem_w16(c, p + 14u, 20u);
    mem_w16(c, p + 16u, 401u);
    p = write_u16_str(c, p + 18u, "Static");
    p = write_u16_str(c, p, "desc");
    mem_w16(c, p, 0u);
    uint32_t cd[5] = { BASE_VA, t, 0x00060001u, DLGPROC_VA, 0u };
    uint32_t dlg = call_u32(c, "CreateDialogIndirectParamA", 5, cd);
    assert(dlg != 0u);
    uint32_t sw[2] = { dlg, 1u };
    call_u32(c, "ShowWindow", 2, sw);

    /* string listbox */
    uint32_t cw[12] = { 0u, cls, 0u, 0x50010000u /* WS_CHILD|WS_VISIBLE */,
                        20u, 40u, 160u, 120u, dlg, 402u, BASE_VA, 0u };
    uint32_t hlb = call_u32(c, "CreateWindowExA", 12, cw);
    assert(hlb != 0u && hlb != 0x00060001u);
    assert(send4(c, hlb, 0x018Bu, 0u, 0u) == 0u);
    assert(send4(c, hlb, 0x0188u, 0u, 0u) == 0xFFFFFFFFu);
    assert(send4(c, hlb, 0x0180u, 0u, s1) == 0u);
    assert(send4(c, hlb, 0x0180u, 0u, s2) == 1u);
    assert(send4(c, hlb, 0x018Bu, 0u, 0u) == 2u);
    assert(send4(c, hlb, 0x0181u, 1u, s3) == 1u);
    assert(send4(c, hlb, 0x018Bu, 0u, 0u) == 3u);
    assert(send4(c, hlb, 0x0189u, 1u, out) == 7u);
    assert(strcmp((const char *)(c->mem + out), "charlie") == 0);
    assert(send4(c, hlb, 0x018Au, 0u, 0u) == 5u);
    assert(send4(c, hlb, 0x0186u, 2u, 0u) == 2u);
    assert(send4(c, hlb, 0x0188u, 0u, 0u) == 2u);
    assert(send4(c, hlb, 0x019Au, 2u, 0xABCD1234u) == 0u);
    assert(send4(c, hlb, 0x0199u, 2u, 0u) == 0xABCD1234u);
    assert(send4(c, hlb, 0x018Fu, 0xFFFFFFFFu, s2) == 2u);
    assert(send4(c, hlb, 0x01A2u, 0xFFFFFFFFu, s2) == 2u);
    assert(send4(c, hlb, 0x018Cu, 0xFFFFFFFFu, s1) == 0u);
    assert(send4(c, hlb, 0x0188u, 0u, 0u) == 0u);
    assert(send4(c, hlb, 0x01A0u, 0u, 18u) == 0u);
    assert(send4(c, hlb, 0x01A1u, 0u, 0u) == 18u);
    assert(send4(c, hlb, 0x0198u, 0u, out) == 0u);
    assert((int32_t)mem_r32(c, out + 12u) - (int32_t)mem_r32(c, out + 4u) == 18);
    assert(send4(c, hlb, 0x0197u, 1u, 0u) == 0u);
    assert(send4(c, hlb, 0x018Eu, 0u, 0u) == 1u);
    assert(send4(c, hlb, 0x019Eu, 1u, 0u) == 0u);
    assert(send4(c, hlb, 0x019Fu, 0u, 0u) == 1u);
    assert(send4(c, hlb, 0x0182u, 0u, 0u) == 2u);
    assert(send4(c, hlb, 0x0184u, 0u, 0u) == 0u);
    assert(send4(c, hlb, 0x018Bu, 0u, 0u) == 0u);
    assert(send4(c, hlb, 0x0188u, 0u, 0u) == 0xFFFFFFFFu);

    /* sorted strings */
    uint32_t cw_sort[12] = { 0u, cls, 0u, 0x50010002u /* LBS_SORT */,
                             20u, 40u, 160u, 120u, dlg, 403u, BASE_VA, 0u };
    uint32_t hsort = call_u32(c, "CreateWindowExA", 12, cw_sort);
    assert(send4(c, hsort, 0x0180u, 0u, s1) == 0u);
    assert(send4(c, hsort, 0x0180u, 0u, s2) == 0u);
    assert(send4(c, hsort, 0x0189u, 0u, out) == 5u);
    assert(strcmp((const char *)(c->mem + out), "alpha") == 0);

    /* owner-draw without LBS_HASSTRINGS stores lParam as item data */
    uint32_t cw_od[12] = { 0u, cls, 0u, 0x50010010u /* LBS_OWNERDRAWFIXED */,
                           20u, 40u, 160u, 120u, dlg, 404u, BASE_VA, 0u };
    uint32_t hod = call_u32(c, "CreateWindowExA", 12, cw_od);
    assert(send4(c, hod, 0x0180u, 0u, 0x11112222u) == 0u);
    assert(send4(c, hod, 0x0180u, 0u, 0x33334444u) == 1u);
    assert(send4(c, hod, 0x0199u, 1u, 0u) == 0x33334444u);
    assert(send4(c, hod, 0x018Au, 0u, 0u) == 4u);
    /* LB_SETSEL applies to multiple-selection list boxes */
    uint32_t cw_ms[12] = { 0u, cls, 0u, 0x50010018u /* OWNERDRAWFIXED|MULTIPLESEL */,
                           20u, 40u, 160u, 120u, dlg, 405u, BASE_VA, 0u };
    uint32_t hms = call_u32(c, "CreateWindowExA", 12, cw_ms);
    assert(send4(c, hms, 0x0180u, 0u, 0x11112222u) == 0u);
    assert(send4(c, hms, 0x0180u, 0u, 0x33334444u) == 1u);
    assert(send4(c, hms, 0x0185u, 1u, 1u) == 0u);
    assert(send4(c, hms, 0x0187u, 1u, 0u) == 1u);
    assert(send4(c, hms, 0x0187u, 0u, 0u) == 0u);
    assert(send4(c, hms, 0x0190u, 0u, 0u) == 1u);

    /* ComboDropWin created as WS_CHILD must invalidate the parent dialog when destroyed */
    uint32_t nm = scratch + 0x500u;
    strcpy((char *)(c->mem + nm), "ComboDropWin");
    uint32_t cw_drop[12] = { 0u, nm, 0u, 0x50010001u /* WS_CHILD|WS_VISIBLE */,
                             30u, 50u, 140u, 90u, dlg, 0u, BASE_VA, 0u };
    uint32_t hdrop = call_u32(c, "CreateWindowExA", 12, cw_drop);
    assert(hdrop != 0u && hdrop != dlg);
    call_u32(c, "ValidateRect", 2, (uint32_t[]){ dlg, 0u });
    drain_paints();
    assert(!paint_pending(dlg));
    uint32_t paints_before = g_paint_calls;
    assert(call_u32(c, "DestroyWindow", 1, &hdrop) == 1u);
    assert(g_paint_calls > paints_before);
    /* Closing path validates the dialog before a queued paint would be read. */
    call_u32(c, "ValidateRect", 2, (uint32_t[]){ dlg, 0u });
    assert(!paint_pending(dlg));

    call_u32(c, "DestroyWindow", 1, &dlg);
}

int main(void) {
    uint8_t *mem = calloc(1, 0x00500000u);
    assert(mem != NULL);
    CPU cpu;
    memset(&cpu, 0, sizeof(cpu));
    cpu.mem = mem;
    cpu.esp = STACK_VA;

    ra2_dispatch_init();
    win32_dialog_reset();
    build_synthetic_pe(&cpu);

    /* 1) FindResourceA -> LoadResource -> LockResource */
    uint32_t a_find[3] = { BASE_VA, 181u, 5u };
    uint32_t hrsrc = call_k32(&cpu, "FindResourceA", 3, a_find);
    assert(hrsrc == RSRC_VA + 0x300u);
    uint32_t a_miss[3] = { BASE_VA, 999u, 5u };
    assert(call_k32(&cpu, "FindResourceA", 3, a_miss) == 0u);
    uint32_t a_load[2] = { BASE_VA, hrsrc };
    uint32_t hdata = call_k32(&cpu, "LoadResource", 2, a_load);
    assert(hdata == RSRC_VA + 0x400u);
    uint32_t tmpl = call_k32(&cpu, "LockResource", 1, &hdata);
    assert(tmpl == RSRC_VA + 0x400u);

    /* 2) CreateDialogIndirectParamA (STD template, 533x369 DLU -> 800x600 px) */
    uint32_t a_cdlg[5] = { BASE_VA, tmpl, 0x00060001u, DLGPROC_VA, 0x1234u };
    uint32_t hdlg = call_u32(&cpu, "CreateDialogIndirectParamA", 5, a_cdlg);
    assert(hdlg != 0u && win32_dialog_is_managed_hwnd(hdlg));
    assert(g_initdlg_calls == 1 && g_initdlg_lparam == 0x1234u);

    uint32_t a_rect[2] = { hdlg, SCRATCH_VA };
    assert(call_u32(&cpu, "GetClientRect", 2, a_rect) == 1u);
    assert(mem_r32(&cpu, SCRATCH_VA + 8u) == 800u && mem_r32(&cpu, SCRATCH_VA + 12u) == 600u);

    /* 3) GetDlgItem, GetDlgCtrlID, GetClassNameA, GetWindowTextA, EnumChildWindows */
    uint32_t a_gdi[2] = { hdlg, 1670u };
    uint32_t hbtn = call_u32(&cpu, "GetDlgItem", 2, a_gdi);
    assert(hbtn != 0u);
    assert(call_u32(&cpu, "GetDlgCtrlID", 1, &hbtn) == 1670u);
    assert(call_u32(&cpu, "GetParent", 1, &hbtn) == hdlg);

    uint32_t a_cls[3] = { hbtn, SCRATCH_VA, 64u };
    assert(call_u32(&cpu, "GetClassNameA", 3, a_cls) == 6u);
    assert(strcmp((const char *)(mem + SCRATCH_VA), "Button") == 0);

    uint32_t a_txt[3] = { hbtn, SCRATCH_VA, 64u };
    assert(call_u32(&cpu, "GetWindowTextA", 3, a_txt) == 17u);
    assert(strcmp((const char *)(mem + SCRATCH_VA), "GUI:ResumeMission") == 0);

    uint32_t a_enum[3] = { hdlg, ENUMCB_VA, 0xCAFEu };
    assert(call_u32(&cpu, "EnumChildWindows", 3, a_enum) == 1u);
    assert(g_enum_count == 2 && g_enum_hwnds[0] == hbtn);

    /* 4) ShowWindow + Subclassing + IsDialogMessageA mouse click -> WM_COMMAND(1670) */
    uint32_t a_sw[2] = { hdlg, 1u };
    call_u32(&cpu, "ShowWindow", 2, a_sw);
    assert(call_u32(&cpu, "IsWindowVisible", 1, &hdlg) == 1u);

    uint32_t a_swl[3] = { hbtn, (uint32_t)(-4), SUBPROC_VA };
    g_prev_btn_proc = call_u32(&cpu, "SetWindowLongA", 3, a_swl);
    assert(g_prev_btn_proc != 0u);

    /* Click inside button rect (400..500 DLU -> 600..750 px, 320..340 DLU -> 520..553 px) */
    uint32_t msg_va = SCRATCH_VA + 0x100u;
    mem_w32(&cpu, msg_va + 0u,  0x00060001u);
    mem_w32(&cpu, msg_va + 4u,  0x0201u /* WM_LBUTTONDOWN */);
    mem_w32(&cpu, msg_va + 8u,  0u);
    mem_w32(&cpu, msg_va + 12u, (530u << 16) | 650u);
    mem_w32(&cpu, msg_va + 20u, 650u);
    mem_w32(&cpu, msg_va + 24u, 530u);
    uint32_t a_idm[2] = { hdlg, msg_va };
    assert(call_u32(&cpu, "IsDialogMessageA", 2, a_idm) == 1u);
    mem_w32(&cpu, msg_va + 4u,  0x0202u /* WM_LBUTTONUP */);
    assert(call_u32(&cpu, "IsDialogMessageA", 2, a_idm) == 1u);
    /* 2 button messages + synthetic WM_NCHITTEST before each and WM_SETCURSOR
     * before the down (the button holds capture before the up). */
    assert(g_subproc_calls == 5);
    assert(g_cmd_calls == 1 && g_last_cmd_wp == 1670u);

    /* ESC via IsDialogMessageA -> WM_COMMAND(IDCANCEL=2) */
    mem_w32(&cpu, msg_va + 4u, 0x0100u /* WM_KEYDOWN */);
    mem_w32(&cpu, msg_va + 8u, 0x1Bu   /* VK_ESCAPE */);
    assert(call_u32(&cpu, "IsDialogMessageA", 2, a_idm) == 1u);
    assert(g_cmd_calls == 2 && g_last_cmd_wp == 2u);

    /* 5) CreateDialogParamA with DLGTEMPLATEEX (ID 264, ScoreScreen) */
    uint32_t a_cdp[5] = { BASE_VA, 264u, 0x00060001u, DLGPROC_VA, 0u };
    uint32_t hdlg2 = call_u32(&cpu, "CreateDialogParamA", 5, a_cdp);
    assert(hdlg2 != 0u);
    uint32_t a_gdi2[2] = { hdlg2, 1745u };
    uint32_t hcont = call_u32(&cpu, "GetDlgItem", 2, a_gdi2);
    assert(hcont != 0u);
    uint32_t a_txt2[3] = { hcont, SCRATCH_VA, 64u };
    call_u32(&cpu, "GetWindowTextA", 3, a_txt2);
    assert(strcmp((const char *)(mem + SCRATCH_VA), "GUI:Continue") == 0);

    /* 6) DestroyWindow cleans up dialog and children */
    assert(call_u32(&cpu, "DestroyWindow", 1, &hdlg) == 1u);
    assert(!win32_dialog_is_managed_hwnd(hdlg));
    assert(!win32_dialog_is_managed_hwnd(hbtn));
    assert(g_destroy_calls >= 1);

    /* 7) Handoff hardening: non-RT_DIALOG FindResourceA, secondary RegisterClassA,
     *    GWL_HWNDPARENT, ShowWindow->WM_PAINT, Invalidate/GetUpdate/ValidateRect,
     *    BS_AUTOCHECKBOX toggle + WM_COMMAND lParam==hbtn, SetTimer/KillTimer */
    {
        uint32_t a_nondlg[3] = { BASE_VA, 181u, 16u /* RT_VERSION */ };
        assert(call_k32(&cpu, "FindResourceA", 3, a_nondlg) == 0u);

        uint32_t wc_va = SCRATCH_VA + 0x100u, nm_va = SCRATCH_VA + 0x140u;
        strcpy((char *)(mem + nm_va), "ComboDropWin");
        mem_w32(&cpu, wc_va + 4u, 0x0060D500u);
        mem_w32(&cpu, wc_va + 36u, nm_va);
        push32(&cpu, wc_va);
        push32(&cpu, 0x11111111u);
        assert(win32_dialog_handle_user32(&cpu, "RegisterClassA", 0x00501000u));
        assert(cpu.eax >= 0xC002u);

        uint32_t a_cdlg2[5] = { BASE_VA, tmpl, 0x00060001u, DLGPROC_VA, 0u };
        uint32_t h2 = call_u32(&cpu, "CreateDialogIndirectParamA", 5, a_cdlg2);
        assert(h2 != 0u);
        uint32_t a_gdi2[2] = { h2, 1670u };
        uint32_t hb2 = call_u32(&cpu, "GetDlgItem", 2, a_gdi2);
        assert(hb2 != 0u);
        uint32_t a_par[2] = { hb2, (uint32_t)(-8) /* GWL_HWNDPARENT */ };
        assert(call_u32(&cpu, "GetWindowLongA", 2, a_par) == h2);

        uint32_t a_sw2[2] = { h2, 1u };
        call_u32(&cpu, "ShowWindow", 2, a_sw2);
        uint32_t sh = 0, sm = 0, sw = 0, sl = 0;
        assert(win32_dialog_poll_synthetic_msg(h2, 0u, 0u, true, &sh, &sm, &sw, &sl));
        assert(sh == h2 && sm == 0x000Fu /* WM_PAINT */);

        uint32_t inv_a[3] = { h2, 0u, 1u };
        call_u32(&cpu, "InvalidateRect", 3, inv_a);
        uint32_t ur_a[3] = { h2, SCRATCH_VA + 0x200u, 0u };
        assert(call_u32(&cpu, "GetUpdateRect", 3, ur_a) == 1u);
        uint32_t val_a[2] = { h2, 0u };
        call_u32(&cpu, "ValidateRect", 2, val_a);
        assert(call_u32(&cpu, "GetUpdateRect", 3, ur_a) == 0u);

        /* BS_AUTOCHECKBOX click toggles check state & sets lParam == button hwnd */
        uint32_t ga[2] = { hb2, (uint32_t)(-16) };
        uint32_t sty = call_u32(&cpu, "GetWindowLongA", 2, ga);
        uint32_t sa[3] = { hb2, (uint32_t)(-16), (sty & ~0x0Fu) | 0x03u };
        call_u32(&cpu, "SetWindowLongA", 3, sa);
        uint32_t gca[4] = { hb2, 0x00F0u /* BM_GETCHECK */, 0u, 0u };
        assert(call_u32(&cpu, "SendMessageA", 4, gca) == 0u);

        uint32_t rva = SCRATCH_VA + 0x240u;
        uint32_t gra[2] = { hb2, rva };
        call_u32(&cpu, "GetWindowRect", 2, gra);
        int32_t bx = ((int32_t)mem_r32(&cpu, rva) + (int32_t)mem_r32(&cpu, rva + 8u)) / 2;
        int32_t by = ((int32_t)mem_r32(&cpu, rva + 4u) + (int32_t)mem_r32(&cpu, rva + 12u)) / 2;
        uint32_t mva = SCRATCH_VA + 0x280u;
        mem_w32(&cpu, mva + 0u, 0x00060001u);
        mem_w32(&cpu, mva + 8u, 0u);
        mem_w32(&cpu, mva + 12u, ((uint32_t)(uint16_t)bx) | (((uint32_t)(uint16_t)by) << 16));
        mem_w32(&cpu, mva + 20u, (uint32_t)bx);
        mem_w32(&cpu, mva + 24u, (uint32_t)by);
        uint32_t ida[2] = { h2, mva };
        /* Stray WM_LBUTTONUP without prior press must NOT fire WM_COMMAND */
        g_last_cmd_wp = 0u; g_last_cmd_lp = 0u;
        mem_w32(&cpu, mva + 4u, 0x0202u /* WM_LBUTTONUP */);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
        assert(g_last_cmd_wp == 0u);
        /* Proper WM_LBUTTONDOWN + WM_LBUTTONUP over same button fires WM_COMMAND & toggles check */
        mem_w32(&cpu, mva + 4u, 0x0201u /* WM_LBUTTONDOWN */);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
        mem_w32(&cpu, mva + 4u, 0x0202u /* WM_LBUTTONUP */);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
        assert(g_last_cmd_wp == 1670u && g_last_cmd_lp == hb2);
        assert(call_u32(&cpu, "SendMessageA", 4, gca) == 1u);

        /* Press on the button, release outside it: no click, and the press is forgotten */
        g_last_cmd_wp = 0u;
        mem_w32(&cpu, mva + 4u, 0x0201u);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
        mem_w32(&cpu, mva + 20u, 5u); mem_w32(&cpu, mva + 24u, 300u);
        mem_w32(&cpu, mva + 4u, 0x0202u);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
        mem_w32(&cpu, mva + 20u, (uint32_t)bx); mem_w32(&cpu, mva + 24u, (uint32_t)by);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
        assert(g_last_cmd_wp == 0u);

        /* Checkbox subclass that notifies on press: exactly one WM_COMMAND per click */
        uint32_t cka[3] = { hb2, (uint32_t)(-4), CHKPROC_VA };
        g_prev_btn_proc = call_u32(&cpu, "SetWindowLongA", 3, cka);
        g_chk_parent = h2;
        for (int mode = 0; mode < 2; ++mode) {
            g_chk_swallow_down = mode;
            g_cmd_calls = 0;
            mem_w32(&cpu, mva + 4u, 0x0201u);
            assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
            mem_w32(&cpu, mva + 4u, 0x0202u);
            assert(call_u32(&cpu, "IsDialogMessageA", 2, ida) == 1u);
            assert(g_cmd_calls == 1 && g_last_cmd_lp == hb2);
        }
        cka[2] = g_prev_btn_proc;
        call_u32(&cpu, "SetWindowLongA", 3, cka);

        uint32_t sta[4] = { h2, 7u, 250u, 0u };
        assert(call_u32(&cpu, "SetTimer", 4, sta) == 7u);
        /* A due timer fires at most once per drain: after it fires, the next
         * poll must report an empty queue even though the timer is due again,
         * so PeekMessage loops like gamemd 0x5d4d50 terminate. */
        {
            uint32_t fta[4] = { h2, 8u, 10u, 0u };
            assert(call_u32(&cpu, "SetTimer", 4, fta) == 8u);
            uint32_t th = 0, tm = 0, tw = 0, tl = 0;
            usleep(20000);
            assert(win32_dialog_poll_synthetic_msg(h2, 0x113u, 0x113u, true, &th, &tm, &tw, &tl));
            assert(tm == 0x113u && tw == 8u);
            usleep(20000); /* due again: handler + paint took longer than the interval */
            assert(!win32_dialog_poll_synthetic_msg(h2, 0x113u, 0x113u, true, &th, &tm, &tw, &tl));
            assert(win32_dialog_poll_synthetic_msg(h2, 0x113u, 0x113u, true, &th, &tm, &tw, &tl));
            assert(tm == 0x113u && tw == 8u);
            uint32_t fka[2] = { h2, 8u };
            assert(call_u32(&cpu, "KillTimer", 2, fka) == 1u);
        }
        uint32_t kta[2] = { h2, 7u };
        assert(call_u32(&cpu, "KillTimer", 2, kta) == 1u);
        assert(call_u32(&cpu, "KillTimer", 2, kta) == 0u);

        call_u32(&cpu, "DestroyWindow", 1, &h2);
    }

    /* 8) Opt-in RA2_AUTO_DISMISS_SCORE=1 on score dialog (id 264 / 0x108) */
    {
        uint32_t lp_va = SCRATCH_VA + 0x300u;
        mem_w16(&cpu, lp_va, 264u);
        mem_w32(&cpu, lp_va + 4u, 0u);
        uint32_t fr_a[3] = { BASE_VA, 264u, 5u };
        uint32_t hr264 = call_k32(&cpu, "FindResourceA", 3, fr_a);
        assert(hr264 != 0u);
        uint32_t lr_a[2] = { BASE_VA, hr264 };
        uint32_t hd264 = call_k32(&cpu, "LoadResource", 2, lr_a);
        uint32_t tmpl264 = call_k32(&cpu, "LockResource", 1, &hd264);

        /* Default off: ShowWindow must NOT emit WM_COMMAND 0x6d1 */
        unsetenv("RA2_AUTO_DISMISS_SCORE");
        g_cmd_calls = 0; g_last_cmd_wp = 0; g_last_cmd_lp = 0;
        uint32_t cd_a[5] = { BASE_VA, tmpl264, 0x00060001u, DLGPROC_VA, lp_va };
        uint32_t hs1 = call_u32(&cpu, "CreateDialogIndirectParamA", 5, cd_a);
        assert(hs1 != 0u);
        uint32_t sw_a[2] = { hs1, 1u };
        call_u32(&cpu, "ShowWindow", 2, sw_a);
        assert(g_cmd_calls == 0);
        call_u32(&cpu, "DestroyWindow", 1, &hs1);

        /* Opt-in RA2_AUTO_DISMISS_SCORE=1: ShowWindow dispatches WM_COMMAND(0x6d1, btn) */
        setenv("RA2_AUTO_DISMISS_SCORE", "1", 1);
        g_cmd_calls = 0; g_last_cmd_wp = 0; g_last_cmd_lp = 0;
        uint32_t hs2 = call_u32(&cpu, "CreateDialogIndirectParamA", 5, cd_a);
        assert(hs2 != 0u);
        uint32_t sw2[2] = { hs2, 1u };
        call_u32(&cpu, "ShowWindow", 2, sw2);
        assert(g_cmd_calls == 1 && g_last_cmd_wp == 0x6d1u && g_last_cmd_lp != 0u);
        unsetenv("RA2_AUTO_DISMISS_SCORE");
        call_u32(&cpu, "DestroyWindow", 1, &hs2);
    }


    /* 9) ra2-aot review fixes: stacked dialogs, WM_NCDESTROY order, GetUpdateRect,
     *    game capture preservation, destroyed-HWND drop, and 0x5d3490 auto-confirm */
    {
        /* (a) GetUpdateRect stays non-empty after WM_PAINT dequeue, and zeroes rect after ValidateRect */
        uint32_t cd_a[5] = { BASE_VA, tmpl, 0x00060001u, DLGPROC_VA, 0u };
        uint32_t hA = call_u32(&cpu, "CreateDialogIndirectParamA", 5, cd_a);
        uint32_t swA[2] = { hA, 1u };
        call_u32(&cpu, "ShowWindow", 2, swA);
        uint32_t sh = 0, sm = 0, sw = 0, sl = 0;
        assert(win32_dialog_poll_synthetic_msg(hA, 0u, 0u, true, &sh, &sm, &sw, &sl));
        assert(sh == hA && sm == 0x000Fu /* WM_PAINT */);
        /* Dequeueing WM_PAINT must NOT clear the update region before ValidateRect! */
        uint32_t ur_va = SCRATCH_VA + 0x340u;
        uint32_t ur_a[3] = { hA, ur_va, 0u };
        assert(call_u32(&cpu, "GetUpdateRect", 3, ur_a) == 1u);
        assert(mem_r32(&cpu, ur_va + 8u) == 800u && mem_r32(&cpu, ur_va + 12u) == 600u);
        /* Second poll must NOT infinite-loop re-queuing WM_PAINT */
        assert(!win32_dialog_poll_synthetic_msg(hA, 0u, 0u, true, &sh, &sm, &sw, &sl));
        /* ValidateRect clears update region; GetUpdateRect now returns 0 AND zeroes output rect */
        uint32_t val_a[2] = { hA, 0u };
        call_u32(&cpu, "ValidateRect", 2, val_a);
        assert(call_u32(&cpu, "GetUpdateRect", 3, ur_a) == 0u);
        assert(mem_r32(&cpu, ur_va + 0u) == 0u && mem_r32(&cpu, ur_va + 4u) == 0u &&
               mem_r32(&cpu, ur_va + 8u) == 0u && mem_r32(&cpu, ur_va + 12u) == 0u);

        /* (b) Stacked dialogs: hB over hA -> IsDialogMessageA(hA) returns 0, IsDialogMessageA(hB) returns 1 */
        uint32_t hB = call_u32(&cpu, "CreateDialogIndirectParamA", 5, cd_a);
        uint32_t swB[2] = { hB, 1u };
        call_u32(&cpu, "ShowWindow", 2, swB);
        uint32_t mva = SCRATCH_VA + 0x380u;
        mem_w32(&cpu, mva + 0u, 0x00060001u);
        mem_w32(&cpu, mva + 4u, 0x0200u /* WM_MOUSEMOVE */);
        mem_w32(&cpu, mva + 8u, 0u);
        mem_w32(&cpu, mva + 12u, (100u << 16) | 100u);
        mem_w32(&cpu, mva + 20u, 100u);
        mem_w32(&cpu, mva + 24u, 100u);
        uint32_t idA[2] = { hA, mva };
        uint32_t idB[2] = { hB, mva };
        assert(call_u32(&cpu, "IsDialogMessageA", 2, idA) == 0u);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, idB) == 1u);
        uint32_t wfp[2] = { 100u, 100u };
        assert(call_u32(&cpu, "WindowFromPoint", 2, wfp) == hB);
        /* Raising hA flips the order even though hB sits in a later slot */
        call_u32(&cpu, "BringWindowToTop", 1, &hA);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, idB) == 0u);
        assert(call_u32(&cpu, "IsDialogMessageA", 2, idA) == 1u);
        assert(call_u32(&cpu, "WindowFromPoint", 2, wfp) == hA);
        call_u32(&cpu, "BringWindowToTop", 1, &hB);
        /* Focus or capture left on the lower dialog does not pull input down */
        call_u32(&cpu, "SetFocus", 1, &hA);
        mem_w32(&cpu, mva + 4u, 0x0100u /* WM_KEYDOWN */);
        mem_w32(&cpu, mva + 8u, 0x41u);
        g_last_dlg_hwnd = 0u;
        assert(call_u32(&cpu, "IsDialogMessageA", 2, idB) == 1u);
        assert(g_last_dlg_hwnd == hB);
        call_u32(&cpu, "SetCapture", 1, &hA);
        mem_w32(&cpu, mva + 4u, 0x0200u);
        mem_w32(&cpu, mva + 8u, 0u);
        g_last_dlg_hwnd = 0u;
        assert(call_u32(&cpu, "IsDialogMessageA", 2, idB) == 1u);
        assert(g_last_dlg_hwnd == hB);
        call_u32(&cpu, "ReleaseCapture", 0, NULL);

        /* (c) Game SetCapture is NOT clobbered by button press */
        uint32_t gdiB[2] = { hB, 1670u };
        uint32_t btnB = call_u32(&cpu, "GetDlgItem", 2, gdiB);
        uint32_t sc_a[1] = { hB };
        call_u32(&cpu, "SetCapture", 1, sc_a);
        uint32_t md_a[4] = { btnB, 0x0201u /* WM_LBUTTONDOWN */, 0u, (5u << 16) | 5u };
        call_u32(&cpu, "SendMessageA", 4, md_a);
        assert(call_u32(&cpu, "GetCapture", 0, NULL) == hB);
        call_u32(&cpu, "ReleaseCapture", 0, NULL);

        /* (d) Win32 destroy order: WM_DESTROY parent->child, then WM_NCDESTROY child->parent */
        uint32_t swlB[3] = { btnB, (uint32_t)(-4), SUBPROC_VA };
        g_prev_btn_proc = call_u32(&cpu, "SetWindowLongA", 3, swlB);
        g_dlog_n = 0;
        call_u32(&cpu, "DestroyWindow", 1, &hB);
        assert(g_dlog_n == 4);
        assert(g_dlog[0].hwnd == hB   && g_dlog[0].msg == 0x0002u /* WM_DESTROY parent */);
        assert(g_dlog[1].hwnd == btnB && g_dlog[1].msg == 0x0002u /* WM_DESTROY child */);
        assert(g_dlog[2].hwnd == btnB && g_dlog[2].msg == 0x0082u /* WM_NCDESTROY child */);
        assert(g_dlog[3].hwnd == hB   && g_dlog[3].msg == 0x0082u /* WM_NCDESTROY parent */);

        /* (e) SendMessageA to destroyed dialog HWND is handled & dropped (returns 0), not routed to main wndproc */
        push32(&cpu, 0u); push32(&cpu, 0u); push32(&cpu, 0x000Fu); push32(&cpu, hB);
        push32(&cpu, 0x11111111u);
        assert(win32_dialog_handle_user32(&cpu, "SendMessageA", 0x00501000u));
        assert(cpu.eax == 0u);
        assert(win32_dialog_is_dead_hwnd(hB) && !win32_dialog_is_dead_hwnd(0x00060001u));
        /* Lower dialog takes input again once the top one is gone */
        assert(call_u32(&cpu, "IsDialogMessageA", 2, idA) == 1u);

        call_u32(&cpu, "DestroyWindow", 1, &hA);

        /* (f) RA2_AUTO_DISMISS_SCORE=1 also auto-confirms 0x5d3490 message box (tmpl 0xce -> ctrl 0x5ae) */
        uint32_t lp_ce = SCRATCH_VA + 0x3C0u;
        mem_w16(&cpu, lp_ce, 0xCEu);
        mem_w32(&cpu, lp_ce + 4u, 0u);
        setenv("RA2_AUTO_DISMISS_SCORE", "1", 1);
        g_cmd_calls = 0; g_last_cmd_wp = 0;
        uint32_t cd_ce[5] = { BASE_VA, tmpl, 0x00060001u, DLGPROC_VA, lp_ce };
        uint32_t hCE = call_u32(&cpu, "CreateDialogIndirectParamA", 5, cd_ce);
        uint32_t swCE[2] = { hCE, 1u };
        call_u32(&cpu, "ShowWindow", 2, swCE);
        assert(g_cmd_calls == 1 && g_last_cmd_wp == 0x5AEu);
        unsetenv("RA2_AUTO_DISMISS_SCORE");
        call_u32(&cpu, "DestroyWindow", 1, &hCE);
    }

    test_common_control_classes(&cpu);
    test_combobox_and_dropdown(&cpu);
    test_listbox_and_dropdown_invalidate(&cpu);

    free(mem);
    printf("DIALOG TEST PASSED\n");
    return 0;
}
