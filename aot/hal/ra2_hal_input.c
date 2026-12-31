#define _POSIX_C_SOURCE 200809L
#include "ra2_hal_input.h"
#include "ra2_hal_video.h"
#include "ra2_hal.h"

#include <math.h>
#include <stdio.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

#define RA2_INPUT_QUEUE_CAP 512u
#define RA2_MAX_TOUCHES     4

typedef struct {
    bool     active;
    uint64_t id;
    float    start_x;
    float    start_y;
    float    cur_x;
    float    cur_y;
    uint32_t start_ms;
} ra2_touch_slot_t;

typedef struct {
    pthread_mutex_t       lock;
    bool                  mutex_ready;
    bool                  initialized;

    /* Win32 message ring buffer */
    ra2_win32_msg_t       queue[RA2_INPUT_QUEUE_CAP];
    uint32_t              q_head;
    uint32_t              q_count;

    /* 256-key Win32 virtual-key table + per-message synchronized snapshot for
     * GetKeyState() so intra-frame bursts (e.g. Home tap + F-Atk toggle or
     * fast Ctrl+number) observe the modifier/key state at each popped message. */
    uint8_t               key_down[256];
    uint8_t               key_pressed[256];
    uint8_t               key_toggle[256];
    uint8_t               q_key_snap[RA2_INPUT_QUEUE_CAP][32];
    uint8_t               q_toggle_snap[RA2_INPUT_QUEUE_CAP][32];
    bool                  snap_active;
    uint8_t               snap_down[32];
    uint8_t               snap_toggle[32];

    /* Last queued WM_MOUSEMOVE game pixel and wParam, used to suppress
     * stationary/sub-pixel duplicate WM_MOUSEMOVE messages that would reset
     * RA2 ToolTipManager's 0x54544950 hover timer. */
    bool                  last_move_valid;
    int32_t               last_move_x;
    int32_t               last_move_y;
    uint32_t              last_move_wp;

    /* Game-space cursor */
    int32_t               cursor_x;
    int32_t               cursor_y;
    /* false until the first pointer/touch/SetCursorPos: report the screen
     * centre instead of (0,0), which sits on the edge-scroll zone. */
    bool                  cursor_known;

    /* Pointer lock: relative deltas accumulate in screen points so fractional
     * deltas are not lost. The anchor is dropped whenever something else moves
     * the game cursor (SetCursorPos, touch, absolute mouse), so the next delta
     * starts from the HAL cursor. */
    bool                  pointer_locked;
    bool                  rel_anchor_valid;
    float                 rel_sx;
    float                 rel_sy;
    int32_t               rel_gx;
    int32_t               rel_gy;
    uint32_t              set_cursor_calls;
    uint32_t              locked_ignored_abs;

    /* Touch state machine */
    float                 drag_deadzone_pt;
    uint32_t              long_press_ms;
    ra2_input_mode_t      mode;
    bool                  mode_sticky;
    uint8_t               mode_modifier_vk;
    bool                  mouse_lmb_as_rmb;
    ra2_two_finger_mode_t two_finger_mode;

    ra2_touch_slot_t      touches[RA2_MAX_TOUCHES];
    bool                  dragging;
    uint8_t               drag_button;
    bool                  long_press_fired;
    bool                  tf_rdrag;      /* two-finger hold-drag is holding the right button */

    bool                  two_finger_active;
    bool                  two_finger_moved;
    float                 tf_start_cx;
    float                 tf_start_cy;
    float                 tf_prev_cx;
    float                 tf_prev_cy;
    float                 tf_prev_dist;
    uint32_t              tf_last_ms;

    /* Last absolute mouse/hover position, for zero-motion detection. */
    bool                  abs_mouse_seen;
    float                 abs_mouse_x;
    float                 abs_mouse_y;

    /* Touch park (see ra2_input_set_touch_park). q_park marks the queued park
     * WM_MOUSEMOVE in parallel with queue[]; kept in sync on every removal. */
    uint8_t               q_park[RA2_INPUT_QUEUE_CAP];
    bool                  park_pending;   /* park move queued, not yet consumed */
    bool                  parked;         /* park move consumed; cursor is away */
    int32_t               park_from_x;    /* touch position the park moved away from */
    int32_t               park_from_y;
} ra2_input_state_t;

/* Touch park is a host option that survives shutdown/re-init, like the default
 * device. Off unless the host enables it and supplies coordinates. The host's
 * coordinates are kept as given and clamped to the current framebuffer size
 * whenever they are used. */
static pthread_mutex_t g_park_cfg_lock = PTHREAD_MUTEX_INITIALIZER;
static bool    g_touch_park = false;
static int32_t g_touch_park_x = RA2_TOUCH_PARK_UNSET;
static int32_t g_touch_park_y = RA2_TOUCH_PARK_UNSET;

static ra2_input_state_t g_in;
static void release_all_keys_locked(void);
static ra2_hud_rect_t  g_hud_rects[RA2_HUD_MAX_RECTS];
static uint32_t        g_hud_rect_count = 0u;
static pthread_mutex_t g_hud_lock = PTHREAD_MUTEX_INITIALIZER;
/* Buttons whose press was swallowed by a HUD hit: bit b set while held. */
static uint8_t         g_hud_swallowed = 0u;

/* Last input device. Kept outside g_in so readers never take g_in.lock and
 * work before the mutex exists. The default survives shutdown/re-init. */
static atomic_int      g_default_device = RA2_INPUT_DEVICE_MOUSE;
static atomic_int      g_last_device    = RA2_INPUT_DEVICE_MOUSE;
static atomic_uint     g_device_generation = 0u;

/* Caller holds g_in.lock (or the mutex does not exist yet). */
static void park_cancel_pending_locked(void);
static void park_mouse_takeover_locked(void);

static void note_device_locked(ra2_input_device_t dev) {
    if (dev == RA2_INPUT_DEVICE_MOUSE && g_in.initialized) {
        park_mouse_takeover_locked();
    }
    if (atomic_load_explicit(&g_last_device, memory_order_relaxed) != (int)dev) {
        /* Publish the device before the generation so a reader that sees a new
         * generation also sees the new device. */
        atomic_store_explicit(&g_last_device, (int)dev, memory_order_release);
        atomic_fetch_add_explicit(&g_device_generation, 1u, memory_order_release);
    }
}

ra2_input_device_t ra2_input_get_last_device(void) {
    return (ra2_input_device_t)atomic_load_explicit(&g_last_device, memory_order_acquire);
}

uint32_t ra2_input_get_device_generation(void) {
    return atomic_load_explicit(&g_device_generation, memory_order_acquire);
}

void ra2_input_set_default_device(ra2_input_device_t dev) {
    if (dev != RA2_INPUT_DEVICE_TOUCH && dev != RA2_INPUT_DEVICE_MOUSE) {
        return;
    }
    atomic_store_explicit(&g_default_device, (int)dev, memory_order_release);
    if (g_in.mutex_ready) {
        pthread_mutex_lock(&g_in.lock);
        note_device_locked(dev);
        pthread_mutex_unlock(&g_in.lock);
    } else {
        note_device_locked(dev);
    }
}

static uint32_t current_mouse_wparam_locked(void) {
    uint32_t wp = 0u;
    if (g_in.key_down[RA2_VK_LBUTTON]) wp |= RA2_MK_LBUTTON;
    if (g_in.key_down[RA2_VK_RBUTTON]) wp |= RA2_MK_RBUTTON;
    if (g_in.key_down[RA2_VK_MBUTTON]) wp |= RA2_MK_MBUTTON;
    if (g_in.key_down[RA2_VK_SHIFT])   wp |= RA2_MK_SHIFT;
    if (g_in.key_down[RA2_VK_CONTROL]) wp |= RA2_MK_CONTROL;
    return wp;
}

static void cursor_locked(int32_t *x, int32_t *y) {
    if (!g_in.cursor_known) {
        uint32_t w = 0, h = 0;
        ra2_pixel_format_t fmt;
        ra2_video_get_size(&w, &h, &fmt);
        *x = (int32_t)(w / 2u);
        *y = (int32_t)(h / 2u);
        return;
    }
    *x = g_in.cursor_x;
    *y = g_in.cursor_y;
}

static void pack_key_snap_locked(uint8_t out_down[32], uint8_t out_toggle[32]) {
    memset(out_down, 0, 32u);
    memset(out_toggle, 0, 32u);
    for (uint32_t vk = 0u; vk < 256u; ++vk) {
        if (g_in.key_down[vk]) {
            out_down[vk >> 3u] |= (uint8_t)(1u << (vk & 7u));
        }
        if (g_in.key_toggle[vk]) {
            out_toggle[vk >> 3u] |= (uint8_t)(1u << (vk & 7u));
        }
    }
}

/* US AT Set-1 scan code in bits 16..23 plus extended-key flag in bit 24,
 * matching win32_shim.c MapVirtualKeyA / GetKeyNameTextA. */
static uint32_t vk_to_lparam_scan(uint8_t vk) {
    static const uint8_t letter_sc[26] = {
        0x1Eu, 0x30u, 0x2Eu, 0x20u, 0x12u, 0x21u, 0x22u, 0x23u, 0x17u,
        0x24u, 0x25u, 0x26u, 0x32u, 0x31u, 0x18u, 0x19u, 0x10u, 0x13u,
        0x1Fu, 0x14u, 0x16u, 0x2Fu, 0x11u, 0x2Du, 0x15u, 0x2Cu
    };
    static const uint8_t numpad_sc[10] = {
        0x52u, 0x4Fu, 0x50u, 0x51u, 0x4Bu, 0x4Cu, 0x4Du, 0x47u, 0x48u, 0x49u
    };
    if (vk >= (uint8_t)'A' && vk <= (uint8_t)'Z') {
        return (uint32_t)letter_sc[vk - (uint8_t)'A'] << 16;
    }
    if (vk >= (uint8_t)'1' && vk <= (uint8_t)'9') {
        return (uint32_t)(0x02u + (vk - (uint8_t)'1')) << 16;
    }
    if (vk == (uint8_t)'0') {
        return 0x0Bu << 16;
    }
    if (vk >= RA2_VK_F1 && vk <= 0x79u /* VK_F10 */) {
        return (uint32_t)(0x3Bu + (vk - RA2_VK_F1)) << 16;
    }
    if (vk >= 0x60u && vk <= 0x69u /* VK_NUMPAD0..9 */) {
        return (uint32_t)numpad_sc[vk - 0x60u] << 16;
    }
    switch (vk) {
        case RA2_VK_ESCAPE:   return 0x01u << 16;
        case RA2_VK_BACK:     return 0x0Eu << 16;
        case RA2_VK_TAB:      return 0x0Fu << 16;
        case RA2_VK_RETURN:   return 0x1Cu << 16;
        case RA2_VK_CONTROL:
        case 0xA2u:           return 0x1Du << 16;
        case 0xA3u:           return (0x0100u | 0x1Du) << 16;
        case RA2_VK_SHIFT:
        case 0xA0u:           return 0x2Au << 16;
        case 0xA1u:           return 0x36u << 16;
        case RA2_VK_MENU:
        case 0xA4u:           return 0x38u << 16;
        case 0xA5u:           return (0x0100u | 0x38u) << 16;
        case RA2_VK_SPACE:    return 0x39u << 16;
        case RA2_VK_CAPITAL:  return 0x3Au << 16;
        case RA2_VK_PAUSE:    return 0x45u << 16;
        case 0x90u:           return (0x0100u | 0x45u) << 16; /* VK_NUMLOCK */
        case 0x91u:           return 0x46u << 16;             /* VK_SCROLL */
        case RA2_VK_PRIOR:    return (0x0100u | 0x49u) << 16;
        case RA2_VK_NEXT:     return (0x0100u | 0x51u) << 16;
        case RA2_VK_END:      return (0x0100u | 0x4Fu) << 16;
        case RA2_VK_HOME:     return (0x0100u | 0x47u) << 16;
        case RA2_VK_LEFT:     return (0x0100u | 0x4Bu) << 16;
        case RA2_VK_UP:       return (0x0100u | 0x48u) << 16;
        case RA2_VK_RIGHT:    return (0x0100u | 0x4Du) << 16;
        case RA2_VK_DOWN:     return (0x0100u | 0x50u) << 16;
        case 0x2Cu:           return (0x0100u | 0x37u) << 16; /* VK_SNAPSHOT */
        case RA2_VK_INSERT:   return (0x0100u | 0x52u) << 16;
        case RA2_VK_DELETE:   return (0x0100u | 0x53u) << 16;
        case 0x6Au:           return 0x37u << 16;             /* VK_MULTIPLY */
        case 0x6Bu:           return 0x4Eu << 16;             /* VK_ADD */
        case 0x6Du:           return 0x4Au << 16;             /* VK_SUBTRACT */
        case 0x6Eu:           return 0x53u << 16;             /* VK_DECIMAL */
        case 0x6Fu:           return (0x0100u | 0x35u) << 16; /* VK_DIVIDE */
        case 0x7Au:           return 0x57u << 16;             /* VK_F11 */
        case RA2_VK_F12:      return 0x58u << 16;
        case 0xBAu:           return 0x27u << 16;             /* ; */
        case 0xBBu:           return 0x0Du << 16;             /* = */
        case 0xBCu:           return 0x33u << 16;             /* , */
        case 0xBDu:           return 0x0Cu << 16;             /* - */
        case 0xBEu:           return 0x34u << 16;             /* . */
        case 0xBFu:           return 0x35u << 16;             /* / */
        case 0xC0u:           return 0x29u << 16;             /* ` */
        case 0xDBu:           return 0x1Au << 16;             /* [ */
        case 0xDCu:           return 0x2Bu << 16;             /* \ */
        case 0xDDu:           return 0x1Bu << 16;             /* ] */
        case 0xDEu:           return 0x28u << 16;             /* ' */
        default:              return 0u;
    }
}

static void enqueue_msg_locked(uint32_t msg, uint32_t wparam, uint32_t lparam, uint32_t time_ms, int32_t x, int32_t y) {
    if (g_in.q_count >= RA2_INPUT_QUEUE_CAP) {
        /* Drop oldest message on overflow */
        if (g_in.q_park[g_in.q_head]) {
            g_in.park_pending = false; /* never delivered: cursor stays put */
            g_in.last_move_valid = false;
        }
        g_in.q_head = (g_in.q_head + 1u) % RA2_INPUT_QUEUE_CAP;
        g_in.q_count--;
    }
    uint32_t tail = (g_in.q_head + g_in.q_count) % RA2_INPUT_QUEUE_CAP;
    g_in.q_park[tail]        = 0u;
    pack_key_snap_locked(g_in.q_key_snap[tail], g_in.q_toggle_snap[tail]);
    g_in.queue[tail].msg     = msg;
    g_in.queue[tail].wparam  = wparam;
    g_in.queue[tail].lparam  = lparam;
    /* MSG.time: callers without an event timestamp pass 0; stamp those with
     * the monotonic clock so mouse/keyboard messages carry a real time
     * (unverified whether this matters for hover tooltips). */
    g_in.queue[tail].time_ms = time_ms ? time_ms : ra2_hal_time_ms();
    g_in.queue[tail].pt_x    = x;
    g_in.queue[tail].pt_y    = y;
    g_in.q_count++;
}

static void set_key_locked(uint8_t vk, bool down, uint32_t char_code, uint32_t time_ms) {
    bool was_down = g_in.key_down[vk] != 0u;
    g_in.key_down[vk] = down ? 1u : 0u;
    g_in.snap_active = false;
    int32_t cx, cy;
    cursor_locked(&cx, &cy);
    uint32_t scan_bits = vk_to_lparam_scan(vk);
    if (down) {
        if (!was_down) {
            g_in.key_pressed[vk] = 1u;
            g_in.key_toggle[vk] ^= 1u;
        }
        uint32_t lp = (was_down ? 0x40000001u : 0x00000001u) | scan_bits;
        enqueue_msg_locked(RA2_WM_KEYDOWN, (uint32_t)vk, lp, time_ms, cx, cy);
        if (char_code != 0u) {
            enqueue_msg_locked(RA2_WM_CHAR, char_code, lp, time_ms, cx, cy);
        }
    } else if (was_down) {
        enqueue_msg_locked(RA2_WM_KEYUP, (uint32_t)vk, 0xC0000001u | scan_bits, time_ms, cx, cy);
    }
}

static void emit_mouse_move_game_locked(int32_t gx, int32_t gy, uint32_t time_ms) {
    uint32_t wp = current_mouse_wparam_locked();
    g_in.cursor_x = gx;
    g_in.cursor_y = gy;
    g_in.cursor_known = true;
    g_in.last_move_valid = true;
    g_in.last_move_x = gx;
    g_in.last_move_y = gy;
    g_in.last_move_wp = wp;
    enqueue_msg_locked(RA2_WM_MOUSEMOVE, wp, ra2_make_lparam(gx, gy), time_ms, gx, gy);
}

static void emit_mouse_move_if_changed_locked(int32_t gx, int32_t gy, uint32_t time_ms) {
    uint32_t wp = current_mouse_wparam_locked();
    g_in.cursor_x = gx;
    g_in.cursor_y = gy;
    g_in.cursor_known = true;
    if (g_in.last_move_valid &&
        g_in.last_move_x == gx &&
        g_in.last_move_y == gy &&
        g_in.last_move_wp == wp) {
        return;
    }
    emit_mouse_move_game_locked(gx, gy, time_ms);
}

static void emit_mouse_btn_game_locked(uint8_t button, bool down, int32_t gx, int32_t gy, uint32_t time_ms) {
    g_in.cursor_x = gx;
    g_in.cursor_y = gy;
    g_in.cursor_known = true;
    g_in.snap_active = false;
    uint8_t  vk  = RA2_VK_LBUTTON;
    uint32_t msg = down ? RA2_WM_LBUTTONDOWN : RA2_WM_LBUTTONUP;
    if (button == 1u) {
        vk  = RA2_VK_RBUTTON;
        msg = down ? RA2_WM_RBUTTONDOWN : RA2_WM_RBUTTONUP;
    } else if (button == 2u) {
        vk  = RA2_VK_MBUTTON;
        msg = down ? RA2_WM_MBUTTONDOWN : RA2_WM_MBUTTONUP;
    }
    if (down && !g_in.key_down[vk]) {
        g_in.key_pressed[vk] = 1u;
    }
    g_in.key_down[vk] = down ? 1u : 0u;
    enqueue_msg_locked(msg, current_mouse_wparam_locked(), ra2_make_lparam(gx, gy), time_ms, gx, gy);
}

static uint8_t modifier_vk_for_mode(ra2_input_mode_t mode) {
    switch (mode) {
        case RA2_INPUT_MODE_FORCE_ATTACK: return RA2_VK_CONTROL;
        case RA2_INPUT_MODE_FORCE_MOVE:   return RA2_VK_MENU;
        case RA2_INPUT_MODE_WAYPOINT:     return (uint8_t)'Z';
        default:                          return 0u;
    }
}

static void set_mode_locked(ra2_input_mode_t mode, bool sticky, uint32_t time_ms) {
    uint8_t old_vk = g_in.mode_modifier_vk;
    uint8_t new_vk = modifier_vk_for_mode(mode);
    if (old_vk && old_vk != new_vk) {
        set_key_locked(old_vk, false, 0u, time_ms);
        g_in.mode_modifier_vk = 0u;
    }
    g_in.mode        = mode;
    g_in.mode_sticky = sticky;
    if (new_vk && new_vk != old_vk) {
        set_key_locked(new_vk, true, 0u, time_ms);
        g_in.mode_modifier_vk = new_vk;
    }
}

static void emit_host_mouse_btn_locked(uint8_t button, bool down, int32_t gx, int32_t gy, uint32_t time_ms) {
    uint8_t effective_btn = button;
    bool consumed_non_sticky = false;
    if (button == 0u) {
        if (down) {
            if (g_in.mode == RA2_INPUT_MODE_RIGHT_CLICK) {
                effective_btn = 1u;
                g_in.mouse_lmb_as_rmb = true;
            } else {
                g_in.mouse_lmb_as_rmb = false;
            }
        } else {
            if (g_in.mouse_lmb_as_rmb) {
                effective_btn = 1u;
                g_in.mouse_lmb_as_rmb = false;
            }
            if (!g_in.mode_sticky && g_in.mode != RA2_INPUT_MODE_NORMAL) {
                consumed_non_sticky = true;
            }
        }
    }
    emit_mouse_btn_game_locked(effective_btn, down, gx, gy, time_ms);
    if (consumed_non_sticky) {
        set_mode_locked(RA2_INPUT_MODE_NORMAL, false, time_ms);
    }
}

static int count_active_touches_locked(void) {
    int n = 0;
    for (int i = 0; i < RA2_MAX_TOUCHES; ++i) {
        if (g_in.touches[i].active) n++;
    }
    return n;
}

static ra2_touch_slot_t *find_touch_locked(uint64_t id) {
    for (int i = 0; i < RA2_MAX_TOUCHES; ++i) {
        if (g_in.touches[i].active && g_in.touches[i].id == id) {
            return &g_in.touches[i];
        }
    }
    return NULL;
}

static void get_first_two_touches_locked(ra2_touch_slot_t **a, ra2_touch_slot_t **b) {
    *a = NULL;
    *b = NULL;
    for (int i = 0; i < RA2_MAX_TOUCHES; ++i) {
        if (g_in.touches[i].active) {
            if (!*a) *a = &g_in.touches[i];
            else if (!*b) { *b = &g_in.touches[i]; break; }
        }
    }
}

int ra2_input_init(float drag_deadzone_pt, uint32_t long_press_ms) {
    if (!g_in.mutex_ready) {
        if (pthread_mutex_init(&g_in.lock, NULL) != 0) {
            return -1;
        }
        g_in.mutex_ready = true;
    }
    pthread_mutex_lock(&g_in.lock);
    g_in.q_head            = 0u;
    g_in.q_count           = 0u;
    memset(g_in.key_down,    0, sizeof(g_in.key_down));
    memset(g_in.key_pressed, 0, sizeof(g_in.key_pressed));
    memset(g_in.key_toggle,  0, sizeof(g_in.key_toggle));
    memset(g_in.q_key_snap,  0, sizeof(g_in.q_key_snap));
    memset(g_in.q_toggle_snap, 0, sizeof(g_in.q_toggle_snap));
    memset(g_in.snap_down,   0, sizeof(g_in.snap_down));
    memset(g_in.snap_toggle, 0, sizeof(g_in.snap_toggle));
    g_in.snap_active       = false;
    g_in.last_move_valid   = false;
    g_in.last_move_x       = 0;
    g_in.last_move_y       = 0;
    g_in.last_move_wp      = 0u;
    memset(g_in.touches,     0, sizeof(g_in.touches));
    memset(g_in.q_park,      0, sizeof(g_in.q_park));
    g_in.park_pending      = false;
    g_in.parked            = false;
    g_in.cursor_x          = 0;
    g_in.cursor_y          = 0;
    g_in.cursor_known      = false;
    g_in.pointer_locked    = false;
    g_in.rel_anchor_valid  = false;
    g_in.drag_deadzone_pt  = drag_deadzone_pt > 0.0f ? drag_deadzone_pt : 10.0f;
    g_in.long_press_ms     = long_press_ms ? long_press_ms : 450u;
    g_in.mode              = RA2_INPUT_MODE_NORMAL;
    g_in.mode_sticky       = false;
    g_in.mode_modifier_vk  = 0u;
    g_in.mouse_lmb_as_rmb  = false;
    g_in.two_finger_mode   = RA2_TWO_FINGER_NONE;
    g_in.dragging          = false;
    g_in.drag_button       = 0u;
    g_in.long_press_fired  = false;
    g_in.two_finger_active = false;
    g_in.two_finger_moved  = false;
    g_in.abs_mouse_seen    = false;
    g_in.abs_mouse_x       = 0.0f;
    g_in.abs_mouse_y       = 0.0f;
    atomic_store_explicit(&g_last_device,
                          atomic_load_explicit(&g_default_device, memory_order_acquire),
                          memory_order_release);
    atomic_store_explicit(&g_device_generation, 0u, memory_order_release);
    pthread_mutex_lock(&g_hud_lock);
    g_hud_swallowed = 0u;
    pthread_mutex_unlock(&g_hud_lock);
    g_in.initialized       = true;
    pthread_mutex_unlock(&g_in.lock);
    return 0;
}

static int32_t park_clamp_axis(int32_t v, uint32_t size) {
    int32_t lo = RA2_TOUCH_PARK_EDGE_MARGIN;
    int32_t hi = (int32_t)size - 1 - RA2_TOUCH_PARK_EDGE_MARGIN;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

/* Clamp to the current framebuffer. Returns false when the framebuffer is too
 * small to keep the edge margin (or video has no size yet). */
static bool park_clamp_to_screen(int32_t *x, int32_t *y) {
    uint32_t w = 0, h = 0;
    ra2_video_get_size(&w, &h, NULL);
    uint32_t min = 2u * (uint32_t)RA2_TOUCH_PARK_EDGE_MARGIN + 1u;
    if (w < min || h < min) {
        return false;
    }
    *x = park_clamp_axis(*x, w);
    *y = park_clamp_axis(*y, h);
    return true;
}

/* Effective park target for the current framebuffer. */
static bool park_target(int32_t *x, int32_t *y) {
    pthread_mutex_lock(&g_park_cfg_lock);
    bool on = g_touch_park;
    *x = g_touch_park_x;
    *y = g_touch_park_y;
    pthread_mutex_unlock(&g_park_cfg_lock);
    return on && park_clamp_to_screen(x, y);
}

void ra2_input_shutdown(void) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    g_in.initialized = false;
    g_in.q_count     = 0u;
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_tick(uint32_t now_ms) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (!g_in.initialized) {
        pthread_mutex_unlock(&g_in.lock);
        return;
    }

    if (count_active_touches_locked() == 1 && !g_in.dragging && !g_in.two_finger_active && !g_in.long_press_fired) {
        ra2_touch_slot_t *t = NULL, *unused = NULL;
        get_first_two_touches_locked(&t, &unused);
        if (t && now_ms >= t->start_ms && (now_ms - t->start_ms) >= g_in.long_press_ms) {
            int32_t gx = 0, gy = 0;
            ra2_video_screen_to_game(t->cur_x, t->cur_y, &gx, &gy);
            /* Long-press fires Force Attack (Ctrl + Left Click) */
            bool press_ctrl = (g_in.mode_modifier_vk != RA2_VK_CONTROL);
            if (press_ctrl) {
                set_key_locked(RA2_VK_CONTROL, true, 0u, now_ms);
            }
            emit_mouse_move_game_locked(gx, gy, now_ms);
            emit_mouse_btn_game_locked(0u, true, gx, gy, now_ms);
            emit_mouse_btn_game_locked(0u, false, gx, gy, now_ms);
            if (press_ctrl) {
                set_key_locked(RA2_VK_CONTROL, false, 0u, now_ms);
            }
            g_in.long_press_fired = true;
        }
    }
    pthread_mutex_unlock(&g_in.lock);
}

bool ra2_input_peek_message(ra2_win32_msg_t *out_msg, uint32_t filter_min, uint32_t filter_max, uint32_t remove_flags) {
    if (!out_msg || !g_in.mutex_ready) {
        return false;
    }
    pthread_mutex_lock(&g_in.lock);
    if (!g_in.initialized || g_in.q_count == 0u) {
        pthread_mutex_unlock(&g_in.lock);
        return false;
    }

    bool any = (filter_min == 0u && filter_max == 0u);
    uint32_t match_offset = g_in.q_count;
    for (uint32_t i = 0; i < g_in.q_count; ++i) {
        uint32_t idx = (g_in.q_head + i) % RA2_INPUT_QUEUE_CAP;
        uint32_t m = g_in.queue[idx].msg;
        if (any || (m >= filter_min && m <= filter_max)) {
            match_offset = i;
            break;
        }
    }
    if (match_offset >= g_in.q_count) {
        pthread_mutex_unlock(&g_in.lock);
        return false;
    }

    uint32_t match_idx = (g_in.q_head + match_offset) % RA2_INPUT_QUEUE_CAP;
    if (g_in.q_park[match_idx]) {
        /* The framebuffer may have changed size since the park was queued. */
        int32_t tx = 0, ty = 0;
        if (park_target(&tx, &ty)) {
            g_in.queue[match_idx].pt_x = tx;
            g_in.queue[match_idx].pt_y = ty;
            g_in.queue[match_idx].lparam = ra2_make_lparam(tx, ty);
        } else {
            park_cancel_pending_locked();
            pthread_mutex_unlock(&g_in.lock);
            return ra2_input_peek_message(out_msg, filter_min, filter_max, remove_flags);
        }
    }
    *out_msg = g_in.queue[match_idx];

    if (remove_flags & RA2_PM_REMOVE) {
        bool was_park = g_in.q_park[match_idx] != 0u;
        uint8_t popped_down[32];
        uint8_t popped_toggle[32];
        memcpy(popped_down, g_in.q_key_snap[match_idx], sizeof(popped_down));
        memcpy(popped_toggle, g_in.q_toggle_snap[match_idx], sizeof(popped_toggle));
        if (match_offset == 0u) {
            g_in.q_head = (g_in.q_head + 1u) % RA2_INPUT_QUEUE_CAP;
        } else {
            /* Compact queue preserving order */
            for (uint32_t i = match_offset; i + 1u < g_in.q_count; ++i) {
                uint32_t dst = (g_in.q_head + i) % RA2_INPUT_QUEUE_CAP;
                uint32_t src = (g_in.q_head + i + 1u) % RA2_INPUT_QUEUE_CAP;
                g_in.queue[dst] = g_in.queue[src];
                g_in.q_park[dst] = g_in.q_park[src];
                memcpy(g_in.q_key_snap[dst], g_in.q_key_snap[src], 32u);
                memcpy(g_in.q_toggle_snap[dst], g_in.q_toggle_snap[src], 32u);
            }
        }
        g_in.q_count--;
        if (g_in.q_count > 0u) {
            memcpy(g_in.snap_down, popped_down, sizeof(popped_down));
            memcpy(g_in.snap_toggle, popped_toggle, sizeof(popped_toggle));
            g_in.snap_active = true;
        } else {
            g_in.snap_active = false;
        }
        if (was_park && g_in.park_pending) {
            /* The game consumed the park move: the cursor is now away. */
            g_in.park_pending = false;
            g_in.parked = true;
            g_in.cursor_x = out_msg->pt_x;
            g_in.cursor_y = out_msg->pt_y;
            g_in.cursor_known = true;
            g_in.last_move_valid = true;
            g_in.last_move_x = out_msg->pt_x;
            g_in.last_move_y = out_msg->pt_y;
            g_in.last_move_wp = out_msg->wparam;
        }
    }

    pthread_mutex_unlock(&g_in.lock);
    return true;
}

bool ra2_input_pop_message(ra2_win32_msg_t *out_msg) {
    return ra2_input_peek_message(out_msg, 0u, 0u, RA2_PM_REMOVE);
}

uint32_t ra2_input_queue_count(void) {
    if (!g_in.mutex_ready) {
        return 0u;
    }
    pthread_mutex_lock(&g_in.lock);
    uint32_t c = g_in.q_count;
    pthread_mutex_unlock(&g_in.lock);
    return c;
}

int16_t ra2_input_get_async_key_state(uint8_t vk) {
    if (!g_in.mutex_ready) {
        return 0;
    }
    pthread_mutex_lock(&g_in.lock);
    uint16_t state = 0u;
    if (g_in.key_down[vk])    state |= 0x8000u;
    if (g_in.key_pressed[vk]) state |= 0x0001u;
    g_in.key_pressed[vk] = 0u;
    pthread_mutex_unlock(&g_in.lock);
    return (int16_t)state;
}

int16_t ra2_input_get_key_state(uint8_t vk) {
    if (!g_in.mutex_ready) {
        return 0;
    }
    pthread_mutex_lock(&g_in.lock);
    uint16_t state = 0u;
    if (g_in.snap_active) {
        if ((g_in.snap_down[vk >> 3u] >> (vk & 7u)) & 1u)   state |= 0x8000u;
        if ((g_in.snap_toggle[vk >> 3u] >> (vk & 7u)) & 1u) state |= 0x0001u;
    } else {
        if (g_in.key_down[vk])   state |= 0x8000u;
        if (g_in.key_toggle[vk]) state |= 0x0001u;
    }
    pthread_mutex_unlock(&g_in.lock);
    return (int16_t)state;
}

void ra2_input_get_cursor_pos(int32_t *out_x, int32_t *out_y) {
    if (!g_in.mutex_ready) {
        if (out_x) *out_x = 0;
        if (out_y) *out_y = 0;
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    int32_t cx, cy;
    cursor_locked(&cx, &cy);
    if (out_x) *out_x = cx;
    if (out_y) *out_y = cy;
    pthread_mutex_unlock(&g_in.lock);
}


/* ---- Pointer lock ------------------------------------------------------- */

static void screen_size(float *sw, float *sh) {
    ra2_viewport_t vp;
    ra2_video_get_viewport(&vp);
    uint32_t gw = 0, gh = 0;
    ra2_pixel_format_t fmt;
    ra2_video_get_size(&gw, &gh, &fmt);
    *sw = vp.screen_width  > 0.0f ? vp.screen_width  : (float)gw;
    *sh = vp.screen_height > 0.0f ? vp.screen_height : (float)gh;
}

/* Inverse of ra2_video_screen_to_game (pixel centre). */
static void game_to_screen(int32_t gx, int32_t gy, float *sx, float *sy) {
    ra2_viewport_t vp;
    ra2_video_get_viewport(&vp);
    uint32_t gw = 0, gh = 0;
    ra2_pixel_format_t fmt;
    ra2_video_get_size(&gw, &gh, &fmt);
    float sw, sh;
    screen_size(&sw, &sh);
    float nfx = 0.0f, nfy = 0.0f, nfw = 1.0f, nfh = 1.0f;
    ra2_video_get_aspect_fit_norm(&nfx, &nfy, &nfw, &nfh);
    float zoom = vp.zoom >= 1.0f ? vp.zoom : 1.0f;
    float u = ((float)gx + 0.5f) / (float)(gw ? gw : 1u);
    float v = ((float)gy + 0.5f) / (float)(gh ? gh : 1u);
    float nx = (u - 0.5f - vp.pan_x) * zoom + 0.5f;
    float ny = (v - 0.5f - vp.pan_y) * zoom + 0.5f;
    *sx = (nfx + nx * nfw) * sw;
    *sy = (nfy + ny * nfh) * sh;
}

static float clampf(float v, float lo, float hi) {
    if (hi < lo) hi = lo;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

void ra2_input_set_pointer_locked(bool locked) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.pointer_locked != locked) {
        g_in.pointer_locked = locked;
        g_in.rel_anchor_valid = false;
        int32_t cx, cy;
        cursor_locked(&cx, &cy);
        fprintf(stderr, "[input] pointer lock -> %s cursor=(%d,%d)\n", locked ? "locked" : "unlocked", (int)cx, (int)cy);
    }
    pthread_mutex_unlock(&g_in.lock);
}

bool ra2_input_get_pointer_locked(void) {
    if (!g_in.mutex_ready) {
        return false;
    }
    pthread_mutex_lock(&g_in.lock);
    bool locked = g_in.pointer_locked;
    pthread_mutex_unlock(&g_in.lock);
    return locked;
}

void ra2_input_mouse_move_relative(float dx, float dy) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized && g_in.pointer_locked) {
        if (dx == 0.0f && dy == 0.0f) {
            pthread_mutex_unlock(&g_in.lock);
            return;
        }
        note_device_locked(RA2_INPUT_DEVICE_MOUSE);
        int32_t cx, cy;
        cursor_locked(&cx, &cy);
        if (!g_in.rel_anchor_valid || g_in.rel_gx != cx || g_in.rel_gy != cy) {
            game_to_screen(cx, cy, &g_in.rel_sx, &g_in.rel_sy);
        }
        float sw, sh;
        screen_size(&sw, &sh);
        float nx = g_in.rel_sx + dx;
        float ny = g_in.rel_sy + dy;
        bool clamped = nx < 0.0f || ny < 0.0f || nx > sw - 1.0f || ny > sh - 1.0f;
        g_in.rel_sx = clampf(nx, 0.0f, sw - 1.0f);
        g_in.rel_sy = clampf(ny, 0.0f, sh - 1.0f);
        int32_t gx = 0, gy = 0;
        ra2_video_screen_to_game(g_in.rel_sx, g_in.rel_sy, &gx, &gy);
        emit_mouse_move_if_changed_locked(gx, gy, 0u);
        if (clamped) {
            /* Re-anchor on the pixel centre so the clamped edge position does
             * not shift later deltas by the sub-pixel offset. */
            game_to_screen(gx, gy, &g_in.rel_sx, &g_in.rel_sy);
        }
        g_in.rel_gx = gx;
        g_in.rel_gy = gy;
        g_in.rel_anchor_valid = true;
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_mouse_button_at_cursor(uint8_t button, bool down) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        if (down) {
            /* Presses only: releases synthesized on lock changes/disconnects
             * must not switch the device. */
            note_device_locked(RA2_INPUT_DEVICE_MOUSE);
        }
        int32_t cx, cy;
        cursor_locked(&cx, &cy);
        emit_host_mouse_btn_locked(button, down, cx, cy, 0u);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_set_cursor_pos(int32_t x, int32_t y) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        park_cancel_pending_locked();
        g_in.parked = false;
    }
    g_in.cursor_x = x;
    g_in.cursor_y = y;
    g_in.cursor_known = true;
    g_in.rel_anchor_valid = false;
    g_in.last_move_valid = false;
    uint32_t n = ++g_in.set_cursor_calls;
    if (n <= 40u || n % 200u == 0u) {
        fprintf(stderr, "[input] SetCursorPos #%u src=SetCursorPos (%d,%d) locked=%d\n",
                (unsigned)n, (int)x, (int)y, g_in.pointer_locked ? 1 : 0);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_post_message(uint32_t msg, uint32_t wparam, uint32_t lparam, int32_t pt_x, int32_t pt_y) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        enqueue_msg_locked(msg, wparam, lparam, 0u, pt_x, pt_y);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_post_quit(int32_t exit_code) {
    ra2_input_post_message(RA2_WM_QUIT, (uint32_t)exit_code, 0u, 0, 0);
}

void ra2_input_set_mode(ra2_input_mode_t mode, bool sticky) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        set_mode_locked(mode, sticky, 0u);
    } else {
        g_in.mode        = mode;
        g_in.mode_sticky = sticky;
    }
    pthread_mutex_unlock(&g_in.lock);
}

ra2_input_mode_t ra2_input_get_mode(void) {
    if (!g_in.mutex_ready) {
        return RA2_INPUT_MODE_NORMAL;
    }
    pthread_mutex_lock(&g_in.lock);
    ra2_input_mode_t m = g_in.mode;
    pthread_mutex_unlock(&g_in.lock);
    return m;
}

void ra2_input_set_two_finger_mode(ra2_two_finger_mode_t mode) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    g_in.two_finger_mode = mode;
    pthread_mutex_unlock(&g_in.lock);
}

ra2_two_finger_mode_t ra2_input_get_two_finger_mode(void) {
    if (!g_in.mutex_ready) {
        return RA2_TWO_FINGER_NONE;
    }
    pthread_mutex_lock(&g_in.lock);
    ra2_two_finger_mode_t m = g_in.two_finger_mode;
    pthread_mutex_unlock(&g_in.lock);
    return m;
}

/* ---- Touch park ---------------------------------------------------------- */

bool ra2_input_touch_park_default_for(uint32_t game_w, uint32_t game_h, int32_t *x, int32_t *y) {
    bool ok = game_w >= 800u && game_w <= (uint32_t)INT32_MAX && game_h >= 600u;
    if (x) *x = ok ? (int32_t)(game_w - 89u) : RA2_TOUCH_PARK_UNSET;
    if (y) *y = ok ? 121 : RA2_TOUCH_PARK_UNSET;
    return ok;
}


void ra2_input_set_touch_park(bool enabled, int32_t game_x, int32_t game_y) {
    bool on = enabled && game_x != RA2_TOUCH_PARK_UNSET && game_y != RA2_TOUCH_PARK_UNSET;
    bool locked = false;
    if (g_in.mutex_ready) {
        pthread_mutex_lock(&g_in.lock);
        locked = true;
    }
    pthread_mutex_lock(&g_park_cfg_lock);
    g_touch_park = on;
    g_touch_park_x = on ? game_x : RA2_TOUCH_PARK_UNSET;
    g_touch_park_y = on ? game_y : RA2_TOUCH_PARK_UNSET;
    pthread_mutex_unlock(&g_park_cfg_lock);
    if (locked) {
        if (!on && g_in.initialized) {
            park_cancel_pending_locked();
        }
        pthread_mutex_unlock(&g_in.lock);
    }
}

bool ra2_input_get_touch_park(int32_t *x, int32_t *y) {
    pthread_mutex_lock(&g_park_cfg_lock);
    bool on = g_touch_park;
    int32_t tx = g_touch_park_x;
    int32_t ty = g_touch_park_y;
    pthread_mutex_unlock(&g_park_cfg_lock);
    if (on) {
        (void)park_clamp_to_screen(&tx, &ty);
    }
    if (x) *x = tx;
    if (y) *y = ty;
    return on;
}

/* Caller holds g_in.lock. Remove the queued park move, if still queued. */
static void park_cancel_pending_locked(void) {
    if (!g_in.park_pending) {
        return;
    }
    for (uint32_t i = 0; i < g_in.q_count; ++i) {
        uint32_t idx = (g_in.q_head + i) % RA2_INPUT_QUEUE_CAP;
        if (!g_in.q_park[idx]) {
            continue;
        }
        for (uint32_t j = i; j + 1u < g_in.q_count; ++j) {
            uint32_t dst = (g_in.q_head + j) % RA2_INPUT_QUEUE_CAP;
            uint32_t src = (g_in.q_head + j + 1u) % RA2_INPUT_QUEUE_CAP;
            g_in.queue[dst] = g_in.queue[src];
            g_in.q_park[dst] = g_in.q_park[src];
            memcpy(g_in.q_key_snap[dst], g_in.q_key_snap[src], 32u);
            memcpy(g_in.q_toggle_snap[dst], g_in.q_toggle_snap[src], 32u);
        }
        g_in.q_count--;
        break;
    }
    g_in.park_pending = false;
    g_in.last_move_valid = false;
}

/* Caller holds g_in.lock. Mouse activity takes over: drop a pending park; if
 * already parked, restore the last touch point without queuing a message, so
 * locked relative mouse movement starts from the last touch point. */
static void park_mouse_takeover_locked(void) {
    park_cancel_pending_locked();
    if (g_in.parked) {
        g_in.parked = false;
        g_in.cursor_x = g_in.park_from_x;
        g_in.cursor_y = g_in.park_from_y;
    }
}

/* Caller holds g_in.lock. A touch gesture finished: queue a move to the park
 * position without moving the reported cursor yet. */
static void park_schedule_locked(uint32_t time_ms) {
    int32_t tx = 0, ty = 0;
    if (!g_in.cursor_known || !park_target(&tx, &ty)) {
        return;
    }
    if (ra2_input_get_last_device() != RA2_INPUT_DEVICE_TOUCH) {
        return;
    }
    park_cancel_pending_locked();
    cursor_locked(&g_in.park_from_x, &g_in.park_from_y);
    g_in.parked = false;
    uint32_t wp = current_mouse_wparam_locked();
    enqueue_msg_locked(RA2_WM_MOUSEMOVE, wp,
                       ra2_make_lparam(tx, ty), time_ms, tx, ty);
    uint32_t tail = (g_in.q_head + g_in.q_count - 1u) % RA2_INPUT_QUEUE_CAP;
    g_in.q_park[tail] = 1u;
    g_in.park_pending = true;
    g_in.last_move_valid = true;
    g_in.last_move_x = tx;
    g_in.last_move_y = ty;
    g_in.last_move_wp = wp;
}

/* Caller holds g_in.lock. Before a new touch gesture: if the cursor is parked,
 * move it back to this touch point first. */
static void park_restore_locked(int32_t gx, int32_t gy, uint32_t time_ms) {
    park_cancel_pending_locked();
    if (g_in.parked) {
        g_in.parked = false;
        emit_mouse_move_game_locked(gx, gy, time_ms);
    }
}

void ra2_input_touch_event(const ra2_touch_event_t *ev) {
    if (!ev || !g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (!g_in.initialized) {
        pthread_mutex_unlock(&g_in.lock);
        return;
    }

    if (ev->phase == RA2_TOUCH_BEGAN) {
        /* Finger press: back to touch immediately. Indirect-pointer (mouse)
         * touches never reach here; the iPad host routes them as mouse. */
        note_device_locked(RA2_INPUT_DEVICE_TOUCH);
        /* The next absolute mouse position counts as motion even if it equals
         * the last mouse position seen before the finger press. */
        g_in.abs_mouse_seen = false;
        ra2_touch_slot_t *slot = find_touch_locked(ev->touch_id);
        if (!slot) {
            for (int i = 0; i < RA2_MAX_TOUCHES; ++i) {
                if (!g_in.touches[i].active) {
                    slot = &g_in.touches[i];
                    break;
                }
            }
        }
        if (slot) {
            slot->active   = true;
            slot->id       = ev->touch_id;
            slot->start_x  = ev->screen_x;
            slot->start_y  = ev->screen_y;
            slot->cur_x    = ev->screen_x;
            slot->cur_y    = ev->screen_y;
            slot->start_ms = ev->timestamp_ms;
        }

        int n = count_active_touches_locked();
        if (n == 1) {
            int32_t pgx = 0, pgy = 0;
            ra2_video_screen_to_game(ev->screen_x, ev->screen_y, &pgx, &pgy);
            park_restore_locked(pgx, pgy, ev->timestamp_ms);
            g_in.dragging          = false;
            g_in.drag_button       = 0u;
            g_in.long_press_fired  = false;
            g_in.two_finger_active = false;
            g_in.two_finger_moved  = false;
            g_in.tf_rdrag          = false;
        } else if (n >= 2) {
            /* Cancel any in-progress single-finger box drag cleanly if 2nd finger joins */
            if (g_in.dragging) {
                int32_t gx, gy;
                cursor_locked(&gx, &gy);
                emit_mouse_btn_game_locked(g_in.drag_button, false, gx, gy, ev->timestamp_ms);
                g_in.dragging = false;
            }
            ra2_touch_slot_t *a = NULL, *b = NULL;
            get_first_two_touches_locked(&a, &b);
            if (a && b) {
                float cx = 0.5f * (a->cur_x + b->cur_x);
                float cy = 0.5f * (a->cur_y + b->cur_y);
                float dx = a->cur_x - b->cur_x;
                float dy = a->cur_y - b->cur_y;
                g_in.two_finger_active = true;
                g_in.two_finger_moved  = false;
                g_in.tf_start_cx       = cx;
                g_in.tf_start_cy       = cy;
                g_in.tf_prev_cx        = cx;
                g_in.tf_prev_cy        = cy;
                g_in.tf_prev_dist      = hypotf(dx, dy);
                g_in.tf_last_ms        = ev->timestamp_ms;
            }
        }
    } else if (ev->phase == RA2_TOUCH_MOVED) {
        ra2_touch_slot_t *slot = find_touch_locked(ev->touch_id);
        if (!slot) {
            pthread_mutex_unlock(&g_in.lock);
            return;
        }
        slot->cur_x = ev->screen_x;
        slot->cur_y = ev->screen_y;

        int n = count_active_touches_locked();
        if (n == 1 && !g_in.two_finger_active && !g_in.long_press_fired) {
            float dist = hypotf(slot->cur_x - slot->start_x, slot->cur_y - slot->start_y);
            if (!g_in.dragging && dist >= g_in.drag_deadzone_pt) {
                int32_t sx = 0, sy = 0;
                ra2_video_screen_to_game(slot->start_x, slot->start_y, &sx, &sy);
                g_in.drag_button = (g_in.mode == RA2_INPUT_MODE_RIGHT_CLICK) ? 1u : 0u;
                emit_mouse_move_game_locked(sx, sy, ev->timestamp_ms);
                emit_mouse_btn_game_locked(g_in.drag_button, true, sx, sy, ev->timestamp_ms);
                g_in.dragging = true;
            }
            if (g_in.dragging) {
                int32_t gx = 0, gy = 0;
                ra2_video_screen_to_game(slot->cur_x, slot->cur_y, &gx, &gy);
                emit_mouse_move_if_changed_locked(gx, gy, ev->timestamp_ms);
            }
        } else if (n >= 2 && g_in.two_finger_active) {
            ra2_touch_slot_t *a = NULL, *b = NULL;
            get_first_two_touches_locked(&a, &b);
            if (a && b) {
                float cx = 0.5f * (a->cur_x + b->cur_x);
                float cy = 0.5f * (a->cur_y + b->cur_y);
                float dist = hypotf(a->cur_x - b->cur_x, a->cur_y - b->cur_y);

                float total_move = hypotf(cx - g_in.tf_start_cx, cy - g_in.tf_start_cy);
                float pinch_ratio = (g_in.tf_prev_dist > 10.0f && dist > 10.0f) ? (dist / g_in.tf_prev_dist) : 1.0f;

                if (total_move >= g_in.drag_deadzone_pt || fabsf(pinch_ratio - 1.0f) >= 0.04f) {
                    g_in.two_finger_moved = true;
                }

                if (g_in.two_finger_moved) {
                    float dcx = cx - g_in.tf_prev_cx;
                    float dcy = cy - g_in.tf_prev_cy;
                    if (g_in.two_finger_mode == RA2_TWO_FINGER_NONE) {
                        /* Viewport stays fit to screen. Two-finger drag = right-button drag
                         * (RA2 right-drag map scroll): press at the start centroid, follow
                         * the centroid, release when the last finger lifts. */
                        int32_t gx = 0, gy = 0;
                        if (!g_in.tf_rdrag) {
                            ra2_video_screen_to_game(g_in.tf_start_cx, g_in.tf_start_cy, &gx, &gy);
                            emit_mouse_move_game_locked(gx, gy, ev->timestamp_ms);
                            emit_mouse_btn_game_locked(1u, true, gx, gy, ev->timestamp_ms);
                            g_in.tf_rdrag = true;
                        }
                        ra2_video_screen_to_game(cx, cy, &gx, &gy);
                        emit_mouse_move_if_changed_locked(gx, gy, ev->timestamp_ms);
                    } else if (g_in.two_finger_mode == RA2_TWO_FINGER_VIEWPORT) {
                        ra2_viewport_t vp;
                        ra2_video_get_viewport(&vp);
                        float fit_x, fit_y, fit_w, fit_h;
                        ra2_video_get_aspect_fit_norm(&fit_x, &fit_y, &fit_w, &fit_h);
                        float sw = vp.screen_width  > 0.0f ? vp.screen_width  : 1.0f;
                        float sh = vp.screen_height > 0.0f ? vp.screen_height : 1.0f;
                        float fw = fit_w * sw;
                        float fh = fit_h * sh;
                        float pan_dx = (fw > 1.0f) ? (-dcx / (fw * vp.zoom)) : 0.0f;
                        float pan_dy = (fh > 1.0f) ? (-dcy / (fh * vp.zoom)) : 0.0f;
                        ra2_video_adjust_zoom_pan(pinch_ratio, pan_dx, pan_dy);
                    } else {
                        /* Camera scroll mode: emit directional arrow key pulses */
                        if (dcx >  6.0f) { set_key_locked(RA2_VK_LEFT,  true, 0u, ev->timestamp_ms); set_key_locked(RA2_VK_LEFT,  false, 0u, ev->timestamp_ms); }
                        if (dcx < -6.0f) { set_key_locked(RA2_VK_RIGHT, true, 0u, ev->timestamp_ms); set_key_locked(RA2_VK_RIGHT, false, 0u, ev->timestamp_ms); }
                        if (dcy >  6.0f) { set_key_locked(RA2_VK_UP,    true, 0u, ev->timestamp_ms); set_key_locked(RA2_VK_UP,    false, 0u, ev->timestamp_ms); }
                        if (dcy < -6.0f) { set_key_locked(RA2_VK_DOWN,  true, 0u, ev->timestamp_ms); set_key_locked(RA2_VK_DOWN,  false, 0u, ev->timestamp_ms); }
                    }
                }

                g_in.tf_prev_cx   = cx;
                g_in.tf_prev_cy   = cy;
                g_in.tf_prev_dist = dist;
                g_in.tf_last_ms   = ev->timestamp_ms;
            }
        }
    } else if (ev->phase == RA2_TOUCH_ENDED || ev->phase == RA2_TOUCH_CANCELLED) {
        ra2_touch_slot_t *slot = find_touch_locked(ev->touch_id);
        if (!slot) {
            pthread_mutex_unlock(&g_in.lock);
            return;
        }
        slot->cur_x  = ev->screen_x;
        slot->cur_y  = ev->screen_y;
        slot->active = false;

        int remaining = count_active_touches_locked();
        bool cancelled = (ev->phase == RA2_TOUCH_CANCELLED);

        if (g_in.two_finger_active) {
            if (remaining == 0) {
                if (g_in.tf_rdrag) {
                    int32_t gx, gy;
                    cursor_locked(&gx, &gy);
                    emit_mouse_btn_game_locked(1u, false, gx, gy, ev->timestamp_ms);
                    g_in.tf_rdrag = false;
                } else if (!cancelled && !g_in.two_finger_moved) {
                    /* Clean two-finger tap -> Right Click (RA2 deselect / command) */
                    int32_t gx = 0, gy = 0;
                    ra2_video_screen_to_game(g_in.tf_start_cx, g_in.tf_start_cy, &gx, &gy);
                    emit_mouse_move_game_locked(gx, gy, ev->timestamp_ms);
                    emit_mouse_btn_game_locked(1u, true, gx, gy, ev->timestamp_ms);
                    emit_mouse_btn_game_locked(1u, false, gx, gy, ev->timestamp_ms);
                }
                g_in.two_finger_active = false;
                g_in.two_finger_moved  = false;
            }
        } else if (remaining == 0) {
            int32_t gx = 0, gy = 0;
            ra2_video_screen_to_game(slot->cur_x, slot->cur_y, &gx, &gy);

            if (g_in.dragging) {
                emit_mouse_move_game_locked(gx, gy, ev->timestamp_ms);
                emit_mouse_btn_game_locked(g_in.drag_button, false, gx, gy, ev->timestamp_ms);
                g_in.dragging = false;
                if (!g_in.mode_sticky && g_in.mode != RA2_INPUT_MODE_NORMAL) {
                    set_mode_locked(RA2_INPUT_MODE_NORMAL, false, ev->timestamp_ms);
                }
            } else if (!cancelled && !g_in.long_press_fired) {
                /* Clean single-finger tap */
                uint8_t btn = (g_in.mode == RA2_INPUT_MODE_RIGHT_CLICK) ? 1u : 0u;
                emit_mouse_move_game_locked(gx, gy, ev->timestamp_ms);
                emit_mouse_btn_game_locked(btn, true, gx, gy, ev->timestamp_ms);
                emit_mouse_btn_game_locked(btn, false, gx, gy, ev->timestamp_ms);
                if (!g_in.mode_sticky && g_in.mode != RA2_INPUT_MODE_NORMAL) {
                    set_mode_locked(RA2_INPUT_MODE_NORMAL, false, ev->timestamp_ms);
                }
            }
            g_in.long_press_fired = false;
        }
        if (remaining == 0) {
            park_schedule_locked(ev->timestamp_ms);
        }
    }

    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_key_event(uint8_t vk, bool down, uint32_t char_code) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        set_key_locked(vk, down, char_code, 0u);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_mouse_move(float screen_x, float screen_y) {
    if (!g_in.mutex_ready) {
        return;
    }
    int32_t gx = 0, gy = 0;
    ra2_video_screen_to_game(screen_x, screen_y, &gx, &gy);
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized && g_in.pointer_locked) {
        /* Absolute UIKit pointer position while locked: ignore (see header). */
        uint32_t n = ++g_in.locked_ignored_abs;
        if (n <= 40u || n % 200u == 0u) {
            int32_t cx, cy;
            cursor_locked(&cx, &cy);
            fprintf(stderr, "[input] mouse_move ignored #%u src=absolute locked=1 screen=(%d,%d) cursor=(%d,%d)\n",
                    (unsigned)n, (int)screen_x, (int)screen_y, (int)cx, (int)cy);
        }
    } else if (g_in.initialized) {
        if (!g_in.abs_mouse_seen || screen_x != g_in.abs_mouse_x || screen_y != g_in.abs_mouse_y) {
            note_device_locked(RA2_INPUT_DEVICE_MOUSE);
        }
        g_in.abs_mouse_seen = true;
        g_in.abs_mouse_x = screen_x;
        g_in.abs_mouse_y = screen_y;
        emit_mouse_move_if_changed_locked(gx, gy, 0u);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_mouse_button(uint8_t button, bool down, float screen_x, float screen_y) {
    if (!g_in.mutex_ready) {
        return;
    }
    int32_t gx = 0, gy = 0;
    ra2_video_screen_to_game(screen_x, screen_y, &gx, &gy);
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        if (down) {
            note_device_locked(RA2_INPUT_DEVICE_MOUSE);
        }
        if (g_in.pointer_locked) {
            /* Keep the HAL cursor; the passed UIKit position may be stale. */
            cursor_locked(&gx, &gy);
        }
        emit_host_mouse_btn_locked(button, down, gx, gy, 0u);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_mouse_wheel(int32_t delta, float screen_x, float screen_y) {
    if (!g_in.mutex_ready) {
        return;
    }
    int32_t gx = 0, gy = 0;
    ra2_video_screen_to_game(screen_x, screen_y, &gx, &gy);
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        if (delta != 0) {
            note_device_locked(RA2_INPUT_DEVICE_MOUSE);
        }
        if (g_in.pointer_locked) {
            cursor_locked(&gx, &gy);
        }
        uint32_t wp = (((uint32_t)(uint16_t)(int16_t)delta) << 16) | current_mouse_wparam_locked();
        enqueue_msg_locked(RA2_WM_MOUSEWHEEL, wp, ra2_make_lparam(gx, gy), 0u, gx, gy);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_set_app_active(bool active) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        int32_t cx, cy;
        cursor_locked(&cx, &cy);
        if (!active) {
            /* Nothing may stay held across a background/resign: release mouse
             * buttons and gesture state (touches are cancelled by UIKit anyway). */
            static const uint8_t btn_vk[3] = { RA2_VK_LBUTTON, RA2_VK_RBUTTON, RA2_VK_MBUTTON };
            for (uint8_t b = 0; b < 3u; ++b) {
                if (g_in.key_down[btn_vk[b]]) emit_mouse_btn_game_locked(b, false, cx, cy, 0u);
            }
            set_mode_locked(RA2_INPUT_MODE_NORMAL, false, 0u);
            /* Keys released while the app is inactive never report their release. */
            release_all_keys_locked();
            g_in.mouse_lmb_as_rmb  = false;
            for (int i = 0; i < RA2_MAX_TOUCHES; ++i) g_in.touches[i].active = false;
            g_in.dragging          = false;
            g_in.drag_button       = 0u;
            g_in.long_press_fired  = false;
            g_in.two_finger_active = false;
            g_in.two_finger_moved  = false;
            g_in.tf_rdrag          = false;
        }
        enqueue_msg_locked(RA2_WM_ACTIVATEAPP, active ? 1u : 0u, 0u, 0u, cx, cy);
    }
    pthread_mutex_unlock(&g_in.lock);
}

/* ---- Host fallback cursor ------------------------------------------------ */

static _Atomic(ra2_cursor_state_provider_fn) g_cursor_provider = NULL;

void ra2_input_set_cursor_state_provider(ra2_cursor_state_provider_fn fn) {
    atomic_store_explicit(&g_cursor_provider, fn, memory_order_release);
}

void ra2_input_get_host_cursor_overlay(ra2_host_cursor_overlay_t *out) {
    if (!out) {
        return;
    }
    memset(out, 0, sizeof(*out));
    ra2_cursor_state_provider_fn fn = atomic_load_explicit(&g_cursor_provider, memory_order_acquire);
    if (!fn) {
        return;
    }
    ra2_cursor_display_state_t st;
    memset(&st, 0, sizeof(st));
    if (!fn(&st)) {
        return;
    }
    out->idc    = st.idc;
    out->game_x = st.game_x;
    out->game_y = st.game_y;
    ra2_video_game_to_screen(st.game_x, st.game_y, &out->screen_x, &out->screen_y);
    out->visible = st.win32_visible &&
                   ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE;
}

/* ---- Host HUD / lifecycle helpers --------------------------------------- */

void ra2_input_note_touch(void) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        note_device_locked(RA2_INPUT_DEVICE_TOUCH);
        g_in.abs_mouse_seen = false;
    }
    pthread_mutex_unlock(&g_in.lock);
}

/* Caller holds g_in.lock. */
static void release_all_keys_locked(void) {
    for (uint32_t vk = 0; vk < 256u; ++vk) {
        if (vk == RA2_VK_LBUTTON || vk == RA2_VK_RBUTTON || vk == RA2_VK_MBUTTON) {
            continue; /* mouse buttons are released separately */
        }
        if (g_in.key_down[vk]) {
            set_key_locked((uint8_t)vk, false, 0u, 0u);
        }
    }
}

void ra2_input_release_all_keys(void) {
    if (!g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        release_all_keys_locked();
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_tap_command_key(uint8_t vk, uint32_t char_code) {
    if (vk == 0u || !g_in.mutex_ready) {
        return;
    }
    pthread_mutex_lock(&g_in.lock);
    if (g_in.initialized) {
        if (g_in.mode != RA2_INPUT_MODE_NORMAL) {
            set_mode_locked(RA2_INPUT_MODE_NORMAL, false, 0u);
        }
        if (g_in.key_down[vk]) {
            /* Clear any stuck down state so WM_KEYDOWN carries bit 30 == 0
             * (WWKeyboardClass drops auto-repeat WM_KEYDOWNs). */
            set_key_locked(vk, false, 0u, 0u);
        }
        set_key_locked(vk, true, char_code, 0u);
        set_key_locked(vk, false, 0u, 0u);
    }
    pthread_mutex_unlock(&g_in.lock);
}

void ra2_input_get_cursor_screen_pos(float *out_x, float *out_y) {
    int32_t cx = 0, cy = 0;
    ra2_input_get_cursor_pos(&cx, &cy);
    ra2_video_game_to_screen(cx, cy, out_x, out_y);
}


void ra2_input_set_hud_rects(const ra2_hud_rect_t *rects, uint32_t count) {
    pthread_mutex_lock(&g_hud_lock);
    if (!rects) count = 0u;
    if (count > RA2_HUD_MAX_RECTS) count = RA2_HUD_MAX_RECTS;
    for (uint32_t i = 0; i < count; ++i) g_hud_rects[i] = rects[i];
    g_hud_rect_count = count;
    pthread_mutex_unlock(&g_hud_lock);
}

int32_t ra2_input_hud_hit_test(float x, float y) {
    int32_t hit = -1;
    pthread_mutex_lock(&g_hud_lock);
    for (uint32_t i = 0; i < g_hud_rect_count; ++i) {
        const ra2_hud_rect_t *r = &g_hud_rects[i];
        if (x >= r->x && x < r->x + r->w && y >= r->y && y < r->y + r->h) {
            hit = (int32_t)i;
        }
    }
    pthread_mutex_unlock(&g_hud_lock);
    return hit;
}

int32_t ra2_input_hud_mouse_button(uint8_t button, bool down) {
    if (button > 2u) {
        return -1;
    }
    uint8_t bit = (uint8_t)(1u << button);
    if (down) {
        /* Only the left button activates HUD buttons. */
        if (button != 0u || !ra2_input_get_pointer_locked()) {
            ra2_input_mouse_button_at_cursor(button, true);
            return -1;
        }
        float sx = 0.0f, sy = 0.0f;
        ra2_input_get_cursor_screen_pos(&sx, &sy);
        int32_t hit = ra2_input_hud_hit_test(sx, sy);
        if (hit >= 0) {
            pthread_mutex_lock(&g_hud_lock);
            g_hud_swallowed |= bit;
            pthread_mutex_unlock(&g_hud_lock);
            /* A HUD click is mouse activity. */
            if (g_in.mutex_ready) {
                pthread_mutex_lock(&g_in.lock);
                if (g_in.initialized) note_device_locked(RA2_INPUT_DEVICE_MOUSE);
                pthread_mutex_unlock(&g_in.lock);
            }
            return hit;
        }
        ra2_input_mouse_button_at_cursor(button, true);
        return -1;
    }
    pthread_mutex_lock(&g_hud_lock);
    bool swallowed = (g_hud_swallowed & bit) != 0u;
    g_hud_swallowed &= (uint8_t)~bit;
    pthread_mutex_unlock(&g_hud_lock);
    if (swallowed) {
        return -1; /* paired release swallowed; nothing to trigger */
    }
    ra2_input_mouse_button_at_cursor(button, false);
    return -1;
}
