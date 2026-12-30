#define _GNU_SOURCE
#include "cpu_state.h"
#include "mem.h"
#include "win32_shim.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;
static void unused_fn(CPU *c) { c->eip = pop32(c); }
const ra2_fn_entry_t ra2_fn_table[] = { { 0x00500010u, unused_fn } };
const size_t ra2_fn_table_count = 1u;

static CPU cpu;
#define STACK_VA 0x00080000u

/* Call an import through its IAT slot, i.e. the real dispatch path
 * (USER32 goes through win32_dialog first, then falls back to the shim). */
static uint32_t iat(uint32_t slot, int n, const uint32_t *args) {
    uint32_t sp = cpu.esp;
    for (int i = n - 1; i >= 0; --i) push32(&cpu, args[i]);
    push32(&cpu, 0x12345678u);
    win32_call_iat_slot(&cpu, slot);
    assert(!cpu.halted);
    assert(cpu.eip == 0x12345678u && cpu.esp == sp);
    return cpu.eax;
}
#define IAT(slot, ...) iat((slot), \
    (int)(sizeof((uint32_t[]){__VA_ARGS__}) / sizeof(uint32_t)), \
    (uint32_t[]){__VA_ARGS__})
#define IAT0(slot) iat((slot), 0, NULL)

static void setup(void) {
    uint8_t *arena = mmap(NULL, (size_t)1ULL << 32, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    assert(arena != MAP_FAILED);
    cpu.mem = arena;
    cpu.esp = STACK_VA;
    ra2_dispatch_init();
    win32_init(&cpu, "", "gamemd.exe");
}

/* KERNEL32 named mutexes: CreateMutexA / OpenMutexA by name. */
#define IAT_OPENMUTEXA   0x007e114cu
#define IAT_CREATEMUTEXA 0x007e1248u
#define IAT_CLOSEHANDLE  0x007e11e0u
#define IAT_GETLASTERROR 0x007e1200u
#define IAT_WAITFORSINGLE 0x007e11dcu
#define NAME_A 0x00030000u
#define NAME_B 0x00030100u
#define SYNCHRONIZE_MUTEX 0x001f0001u

static uint32_t last_error(void) { return IAT0(IAT_GETLASTERROR); }
static uint32_t create_mutex(uint32_t owner, uint32_t name) { return IAT(IAT_CREATEMUTEXA, 0u, owner, name); }
static uint32_t open_mutex(uint32_t name) { return IAT(IAT_OPENMUTEXA, SYNCHRONIZE_MUTEX, 0u, name); }

int main(void) {
    setup();
    strcpy((char *)cpu.mem + NAME_A, "Ra2MutexA");
    strcpy((char *)cpu.mem + NAME_B, "Ra2MutexB");

    /* Open before create: not found. */
    assert(open_mutex(NAME_A) == 0u);
    assert(last_error() == 2u);

    /* First create: new object, error cleared. */
    IAT(0x007e12b4u, 99u); /* SetLastError(99) */
    uint32_t h1 = create_mutex(0u, NAME_A);
    assert(h1);
    assert(last_error() == 0u);

    /* Second create, same name: handle to existing, ERROR_ALREADY_EXISTS. */
    uint32_t h2 = create_mutex(0u, NAME_A);
    assert(h2 && h2 != h1);
    assert(last_error() == 183u);

    /* Open finds it. */
    uint32_t h3 = open_mutex(NAME_A);
    assert(h3 && h3 != h1 && h3 != h2);
    assert(last_error() == 0u);

    /* Different name is independent. */
    assert(open_mutex(NAME_B) == 0u);
    assert(last_error() == 2u);
    uint32_t hb = create_mutex(0u, NAME_B);
    assert(hb && last_error() == 0u);

    /* Aliases refer to the same mutex: owning it through h1 makes a wait on
     * h3 succeed recursively for the same thread... ownership is per object. */
    assert(IAT(IAT_WAITFORSINGLE, h3, 0u) == 0u);

    /* Closing handles: the name survives until the last handle is closed.
     * Live handles for A: h1 (original), h2, h3. */
    assert(IAT(IAT_CLOSEHANDLE, h1) == 1u); /* original handle closed, aliases live */
    uint32_t live[3];
    live[0] = open_mutex(NAME_A);
    assert(live[0]);
    assert(IAT(IAT_CLOSEHANDLE, h2) == 1u);
    assert(IAT(IAT_CLOSEHANDLE, h3) == 1u);
    live[1] = open_mutex(NAME_A);           /* two aliases live */
    assert(live[1]);
    IAT(IAT_CLOSEHANDLE, live[0]);
    live[2] = open_mutex(NAME_A);           /* still alive through live[1] */
    assert(live[2]);
    IAT(IAT_CLOSEHANDLE, live[1]);
    IAT(IAT_CLOSEHANDLE, live[2]);
    assert(open_mutex(NAME_A) == 0u && last_error() == 2u); /* all closed: name gone */
    assert(create_mutex(0u, NAME_A) != 0u && last_error() == 0u);

    /* Unnamed mutexes never collide. */
    uint32_t u1 = create_mutex(0u, 0u);
    uint32_t u2 = create_mutex(0u, 0u);
    assert(u1 && u2 && u1 != u2 && last_error() == 0u);

    /* gamemd fn_006bb9a0 sequence at 0x6bbeef: OpenMutexA; if NULL,
     * CreateMutexA and check GetLastError()==183. Fresh run: open fails,
     * create succeeds without ALREADY_EXISTS, handle nonzero -> loop ends. */
    win32_init(&cpu, "", "gamemd.exe");
    uint32_t ho = open_mutex(NAME_A);
    assert(ho == 0u && last_error() == 2u);
    uint32_t hc = create_mutex(0u, NAME_A);
    assert(hc != 0u && last_error() != 183u);
    /* Same run again (mutex still alive): open succeeds -> waits, no retry. */
    assert(open_mutex(NAME_A) != 0u);

    /* Reset between runs drops named mutexes. */
    win32_init(&cpu, "", "gamemd.exe");
    assert(open_mutex(NAME_A) == 0u && last_error() == 2u);
    assert(create_mutex(0u, NAME_A) != 0u && last_error() == 0u);

    puts("NAMED MUTEX TEST PASSED");
    return 0;
}
