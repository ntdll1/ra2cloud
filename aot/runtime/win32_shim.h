#ifndef RA2_WIN32_SHIM_H
#define RA2_WIN32_SHIM_H

#include "cpu_state.h"
#include <setjmp.h>
#include <stdbool.h>

extern jmp_buf ra2_halt_jmp;
extern int ra2_halt_jmp_valid;
extern int ra2_trace_iat;

void ra2_halt(CPU *c, uint32_t code, const char *reason);
void ra2_halt_fatal_error(CPU *c, uint32_t code, const char *reason);
extern int ra2_halt_is_fatal;

/* Dispatch init & hooks */
void ra2_dispatch_init(void);
void ra2_iat_populate_memory(CPU *c);

/* Win32 shim init & dispatch */
void win32_init(CPU *c, const char *cmdline, const char *exe_path);
void win32_call_iat_slot(CPU *c, uint32_t iat_slot_va);
void win32_call_iat_index(CPU *c, uint32_t idx);
void win32_call_proc_stub(CPU *c, uint32_t stub_va);
void win32_print_stats(void);

/* Optional host UI poll hook (e.g. SDL2 event + present pump) */
typedef bool (*ra2_ui_poll_fn)(void);
void win32_set_ui_poll_callback(ra2_ui_poll_fn fn);

/* Synthetic WM_NCHITTEST / WM_SETCURSOR (see win32_dialog.c / DispatchMessageA). */
bool win32_pointer_device_is_mouse(void);
bool win32_cursor_synth_enabled(void);
bool win32_cursor_synth_enter(void);
void win32_cursor_synth_leave(void);
uint32_t win32_call_main_wndproc_msg(CPU *c, uint32_t hwnd, uint32_t msg, uint32_t wp, uint32_t lp);

#endif /* RA2_WIN32_SHIM_H */
