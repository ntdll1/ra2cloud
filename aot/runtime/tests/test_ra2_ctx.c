/* Shared ra2_ctx switch test for the aarch64 assembly backend and the
 * x86_64 / Linux ucontext backend.
 *
 * Three coroutines plus the main context switch back and forth for several
 * rounds. Before every switch, the current context paints callee-saved
 * registers with values derived from its id and round. After it is resumed,
 * the same values are checked. Coroutine entry arguments and 16-byte stack
 * alignment at entry are also checked.
 */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "ra2_ctx.h"

enum { NCO = 3, ROUNDS = 6, STACK_SIZE = 128 * 1024 };

typedef struct {
    uint64_t regs[24];
} ra2_ctx_asm_layout_check;

extern uint64_t ra2_ctx_test_switch_checked(ra2_ctx_t *from, ra2_ctx_t *to, uint64_t seed);
extern uintptr_t ra2_ctx_test_read_sp(void);

static ra2_ctx_t main_ctx;
static ra2_ctx_t co_ctx[NCO];
static unsigned char stacks[NCO][STACK_SIZE] __attribute__((aligned(16)));

static int failures;
static int entries;
static int checks;
static uint64_t args_seen[NCO];
static int arg_token[NCO] = { 0xA0, 0xA1, 0xA2 };
static int rounds_done[NCO];

static void fail(const char *what, int co, int round, uint64_t mask) {
    fprintf(stderr, "FAIL %s co=%d round=%d mask=0x%llx\n",
            what, co, round, (unsigned long long)mask);
    failures++;
}

static uint64_t seed_for(int co, int round) {
    return 0xC0FFEE0000000000ULL ^ ((uint64_t)(co + 1) << 32) ^ (uint64_t)(round + 1) * 0x10001ULL;
}

static void checked_switch(ra2_ctx_t *from, ra2_ctx_t *to, int co, int round) {
    uint64_t mask = ra2_ctx_test_switch_checked(from, to, seed_for(co, round));
    checks++;
    if (mask != 0) fail("callee-saved registers", co, round, mask);
}

void ra2_ctx_test_coroutine(void *arg);
extern uintptr_t ra2_ctx_test_entry_sp;
extern void ra2_ctx_test_entry(void *arg);

void ra2_ctx_test_coroutine(void *arg) {
    int id = -1;
    int i;
    uintptr_t sp = ra2_ctx_test_entry_sp;

    for (i = 0; i < NCO; i++) {
        if (arg == &arg_token[i]) id = i;
    }
    if (id < 0) {
        fail("entry argument", -1, -1, (uint64_t)(uintptr_t)arg);
        ra2_ctx_switch(&co_ctx[0], &main_ctx);
        return;
    }
    args_seen[id] = (uint64_t)(uintptr_t)arg;
    entries++;

#if defined(__x86_64__)
    /* SysV AMD64 function entry: rsp % 16 == 8, as if entered by a call. */
    if ((sp & 15u) != 8u) fail("stack alignment", id, 0, sp);
#else
    /* AAPCS64: sp is 16-byte aligned. */
    if ((sp & 15u) != 0) fail("stack alignment", id, 0, sp);
#endif
    if (sp < (uintptr_t)stacks[id] || sp > (uintptr_t)(stacks[id] + STACK_SIZE)) {
        fail("stack outside coroutine stack", id, 0, sp);
    }

    /* First suspension, back to main. */
    checked_switch(&co_ctx[id], &main_ctx, id, 0);

    for (int round = 1; round <= ROUNDS; round++) {
        int next = (id + 1) % NCO;
        rounds_done[id]++;
        if (id == NCO - 1) {
            checked_switch(&co_ctx[id], &main_ctx, id, round);
        } else {
            checked_switch(&co_ctx[id], &co_ctx[next], id, round);
        }
    }
    /* Park. completed is recorded before the last switch returns here only
     * if the coroutine is resumed again, so count finished rounds instead. */
    for (;;) ra2_ctx_switch(&co_ctx[id], &main_ctx);
}

int main(void) {
    int i;
    for (i = 0; i < NCO; i++) {
        if (ra2_ctx_init(&co_ctx[i], stacks[i], STACK_SIZE, ra2_ctx_test_entry, &arg_token[i]) != 0) {
            fail("init", i, 0, 0);
            return 1;
        }
    }
    if (ra2_ctx_init(NULL, stacks[0], STACK_SIZE, ra2_ctx_test_entry, NULL) == 0) {
        fail("init accepted NULL", -1, 0, 0);
    }

    for (i = 0; i < NCO; i++) {
        checked_switch(&main_ctx, &co_ctx[i], -1, 0);
        if (entries != i + 1) fail("coroutine did not start", i, 0, (uint64_t)entries);
        if (args_seen[i] != (uint64_t)(uintptr_t)&arg_token[i]) fail("argument mismatch", i, 0, args_seen[i]);
    }

    for (int round = 1; round <= ROUNDS; round++) {
        checked_switch(&main_ctx, &co_ctx[0], -1, round);
    }

    for (i = 0; i < NCO; i++) {
        if (rounds_done[i] != ROUNDS) fail("coroutine did not finish rounds", i, rounds_done[i], 0);
    }

    if (failures == 0) {
        printf("ALL CTX TESTS PASSED coroutines=%d rounds=%d checks=%d\n", NCO, ROUNDS, checks);
        return 0;
    }
    printf("%d CTX CHECKS FAILED\n", failures);
    return 1;
}
