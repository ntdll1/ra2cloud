#define _GNU_SOURCE
#include "guest_threads.h"
#include "ra2_ctx.h"
#include "ra2_log.h"
#include "mem.h"
#include "win32_shim.h"
#include "ra2_aot_internal.h"
#include "ra2_aot.h"
#include "ra2_hal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <setjmp.h>
#include <time.h>
#include <errno.h>

/*
 * Cooperative guest threads.
 *
 * Every guest thread owns a CPU struct (GPRs, flags, x87/SSE state, FS/TEB base)
 * and a host stack reached through swapcontext. Switches happen only inside
 * Win32 HLE calls that block or yield (Sleep, waits, message polling, contended
 * critical sections, thread exit), so guest execution between two HLE calls is
 * never interrupted.
 */

#define MAX_GTHREADS 16
#define HOST_STACK_BYTES (8u * 1024u * 1024u)
#define GUEST_STACK_MIN  (1024u * 1024u)
#define MAX_KOBJS 512
#define RA2_KOBJ_NAME_MAX 260
#define MAX_CS 512
#define MAX_WAIT_HANDLES 64
#define KOBJ_HANDLE_BASE 0x00050000u

#define CREATE_SUSPENDED_FLAG 0x00000004u
#define WAIT_OBJECT_0_  0x00000000u
#define WAIT_ABANDONED_0_ 0x00000080u
#define WAIT_TIMEOUT_   0x00000102u
#define WAIT_FAILED_    0xFFFFFFFFu
#define INFINITE_       0xFFFFFFFFu

enum { TH_FREE = 0, TH_RUNNABLE, TH_SLEEPING, TH_WAITING, TH_SUSPENDED, TH_DONE };
enum { KO_EVENT = 1, KO_MUTEX, KO_SEM, KO_THREAD };

typedef struct {
    int      state;
    int      is_main;
    int      suspend_count;
    CPU      cpu;
    ra2_ctx_t ctx;
    void    *host_stack;
    jmp_buf  exit_jmp;
    uint32_t tid;
    uint32_t handle;
    uint32_t entry;
    uint32_t stack_base;
    uint32_t teb;
    uint32_t exit_code;
    uint64_t wake_ns;       /* sleep / wait timeout deadline, 0 = none */
    int      has_timeout;
    uint32_t wait_handles[MAX_WAIT_HANDLES];
    uint32_t wait_count;
    int      wait_all;
    uint32_t wait_result;
    uint32_t cs_wait;       /* guest CRITICAL_SECTION address, 0 if none */
    uint32_t last_error;
    uint32_t tls[128];
    uint64_t switches;
} gthread_t;

typedef struct {
    int      used;
    int      type;
    int      manual_reset;
    int      signaled;
    int      owner;         /* mutex owner thread index, -1 = free */
    int      recursion;
    int      sem_count;
    int      thread_index;
    /* Named mutexes. A named mutex may be referenced by several handles
     * (CreateMutex/OpenMutex each return their own handle). The first slot
     * is the object; later handles are alias slots whose alias_of is the
     * object slot + 1 (0 = this slot is the object). The object stays alive
     * while refs > 0, even after its own handle was closed. */
    int      alias_of;
    int      refs;
    int      handle_closed;
    char     name[RA2_KOBJ_NAME_MAX];
} kobj_t;

typedef struct {
    int      used;
    uint32_t addr;
    int      owner;         /* thread index, -1 = free */
    int      recursion;
} cs_t;

static gthread_t g_th[MAX_GTHREADS];
static kobj_t    g_ko[MAX_KOBJS];
static cs_t      g_cs[MAX_CS];
static int       g_cur = 0;
static int       g_nth = 0;
static int       g_sched_ready = 0;
static ra2_ctx_t g_sched_ctx;
static void     *g_sched_stack = NULL;
static uint32_t  g_next_tid = 0x1008u;
static uint32_t  g_stack_alloc = 0x70000000u;
static int       g_rr = 0;
uint64_t ra2_thread_switch_count = 0;
static int g_in_scheduler = 0;     /* executing on the scheduler stack */
static int g_host_jump_pending = 0; /* halt requested from a non-host stack */

int ra2_threads_log_enabled(void) {
    return (ra2_log_mask & RA2_LOG_THREAD) != 0;
}

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void host_sleep_ns(uint64_t ns) {
    struct timespec ts;
    ts.tv_sec = (time_t)(ns / 1000000000ull);
    ts.tv_nsec = (long)(ns % 1000000000ull);
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}

void ra2_tls_init_thread_static(CPU *c, uint32_t teb_va) {
    if (!c || !c->mem) return;
    uint32_t tls_arr_va = teb_va + 0x1000u;
    uint32_t tls_blk_base = teb_va + 0x1100u;
    uint32_t next_blk_va = tls_blk_base;
    uint32_t blk_limit_va = teb_va + 0x1F00u;

    memset(c->mem + tls_arr_va, 0, 0x100u);
    memset(c->mem + tls_blk_base, 0, blk_limit_va - tls_blk_base);
    mem_w32(c, teb_va + 0x2Cu, tls_arr_va);
    /* Ensure slot 0 is never NULL even before/without PE TLS metadata. */
    mem_w32(c, tls_arr_va + 0u, tls_blk_base);

    static const uint32_t mod_bases[2] = { 0x00400000u, 0x10000000u };
    for (size_t m = 0; m < 2u; m++) {
        uint32_t base = mod_bases[m];
        if (mem_r16(c, base) != 0x5A4Du) continue;
        uint32_t pe_off = mem_r32(c, base + 0x3Cu);
        if (pe_off < 0x40u || pe_off >= 0x1000u) continue;
        if (mem_r32(c, base + pe_off) != 0x00004550u) continue;
        if (mem_r16(c, base + pe_off + 24u) != 0x010Bu) continue;
        uint32_t num_dirs = mem_r32(c, base + pe_off + 24u + 92u);
        if (num_dirs <= 9u) continue;
        uint32_t tls_rva = mem_r32(c, base + pe_off + 24u + 96u + 9u * 8u);
        uint32_t tls_dir_sz = mem_r32(c, base + pe_off + 24u + 96u + 9u * 8u + 4u);
        if (tls_rva == 0u || tls_rva >= 0x01000000u || tls_dir_sz < 24u) continue;

        uint32_t start_va = mem_r32(c, base + tls_rva + 0u);
        uint32_t end_va   = mem_r32(c, base + tls_rva + 4u);
        uint32_t idx_va   = mem_r32(c, base + tls_rva + 8u);
        uint32_t zfill    = mem_r32(c, base + tls_rva + 16u);
        if (end_va < start_va || start_va < base || end_va - base > 0x02000000u) continue;

        uint32_t tls_idx = 0u;
        if (idx_va >= base && idx_va - base <= 0x02000000u) {
            tls_idx = mem_r32(c, idx_va);
        }
        if (tls_idx >= 64u) continue;

        uint32_t raw_len = end_va - start_va;
        uint32_t max_avail = (next_blk_va < blk_limit_va) ? (blk_limit_va - next_blk_va) : 0u;
        if (max_avail < 16u) break;
        if (raw_len > max_avail) raw_len = max_avail;
        uint32_t total_len = raw_len;
        if (zfill > 0u && total_len < max_avail) {
            uint32_t add_z = (zfill <= max_avail - total_len) ? zfill : (max_avail - total_len);
            total_len += add_z;
        }
        uint32_t blk_va = next_blk_va;
        if (raw_len > 0u) {
            memcpy(c->mem + blk_va, c->mem + start_va, raw_len);
        }
        if (total_len > raw_len) {
            memset(c->mem + blk_va + raw_len, 0, total_len - raw_len);
        }
        mem_w32(c, tls_arr_va + tls_idx * 4u, blk_va);
        uint32_t step = (total_len + 15u) & ~15u;
        if (step == 0u) step = 16u;
        next_blk_va += step;
    }
}

/* ---------------- kernel objects ---------------- */

static kobj_t *kobj_slot(uint32_t h) {
    if (h < KOBJ_HANDLE_BASE || h >= KOBJ_HANDLE_BASE + MAX_KOBJS) return NULL;
    kobj_t *k = &g_ko[h - KOBJ_HANDLE_BASE];
    return k->used ? k : NULL;
}

static kobj_t *kobj_from_handle(uint32_t h) {
    kobj_t *k = kobj_slot(h);
    if (!k) return NULL;
    if (k->alias_of) {
        kobj_t *o = &g_ko[k->alias_of - 1];
        return o->used ? o : NULL;
    }
    return k->handle_closed ? NULL : k;
}

static uint32_t kobj_alloc(int type) {
    for (uint32_t i = 0; i < MAX_KOBJS; i++) {
        if (!g_ko[i].used) {
            memset(&g_ko[i], 0, sizeof(g_ko[i]));
            g_ko[i].used = 1;
            g_ko[i].type = type;
            g_ko[i].owner = -1;
            g_ko[i].refs = 1;
            return KOBJ_HANDLE_BASE + i;
        }
    }
    return 0;
}

/* Returns 1 if the wait is satisfied (and consumes/acquires), 0 otherwise. */
static int kobj_try_acquire(kobj_t *k, int self, uint32_t *result) {
    switch (k->type) {
    case KO_EVENT:
        if (k->signaled) {
            if (!k->manual_reset) k->signaled = 0;
            *result = WAIT_OBJECT_0_;
            return 1;
        }
        return 0;
    case KO_MUTEX:
        if (k->owner < 0 || k->owner == self) {
            k->owner = self;
            k->recursion++;
            *result = WAIT_OBJECT_0_;
            return 1;
        }
        return 0;
    case KO_SEM:
        if (k->sem_count > 0) {
            k->sem_count--;
            *result = WAIT_OBJECT_0_;
            return 1;
        }
        return 0;
    case KO_THREAD:
        if (k->thread_index >= 0 && g_th[k->thread_index].state == TH_DONE) {
            *result = WAIT_OBJECT_0_;
            return 1;
        }
        return 0;
    }
    return 0;
}

/* ---------------- scheduler ---------------- */

static cs_t *cs_find(uint32_t addr, int create) {
    cs_t *free_slot = NULL;
    for (int i = 0; i < MAX_CS; i++) {
        if (g_cs[i].used && g_cs[i].addr == addr) return &g_cs[i];
        if (!g_cs[i].used && !free_slot) free_slot = &g_cs[i];
    }
    if (create && free_slot) {
        free_slot->used = 1;
        free_slot->addr = addr;
        free_slot->owner = -1;
        free_slot->recursion = 0;
        return free_slot;
    }
    return NULL;
}

/* Try to satisfy a waiting thread. Returns 1 if it became runnable. */
static int wait_try_satisfy(int idx) {
    gthread_t *t = &g_th[idx];
    if (t->cs_wait) {
        cs_t *cs = cs_find(t->cs_wait, 1);
        if (!cs) {
            t->cs_wait = 0;
            t->state = TH_RUNNABLE;
            return 1;
        }
        if (cs->owner < 0 || cs->owner == idx) {
            cs->owner = idx;
            cs->recursion++;
            t->cs_wait = 0;
            t->state = TH_RUNNABLE;
            return 1;
        }
        return 0;
    }
    if (t->wait_count == 0) { /* pure sleep handled elsewhere */
        return 0;
    }
    uint32_t res = 0;
    if (t->wait_all) {
        for (uint32_t i = 0; i < t->wait_count; i++) {
            kobj_t *k = kobj_from_handle(t->wait_handles[i]);
            if (!k) { t->wait_result = WAIT_FAILED_; t->state = TH_RUNNABLE; return 1; }
            /* peek without consuming: only events/mutex/sem/thread; check state */
            uint32_t dummy;
            int ok;
            switch (k->type) {
            case KO_EVENT: ok = k->signaled; break;
            case KO_MUTEX: ok = (k->owner < 0 || k->owner == idx); break;
            case KO_SEM: ok = k->sem_count > 0; break;
            case KO_THREAD: ok = g_th[k->thread_index].state == TH_DONE; break;
            default: ok = 1; break;
            }
            (void)dummy;
            if (!ok) return 0;
        }
        for (uint32_t i = 0; i < t->wait_count; i++) {
            kobj_try_acquire(kobj_from_handle(t->wait_handles[i]), idx, &res);
        }
        t->wait_result = WAIT_OBJECT_0_;
        t->state = TH_RUNNABLE;
        return 1;
    }
    for (uint32_t i = 0; i < t->wait_count; i++) {
        kobj_t *k = kobj_from_handle(t->wait_handles[i]);
        if (!k) { t->wait_result = WAIT_FAILED_; t->state = TH_RUNNABLE; return 1; }
        if (kobj_try_acquire(k, idx, &res)) {
            t->wait_result = res + i;
            t->state = TH_RUNNABLE;
            return 1;
        }
    }
    return 0;
}

static void wake_waiters(void) {
    for (int i = 0; i < MAX_GTHREADS; i++) {
        if (g_th[i].state == TH_WAITING) {
            (void)wait_try_satisfy(i);
        }
    }
}

static void wake_due(uint64_t now) {
    for (int i = 0; i < MAX_GTHREADS; i++) {
        gthread_t *t = &g_th[i];
        if (t->state == TH_SLEEPING && now >= t->wake_ns) {
            t->state = TH_RUNNABLE;
        } else if (t->state == TH_WAITING) {
            if (wait_try_satisfy(i)) continue;
            if (t->has_timeout && now >= t->wake_ns) {
                t->wait_result = WAIT_TIMEOUT_;
                t->cs_wait = 0;
                t->state = TH_RUNNABLE;
            }
        }
    }
}

static int pick_next(void) {
    for (int n = 1; n <= MAX_GTHREADS; n++) {
        int i = (g_rr + n) % MAX_GTHREADS;
        if (g_th[i].state == TH_RUNNABLE && g_th[i].suspend_count == 0) return i;
    }
    return -1;
}

static void scheduler_loop(void *arg) {
    (void)arg;
    g_in_scheduler = 1;
    for (;;) {
        if (ra2_aot_stop_requested()) {
            ra2_aot_scheduler_exit((uint32_t)ra2_aot_stop_code(), 0, "stop requested");
        }
        uint64_t now = now_ns();
        wake_due(now);
        int next = pick_next();
        if (next < 0) {
            /* Nothing runnable: sleep until the earliest deadline. */
            uint64_t earliest = 0;
            int any_deadline = 0, any_wait_forever = 0, main_done = 0;
            for (int i = 0; i < MAX_GTHREADS; i++) {
                gthread_t *t = &g_th[i];
                if (t->state == TH_FREE) continue;
                if (t->is_main && t->state == TH_DONE) main_done = 1;
                if ((t->state == TH_SLEEPING) || (t->state == TH_WAITING && t->has_timeout)) {
                    if (!any_deadline || t->wake_ns < earliest) earliest = t->wake_ns;
                    any_deadline = 1;
                } else if (t->state == TH_WAITING) {
                    any_wait_forever = 1;
                }
            }
            if (main_done) {
                fprintf(stderr, "[THREAD] main thread finished\n");
                ra2_aot_scheduler_exit(0u, 0, "main thread finished");
            }
            if (any_deadline) {
                if (earliest > now) {
                    uint64_t d = earliest - now;
                    /* Wake periodically so a stop request from another thread is seen. */
                    if (d > 10000000ull) d = 10000000ull;
                    host_sleep_ns(d);
                }
                continue;
            }
            fprintf(stderr, "[THREAD] deadlock: no runnable guest thread (waiting=%d)\n", any_wait_forever);
            for (int i = 0; i < MAX_GTHREADS; i++) {
                if (g_th[i].state != TH_FREE)
                    fprintf(stderr, "  thread %d tid=0x%x state=%d entry=0x%08x eip=0x%08x waits=%u cs=0x%x\n",
                            i, g_th[i].tid, g_th[i].state, g_th[i].entry, g_th[i].cpu.eip,
                            g_th[i].wait_count, g_th[i].cs_wait);
            }
            ra2_aot_scheduler_exit(3u, 1, "deadlock: no runnable guest thread");
        }
        g_rr = next;
        g_cur = next;
        ra2_thread_switch_count++;
        g_in_scheduler = 0;
        ra2_ctx_switch(&g_sched_ctx, &g_th[next].ctx);
        g_in_scheduler = 1;
    }
}

/* Leave the current thread (its state already updated) and let the scheduler run. */
static void host_resume_check(void) {
    /* Back on the host stack (main guest thread context). If a halt was raised
     * on another stack, finish it here with longjmp back into ra2_aot_run(). */
    if (g_host_jump_pending) {
        g_host_jump_pending = 0;
        if (ra2_halt_jmp_valid) longjmp(ra2_halt_jmp, 1);
    }
}

static uint64_t g_diag_main_resume_ns = 0;
static uint64_t g_last_throttled_ns = 0;

/* RA2_LOG=diag: report long stretches between main-thread scheduling points. */
static void diag_sched_point(void) {
    if (!(ra2_log_mask & RA2_LOG_DIAG) || g_cur != 0) return;
    uint64_t now = now_ns();
    if (g_diag_main_resume_ns && now - g_diag_main_resume_ns >= 200000000ull && ra2_threads_active() > 1)
        fprintf(stderr, "[diag] t=%u frame=%u main thread ran %llu ms between scheduling points\n",
                (unsigned)ra2_hal_time_ms(), (unsigned)ra2_aot_peek_u32(0x00A8ED84u),
                (unsigned long long)((now - g_diag_main_resume_ns) / 1000000ull));
    g_diag_main_resume_ns = now;
}

static void switch_to_scheduler(void) {
    gthread_t *self = &g_th[g_cur];
    diag_sched_point();
    self->switches++;
    ra2_ctx_switch(&self->ctx, &g_sched_ctx);
    if ((ra2_log_mask & RA2_LOG_DIAG) && g_cur == 0) g_diag_main_resume_ns = now_ns();
    if (g_cur == 0) host_resume_check();
    /* Resume point: a stop requested while this thread was suspended is
     * observed here, even if the thread does not pass another yield point. */
    ra2_aot_check_stop();
}

int ra2_threads_off_host_stack(void) {
    if (!g_sched_ready) return 0;
    return g_in_scheduler || g_cur != 0;
}

void ra2_threads_switch_to_host(void) {
    g_host_jump_pending = 1;
    if (g_in_scheduler) {
        g_in_scheduler = 0;
        g_cur = 0;
        ra2_ctx_switch(&g_sched_ctx, &g_th[0].ctx);
    } else {
        gthread_t *self = &g_th[g_cur];
        g_cur = 0;
        ra2_ctx_switch(&self->ctx, &g_th[0].ctx);
    }
    /* not reached */
    for (;;) {}
}

void ra2_threads_shutdown(void) {
    for (int i = 0; i < MAX_GTHREADS; i++) {
        free(g_th[i].host_stack);
        g_th[i].host_stack = NULL;
        g_th[i].state = TH_FREE;
    }
    free(g_sched_stack);
    g_sched_stack = NULL;
    memset(g_th, 0, sizeof(g_th));
    memset(g_ko, 0, sizeof(g_ko));
    memset(g_cs, 0, sizeof(g_cs));
    g_sched_ready = 0;
    g_in_scheduler = 0;
    g_host_jump_pending = 0;
    g_cur = 0;
    g_nth = 0;
    g_rr = 0;
    g_next_tid = 0x1008u;
    g_stack_alloc = 0x70000000u;
}

static int any_other_runnable(void) {
    for (int i = 0; i < MAX_GTHREADS; i++) {
        if (i != g_cur && g_th[i].state == TH_RUNNABLE && g_th[i].suspend_count == 0) return 1;
    }
    return 0;
}

static void thread_trampoline(void *arg) {
    (void)arg;
    gthread_t *t = &g_th[g_cur];
    if (setjmp(t->exit_jmp) == 0) {
        ra2_dispatch_call(&t->cpu, t->entry);
    }
    t->exit_code = t->cpu.eax;
    t->state = TH_DONE;
    if (ra2_threads_log_enabled())
        fprintf(stderr, "[THREAD] exit tid=0x%x entry=0x%08x code=%u\n", t->tid, t->entry, t->exit_code);
    switch_to_scheduler();
}

void ra2_threads_init(CPU *main_cpu) {
    memset(g_th, 0, sizeof(g_th));
    memset(g_ko, 0, sizeof(g_ko));
    memset(g_cs, 0, sizeof(g_cs));
    gthread_t *m = &g_th[0];
    m->state = TH_RUNNABLE;
    m->is_main = 1;
    m->cpu = *main_cpu;
    m->tid = 0x1004u;
    m->handle = 0xFFFFFFFEu;
    g_cur = 0;
    g_nth = 1;
    g_rr = 0;
    g_next_tid = 0x1008u;
    g_stack_alloc = 0x70000000u;
    ra2_thread_switch_count = 0;
    g_diag_main_resume_ns = 0;
    g_last_throttled_ns = 0;
    if (!g_sched_stack) g_sched_stack = malloc(HOST_STACK_BYTES);
    ra2_ctx_init(&g_sched_ctx, g_sched_stack, HOST_STACK_BYTES, scheduler_loop, NULL);
    g_sched_ready = 1;
    g_in_scheduler = 0;
    g_host_jump_pending = 0;
}

CPU *ra2_threads_main_cpu(void) {
    return &g_th[0].cpu;
}

int ra2_threads_active(void) {
    int n = 0;
    for (int i = 0; i < MAX_GTHREADS; i++)
        if (g_th[i].state != TH_FREE && g_th[i].state != TH_DONE) n++;
    return n;
}

uint32_t *ra2_thread_last_error(void) {
    return &g_th[g_cur].last_error;
}

void ra2_threads_tls_clear_slot(uint32_t idx) {
    for (int i = 0; i < MAX_GTHREADS; i++) g_th[i].tls[idx] = 0;
}

uint32_t *ra2_thread_tls(uint32_t idx) {
    return &g_th[g_cur].tls[idx];
}

uint32_t ra2_thread_current_tid(void) { return g_th[g_cur].tid; }
uint32_t ra2_thread_current_handle(void) { return 0xFFFFFFFEu; }

/* ---------------- public scheduling points ---------------- */

void ra2_thread_yield(void) {
    ra2_aot_check_stop();
    if (!g_sched_ready) return;
    diag_sched_point();
    wake_due(now_ns());
    if (!any_other_runnable()) return;
    g_th[g_cur].state = TH_RUNNABLE;
    switch_to_scheduler();
}

/* For busy-wait loops: at most one scheduling pass every 5 ms. */
void ra2_thread_yield_throttled(void) {
    uint64_t now = now_ns();
    if (now - g_last_throttled_ns < 5000000ull) return;
    g_last_throttled_ns = now;
    ra2_thread_yield();
}

void ra2_thread_sleep(uint32_t ms) {
    ra2_aot_check_stop();
    if (!g_sched_ready) return;
    gthread_t *self = &g_th[g_cur];
    if (ms == 0) {
        ra2_thread_yield();
        return;
    }
    self->state = TH_SLEEPING;
    self->wake_ns = now_ns() + (uint64_t)ms * 1000000ull;
    switch_to_scheduler();
}

/* ---------------- API implementations ---------------- */

static uint32_t guest_region_alloc(uint32_t size) {
    uint32_t va = g_stack_alloc;
    g_stack_alloc += (size + 0xFFFu) & ~0xFFFu;
    return va;
}

uint32_t ra2_thread_create(CPU *c, uint32_t stack_size, uint32_t entry, uint32_t param,
                           uint32_t flags, uint32_t tid_out) {
    int slot = -1;
    for (int i = 1; i < MAX_GTHREADS; i++) {
        if (g_th[i].state == TH_FREE || g_th[i].state == TH_DONE) {
            if (g_th[i].state == TH_DONE && g_th[i].host_stack) continue; /* keep stacks; reuse later below */
            slot = i; break;
        }
    }
    if (slot < 0) {
        for (int i = 1; i < MAX_GTHREADS; i++) if (g_th[i].state == TH_DONE) { slot = i; break; }
    }
    if (slot < 0) return 0;
    gthread_t *t = &g_th[slot];
    void *hs = t->host_stack;
    memset(t, 0, sizeof(*t));
    t->host_stack = hs ? hs : malloc(HOST_STACK_BYTES);
    t->cpu = *c; /* same guest memory, inherit FPU control word */
    memset(&t->cpu.st, 0, sizeof(t->cpu.st));
    t->cpu.fpu_sw = 0;
    t->cpu.fpu_tw = 0xFFFF;
    t->cpu.fpu_top = 0;
    t->cpu.halted = 0;
    t->cpu.call_count = 0;
    t->cpu.iat_count = 0;
    t->cpu.cf = t->cpu.pf = t->cpu.af = t->cpu.zf = t->cpu.sf = t->cpu.of = 0;
    t->cpu.df = 0;
    t->entry = entry;
    t->tid = g_next_tid;
    g_next_tid += 4u;

    uint32_t ssize = stack_size < GUEST_STACK_MIN ? GUEST_STACK_MIN : stack_size;
    ssize = (ssize + 0xFFFu) & ~0xFFFu;
    uint32_t sbase = guest_region_alloc(ssize);
    memset(c->mem + sbase, 0, ssize);
    t->stack_base = sbase + ssize; /* high address */
    t->cpu.esp = t->stack_base - 16u;
    /* stdcall thread proc: [esp] = return address (unused), [esp+4] = param */
    t->cpu.esp -= 4u; mem_w32(&t->cpu, t->cpu.esp, param);
    t->cpu.esp -= 4u; mem_w32(&t->cpu, t->cpu.esp, 0xDEADBEEFu);
    t->cpu.eip = entry;

    uint32_t teb = guest_region_alloc(0x2000u);
    memset(c->mem + teb, 0, 0x2000u);
    t->teb = teb;
    t->cpu.fs_base = teb;
    mem_w32(&t->cpu, teb + 0x00u, 0xFFFFFFFFu);
    mem_w32(&t->cpu, teb + 0x04u, t->stack_base);
    mem_w32(&t->cpu, teb + 0x08u, sbase);
    mem_w32(&t->cpu, teb + 0x18u, teb);
    mem_w32(&t->cpu, teb + 0x20u, 0x00001000u);
    mem_w32(&t->cpu, teb + 0x24u, t->tid);
    ra2_tls_init_thread_static(&t->cpu, teb);

    uint32_t h = kobj_alloc(KO_THREAD);
    if (h) g_ko[h - KOBJ_HANDLE_BASE].thread_index = slot;
    t->handle = h;

    ra2_ctx_init(&t->ctx, t->host_stack, HOST_STACK_BYTES, thread_trampoline, NULL);

    if (flags & CREATE_SUSPENDED_FLAG) {
        t->state = TH_SUSPENDED;
        t->suspend_count = 1;
    } else {
        t->state = TH_RUNNABLE;
    }
    if (tid_out) mem_w32(c, tid_out, t->tid);
    g_nth++;
    if (ra2_threads_log_enabled())
        fprintf(stderr, "[THREAD] create tid=0x%x entry=0x%08x param=0x%08x flags=0x%x handle=0x%x stack=0x%08x\n",
                t->tid, entry, param, flags, h, sbase);
    return h;
}

static int thread_index_from_handle(uint32_t h) {
    if (h == 0xFFFFFFFEu) return g_cur;
    kobj_t *k = kobj_from_handle(h);
    if (k && k->type == KO_THREAD) return k->thread_index;
    return -1;
}

uint32_t ra2_thread_resume(uint32_t h) {
    int i = thread_index_from_handle(h);
    if (i < 0) return 0xFFFFFFFFu;
    int prev = g_th[i].suspend_count;
    if (g_th[i].suspend_count > 0) g_th[i].suspend_count--;
    if (g_th[i].suspend_count == 0 && g_th[i].state == TH_SUSPENDED) g_th[i].state = TH_RUNNABLE;
    return (uint32_t)prev;
}

uint32_t ra2_thread_suspend(uint32_t h) {
    int i = thread_index_from_handle(h);
    if (i < 0) return 0xFFFFFFFFu;
    int prev = g_th[i].suspend_count++;
    if (i == g_cur) {
        /* suspending self: park until resumed */
        g_th[i].state = TH_SUSPENDED;
        /* represent suspended as not runnable */
        switch_to_scheduler();
        g_th[i].state = TH_RUNNABLE;
    }
    return (uint32_t)prev;
}

void ra2_thread_exit_current(CPU *c, uint32_t code) {
    gthread_t *self = &g_th[g_cur];
    if (self->is_main) {
        ra2_halt(c, code, "ExitThread(main)");
        return;
    }
    c->eax = code;
    longjmp(self->exit_jmp, 1);
}

uint32_t ra2_thread_exit_code(uint32_t h, int *found) {
    int i = thread_index_from_handle(h);
    if (i < 0) { *found = 0; return 0; }
    *found = 1;
    return g_th[i].state == TH_DONE ? g_th[i].exit_code : 259u /* STILL_ACTIVE */;
}

int ra2_kobj_close(uint32_t h) {
    kobj_t *s = kobj_slot(h);
    if (!s) return 0;
    if (s->alias_of) {
        kobj_t *o = &g_ko[s->alias_of - 1];
        s->used = 0;
        if (o->used && --o->refs <= 0) o->used = 0;
        return 1;
    }
    if (s->handle_closed) return 0;
    if (s->refs > 1) {
        /* Other handles (aliases) still reference this object. */
        s->refs--;
        s->handle_closed = 1;
        return 1;
    }
    s->used = 0;
    return 1;
}

static kobj_t *kobj_find_named_mutex(const char *name) {
    if (!name || !name[0]) return NULL;
    for (uint32_t i = 0; i < MAX_KOBJS; i++) {
        kobj_t *k = &g_ko[i];
        if (k->used && !k->alias_of && k->type == KO_MUTEX && k->refs > 0 &&
            strcmp(k->name, name) == 0)
            return k;
    }
    return NULL;
}

/* New handle referring to an existing object. */
static uint32_t kobj_alias(kobj_t *o) {
    for (uint32_t i = 0; i < MAX_KOBJS; i++) {
        if (!g_ko[i].used) {
            memset(&g_ko[i], 0, sizeof(g_ko[i]));
            g_ko[i].used = 1;
            g_ko[i].type = o->type;
            g_ko[i].owner = -1;
            g_ko[i].alias_of = (int)(o - g_ko) + 1;
            o->refs++;
            return KOBJ_HANDLE_BASE + i;
        }
    }
    return 0;
}

uint32_t ra2_kobj_open_mutex(const char *name) {
    kobj_t *o = kobj_find_named_mutex(name);
    return o ? kobj_alias(o) : 0u;
}

uint32_t ra2_kobj_create_mutex_named(int initial_owner, const char *name, int *existed) {
    if (existed) *existed = 0;
    kobj_t *o = kobj_find_named_mutex(name);
    if (o) {
        if (existed) *existed = 1;
        return kobj_alias(o);
    }
    uint32_t h = ra2_kobj_create_mutex(initial_owner);
    if (h && name && name[0]) {
        kobj_t *k = &g_ko[h - KOBJ_HANDLE_BASE];
        snprintf(k->name, sizeof(k->name), "%s", name);
    }
    return h;
}

uint32_t ra2_kobj_create_event(int manual_reset, int initial) {
    uint32_t h = kobj_alloc(KO_EVENT);
    if (h) {
        g_ko[h - KOBJ_HANDLE_BASE].manual_reset = manual_reset;
        g_ko[h - KOBJ_HANDLE_BASE].signaled = initial;
    }
    return h;
}

uint32_t ra2_kobj_create_mutex(int initial_owner) {
    uint32_t h = kobj_alloc(KO_MUTEX);
    if (h && initial_owner) {
        g_ko[h - KOBJ_HANDLE_BASE].owner = g_cur;
        g_ko[h - KOBJ_HANDLE_BASE].recursion = 1;
    }
    return h;
}

uint32_t ra2_kobj_create_semaphore(int initial, int maximum) {
    uint32_t h = kobj_alloc(KO_SEM);
    if (h) {
        g_ko[h - KOBJ_HANDLE_BASE].sem_count = initial;
        (void)maximum;
    }
    return h;
}

int ra2_kobj_set_event(uint32_t h) {
    kobj_t *k = kobj_from_handle(h);
    if (!k || k->type != KO_EVENT) return 0;
    k->signaled = 1;
    wake_waiters();
    return 1;
}

int ra2_kobj_reset_event(uint32_t h) {
    kobj_t *k = kobj_from_handle(h);
    if (!k || k->type != KO_EVENT) return 0;
    k->signaled = 0;
    return 1;
}

int ra2_kobj_release_mutex(uint32_t h) {
    kobj_t *k = kobj_from_handle(h);
    if (!k || k->type != KO_MUTEX) return 0;
    if (k->owner != g_cur) return 0;
    if (--k->recursion <= 0) { k->owner = -1; k->recursion = 0; wake_waiters(); }
    return 1;
}

int ra2_kobj_release_semaphore(uint32_t h, int count, int32_t *prev) {
    kobj_t *k = kobj_from_handle(h);
    if (!k || k->type != KO_SEM) return 0;
    if (prev) *prev = k->sem_count;
    k->sem_count += count;
    wake_waiters();
    return 1;
}

uint32_t ra2_kobj_wait(uint32_t count, const uint32_t *handles, int wait_all, uint32_t timeout_ms) {
    ra2_aot_check_stop();
    gthread_t *self = &g_th[g_cur];
    if (count == 0 || count > MAX_WAIT_HANDLES) return WAIT_FAILED_;
    /* Unknown handles (legacy fake handles, process handles) keep the old
     * behaviour: report signaled immediately. */
    for (uint32_t i = 0; i < count; i++) {
        if (!kobj_from_handle(handles[i])) return WAIT_OBJECT_0_;
    }
    self->wait_count = count;
    self->wait_all = wait_all;
    for (uint32_t i = 0; i < count; i++) self->wait_handles[i] = handles[i];
    self->cs_wait = 0;
    if (wait_try_satisfy(g_cur)) {
        self->state = TH_RUNNABLE;
        self->wait_count = 0;
        return self->wait_result;
    }
    if (timeout_ms == 0) {
        self->wait_count = 0;
        return WAIT_TIMEOUT_;
    }
    self->state = TH_WAITING;
    self->has_timeout = timeout_ms != INFINITE_;
    self->wake_ns = self->has_timeout ? now_ns() + (uint64_t)timeout_ms * 1000000ull : 0;
    switch_to_scheduler();
    self->wait_count = 0;
    self->has_timeout = 0;
    return self->wait_result;
}

void ra2_cs_init(uint32_t addr) {
    cs_t *cs = cs_find(addr, 1);
    if (cs) { cs->owner = -1; cs->recursion = 0; }
}

void ra2_cs_delete(uint32_t addr) {
    cs_t *cs = cs_find(addr, 0);
    if (cs) cs->used = 0;
}

void ra2_cs_enter(uint32_t addr) {
    cs_t *cs = cs_find(addr, 1);
    if (!cs) return;
    if (cs->owner < 0 || cs->owner == g_cur) {
        cs->owner = g_cur;
        cs->recursion++;
        return;
    }
    gthread_t *self = &g_th[g_cur];
    self->cs_wait = addr;
    self->wait_count = 0;
    self->state = TH_WAITING;
    self->has_timeout = 0;
    switch_to_scheduler();
    self->has_timeout = 0;
}

int ra2_cs_try_enter(uint32_t addr) {
    cs_t *cs = cs_find(addr, 1);
    if (!cs) return 1;
    if (cs->owner < 0 || cs->owner == g_cur) {
        cs->owner = g_cur;
        cs->recursion++;
        return 1;
    }
    return 0;
}

void ra2_cs_leave(uint32_t addr) {
    cs_t *cs = cs_find(addr, 0);
    if (!cs || cs->owner != g_cur) return;
    if (--cs->recursion <= 0) {
        cs->owner = -1;
        cs->recursion = 0;
        wake_waiters();
    }
}

void ra2_threads_print_stats(void) {
    if (!(ra2_log_mask & (RA2_LOG_THREAD | RA2_LOG_STATS))) return;
    fprintf(stderr, "=== Guest Threads (total_switches=%llu) ===\n",
            (unsigned long long)ra2_thread_switch_count);
    for (int i = 0; i < MAX_GTHREADS; i++) {
        if (g_th[i].state == TH_FREE) continue;
        fprintf(stderr, "  thread[%d] tid=0x%x entry=0x%08x state=%d switches=%llu calls=%llu iat=%llu\n",
                i, g_th[i].tid, g_th[i].entry, g_th[i].state,
                (unsigned long long)g_th[i].switches,
                (unsigned long long)g_th[i].cpu.call_count,
                (unsigned long long)g_th[i].cpu.iat_count);
    }
}
