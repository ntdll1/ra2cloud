#ifndef RA2_CTX_H
#define RA2_CTX_H

#include <stddef.h>
#include <stdint.h>

#ifdef RA2_CTX_ASM
/* AAPCS64 callee-saved registers: x19-x29 (11), lr (1), sp (1), d8-d15 (8),
 * plus entry/arg trampoline fields (2) -> 24 * uint64_t (192 bytes, 16-byte aligned).
 * Does not touch platform register x18. */
typedef struct ra2_ctx {
    uint64_t regs[24];
} ra2_ctx_t;
#else
#include <ucontext.h>
typedef struct ra2_ctx {
    ucontext_t uc;
    void (*entry)(void *);
    void *arg;
} ra2_ctx_t;
#endif

/* Initialize a coroutine context on the caller-provided stack [stack, stack + size).
 * Returns 0 on success, non-zero on error. */
int ra2_ctx_init(ra2_ctx_t *ctx, void *stack, size_t size, void (*entry)(void *), void *arg);

/* Save the current execution context into *from and resume *to. */
void ra2_ctx_switch(ra2_ctx_t *from, ra2_ctx_t *to);

#endif /* RA2_CTX_H */
