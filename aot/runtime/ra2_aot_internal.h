#ifndef RA2_AOT_INTERNAL_H
#define RA2_AOT_INTERNAL_H
#include <stdint.h>
#include "cpu_state.h"

/* Stop request shared by ra2_aot_run, the scheduler and the HLE yield points. */
int  ra2_aot_stop_requested(void);
int32_t ra2_aot_stop_code(void);

/* Check the stop flag at a cooperative yield point; if set, end the run with
 * the requested exit code (normal guest exit, not fatal). */
void ra2_aot_check_stop(void);

/* Async-signal-safe variant of ra2_aot_request_stop(): only sets the atomics
 * and does not take the HAL input lock. */
void ra2_aot_request_stop_async(int32_t exit_code);

/* End the run from the scheduler (main thread finished / deadlock). */
void ra2_aot_scheduler_exit(uint32_t code, int fatal, const char *reason);

/* Non-zero while a guest coroutine or the scheduler stack is executing. */
int  ra2_threads_off_host_stack(void);
/* Switch from a coroutine/scheduler stack back to the host (run) stack.
 * Only valid when ra2_threads_off_host_stack(). */
void ra2_threads_switch_to_host(void);
/* Release coroutine stacks (called by ra2_aot_run before returning). */
void ra2_threads_shutdown(void);

/* Close guest file/find handles left open at the end of a run. */
void win32_close_all_handles(void);

void ra2_halt_set_cpu(CPU *c);
/* Main guest CPU during ra2_aot_run(), NULL otherwise (diagnostics only). */
extern CPU *ra2_aot_debug_cpu;
int  ra2_dispatch_has(uint32_t va);

/* Initialize per-thread static TLS pointer array at TEB+0x2C (teb_va+0x1000)
 * from mapped PE IMAGE_DIRECTORY_ENTRY_TLS templates (e.g. HTEsport.dll). */
void ra2_tls_init_thread_static(CPU *c, uint32_t teb_va);

#endif
