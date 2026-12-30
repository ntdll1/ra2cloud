#ifndef RA2_COM_HLE_H
#define RA2_COM_HLE_H

#include "cpu_state.h"

void com_hle_init(CPU *c);
void com_hle_shutdown(void);
void com_hle_call(CPU *c, uint32_t thunk_va);
void com_hle_flush_present(CPU *c);
void com_hle_flush_present_noyield(CPU *c);
void com_hle_print_stats(void);

/* Factory functions returning guest 32-bit COM object pointer (0 on failure) */
uint32_t com_create_blowfish(CPU *c);
uint32_t com_create_directdraw(CPU *c);
uint32_t com_create_directsound(CPU *c);

/* Guest heap allocator shared from win32_shim.c */
uint32_t win32_guest_alloc(CPU *c, uint32_t size, int zero);

#endif /* RA2_COM_HLE_H */
