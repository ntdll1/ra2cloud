#ifndef RA2_X87_FPU_H
#define RA2_X87_FPU_H

#include "cpu_state.h"

void x87_init(CPU *c);
void x87_apply_cw(CPU *c, uint16_t cw);
uint16_t x87_get_sw(const CPU *c);

/* Stack push / pop / access */
void x87_push_f32(CPU *c, uint32_t bits);
void x87_push_f64(CPU *c, uint64_t bits);
void x87_push_f80(CPU *c, const uint8_t *p10);
void x87_push_i16(CPU *c, int16_t v);
void x87_push_i32(CPU *c, int32_t v);
void x87_push_i64(CPU *c, int64_t v);
void x87_push_st(CPU *c, int idx);
void x87_push_zero(CPU *c);
void x87_push_one(CPU *c);

uint32_t x87_st0_to_f32(CPU *c);
uint64_t x87_st0_to_f64(CPU *c);
void     x87_st0_to_f80(CPU *c, uint8_t *p10);
int16_t  x87_st0_to_i16(CPU *c, int trunc);
int32_t  x87_st0_to_i32(CPU *c, int trunc);
int64_t  x87_st0_to_i64(CPU *c, int trunc);
void     x87_pop(CPU *c);
void     x87_fst_st(CPU *c, int idx, int pop);
void     x87_fxch(CPU *c, int idx);

/* Binary arithmetic */
void x87_add_st(CPU *c, int dst, int src, int pop);
void x87_sub_st(CPU *c, int dst, int src, int rev, int pop);
void x87_mul_st(CPU *c, int dst, int src, int pop);
void x87_div_st(CPU *c, int dst, int src, int rev, int pop);

void x87_add_f32(CPU *c, uint32_t bits);
void x87_add_f64(CPU *c, uint64_t bits);
void x87_sub_f32(CPU *c, uint32_t bits, int rev);
void x87_sub_f64(CPU *c, uint64_t bits, int rev);
void x87_mul_f32(CPU *c, uint32_t bits);
void x87_mul_f64(CPU *c, uint64_t bits);
void x87_div_f32(CPU *c, uint32_t bits, int rev);
void x87_div_f64(CPU *c, uint64_t bits, int rev);

/* Unary */
void x87_fchs(CPU *c);
void x87_fabs(CPU *c);
void x87_fsqrt(CPU *c);
void x87_frndint(CPU *c);

/* Comparisons */
void x87_fcom_st(CPU *c, int idx, int pop_cnt);
void x87_fcom_f32(CPU *c, uint32_t bits, int pop_cnt);
void x87_fcom_f64(CPU *c, uint64_t bits, int pop_cnt);
void x87_fcomi_st(CPU *c, int idx, int pop);
void x87_ftst(CPU *c);


/* Transcendentals, constants, misc */
void x87_fldpi(CPU *c);
void x87_fldln2(CPU *c);
void x87_fldlg2(CPU *c);
void x87_fldl2e(CPU *c);
void x87_fldl2t(CPU *c);
void x87_fyl2x(CPU *c);
void x87_fyl2xp1(CPU *c);
void x87_f2xm1(CPU *c);
void x87_fscale(CPU *c);
void x87_fprem(CPU *c, int ieee);
void x87_fsin(CPU *c);
void x87_fcos(CPU *c);
void x87_fsincos(CPU *c);
void x87_fptan(CPU *c);
void x87_fpatan(CPU *c);
void x87_fxam(CPU *c);
void x87_fcmov(CPU *c, int idx, int cond);
void x87_fnstenv(CPU *c, uint8_t *p28);
void x87_fldenv(CPU *c, const uint8_t *p28);
void x87_fnsave(CPU *c, uint8_t *p108);
void x87_frstor(CPU *c, const uint8_t *p108);

#endif /* RA2_X87_FPU_H */
