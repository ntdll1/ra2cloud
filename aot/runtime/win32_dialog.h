#ifndef RA2_WIN32_DIALOG_H
#define RA2_WIN32_DIALOG_H

#include "cpu_state.h"
#include <stdbool.h>
#include <stdint.h>

/* Reset all dialog/window/capture/focus/timer/class state between ra2_aot_run() sessions. */
void win32_dialog_reset(void);

/* PE .rsrc resource APIs (FindResourceA [RT_DIALOG], LoadResource, LockResource).
 * Returns true if sym was handled (and stdcall return already performed). */
bool win32_dialog_handle_kernel32(CPU *c, const char *sym);

/* Modeless dialog & child-window USER32 APIs.
 * main_wndproc_va is the guest WndProc registered via RegisterClassA for the
 * main game window (0x00060001). Returns true if sym was handled. */
bool win32_dialog_handle_user32(CPU *c, const char *sym, uint32_t main_wndproc_va);

/* Returns true if hwnd is a dialog or child window managed by win32_dialog. */
bool win32_dialog_is_managed_hwnd(uint32_t hwnd);

/* True for an HWND that win32_dialog handed out and has since destroyed. */
bool win32_dialog_is_dead_hwnd(uint32_t hwnd);

/* Track guest WM_COMMAND notifications sent during a button click. */
void win32_dialog_note_command(uint32_t target, uint32_t msg, uint32_t wp, uint32_t lp);

/* Dispatch a message to a managed dialog/child HWND. */
uint32_t win32_dialog_dispatch_msg(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp);

/* Poll synthetic WM_TIMER / WM_PAINT messages for managed dialogs when PeekMessageA
 * has no input or posted message. Returns true if a synthetic message was produced. */
bool win32_dialog_poll_synthetic_msg(uint32_t hwnd_filter, uint32_t fmin, uint32_t fmax,
                                     bool remove, uint32_t *out_hwnd, uint32_t *out_msg,
                                     uint32_t *out_wp, uint32_t *out_lp);

/* Advance the synthetic poll epoch so timers that already fired in the current
 * burst become eligible again on the next fairness/idle check. */
void win32_dialog_advance_poll_epoch(void);

/* True if the game (SetCapture) or a default button proc holds mouse capture. */
bool win32_dialog_mouse_captured(void);

/* Windows sends WM_NCHITTEST and then WM_SETCURSOR to the window under the
 * cursor before the mouse message itself. Synthesize both for hwnd before a
 * mouse message (0x0200..0x020E) is delivered to it. sx/sy are screen (game)
 * coordinates. WM_SETCURSOR is skipped while the mouse is captured.
 * No-op when disabled via RA2_SYNTH_SETCURSOR=0 / ra2_cursor_set_synth_messages(0). */
void win32_dialog_synth_cursor_msgs(CPU *c, uint32_t hwnd, uint32_t mouse_msg,
                                    int32_t sx, int32_t sy);

#endif /* RA2_WIN32_DIALOG_H */
