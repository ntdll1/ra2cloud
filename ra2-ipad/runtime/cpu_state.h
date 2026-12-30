#ifndef RA2_CPU_STATE_H
#define RA2_CPU_STATE_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>

/* Force-inline hot ALU/flag helpers: at -O1 GCC keeps them as out-of-line
 * static copies in every lifted shard (~6% of runtime in perf-baseline.md). */
#if defined(__GNUC__) || defined(__clang__)
#define RA2_HOT_INLINE static inline __attribute__((always_inline))
#else
#define RA2_HOT_INLINE static inline
#endif

/* Matches Berkeley SoftFloat extFloat80_t layout (80-bit IEEE 754 extended) */
typedef struct {
    uint64_t signif;
    uint16_t signExp;
} ext80_t;

typedef struct CPU CPU;
typedef void (*lifted_fn_t)(CPU *c);

struct CPU {
    /* 32-bit GPRs */
    uint32_t eax, ecx, edx, ebx;
    uint32_t esp, ebp, esi, edi;
    uint32_t eip;

    /* EFLAGS bits (explicit for clarity & bit-exact verification) */
    uint8_t cf, pf, af, zf, sf, of, df;

    /* x87 FPU state (80-bit SoftFloat for deterministic lockstep sync) */
    ext80_t  st[8];
    uint16_t fpu_cw;
    uint16_t fpu_sw;
    uint16_t fpu_tw;
    int32_t  fpu_top;

    /* SSE/MMX state */
    uint64_t xmm[8][2];

    /* Win32 TEB / SEH / TLS segment base in guest address space */
    uint32_t fs_base;

    /* Base of 4GB MAP_NORESERVE guest virtual address arena */
    uint8_t *mem;

    /* Lifecycle */
    int32_t  halted;
    uint32_t exit_code;

    /* Trampoline state for cross-owner tail jumps (keeps host stack O(1)) */
    uint32_t tail_va;
    uint8_t  has_tail;

    /* Telemetry */
    uint64_t call_count;
    uint64_t iat_count;
};

/* Sub-register helpers */
static inline uint8_t  reg_al(const CPU *c) { return (uint8_t)(c->eax & 0xFFu); }
static inline uint8_t  reg_ah(const CPU *c) { return (uint8_t)((c->eax >> 8) & 0xFFu); }
static inline uint8_t  reg_cl(const CPU *c) { return (uint8_t)(c->ecx & 0xFFu); }
static inline uint8_t  reg_ch(const CPU *c) { return (uint8_t)((c->ecx >> 8) & 0xFFu); }
static inline uint8_t  reg_dl(const CPU *c) { return (uint8_t)(c->edx & 0xFFu); }
static inline uint8_t  reg_dh(const CPU *c) { return (uint8_t)((c->edx >> 8) & 0xFFu); }
static inline uint8_t  reg_bl(const CPU *c) { return (uint8_t)(c->ebx & 0xFFu); }
static inline uint8_t  reg_bh(const CPU *c) { return (uint8_t)((c->ebx >> 8) & 0xFFu); }

static inline void set_al(CPU *c, uint8_t v) { c->eax = (c->eax & ~0xFFu) | v; }
static inline void set_ah(CPU *c, uint8_t v) { c->eax = (c->eax & ~0xFF00u) | ((uint32_t)v << 8); }
static inline void set_cl(CPU *c, uint8_t v) { c->ecx = (c->ecx & ~0xFFu) | v; }
static inline void set_ch(CPU *c, uint8_t v) { c->ecx = (c->ecx & ~0xFF00u) | ((uint32_t)v << 8); }
static inline void set_dl(CPU *c, uint8_t v) { c->edx = (c->edx & ~0xFFu) | v; }
static inline void set_dh(CPU *c, uint8_t v) { c->edx = (c->edx & ~0xFF00u) | ((uint32_t)v << 8); }
static inline void set_bl(CPU *c, uint8_t v) { c->ebx = (c->ebx & ~0xFFu) | v; }
static inline void set_bh(CPU *c, uint8_t v) { c->ebx = (c->ebx & ~0xFF00u) | ((uint32_t)v << 8); }

static inline uint16_t reg_ax(const CPU *c) { return (uint16_t)c->eax; }
static inline uint16_t reg_cx(const CPU *c) { return (uint16_t)c->ecx; }
static inline uint16_t reg_dx(const CPU *c) { return (uint16_t)c->edx; }
static inline uint16_t reg_bx(const CPU *c) { return (uint16_t)c->ebx; }
static inline uint16_t reg_sp(const CPU *c) { return (uint16_t)c->esp; }
static inline uint16_t reg_bp(const CPU *c) { return (uint16_t)c->ebp; }
static inline uint16_t reg_si(const CPU *c) { return (uint16_t)c->esi; }
static inline uint16_t reg_di(const CPU *c) { return (uint16_t)c->edi; }

static inline void set_ax(CPU *c, uint16_t v) { c->eax = (c->eax & ~0xFFFFu) | v; }
static inline void set_cx(CPU *c, uint16_t v) { c->ecx = (c->ecx & ~0xFFFFu) | v; }
static inline void set_dx(CPU *c, uint16_t v) { c->edx = (c->edx & ~0xFFFFu) | v; }
static inline void set_bx(CPU *c, uint16_t v) { c->ebx = (c->ebx & ~0xFFFFu) | v; }
static inline void set_sp(CPU *c, uint16_t v) { c->esp = (c->esp & ~0xFFFFu) | v; }
static inline void set_bp(CPU *c, uint16_t v) { c->ebp = (c->ebp & ~0xFFFFu) | v; }
static inline void set_si(CPU *c, uint16_t v) { c->esi = (c->esi & ~0xFFFFu) | v; }
static inline void set_di(CPU *c, uint16_t v) { c->edi = (c->edi & ~0xFFFFu) | v; }

/* EFLAGS pack/unpack */
static inline uint32_t cpu_get_eflags(const CPU *c) {
    return 0x00000202u
         | ((uint32_t)(c->cf & 1u) << 0)
         | ((uint32_t)(c->pf & 1u) << 2)
         | ((uint32_t)(c->af & 1u) << 4)
         | ((uint32_t)(c->zf & 1u) << 6)
         | ((uint32_t)(c->sf & 1u) << 7)
         | ((uint32_t)(c->df & 1u) << 10)
         | ((uint32_t)(c->of & 1u) << 11);
}

static inline void cpu_set_eflags(CPU *c, uint32_t f) {
    c->cf = (uint8_t)((f >> 0) & 1u);
    c->pf = (uint8_t)((f >> 2) & 1u);
    c->af = (uint8_t)((f >> 4) & 1u);
    c->zf = (uint8_t)((f >> 6) & 1u);
    c->sf = (uint8_t)((f >> 7) & 1u);
    c->df = (uint8_t)((f >> 10) & 1u);
    c->of = (uint8_t)((f >> 11) & 1u);
}

/* Parity helper */
RA2_HOT_INLINE uint8_t calc_pf(uint8_t v) {
    v ^= v >> 4;
    v ^= v >> 2;
    v ^= v >> 1;
    return (~v) & 1u;
}

/* Logic flags */
RA2_HOT_INLINE void set_flags_logic32(CPU *c, uint32_t res) {
    c->cf = 0; c->of = 0; c->af = 0;
    c->zf = (res == 0);
    c->sf = (uint8_t)((res >> 31) & 1u);
    c->pf = calc_pf((uint8_t)res);
}
RA2_HOT_INLINE void set_flags_logic16(CPU *c, uint16_t res) {
    c->cf = 0; c->of = 0; c->af = 0;
    c->zf = (res == 0);
    c->sf = (uint8_t)((res >> 15) & 1u);
    c->pf = calc_pf((uint8_t)res);
}
RA2_HOT_INLINE void set_flags_logic8(CPU *c, uint8_t res) {
    c->cf = 0; c->of = 0; c->af = 0;
    c->zf = (res == 0);
    c->sf = (uint8_t)((res >> 7) & 1u);
    c->pf = calc_pf(res);
}

/* ADD / ADC */
RA2_HOT_INLINE uint8_t alu_add8(CPU *c, uint8_t a, uint8_t b) {
    uint32_t r32 = (uint32_t)a + (uint32_t)b;
    uint8_t r = (uint8_t)r32;
    c->cf = (uint8_t)(r32 >> 8);
    c->of = (uint8_t)((~(a ^ b) & (a ^ r)) >> 7) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 7) & 1u);
    c->pf = calc_pf(r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_add16(CPU *c, uint16_t a, uint16_t b) {
    uint32_t r32 = (uint32_t)a + (uint32_t)b;
    uint16_t r = (uint16_t)r32;
    c->cf = (uint8_t)(r32 >> 16);
    c->of = (uint8_t)((~(a ^ b) & (a ^ r)) >> 15) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_add32(CPU *c, uint32_t a, uint32_t b) {
    uint64_t r64 = (uint64_t)a + (uint64_t)b;
    uint32_t r = (uint32_t)r64;
    c->cf = (uint8_t)(r64 >> 32);
    c->of = (uint8_t)((~(a ^ b) & (a ^ r)) >> 31);
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

RA2_HOT_INLINE uint8_t alu_adc8(CPU *c, uint8_t a, uint8_t b) {
    uint32_t cf = c->cf & 1u;
    uint32_t r32 = (uint32_t)a + (uint32_t)b + cf;
    uint8_t r = (uint8_t)r32;
    c->cf = (uint8_t)(r32 >> 8);
    c->of = (uint8_t)((~(a ^ b) & (a ^ r)) >> 7) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 7) & 1u);
    c->pf = calc_pf(r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_adc16(CPU *c, uint16_t a, uint16_t b) {
    uint32_t cf = c->cf & 1u;
    uint32_t r32 = (uint32_t)a + (uint32_t)b + cf;
    uint16_t r = (uint16_t)r32;
    c->cf = (uint8_t)(r32 >> 16);
    c->of = (uint8_t)((~(a ^ b) & (a ^ r)) >> 15) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_adc32(CPU *c, uint32_t a, uint32_t b) {
    uint64_t cf = c->cf & 1u;
    uint64_t r64 = (uint64_t)a + (uint64_t)b + cf;
    uint32_t r = (uint32_t)r64;
    c->cf = (uint8_t)(r64 >> 32);
    c->of = (uint8_t)((~(a ^ b) & (a ^ r)) >> 31);
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

/* SUB / SBB */
RA2_HOT_INLINE uint8_t alu_sub8(CPU *c, uint8_t a, uint8_t b) {
    uint8_t r = (uint8_t)(a - b);
    c->cf = (a < b);
    c->of = (uint8_t)(((a ^ b) & (a ^ r)) >> 7) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 7) & 1u);
    c->pf = calc_pf(r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_sub16(CPU *c, uint16_t a, uint16_t b) {
    uint16_t r = (uint16_t)(a - b);
    c->cf = (a < b);
    c->of = (uint8_t)(((a ^ b) & (a ^ r)) >> 15) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_sub32(CPU *c, uint32_t a, uint32_t b) {
    uint32_t r = a - b;
    c->cf = (a < b);
    c->of = (uint8_t)(((a ^ b) & (a ^ r)) >> 31);
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

RA2_HOT_INLINE uint8_t alu_sbb8(CPU *c, uint8_t a, uint8_t b) {
    uint32_t cf = c->cf & 1u;
    uint32_t r32 = (uint32_t)a - (uint32_t)b - cf;
    uint8_t r = (uint8_t)r32;
    c->cf = (uint8_t)((r32 >> 8) & 1u);
    c->of = (uint8_t)(((a ^ b) & (a ^ r)) >> 7) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 7) & 1u);
    c->pf = calc_pf(r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_sbb16(CPU *c, uint16_t a, uint16_t b) {
    uint32_t cf = c->cf & 1u;
    uint32_t r32 = (uint32_t)a - (uint32_t)b - cf;
    uint16_t r = (uint16_t)r32;
    c->cf = (uint8_t)((r32 >> 16) & 1u);
    c->of = (uint8_t)(((a ^ b) & (a ^ r)) >> 15) & 1u;
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_sbb32(CPU *c, uint32_t a, uint32_t b) {
    uint64_t cf = c->cf & 1u;
    uint64_t r64 = (uint64_t)a - (uint64_t)b - cf;
    uint32_t r = (uint32_t)r64;
    c->cf = (uint8_t)((r64 >> 32) & 1u);
    c->of = (uint8_t)(((a ^ b) & (a ^ r)) >> 31);
    c->af = (uint8_t)(((a ^ b ^ r) >> 4) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

/* INC / DEC (preserve CF) */
static inline uint8_t  alu_inc8(CPU *c, uint8_t a)   { uint8_t cf = c->cf; uint8_t r = alu_add8(c, a, 1u); c->cf = cf; return r; }
RA2_HOT_INLINE uint16_t alu_inc16(CPU *c, uint16_t a) { uint8_t cf = c->cf; uint16_t r = alu_add16(c, a, 1u); c->cf = cf; return r; }
RA2_HOT_INLINE uint32_t alu_inc32(CPU *c, uint32_t a) { uint8_t cf = c->cf; uint32_t r = alu_add32(c, a, 1u); c->cf = cf; return r; }
static inline uint8_t  alu_dec8(CPU *c, uint8_t a)   { uint8_t cf = c->cf; uint8_t r = alu_sub8(c, a, 1u); c->cf = cf; return r; }
RA2_HOT_INLINE uint16_t alu_dec16(CPU *c, uint16_t a) { uint8_t cf = c->cf; uint16_t r = alu_sub16(c, a, 1u); c->cf = cf; return r; }
RA2_HOT_INLINE uint32_t alu_dec32(CPU *c, uint32_t a) { uint8_t cf = c->cf; uint32_t r = alu_sub32(c, a, 1u); c->cf = cf; return r; }

/* NEG */
static inline uint8_t  alu_neg8(CPU *c, uint8_t a)   { return alu_sub8(c, 0u, a); }
RA2_HOT_INLINE uint16_t alu_neg16(CPU *c, uint16_t a) { return alu_sub16(c, 0u, a); }
RA2_HOT_INLINE uint32_t alu_neg32(CPU *c, uint32_t a) { return alu_sub32(c, 0u, a); }

/* Shifts */
RA2_HOT_INLINE uint8_t alu_shl8(CPU *c, uint8_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint8_t r = (cnt >= 8) ? 0u : (uint8_t)(a << cnt);
    c->cf = (cnt <= 8) ? (uint8_t)((a >> (8 - cnt)) & 1u) : 0u;
    c->of = (uint8_t)(((r >> 7) & 1u) ^ c->cf);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 7) & 1u);
    c->pf = calc_pf(r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_shl16(CPU *c, uint16_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint16_t r = (cnt >= 16) ? 0u : (uint16_t)(a << cnt);
    c->cf = (cnt <= 16) ? (uint8_t)((a >> (16 - cnt)) & 1u) : 0u;
    c->of = (uint8_t)(((r >> 15) & 1u) ^ c->cf);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_shl32(CPU *c, uint32_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t r = a << cnt;
    c->cf = (uint8_t)((a >> (32 - cnt)) & 1u);
    c->of = (uint8_t)(((r >> 31) & 1u) ^ c->cf);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

RA2_HOT_INLINE uint8_t alu_shr8(CPU *c, uint8_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint8_t r = (cnt >= 8) ? 0u : (uint8_t)(a >> cnt);
    c->cf = (cnt <= 8) ? (uint8_t)((a >> (cnt - 1)) & 1u) : 0u;
    c->of = (uint8_t)((a >> 7) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 7) & 1u);
    c->pf = calc_pf(r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_shr16(CPU *c, uint16_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint16_t r = (cnt >= 16) ? 0u : (uint16_t)(a >> cnt);
    c->cf = (cnt <= 16) ? (uint8_t)((a >> (cnt - 1)) & 1u) : 0u;
    c->of = (uint8_t)((a >> 15) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_shr32(CPU *c, uint32_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t r = a >> cnt;
    c->cf = (uint8_t)((a >> (cnt - 1)) & 1u);
    c->of = (uint8_t)((a >> 31) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

RA2_HOT_INLINE uint8_t alu_sar8(CPU *c, uint8_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    int8_t sa = (int8_t)a;
    uint8_t r = (cnt >= 8) ? (uint8_t)(sa < 0 ? 0xFFu : 0u) : (uint8_t)(sa >> cnt);
    c->cf = (cnt >= 8) ? (uint8_t)(sa < 0) : (uint8_t)((sa >> (cnt - 1)) & 1u);
    c->of = 0;
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 7) & 1u);
    c->pf = calc_pf(r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_sar16(CPU *c, uint16_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    int16_t sa = (int16_t)a;
    uint16_t r = (cnt >= 16) ? (uint16_t)(sa < 0 ? 0xFFFFu : 0u) : (uint16_t)(sa >> cnt);
    c->cf = (cnt >= 16) ? (uint8_t)(sa < 0) : (uint8_t)((sa >> (cnt - 1)) & 1u);
    c->of = 0;
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_sar32(CPU *c, uint32_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    int32_t sa = (int32_t)a;
    uint32_t r = (uint32_t)(sa >> cnt);
    c->cf = (uint8_t)((sa >> (cnt - 1)) & 1u);
    c->of = 0;
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

/* Rotates */
RA2_HOT_INLINE uint8_t alu_rol8(CPU *c, uint8_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t s = cnt & 7u;
    uint8_t r = s ? (uint8_t)((a << s) | (a >> (8 - s))) : a;
    c->cf = r & 1u;
    c->of = (uint8_t)(((r >> 7) & 1u) ^ c->cf);
    return r;
}
RA2_HOT_INLINE uint16_t alu_rol16(CPU *c, uint16_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t s = cnt & 15u;
    uint16_t r = s ? (uint16_t)((a << s) | (a >> (16 - s))) : a;
    c->cf = r & 1u;
    c->of = (uint8_t)(((r >> 15) & 1u) ^ c->cf);
    return r;
}
RA2_HOT_INLINE uint32_t alu_rol32(CPU *c, uint32_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t r = (a << cnt) | (a >> (32 - cnt));
    c->cf = r & 1u;
    c->of = (uint8_t)(((r >> 31) & 1u) ^ c->cf);
    return r;
}

RA2_HOT_INLINE uint8_t alu_ror8(CPU *c, uint8_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t s = cnt & 7u;
    uint8_t r = s ? (uint8_t)((a >> s) | (a << (8 - s))) : a;
    c->cf = (uint8_t)((r >> 7) & 1u);
    c->of = (uint8_t)(c->cf ^ ((r >> 6) & 1u));
    return r;
}
RA2_HOT_INLINE uint16_t alu_ror16(CPU *c, uint16_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t s = cnt & 15u;
    uint16_t r = s ? (uint16_t)((a >> s) | (a << (16 - s))) : a;
    c->cf = (uint8_t)((r >> 15) & 1u);
    c->of = (uint8_t)(c->cf ^ ((r >> 14) & 1u));
    return r;
}
RA2_HOT_INLINE uint32_t alu_ror32(CPU *c, uint32_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t r = (a >> cnt) | (a << (32 - cnt));
    c->cf = (uint8_t)((r >> 31) & 1u);
    c->of = (uint8_t)(c->cf ^ ((r >> 30) & 1u));
    return r;
}

RA2_HOT_INLINE uint32_t alu_rcl32(CPU *c, uint32_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t r = a;
    uint8_t cf = c->cf & 1u;
    for (uint32_t i = 0; i < cnt; i++) {
        uint8_t ncf = (uint8_t)((r >> 31) & 1u);
        r = (r << 1) | cf;
        cf = ncf;
    }
    c->cf = cf;
    c->of = (uint8_t)(((r >> 31) & 1u) ^ cf);
    return r;
}
RA2_HOT_INLINE uint32_t alu_rcr32(CPU *c, uint32_t a, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return a;
    uint32_t r = a;
    uint8_t cf = c->cf & 1u;
    for (uint32_t i = 0; i < cnt; i++) {
        uint8_t ncf = (uint8_t)(r & 1u);
        r = (r >> 1) | ((uint32_t)cf << 31);
        cf = ncf;
    }
    c->cf = cf;
    c->of = (uint8_t)(((r >> 31) ^ (r >> 30)) & 1u);
    return r;
}

/* SHLD / SHRD */
RA2_HOT_INLINE uint32_t alu_shld32(CPU *c, uint32_t dst, uint32_t src, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return dst;
    uint32_t r = (dst << cnt) | (src >> (32 - cnt));
    c->cf = (uint8_t)((dst >> (32 - cnt)) & 1u);
    c->of = (uint8_t)(((r >> 31) & 1u) ^ ((dst >> 31) & 1u));
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint32_t alu_shrd32(CPU *c, uint32_t dst, uint32_t src, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return dst;
    uint32_t r = (dst >> cnt) | (src << (32 - cnt));
    c->cf = (uint8_t)((dst >> (cnt - 1)) & 1u);
    c->of = (uint8_t)(((r >> 31) & 1u) ^ ((dst >> 31) & 1u));
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 31) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_shld16(CPU *c, uint16_t dst, uint16_t src, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return dst;
    uint32_t combined = ((uint32_t)dst << 16) | (uint32_t)src;
    uint16_t r = (cnt <= 16) ? (uint16_t)(combined >> (16 - cnt)) : (uint16_t)(src << (cnt - 16));
    c->cf = (cnt <= 16) ? (uint8_t)((dst >> (16 - cnt)) & 1u) : (uint8_t)((src >> (32 - cnt)) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}
RA2_HOT_INLINE uint16_t alu_shrd16(CPU *c, uint16_t dst, uint16_t src, uint32_t cnt) {
    cnt &= 31u;
    if (cnt == 0) return dst;
    uint32_t combined = ((uint32_t)src << 16) | (uint32_t)dst;
    uint16_t r = (cnt <= 16) ? (uint16_t)(combined >> cnt) : (uint16_t)(src >> (cnt - 16));
    c->cf = (cnt <= 16) ? (uint8_t)((dst >> (cnt - 1)) & 1u) : (uint8_t)((src >> (cnt - 17)) & 1u);
    c->zf = (r == 0);
    c->sf = (uint8_t)((r >> 15) & 1u);
    c->pf = calc_pf((uint8_t)r);
    return r;
}

/* MUL / IMUL / DIV / IDIV */
RA2_HOT_INLINE uint16_t alu_imul16(CPU *c, uint16_t a, uint16_t b) {
    int32_t r = (int32_t)(int16_t)a * (int32_t)(int16_t)b;
    uint16_t lo = (uint16_t)r;
    uint8_t ov = ((int32_t)(int16_t)lo != r);
    c->cf = ov; c->of = ov;
    return lo;
}
RA2_HOT_INLINE uint32_t alu_imul32(CPU *c, uint32_t a, uint32_t b) {
    int64_t r = (int64_t)(int32_t)a * (int64_t)(int32_t)b;
    uint32_t lo = (uint32_t)r;
    uint8_t ov = ((int64_t)(int32_t)lo != r);
    c->cf = ov; c->of = ov;
    return lo;
}
RA2_HOT_INLINE void alu_mul8(CPU *c, uint8_t b) {
    uint16_t r = (uint16_t)reg_al(c) * (uint16_t)b;
    set_ax(c, r);
    uint8_t ov = ((r >> 8) != 0);
    c->cf = ov; c->of = ov;
}
RA2_HOT_INLINE void alu_mul16(CPU *c, uint16_t b) {
    uint32_t r = (uint32_t)reg_ax(c) * (uint32_t)b;
    set_ax(c, (uint16_t)r);
    set_dx(c, (uint16_t)(r >> 16));
    uint8_t ov = ((r >> 16) != 0);
    c->cf = ov; c->of = ov;
}
RA2_HOT_INLINE void alu_mul32(CPU *c, uint32_t b) {
    uint64_t r = (uint64_t)c->eax * (uint64_t)b;
    c->eax = (uint32_t)r;
    c->edx = (uint32_t)(r >> 32);
    uint8_t ov = (c->edx != 0);
    c->cf = ov; c->of = ov;
}
RA2_HOT_INLINE void alu_imul1_8(CPU *c, uint8_t b) {
    int16_t r = (int16_t)(int8_t)reg_al(c) * (int16_t)(int8_t)b;
    set_ax(c, (uint16_t)r);
    uint8_t ov = ((int16_t)(int8_t)r != r);
    c->cf = ov; c->of = ov;
}
RA2_HOT_INLINE void alu_imul1_16(CPU *c, uint16_t b) {
    int32_t r = (int32_t)(int16_t)reg_ax(c) * (int32_t)(int16_t)b;
    set_ax(c, (uint16_t)r);
    set_dx(c, (uint16_t)((uint32_t)r >> 16));
    uint8_t ov = ((int32_t)(int16_t)r != r);
    c->cf = ov; c->of = ov;
}
RA2_HOT_INLINE void alu_imul1_32(CPU *c, uint32_t b) {
    int64_t r = (int64_t)(int32_t)c->eax * (int64_t)(int32_t)b;
    c->eax = (uint32_t)r;
    c->edx = (uint32_t)((uint64_t)r >> 32);
    uint8_t ov = ((int64_t)(int32_t)c->eax != r);
    c->cf = ov; c->of = ov;
}

/* Integer divide by zero (STATUS_INTEGER_DIVIDE_BY_ZERO). Implemented in
 * dispatch.c: logs and ends the run as a guest fatal error. */
#define RA2_STATUS_INT_DIVIDE_BY_ZERO 0xC0000094u
void ra2_divide_by_zero(CPU *c, const char *op);

RA2_HOT_INLINE void alu_div8(CPU *c, uint8_t d) {
    if (d == 0) { ra2_divide_by_zero(c, "div8"); return; }
    uint16_t num = reg_ax(c);
    set_al(c, (uint8_t)(num / d));
    set_ah(c, (uint8_t)(num % d));
}
RA2_HOT_INLINE void alu_div16(CPU *c, uint16_t d) {
    if (d == 0) { ra2_divide_by_zero(c, "div16"); return; }
    uint32_t num = ((uint32_t)reg_dx(c) << 16) | reg_ax(c);
    set_ax(c, (uint16_t)(num / d));
    set_dx(c, (uint16_t)(num % d));
}
RA2_HOT_INLINE void alu_div32(CPU *c, uint32_t d) {
    if (d == 0) { ra2_divide_by_zero(c, "div32"); return; }
    uint64_t num = ((uint64_t)c->edx << 32) | c->eax;
    c->eax = (uint32_t)(num / d);
    c->edx = (uint32_t)(num % d);
}
RA2_HOT_INLINE void alu_idiv8(CPU *c, uint8_t d) {
    int8_t sd = (int8_t)d;
    if (sd == 0) { ra2_divide_by_zero(c, "idiv8"); return; }
    int16_t num = (int16_t)reg_ax(c);
    set_al(c, (uint8_t)(num / sd));
    set_ah(c, (uint8_t)(num % sd));
}
RA2_HOT_INLINE void alu_idiv16(CPU *c, uint16_t d) {
    int16_t sd = (int16_t)d;
    if (sd == 0) { ra2_divide_by_zero(c, "idiv16"); return; }
    int32_t num = (int32_t)(((uint32_t)reg_dx(c) << 16) | reg_ax(c));
    set_ax(c, (uint16_t)(num / sd));
    set_dx(c, (uint16_t)(num % sd));
}
RA2_HOT_INLINE void alu_idiv32(CPU *c, uint32_t d) {
    int32_t sd = (int32_t)d;
    if (sd == 0) { ra2_divide_by_zero(c, "idiv32"); return; }
    int64_t num = (int64_t)(((uint64_t)c->edx << 32) | c->eax);
    c->eax = (uint32_t)(num / sd);
    c->edx = (uint32_t)(num % sd);
}

/* Bit ops */
RA2_HOT_INLINE uint32_t alu_bsf32(CPU *c, uint32_t old_dst, uint32_t src) {
    if (src == 0) { c->zf = 1; return old_dst; }
    c->zf = 0;
    return (uint32_t)__builtin_ctz(src);
}
RA2_HOT_INLINE uint32_t alu_bsr32(CPU *c, uint32_t old_dst, uint32_t src) {
    if (src == 0) { c->zf = 1; return old_dst; }
    c->zf = 0;
    return (uint32_t)(31 - __builtin_clz(src));
}
RA2_HOT_INLINE uint32_t alu_bswap32(uint32_t v) {
    return __builtin_bswap32(v);
}

/* Dispatch & cold-path hooks (implemented in runtime/dispatch.c) */
void ra2_dispatch_call(CPU *c, uint32_t target_va);
void ra2_dispatch_jmp(CPU *c, uint32_t target_va);
void ra2_call_iat(CPU *c, uint32_t iat_slot_va);
void ra2_exec_cold(CPU *c, uint32_t insn_va);
void ra2_halt_fatal_error(CPU *c, uint32_t code, const char *reason);

static inline void ra2_tail_jmp(CPU *c, uint32_t target_va) {
    c->tail_va = target_va;
    c->has_tail = 1u;
}

#endif /* RA2_CPU_STATE_H */
