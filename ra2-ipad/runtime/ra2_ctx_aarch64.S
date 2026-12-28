/*
 * AArch64 AAPCS64 context switch for ra2_ctx.h (RA2_CTX_ASM layout).
 *
 * Saves and restores only callee-saved state:
 *   x19-x29, lr (x30), sp, d8-d15.
 * Does not read or write x18.
 *
 * ra2_ctx_t.regs[24] offsets (bytes):
 *    0  x19
 *    8  x20
 *   16  x21
 *   24  x22
 *   32  x23
 *   40  x24
 *   48  x25
 *   56  x26
 *   64  x27
 *   72  x28
 *   80  x29
 *   88  lr
 *   96  sp
 *  104  d8
 *  112  d9
 *  120  d10
 *  128  d11
 *  136  d12
 *  144  d13
 *  152  d14
 *  160  d15
 *  168  entry
 *  176  arg
 *  184  reserved
 *
 * Darwin/Mach-O prefixes C symbols with an underscore. ELF does not.
 * Build this file instead of ra2_ctx_ucontext.c and compile C users with
 * -DRA2_CTX_ASM.
 */

#if defined(__APPLE__)
#define RA2_SYM(name) _##name
#else
#define RA2_SYM(name) name
#endif

    .text
    .p2align 2

    .globl RA2_SYM(ra2_ctx_switch)
RA2_SYM(ra2_ctx_switch):
    /* x0 = from, x1 = to */
    stp x19, x20, [x0, #0]
    stp x21, x22, [x0, #16]
    stp x23, x24, [x0, #32]
    stp x25, x26, [x0, #48]
    stp x27, x28, [x0, #64]
    stp x29, x30, [x0, #80]
    mov x2, sp
    str x2, [x0, #96]
    stp d8, d9, [x0, #104]
    stp d10, d11, [x0, #120]
    stp d12, d13, [x0, #136]
    stp d14, d15, [x0, #152]

    ldp x19, x20, [x1, #0]
    ldp x21, x22, [x1, #16]
    ldp x23, x24, [x1, #32]
    ldp x25, x26, [x1, #48]
    ldp x27, x28, [x1, #64]
    ldp x29, x30, [x1, #80]
    ldr x2, [x1, #96]
    mov sp, x2
    ldp d8, d9, [x1, #104]
    ldp d10, d11, [x1, #120]
    ldp d12, d13, [x1, #136]
    ldp d14, d15, [x1, #152]
    ret

    .globl RA2_SYM(ra2_ctx_init)
RA2_SYM(ra2_ctx_init):
    /* x0 = ctx, x1 = stack, x2 = size, x3 = entry, x4 = arg */
    cbz x0, .Linit_fail
    cbz x1, .Linit_fail
    cbz x2, .Linit_fail
    cbz x3, .Linit_fail

    add x5, x1, x2
    and x5, x5, #~15
    cmp x5, x1
    b.ls .Linit_fail

    /* Clear the saved register slots. */
    stp xzr, xzr, [x0, #0]
    stp xzr, xzr, [x0, #16]
    stp xzr, xzr, [x0, #32]
    stp xzr, xzr, [x0, #48]
    stp xzr, xzr, [x0, #64]
    stp xzr, xzr, [x0, #80]
    stp xzr, xzr, [x0, #104]
    stp xzr, xzr, [x0, #120]
    stp xzr, xzr, [x0, #136]
    stp xzr, xzr, [x0, #152]
    str xzr, [x0, #184]

    /* First resume enters the trampoline with entry in x19 and arg in x20. */
    str x3, [x0, #0]
    str x4, [x0, #8]
    adr x6, .Ltrampoline
    str x6, [x0, #88]
    str x5, [x0, #96]
    str x3, [x0, #168]
    str x4, [x0, #176]

    mov w0, #0
    ret

.Linit_fail:
    mov w0, #-1
    ret

    .p2align 2
.Ltrampoline:
    mov x29, xzr
    mov x0, x20
    blr x19
    /* entry returned: nothing safe to resume. */
.Lhang:
    b .Lhang

#if !defined(__APPLE__)
    .section .note.GNU-stack,"",%progbits
#endif
