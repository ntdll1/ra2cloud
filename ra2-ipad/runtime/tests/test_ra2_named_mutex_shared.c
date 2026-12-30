#define _GNU_SOURCE
/* Shared ownership across aliases of a named mutex. */
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"
#include "guest_threads.h"

#include <assert.h>
#include <stdio.h>
#include <sys/mman.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;

static uint32_t original, opened, duplicate, other;
static int worker_phase;

static void worker(CPU *c) {
    uint32_t ev = ra2_kobj_create_event(1, 1);
    /* The main thread owns the mutex; every alias must see that ownership. */
    assert(ra2_kobj_wait(1u, &opened, 0, 0u) == 0x102u);
    uint32_t hs[2] = { ev, duplicate };
    assert(ra2_kobj_wait(2u, hs, 1, 0u) == 0x102u);
    assert(ra2_kobj_wait(1u, &duplicate, 0, 0u) == 0x102u);
    assert(ra2_kobj_release_mutex(opened) == 0);
    /* A mutex with a different name is independent. */
    assert(ra2_kobj_wait(1u, &other, 0, 0u) == 0u);
    assert(ra2_kobj_release_mutex(other) == 1);
    worker_phase = 1;
    assert(ra2_kobj_wait(2u, hs, 1, 1000u) == 0u);
    worker_phase = 2;
    assert(ra2_kobj_release_mutex(opened) == 1);
    assert(ra2_kobj_close(ev) == 1);
    worker_phase = 3;
    c->eip = pop32(c);
}

const ra2_fn_entry_t ra2_fn_table[] = { { 0x00500010u, worker } };
const size_t ra2_fn_table_count = 1u;

static CPU cpu;

int main(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    assert(arena != MAP_FAILED);
    cpu.mem = arena;
    cpu.esp = 0x00080000u;
    ra2_dispatch_init();
    win32_init(&cpu, "", "gamemd.exe");

    int existed = -1;
    original = ra2_kobj_create_mutex_named(1, "SharedMutex", &existed);
    assert(original && existed == 0);
    opened = ra2_kobj_open_mutex("SharedMutex");
    assert(opened && opened != original);
    /* Creating an existing mutex must not acquire it again. */
    duplicate = ra2_kobj_create_mutex_named(1, "SharedMutex", &existed);
    assert(duplicate && existed == 1);
    other = ra2_kobj_create_mutex_named(0, "OtherMutex", &existed);
    assert(other && existed == 0);

    assert(ra2_kobj_wait(1u, &opened, 0, 0u) == 0u); /* recursive acquisition */
    assert(ra2_kobj_release_mutex(duplicate) == 1);

    assert(ra2_thread_create(&cpu, 0, 0x00500010u, 0, 0, 0));
    ra2_thread_yield();
    assert(worker_phase == 1);

    /* Keep only aliases alive. Closing the original handle must not free the
     * mutex or let the closed handle be closed a second time. */
    assert(ra2_kobj_close(original) == 1);
    assert(ra2_kobj_close(original) == 0);
    uint32_t reused = ra2_kobj_create_event(1, 1);
    assert(reused && reused != original);
    assert(ra2_kobj_release_mutex(duplicate) == 1);
    ra2_thread_yield();
    assert(worker_phase == 3);

    assert(ra2_kobj_wait(1u, &opened, 0, 0u) == 0u);
    assert(ra2_kobj_release_mutex(opened) == 1);
    assert(ra2_kobj_release_mutex(opened) == 0);

    assert(ra2_kobj_close(opened) == 1);
    assert(ra2_kobj_close(duplicate) == 1);
    assert(ra2_kobj_open_mutex("SharedMutex") == 0u);

    uint32_t fresh = ra2_kobj_create_mutex_named(0, "SharedMutex", &existed);
    assert(fresh && existed == 0);
    assert(ra2_kobj_release_mutex(fresh) == 0); /* new object is unowned */

    puts("NAMED MUTEX SHARED OWNERSHIP TEST PASSED");
    return 0;
}
