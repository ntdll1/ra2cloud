#include "x87_fpu.h"
#include "softfloat.h"
#include <string.h>

static inline extFloat80_t to_sf(ext80_t v) {
    extFloat80_t r;
    r.signif = v.signif;
    r.signExp = v.signExp;
    return r;
}

static inline ext80_t from_sf(extFloat80_t v) {
    ext80_t r;
    r.signif = v.signif;
    r.signExp = v.signExp;
    return r;
}

static inline int st_slot(const CPU *c, int idx) {
    return (c->fpu_top + idx) & 7;
}

static inline void sync_sf_mode(const CPU *c) {
    /* x87 PC bits [9:8]: 00=24b(32), 10=53b(64), 11=64b(80) */
    int pc = (c->fpu_cw >> 8) & 3;
    extF80_roundingPrecision = (pc == 0) ? 32 : (pc == 2 ? 64 : 80);

    /* x87 RC bits [11:10]: 00=nearest_even, 01=floor(min), 10=ceil(max), 11=trunc(minMag) */
    int rc = (c->fpu_cw >> 10) & 3;
    static const uint_fast8_t rm_map[4] = {
        softfloat_round_near_even,
        softfloat_round_min,
        softfloat_round_max,
        softfloat_round_minMag,
    };
    softfloat_roundingMode = rm_map[rc];
}

void x87_init(CPU *c) {
    memset(c->st, 0, sizeof(c->st));
    c->fpu_cw = 0x037F; /* 64-bit extended precision, round-to-nearest-even */
    c->fpu_sw = 0;
    c->fpu_tw = 0xFFFF;
    c->fpu_top = 0;
    sync_sf_mode(c);
}

void x87_apply_cw(CPU *c, uint16_t cw) {
    c->fpu_cw = cw;
    sync_sf_mode(c);
}

uint16_t x87_get_sw(const CPU *c) {
    return (uint16_t)((c->fpu_sw & ~0x3800u) | ((uint16_t)(c->fpu_top & 7) << 11));
}

static inline void push_sf(CPU *c, extFloat80_t v) {
    c->fpu_top = (c->fpu_top - 1) & 7;
    c->st[c->fpu_top] = from_sf(v);
}

void x87_pop(CPU *c) {
    c->fpu_top = (c->fpu_top + 1) & 7;
}

void x87_push_f32(CPU *c, uint32_t bits) {
    float32_t f = { bits };
    sync_sf_mode(c);
    push_sf(c, f32_to_extF80(f));
}

void x87_push_f64(CPU *c, uint64_t bits) {
    float64_t f = { bits };
    sync_sf_mode(c);
    push_sf(c, f64_to_extF80(f));
}

void x87_push_f80(CPU *c, const uint8_t *p10) {
    extFloat80_t v;
    memcpy(&v.signif, p10, 8);
    memcpy(&v.signExp, p10 + 8, 2);
    push_sf(c, v);
}

void x87_push_i16(CPU *c, int16_t v) { sync_sf_mode(c); push_sf(c, i32_to_extF80((int32_t)v)); }
void x87_push_i32(CPU *c, int32_t v) { sync_sf_mode(c); push_sf(c, i32_to_extF80(v)); }
void x87_push_i64(CPU *c, int64_t v) { sync_sf_mode(c); push_sf(c, i64_to_extF80(v)); }

void x87_push_st(CPU *c, int idx) {
    ext80_t v = c->st[st_slot(c, idx)];
    c->fpu_top = (c->fpu_top - 1) & 7;
    c->st[c->fpu_top] = v;
}

void x87_push_zero(CPU *c) {
    extFloat80_t z = { 0, 0 };
    push_sf(c, z);
}

void x87_push_one(CPU *c) {
    extFloat80_t one = { .signExp = 0x3FFF, .signif = UINT64_C(0x8000000000000000) };
    push_sf(c, one);
}

uint32_t x87_st0_to_f32(CPU *c) {
    sync_sf_mode(c);
    return extF80_to_f32(to_sf(c->st[c->fpu_top])).v;
}

uint64_t x87_st0_to_f64(CPU *c) {
    sync_sf_mode(c);
    return extF80_to_f64(to_sf(c->st[c->fpu_top])).v;
}

void x87_st0_to_f80(CPU *c, uint8_t *p10) {
    ext80_t v = c->st[c->fpu_top];
    memcpy(p10, &v.signif, 8);
    memcpy(p10 + 8, &v.signExp, 2);
}

int16_t x87_st0_to_i16(CPU *c, int trunc) {
    sync_sf_mode(c);
    uint_fast8_t rm = trunc ? softfloat_round_minMag : softfloat_roundingMode;
    int32_t v = (int32_t)extF80_to_i32(to_sf(c->st[c->fpu_top]), rm, false);
    if (v < -32768 || v > 32767) return (int16_t)0x8000;
    return (int16_t)v;
}

int32_t x87_st0_to_i32(CPU *c, int trunc) {
    sync_sf_mode(c);
    uint_fast8_t rm = trunc ? softfloat_round_minMag : softfloat_roundingMode;
    return (int32_t)extF80_to_i32(to_sf(c->st[c->fpu_top]), rm, false);
}

int64_t x87_st0_to_i64(CPU *c, int trunc) {
    sync_sf_mode(c);
    uint_fast8_t rm = trunc ? softfloat_round_minMag : softfloat_roundingMode;
    return (int64_t)extF80_to_i64(to_sf(c->st[c->fpu_top]), rm, false);
}

void x87_fst_st(CPU *c, int idx, int pop) {
    c->st[st_slot(c, idx)] = c->st[c->fpu_top];
    if (pop) x87_pop(c);
}

void x87_fxch(CPU *c, int idx) {
    int s0 = c->fpu_top, si = st_slot(c, idx);
    ext80_t tmp = c->st[s0];
    c->st[s0] = c->st[si];
    c->st[si] = tmp;
}

void x87_add_st(CPU *c, int dst, int src, int pop) {
    sync_sf_mode(c);
    int d = st_slot(c, dst), s = st_slot(c, src);
    c->st[d] = from_sf(extF80_add(to_sf(c->st[d]), to_sf(c->st[s])));
    if (pop) x87_pop(c);
}

void x87_sub_st(CPU *c, int dst, int src, int rev, int pop) {
    sync_sf_mode(c);
    int d = st_slot(c, dst), s = st_slot(c, src);
    extFloat80_t a = to_sf(c->st[rev ? s : d]);
    extFloat80_t b = to_sf(c->st[rev ? d : s]);
    c->st[d] = from_sf(extF80_sub(a, b));
    if (pop) x87_pop(c);
}

void x87_mul_st(CPU *c, int dst, int src, int pop) {
    sync_sf_mode(c);
    int d = st_slot(c, dst), s = st_slot(c, src);
    c->st[d] = from_sf(extF80_mul(to_sf(c->st[d]), to_sf(c->st[s])));
    if (pop) x87_pop(c);
}

void x87_div_st(CPU *c, int dst, int src, int rev, int pop) {
    sync_sf_mode(c);
    int d = st_slot(c, dst), s = st_slot(c, src);
    extFloat80_t a = to_sf(c->st[rev ? s : d]);
    extFloat80_t b = to_sf(c->st[rev ? d : s]);
    c->st[d] = from_sf(extF80_div(a, b));
    if (pop) x87_pop(c);
}

void x87_add_f32(CPU *c, uint32_t bits) {
    sync_sf_mode(c);
    float32_t f = { bits };
    c->st[c->fpu_top] = from_sf(extF80_add(to_sf(c->st[c->fpu_top]), f32_to_extF80(f)));
}
void x87_add_f64(CPU *c, uint64_t bits) {
    sync_sf_mode(c);
    float64_t f = { bits };
    c->st[c->fpu_top] = from_sf(extF80_add(to_sf(c->st[c->fpu_top]), f64_to_extF80(f)));
}
void x87_sub_f32(CPU *c, uint32_t bits, int rev) {
    sync_sf_mode(c);
    float32_t f = { bits };
    extFloat80_t a = to_sf(c->st[c->fpu_top]), b = f32_to_extF80(f);
    c->st[c->fpu_top] = from_sf(rev ? extF80_sub(b, a) : extF80_sub(a, b));
}
void x87_sub_f64(CPU *c, uint64_t bits, int rev) {
    sync_sf_mode(c);
    float64_t f = { bits };
    extFloat80_t a = to_sf(c->st[c->fpu_top]), b = f64_to_extF80(f);
    c->st[c->fpu_top] = from_sf(rev ? extF80_sub(b, a) : extF80_sub(a, b));
}
void x87_mul_f32(CPU *c, uint32_t bits) {
    sync_sf_mode(c);
    float32_t f = { bits };
    c->st[c->fpu_top] = from_sf(extF80_mul(to_sf(c->st[c->fpu_top]), f32_to_extF80(f)));
}
void x87_mul_f64(CPU *c, uint64_t bits) {
    sync_sf_mode(c);
    float64_t f = { bits };
    c->st[c->fpu_top] = from_sf(extF80_mul(to_sf(c->st[c->fpu_top]), f64_to_extF80(f)));
}
void x87_div_f32(CPU *c, uint32_t bits, int rev) {
    sync_sf_mode(c);
    float32_t f = { bits };
    extFloat80_t a = to_sf(c->st[c->fpu_top]), b = f32_to_extF80(f);
    c->st[c->fpu_top] = from_sf(rev ? extF80_div(b, a) : extF80_div(a, b));
}
void x87_div_f64(CPU *c, uint64_t bits, int rev) {
    sync_sf_mode(c);
    float64_t f = { bits };
    extFloat80_t a = to_sf(c->st[c->fpu_top]), b = f64_to_extF80(f);
    c->st[c->fpu_top] = from_sf(rev ? extF80_div(b, a) : extF80_div(a, b));
}

void x87_fchs(CPU *c) { c->st[c->fpu_top].signExp ^= 0x8000u; }
void x87_fabs(CPU *c) { c->st[c->fpu_top].signExp &= 0x7FFFu; }
void x87_fsqrt(CPU *c) {
    sync_sf_mode(c);
    c->st[c->fpu_top] = from_sf(extF80_sqrt(to_sf(c->st[c->fpu_top])));
}
void x87_frndint(CPU *c) {
    sync_sf_mode(c);
    c->st[c->fpu_top] = from_sf(extF80_roundToInt(to_sf(c->st[c->fpu_top]), softfloat_roundingMode, false));
}

static inline void set_fcom_cc(CPU *c, extFloat80_t a, extFloat80_t b) {
    /* Clear C0(bit8), C2(bit10), C3(bit14) */
    c->fpu_sw &= ~0x4500u;
    if (extF80_eq(a, b)) {
        c->fpu_sw |= 0x4000u; /* C3=1 */
    } else if (extF80_lt(a, b)) {
        c->fpu_sw |= 0x0100u; /* C0=1 */
    } else if (extF80_lt(b, a)) {
        /* C0=0, C2=0, C3=0 */
    } else {
        c->fpu_sw |= 0x4500u; /* Unordered: C0=C2=C3=1 */
    }
}

void x87_fcom_st(CPU *c, int idx, int pop_cnt) {
    set_fcom_cc(c, to_sf(c->st[c->fpu_top]), to_sf(c->st[st_slot(c, idx)]));
    while (pop_cnt-- > 0) x87_pop(c);
}

void x87_fcom_f32(CPU *c, uint32_t bits, int pop_cnt) {
    float32_t f = { bits };
    set_fcom_cc(c, to_sf(c->st[c->fpu_top]), f32_to_extF80(f));
    while (pop_cnt-- > 0) x87_pop(c);
}

void x87_fcom_f64(CPU *c, uint64_t bits, int pop_cnt) {
    float64_t f = { bits };
    set_fcom_cc(c, to_sf(c->st[c->fpu_top]), f64_to_extF80(f));
    while (pop_cnt-- > 0) x87_pop(c);
}

void x87_fcomi_st(CPU *c, int idx, int pop) {
    extFloat80_t a = to_sf(c->st[c->fpu_top]);
    extFloat80_t b = to_sf(c->st[st_slot(c, idx)]);
    c->of = 0; c->sf = 0; c->af = 0;
    if (extF80_eq(a, b)) {
        c->zf = 1; c->pf = 0; c->cf = 0;
    } else if (extF80_lt(a, b)) {
        c->zf = 0; c->pf = 0; c->cf = 1;
    } else if (extF80_lt(b, a)) {
        c->zf = 0; c->pf = 0; c->cf = 0;
    } else {
        c->zf = 1; c->pf = 1; c->cf = 1;
    }
    if (pop) x87_pop(c);
}

void x87_ftst(CPU *c) {
    extFloat80_t z = { 0, 0 };
    set_fcom_cc(c, to_sf(c->st[c->fpu_top]), z);
}


#include <math.h>

static double st_to_double(const CPU *c, int idx) {
    float64_t f = extF80_to_f64(to_sf(c->st[st_slot(c, idx)]));
    double d;
    memcpy(&d, &f.v, 8);
    return d;
}

static ext80_t double_to_st(double d) {
    uint64_t bits;
    memcpy(&bits, &d, 8);
    float64_t f = { bits };
    return from_sf(f64_to_extF80(f));
}

void x87_fldpi(CPU *c)  { extFloat80_t v = { .signExp = 0x4000, .signif = UINT64_C(0xC90FDAA22168C235) }; push_sf(c, v); }
void x87_fldln2(CPU *c) { extFloat80_t v = { .signExp = 0x3FFE, .signif = UINT64_C(0xB17217F7D1CF79AC) }; push_sf(c, v); }
void x87_fldlg2(CPU *c) { extFloat80_t v = { .signExp = 0x3FFD, .signif = UINT64_C(0x9A209A84FBCFF799) }; push_sf(c, v); }
void x87_fldl2e(CPU *c) { extFloat80_t v = { .signExp = 0x3FFF, .signif = UINT64_C(0xB8AA3B295C17F0BC) }; push_sf(c, v); }
void x87_fldl2t(CPU *c) { extFloat80_t v = { .signExp = 0x4000, .signif = UINT64_C(0xD49A784BCD1B8AFE) }; push_sf(c, v); }

void x87_fyl2x(CPU *c) {
    double x = st_to_double(c, 0);
    double y = st_to_double(c, 1);
    c->st[st_slot(c, 1)] = double_to_st(y * log2(x));
    x87_pop(c);
}

void x87_fyl2xp1(CPU *c) {
    double x = st_to_double(c, 0);
    double y = st_to_double(c, 1);
    c->st[st_slot(c, 1)] = double_to_st(y * log2(x + 1.0));
    x87_pop(c);
}

void x87_f2xm1(CPU *c) {
    double x = st_to_double(c, 0);
    c->st[c->fpu_top] = double_to_st(exp2(x) - 1.0);
}

void x87_fscale(CPU *c) {
    double x = st_to_double(c, 0);
    double y = st_to_double(c, 1);
    c->st[c->fpu_top] = double_to_st(ldexp(x, (int)trunc(y)));
}

void x87_fprem(CPU *c, int ieee) {
    double a = st_to_double(c, 0);
    double b = st_to_double(c, 1);
    double r = ieee ? remainder(a, b) : fmod(a, b);
    c->st[c->fpu_top] = double_to_st(r);
    c->fpu_sw &= ~0x0400u; /* C2 = 0 (reduction complete) */
}

void x87_fsin(CPU *c) { c->st[c->fpu_top] = double_to_st(sin(st_to_double(c, 0))); }
void x87_fcos(CPU *c) { c->st[c->fpu_top] = double_to_st(cos(st_to_double(c, 0))); }
void x87_fsincos(CPU *c) {
    double x = st_to_double(c, 0);
    c->st[c->fpu_top] = double_to_st(sin(x));
    c->fpu_top = (c->fpu_top - 1) & 7;
    c->st[c->fpu_top] = double_to_st(cos(x));
}
void x87_fptan(CPU *c) {
    double x = st_to_double(c, 0);
    c->st[c->fpu_top] = double_to_st(tan(x));
    x87_push_one(c);
}
void x87_fpatan(CPU *c) {
    double x = st_to_double(c, 0);
    double y = st_to_double(c, 1);
    c->st[st_slot(c, 1)] = double_to_st(atan2(y, x));
    x87_pop(c);
}

void x87_fxam(CPU *c) {
    double x = st_to_double(c, 0);
    c->fpu_sw &= ~0x4700u;
    if (c->st[c->fpu_top].signExp & 0x8000u) c->fpu_sw |= 0x0200u; /* C1 = sign */
    if (isnan(x)) c->fpu_sw |= 0x0100u;        /* C0=1 */
    else if (isinf(x)) c->fpu_sw |= 0x0500u;   /* C0=1,C2=1 */
    else if (x == 0.0) c->fpu_sw |= 0x4000u;   /* C3=1 */
    else c->fpu_sw |= 0x0400u;                 /* Normal: C2=1 */
}

void x87_fcmov(CPU *c, int idx, int cond) {
    if (cond) c->st[c->fpu_top] = c->st[st_slot(c, idx)];
}

void x87_fnstenv(CPU *c, uint8_t *p28) {
    memset(p28, 0, 28);
    uint16_t sw = x87_get_sw(c);
    memcpy(p28 + 0, &c->fpu_cw, 2);
    memcpy(p28 + 4, &sw, 2);
    memcpy(p28 + 8, &c->fpu_tw, 2);
}

void x87_fldenv(CPU *c, const uint8_t *p28) {
    uint16_t cw, sw, tw;
    memcpy(&cw, p28 + 0, 2);
    memcpy(&sw, p28 + 4, 2);
    memcpy(&tw, p28 + 8, 2);
    x87_apply_cw(c, cw);
    c->fpu_sw = sw;
    c->fpu_tw = tw;
    c->fpu_top = (sw >> 11) & 7;
}

void x87_fnsave(CPU *c, uint8_t *p108) {
    x87_fnstenv(c, p108);
    for (int i = 0; i < 8; i++) {
        ext80_t v = c->st[st_slot(c, i)];
        memcpy(p108 + 28 + i * 10, &v.signif, 8);
        memcpy(p108 + 28 + i * 10 + 8, &v.signExp, 2);
    }
    x87_init(c);
}

void x87_frstor(CPU *c, const uint8_t *p108) {
    x87_fldenv(c, p108);
    for (int i = 0; i < 8; i++) {
        ext80_t v;
        memcpy(&v.signif, p108 + 28 + i * 10, 8);
        memcpy(&v.signExp, p108 + 28 + i * 10 + 8, 2);
        c->st[st_slot(c, i)] = v;
    }
}
