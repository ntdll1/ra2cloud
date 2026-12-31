#ifndef RA2_HAL_INPUT_H
#define RA2_HAL_INPUT_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Win32 message IDs consumed by RA2 USER32 PeekMessageA / GetMessageA */
#define RA2_WM_QUIT         0x0012u
#define RA2_WM_ACTIVATEAPP  0x001Cu
#define RA2_WM_KEYDOWN      0x0100u
#define RA2_WM_KEYUP        0x0101u
#define RA2_WM_CHAR         0x0102u
#define RA2_WM_MOUSEMOVE    0x0200u
#define RA2_WM_LBUTTONDOWN  0x0201u
#define RA2_WM_LBUTTONUP    0x0202u
#define RA2_WM_RBUTTONDOWN  0x0204u
#define RA2_WM_RBUTTONUP    0x0205u
#define RA2_WM_MBUTTONDOWN  0x0207u
#define RA2_WM_MBUTTONUP    0x0208u
#define RA2_WM_MOUSEWHEEL   0x020Au

/* PeekMessageA flags */
#define RA2_PM_NOREMOVE     0x0000u
#define RA2_PM_REMOVE       0x0001u

/* Mouse wParam modifier flags (MK_*) */
#define RA2_MK_LBUTTON      0x0001u
#define RA2_MK_RBUTTON      0x0002u
#define RA2_MK_SHIFT        0x0004u
#define RA2_MK_CONTROL      0x0008u
#define RA2_MK_MBUTTON      0x0010u

/* Common Win32 Virtual-Key codes */
#define RA2_VK_LBUTTON      0x01u
#define RA2_VK_RBUTTON      0x02u
#define RA2_VK_MBUTTON      0x04u
#define RA2_VK_BACK         0x08u
#define RA2_VK_TAB          0x09u
#define RA2_VK_RETURN       0x0Du
#define RA2_VK_SHIFT        0x10u
#define RA2_VK_CONTROL      0x11u
#define RA2_VK_MENU         0x12u /* Alt */
#define RA2_VK_PAUSE        0x13u
#define RA2_VK_CAPITAL      0x14u
#define RA2_VK_ESCAPE       0x1Bu
#define RA2_VK_SPACE        0x20u
#define RA2_VK_PRIOR        0x21u /* Page Up */
#define RA2_VK_NEXT         0x22u /* Page Down */
#define RA2_VK_END          0x23u
#define RA2_VK_HOME         0x24u
#define RA2_VK_LEFT         0x25u
#define RA2_VK_UP           0x26u
#define RA2_VK_RIGHT        0x27u
#define RA2_VK_DOWN         0x28u
#define RA2_VK_INSERT       0x2Du
#define RA2_VK_DELETE       0x2Eu
#define RA2_VK_F1           0x70u
#define RA2_VK_F12          0x7Bu

/* Pack (x, y) into Win32 mouse lParam */
static inline uint32_t ra2_make_lparam(int32_t x, int32_t y) {
    return ((uint32_t)(uint16_t)(int16_t)x) | (((uint32_t)(uint16_t)(int16_t)y) << 16);
}

typedef struct {
    uint32_t msg;
    uint32_t wparam;
    uint32_t lparam;
    uint32_t time_ms;
    int32_t  pt_x;
    int32_t  pt_y;
} ra2_win32_msg_t;

typedef enum {
    RA2_INPUT_MODE_NORMAL       = 0, /* Tap = LMB, Drag = Box Select, 2-finger tap = RMB */
    RA2_INPUT_MODE_FORCE_ATTACK = 1, /* Tap = Ctrl + LMB */
    RA2_INPUT_MODE_FORCE_MOVE   = 2, /* Tap = Alt + LMB */
    RA2_INPUT_MODE_WAYPOINT     = 3, /* Tap = Z + LMB */
    RA2_INPUT_MODE_RIGHT_CLICK  = 4  /* Tap = RMB */
} ra2_input_mode_t;

typedef enum {
    RA2_TWO_FINGER_VIEWPORT      = 0, /* 2-finger pan/pinch zooms & pans the Metal viewport */
    RA2_TWO_FINGER_CAMERA_SCROLL = 1, /* 2-finger pan emits arrow keys to scroll RA2 camera */
    RA2_TWO_FINGER_NONE          = 2  /* 2-finger pan/pinch ignored (default); 2-finger tap is still right click */
} ra2_two_finger_mode_t;

typedef enum {
    RA2_TOUCH_BEGAN     = 0,
    RA2_TOUCH_MOVED     = 1,
    RA2_TOUCH_ENDED     = 2,
    RA2_TOUCH_CANCELLED = 3
} ra2_touch_phase_t;

typedef struct {
    uint64_t          touch_id;
    ra2_touch_phase_t phase;
    float             screen_x;
    float             screen_y;
    uint32_t          timestamp_ms;
} ra2_touch_event_t;

int  ra2_input_init(float drag_deadzone_pt, uint32_t long_press_ms);
void ra2_input_shutdown(void);
void ra2_input_tick(uint32_t now_ms);

/* Win32 USER32 shim interface (called from AOT thread) */
bool     ra2_input_peek_message(ra2_win32_msg_t *out_msg, uint32_t filter_min, uint32_t filter_max, uint32_t remove_flags);
bool     ra2_input_pop_message(ra2_win32_msg_t *out_msg);
uint32_t ra2_input_queue_count(void);

int16_t  ra2_input_get_async_key_state(uint8_t vk);
int16_t  ra2_input_get_key_state(uint8_t vk);
void     ra2_input_get_cursor_pos(int32_t *out_x, int32_t *out_y);
void     ra2_input_set_cursor_pos(int32_t x, int32_t y);

void     ra2_input_post_message(uint32_t msg, uint32_t wparam, uint32_t lparam, int32_t pt_x, int32_t pt_y);
void     ra2_input_post_quit(int32_t exit_code);

/* Mode toggles for iPad HUD overlay */
void                  ra2_input_set_mode(ra2_input_mode_t mode, bool sticky);
ra2_input_mode_t      ra2_input_get_mode(void);
void                  ra2_input_set_two_finger_mode(ra2_two_finger_mode_t mode);
ra2_two_finger_mode_t ra2_input_get_two_finger_mode(void);

/* Platform input ingestion (called from UIKit / GameController main thread) */
void ra2_input_touch_event(const ra2_touch_event_t *ev);
void ra2_input_key_event(uint8_t vk, bool down, uint32_t char_code);
void ra2_input_mouse_move(float screen_x, float screen_y);
void ra2_input_mouse_button(uint8_t button, bool down, float screen_x, float screen_y);
void ra2_input_mouse_wheel(int32_t delta, float screen_x, float screen_y);
void ra2_input_set_app_active(bool active);

/* Pointer lock (iPadOS prefersPointerLocked). While locked the HAL cursor is the
 * only pointer state: GCMouse relative deltas are accumulated here, and absolute
 * mouse positions coming from UIKit (hover, indirect-pointer touches, their
 * button and wheel events) are ignored so they cannot fight the relative cursor.
 * Finger touches still move the cursor. Buttons and wheel while locked act at
 * the current HAL cursor. SetCursorPos updates the same cursor, so the next
 * relative delta continues from the position the game set. */
void ra2_input_set_pointer_locked(bool locked);
bool ra2_input_get_pointer_locked(void);
/* dx/dy in screen points, +x right, +y down. Ignored while unlocked. */
void ra2_input_mouse_move_relative(float dx, float dy);
/* Button event at the current HAL cursor (no coordinate change). */
void ra2_input_mouse_button_at_cursor(uint8_t button, bool down);

/* Last input device ("pointer mode"). Thread-safe: readers are lock-free atomics
 * and may be called from any thread (including the AOT thread). Writers run
 * under the input lock. The generation increases by 1 on every device change,
 * so the runtime can detect switches by comparing generations.
 *
 * Switches to MOUSE: a non-zero relative mouse delta while pointer-locked, an
 * absolute mouse move / hover whose position changed, a mouse button press,
 * a non-zero wheel. Switches to TOUCH: a finger press (RA2_TOUCH_BEGAN).
 * Does not switch: button releases, zero motion, absolute mouse positions
 * ignored while locked, relative deltas ignored while unlocked, pointer lock
 * changes, SetCursorPos, keyboard, app activation.
 *
 * Default when the host never calls ra2_input_set_default_device(): MOUSE.
 * The iPad host sets TOUCH. ra2_input_init() (also via ra2_hal_init) restores
 * the last device to the default and resets the generation to 0. */
typedef enum {
    RA2_INPUT_DEVICE_TOUCH = 0,
    RA2_INPUT_DEVICE_MOUSE = 1
} ra2_input_device_t;

ra2_input_device_t ra2_input_get_last_device(void);
uint32_t           ra2_input_get_device_generation(void);
/* Sets the platform default and applies it immediately (before or after init).
 * Values other than TOUCH/MOUSE are ignored. */
void               ra2_input_set_default_device(ra2_input_device_t dev);

/* ---- Host fallback cursor (menu pointer drawn by the host) -------------- */

/* Standard Win32 cursor resource ids reported by the runtime. */
#define RA2_IDC_ARROW 32512u
#define RA2_IDC_WAIT  32514u

/* Cursor display state supplied by the runtime (aot-menu-cursor:
 * ra2_cursor_get_state). The runtime adapts its own struct into this one. */
typedef struct {
    uint32_t idc;         /* RA2_IDC_ARROW, RA2_IDC_WAIT, ...; 0 = unknown/named */
    int32_t  game_x;      /* game coordinates, same as GetCursorPos */
    int32_t  game_y;
    int32_t  show_count;  /* ShowCursor display count */
    bool     win32_visible; /* runtime's "system cursor should be visible":
                             * show_count >= 0 and cursor handle non-NULL */
} ra2_cursor_display_state_t;

/* Returns false when no state is available (then the overlay stays hidden).
 * May be called from any thread; must not call back into HAL cursor queries. */
typedef bool (*ra2_cursor_state_provider_fn)(ra2_cursor_display_state_t *out);

/* Register the cursor-state provider. The runtime calls this during its
 * initialization (reverse registration: the host does not look up runtime
 * symbols). NULL unregisters. While no provider is registered, the host
 * cursor overlay stays hidden. Thread-safe. */
void ra2_input_set_cursor_state_provider(ra2_cursor_state_provider_fn fn);

typedef struct {
    bool     visible;   /* draw the host cursor this frame */
    float    screen_x;  /* hotspot (top-left of the arrow) in view points */
    float    screen_y;
    uint32_t idc;       /* shape to draw; 0 = unknown, draw the arrow */
    int32_t  game_x;
    int32_t  game_y;
} ra2_host_cursor_overlay_t;

/* visible = provider available && last input device == MOUSE && win32_visible.
 * Position comes from the provider (game coordinates) mapped through
 * ra2_video_game_to_screen. Thread-safe; call once per displayed frame. */
void ra2_input_get_host_cursor_overlay(ra2_host_cursor_overlay_t *out);

/* ---- Host HUD / lifecycle helpers --------------------------------------- */

/* Finger touched a native host control (e.g. a HUD button): switch the last
 * input device to TOUCH. Sends nothing to the game. No-op before init. */
void ra2_input_note_touch(void);

/* Release every pressed keyboard key (not the mouse buttons) with WM_KEYUP.
 * For app deactivation; ra2_input_set_app_active(false) calls it too. */
void ra2_input_release_all_keys(void);

/* Tap a standalone HUD command hotkey (e.g. Home -> 'H'/'h'): atomically exits
 * any active HUD tactical click mode (F-Atk Ctrl / F-Move Alt / Waypt Z / RMB)
 * so WWKeyboardClass does not encode Ctrl+Key or Alt+Key, clears any stuck
 * down state on vk so WM_KEYDOWN lParam bit 30 is 0, and queues a single
 * press + optional WM_CHAR + release. */
void ra2_input_tap_command_key(uint8_t vk, uint32_t char_code);

/* Current HAL cursor in view points (centre of the cursor's game pixel). */
void ra2_input_get_cursor_screen_pos(float *out_x, float *out_y);

/* Native host controls (HUD buttons) in the input view's point coordinates.
 * The host updates them whenever layout changes. At most RA2_HUD_MAX_RECTS. */
#define RA2_HUD_MAX_RECTS 16u
typedef struct {
    float x, y, w, h;
} ra2_hud_rect_t;
void ra2_input_set_hud_rects(const ra2_hud_rect_t *rects, uint32_t count);

/* Index of the HUD rect containing (x, y) (left/top inclusive, right/bottom
 * exclusive), or -1. Later rects win when they overlap. */
int32_t ra2_input_hud_hit_test(float x, float y);

/* Mouse button from the host while the pointer is locked. When a press lands
 * on a HUD rect, the press and the matching release are swallowed (not sent to
 * the game) and the HUD index is returned, so the host can trigger the button.
 * Returns -1 when the event went to the game as usual. Thread-safe. */
int32_t ra2_input_hud_mouse_button(uint8_t button, bool down);

/* ---- Touch park ---------------------------------------------------------- */

/* Minimum distance in game pixels between the park position and each of the
 * four framebuffer edges, to avoid triggering the game's edge scrolling. */
#define RA2_TOUCH_PARK_EDGE_MARGIN 16

/* Pass for a coordinate that is not known. Enabling without coordinates
 * leaves parking disabled. */
#define RA2_TOUCH_PARK_UNSET INT32_MIN

/* Optional, off by default, with no default position. Enable parking at the
 * host-supplied game coordinates (game_x, game_y), which should be a neutral
 * area such as a non-button part of the sidebar. The HAL does not enable
 * parking by itself; see ra2_input_touch_park_default_for() for the suggested
 * iPad target. Coordinates are clamped to the framebuffer, at least
 * RA2_TOUCH_PARK_EDGE_MARGIN pixels from every edge. If enabled is false or
 * either coordinate is RA2_TOUCH_PARK_UNSET, parking is disabled.
 *
 * When enabled, after a touch gesture ends (all fingers lifted, touch mode)
 * the HAL queues a WM_MOUSEMOVE to the park position, so hover
 * highlights/tooltips from the last touch do not stick. Until the game
 * consumes that message, ra2_input_get_cursor_pos() still reports the last
 * touch position; afterwards it reports the park position. When the next
 * touch begins, a WM_MOUSEMOVE to the new touch point is queued first. A
 * pending park is cancelled when the device switches to mouse, when
 * SetCursorPos runs, or when parking is disabled. If the mouse takes over
 * after parking, the cursor silently returns to the last touch position so
 * locked relative movement continues from there.
 *
 * Thread-safe; may be called before init. The setting survives
 * ra2_input_init(). */
void ra2_input_set_touch_park(bool enabled, int32_t game_x, int32_t game_y);
/* Returns whether parking is enabled and writes the clamped game coordinates
 * to x and y (either may be NULL). Writes RA2_TOUCH_PARK_UNSET when disabled.
 * Before video initialization the coordinates are returned as given. */
bool ra2_input_get_touch_park(int32_t *x, int32_t *y);

/* Suggested park position: the flag area at the top of the sidebar.
 * Source: ra2-aot's Wine baseline at 1024x768, where (935, 121) showed no
 * tooltip and no edge scrolling after 3 seconds. The sidebar is attached to the
 * right edge, so other resolutions are derived as (game_w - 89, 121); those
 * other resolutions are unverified. Pure function; does not enable parking.
 * Returns true only when game_w >= 800 and game_h >= 600. Otherwise returns
 * false (do not enable parking) and writes RA2_TOUCH_PARK_UNSET. x and y may
 * be NULL. */
bool ra2_input_touch_park_default_for(uint32_t game_w, uint32_t game_h, int32_t *x, int32_t *y);

#ifdef __cplusplus
}
#endif

#endif /* RA2_HAL_INPUT_H */
