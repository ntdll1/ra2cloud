/* Paint and verify AAPCS64 callee-saved registers around ra2_ctx_switch.
 * Checks x19-x28 and d8-d15. Does not touch x18. */

    .text
    .p2align 2
    .bss
    .p2align 3
    .globl ra2_ctx_test_entry_sp
ra2_ctx_test_entry_sp:
    .skip 8

    .text
    .p2align 2
    .globl ra2_ctx_test_entry
ra2_ctx_test_entry:
    mov x9, sp
    adrp x10, ra2_ctx_test_entry_sp
    add x10, x10, :lo12:ra2_ctx_test_entry_sp
    str x9, [x10]
    b ra2_ctx_test_coroutine

    .globl ra2_ctx_test_switch_checked
ra2_ctx_test_switch_checked:
    /* x0 = from, x1 = to, x2 = seed */
    stp x29, x30, [sp, #-176]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    stp d8, d9, [sp, #96]
    stp d10, d11, [sp, #112]
    stp d12, d13, [sp, #128]
    stp d14, d15, [sp, #144]
    str x2, [sp, #160]

    /* Paint x19-x28 from seed. */
    mov x3, #0x9e37
    movk x3, #0x79b9, lsl #16
    movk x3, #0x7f4a, lsl #32
    movk x3, #0x7c15, lsl #48

    add x19, x2, x3
    add x20, x19, x3
    add x21, x20, x3
    add x22, x21, x3
    add x23, x22, x3
    add x24, x23, x3
    add x25, x24, x3
    add x26, x25, x3
    add x27, x26, x3
    add x28, x27, x3

    add x4, x28, x3
    fmov d8, x4
    add x4, x4, x3
    fmov d9, x4
    add x4, x4, x3
    fmov d10, x4
    add x4, x4, x3
    fmov d11, x4
    add x4, x4, x3
    fmov d12, x4
    add x4, x4, x3
    fmov d13, x4
    add x4, x4, x3
    fmov d14, x4
    add x4, x4, x3
    fmov d15, x4

    bl ra2_ctx_switch

    ldr x2, [sp, #160]
    mov x3, #0x9e37
    movk x3, #0x79b9, lsl #16
    movk x3, #0x7f4a, lsl #32
    movk x3, #0x7c15, lsl #48
    mov x0, #0

    add x5, x2, x3
    cmp x19, x5
    b.eq 1f
    orr x0, x0, #1
1:
    add x5, x5, x3
    cmp x20, x5
    b.eq 2f
    orr x0, x0, #2
2:
    add x5, x5, x3
    cmp x21, x5
    b.eq 3f
    orr x0, x0, #4
3:
    add x5, x5, x3
    cmp x22, x5
    b.eq 4f
    orr x0, x0, #8
4:
    add x5, x5, x3
    cmp x23, x5
    b.eq 5f
    orr x0, x0, #16
5:
    add x5, x5, x3
    cmp x24, x5
    b.eq 6f
    orr x0, x0, #32
6:
    add x5, x5, x3
    cmp x25, x5
    b.eq 7f
    orr x0, x0, #64
7:
    add x5, x5, x3
    cmp x26, x5
    b.eq 8f
    orr x0, x0, #128
8:
    add x5, x5, x3
    cmp x27, x5
    b.eq 9f
    orr x0, x0, #256
9:
    add x5, x5, x3
    cmp x28, x5
    b.eq 10f
    orr x0, x0, #512
10:
    add x5, x5, x3
    fmov x6, d8
    cmp x6, x5
    b.eq 11f
    orr x0, x0, #1024
11:
    add x5, x5, x3
    fmov x6, d9
    cmp x6, x5
    b.eq 12f
    orr x0, x0, #2048
12:
    add x5, x5, x3
    fmov x6, d10
    cmp x6, x5
    b.eq 13f
    orr x0, x0, #4096
13:
    add x5, x5, x3
    fmov x6, d11
    cmp x6, x5
    b.eq 14f
    orr x0, x0, #8192
14:
    add x5, x5, x3
    fmov x6, d12
    cmp x6, x5
    b.eq 15f
    orr x0, x0, #16384
15:
    add x5, x5, x3
    fmov x6, d13
    cmp x6, x5
    b.eq 16f
    orr x0, x0, #32768
16:
    add x5, x5, x3
    fmov x6, d14
    cmp x6, x5
    b.eq 17f
    orr x0, x0, #65536
17:
    add x5, x5, x3
    fmov x6, d15
    cmp x6, x5
    b.eq 18f
    orr x0, x0, #131072
18:
    ldp d14, d15, [sp, #144]
    ldp d12, d13, [sp, #128]
    ldp d10, d11, [sp, #112]
    ldp d8, d9, [sp, #96]
    ldp x27, x28, [sp, #80]
    ldp x25, x26, [sp, #64]
    ldp x23, x24, [sp, #48]
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #176
    ret

    .section .note.GNU-stack,"",%progbits
