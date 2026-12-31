#define _GNU_SOURCE
#include "win32_dialog.h"
#include "win32_shim.h"
#include "mem.h"
#include "cpu_state.h"
#include "ra2_log.h"
#include "ra2_hal_video.h"
#include "ra2_hal.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define RA2_MAIN_HWND             0x00060001u
#define RA2_DLG_HWND_BASE         0x00060010u
#define RA2_MAX_WINS              256u

#define RA2_DEF_DLGPROC_SENTINEL  0x7DF00001u
#define RA2_DEF_BTNPROC_SENTINEL  0x7DF00002u
#define RA2_DEF_CTLPROC_SENTINEL  0x7DF00003u

/* Win32 constants */
#define W32_WS_POPUP              0x80000000u
#define W32_WS_CHILD              0x40000000u
#define W32_WS_VISIBLE            0x10000000u
#define W32_WS_DISABLED           0x08000000u
#define W32_WS_TABSTOP            0x00010000u
#define W32_DS_SETFONT            0x00000040u
#define W32_CW_USEDEFAULT         ((int32_t)0x80000000u)

#define W32_WM_CREATE             0x0001u
#define W32_WM_DESTROY            0x0002u
#define W32_WM_SETFOCUS           0x0007u
#define W32_WM_KILLFOCUS          0x0008u
#define W32_WM_SETTEXT            0x000Cu
#define W32_WM_GETTEXT            0x000Du
#define W32_WM_GETTEXTLENGTH      0x000Eu
#define W32_WM_PAINT              0x000Fu
#define W32_WM_ERASEBKGND         0x0014u
#define W32_WM_SHOWWINDOW         0x0018u
#define W32_WM_NCCREATE           0x0081u
#define W32_WM_NCDESTROY          0x0082u
#define W32_WM_NCHITTEST          0x0084u
#define W32_WM_CAPTURECHANGED     0x0215u
#define W32_WM_TIMER              0x0113u
#define W32_WM_CTLCOLORMSGBOX     0x0132u
#define W32_WM_CTLCOLORSTATIC     0x0138u
#define W32_HTCLIENT              1u
#define W32_BS_AUTOCHECKBOX       0x03u
#define W32_BS_TYPEMASK           0x0Fu
#define W32_WM_KEYDOWN            0x0100u
#define W32_WM_INITDIALOG         0x0110u
#define W32_WM_COMMAND            0x0111u
#define W32_WM_MOUSEMOVE          0x0200u
#define W32_WM_LBUTTONDOWN        0x0201u
#define W32_WM_LBUTTONUP          0x0202u
#define W32_WM_LBUTTONDBLCLK      0x0203u
#define W32_WM_RBUTTONDOWN        0x0204u
#define W32_WM_RBUTTONUP          0x0205u
#define W32_BM_GETCHECK           0x00F0u
#define W32_BM_SETCHECK           0x00F1u

/* ComboBox styles and messages */
#define W32_CBS_OWNERDRAWFIXED    0x0010u
#define W32_CBS_OWNERDRAWVARIABLE 0x0020u
#define W32_CBS_SORT              0x0100u
#define W32_CBS_HASSTRINGS        0x0200u
#define W32_CB_ERR                0xFFFFFFFFu
#define W32_CB_ERRSPACE           0xFFFFFFFEu
#define W32_CB_GETEDITSEL         0x0140u
#define W32_CB_LIMITTEXT          0x0141u
#define W32_CB_SETEDITSEL         0x0142u
#define W32_CB_ADDSTRING          0x0143u
#define W32_CB_DELETESTRING       0x0144u
#define W32_CB_DIR                0x0145u
#define W32_CB_GETCOUNT           0x0146u
#define W32_CB_GETCURSEL          0x0147u
#define W32_CB_GETLBTEXT          0x0148u
#define W32_CB_GETLBTEXTLEN       0x0149u
#define W32_CB_INSERTSTRING       0x014Au
#define W32_CB_RESETCONTENT       0x014Bu
#define W32_CB_FINDSTRING         0x014Cu
#define W32_CB_SELECTSTRING       0x014Du
#define W32_CB_SETCURSEL          0x014Eu
#define W32_CB_SHOWDROPDOWN       0x014Fu
#define W32_CB_GETITEMDATA        0x0150u
#define W32_CB_SETITEMDATA        0x0151u
#define W32_CB_GETDROPPEDCONTROLRECT 0x0152u
#define W32_CB_SETITEMHEIGHT      0x0153u
#define W32_CB_GETITEMHEIGHT      0x0154u
#define W32_CB_SETEXTENDEDUI      0x0155u
#define W32_CB_GETEXTENDEDUI      0x0156u
#define W32_CB_GETDROPPEDSTATE    0x0157u
#define W32_CB_FINDSTRINGEXACT    0x0158u
#define W32_CB_GETTOPINDEX        0x015Bu
#define W32_CB_SETTOPINDEX        0x015Cu
#define W32_CB_GETDROPPEDWIDTH    0x015Fu
#define W32_CB_SETDROPPEDWIDTH    0x0160u
#define RA2_CB_MAX_ITEMS          4096u
#define RA2_CB_DEFAULT_ITEM_H     16

#define W32_VK_RETURN             0x0Du
#define W32_VK_ESCAPE             0x1Bu
#define W32_IDOK                  1u
#define W32_IDCANCEL              2u

/* GetWindowLong / SetWindowLong indices */
#define W32_GWL_WNDPROC           (-4)
#define W32_GWL_HWNDPARENT        (-8)
#define W32_GWL_ID                (-12)
#define W32_GWL_STYLE             (-16)
#define W32_GWL_EXSTYLE           (-20)
#define W32_GWL_USERDATA          (-21)
#define W32_DWL_MSGRESULT         0
#define W32_DWL_DLGPROC           4
#define W32_DWL_USER              8

/* GetWindow commands */
#define W32_GW_HWNDNEXT           2u
#define W32_GW_HWNDPREV           3u
#define W32_GW_OWNER              4u
#define W32_GW_CHILD              5u

/* SetWindowPos flags */
#define W32_SWP_NOSIZE            0x0001u
#define W32_SWP_NOMOVE            0x0002u
#define W32_SWP_SHOWWINDOW        0x0040u
#define W32_SWP_HIDEWINDOW        0x0080u

typedef struct {
    char    *text;
    uint32_t data;
} ra2_cb_item_t;

typedef struct {
    ra2_cb_item_t *items;
    uint32_t       count;
    uint32_t       cap;
    int32_t        cur_sel;
    int32_t        item_height;
    int32_t        sel_height;
    int32_t        dropped_width;
    int32_t        drop_height;
    uint32_t       top_index;
    bool           dropped;
    bool           extended_ui;
} ra2_cb_state_t;

#define RA2_LB_MAX_ITEMS          4096u
#define RA2_LB_DEFAULT_ITEM_H     16
#define W32_LB_ERR                0xFFFFFFFFu
#define W32_LB_ERRSPACE           0xFFFFFFFEu
#define W32_LBS_SORT              0x0002u
#define W32_LBS_MULTIPLESEL       0x0008u
#define W32_LBS_OWNERDRAWFIXED    0x0010u
#define W32_LBS_OWNERDRAWVARIABLE 0x0020u
#define W32_LBS_HASSTRINGS        0x0040u
#define W32_LBS_EXTENDEDSEL       0x0800u

typedef struct {
    char    *text;
    uint32_t data;
    uint32_t selected;
    int32_t  height;
} ra2_lb_item_t;

typedef struct {
    ra2_lb_item_t *items;
    uint32_t       count;
    uint32_t       cap;
    int32_t        cur_sel;
    int32_t        caret;
    int32_t        anchor;
    int32_t        item_height;
    uint32_t       top_index;
} ra2_lb_state_t;


typedef struct {
    bool     used;
    bool     is_dialog;
    bool     is_popup;
    bool     visible;
    bool     enabled;
    bool     destroying;
    bool     dirty;
    bool     paint_queued;
    int32_t  inv_l, inv_t, inv_r, inv_b;
    uint32_t z_order;
    uint32_t template_id;
    uint32_t hwnd;
    uint32_t parent;
    uint32_t ctrl_id;
    uint32_t style;
    uint32_t ex_style;
    uint32_t wndproc;
    uint32_t dlgproc;
    uint32_t user_data;
    uint32_t dlg_user;
    uint32_t msg_result;
    uint32_t check_state;
    int32_t  tb_min, tb_max, tb_pos; /* msctls_trackbar32 */
    ra2_cb_state_t *cb;              /* ComboBox item storage */
    ra2_lb_state_t *lb;              /* ListBox item storage */
    int32_t  x, y, w, h; /* screen coordinates */
    char     class_name[64];
    char     text[256];
} ra2_win_t;

#define RA2_MAX_TIMERS  32u
#define RA2_MAX_CLASSES 16u

typedef struct {
    bool     used;
    uint32_t hwnd;
    uint32_t id;
    uint32_t interval_ms;
    uint64_t next_ms;
    uint32_t fired_epoch; /* g_poll_epoch value when this timer last fired */
} ra2_timer_t;

typedef struct {
    bool     used;
    char     name[64];
    uint32_t wndproc;
} ra2_reg_class_t;

static ra2_win_t       g_wins[RA2_MAX_WINS];
static uint32_t        g_active_win_count = 0u;
static ra2_timer_t     g_timers[RA2_MAX_TIMERS];
/* Advances each time win32_dialog_poll_synthetic_msg finds nothing to return.
 * A timer fires at most once per epoch, so a PeekMessage drain loop such as
 * gamemd 0x5d4d50 always reaches an empty queue even when a WM_TIMER handler
 * plus the WM_PAINT it triggers (with a throttled present) takes longer than
 * the timer interval. Without this the score screen's exit animation looped
 * forever on x86_64: static 0x695 WM_TIMER -> InvalidateRect -> WM_PAINT. */
static uint32_t        g_poll_epoch = 1u;
static uint32_t        g_active_timer_count = 0u;
static ra2_reg_class_t g_classes[RA2_MAX_CLASSES];
static uint32_t        g_next_hwnd        = RA2_DLG_HWND_BASE;
static uint32_t        g_next_z           = 1u;
static uint32_t        g_focus_hwnd       = RA2_MAIN_HWND;
static uint32_t        g_capture_hwnd     = 0u; /* game-owned SetCapture */
static uint32_t        g_btn_capture_hwnd = 0u; /* default button proc internal capture */
static uint32_t        g_pressed_btn_hwnd = 0u; /* button that received WM_LBUTTONDOWN in def_window_proc */
static uint32_t        g_active_hwnd      = RA2_MAIN_HWND;
static uint32_t        g_click_hwnd       = 0u; /* button currently inside a left-button click sequence */
static bool            g_click_notified   = false; /* guest already sent WM_COMMAND for g_click_hwnd */
static bool            g_in_def_notify    = false;

/* Local stdcall argument/return helpers (matching win32_shim.c) */
static inline uint32_t d_arg(CPU *c, int n) {
    return mem_r32(c, c->esp + (uint32_t)n * 4u);
}

/* Return value of the USER32 call in progress; nested guest calls clobber eax. */
static uint32_t g_ret_val = 0u;
static bool     g_ret_set = false;

static inline void d_stdcall_ret(CPU *c, int nargs, uint32_t retval) {
    g_ret_val = retval;
    g_ret_set = true;
    uint32_t ret_eip = mem_r32(c, c->esp);
    c->esp += (uint32_t)(nargs + 1) * 4u;
    c->eax = retval;
    c->eip = ret_eip;
}

static uint32_t call_guest_stdcall4(CPU *c, uint32_t fn_va, uint32_t a1, uint32_t a2, uint32_t a3, uint32_t a4) {
    if (!fn_va) return 0u;
    uint32_t saved_eip = c->eip;
    push32(c, a4);
    push32(c, a3);
    push32(c, a2);
    push32(c, a1);
    push32(c, 0xDEADBEEFu);
    ra2_dispatch_call(c, fn_va);
    c->eip = saved_eip;
    return c->eax;
}

static uint32_t call_guest_stdcall2(CPU *c, uint32_t fn_va, uint32_t a1, uint32_t a2) {
    if (!fn_va) return 0u;
    uint32_t saved_eip = c->eip;
    push32(c, a2);
    push32(c, a1);
    push32(c, 0xDEADBEEFu);
    ra2_dispatch_call(c, fn_va);
    c->eip = saved_eip;
    return c->eax;
}

static void cb_free(ra2_win_t *w) {
    if (!w || !w->cb) return;
    for (uint32_t i = 0; i < w->cb->count; ++i) {
        free(w->cb->items[i].text);
    }
    free(w->cb->items);
    free(w->cb);
    w->cb = NULL;
}

static void lb_free(ra2_win_t *w) {
    if (!w || !w->lb) return;
    for (uint32_t i = 0; i < w->lb->count; ++i) {
        free(w->lb->items[i].text);
    }
    free(w->lb->items);
    free(w->lb);
    w->lb = NULL;
}

void win32_dialog_reset(void) {
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        if (g_wins[i].used) { cb_free(&g_wins[i]); lb_free(&g_wins[i]); }
    }
    memset(g_wins, 0, sizeof(g_wins));
    memset(g_timers, 0, sizeof(g_timers));
    memset(g_classes, 0, sizeof(g_classes));
    g_active_win_count   = 0u;
    g_active_timer_count = 0u;
    g_poll_epoch         = 1u;
    g_next_hwnd        = RA2_DLG_HWND_BASE;
    g_next_z           = 1u;
    g_focus_hwnd       = RA2_MAIN_HWND;
    g_capture_hwnd     = 0u;
    g_btn_capture_hwnd = 0u;
    g_pressed_btn_hwnd = 0u;
    g_active_hwnd      = RA2_MAIN_HWND;
    g_click_hwnd       = 0u;
    g_click_notified   = false;
    g_in_def_notify    = false;
}

static ra2_win_t *find_win(uint32_t hwnd) {
    if (hwnd < RA2_DLG_HWND_BASE) return NULL;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        if (g_wins[i].used && g_wins[i].hwnd == hwnd) return &g_wins[i];
    }
    return NULL;
}

static ra2_win_t *alloc_win(void) {
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        if (!g_wins[i].used) {
            memset(&g_wins[i], 0, sizeof(g_wins[i]));
            g_wins[i].used    = true;
            g_wins[i].enabled = true;
            g_wins[i].hwnd    = g_next_hwnd++;
            g_active_win_count++;
            return &g_wins[i];
        }
    }
    return NULL;
}

bool win32_dialog_is_managed_hwnd(uint32_t hwnd) {
    return find_win(hwnd) != NULL;
}

bool win32_dialog_is_dead_hwnd(uint32_t hwnd) {
    return hwnd >= RA2_DLG_HWND_BASE && hwnd < g_next_hwnd && find_win(hwnd) == NULL;
}

static bool is_check_style(uint32_t style) {
    switch (style & W32_BS_TYPEMASK) {
        case 0x02u: case 0x03u: case 0x04u: case 0x05u: case 0x06u: case 0x09u: return true;
        default: return false;
    }
}

/* Remember that the guest notified the parent about the control being clicked. */
void win32_dialog_note_command(uint32_t target, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (msg != W32_WM_COMMAND || !g_click_hwnd || g_in_def_notify) return;
    ra2_win_t *ctl = find_win(g_click_hwnd);
    if (!ctl || target != ctl->parent) return;
    if (lp == ctl->hwnd || (lp == 0u && (wp & 0xFFFFu) == (ctl->ctrl_id & 0xFFFFu))) {
        g_click_notified = true;
    }
}

static void clear_button_press(void) {
    g_pressed_btn_hwnd = 0u;
    g_btn_capture_hwnd = 0u;
    g_click_hwnd       = 0u;
    g_click_notified   = false;
}

/* ---- PE .rsrc Resource Lookup ------------------------------------------- */

static bool rsrc_name_matches(CPU *c, uint32_t rsrc_base, uint32_t name_field, uint32_t query) {
    bool is_id = (query & 0xFFFF0000u) == 0u;
    bool entry_is_str = (name_field & 0x80000000u) != 0u;
    if (is_id) {
        return !entry_is_str && (name_field == (query & 0xFFFFu));
    }
    if (!entry_is_str || !query) return false;
    uint32_t str_va = rsrc_base + (name_field & 0x7FFFFFFFu);
    uint16_t slen = mem_r16(c, str_va);
    const char *q = (const char *)(c->mem + query);
    for (uint16_t i = 0; i < slen; ++i) {
        uint16_t wc = mem_r16(c, str_va + 2u + (uint32_t)i * 2u);
        if (q[i] == '\0') return false;
        if (tolower((unsigned char)q[i]) != tolower((unsigned char)(wc & 0xFFu))) return false;
    }
    return q[slen] == '\0';
}

static uint32_t rsrc_find_child(CPU *c, uint32_t rsrc_base, uint32_t dir_va, uint32_t query, bool *out_is_dir) {
    uint16_t n_named = mem_r16(c, dir_va + 12u);
    uint16_t n_id    = mem_r16(c, dir_va + 14u);
    uint32_t total   = (uint32_t)n_named + (uint32_t)n_id;
    uint32_t pos     = dir_va + 16u;
    for (uint32_t i = 0; i < total; ++i, pos += 8u) {
        uint32_t name_field = mem_r32(c, pos);
        uint32_t off_field  = mem_r32(c, pos + 4u);
        if (query == 0xFFFFFFFFu || rsrc_name_matches(c, rsrc_base, name_field, query)) {
            if (out_is_dir) *out_is_dir = (off_field & 0x80000000u) != 0u;
            return rsrc_base + (off_field & 0x7FFFFFFFu);
        }
    }
    return 0u;
}

static uint32_t pe_find_resource(CPU *c, uint32_t hmodule, uint32_t lp_name, uint32_t lp_type) {
    if (lp_type != 5u /* RT_DIALOG */) return 0u;
    uint32_t base = hmodule ? hmodule : 0x00400000u;
    if (mem_r16(c, base) != 0x5A4Du) return 0u; /* "MZ" */
    uint32_t pe_off = mem_r32(c, base + 0x3Cu);
    if (pe_off == 0u || pe_off > 0x4000u) return 0u;
    if (mem_r32(c, base + pe_off) != 0x00004550u) return 0u; /* "PE\0\0" */
    /* Optional header starts at pe_off + 24; DataDirectory[2] (RESOURCE) at +96 + 16 = +112 */
    uint32_t rsrc_rva = mem_r32(c, base + pe_off + 24u + 112u);
    uint32_t rsrc_sz  = mem_r32(c, base + pe_off + 24u + 116u);
    if (!rsrc_rva || !rsrc_sz) return 0u;

    uint32_t rsrc_base = base + rsrc_rva;
    bool is_dir = false;
    uint32_t lvl1 = rsrc_find_child(c, rsrc_base, rsrc_base, lp_type, &is_dir);
    if (!lvl1 || !is_dir) return 0u;
    uint32_t lvl2 = rsrc_find_child(c, rsrc_base, lvl1, lp_name, &is_dir);
    if (!lvl2 || !is_dir) return 0u;
    uint32_t leaf = rsrc_find_child(c, rsrc_base, lvl2, 0xFFFFFFFFu, &is_dir);
    if (!leaf || is_dir) return 0u;
    return leaf; /* VA of IMAGE_RESOURCE_DATA_ENTRY */
}

static bool handle_kernel32_impl(CPU *c, const char *sym) {
    if (strcmp(sym, "FindResourceA") == 0) {
        uint32_t hmod = d_arg(c, 1), name = d_arg(c, 2), type = d_arg(c, 3);
        uint32_t hrsrc = pe_find_resource(c, hmod, name, type);
        RA2_LOG(RA2_LOG_DIAG, "[DIAG] FindResourceA(mod=0x%x, name=0x%x, type=0x%x) -> 0x%x\n",
                hmod, name, type, hrsrc);
        d_stdcall_ret(c, 3, hrsrc);
        return true;
    }
    if (strcmp(sym, "LoadResource") == 0) {
        uint32_t hmod = d_arg(c, 1), hrsrc = d_arg(c, 2);
        uint32_t res_va = 0u;
        if (hrsrc) {
            uint32_t base = hmod ? hmod : 0x00400000u;
            uint32_t data_rva = mem_r32(c, hrsrc);
            if (data_rva) res_va = base + data_rva;
        }
        d_stdcall_ret(c, 2, res_va);
        return true;
    }
    if (strcmp(sym, "LockResource") == 0) {
        uint32_t hdata = d_arg(c, 1);
        d_stdcall_ret(c, 1, hdata);
        return true;
    }
    return false;
}

bool win32_dialog_handle_kernel32(CPU *c, const char *sym) {
    uint32_t outer = g_ret_val;
    bool outer_set = g_ret_set;
    bool handled = handle_kernel32_impl(c, sym);
    g_ret_val = outer;
    g_ret_set = outer_set;
    return handled;
}

/* ---- DLGTEMPLATE / DLGTEMPLATEEX Parser --------------------------------- */

static uint32_t read_dlg_sz_or_ord(CPU *c, uint32_t pos, char *out, size_t out_cap, uint16_t *out_ord) {
    if (out && out_cap > 0) out[0] = '\0';
    if (out_ord) *out_ord = 0u;
    uint16_t w = mem_r16(c, pos);
    if (w == 0u) return pos + 2u;
    if (w == 0xFFFFu) {
        uint16_t ord = mem_r16(c, pos + 2u);
        if (out_ord) *out_ord = ord;
        return pos + 4u;
    }
    size_t n = 0;
    while (1) {
        uint16_t ch = mem_r16(c, pos);
        pos += 2u;
        if (ch == 0u) break;
        if (out && n + 1 < out_cap) {
            out[n++] = (ch < 0x80u) ? (char)ch : '?';
        }
    }
    if (out && out_cap > 0) out[n] = '\0';
    return pos;
}

static inline int32_t dlu_to_px_x(int32_t dlu) { return (dlu * 6 + 2) / 4; }
static inline int32_t dlu_to_px_y(int32_t dlu) { return (dlu * 13 + 4) / 8; }

static void atom_to_class(uint16_t ord, char *out, size_t cap) {
    const char *name = "Static";
    switch (ord) {
        case 0x0080u: name = "Button";    break;
        case 0x0081u: name = "Edit";      break;
        case 0x0082u: name = "Static";    break;
        case 0x0083u: name = "ListBox";   break;
        case 0x0084u: name = "ScrollBar"; break;
        case 0x0085u: name = "ComboBox";  break;
        default: break;
    }
    snprintf(out, cap, "%s", name);
}

static const char *find_known_control_class(const char *name) {
    static const char *const known[] = {
        "Button", "Edit", "Static", "ListBox", "ScrollBar", "ComboBox",
        "msctls_trackbar32", "msctls_progress32", "msctls_hotkey32",
        "msctls_updown32", "msctls_statusbar32", "SysListView32",
        "SysTreeView32", "SysTabControl32", "SysHeader32", "tooltips_class32",
    };
    if (!name || !name[0]) return NULL;
    for (size_t i = 0; i < sizeof(known) / sizeof(known[0]); ++i) {
        if (strcasecmp(known[i], name) == 0) return known[i];
    }
    return NULL;
}

/* GetClassNameA reports the registered spelling of a class, not the spelling in
 * the dialog template. The game compares these names case-sensitively. */
static void set_class_name(ra2_win_t *w, const char *name) {
    const char *known_canon = find_known_control_class(name);
    const char *canon = known_canon ? known_canon : name;
    if (canon == name) {
        for (uint32_t i = 0; i < RA2_MAX_CLASSES; ++i) {
            if (g_classes[i].used && strcasecmp(g_classes[i].name, name) == 0) {
                canon = g_classes[i].name;
                break;
            }
        }
    }
    snprintf(w->class_name, sizeof(w->class_name), "%s", canon);
    w->tb_min = 0;
    w->tb_max = 100;
    w->tb_pos = 0;
}

static int32_t tb_clamp(const ra2_win_t *w, int32_t v) {
    if (v > w->tb_max) v = w->tb_max;
    if (v < w->tb_min) v = w->tb_min;
    return v;
}

/* Minimal trackbar state. Game proc 0x61d950 divides by the range it reads back
 * from this proc, so the default range must be nonzero. */
static bool trackbar_msg(ra2_win_t *w, uint32_t msg, uint32_t lp, uint32_t *ret) {
    *ret = 0u;
    switch (msg) {
    case 0x0400u: *ret = (uint32_t)w->tb_pos; return true; /* TBM_GETPOS */
    case 0x0401u: *ret = (uint32_t)w->tb_min; return true; /* TBM_GETRANGEMIN */
    case 0x0402u: *ret = (uint32_t)w->tb_max; return true; /* TBM_GETRANGEMAX */
    case 0x0405u: w->tb_pos = tb_clamp(w, (int32_t)lp); return true; /* TBM_SETPOS */
    case 0x0406u: /* TBM_SETRANGE */
        w->tb_min = (int16_t)(lp & 0xFFFFu);
        w->tb_max = (int16_t)(lp >> 16);
        break;
    case 0x0407u: w->tb_min = (int32_t)lp; break; /* TBM_SETRANGEMIN */
    case 0x0408u: w->tb_max = (int32_t)lp; break; /* TBM_SETRANGEMAX */
    default: return false;
    }
    w->tb_pos = tb_clamp(w, w->tb_pos);
    return true;
}

static bool cb_has_strings(const ra2_win_t *w) {
    return ((w->style & (W32_CBS_OWNERDRAWFIXED | W32_CBS_OWNERDRAWVARIABLE)) == 0u) ||
           ((w->style & W32_CBS_HASSTRINGS) != 0u);
}

static ra2_cb_state_t *cb_ensure(ra2_win_t *w) {
    if (w->cb) return w->cb;
    ra2_cb_state_t *cb = (ra2_cb_state_t *)calloc(1, sizeof(*cb));
    if (!cb) return NULL;
    cb->cur_sel     = -1;
    cb->item_height = RA2_CB_DEFAULT_ITEM_H;
    cb->sel_height  = RA2_CB_DEFAULT_ITEM_H;
    w->cb = cb;
    return cb;
}

static bool cb_is_dropdown(const ra2_win_t *w) {
    if (!w || strcasecmp(w->class_name, "ComboBox") != 0) return false;
    uint32_t kind = w->style & 0x3u;
    return kind == 0x2u || kind == 0x3u; /* CBS_DROPDOWN / CBS_DROPDOWNLIST */
}

static void cb_apply_height(ra2_win_t *w, int32_t requested_h) {
    if (!cb_is_dropdown(w)) {
        w->h = requested_h;
        return;
    }
    int32_t closed_h = (w->cb ? w->cb->sel_height : RA2_CB_DEFAULT_ITEM_H) + 6;
    if (requested_h > closed_h) {
        ra2_cb_state_t *cb = cb_ensure(w);
        if (cb) cb->drop_height = requested_h;
        w->h = closed_h;
    } else {
        w->h = requested_h;
    }
}

static bool cb_reserve(ra2_cb_state_t *cb, uint32_t need) {
    if (need > RA2_CB_MAX_ITEMS) return false;
    if (need <= cb->cap) return true;
    uint32_t ncap = cb->cap ? cb->cap * 2u : 16u;
    while (ncap < need) ncap *= 2u;
    if (ncap > RA2_CB_MAX_ITEMS) ncap = RA2_CB_MAX_ITEMS;
    ra2_cb_item_t *ni = (ra2_cb_item_t *)realloc(cb->items, (size_t)ncap * sizeof(*ni));
    if (!ni) return false;
    cb->items = ni;
    cb->cap   = ncap;
    return true;
}

static uint32_t cb_find_item(const CPU *c, const ra2_win_t *w, uint32_t start_after, uint32_t lp, bool exact) {
    const ra2_cb_state_t *cb = w->cb;
    if (!cb || cb->count == 0u) return W32_CB_ERR;
    uint32_t start = ((int32_t)start_after < 0 || start_after + 1u >= cb->count) ? 0u : (start_after + 1u);
    if (cb_has_strings(w)) {
        const char *needle = lp ? (const char *)(c->mem + lp) : "";
        size_t nlen = strlen(needle);
        for (uint32_t k = 0; k < cb->count; ++k) {
            uint32_t idx = (start + k) % cb->count;
            const char *hay = cb->items[idx].text ? cb->items[idx].text : "";
            if (exact ? (strcasecmp(hay, needle) == 0) : (strncasecmp(hay, needle, nlen) == 0)) {
                return idx;
            }
        }
    } else {
        for (uint32_t k = 0; k < cb->count; ++k) {
            uint32_t idx = (start + k) % cb->count;
            if (cb->items[idx].data == lp) return idx;
        }
    }
    return W32_CB_ERR;
}

static uint32_t cb_insert_at(const CPU *c, ra2_win_t *w, uint32_t idx, uint32_t lp) {
    ra2_cb_state_t *cb = cb_ensure(w);
    if (!cb || !cb_reserve(cb, cb->count + 1u)) return W32_CB_ERRSPACE;
    bool has_str = cb_has_strings(w);
    char *copy = NULL;
    if (has_str) {
        const char *s = lp ? (const char *)(c->mem + lp) : "";
        size_t len = strlen(s);
        copy = (char *)malloc(len + 1u);
        if (!copy) return W32_CB_ERRSPACE;
        memcpy(copy, s, len + 1u);
    }
    if (idx < cb->count) {
        memmove(&cb->items[idx + 1u], &cb->items[idx], (size_t)(cb->count - idx) * sizeof(ra2_cb_item_t));
    }
    cb->items[idx].text = copy;
    cb->items[idx].data = has_str ? 0u : lp;
    cb->count++;
    if (cb->cur_sel >= (int32_t)idx) cb->cur_sel++;
    return idx;
}

static bool combobox_msg(CPU *c, ra2_win_t *w, uint32_t msg, uint32_t wp, uint32_t lp, uint32_t *ret) {
    ra2_cb_state_t *cb = w->cb;
    switch (msg) {
    case W32_CB_GETEDITSEL:
        if (wp) mem_w32(c, wp, 0u);
        if (lp) mem_w32(c, lp, 0u);
        *ret = 0u;
        return true;
    case W32_CB_LIMITTEXT:
    case W32_CB_SETEDITSEL:
        *ret = 1u;
        return true;
    case W32_CB_DIR:
        *ret = W32_CB_ERR;
        return true;
    case W32_CB_ADDSTRING: {
        cb = cb_ensure(w);
        if (!cb) { *ret = W32_CB_ERRSPACE; return true; }
        uint32_t idx = cb->count;
        if ((w->style & W32_CBS_SORT) != 0u && cb_has_strings(w)) {
            const char *s = lp ? (const char *)(c->mem + lp) : "";
            for (uint32_t i = 0; i < cb->count; ++i) {
                const char *cur = cb->items[i].text ? cb->items[i].text : "";
                if (strcasecmp(cur, s) > 0) { idx = i; break; }
            }
        }
        *ret = cb_insert_at(c, w, idx, lp);
        return true;
    }
    case W32_CB_INSERTSTRING: {
        cb = cb_ensure(w);
        if (!cb) { *ret = W32_CB_ERRSPACE; return true; }
        int32_t pos = (int32_t)wp;
        uint32_t idx;
        if (pos == -1 || pos == (int32_t)cb->count) idx = cb->count;
        else if (pos >= 0 && (uint32_t)pos < cb->count) idx = (uint32_t)pos;
        else { *ret = W32_CB_ERR; return true; }
        *ret = cb_insert_at(c, w, idx, lp);
        return true;
    }
    case W32_CB_DELETESTRING:
        if (!cb || wp >= cb->count) { *ret = W32_CB_ERR; return true; }
        free(cb->items[wp].text);
        if (wp + 1u < cb->count) {
            memmove(&cb->items[wp], &cb->items[wp + 1u], (size_t)(cb->count - wp - 1u) * sizeof(ra2_cb_item_t));
        }
        cb->count--;
        if (cb->cur_sel == (int32_t)wp) {
            cb->cur_sel = -1;
            w->text[0] = '\0';
        } else if (cb->cur_sel > (int32_t)wp) {
            cb->cur_sel--;
        }
        if (cb->top_index > 0u && cb->top_index >= cb->count) {
            cb->top_index = cb->count ? (cb->count - 1u) : 0u;
        }
        *ret = cb->count;
        return true;
    case W32_CB_RESETCONTENT:
        if (cb) {
            for (uint32_t i = 0; i < cb->count; ++i) free(cb->items[i].text);
            cb->count     = 0u;
            cb->cur_sel   = -1;
            cb->top_index = 0u;
        }
        w->text[0] = '\0';
        *ret = 0u;
        return true;
    case W32_CB_GETCOUNT:
        *ret = cb ? cb->count : 0u;
        return true;
    case W32_CB_GETCURSEL:
        *ret = cb ? (uint32_t)cb->cur_sel : W32_CB_ERR;
        return true;
    case W32_CB_SETCURSEL: {
        int32_t idx = (int32_t)wp;
        if (idx == -1) {
            if (cb) cb->cur_sel = -1;
            w->text[0] = '\0';
            *ret = W32_CB_ERR;
            return true;
        }
        if (!cb || idx < 0 || (uint32_t)idx >= cb->count) { *ret = W32_CB_ERR; return true; }
        cb->cur_sel = idx;
        if (cb_has_strings(w)) {
            snprintf(w->text, sizeof(w->text), "%s", cb->items[idx].text ? cb->items[idx].text : "");
        }
        *ret = (uint32_t)idx;
        return true;
    }
    case W32_CB_GETLBTEXT:
        if (!cb || wp >= cb->count) { *ret = W32_CB_ERR; return true; }
        if (cb_has_strings(w)) {
            const char *s = cb->items[wp].text ? cb->items[wp].text : "";
            size_t len = strlen(s);
            if (lp) memcpy(c->mem + lp, s, len + 1u);
            *ret = (uint32_t)len;
        } else {
            if (lp) mem_w32(c, lp, cb->items[wp].data);
            *ret = 4u;
        }
        return true;
    case W32_CB_GETLBTEXTLEN:
        if (!cb || wp >= cb->count) { *ret = W32_CB_ERR; return true; }
        if (cb_has_strings(w)) {
            const char *s = cb->items[wp].text ? cb->items[wp].text : "";
            *ret = (uint32_t)strlen(s);
        } else {
            *ret = 4u;
        }
        return true;
    case W32_CB_GETITEMDATA:
        if (!cb || wp >= cb->count) { *ret = W32_CB_ERR; return true; }
        *ret = cb->items[wp].data;
        return true;
    case W32_CB_SETITEMDATA:
        if (!cb || wp >= cb->count) { *ret = W32_CB_ERR; return true; }
        cb->items[wp].data = lp;
        *ret = 0u;
        return true;
    case W32_CB_FINDSTRING:
        *ret = cb_find_item(c, w, wp, lp, false);
        return true;
    case W32_CB_FINDSTRINGEXACT:
        *ret = cb_find_item(c, w, wp, lp, true);
        return true;
    case W32_CB_SELECTSTRING: {
        uint32_t idx = cb_find_item(c, w, wp, lp, false);
        if (idx != W32_CB_ERR && cb) {
            cb->cur_sel = (int32_t)idx;
            if (cb_has_strings(w)) {
                snprintf(w->text, sizeof(w->text), "%s", cb->items[idx].text ? cb->items[idx].text : "");
            }
        }
        *ret = idx;
        return true;
    }
    case W32_CB_SHOWDROPDOWN:
        cb = cb_ensure(w);
        if (cb) cb->dropped = (wp != 0u);
        *ret = 1u;
        return true;
    case W32_CB_GETDROPPEDSTATE:
        *ret = (cb && cb->dropped) ? 1u : 0u;
        return true;
    case W32_CB_GETDROPPEDCONTROLRECT:
        if (lp) {
            int32_t dh = (cb && cb->drop_height > w->h) ? cb->drop_height : w->h;
            mem_w32(c, lp +  0u, (uint32_t)w->x);
            mem_w32(c, lp +  4u, (uint32_t)w->y);
            mem_w32(c, lp +  8u, (uint32_t)(w->x + w->w));
            mem_w32(c, lp + 12u, (uint32_t)(w->y + dh));
        }
        *ret = 1u;
        return true;
    case W32_CB_SETITEMHEIGHT: {
        int32_t h = (int32_t)lp;
        if (h <= 0) { *ret = W32_CB_ERR; return true; }
        cb = cb_ensure(w);
        if (!cb) { *ret = W32_CB_ERR; return true; }
        if ((int32_t)wp == -1) {
            cb->sel_height = h;
            if (cb_is_dropdown(w)) w->h = h + 6;
        } else {
            cb->item_height = h;
        }
        *ret = 0u;
        return true;
    }
    case W32_CB_GETITEMHEIGHT:
        if ((int32_t)wp == -1) *ret = cb ? (uint32_t)cb->sel_height : (uint32_t)RA2_CB_DEFAULT_ITEM_H;
        else *ret = cb ? (uint32_t)cb->item_height : (uint32_t)RA2_CB_DEFAULT_ITEM_H;
        return true;
    case W32_CB_SETEXTENDEDUI:
        cb = cb_ensure(w);
        if (cb) cb->extended_ui = (wp != 0u);
        *ret = 0u;
        return true;
    case W32_CB_GETEXTENDEDUI:
        *ret = (cb && cb->extended_ui) ? 1u : 0u;
        return true;
    case W32_CB_GETTOPINDEX:
        *ret = cb ? cb->top_index : 0u;
        return true;
    case W32_CB_SETTOPINDEX:
        if (!cb || wp >= cb->count) { *ret = W32_CB_ERR; return true; }
        cb->top_index = wp;
        *ret = 0u;
        return true;
    case W32_CB_GETDROPPEDWIDTH:
        *ret = (cb && cb->dropped_width > 0) ? (uint32_t)cb->dropped_width : (uint32_t)w->w;
        return true;
    case W32_CB_SETDROPPEDWIDTH:
        if ((int32_t)wp <= 0) { *ret = W32_CB_ERR; return true; }
        cb = cb_ensure(w);
        if (!cb) { *ret = W32_CB_ERR; return true; }
        cb->dropped_width = (int32_t)wp;
        *ret = (uint32_t)cb->dropped_width;
        return true;
    default:
        return false;
    }
}


static bool lb_has_strings(const ra2_win_t *w) {
    return ((w->style & (W32_LBS_OWNERDRAWFIXED | W32_LBS_OWNERDRAWVARIABLE)) == 0u) ||
           ((w->style & W32_LBS_HASSTRINGS) != 0u);
}

static bool lb_multi(const ra2_win_t *w) {
    return (w->style & (W32_LBS_MULTIPLESEL | W32_LBS_EXTENDEDSEL)) != 0u;
}

static ra2_lb_state_t *lb_ensure(ra2_win_t *w) {
    if (w->lb) return w->lb;
    ra2_lb_state_t *lb = (ra2_lb_state_t *)calloc(1, sizeof(*lb));
    if (!lb) return NULL;
    lb->cur_sel = -1;
    lb->caret = 0;
    lb->anchor = 0;
    lb->item_height = RA2_LB_DEFAULT_ITEM_H;
    w->lb = lb;
    return lb;
}

static bool lb_reserve(ra2_lb_state_t *lb, uint32_t need) {
    if (need > RA2_LB_MAX_ITEMS) return false;
    if (need <= lb->cap) return true;
    uint32_t ncap = lb->cap ? lb->cap * 2u : 16u;
    while (ncap < need) ncap *= 2u;
    if (ncap > RA2_LB_MAX_ITEMS) ncap = RA2_LB_MAX_ITEMS;
    ra2_lb_item_t *ni = (ra2_lb_item_t *)realloc(lb->items, (size_t)ncap * sizeof(*ni));
    if (!ni) return false;
    lb->items = ni;
    lb->cap = ncap;
    return true;
}

static uint32_t lb_insert_at(const CPU *c, ra2_win_t *w, uint32_t idx, uint32_t lp) {
    ra2_lb_state_t *lb = lb_ensure(w);
    if (!lb || !lb_reserve(lb, lb->count + 1u)) return W32_LB_ERRSPACE;
    bool has_str = lb_has_strings(w);
    char *copy = NULL;
    if (has_str) {
        const char *src = lp ? (const char *)(c->mem + lp) : "";
        size_t len = strlen(src);
        copy = (char *)malloc(len + 1u);
        if (!copy) return W32_LB_ERRSPACE;
        memcpy(copy, src, len + 1u);
    }
    if (idx < lb->count) {
        memmove(&lb->items[idx + 1u], &lb->items[idx], (size_t)(lb->count - idx) * sizeof(ra2_lb_item_t));
    }
    lb->items[idx].text = copy;
    lb->items[idx].data = has_str ? 0u : lp;
    lb->items[idx].selected = 0u;
    lb->items[idx].height = lb->item_height;
    lb->count++;
    if (lb->cur_sel >= (int32_t)idx) lb->cur_sel++;
    return idx;
}

static uint32_t lb_find_item(const CPU *c, const ra2_win_t *w, uint32_t start_after, uint32_t lp, bool exact) {
    const ra2_lb_state_t *lb = w->lb;
    if (!lb || lb->count == 0u) return W32_LB_ERR;
    uint32_t start = ((int32_t)start_after < 0 || start_after + 1u >= lb->count) ? 0u : (start_after + 1u);
    if (lb_has_strings(w)) {
        const char *needle = lp ? (const char *)(c->mem + lp) : "";
        size_t nlen = strlen(needle);
        for (uint32_t k = 0; k < lb->count; ++k) {
            uint32_t idx = (start + k) % lb->count;
            const char *hay = lb->items[idx].text ? lb->items[idx].text : "";
            if (exact ? (strcasecmp(hay, needle) == 0) : (strncasecmp(hay, needle, nlen) == 0)) return idx;
        }
    } else {
        for (uint32_t k = 0; k < lb->count; ++k) {
            uint32_t idx = (start + k) % lb->count;
            if (lb->items[idx].data == lp) return idx;
        }
    }
    return W32_LB_ERR;
}

static void lb_clear_items(ra2_lb_state_t *lb) {
    if (!lb) return;
    for (uint32_t i = 0; i < lb->count; ++i) {
        free(lb->items[i].text);
        lb->items[i].text = NULL;
    }
    lb->count = 0u;
    lb->cur_sel = -1;
    lb->top_index = 0u;
    lb->caret = 0;
    lb->anchor = 0;
}

static bool listbox_msg(CPU *c, ra2_win_t *w, uint32_t msg, uint32_t wp, uint32_t lp, uint32_t *ret) {
    ra2_lb_state_t *lb = w->lb;
    switch (msg) {
    case 0x0180u: { /* LB_ADDSTRING */
        lb = lb_ensure(w);
        if (!lb) { *ret = W32_LB_ERRSPACE; return true; }
        uint32_t idx = lb->count;
        if ((w->style & W32_LBS_SORT) != 0u && lb_has_strings(w)) {
            const char *src = lp ? (const char *)(c->mem + lp) : "";
            for (uint32_t i = 0; i < lb->count; ++i) {
                const char *cur = lb->items[i].text ? lb->items[i].text : "";
                if (strcasecmp(cur, src) > 0) { idx = i; break; }
            }
        }
        *ret = lb_insert_at(c, w, idx, lp);
        return true;
    }
    case 0x0181u: { /* LB_INSERTSTRING */
        lb = lb_ensure(w);
        if (!lb) { *ret = W32_LB_ERRSPACE; return true; }
        int32_t pos = (int32_t)wp;
        uint32_t idx;
        if (pos == -1 || pos == (int32_t)lb->count) idx = lb->count;
        else if (pos >= 0 && (uint32_t)pos < lb->count) idx = (uint32_t)pos;
        else { *ret = W32_LB_ERR; return true; }
        *ret = lb_insert_at(c, w, idx, lp);
        return true;
    }
    case 0x0182u: /* LB_DELETESTRING */
        if (!lb || wp >= lb->count) { *ret = W32_LB_ERR; return true; }
        free(lb->items[wp].text);
        if (wp + 1u < lb->count) {
            memmove(&lb->items[wp], &lb->items[wp + 1u], (size_t)(lb->count - wp - 1u) * sizeof(ra2_lb_item_t));
        }
        lb->count--;
        if (lb->cur_sel == (int32_t)wp) lb->cur_sel = -1;
        else if (lb->cur_sel > (int32_t)wp) lb->cur_sel--;
        if (lb->top_index > 0u && lb->top_index >= lb->count) lb->top_index = lb->count ? lb->count - 1u : 0u;
        *ret = lb->count;
        return true;
    case 0x0184u: /* LB_RESETCONTENT */
        lb_clear_items(lb);
        *ret = 0u;
        return true;
    case 0x0185u: { /* LB_SETSEL */
        if (!lb) { *ret = W32_LB_ERR; return true; }
        int32_t idx = (int32_t)lp;
        uint32_t on = wp ? 1u : 0u;
        if (idx == -1) {
            for (uint32_t i = 0; i < lb->count; ++i) lb->items[i].selected = on;
            *ret = 0u;
            return true;
        }
        if (idx < 0 || (uint32_t)idx >= lb->count) { *ret = W32_LB_ERR; return true; }
        lb->items[idx].selected = on;
        *ret = 0u;
        return true;
    }
    case 0x0186u: { /* LB_SETCURSEL */
        int32_t idx = (int32_t)wp;
        if (idx == -1) {
            if (lb) {
                lb->cur_sel = -1;
                for (uint32_t i = 0; i < lb->count; ++i) lb->items[i].selected = 0u;
            }
            *ret = W32_LB_ERR;
            return true;
        }
        if (!lb || idx < 0 || (uint32_t)idx >= lb->count) { *ret = W32_LB_ERR; return true; }
        lb->cur_sel = idx;
        lb->caret = idx;
        if (!lb_multi(w)) {
            for (uint32_t i = 0; i < lb->count; ++i) lb->items[i].selected = (i == (uint32_t)idx) ? 1u : 0u;
        } else {
            lb->items[idx].selected = 1u;
        }
        *ret = (uint32_t)idx;
        return true;
    }
    case 0x0187u: /* LB_GETSEL */
        if (!lb || wp >= lb->count) { *ret = W32_LB_ERR; return true; }
        if (lb_multi(w)) *ret = lb->items[wp].selected ? 1u : 0u;
        else *ret = (lb->cur_sel == (int32_t)wp) ? 1u : 0u;
        return true;
    case 0x0188u: /* LB_GETCURSEL */
        *ret = lb ? (uint32_t)lb->cur_sel : W32_LB_ERR;
        return true;
    case 0x0189u: /* LB_GETTEXT */
        if (!lb || wp >= lb->count || !lp) { *ret = W32_LB_ERR; return true; }
        if (lb_has_strings(w)) {
            const char *src = lb->items[wp].text ? lb->items[wp].text : "";
            size_t len = strlen(src);
            memcpy(c->mem + lp, src, len + 1u);
            *ret = (uint32_t)len;
        } else {
            mem_w32(c, lp, lb->items[wp].data);
            *ret = 4u;
        }
        return true;
    case 0x018Au: /* LB_GETTEXTLEN */
        if (!lb || wp >= lb->count) { *ret = W32_LB_ERR; return true; }
        if (lb_has_strings(w)) *ret = (uint32_t)strlen(lb->items[wp].text ? lb->items[wp].text : "");
        else *ret = 4u;
        return true;
    case 0x018Bu: /* LB_GETCOUNT */
        *ret = lb ? lb->count : 0u;
        return true;
    case 0x018Cu: { /* LB_SELECTSTRING */
        uint32_t idx = lb_find_item(c, w, wp, lp, false);
        if (idx != W32_LB_ERR && lb) {
            lb->cur_sel = (int32_t)idx;
            lb->caret = (int32_t)idx;
            lb->items[idx].selected = 1u;
        }
        *ret = idx;
        return true;
    }
    case 0x018Du: /* LB_DIR */
        *ret = W32_LB_ERR;
        return true;
    case 0x018Eu: /* LB_GETTOPINDEX */
        *ret = lb ? lb->top_index : 0u;
        return true;
    case 0x018Fu: /* LB_FINDSTRING */
        *ret = lb_find_item(c, w, wp, lp, false);
        return true;
    case 0x0190u: { /* LB_GETSELCOUNT */
        if (!lb) { *ret = 0u; return true; }
        uint32_t n = 0u;
        for (uint32_t i = 0; i < lb->count; ++i) if (lb->items[i].selected) n++;
        *ret = n;
        return true;
    }
    case 0x0191u: { /* LB_GETSELITEMS */
        if (!lb || !lp) { *ret = W32_LB_ERR; return true; }
        uint32_t n = 0u;
        for (uint32_t i = 0; i < lb->count && n < wp; ++i) {
            if (lb->items[i].selected) {
                mem_w32(c, lp + n * 4u, i);
                n++;
            }
        }
        *ret = n;
        return true;
    }
    case 0x0197u: /* LB_SETTOPINDEX */
        lb = lb_ensure(w);
        if (!lb || (lb->count && wp >= lb->count)) { *ret = W32_LB_ERR; return true; }
        lb->top_index = wp;
        *ret = 0u;
        return true;
    case 0x0198u: { /* LB_GETITEMRECT */
        if (!lb || wp >= lb->count || !lp) { *ret = W32_LB_ERR; return true; }
        bool variable = (w->style & W32_LBS_OWNERDRAWVARIABLE) != 0u;
        int32_t ih = (variable && lb->items[wp].height > 0) ? lb->items[wp].height : lb->item_height;
        int32_t top = 0;
        for (uint32_t i = lb->top_index; i < wp; ++i) {
            int32_t h = (variable && lb->items[i].height > 0) ? lb->items[i].height : lb->item_height;
            top += h;
        }
        if (wp < lb->top_index) top = -ih;
        mem_w32(c, lp + 0u, 0u);
        mem_w32(c, lp + 4u, (uint32_t)top);
        mem_w32(c, lp + 8u, (uint32_t)w->w);
        mem_w32(c, lp + 12u, (uint32_t)(top + ih));
        *ret = 0u;
        return true;
    }
    case 0x0199u: /* LB_GETITEMDATA */
        if (!lb || wp >= lb->count) { *ret = W32_LB_ERR; return true; }
        *ret = lb->items[wp].data;
        return true;
    case 0x019Au: /* LB_SETITEMDATA */
        if (!lb || wp >= lb->count) { *ret = W32_LB_ERR; return true; }
        lb->items[wp].data = lp;
        *ret = 0u;
        return true;
    case 0x019Bu: { /* LB_SELITEMRANGE */
        if (!lb) { *ret = W32_LB_ERR; return true; }
        uint32_t first = lp & 0xFFFFu;
        uint32_t last = (lp >> 16) & 0xFFFFu;
        if (first > last) { uint32_t t = first; first = last; last = t; }
        for (uint32_t i = first; i <= last && i < lb->count; ++i) lb->items[i].selected = wp ? 1u : 0u;
        *ret = 0u;
        return true;
    }
    case 0x019Cu: /* LB_SETANCHORINDEX */
        lb = lb_ensure(w);
        if (!lb) { *ret = W32_LB_ERR; return true; }
        lb->anchor = (int32_t)wp;
        *ret = 0u;
        return true;
    case 0x019Du: /* LB_GETANCHORINDEX */
        *ret = lb ? (uint32_t)lb->anchor : 0u;
        return true;
    case 0x019Eu: /* LB_SETCARETINDEX */
        lb = lb_ensure(w);
        if (!lb || (lb->count && wp >= lb->count)) { *ret = W32_LB_ERR; return true; }
        lb->caret = (int32_t)wp;
        *ret = 0u;
        return true;
    case 0x019Fu: /* LB_GETCARETINDEX */
        *ret = lb ? (uint32_t)lb->caret : 0u;
        return true;
    case 0x01A0u: { /* LB_SETITEMHEIGHT */
        int32_t h = (int32_t)(lp & 0xFFFFu);
        if (h <= 0) { *ret = W32_LB_ERR; return true; }
        lb = lb_ensure(w);
        if (!lb) { *ret = W32_LB_ERR; return true; }
        if ((w->style & W32_LBS_OWNERDRAWVARIABLE) != 0u && wp < lb->count) lb->items[wp].height = h;
        else lb->item_height = h;
        *ret = 0u;
        return true;
    }
    case 0x01A1u: /* LB_GETITEMHEIGHT */
        if (lb && (w->style & W32_LBS_OWNERDRAWVARIABLE) != 0u && wp < lb->count && lb->items[wp].height > 0) {
            *ret = (uint32_t)lb->items[wp].height;
        } else {
            *ret = lb ? (uint32_t)lb->item_height : (uint32_t)RA2_LB_DEFAULT_ITEM_H;
        }
        return true;
    case 0x01A2u: /* LB_FINDSTRINGEXACT */
        *ret = lb_find_item(c, w, wp, lp, true);
        return true;
    case 0x01A8u: /* LB_INITSTORAGE */
        lb = lb_ensure(w);
        if (!lb || !lb_reserve(lb, wp)) { *ret = W32_LB_ERRSPACE; return true; }
        *ret = lb->cap;
        return true;
    case 0x01A9u: { /* LB_ITEMFROMPOINT */
        int32_t y = (int16_t)((lp >> 16) & 0xFFFFu);
        int32_t ih = lb ? lb->item_height : RA2_LB_DEFAULT_ITEM_H;
        if (ih <= 0) ih = RA2_LB_DEFAULT_ITEM_H;
        uint32_t idx = lb ? lb->top_index + (uint32_t)(y < 0 ? 0 : y / ih) : 0u;
        bool outside = !lb || idx >= lb->count;
        if (outside && lb && lb->count) idx = lb->count - 1u;
        *ret = (idx & 0xFFFFu) | (outside ? 0x10000u : 0u);
        return true;
    }
    default:
        return false;
    }
}

/* ---- Default Window / Dialog Message Dispatch --------------------------- */

static uint32_t def_window_proc(CPU *c, ra2_win_t *w, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (!w) return 0u;
    if (msg == W32_WM_SETTEXT) {
        if (lp) snprintf(w->text, sizeof(w->text), "%s", (const char *)(c->mem + lp));
        else w->text[0] = '\0';
        return 1u;
    }
    if (msg == W32_WM_GETTEXT) {
        uint32_t mx = wp;
        if (lp && mx > 0u) {
            size_t len = strlen(w->text);
            if (len >= mx) len = mx - 1u;
            memcpy(c->mem + lp, w->text, len);
            c->mem[lp + len] = 0;
            return (uint32_t)len;
        }
        return 0u;
    }
    if (msg == W32_WM_GETTEXTLENGTH) {
        return (uint32_t)strlen(w->text);
    }
    if (msg == W32_WM_NCCREATE) return 1u;
    if (msg == W32_WM_CREATE) return 0u;
    if (msg == W32_WM_NCHITTEST) return W32_HTCLIENT;
    if (msg == W32_WM_ERASEBKGND) return 1u;
    if (msg >= 0x0400u && msg <= 0x0408u && strcmp(w->class_name, "msctls_trackbar32") == 0) {
        uint32_t r;
        if (trackbar_msg(w, msg, lp, &r)) return r;
    }
    if (msg >= 0x0140u && msg <= 0x0160u && strcmp(w->class_name, "ComboBox") == 0) {
        uint32_t r;
        if (combobox_msg(c, w, msg, wp, lp, &r)) return r;
    }
    if (msg >= 0x0180u && msg <= 0x01B1u && strcasecmp(w->class_name, "ListBox") == 0) {
        uint32_t r;
        if (listbox_msg(c, w, msg, wp, lp, &r)) return r;
    }
    if (msg == W32_BM_GETCHECK) return w->check_state;
    if (msg == W32_BM_SETCHECK) { w->check_state = wp; return 0u; }

    if (msg == W32_WM_CAPTURECHANGED) {
        if (g_pressed_btn_hwnd == w->hwnd) g_pressed_btn_hwnd = 0u;
        if (g_btn_capture_hwnd == w->hwnd) g_btn_capture_hwnd = 0u;
        return 0u;
    }

    /* Default Button press -> record pressed button & acquire internal capture unless game holds capture */
    if ((msg == W32_WM_LBUTTONDOWN || msg == W32_WM_LBUTTONDBLCLK) &&
        strcasecmp(w->class_name, "Button") == 0 && w->enabled) {
        g_pressed_btn_hwnd = w->hwnd;
        g_btn_capture_hwnd = (g_capture_hwnd == 0u) ? w->hwnd : 0u;
        return 0u;
    }

    /* Default Button release -> fire WM_COMMAND only if this exact button was pressed in def_window_proc
     * and pointer is still inside it. */
    if (msg == W32_WM_LBUTTONUP && strcasecmp(w->class_name, "Button") == 0 && w->parent) {
        bool was_pressed = (g_pressed_btn_hwnd == w->hwnd);
        if (was_pressed) g_pressed_btn_hwnd = 0u;
        if (g_btn_capture_hwnd == w->hwnd) g_btn_capture_hwnd = 0u;
        /* Game checkbox proc 0x6163a0 notifies on press; do not notify a second time. */
        bool guest_notified = (g_click_hwnd == w->hwnd && g_click_notified && is_check_style(w->style));
        if (was_pressed && w->enabled && !guest_notified) {
            int32_t lx = (int16_t)(lp & 0xFFFFu);
            int32_t ly = (int16_t)((lp >> 16) & 0xFFFFu);
            if (lx >= 0 && lx < w->w && ly >= 0 && ly < w->h) {
                if ((w->style & W32_BS_TYPEMASK) == W32_BS_AUTOCHECKBOX) {
                    w->check_state = (w->check_state == 0u) ? 1u : 0u;
                }
                ra2_win_t *p = find_win(w->parent);
                if (p && p->is_dialog) {
                    g_in_def_notify = true;
                    uint32_t r = win32_dialog_dispatch_msg(c, p->hwnd, W32_WM_COMMAND, w->ctrl_id & 0xFFFFu, w->hwnd);
                    g_in_def_notify = false;
                    return r;
                }
            }
        }
        return 0u;
    }
    return 0u;
}

static uint32_t call_wndproc_or_sentinel(CPU *c, uint32_t proc_va, ra2_win_t *w, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (!proc_va || proc_va == RA2_DEF_CTLPROC_SENTINEL || proc_va == RA2_DEF_BTNPROC_SENTINEL) {
        return def_window_proc(c, w, msg, wp, lp);
    }
    if (proc_va == RA2_DEF_DLGPROC_SENTINEL) {
        if (w && w->dlgproc) {
            uint32_t handled = call_guest_stdcall4(c, w->dlgproc, w->hwnd, msg, wp, lp);
            if (handled) return w->msg_result ? w->msg_result : handled;
        }
        return def_window_proc(c, w, msg, wp, lp);
    }
    return call_guest_stdcall4(c, proc_va, w ? w->hwnd : 0u, msg, wp, lp);
}

uint32_t win32_dialog_dispatch_msg(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    ra2_win_t *w = find_win(hwnd);
    if (!w) return 0u;
    if (msg == W32_WM_COMMAND) win32_dialog_note_command(hwnd, msg, wp, lp);
    if ((msg == W32_WM_LBUTTONDOWN || msg == W32_WM_LBUTTONDBLCLK) &&
        strcasecmp(w->class_name, "Button") == 0 && g_click_hwnd != hwnd) {
        g_click_hwnd     = hwnd;
        g_click_notified = false;
    }
    uint32_t r = call_wndproc_or_sentinel(c, w->wndproc, w, msg, wp, lp);
    if (msg == W32_WM_LBUTTONUP && g_click_hwnd == hwnd) {
        g_click_hwnd     = 0u;
        g_click_notified = false;
        if (g_pressed_btn_hwnd == hwnd) g_pressed_btn_hwnd = 0u;
        if (g_btn_capture_hwnd == hwnd) g_btn_capture_hwnd = 0u;
    }
    return r;
}

static uint32_t create_dialog_from_template(CPU *c, uint32_t tmpl_va, uint32_t parent_hwnd,
                                            uint32_t dlgproc_va, uint32_t lparam_init,
                                            uint32_t known_tmpl_id) {
    if (!tmpl_va) return 0u;
    uint32_t pos = tmpl_va;
    uint16_t sig = mem_r16(c, pos + 2u);
    bool is_ex = (sig == 0xFFFFu);

    uint32_t style = 0u, ex_style = 0u;
    uint16_t cdit = 0u;
    int16_t x = 0, y = 0, cx = 0, cy = 0;

    if (is_ex) {
        ex_style = mem_r32(c, pos + 8u);
        style    = mem_r32(c, pos + 12u);
        cdit     = mem_r16(c, pos + 16u);
        x        = (int16_t)mem_r16(c, pos + 18u);
        y        = (int16_t)mem_r16(c, pos + 20u);
        cx       = (int16_t)mem_r16(c, pos + 22u);
        cy       = (int16_t)mem_r16(c, pos + 24u);
        pos += 26u;
    } else {
        style    = mem_r32(c, pos + 0u);
        ex_style = mem_r32(c, pos + 4u);
        cdit     = mem_r16(c, pos + 8u);
        x        = (int16_t)mem_r16(c, pos + 10u);
        y        = (int16_t)mem_r16(c, pos + 12u);
        cx       = (int16_t)mem_r16(c, pos + 14u);
        cy       = (int16_t)mem_r16(c, pos + 16u);
        pos += 18u;
    }

    char title[256];
    uint16_t ord = 0u;
    pos = read_dlg_sz_or_ord(c, pos, NULL, 0, &ord); /* menu */
    pos = read_dlg_sz_or_ord(c, pos, NULL, 0, &ord); /* class */
    pos = read_dlg_sz_or_ord(c, pos, title, sizeof(title), &ord);
    if (style & W32_DS_SETFONT) {
        pos += is_ex ? 6u : 2u;
        pos = read_dlg_sz_or_ord(c, pos, NULL, 0, &ord); /* font name */
    }

    ra2_win_t *dlg = alloc_win();
    if (!dlg) return 0u;
    dlg->is_dialog = true;
    dlg->parent    = parent_hwnd ? parent_hwnd : RA2_MAIN_HWND;
    dlg->style     = style;
    dlg->ex_style  = ex_style;
    dlg->visible   = (style & W32_WS_VISIBLE) != 0u;
    dlg->enabled   = (style & W32_WS_DISABLED) == 0u;
    dlg->x         = dlu_to_px_x(x);
    dlg->y         = dlu_to_px_y(y);
    dlg->w         = dlu_to_px_x(cx);
    dlg->h         = dlu_to_px_y(cy);
    if (dlg->w < 1) dlg->w = 1;
    if (dlg->h < 1) dlg->h = 1;
    dlg->z_order     = g_next_z++;
    dlg->template_id = known_tmpl_id ? known_tmpl_id : (lparam_init ? (uint32_t)mem_r16(c, lparam_init) : 0u);
    dlg->dlgproc   = dlgproc_va;
    dlg->wndproc   = RA2_DEF_DLGPROC_SENTINEL;
    snprintf(dlg->class_name, sizeof(dlg->class_name), "#32770");
    snprintf(dlg->text, sizeof(dlg->text), "%s", title);

    uint32_t first_tab = 0u;
    for (uint16_t i = 0; i < cdit; ++i) {
        pos = (pos + 3u) & ~3u;
        uint32_t isty = 0u, iex = 0u, iid = 0u;
        int16_t ix = 0, iy = 0, icx = 0, icy = 0;
        if (is_ex) {
            iex  = mem_r32(c, pos + 4u);
            isty = mem_r32(c, pos + 8u);
            ix   = (int16_t)mem_r16(c, pos + 12u);
            iy   = (int16_t)mem_r16(c, pos + 14u);
            icx  = (int16_t)mem_r16(c, pos + 16u);
            icy  = (int16_t)mem_r16(c, pos + 18u);
            iid  = mem_r32(c, pos + 20u);
            pos += 24u;
        } else {
            isty = mem_r32(c, pos + 0u);
            iex  = mem_r32(c, pos + 4u);
            ix   = (int16_t)mem_r16(c, pos + 8u);
            iy   = (int16_t)mem_r16(c, pos + 10u);
            icx  = (int16_t)mem_r16(c, pos + 12u);
            icy  = (int16_t)mem_r16(c, pos + 14u);
            iid  = mem_r16(c, pos + 16u);
            pos += 18u;
        }
        char icls[64], itxt[256];
        uint16_t cls_ord = 0u, txt_ord = 0u;
        pos = read_dlg_sz_or_ord(c, pos, icls, sizeof(icls), &cls_ord);
        pos = read_dlg_sz_or_ord(c, pos, itxt, sizeof(itxt), &txt_ord);
        uint16_t extra = mem_r16(c, pos);
        pos += 2u + extra;

        ra2_win_t *ctl = alloc_win();
        if (!ctl) continue;
        ctl->parent   = dlg->hwnd;
        ctl->ctrl_id  = iid;
        ctl->style    = isty;
        ctl->ex_style = iex;
        ctl->visible  = (isty & W32_WS_VISIBLE) != 0u;
        ctl->enabled  = (isty & W32_WS_DISABLED) == 0u;
        ctl->x        = dlg->x + dlu_to_px_x(ix);
        ctl->y        = dlg->y + dlu_to_px_y(iy);
        ctl->w        = dlu_to_px_x(icx);
        if (cls_ord) atom_to_class(cls_ord, ctl->class_name, sizeof(ctl->class_name));
        else set_class_name(ctl, icls);
        cb_apply_height(ctl, dlu_to_px_y(icy));
        snprintf(ctl->text, sizeof(ctl->text), "%s", itxt);
        ctl->wndproc  = (strcasecmp(ctl->class_name, "Button") == 0)
                      ? RA2_DEF_BTNPROC_SENTINEL : RA2_DEF_CTLPROC_SENTINEL;
        if (!first_tab && (isty & W32_WS_TABSTOP)) first_tab = ctl->hwnd;
    }

    uint32_t h_dlg = dlg->hwnd;
    RA2_LOG(RA2_LOG_DIAG, "[DIAG] CreateDialogIndirectParamA -> hwnd=0x%x items=%u rect=(%d,%d,%d,%d) proc=0x%x\n",
            h_dlg, (unsigned)cdit, dlg->x, dlg->y, dlg->w, dlg->h, dlgproc_va);

    if (dlgproc_va) {
        call_guest_stdcall4(c, dlgproc_va, h_dlg, W32_WM_INITDIALOG, first_tab, lparam_init);
    }
    return h_dlg;
}

static void send_wm_destroy_preorder(CPU *c, uint32_t hwnd) {
    ra2_win_t *w = find_win(hwnd);
    if (!w || w->destroying) return;
    w->destroying = true;
    win32_dialog_dispatch_msg(c, hwnd, W32_WM_DESTROY, 0u, 0u);
    uint32_t children[RA2_MAX_WINS];
    uint32_t n = 0u;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        if (g_wins[i].used && g_wins[i].parent == hwnd && !g_wins[i].destroying) {
            children[n++] = g_wins[i].hwnd;
        }
    }
    for (uint32_t i = 0; i < n; ++i) {
        send_wm_destroy_preorder(c, children[i]);
    }
}

static void send_wm_ncdestroy_postorder(CPU *c, uint32_t hwnd) {
    ra2_win_t *self = find_win(hwnd);
    if (!self) return;
    if (!self->destroying) send_wm_destroy_preorder(c, hwnd); /* child created during WM_DESTROY */
    uint32_t children[RA2_MAX_WINS];
    uint32_t n = 0u;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        if (g_wins[i].used && g_wins[i].parent == hwnd) {
            children[n++] = g_wins[i].hwnd;
        }
    }
    for (uint32_t i = 0; i < n; ++i) {
        send_wm_ncdestroy_postorder(c, children[i]);
    }
    ra2_win_t *w = find_win(hwnd);
    if (!w) return;
    win32_dialog_dispatch_msg(c, hwnd, W32_WM_NCDESTROY, 0u, 0u);
    w = find_win(hwnd);
    if (!w) return;
    for (uint32_t ti = 0; ti < RA2_MAX_TIMERS; ++ti) {
        if (g_timers[ti].used && g_timers[ti].hwnd == hwnd) {
            g_timers[ti].used = false;
            if (g_active_timer_count > 0u) g_active_timer_count--;
        }
    }
    if (g_focus_hwnd == hwnd)       g_focus_hwnd       = RA2_MAIN_HWND;
    if (g_capture_hwnd == hwnd)     g_capture_hwnd     = 0u;
    if (g_btn_capture_hwnd == hwnd) g_btn_capture_hwnd = 0u;
    if (g_pressed_btn_hwnd == hwnd) g_pressed_btn_hwnd = 0u;
    if (g_click_hwnd == hwnd)       { g_click_hwnd = 0u; g_click_notified = false; }
    if (g_active_hwnd == hwnd)      g_active_hwnd      = RA2_MAIN_HWND;
    cb_free(w);
    lb_free(w);
    w->used = false;
    if (g_active_win_count > 0u) g_active_win_count--;
}

static void invalidate_under_popup(CPU *c, const ra2_win_t *pop);
static bool win_is_overlay(const ra2_win_t *w);

static void destroy_win_recursive(CPU *c, uint32_t hwnd) {
    ra2_win_t *w = find_win(hwnd);
    if (!w || w->destroying) return;
    ra2_win_t snap = *w;
    bool was_vis_popup = win_is_overlay(&snap) && snap.visible;
    send_wm_destroy_preorder(c, hwnd);
    send_wm_ncdestroy_postorder(c, hwnd);
    if (was_vis_popup) invalidate_under_popup(c, &snap);
}

static ra2_win_t *hit_test_child(uint32_t parent_hwnd, int32_t sx, int32_t sy, bool skip_disabled) {
    ra2_win_t *best = NULL;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        ra2_win_t *w = &g_wins[i];
        if (!w->used || w->parent != parent_hwnd || !w->visible) continue;
        if (skip_disabled && !w->enabled) continue;
        if (sx >= w->x && sx < w->x + w->w && sy >= w->y && sy < w->y + w->h) {
            best = w;
        }
    }
    return best;
}

static ra2_win_t *hit_test_popup(int32_t sx, int32_t sy, bool skip_disabled) {
    ra2_win_t *best = NULL;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        ra2_win_t *w = &g_wins[i];
        if (!w->used || !w->is_popup || !w->visible || w->destroying) continue;
        if (skip_disabled && !w->enabled) continue;
        if (sx >= w->x && sx < w->x + w->w && sy >= w->y && sy < w->y + w->h) {
            if (!best || w->z_order >= best->z_order) best = w;
        }
    }
    if (best) {
        ra2_win_t *child = hit_test_child(best->hwnd, sx, sy, skip_disabled);
        if (child) return child;
    }
    return best;
}

static void mark_win_dirty(ra2_win_t *w, const int32_t *rect4) {
    if (!w) return;
    w->dirty = true;
    w->paint_queued = true;
    if (rect4) {
        w->inv_l = rect4[0]; w->inv_t = rect4[1];
        w->inv_r = rect4[2]; w->inv_b = rect4[3];
    } else {
        w->inv_l = 0; w->inv_t = 0;
        w->inv_r = w->w; w->inv_b = w->h;
    }
}

static bool win_is_overlay(const ra2_win_t *w) {
    if (!w) return false;
    if (w->is_popup) return true;
    /* RA2 ComboDropWin is created as WS_CHILD (style 0x50010001), not WS_POPUP. */
    return strcasecmp(w->class_name, "ComboDropWin") == 0;
}

static void paint_win_now(CPU *c, ra2_win_t *w) {
    if (!c || !w || !w->used || !w->visible) return;
    uint32_t hwnd = w->hwnd;
    w->paint_queued = false;
    win32_dialog_dispatch_msg(c, hwnd, 0x0014u /* WM_ERASEBKGND */, 0u, 0u);
    win32_dialog_dispatch_msg(c, hwnd, W32_WM_PAINT, 0u, 0u);
    ra2_win_t *w2 = find_win(hwnd);
    if (w2 && !w2->paint_queued) w2->dirty = false;
}

static void invalidate_under_popup(CPU *c, const ra2_win_t *pop) {
    if (!win_is_overlay(pop)) return;
    int32_t pl = pop->x, pt = pop->y, pr = pop->x + pop->w, pb = pop->y + pop->h;
    uint32_t parent = pop->parent;
    uint32_t hits[RA2_MAX_WINS];
    uint32_t nh = 0u;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        ra2_win_t *w = &g_wins[i];
        if (!w->used || !w->visible || w->destroying || w->hwnd == pop->hwnd) continue;
        if (w->is_dialog || w->parent != 0u || w->hwnd == parent) {
            int32_t wl = w->x, wt = w->y, wr = w->x + w->w, wb = w->y + w->h;
            bool overlap = !(pr <= wl || pl >= wr || pb <= wt || pt >= wb);
            if (!overlap && w->hwnd != parent) continue;
            mark_win_dirty(w, NULL);
            hits[nh++] = w->hwnd;
        }
    }
    /* ComboDropWin closes with DestroyWindow, then the dialog is ValidateRect'd
     * before the queued WM_PAINT is retrieved. That drops the dirty flag and
     * leaves the dropdown pixels. Repaint the dialog first, then the controls
     * that were covered, before returning to the caller. */
    if (parent) {
        ra2_win_t *pw = find_win(parent);
        if (pw && pw->visible && !pw->destroying) paint_win_now(c, pw);
    }
    for (uint32_t i = 0; i < nh; ++i) {
        if (hits[i] == parent) continue;
        ra2_win_t *w = find_win(hits[i]);
        if (w && w->dirty) paint_win_now(c, w);
    }
}

#define W32_WS_CLIPCHILDREN 0x02000000u

/* Without WS_CLIPCHILDREN, invalidating a parent also invalidates its
 * intersecting visible children, translated into each child's coordinates. */
static void invalidate_children(const ra2_win_t *parent, const int32_t *rect, unsigned depth) {
    if ((parent->style & W32_WS_CLIPCHILDREN) || depth >= RA2_MAX_WINS) return;
    int64_t l = 0, t = 0, r = parent->w, b = parent->h;
    if (rect) {
        if (rect[0] > l) l = rect[0];
        if (rect[1] > t) t = rect[1];
        if (rect[2] < r) r = rect[2];
        if (rect[3] < b) b = rect[3];
    }
    if (l >= r || t >= b) return;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        ra2_win_t *ch = &g_wins[i];
        if (!ch->used || ch->parent != parent->hwnd || ch == parent ||
            !ch->visible || ch->destroying) continue;
        /* An owned popup dialog is not part of its owner's client area. */
        if (ch->is_dialog && !(ch->style & W32_WS_CHILD)) continue;
        int64_t dx = (int64_t)ch->x - parent->x;
        int64_t dy = (int64_t)ch->y - parent->y;
        int64_t cl = l - dx, ct = t - dy, cr = r - dx, cb = b - dy;
        if (cl < 0) cl = 0;
        if (ct < 0) ct = 0;
        if (cr > ch->w) cr = ch->w;
        if (cb > ch->h) cb = ch->h;
        if (cl >= cr || ct >= cb) continue;
        int32_t cr4[4] = { (int32_t)cl, (int32_t)ct, (int32_t)cr, (int32_t)cb };
        int32_t merged[4] = { cr4[0], cr4[1], cr4[2], cr4[3] };
        if (ch->dirty) {
            /* Preserve an earlier update region that has not been painted. */
            if (ch->inv_l < merged[0]) merged[0] = ch->inv_l;
            if (ch->inv_t < merged[1]) merged[1] = ch->inv_t;
            if (ch->inv_r > merged[2]) merged[2] = ch->inv_r;
            if (ch->inv_b > merged[3]) merged[3] = ch->inv_b;
        }
        mark_win_dirty(ch, merged);
        invalidate_children(ch, cr4, depth + 1u);
    }
}

static uint32_t lookup_registered_class(const char *name) {
    if (!name || !name[0]) return 0u;
    for (uint32_t i = 0; i < RA2_MAX_CLASSES; ++i) {
        if (g_classes[i].used && strcasecmp(g_classes[i].name, name) == 0) {
            return g_classes[i].wndproc;
        }
    }
    return 0u;
}

void win32_dialog_advance_poll_epoch(void) {
    if (++g_poll_epoch == 0u) g_poll_epoch = 1u;
}

bool win32_dialog_poll_synthetic_msg(uint32_t hwnd_filter, uint32_t fmin, uint32_t fmax,
                                     bool remove, uint32_t *out_hwnd, uint32_t *out_msg,
                                     uint32_t *out_wp, uint32_t *out_lp) {
    if (g_active_win_count == 0u && g_active_timer_count == 0u) return false;
    /* 1. Expired timers (WM_TIMER = 0x0113) */
    if (g_active_timer_count > 0u &&
        ((fmin == 0u && fmax == 0u) || (W32_WM_TIMER >= fmin && W32_WM_TIMER <= fmax))) {
        uint64_t now = ra2_hal_time_ms();
        for (uint32_t i = 0; i < RA2_MAX_TIMERS; ++i) {
            ra2_timer_t *t = &g_timers[i];
            if (!t->used) continue;
            if (hwnd_filter && t->hwnd != hwnd_filter) continue;
            if (t->fired_epoch == g_poll_epoch) continue;
            if (now >= t->next_ms) {
                if (out_hwnd) *out_hwnd = t->hwnd;
                if (out_msg)  *out_msg  = W32_WM_TIMER;
                if (out_wp)   *out_wp   = t->id;
                if (out_lp)   *out_lp   = 0u;
                if (remove) {
                    uint32_t iv = t->interval_ms ? t->interval_ms : 10u;
                    t->next_ms = now + iv;
                    t->fired_epoch = g_poll_epoch;
                }
                return true;
            }
        }
    }
    /* 2. Dirty visible managed windows (WM_PAINT = 0x000F) */
    if (g_active_win_count > 0u &&
        ((fmin == 0u && fmax == 0u) || (W32_WM_PAINT >= fmin && W32_WM_PAINT <= fmax))) {
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            ra2_win_t *w = &g_wins[i];
            if (!w->used || !w->visible || !w->dirty || !w->paint_queued) continue;
            if (hwnd_filter && w->hwnd != hwnd_filter) continue;
            if (out_hwnd) *out_hwnd = w->hwnd;
            if (out_msg)  *out_msg  = W32_WM_PAINT;
            if (out_wp)   *out_wp   = 0u;
            if (out_lp)   *out_lp   = 0u;
            if (remove) {
                w->paint_queued = false; /* Keep w->dirty until ValidateRect */
            }
            return true;
        }
    }
    win32_dialog_advance_poll_epoch();
    return false;
}

static uint32_t topmost_visible_dialog(void) {
    uint32_t best_hwnd = 0u;
    uint32_t best_z    = 0u;
    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
        ra2_win_t *w = &g_wins[i];
        if (!w->used || !w->is_dialog || !w->visible || !w->enabled || w->destroying) continue;
        if (best_hwnd == 0u || w->z_order >= best_z) {
            best_hwnd = w->hwnd;
            best_z    = w->z_order;
        }
    }
    return best_hwnd;
}

/* True when hwnd belongs to some dialog other than dlg. */
static bool in_other_dialog(uint32_t hwnd, uint32_t dlg) {
    for (uint32_t depth = 0; depth < 16u; ++depth) {
        if (hwnd == dlg) return false;
        ra2_win_t *w = find_win(hwnd);
        if (!w) return false;
        if (w->is_dialog) return true;
        hwnd = w->parent;
    }
    return false;
}

/* ---- USER32 Dispatch ---------------------------------------------------- */

static bool handle_user32_impl(CPU *c, const char *sym, uint32_t main_wndproc_va) {
    if (strcmp(sym, "RegisterClassA") == 0 && main_wndproc_va != 0u) {
        uint32_t wc_va = d_arg(c, 1);
        uint32_t atom = 0xC002u;
        if (wc_va) {
            uint32_t wp = mem_r32(c, wc_va + 4u);
            uint32_t name_va = mem_r32(c, wc_va + 36u);
            const char *cname = name_va ? (const char *)(c->mem + name_va) : "";
            for (uint32_t i = 0; i < RA2_MAX_CLASSES; ++i) {
                if (!g_classes[i].used || strcasecmp(g_classes[i].name, cname) == 0) {
                    g_classes[i].used = true;
                    snprintf(g_classes[i].name, sizeof(g_classes[i].name), "%s", cname);
                    g_classes[i].wndproc = wp;
                    atom = 0xC002u + i;
                    break;
                }
            }
            RA2_LOG(RA2_LOG_DIAG, "[DIAG] RegisterClassA(secondary '%s', wndproc=0x%08x) -> atom=0x%x (main unchanged)\n",
                    cname, wp, atom);
        }
        d_stdcall_ret(c, 1, atom);
        return true;
    }
    if (strcmp(sym, "CreateDialogIndirectParamA") == 0) {
        uint32_t tmpl = d_arg(c, 2), parent = d_arg(c, 3), proc = d_arg(c, 4), lp = d_arg(c, 5);
        d_stdcall_ret(c, 5, 0u);
        g_ret_val = create_dialog_from_template(c, tmpl, parent, proc, lp, 0u);
        return true;
    }
    if (strcmp(sym, "CreateDialogParamA") == 0) {
        uint32_t hinst = d_arg(c, 1), name = d_arg(c, 2), parent = d_arg(c, 3), proc = d_arg(c, 4), lp = d_arg(c, 5);
        uint32_t hrsrc = pe_find_resource(c, hinst, name, 5u /* RT_DIALOG */);
        uint32_t tmpl  = hrsrc ? ((hinst ? hinst : 0x00400000u) + mem_r32(c, hrsrc)) : 0u;
        d_stdcall_ret(c, 5, 0u);
        g_ret_val = create_dialog_from_template(c, tmpl, parent, proc, lp, (name < 0x10000u) ? name : 0u);
        return true;
    }
    if (strcmp(sym, "CreateWindowExA") == 0) {
        uint32_t ex_style = d_arg(c, 1), cls_va = d_arg(c, 2), txt_va = d_arg(c, 3);
        uint32_t style    = d_arg(c, 4);
        int32_t  rx       = (int32_t)d_arg(c, 5), ry = (int32_t)d_arg(c, 6);
        int32_t  rw       = (int32_t)d_arg(c, 7), rh = (int32_t)d_arg(c, 8);
        uint32_t parent   = d_arg(c, 9), menu_id = d_arg(c, 10);
        uint32_t hinst    = d_arg(c, 11), lp_param = d_arg(c, 12);
        const char *cls_name = "Static";
        if (cls_va >= 0x10000u) {
            cls_name = (const char *)(c->mem + cls_va);
        } else if (cls_va >= 0xC002u && cls_va < 0xC002u + RA2_MAX_CLASSES &&
                   g_classes[cls_va - 0xC002u].used) {
            cls_name = g_classes[cls_va - 0xC002u].name;
        }
        uint32_t reg_wp = lookup_registered_class(cls_name);
        if (!parent && !reg_wp && !find_known_control_class(cls_name)) {
            return false; /* Main window stays 0x00060001u in win32_shim.c */
        }
        ra2_win_t *w = alloc_win();
        if (!w) { d_stdcall_ret(c, 12, 0u); return true; }
        if (rx == W32_CW_USEDEFAULT) rx = 0;
        if (ry == W32_CW_USEDEFAULT) ry = 0;
        if (rw == W32_CW_USEDEFAULT) rw = 0;
        if (rh == W32_CW_USEDEFAULT) rh = 0;
        w->ex_style = ex_style;
        w->style    = style;
        w->visible  = (style & W32_WS_VISIBLE) != 0u;
        w->enabled  = (style & W32_WS_DISABLED) == 0u;
        w->w        = rw;
        w->h        = rh;
        w->parent   = parent;
        w->ctrl_id  = menu_id;
        bool is_child = ((style & W32_WS_CHILD) != 0u) && parent != 0u;
        w->is_popup   = !is_child;
        if (is_child) {
            ra2_win_t *p = find_win(parent);
            w->x = (p ? p->x : 0) + rx;
            w->y = (p ? p->y : 0) + ry;
        } else {
            w->x = rx;
            w->y = ry;
            if (w->visible) w->z_order = g_next_z++;
        }
        set_class_name(w, cls_name);
        cb_apply_height(w, rh);
        if (txt_va) snprintf(w->text, sizeof(w->text), "%s", (const char *)(c->mem + txt_va));
        if (reg_wp) w->wndproc = reg_wp;
        else w->wndproc = (strcmp(w->class_name, "Button") == 0)
                        ? RA2_DEF_BTNPROC_SENTINEL : RA2_DEF_CTLPROC_SENTINEL;
        uint32_t hwnd = w->hwnd;
        d_stdcall_ret(c, 12, hwnd);
        if (reg_wp) {
            uint32_t cs_va = c->esp - 48u;
            c->esp = cs_va;
            mem_w32(c, cs_va +  0u, lp_param);
            mem_w32(c, cs_va +  4u, hinst);
            mem_w32(c, cs_va +  8u, menu_id);
            mem_w32(c, cs_va + 12u, parent);
            mem_w32(c, cs_va + 16u, (uint32_t)rh);
            mem_w32(c, cs_va + 20u, (uint32_t)rw);
            mem_w32(c, cs_va + 24u, (uint32_t)ry);
            mem_w32(c, cs_va + 28u, (uint32_t)rx);
            mem_w32(c, cs_va + 32u, style);
            mem_w32(c, cs_va + 36u, txt_va);
            mem_w32(c, cs_va + 40u, cls_va);
            mem_w32(c, cs_va + 44u, ex_style);
            (void)win32_dialog_dispatch_msg(c, hwnd, W32_WM_NCCREATE, 0u, cs_va);
            uint32_t cr = win32_dialog_dispatch_msg(c, hwnd, W32_WM_CREATE, 0u, cs_va);
            c->esp = cs_va + 48u;
            if (cr == 0xFFFFFFFFu) {
                destroy_win_recursive(c, hwnd);
                g_ret_val = 0u;
            }
        }
        return true;
    }
    if (strcmp(sym, "DestroyWindow") == 0) {
        uint32_t hwnd = d_arg(c, 1);
        d_stdcall_ret(c, 1, 1u);
        if (find_win(hwnd)) destroy_win_recursive(c, hwnd);
        return true;
    }
    if (strcmp(sym, "ShowWindow") == 0) {
        uint32_t hwnd = d_arg(c, 1), cmd = d_arg(c, 2);
        ra2_win_t *w = find_win(hwnd);
        if (!w) return false; /* Main window handled by win32_shim.c */
        bool prev = w->visible;
        bool show = (cmd != 0u);
        uint32_t tmpl_id = w->template_id;
        bool is_dlg = w->is_dialog;
        w->visible = show;
        if (show) {
            w->style |= W32_WS_VISIBLE;
            if ((is_dlg || w->is_popup) && !prev) w->z_order = g_next_z++;
            g_active_hwnd = hwnd;
            mark_win_dirty(w, NULL);
            for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                if (g_wins[i].used && g_wins[i].parent == hwnd && g_wins[i].visible) {
                    mark_win_dirty(&g_wins[i], NULL);
                }
            }
        } else {
            w->style &= ~W32_WS_VISIBLE;
            w->dirty = false;
            w->paint_queued = false;
            if (prev && win_is_overlay(w)) invalidate_under_popup(c, w);
        }
        d_stdcall_ret(c, 2, prev ? 1u : 0u);
        win32_dialog_dispatch_msg(c, hwnd, W32_WM_SHOWWINDOW, show ? 1u : 0u, 0u);
        if (show && is_dlg) {
            const char *auto_dismiss = getenv("RA2_AUTO_DISMISS_SCORE");
            if (auto_dismiss && auto_dismiss[0] == '1' && auto_dismiss[1] == '\0') {
                uint32_t dismiss_ctrl = 0u;
                if (tmpl_id == 0x108u /* 264: Multiplayer Score Screen */) {
                    dismiss_ctrl = 0x6d1u; /* GUI:Continue */
                } else if (tmpl_id == 0xCEu || tmpl_id == 0x120u || tmpl_id == 0x121u) {
                    dismiss_ctrl = 0x5AEu; /* 0x5d3490 generic message box OK */
                }
                if (dismiss_ctrl) {
                    uint32_t btn_hwnd = 0u;
                    for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                        if (g_wins[i].used && g_wins[i].parent == hwnd && g_wins[i].ctrl_id == dismiss_ctrl) {
                            btn_hwnd = g_wins[i].hwnd;
                            break;
                        }
                    }
                    RA2_LOG(RA2_LOG_DIAG, "[DIAG] RA2_AUTO_DISMISS_SCORE=1: auto-dismissing dialog tmpl=0x%x hwnd=0x%x (ctrl 0x%x btn=0x%x)\n",
                            tmpl_id, hwnd, dismiss_ctrl, btn_hwnd);
                    win32_dialog_dispatch_msg(c, hwnd, W32_WM_COMMAND, dismiss_ctrl, btn_hwnd);
                }
            }
        }
        return true;
    }
    if (strcmp(sym, "EnumChildWindows") == 0) {
        uint32_t parent = d_arg(c, 1), cb_va = d_arg(c, 2), lp = d_arg(c, 3);
        uint32_t list[RA2_MAX_WINS];
        uint32_t n = 0;
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            if (g_wins[i].used && g_wins[i].parent == parent) list[n++] = g_wins[i].hwnd;
        }
        d_stdcall_ret(c, 3, 1u);
        for (uint32_t i = 0; i < n && cb_va; ++i) {
            if (!call_guest_stdcall2(c, cb_va, list[i], lp)) break;
        }
        return true;
    }
    if (strcmp(sym, "GetDlgItem") == 0) {
        uint32_t parent = d_arg(c, 1), id = d_arg(c, 2);
        uint32_t found = 0u;
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            if (g_wins[i].used && g_wins[i].parent == parent && g_wins[i].ctrl_id == id) {
                found = g_wins[i].hwnd;
                break;
            }
        }
        d_stdcall_ret(c, 2, found);
        return true;
    }
    if (strcmp(sym, "GetDlgCtrlID") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        d_stdcall_ret(c, 1, w ? w->ctrl_id : 0u);
        return true;
    }
    if (strcmp(sym, "GetParent") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        d_stdcall_ret(c, 1, w ? w->parent : 0u);
        return true;
    }
    if (strcmp(sym, "GetWindow") == 0) {
        uint32_t hwnd = d_arg(c, 1), cmd = d_arg(c, 2);
        uint32_t res = 0u;
        ra2_win_t *w = find_win(hwnd);
        if (cmd == W32_GW_CHILD) {
            for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                if (g_wins[i].used && g_wins[i].parent == hwnd) { res = g_wins[i].hwnd; break; }
            }
        } else if (w && cmd == W32_GW_OWNER) {
            res = w->parent;
        } else if (w && (cmd == W32_GW_HWNDNEXT || cmd == W32_GW_HWNDPREV)) {
            int idx = (int)(w - g_wins);
            int step = (cmd == W32_GW_HWNDNEXT) ? 1 : -1;
            for (int i = idx + step; i >= 0 && i < (int)RA2_MAX_WINS; i += step) {
                if (g_wins[i].used && g_wins[i].parent == w->parent) { res = g_wins[i].hwnd; break; }
            }
        }
        d_stdcall_ret(c, 2, res);
        return true;
    }
    if (strcmp(sym, "GetClassNameA") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        uint32_t buf = d_arg(c, 2), mx = d_arg(c, 3);
        const char *name = w ? w->class_name : "";
        uint32_t len = 0u;
        if (buf && mx > 0u) {
            size_t sl = strlen(name);
            if (sl >= mx) sl = mx - 1u;
            memcpy(c->mem + buf, name, sl);
            c->mem[buf + sl] = 0;
            len = (uint32_t)sl;
        }
        d_stdcall_ret(c, 3, len);
        return true;
    }
    if (strcmp(sym, "GetWindowTextA") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        uint32_t buf = d_arg(c, 2), mx = d_arg(c, 3);
        const char *txt = w ? w->text : "";
        uint32_t len = 0u;
        if (buf && mx > 0u) {
            size_t sl = strlen(txt);
            if (sl >= mx) sl = mx - 1u;
            memcpy(c->mem + buf, txt, sl);
            c->mem[buf + sl] = 0;
            len = (uint32_t)sl;
        }
        d_stdcall_ret(c, 3, len);
        return true;
    }
    if (strcmp(sym, "SetDlgItemTextA") == 0) {
        uint32_t parent = d_arg(c, 1), id = d_arg(c, 2), txt_va = d_arg(c, 3);
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            if (g_wins[i].used && g_wins[i].parent == parent && g_wins[i].ctrl_id == id) {
                if (txt_va) snprintf(g_wins[i].text, sizeof(g_wins[i].text), "%s", (const char *)(c->mem + txt_va));
                else g_wins[i].text[0] = '\0';
                d_stdcall_ret(c, 3, 1u);
                return true;
            }
        }
        d_stdcall_ret(c, 3, 0u);
        return true;
    }
    if (strcmp(sym, "GetWindowLongA") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        int32_t idx = (int32_t)d_arg(c, 2);
        uint32_t val = 0u;
        if (w) {
            switch (idx) {
                case W32_GWL_WNDPROC:    val = w->wndproc; break;
                case W32_GWL_HWNDPARENT: val = w->parent; break;
                case W32_GWL_ID:        val = w->ctrl_id; break;
                case W32_GWL_STYLE:     val = w->style; break;
                case W32_GWL_EXSTYLE:   val = w->ex_style; break;
                case W32_GWL_USERDATA:  val = w->user_data; break;
                case W32_DWL_MSGRESULT: val = w->msg_result; break;
                case W32_DWL_DLGPROC:   val = w->dlgproc; break;
                case W32_DWL_USER:      val = w->dlg_user; break;
                default: break;
            }
        } else if (idx == W32_GWL_WNDPROC) {
            val = main_wndproc_va;
        }
        d_stdcall_ret(c, 2, val);
        return true;
    }
    if (strcmp(sym, "SetWindowLongA") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        int32_t idx = (int32_t)d_arg(c, 2);
        uint32_t nv = d_arg(c, 3), old = 0u;
        if (w) {
            switch (idx) {
                case W32_GWL_WNDPROC:    old = w->wndproc;    w->wndproc    = nv; break;
                case W32_GWL_HWNDPARENT: old = w->parent;     w->parent     = nv; break;
                case W32_GWL_ID:        old = w->ctrl_id;    w->ctrl_id    = nv; break;
                case W32_GWL_STYLE:     old = w->style;      w->style      = nv; w->visible = (nv & W32_WS_VISIBLE) != 0u; w->enabled = (nv & W32_WS_DISABLED) == 0u; break;
                case W32_GWL_EXSTYLE:   old = w->ex_style;   w->ex_style   = nv; break;
                case W32_GWL_USERDATA:  old = w->user_data;  w->user_data  = nv; break;
                case W32_DWL_MSGRESULT: old = w->msg_result; w->msg_result = nv; break;
                case W32_DWL_DLGPROC:   old = w->dlgproc;    w->dlgproc    = nv; break;
                case W32_DWL_USER:      old = w->dlg_user;   w->dlg_user   = nv; break;
                default: break;
            }
        }
        d_stdcall_ret(c, 3, old);
        return true;
    }
    if (strcmp(sym, "GetWindowRect") == 0 || strcmp(sym, "GetClientRect") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        uint32_t r = d_arg(c, 2);
        if (!w) {
            uint32_t vw = 0, vh = 0;
            ra2_pixel_format_t fmt;
            ra2_video_get_size(&vw, &vh, &fmt);
            if (!vw) vw = 800u;
            if (!vh) vh = 600u;
            if (r) { mem_w32(c, r, 0u); mem_w32(c, r + 4u, 0u); mem_w32(c, r + 8u, vw); mem_w32(c, r + 12u, vh); }
            d_stdcall_ret(c, 2, 1u);
            return true;
        }
        if (r) {
            if (strcmp(sym, "GetClientRect") == 0) {
                mem_w32(c, r, 0u); mem_w32(c, r + 4u, 0u);
                mem_w32(c, r + 8u, (uint32_t)w->w); mem_w32(c, r + 12u, (uint32_t)w->h);
            } else {
                mem_w32(c, r, (uint32_t)w->x); mem_w32(c, r + 4u, (uint32_t)w->y);
                mem_w32(c, r + 8u, (uint32_t)(w->x + w->w)); mem_w32(c, r + 12u, (uint32_t)(w->y + w->h));
            }
        }
        d_stdcall_ret(c, 2, 1u);
        return true;
    }
    if (strcmp(sym, "MoveWindow") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        if (w) {
            int32_t nx = (int32_t)d_arg(c, 2), ny = (int32_t)d_arg(c, 3);
            int32_t nw = (int32_t)d_arg(c, 4), nh = (int32_t)d_arg(c, 5);
            ra2_win_t *p = w->is_popup ? NULL : find_win(w->parent);
            int32_t new_sx = (p ? p->x : 0) + nx;
            int32_t new_sy = (p ? p->y : 0) + ny;
            int32_t dx = new_sx - w->x, dy = new_sy - w->y;
            w->x = new_sx; w->y = new_sy; w->w = nw; cb_apply_height(w, nh);
            if (dx || dy) {
                for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                    if (g_wins[i].used && g_wins[i].parent == w->hwnd) {
                        g_wins[i].x += dx; g_wins[i].y += dy;
                    }
                }
            }
        }
        d_stdcall_ret(c, 6, 1u);
        return true;
    }
    if (strcmp(sym, "SetWindowPos") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        if (w) {
            uint32_t flags = d_arg(c, 7);
            if (!(flags & W32_SWP_NOMOVE)) {
                ra2_win_t *p = w->is_popup ? NULL : find_win(w->parent);
                int32_t nsx = (p ? p->x : 0) + (int32_t)d_arg(c, 3);
                int32_t nsy = (p ? p->y : 0) + (int32_t)d_arg(c, 4);
                int32_t dx = nsx - w->x, dy = nsy - w->y;
                w->x = nsx; w->y = nsy;
                for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                    if (g_wins[i].used && g_wins[i].parent == w->hwnd) { g_wins[i].x += dx; g_wins[i].y += dy; }
                }
            }
            if (!(flags & W32_SWP_NOSIZE)) {
                w->w = (int32_t)d_arg(c, 5);
                cb_apply_height(w, (int32_t)d_arg(c, 6));
            }
            if (flags & W32_SWP_SHOWWINDOW) {
                if ((w->is_dialog || w->is_popup) && !w->visible) w->z_order = g_next_z++;
                w->visible = true;  w->style |=  W32_WS_VISIBLE;
                mark_win_dirty(w, NULL);
            }
            if (flags & W32_SWP_HIDEWINDOW) {
                bool was_vis = w->visible;
                w->visible = false; w->style &= ~W32_WS_VISIBLE;
                if (was_vis && win_is_overlay(w)) invalidate_under_popup(c, w);
            }
        }
        d_stdcall_ret(c, 7, 1u);
        return true;
    }
    if (strcmp(sym, "ClientToScreen") == 0 || strcmp(sym, "ScreenToClient") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        uint32_t pt = d_arg(c, 2);
        if (w && pt) {
            int32_t px = (int32_t)mem_r32(c, pt), py = (int32_t)mem_r32(c, pt + 4u);
            if (sym[0] == 'C') { px += w->x; py += w->y; }
            else               { px -= w->x; py -= w->y; }
            mem_w32(c, pt, (uint32_t)px); mem_w32(c, pt + 4u, (uint32_t)py);
        }
        d_stdcall_ret(c, 2, 1u);
        return true;
    }
    if (strcmp(sym, "IsWindowVisible") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        d_stdcall_ret(c, 1, (!w || w->visible) ? 1u : 0u);
        return true;
    }
    if (strcmp(sym, "IsWindowEnabled") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        d_stdcall_ret(c, 1, (!w || w->enabled) ? 1u : 0u);
        return true;
    }
    if (strcmp(sym, "EnableWindow") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        bool prev_disabled = w ? !w->enabled : false;
        if (w) {
            w->enabled = d_arg(c, 2) != 0u;
            if (w->enabled) w->style &= ~W32_WS_DISABLED;
            else w->style |= W32_WS_DISABLED;
        }
        d_stdcall_ret(c, 2, prev_disabled ? 1u : 0u);
        return true;
    }
    if (strcmp(sym, "SetFocus") == 0) {
        uint32_t nh = d_arg(c, 1), prev = g_focus_hwnd;
        g_focus_hwnd = nh ? nh : RA2_MAIN_HWND;
        d_stdcall_ret(c, 1, prev);
        if (prev != g_focus_hwnd) {
            if (find_win(prev))         win32_dialog_dispatch_msg(c, prev, W32_WM_KILLFOCUS, g_focus_hwnd, 0u);
            if (find_win(g_focus_hwnd)) win32_dialog_dispatch_msg(c, g_focus_hwnd, W32_WM_SETFOCUS, prev, 0u);
        }
        return true;
    }
    if (strcmp(sym, "GetFocus") == 0) {
        d_stdcall_ret(c, 0, g_focus_hwnd);
        return true;
    }
    if (strcmp(sym, "SetCapture") == 0) {
        uint32_t prev = g_capture_hwnd;
        g_capture_hwnd = d_arg(c, 1);
        g_btn_capture_hwnd = 0u;
        d_stdcall_ret(c, 1, prev);
        return true;
    }
    if (strcmp(sym, "GetCapture") == 0) {
        d_stdcall_ret(c, 0, g_capture_hwnd);
        return true;
    }
    if (strcmp(sym, "ReleaseCapture") == 0) {
        g_capture_hwnd = 0u;
        g_btn_capture_hwnd = 0u;
        d_stdcall_ret(c, 0, 1u);
        return true;
    }
    if (strcmp(sym, "SetForegroundWindow") == 0 || strcmp(sym, "BringWindowToTop") == 0) {
        uint32_t hwnd = d_arg(c, 1);
        if (hwnd) {
            g_active_hwnd = hwnd;
            ra2_win_t *fw = find_win(hwnd);
            if (fw && (fw->is_dialog || fw->is_popup)) fw->z_order = g_next_z++;
        }
        d_stdcall_ret(c, 1, 1u);
        return true;
    }
    if (strcmp(sym, "ChildWindowFromPointEx") == 0) {
        uint32_t parent = d_arg(c, 1);
        int32_t px = (int32_t)d_arg(c, 2), py = (int32_t)d_arg(c, 3);
        uint32_t flags = d_arg(c, 4);
        ra2_win_t *p = find_win(parent);
        int32_t sx = (p ? p->x : 0) + px, sy = (p ? p->y : 0) + py;
        ra2_win_t *hit = hit_test_child(parent, sx, sy, (flags & 2u) != 0u);
        d_stdcall_ret(c, 4, hit ? hit->hwnd : parent);
        return true;
    }
    if (strcmp(sym, "ChildWindowFromPoint") == 0) {
        uint32_t parent = d_arg(c, 1);
        int32_t px = (int32_t)d_arg(c, 2), py = (int32_t)d_arg(c, 3);
        ra2_win_t *p = find_win(parent);
        ra2_win_t *hit = hit_test_child(parent, (p ? p->x : 0) + px, (p ? p->y : 0) + py, false);
        d_stdcall_ret(c, 3, hit ? hit->hwnd : parent);
        return true;
    }
    if (strcmp(sym, "WindowFromPoint") == 0) {
        int32_t sx = (int32_t)d_arg(c, 1), sy = (int32_t)d_arg(c, 2);
        uint32_t res = RA2_MAIN_HWND;
        ra2_win_t *pop = hit_test_popup(sx, sy, false);
        if (pop) {
            res = pop->hwnd;
        } else {
            ra2_win_t *top = NULL;
            for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                ra2_win_t *d = &g_wins[i];
                if (!d->used || !d->is_dialog || !d->visible || d->destroying) continue;
                if (!top || d->z_order >= top->z_order) top = d;
            }
            if (top) {
                ra2_win_t *hit = hit_test_child(top->hwnd, sx, sy, false);
                res = hit ? hit->hwnd : top->hwnd;
            }
        }
        d_stdcall_ret(c, 2, res);
        return true;
    }
    if (strcmp(sym, "SendMessageA") == 0 || strcmp(sym, "SendMessageW") == 0) {
        uint32_t hwnd = d_arg(c, 1), msg = d_arg(c, 2), wp = d_arg(c, 3), lp = d_arg(c, 4);
        ra2_win_t *w = find_win(hwnd);
        if (!w) {
            if (win32_dialog_is_dead_hwnd(hwnd)) {
                /* Destroyed dialog/child HWND: drop rather than routing to main wndproc */
                d_stdcall_ret(c, 4, 0u);
                return true;
            }
            return false; /* Main window handled by win32_shim.c */
        }
        d_stdcall_ret(c, 4, 0u);
        g_ret_val = win32_dialog_dispatch_msg(c, hwnd, msg, wp, lp);
        return true;
    }
    if (strcmp(sym, "SendDlgItemMessageA") == 0) {
        uint32_t parent = d_arg(c, 1), id = d_arg(c, 2), msg = d_arg(c, 3), wp = d_arg(c, 4), lp = d_arg(c, 5);
        uint32_t child = 0u;
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            if (g_wins[i].used && g_wins[i].parent == parent && g_wins[i].ctrl_id == id) {
                child = g_wins[i].hwnd;
                break;
            }
        }
        d_stdcall_ret(c, 5, 0u);
        if (child) g_ret_val = win32_dialog_dispatch_msg(c, child, msg, wp, lp);
        return true;
    }
    if (strcmp(sym, "CallWindowProcA") == 0) {
        uint32_t proc = d_arg(c, 1), hwnd = d_arg(c, 2), msg = d_arg(c, 3), wp = d_arg(c, 4), lp = d_arg(c, 5);
        d_stdcall_ret(c, 5, 0u);
        ra2_win_t *w = find_win(hwnd);
        g_ret_val = call_wndproc_or_sentinel(c, proc, w, msg, wp, lp);
        return true;
    }
    if (strcmp(sym, "DefWindowProcA") == 0) {
        uint32_t hwnd = d_arg(c, 1), msg = d_arg(c, 2), wp = d_arg(c, 3), lp = d_arg(c, 4);
        ra2_win_t *w = find_win(hwnd);
        d_stdcall_ret(c, 4, (msg == W32_WM_NCCREATE) ? 1u : 0u);
        if (w) g_ret_val = def_window_proc(c, w, msg, wp, lp);
        return true;
    }
    if (strcmp(sym, "InvalidateRect") == 0) {
        uint32_t hwnd = d_arg(c, 1), r_va = d_arg(c, 2);
        int32_t r4[4];
        const int32_t *rp = NULL;
        if (r_va) {
            r4[0] = (int32_t)mem_r32(c, r_va);      r4[1] = (int32_t)mem_r32(c, r_va + 4u);
            r4[2] = (int32_t)mem_r32(c, r_va + 8u); r4[3] = (int32_t)mem_r32(c, r_va + 12u);
            rp = r4;
        }
        if (hwnd == 0u) {
            for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                if (g_wins[i].used && g_wins[i].visible) mark_win_dirty(&g_wins[i], rp);
            }
        } else {
            ra2_win_t *w = find_win(hwnd);
            if (w) {
                mark_win_dirty(w, rp);
                invalidate_children(w, rp, 0u);
            }
        }
        d_stdcall_ret(c, 3, 1u);
        return true;
    }
    if (strcmp(sym, "ValidateRect") == 0) {
        ra2_win_t *w = find_win(d_arg(c, 1));
        if (w) {
            w->dirty = false; w->paint_queued = false;
        }
        d_stdcall_ret(c, 2, 1u);
        return true;
    }
    if (strcmp(sym, "GetUpdateRect") == 0) {
        uint32_t hwnd = d_arg(c, 1), r_va = d_arg(c, 2), berase = d_arg(c, 3);
        ra2_win_t *w = find_win(hwnd);
        uint32_t has = (w && w->dirty) ? 1u : 0u;
        if (r_va) {
            if (has) {
                mem_w32(c, r_va,      (uint32_t)w->inv_l);
                mem_w32(c, r_va + 4u, (uint32_t)w->inv_t);
                mem_w32(c, r_va + 8u, (uint32_t)w->inv_r);
                mem_w32(c, r_va + 12u,(uint32_t)w->inv_b);
            } else {
                mem_w32(c, r_va,      0u);
                mem_w32(c, r_va + 4u, 0u);
                mem_w32(c, r_va + 8u, 0u);
                mem_w32(c, r_va + 12u,0u);
            }
        }
        d_stdcall_ret(c, 3, has);
        if (has && berase) win32_dialog_dispatch_msg(c, hwnd, W32_WM_ERASEBKGND, 0u, 0u);
        return true;
    }
    if (strcmp(sym, "UpdateWindow") == 0) {
        uint32_t hwnd = d_arg(c, 1);
        ra2_win_t *w = find_win(hwnd);
        if (!w) return false; /* Main window handled by win32_shim.c */
        d_stdcall_ret(c, 1, 1u);
        if (w->visible && w->dirty) {
            w->paint_queued = false;
            win32_dialog_dispatch_msg(c, hwnd, W32_WM_ERASEBKGND, 0u, 0u);
            win32_dialog_dispatch_msg(c, hwnd, W32_WM_PAINT, 0u, 0u);
            ra2_win_t *w2 = find_win(hwnd);
            if (w2 && !w2->paint_queued) w2->dirty = false;
        }
        return true;
    }
    if (strcmp(sym, "IntersectRect") == 0) {
        uint32_t dst = d_arg(c, 1), s1 = d_arg(c, 2), s2 = d_arg(c, 3);
        uint32_t non_empty = 0u;
        if (dst && s1 && s2) {
            int32_t l1 = (int32_t)mem_r32(c, s1),      t1 = (int32_t)mem_r32(c, s1 + 4u);
            int32_t r1 = (int32_t)mem_r32(c, s1 + 8u), b1 = (int32_t)mem_r32(c, s1 + 12u);
            int32_t l2 = (int32_t)mem_r32(c, s2),      t2 = (int32_t)mem_r32(c, s2 + 4u);
            int32_t r2 = (int32_t)mem_r32(c, s2 + 8u), b2 = (int32_t)mem_r32(c, s2 + 12u);
            int32_t l = (l1 > l2) ? l1 : l2, t = (t1 > t2) ? t1 : t2;
            int32_t r = (r1 < r2) ? r1 : r2, b = (b1 < b2) ? b1 : b2;
            if (l < r && t < b) {
                mem_w32(c, dst, (uint32_t)l); mem_w32(c, dst + 4u, (uint32_t)t);
                mem_w32(c, dst + 8u, (uint32_t)r); mem_w32(c, dst + 12u, (uint32_t)b);
                non_empty = 1u;
            } else {
                mem_w32(c, dst, 0u); mem_w32(c, dst + 4u, 0u);
                mem_w32(c, dst + 8u, 0u); mem_w32(c, dst + 12u, 0u);
            }
        }
        d_stdcall_ret(c, 3, non_empty);
        return true;
    }
    if (strcmp(sym, "SetTimer") == 0) {
        uint32_t hwnd = d_arg(c, 1), id = d_arg(c, 2), elapse = d_arg(c, 3);
        if (elapse < 10u) elapse = 10u;
        uint64_t now = ra2_hal_time_ms();
        uint32_t ret = 0u;
        for (uint32_t i = 0; i < RA2_MAX_TIMERS; ++i) {
            if (g_timers[i].used && g_timers[i].hwnd == hwnd && g_timers[i].id == id) {
                g_timers[i].interval_ms = elapse;
                g_timers[i].next_ms     = now + elapse;
                g_timers[i].fired_epoch = 0u;
                ret = id ? id : 1u;
                break;
            }
        }
        if (!ret) {
            for (uint32_t i = 0; i < RA2_MAX_TIMERS; ++i) {
                if (!g_timers[i].used) {
                    g_timers[i].used        = true;
                    g_timers[i].hwnd        = hwnd;
                    g_timers[i].id          = id;
                    g_timers[i].interval_ms = elapse;
                    g_timers[i].next_ms     = now + elapse;
                    g_timers[i].fired_epoch = 0u;
                    g_active_timer_count++;
                    ret = id ? id : (i + 1u);
                    break;
                }
            }
        }
        d_stdcall_ret(c, 4, ret);
        return true;
    }
    if (strcmp(sym, "KillTimer") == 0) {
        uint32_t hwnd = d_arg(c, 1), id = d_arg(c, 2);
        uint32_t found = 0u;
        for (uint32_t i = 0; i < RA2_MAX_TIMERS; ++i) {
            if (g_timers[i].used && g_timers[i].hwnd == hwnd && g_timers[i].id == id) {
                g_timers[i].used = false;
                if (g_active_timer_count > 0u) g_active_timer_count--;
                found = 1u;
                break;
            }
        }
        d_stdcall_ret(c, 2, found);
        return true;
    }
    if (strcmp(sym, "IsDlgButtonChecked") == 0) {
        uint32_t parent = d_arg(c, 1), id = d_arg(c, 2);
        uint32_t child = 0u;
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            if (g_wins[i].used && g_wins[i].parent == parent && g_wins[i].ctrl_id == id) {
                child = g_wins[i].hwnd;
                break;
            }
        }
        d_stdcall_ret(c, 2, 0u);
        if (child) g_ret_val = win32_dialog_dispatch_msg(c, child, W32_BM_GETCHECK, 0u, 0u);
        return true;
    }
    if (strcmp(sym, "CheckDlgButton") == 0) {
        uint32_t parent = d_arg(c, 1), id = d_arg(c, 2), chk = d_arg(c, 3);
        uint32_t child = 0u;
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            if (g_wins[i].used && g_wins[i].parent == parent && g_wins[i].ctrl_id == id) {
                child = g_wins[i].hwnd;
                break;
            }
        }
        d_stdcall_ret(c, 3, child ? 1u : 0u);
        if (child) (void)win32_dialog_dispatch_msg(c, child, W32_BM_SETCHECK, chk, 0u);
        return true;
    }
    if (strcmp(sym, "SetActiveWindow") == 0) {
        uint32_t nh = d_arg(c, 1), prev = g_active_hwnd;
        if (nh) {
            g_active_hwnd = nh;
            ra2_win_t *fw = find_win(nh);
            if (fw && (fw->is_dialog || fw->is_popup)) fw->z_order = g_next_z++;
        }
        d_stdcall_ret(c, 1, prev);
        return true;
    }
    if (strcmp(sym, "RedrawWindow") == 0) {
        uint32_t hwnd = d_arg(c, 1), r_va = d_arg(c, 2), flags = d_arg(c, 4);
        int32_t r4[4];
        const int32_t *rp = NULL;
        if (r_va) {
            r4[0] = (int32_t)mem_r32(c, r_va);      r4[1] = (int32_t)mem_r32(c, r_va + 4u);
            r4[2] = (int32_t)mem_r32(c, r_va + 8u); r4[3] = (int32_t)mem_r32(c, r_va + 12u);
            rp = r4;
        }
        ra2_win_t *w = hwnd ? find_win(hwnd) : NULL;
        if (hwnd == 0u) {
            for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                if (g_wins[i].used && g_wins[i].visible) mark_win_dirty(&g_wins[i], rp);
            }
        } else if (w) {
            mark_win_dirty(w, rp);
        }
        d_stdcall_ret(c, 4, 1u);
        if (w && w->visible && (flags & 0x0300u /* RDW_UPDATENOW | RDW_ERASENOW */)) {
            w->paint_queued = false;
            if (flags & 0x0204u /* RDW_ERASENOW | RDW_ERASE */) {
                win32_dialog_dispatch_msg(c, hwnd, W32_WM_ERASEBKGND, 0u, 0u);
            }
            if (flags & 0x0100u /* RDW_UPDATENOW */) {
                win32_dialog_dispatch_msg(c, hwnd, W32_WM_PAINT, 0u, 0u);
                ra2_win_t *w2 = find_win(hwnd);
                if (w2 && !w2->paint_queued) w2->dirty = false;
            }
        }
        return true;
    }
    if (strcmp(sym, "LockWindowUpdate") == 0) {
        d_stdcall_ret(c, 1, 1u);
        return true;
    }
    if (strcmp(sym, "GetSysColor") == 0) {
        d_stdcall_ret(c, 1, 0u);
        return true;
    }
    if (strcmp(sym, "GetDC") == 0) {
        d_stdcall_ret(c, 1, 0x00070001u);
        return true;
    }
    if (strcmp(sym, "ReleaseDC") == 0) {
        d_stdcall_ret(c, 2, 1u);
        return true;
    }
    if (strcmp(sym, "BeginPaint") == 0) {
        uint32_t hwnd = d_arg(c, 1), ps_va = d_arg(c, 2);
        ra2_win_t *w = find_win(hwnd);
        if (ps_va) {
            memset(c->mem + ps_va, 0, 64u);
            mem_w32(c, ps_va +  0u, 0x00070001u); /* hdc */
            mem_w32(c, ps_va +  4u, 0u);          /* fErase */
            if (w) {
                mem_w32(c, ps_va +  8u, (uint32_t)(w->dirty ? w->inv_l : 0));
                mem_w32(c, ps_va + 12u, (uint32_t)(w->dirty ? w->inv_t : 0));
                mem_w32(c, ps_va + 16u, (uint32_t)(w->dirty ? w->inv_r : w->w));
                mem_w32(c, ps_va + 20u, (uint32_t)(w->dirty ? w->inv_b : w->h));
            }
        }
        if (w) { w->dirty = false; w->paint_queued = false; }
        d_stdcall_ret(c, 2, 0x00070001u);
        return true;
    }
    if (strcmp(sym, "EndPaint") == 0) {
        d_stdcall_ret(c, 2, 1u);
        return true;
    }
    if (strcmp(sym, "AdjustWindowRect") == 0) {
        d_stdcall_ret(c, 3, 1u);
        return true;
    }
    if (strcmp(sym, "AdjustWindowRectEx") == 0) {
        d_stdcall_ret(c, 4, 1u);
        return true;
    }
    if (strcmp(sym, "GetNextDlgTabItem") == 0) {
        uint32_t hdlg = d_arg(c, 1), hctl = d_arg(c, 2), prev = d_arg(c, 3);
        uint32_t tabs[RA2_MAX_WINS];
        uint32_t n = 0u;
        int cur = -1;
        for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
            ra2_win_t *w = &g_wins[i];
            if (!w->used || w->parent != hdlg || !w->visible || !w->enabled) continue;
            if ((w->style & W32_WS_TABSTOP) == 0u) continue;
            if (w->hwnd == hctl) cur = (int)n;
            tabs[n++] = w->hwnd;
        }
        uint32_t res = 0u;
        if (n > 0u) {
            if (cur < 0) res = prev ? tabs[n - 1u] : tabs[0];
            else res = prev ? tabs[(cur + (int)n - 1) % (int)n] : tabs[(cur + 1) % (int)n];
        }
        d_stdcall_ret(c, 3, res);
        return true;
    }
    if (strcmp(sym, "TranslateAcceleratorA") == 0) {
        d_stdcall_ret(c, 3, 0u);
        return true;
    }
    if (strcmp(sym, "IsDialogMessageA") == 0) {
        uint32_t hdlg = d_arg(c, 1), msg_va = d_arg(c, 2);
        ra2_win_t *dlg = find_win(hdlg);
        if (!dlg || !dlg->visible || dlg->destroying || !msg_va || hdlg != topmost_visible_dialog()) {
            d_stdcall_ret(c, 2, 0u);
            return true;
        }
        uint32_t msg = mem_r32(c, msg_va + 4u);
        uint32_t wp  = mem_r32(c, msg_va + 8u);
        uint32_t lp  = mem_r32(c, msg_va + 12u);
        int32_t  ptx = (int32_t)mem_r32(c, msg_va + 20u);
        int32_t  pty = (int32_t)mem_r32(c, msg_va + 24u);

        if (msg == W32_WM_KEYDOWN && (wp == W32_VK_ESCAPE || wp == W32_VK_RETURN)) {
            d_stdcall_ret(c, 2, 1u);
            win32_dialog_dispatch_msg(c, hdlg, W32_WM_COMMAND,
                                      (wp == W32_VK_ESCAPE) ? W32_IDCANCEL : W32_IDOK, 0u);
            return true;
        }
        if (msg >= W32_WM_MOUSEMOVE && msg <= W32_WM_RBUTTONUP) {
            if (msg == W32_WM_LBUTTONDOWN || msg == W32_WM_LBUTTONDBLCLK) clear_button_press();
            uint32_t cap = g_capture_hwnd ? g_capture_hwnd : g_btn_capture_hwnd;
            ra2_win_t *target = NULL;
            if (cap) {
                target = find_win(cap);
                if (target && in_other_dialog(cap, hdlg)) {
                    /* Capture held by a window of another dialog: keep input on the top dialog. */
                    target = hit_test_child(hdlg, ptx, pty, true);
                }
            } else {
                target = hit_test_popup(ptx, pty, true);
                if (!target) target = hit_test_child(hdlg, ptx, pty, true);
            }
            if (!target) target = dlg;
            int32_t lx = ptx - target->x;
            int32_t ly = pty - target->y;
            uint32_t child_lp = ((uint32_t)(uint16_t)(int16_t)lx) | (((uint32_t)(uint16_t)(int16_t)ly) << 16);
            d_stdcall_ret(c, 2, 1u);
            win32_dialog_synth_cursor_msgs(c, target->hwnd, msg, ptx, pty);
            win32_dialog_dispatch_msg(c, target->hwnd, msg, wp, child_lp);
            if (msg == W32_WM_LBUTTONUP) clear_button_press();
            return true;
        }
        if (msg == W32_WM_KEYDOWN && find_win(g_focus_hwnd)) {
            uint32_t focus = in_other_dialog(g_focus_hwnd, hdlg) ? hdlg : g_focus_hwnd;
            d_stdcall_ret(c, 2, 1u);
            win32_dialog_dispatch_msg(c, focus, msg, wp, lp);
            return true;
        }
        d_stdcall_ret(c, 2, 0u);
        return true;
    }
    if (strcmp(sym, "GetForegroundWindow") == 0) {
        /* Single-process environment: the game's main window is always the
         * foreground window, matching GetActiveWindow in win32_shim.c (which
         * also always returns 0x00060001). gamemd 0x77de25 leaves the
         * fn_0077dc90 wait loop when this equals [0xb73550] (main hwnd). */
        d_stdcall_ret(c, 0, RA2_MAIN_HWND);
        return true;
    }
    if (strcmp(sym, "GetTopWindow") == 0) {
        uint32_t hwnd = d_arg(c, 1);
        uint32_t res = 0u;
        if (hwnd == 0u) {
            /* Top-level Z order: visible modeless dialogs sit above the main
             * window; the highest z_order wins. Owned dialogs are top-level
             * windows in Win32, so they count here. */
            res = RA2_MAIN_HWND;
            const ra2_win_t *best = NULL;
            for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                const ra2_win_t *d = &g_wins[i];
                if (!d->used || !d->is_dialog || !d->visible || d->destroying) continue;
                if (d->style & W32_WS_CHILD) continue;
                if (!best || d->z_order >= best->z_order) best = d;
            }
            if (best) res = best->hwnd;
        } else if (hwnd == RA2_MAIN_HWND || find_win(hwnd)) {
            /* Top child in Z order. Controls carry no z_order, so ties fall
             * back to creation order (earlier slot = created first = top). */
            const ra2_win_t *best = NULL;
            for (uint32_t i = 0; i < RA2_MAX_WINS; ++i) {
                const ra2_win_t *ch = &g_wins[i];
                if (!ch->used || ch->destroying || ch->parent != hwnd) continue;
                if (ch->is_dialog && !(ch->style & W32_WS_CHILD)) continue;
                if (!best || ch->z_order > best->z_order) best = ch;
            }
            if (best) res = best->hwnd;
        }
        d_stdcall_ret(c, 1, res);
        return true;
    }
    return false;
}

bool win32_dialog_mouse_captured(void) {
    return g_capture_hwnd != 0u || g_btn_capture_hwnd != 0u;
}

#define W32_WM_SETCURSOR 0x0020u

static uint32_t cursor_msg_to_window(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (win32_dialog_is_managed_hwnd(hwnd)) return win32_dialog_dispatch_msg(c, hwnd, msg, wp, lp);
    return win32_call_main_wndproc_msg(c, hwnd, msg, wp, lp);
}

void win32_dialog_synth_cursor_msgs(CPU *c, uint32_t hwnd, uint32_t mouse_msg,
                                    int32_t sx, int32_t sy) {
    if (!c || !hwnd || mouse_msg < 0x0200u || mouse_msg > 0x020Eu) return;
    if (!win32_cursor_synth_enabled()) return;
    if (win32_dialog_is_dead_hwnd(hwnd)) return;
    if (!win32_cursor_synth_enter()) return;
    uint32_t pt = ((uint32_t)(uint16_t)(int16_t)sx) | (((uint32_t)(uint16_t)(int16_t)sy) << 16);
    uint32_t ht = cursor_msg_to_window(c, hwnd, W32_WM_NCHITTEST, 0u, pt);
    if (!win32_dialog_mouse_captured()) {
        uint32_t lp = (ht & 0xFFFFu) | ((mouse_msg & 0xFFFFu) << 16);
        (void)cursor_msg_to_window(c, hwnd, W32_WM_SETCURSOR, hwnd, lp);
    }
    win32_cursor_synth_leave();
}

bool win32_dialog_handle_user32(CPU *c, const char *sym, uint32_t main_wndproc_va) {
    uint32_t outer = g_ret_val;
    bool outer_set = g_ret_set;
    g_ret_set = false;
    bool handled = handle_user32_impl(c, sym, main_wndproc_va);
    if (handled && g_ret_set) c->eax = g_ret_val;
    g_ret_val = outer;
    g_ret_set = outer_set;
    return handled;
}
