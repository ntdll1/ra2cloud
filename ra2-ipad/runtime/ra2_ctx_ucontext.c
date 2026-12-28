#define _GNU_SOURCE
#include "ra2_ctx.h"

#ifndef RA2_CTX_ASM
#include <stdint.h>
#include <string.h>

static void ra2_ctx_ucontext_trampoline(uint32_t lo, uint32_t hi) {
    uintptr_t addr = ((uintptr_t)hi << 32) | (uintptr_t)lo;
    ra2_ctx_t *ctx = (ra2_ctx_t *)addr;
    ctx->entry(ctx->arg);
}

int ra2_ctx_init(ra2_ctx_t *ctx, void *stack, size_t size, void (*entry)(void *), void *arg) {
    if (!ctx || !stack || size == 0 || !entry) return -1;
    memset(ctx, 0, sizeof(*ctx));
    if (getcontext(&ctx->uc) != 0) return -1;
    ctx->uc.uc_stack.ss_sp = stack;
    ctx->uc.uc_stack.ss_size = size;
    ctx->uc.uc_link = NULL;
    ctx->entry = entry;
    ctx->arg = arg;
    uintptr_t addr = (uintptr_t)ctx;
    uint32_t lo = (uint32_t)(addr & 0xFFFFFFFFu);
    uint32_t hi = (uint32_t)((uint64_t)addr >> 32);
    makecontext(&ctx->uc, (void (*)(void))ra2_ctx_ucontext_trampoline, 2, lo, hi);
    return 0;
}

void ra2_ctx_switch(ra2_ctx_t *from, ra2_ctx_t *to) {
    swapcontext(&from->uc, &to->uc);
}
#endif /* !RA2_CTX_ASM */
