/* Paint and verify SysV AMD64 callee-saved registers around ra2_ctx_switch.
 * Checks rbx, rbp, r12-r15. XMM registers are caller-saved on this ABI, so
 * d8-d15 have no x86_64 equivalent that a context switch is required to keep
 * across the call boundary unless the backend saves the full ucontext.
 * ucontext does save the full machine context, so also check xmm8-xmm15.
 */

    .text
    .bss
    .p2align 3
    .globl ra2_ctx_test_entry_sp
ra2_ctx_test_entry_sp:
    .skip 8

    .text
    .globl ra2_ctx_test_entry
ra2_ctx_test_entry:
    movq %rsp, ra2_ctx_test_entry_sp(%rip)
    jmp ra2_ctx_test_coroutine

    .globl ra2_ctx_test_switch_checked
ra2_ctx_test_switch_checked:
    /* rdi = from, rsi = to, rdx = seed */
    pushq %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    subq $152, %rsp
    movq %rdx, 0(%rsp)
    movdqu %xmm8, 8(%rsp)
    movdqu %xmm9, 24(%rsp)
    movdqu %xmm10, 40(%rsp)
    movdqu %xmm11, 56(%rsp)
    movdqu %xmm12, 72(%rsp)
    movdqu %xmm13, 88(%rsp)
    movdqu %xmm14, 104(%rsp)
    movdqu %xmm15, 120(%rsp)

    movabsq $0x9e3779b97f4a7c15, %rax
    movq %rdx, %rcx
    addq %rax, %rcx
    movq %rcx, %rbx
    addq %rax, %rcx
    movq %rcx, %rbp
    addq %rax, %rcx
    movq %rcx, %r12
    addq %rax, %rcx
    movq %rcx, %r13
    addq %rax, %rcx
    movq %rcx, %r14
    addq %rax, %rcx
    movq %rcx, %r15

    addq %rax, %rcx
    movq %rcx, %r8
    movq %r8, %xmm8
    addq %rax, %rcx
    movq %rcx, %xmm9
    addq %rax, %rcx
    movq %rcx, %xmm10
    addq %rax, %rcx
    movq %rcx, %xmm11
    addq %rax, %rcx
    movq %rcx, %xmm12
    addq %rax, %rcx
    movq %rcx, %xmm13
    addq %rax, %rcx
    movq %rcx, %xmm14
    addq %rax, %rcx
    movq %rcx, %xmm15

    call ra2_ctx_switch

    movq 0(%rsp), %rdx
    movabsq $0x9e3779b97f4a7c15, %rax
    xorl %r8d, %r8d
    movq %rdx, %rcx

    addq %rax, %rcx
    cmpq %rcx, %rbx
    je 1f
    orq $1, %r8
1:
    addq %rax, %rcx
    cmpq %rcx, %rbp
    je 2f
    orq $2, %r8
2:
    addq %rax, %rcx
    cmpq %rcx, %r12
    je 3f
    orq $4, %r8
3:
    addq %rax, %rcx
    cmpq %rcx, %r13
    je 4f
    orq $8, %r8
4:
    addq %rax, %rcx
    cmpq %rcx, %r14
    je 5f
    orq $16, %r8
5:
    addq %rax, %rcx
    cmpq %rcx, %r15
    je 6f
    orq $32, %r8
6:
    addq %rax, %rcx
    movq %xmm8, %r9
    cmpq %rcx, %r9
    je 7f
    orq $0, %r8
7:
    addq %rax, %rcx
    movq %xmm9, %r9
    cmpq %rcx, %r9
    je 8f
    orq $0, %r8
8:
    addq %rax, %rcx
    movq %xmm10, %r9
    cmpq %rcx, %r9
    je 9f
    orq $0, %r8
9:
    addq %rax, %rcx
    movq %xmm11, %r9
    cmpq %rcx, %r9
    je 10f
    orq $0, %r8
10:
    addq %rax, %rcx
    movq %xmm12, %r9
    cmpq %rcx, %r9
    je 11f
    orq $0, %r8
11:
    addq %rax, %rcx
    movq %xmm13, %r9
    cmpq %rcx, %r9
    je 12f
    orq $0, %r8
12:
    addq %rax, %rcx
    movq %xmm14, %r9
    cmpq %rcx, %r9
    je 13f
    orq $0, %r8
13:
    addq %rax, %rcx
    movq %xmm15, %r9
    cmpq %rcx, %r9
    je 14f
    orq $0, %r8
14:
    movq %r8, %rax
    movdqu 8(%rsp), %xmm8
    movdqu 24(%rsp), %xmm9
    movdqu 40(%rsp), %xmm10
    movdqu 56(%rsp), %xmm11
    movdqu 72(%rsp), %xmm12
    movdqu 88(%rsp), %xmm13
    movdqu 104(%rsp), %xmm14
    movdqu 120(%rsp), %xmm15
    addq $152, %rsp
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
    popq %rbp
    ret

    .section .note.GNU-stack,"",@progbits
