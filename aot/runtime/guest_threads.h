#ifndef RA2_GUEST_THREADS_H
#define RA2_GUEST_THREADS_H
#include "cpu_state.h"
#include <stdint.h>

void ra2_threads_init(CPU *main_cpu);
CPU *ra2_threads_main_cpu(void);
int  ra2_threads_active(void);
int  ra2_threads_log_enabled(void);

uint32_t *ra2_thread_last_error(void);
uint32_t *ra2_thread_tls(uint32_t idx);
void ra2_threads_tls_clear_slot(uint32_t idx);
uint32_t ra2_thread_current_tid(void);
uint32_t ra2_thread_current_handle(void);

void ra2_thread_yield(void);
void ra2_thread_yield_throttled(void);
void ra2_thread_sleep(uint32_t ms);

uint32_t ra2_thread_create(CPU *c, uint32_t stack_size, uint32_t entry, uint32_t param,
                           uint32_t flags, uint32_t tid_out);
uint32_t ra2_thread_resume(uint32_t h);
uint32_t ra2_thread_suspend(uint32_t h);
void ra2_thread_exit_current(CPU *c, uint32_t code);
uint32_t ra2_thread_exit_code(uint32_t h, int *found);

int ra2_kobj_close(uint32_t h);
uint32_t ra2_kobj_create_event(int manual_reset, int initial);
uint32_t ra2_kobj_create_mutex(int initial_owner);
/* Named mutexes. open returns 0 if no live mutex has that name. create sets
 * *existed = 1 and returns a new handle to the existing mutex when the name
 * is already taken. NULL/empty name = unnamed. */
uint32_t ra2_kobj_open_mutex(const char *name);
uint32_t ra2_kobj_create_mutex_named(int initial_owner, const char *name, int *existed);
uint32_t ra2_kobj_create_semaphore(int initial, int maximum);
int ra2_kobj_set_event(uint32_t h);
int ra2_kobj_reset_event(uint32_t h);
int ra2_kobj_release_mutex(uint32_t h);
int ra2_kobj_release_semaphore(uint32_t h, int count, int32_t *prev);
uint32_t ra2_kobj_wait(uint32_t count, const uint32_t *handles, int wait_all, uint32_t timeout_ms);

void ra2_cs_init(uint32_t addr);
void ra2_cs_delete(uint32_t addr);
void ra2_cs_enter(uint32_t addr);
int  ra2_cs_try_enter(uint32_t addr);
void ra2_cs_leave(uint32_t addr);

extern uint64_t ra2_thread_switch_count;
void ra2_threads_print_stats(void);
#endif
