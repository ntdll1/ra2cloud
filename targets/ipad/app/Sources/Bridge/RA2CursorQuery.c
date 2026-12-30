/*
 * Adapter between the runtime cursor state (aot-menu-cursor:
 * ra2_cursor_get_state in runtime/ra2_aot.h) and the HAL host-cursor overlay
 * query (ra2_input_get_host_cursor_overlay).
 *
 * ra2_cursor_get_state is declared here as a weak import, so this file builds
 * and links both before and after wip/aot-menu-cursor is merged. While the
 * runtime does not export it, the provider reports "unavailable" and the host
 * cursor stays hidden. This file deliberately does not include ra2_aot.h, so
 * the runtime's own declaration cannot clash with the weak one.
 *
 * Layout must match ra2_cursor_state_t from wip/aot-menu-cursor.
 */
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "ra2_hal_input.h"

/* Mach-O (iPad): weak_import leaves a missing symbol NULL. ELF: weak. */
#if defined(__APPLE__)
#define RA2_WEAK_IMPORT __attribute__((weak_import))
#else
#define RA2_WEAK_IMPORT __attribute__((weak))
#endif

typedef struct {
    uint32_t struct_size;
    uint32_t handle;
    int32_t  show_count;
    uint32_t idc;
    int32_t  x;
    int32_t  y;
    uint32_t win32_visible;
    uint32_t visible;
} ra2_shell_cursor_state_t;

extern void ra2_cursor_get_state(ra2_shell_cursor_state_t *out) RA2_WEAK_IMPORT;
extern void ra2_aot_set_pointer_device_hook(int (*fn)(void)) RA2_WEAK_IMPORT;

static bool shell_cursor_provider(ra2_cursor_display_state_t *out) {
    if (ra2_cursor_get_state == 0) {
        return false;
    }
    ra2_shell_cursor_state_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = (uint32_t)sizeof(s);
    ra2_cursor_get_state(&s);
    out->idc = s.idc;
    out->game_x = s.x;
    out->game_y = s.y;
    out->show_count = s.show_count;
    /* Use win32_visible, not visible: the runtime's visible also folds in its
     * device hook, while the HAL checks ra2_input_get_last_device() itself. */
    out->win32_visible = s.win32_visible != 0u;
    return true;
}

static int shell_pointer_is_mouse(void) {
    return ra2_input_get_last_device() == RA2_INPUT_DEVICE_MOUSE ? 1 : 0;
}

/* Call once before the engine starts. Safe when the runtime lacks either symbol. */
void ra2_shell_install_cursor_provider(void) {
    ra2_input_set_cursor_state_provider(shell_cursor_provider);
    if (ra2_aot_set_pointer_device_hook != 0) {
        ra2_aot_set_pointer_device_hook(shell_pointer_is_mouse);
    }
}

/* Diagnostics: 1 when the linked runtime exports ra2_cursor_get_state. */
int ra2_shell_cursor_state_available(void) {
    return ra2_cursor_get_state != 0 ? 1 : 0;
}
