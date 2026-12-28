#ifndef RA2_WIN32_SHIM_H
#define RA2_WIN32_SHIM_H

#include "cpu_state.h"
#include <setjmp.h>

extern jmp_buf ra2_halt_jmp;
extern int ra2_halt_jmp_valid;
extern int ra2_trace_iat;

void ra2_halt(CPU *c, uint32_t code, const char *reason);

/* Dispatch init & hooks */
void ra2_dispatch_init(void);
void ra2_iat_populate_memory(CPU *c);

/* Win32 shim init & dispatch */
void win32_init(CPU *c, const char *cmdline, const char *exe_path);
void win32_call_iat_slot(CPU *c, uint32_t iat_slot_va);
void win32_call_iat_index(CPU *c, uint32_t idx);
void win32_call_proc_stub(CPU *c, uint32_t stub_va);
void win32_print_stats(void);

#endif /* RA2_WIN32_SHIM_H */
