#ifndef RA2_MEM_H
#define RA2_MEM_H

#include "cpu_state.h"

/* Unaligned little-endian guest memory access (compiles to single LDR/STR on ARM64) */
static inline uint8_t mem_r8(const CPU *c, uint32_t va) {
    return c->mem[va];
}
static inline uint16_t mem_r16(const CPU *c, uint32_t va) {
    uint16_t v;
    memcpy(&v, c->mem + va, 2);
    return v;
}
static inline uint32_t mem_r32(const CPU *c, uint32_t va) {
    uint32_t v;
    memcpy(&v, c->mem + va, 4);
    return v;
}
static inline uint64_t mem_r64(const CPU *c, uint32_t va) {
    uint64_t v;
    memcpy(&v, c->mem + va, 8);
    return v;
}

static inline void mem_w8(CPU *c, uint32_t va, uint8_t v) {
    c->mem[va] = v;
}
static inline void mem_w16(CPU *c, uint32_t va, uint16_t v) {
    memcpy(c->mem + va, &v, 2);
}
static inline void mem_w32(CPU *c, uint32_t va, uint32_t v) {
    memcpy(c->mem + va, &v, 4);
}
static inline void mem_w64(CPU *c, uint32_t va, uint64_t v) {
    memcpy(c->mem + va, &v, 8);
}

static inline void push32(CPU *c, uint32_t v) {
    c->esp -= 4;
    mem_w32(c, c->esp, v);
}
static inline uint32_t pop32(CPU *c) {
    uint32_t v = mem_r32(c, c->esp);
    c->esp += 4;
    return v;
}
static inline void push16(CPU *c, uint16_t v) {
    c->esp -= 2;
    mem_w16(c, c->esp, v);
}
static inline uint16_t pop16(CPU *c) {
    uint16_t v = mem_r16(c, c->esp);
    c->esp += 2;
    return v;
}

static inline void cpu_pushad(CPU *c) {
    uint32_t old_esp = c->esp;
    push32(c, c->eax); push32(c, c->ecx); push32(c, c->edx); push32(c, c->ebx);
    push32(c, old_esp); push32(c, c->ebp); push32(c, c->esi); push32(c, c->edi);
}
static inline void cpu_popad(CPU *c) {
    c->edi = pop32(c); c->esi = pop32(c); c->ebp = pop32(c); (void)pop32(c);
    c->ebx = pop32(c); c->edx = pop32(c); c->ecx = pop32(c); c->eax = pop32(c);
}

/* String operations */
static inline void str_movs(CPU *c, uint32_t sz, int rep) {
    uint32_t step = c->df ? (uint32_t)(-(int32_t)sz) : sz;
    if (!rep) {
        if (sz == 1) mem_w8(c, c->edi, mem_r8(c, c->esi));
        else if (sz == 2) mem_w16(c, c->edi, mem_r16(c, c->esi));
        else mem_w32(c, c->edi, mem_r32(c, c->esi));
        c->esi += step; c->edi += step;
        return;
    }
    if (!c->df && c->ecx > 0) {
        uint32_t bytes = c->ecx * sz;
        memmove(c->mem + c->edi, c->mem + c->esi, bytes);
        c->esi += bytes; c->edi += bytes; c->ecx = 0;
        return;
    }
    while (c->ecx) {
        if (sz == 1) mem_w8(c, c->edi, mem_r8(c, c->esi));
        else if (sz == 2) mem_w16(c, c->edi, mem_r16(c, c->esi));
        else mem_w32(c, c->edi, mem_r32(c, c->esi));
        c->esi += step; c->edi += step; c->ecx--;
    }
}

static inline void str_stos(CPU *c, uint32_t sz, int rep) {
    uint32_t step = c->df ? (uint32_t)(-(int32_t)sz) : sz;
    if (!rep) {
        if (sz == 1) mem_w8(c, c->edi, reg_al(c));
        else if (sz == 2) mem_w16(c, c->edi, reg_ax(c));
        else mem_w32(c, c->edi, c->eax);
        c->edi += step;
        return;
    }
    if (!c->df && sz == 1 && c->ecx > 0) {
        memset(c->mem + c->edi, reg_al(c), c->ecx);
        c->edi += c->ecx; c->ecx = 0;
        return;
    }
    while (c->ecx) {
        if (sz == 1) mem_w8(c, c->edi, reg_al(c));
        else if (sz == 2) mem_w16(c, c->edi, reg_ax(c));
        else mem_w32(c, c->edi, c->eax);
        c->edi += step; c->ecx--;
    }
}

static inline void str_lods(CPU *c, uint32_t sz, int rep) {
    uint32_t step = c->df ? (uint32_t)(-(int32_t)sz) : sz;
    uint32_t cnt = rep ? c->ecx : 1u;
    while (cnt--) {
        if (sz == 1) set_al(c, mem_r8(c, c->esi));
        else if (sz == 2) set_ax(c, mem_r16(c, c->esi));
        else c->eax = mem_r32(c, c->esi);
        c->esi += step;
    }
    if (rep) c->ecx = 0;
}

/* mode: 0 = single, 1 = repz/repe, 2 = repnz/repne */
static inline void str_cmps(CPU *c, uint32_t sz, int mode) {
    uint32_t step = c->df ? (uint32_t)(-(int32_t)sz) : sz;
    if (mode == 0) {
        if (sz == 1) (void)alu_sub8(c, mem_r8(c, c->esi), mem_r8(c, c->edi));
        else if (sz == 2) (void)alu_sub16(c, mem_r16(c, c->esi), mem_r16(c, c->edi));
        else (void)alu_sub32(c, mem_r32(c, c->esi), mem_r32(c, c->edi));
        c->esi += step; c->edi += step;
        return;
    }
    while (c->ecx) {
        if (sz == 1) (void)alu_sub8(c, mem_r8(c, c->esi), mem_r8(c, c->edi));
        else if (sz == 2) (void)alu_sub16(c, mem_r16(c, c->esi), mem_r16(c, c->edi));
        else (void)alu_sub32(c, mem_r32(c, c->esi), mem_r32(c, c->edi));
        c->esi += step; c->edi += step; c->ecx--;
        if (mode == 1 && !c->zf) break;
        if (mode == 2 && c->zf) break;
    }
}

static inline void str_scas(CPU *c, uint32_t sz, int mode) {
    uint32_t step = c->df ? (uint32_t)(-(int32_t)sz) : sz;
    if (mode == 0) {
        if (sz == 1) (void)alu_sub8(c, reg_al(c), mem_r8(c, c->edi));
        else if (sz == 2) (void)alu_sub16(c, reg_ax(c), mem_r16(c, c->edi));
        else (void)alu_sub32(c, c->eax, mem_r32(c, c->edi));
        c->edi += step;
        return;
    }
    while (c->ecx) {
        if (sz == 1) (void)alu_sub8(c, reg_al(c), mem_r8(c, c->edi));
        else if (sz == 2) (void)alu_sub16(c, reg_ax(c), mem_r16(c, c->edi));
        else (void)alu_sub32(c, c->eax, mem_r32(c, c->edi));
        c->edi += step; c->ecx--;
        if (mode == 1 && !c->zf) break;
        if (mode == 2 && c->zf) break;
    }
}

#endif /* RA2_MEM_H */
