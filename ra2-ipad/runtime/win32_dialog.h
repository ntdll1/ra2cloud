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

#endif /* RA2_WIN32_DIALOG_H */
