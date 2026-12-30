#!/usr/bin/env python3
"""
Phase 2 Milestone 1: x86-32 -> C11 Static Lifter v1.
Lifts all discovered functions from baked gamemd_baked.bin + htesport_baked.bin
into sharded C11 compilation units + generated dispatch_table.c.
"""
import argparse
import json
import os
import sys
import time
from collections import Counter, deque
from capstone import Cs, CS_ARCH_X86, CS_MODE_32
from capstone.x86 import (
    X86_OP_REG, X86_OP_IMM, X86_OP_MEM,
    X86_REG_EAX, X86_REG_ECX, X86_REG_EDX, X86_REG_EBX,
    X86_REG_ESP, X86_REG_EBP, X86_REG_ESI, X86_REG_EDI,
    X86_REG_AX, X86_REG_CX, X86_REG_DX, X86_REG_BX,
    X86_REG_SP, X86_REG_BP, X86_REG_SI, X86_REG_DI,
    X86_REG_AL, X86_REG_CL, X86_REG_DL, X86_REG_BL,
    X86_REG_AH, X86_REG_CH, X86_REG_DH, X86_REG_BH,
    X86_REG_CS, X86_REG_DS, X86_REG_ES, X86_REG_SS, X86_REG_FS,
    X86_REG_ST0, X86_REG_ST1, X86_REG_ST2, X86_REG_ST3,
    X86_REG_ST4, X86_REG_ST5, X86_REG_ST6, X86_REG_ST7,
    X86_REG_XMM0, X86_REG_XMM1, X86_REG_XMM2, X86_REG_XMM3,
    X86_REG_XMM4, X86_REG_XMM5, X86_REG_XMM6, X86_REG_XMM7,
)

_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
BAKED_DIR = os.environ.get('RA2_BAKED_DIR', os.path.join(_ROOT, 'baked'))
OUT_DIR = os.environ.get('RA2_LIFTED_DIR', os.path.join(_ROOT, 'lifted'))

REG32 = {
    X86_REG_EAX: 'c->eax', X86_REG_ECX: 'c->ecx', X86_REG_EDX: 'c->edx', X86_REG_EBX: 'c->ebx',
    X86_REG_ESP: 'c->esp', X86_REG_EBP: 'c->ebp', X86_REG_ESI: 'c->esi', X86_REG_EDI: 'c->edi',
}
REG16 = {
    X86_REG_AX: ('reg_ax(c)', 'set_ax'), X86_REG_CX: ('reg_cx(c)', 'set_cx'),
    X86_REG_DX: ('reg_dx(c)', 'set_dx'), X86_REG_BX: ('reg_bx(c)', 'set_bx'),
    X86_REG_SP: ('reg_sp(c)', 'set_sp'), X86_REG_BP: ('reg_bp(c)', 'set_bp'),
    X86_REG_SI: ('reg_si(c)', 'set_si'), X86_REG_DI: ('reg_di(c)', 'set_di'),
}
REG8 = {
    X86_REG_AL: ('reg_al(c)', 'set_al'), X86_REG_CL: ('reg_cl(c)', 'set_cl'),
    X86_REG_DL: ('reg_dl(c)', 'set_dl'), X86_REG_BL: ('reg_bl(c)', 'set_bl'),
    X86_REG_AH: ('reg_ah(c)', 'set_ah'), X86_REG_CH: ('reg_ch(c)', 'set_ch'),
    X86_REG_DH: ('reg_dh(c)', 'set_dh'), X86_REG_BH: ('reg_bh(c)', 'set_bh'),
}
ST_REGS = {
    X86_REG_ST0: 0, X86_REG_ST1: 1, X86_REG_ST2: 2, X86_REG_ST3: 3,
    X86_REG_ST4: 4, X86_REG_ST5: 5, X86_REG_ST6: 6, X86_REG_ST7: 7,
}
XMM_REGS = {
    X86_REG_XMM0: 0, X86_REG_XMM1: 1, X86_REG_XMM2: 2, X86_REG_XMM3: 3,
    X86_REG_XMM4: 4, X86_REG_XMM5: 5, X86_REG_XMM6: 6, X86_REG_XMM7: 7,
}

JCC_COND = {
    'je': 'c->zf', 'jz': 'c->zf',
    'jne': '!c->zf', 'jnz': '!c->zf',
    'jb': 'c->cf', 'jc': 'c->cf', 'jnae': 'c->cf',
    'jae': '!c->cf', 'jnb': '!c->cf', 'jnc': '!c->cf',
    'jbe': '(c->cf || c->zf)', 'jna': '(c->cf || c->zf)',
    'ja': '(!c->cf && !c->zf)', 'jnbe': '(!c->cf && !c->zf)',
    'js': 'c->sf', 'jns': '!c->sf',
    'jo': 'c->of', 'jno': '!c->of',
    'jp': 'c->pf', 'jpe': 'c->pf', 'jnp': '!c->pf', 'jpo': '!c->pf',
    'jl': '(c->sf != c->of)', 'jnge': '(c->sf != c->of)',
    'jge': '(c->sf == c->of)', 'jnl': '(c->sf == c->of)',
    'jle': '(c->zf || (c->sf != c->of))', 'jng': '(c->zf || (c->sf != c->of))',
    'jg': '(!c->zf && (c->sf == c->of))', 'jnle': '(!c->zf && (c->sf == c->of))',
}

SETCC_COND = {k.replace('j', 'set', 1): v for k, v in JCC_COND.items()}
CMOVCC_COND = {k.replace('j', 'cmov', 1): v for k, v in JCC_COND.items()}

SZ_TYPE = {1: 'uint8_t', 2: 'uint16_t', 4: 'uint32_t'}
SZ_BITS = {1: '8', 2: '16', 4: '32'}


FLAT_SEGS = {0, X86_REG_CS, X86_REG_DS, X86_REG_ES, X86_REG_SS}


def fmt_ea(op):
    m = op.mem
    parts = []
    if m.segment == X86_REG_FS:
        parts.append('c->fs_base')
    elif m.segment not in FLAT_SEGS:
        return None
    if m.base != 0:
        if m.base not in REG32:
            return None
        parts.append(REG32[m.base])
    if m.index != 0:
        if m.index not in REG32:
            return None
        if m.scale == 1:
            parts.append(REG32[m.index])
        else:
            parts.append(f'({REG32[m.index]} * {m.scale}u)')
    if m.disp != 0 or not parts:
        parts.append(f'0x{m.disp & 0xFFFFFFFF:x}u')
    return '(uint32_t)(' + ' + '.join(parts) + ')'


def read_op(op, force_sz=None):
    if op.type == X86_OP_REG:
        if op.reg in REG32:
            return REG32[op.reg], 4
        if op.reg in REG16:
            return REG16[op.reg][0], 2
        if op.reg in REG8:
            return REG8[op.reg][0], 1
        return None, 0
    if op.type == X86_OP_IMM:
        sz = force_sz if force_sz else op.size
        mask = (1 << (sz * 8)) - 1
        return f'0x{op.imm & mask:x}u', sz
    if op.type == X86_OP_MEM:
        ea = fmt_ea(op)
        if ea is None:
            return None, 0
        sz = force_sz if force_sz else op.size
        if sz == 4:
            return f'mem_r32(c, {ea})', 4
        if sz == 2:
            return f'mem_r16(c, {ea})', 2
        if sz == 1:
            return f'mem_r8(c, {ea})', 1
    return None, 0


def write_op(op, val_expr, ea_var=None):
    if op.type == X86_OP_REG:
        if op.reg in REG32:
            return f'{REG32[op.reg]} = (uint32_t)({val_expr});'
        if op.reg in REG16:
            return f'{REG16[op.reg][1]}(c, (uint16_t)({val_expr}));'
        if op.reg in REG8:
            return f'{REG8[op.reg][1]}(c, (uint8_t)({val_expr}));'
        return None
    if op.type == X86_OP_MEM:
        ea = ea_var if ea_var else fmt_ea(op)
        if ea is None:
            return None
        if op.size == 4:
            return f'mem_w32(c, {ea}, (uint32_t)({val_expr}));'
        if op.size == 2:
            return f'mem_w16(c, {ea}, (uint16_t)({val_expr}));'
        if op.size == 1:
            return f'mem_w8(c, {ea}, (uint8_t)({val_expr}));'
    return None


def read_mem_with_ea(op):
    """Returns (ea_expr, sz) for a memory op, or (None, 0)."""
    if op.type != X86_OP_MEM:
        return None, 0
    ea = fmt_ea(op)
    if ea is None:
        return None, 0
    return ea, op.size


def get_st_idx(op):
    if op.type == X86_OP_REG and op.reg in ST_REGS:
        return ST_REGS[op.reg]
    return None


class Lifter:
    def __init__(self):
        self.man = json.load(open(os.path.join(BAKED_DIR, 'manifest.json')))
        self.images = {}
        self.exec_ranges = []
        self.iat_map = {}
        for mod_name, info in self.man['modules'].items():
            ib = int(info['image_base'], 16)
            raw = open(os.path.join(BAKED_DIR, info['file']), 'rb').read()
            self.images[mod_name] = (ib, raw)
            for slot in info['iat']:
                self.iat_map[slot['va']] = (slot['dll'], slot['symbol'])
            for s in info['sections']:
                if s['name'] in ('.text', '.p_text') and s['rsize'] > 0:
                    self.exec_ranges.append((s['va'], s['va'] + s['rsize']))
        self.md = Cs(CS_ARCH_X86, CS_MODE_32)
        self.md.detail = True
        self.stats = {'lifted': 0, 'cold': 0}
        self.cold_mnemonics = Counter()

    def in_exec(self, va):
        for lo, hi in self.exec_ranges:
            if lo <= va < hi:
                return True
        return False

    def get_slice(self, va, n):
        for ib, raw in self.images.values():
            if ib <= va < ib + len(raw):
                return raw[va - ib:va - ib + n]
        return b''

    def collect_function_blocks(self, entry_va, max_insns=4000):
        """Two-pass intra-procedural CFG collection so mid-block targets get proper labels."""
        insn_map = {}
        leaders = {entry_va}
        work = deque([entry_va])
        while work and len(insn_map) < max_insns:
            bva = work.popleft()
            if bva in insn_map or not self.in_exec(bva):
                continue
            cur = bva
            while len(insn_map) < max_insns:
                buf = self.get_slice(cur, 512)
                if not buf:
                    break
                progressed = False
                ended = False
                for insn in self.md.disasm(buf, cur):
                    if insn.address in insn_map:
                        ended = True
                        break
                    insn_map[insn.address] = insn
                    progressed = True
                    cur = insn.address + insn.size
                    mn = insn.mnemonic
                    if mn.startswith('notrack '):
                        mn = mn[8:]
                    if mn in ('ret', 'retn', 'retf', 'int3', 'ud2', 'hlt'):
                        ended = True
                        break
                    if mn == 'jmp':
                        op = insn.operands[0] if insn.operands else None
                        if op and op.type == X86_OP_IMM:
                            tgt = op.imm & 0xFFFFFFFF
                            if self.in_exec(tgt) and abs(tgt - entry_va) < 0x10000:
                                leaders.add(tgt)
                                if tgt not in insn_map:
                                    work.append(tgt)
                        ended = True
                        break
                    if mn in JCC_COND or mn in ('jecxz', 'jcxz', 'loop', 'loope', 'loopz', 'loopne', 'loopnz'):
                        op = insn.operands[0] if insn.operands else None
                        if op and op.type == X86_OP_IMM:
                            tgt = op.imm & 0xFFFFFFFF
                            if self.in_exec(tgt) and abs(tgt - entry_va) < 0x10000:
                                leaders.add(tgt)
                                if tgt not in insn_map:
                                    work.append(tgt)
                        nxt = insn.address + insn.size
                        if self.in_exec(nxt):
                            leaders.add(nxt)
                            if nxt not in insn_map:
                                work.append(nxt)
                        ended = True
                        break
                    if len(insn_map) >= max_insns:
                        ended = True
                        break
                if ended or not progressed:
                    break

        if entry_va not in insn_map:
            return {}

        # Pass 2: build basic blocks starting at each valid leader
        valid_leaders = {l for l in leaders if l in insn_map}
        blocks = {}
        for lva in valid_leaders:
            blk = []
            cur = lva
            while cur in insn_map:
                if cur != lva and cur in valid_leaders:
                    break
                insn = insn_map[cur]
                blk.append(insn)
                mn = insn.mnemonic
                if mn.startswith('notrack '):
                    mn = mn[8:]
                if mn in ('ret', 'retn', 'retf', 'int3', 'ud2', 'hlt', 'jmp') or                    mn in JCC_COND or mn in ('jecxz', 'jcxz', 'loop', 'loope', 'loopz', 'loopne', 'loopnz'):
                    break
                cur = insn.address + insn.size
            if blk:
                blocks[lva] = blk
        return blocks

    def lift_x87(self, mn, ops):
        """Returns C line (without leading indent) or None if not handled."""
        if mn in ('wait', 'fwait', 'fnop', 'fnclex', 'fclex'):
            return '/* ' + mn + ' */'
        if mn in ('fninit', 'finit'):
            return 'x87_init(c);'
        if mn == 'ffree':
            return '/* ffree */'
        if mn in ('fnstcw', 'fstcw') and len(ops) == 1:
            w = write_op(ops[0], 'c->fpu_cw')
            return w
        if mn == 'fldcw' and len(ops) == 1:
            src, sz = read_op(ops[0], 2)
            if src:
                return f'x87_apply_cw(c, (uint16_t)({src}));'
        if mn in ('fnstsw', 'fstsw') and len(ops) == 1:
            w = write_op(ops[0], 'x87_get_sw(c)')
            return w
        if mn == 'fldz':
            return 'x87_push_zero(c);'
        if mn == 'fld1':
            return 'x87_push_one(c);'
        if mn == 'fchs':
            return 'x87_fchs(c);'
        if mn == 'fabs':
            return 'x87_fabs(c);'
        if mn == 'fsqrt':
            return 'x87_fsqrt(c);'
        if mn == 'frndint':
            return 'x87_frndint(c);'
        if mn == 'ftst':
            return 'x87_ftst(c);'
        if mn == 'fxch':
            # Capstone 5 reports fxch st(i) as two operands (st(0), st(i)).
            idx = 1
            if len(ops) == 1:
                idx = get_st_idx(ops[0])
            elif len(ops) == 2:
                a, b = get_st_idx(ops[0]), get_st_idx(ops[1])
                if a is None or b is None or (a != 0 and b != 0):
                    return None
                idx = b if a == 0 else a
            elif len(ops) != 0:
                return None
            if idx is None:
                return None
            return f'x87_fxch(c, {idx});'

        # fld
        if mn == 'fld' and len(ops) == 1:
            st = get_st_idx(ops[0])
            if st is not None:
                return f'x87_push_st(c, {st});'
            ea, sz = read_mem_with_ea(ops[0])
            if ea:
                if sz == 4:
                    return f'x87_push_f32(c, mem_r32(c, {ea}));'
                if sz == 8:
                    return f'x87_push_f64(c, mem_r64(c, {ea}));'
                if sz == 10:
                    return f'x87_push_f80(c, c->mem + {ea});'

        # fild
        if mn == 'fild' and len(ops) == 1:
            ea, sz = read_mem_with_ea(ops[0])
            if ea:
                if sz == 2:
                    return f'x87_push_i16(c, (int16_t)mem_r16(c, {ea}));'
                if sz == 4:
                    return f'x87_push_i32(c, (int32_t)mem_r32(c, {ea}));'
                if sz == 8:
                    return f'x87_push_i64(c, (int64_t)mem_r64(c, {ea}));'

        # fst / fstp
        if mn in ('fst', 'fstp') and len(ops) == 1:
            pop = 1 if mn == 'fstp' else 0
            st = get_st_idx(ops[0])
            if st is not None:
                return f'x87_fst_st(c, {st}, {pop});'
            ea, sz = read_mem_with_ea(ops[0])
            if ea:
                pop_s = ' x87_pop(c);' if pop else ''
                if sz == 4:
                    return f'mem_w32(c, {ea}, x87_st0_to_f32(c));{pop_s}'
                if sz == 8:
                    return f'mem_w64(c, {ea}, x87_st0_to_f64(c));{pop_s}'
                if sz == 10:
                    return f'x87_st0_to_f80(c, c->mem + {ea});{pop_s}'

        # fist / fistp / fisttp
        if mn in ('fist', 'fistp', 'fisttp') and len(ops) == 1:
            pop = 1 if mn in ('fistp', 'fisttp') else 0
            trunc = 1 if mn == 'fisttp' else 0
            ea, sz = read_mem_with_ea(ops[0])
            if ea:
                pop_s = ' x87_pop(c);' if pop else ''
                if sz == 2:
                    return f'mem_w16(c, {ea}, (uint16_t)x87_st0_to_i16(c, {trunc}));{pop_s}'
                if sz == 4:
                    return f'mem_w32(c, {ea}, (uint32_t)x87_st0_to_i32(c, {trunc}));{pop_s}'
                if sz == 8:
                    return f'mem_w64(c, {ea}, (uint64_t)x87_st0_to_i64(c, {trunc}));{pop_s}'

        # Binary arithmetic: fadd/faddp, fmul/fmulp, fsub/fsubp/fsubr/fsubrp, fdiv/fdivp/fdivr/fdivrp
        if mn in ('fadd', 'faddp', 'fmul', 'fmulp', 'fsub', 'fsubp', 'fsubr', 'fsubrp', 'fdiv', 'fdivp', 'fdivr', 'fdivrp'):
            pop = 1 if mn.endswith('p') else 0
            base = mn[:-1] if pop else mn
            rev = 1 if base.endswith('r') else 0
            op_kind = base[:-1] if rev else base  # fadd, fmul, fsub, fdiv
            fn_stem = {'fadd': 'add', 'fmul': 'mul', 'fsub': 'sub', 'fdiv': 'div'}[op_kind]

            if len(ops) == 0:
                dst, src = 1, 0
                if fn_stem in ('sub', 'div'):
                    return f'x87_{fn_stem}_st(c, {dst}, {src}, {rev}, {pop});'
                return f'x87_{fn_stem}_st(c, {dst}, {src}, {pop});'
            if len(ops) == 1:
                st = get_st_idx(ops[0])
                if st is not None:
                    dst, src = (st, 0) if pop else (0, st)
                    if fn_stem in ('sub', 'div'):
                        return f'x87_{fn_stem}_st(c, {dst}, {src}, {rev}, {pop});'
                    return f'x87_{fn_stem}_st(c, {dst}, {src}, {pop});'
                ea, sz = read_mem_with_ea(ops[0])
                if ea and not pop:
                    if sz == 4:
                        if fn_stem in ('sub', 'div'):
                            return f'x87_{fn_stem}_f32(c, mem_r32(c, {ea}), {rev});'
                        return f'x87_{fn_stem}_f32(c, mem_r32(c, {ea}));'
                    if sz == 8:
                        if fn_stem in ('sub', 'div'):
                            return f'x87_{fn_stem}_f64(c, mem_r64(c, {ea}), {rev});'
                        return f'x87_{fn_stem}_f64(c, mem_r64(c, {ea}));'
            if len(ops) == 2:
                d = get_st_idx(ops[0])
                s = get_st_idx(ops[1])
                if d is not None and s is not None:
                    if fn_stem in ('sub', 'div'):
                        return f'x87_{fn_stem}_st(c, {d}, {s}, {rev}, {pop});'
                    return f'x87_{fn_stem}_st(c, {d}, {s}, {pop});'

        # Integer binary arithmetic: fiadd, fimul, fisub, fisubr, fidiv, fidivr
        if mn in ('fiadd', 'fimul', 'fisub', 'fisubr', 'fidiv', 'fidivr') and len(ops) == 1:
            ea, sz = read_mem_with_ea(ops[0])
            if ea and sz in (2, 4):
                push_call = f'x87_push_i16(c, (int16_t)mem_r16(c, {ea}));' if sz == 2 else f'x87_push_i32(c, (int32_t)mem_r32(c, {ea}));'
                # After push, old st(0) is st(1), pushed int is st(0)
                if mn == 'fiadd':
                    return f'{{ {push_call} x87_add_st(c, 1, 0, 1); }}'
                if mn == 'fimul':
                    return f'{{ {push_call} x87_mul_st(c, 1, 0, 1); }}'
                if mn == 'fisub':
                    return f'{{ {push_call} x87_sub_st(c, 1, 0, 0, 1); }}'
                if mn == 'fisubr':
                    return f'{{ {push_call} x87_sub_st(c, 1, 0, 1, 1); }}'
                if mn == 'fidiv':
                    return f'{{ {push_call} x87_div_st(c, 1, 0, 0, 1); }}'
                if mn == 'fidivr':
                    return f'{{ {push_call} x87_div_st(c, 1, 0, 1, 1); }}'

        # Comparisons: fcom/fcomp/fcompp/fucom/fucomp/fucompp
        if mn in ('fcom', 'fcomp', 'fcompp', 'fucom', 'fucomp', 'fucompp'):
            pop_cnt = 2 if mn.endswith('pp') else (1 if mn.endswith('p') else 0)
            if len(ops) == 0:
                return f'x87_fcom_st(c, 1, {pop_cnt});'
            if len(ops) == 1:
                st = get_st_idx(ops[0])
                if st is not None:
                    return f'x87_fcom_st(c, {st}, {pop_cnt});'
                ea, sz = read_mem_with_ea(ops[0])
                if ea:
                    if sz == 4:
                        return f'x87_fcom_f32(c, mem_r32(c, {ea}), {pop_cnt});'
                    if sz == 8:
                        return f'x87_fcom_f64(c, mem_r64(c, {ea}), {pop_cnt});'

        if mn in ('ficom', 'ficomp') and len(ops) == 1:
            pop_cnt = 2 if mn == 'ficomp' else 1
            ea, sz = read_mem_with_ea(ops[0])
            if ea and sz in (2, 4):
                push_call = f'x87_push_i16(c, (int16_t)mem_r16(c, {ea}));' if sz == 2 else f'x87_push_i32(c, (int32_t)mem_r32(c, {ea}));'
                # push int -> st(0)=int, st(1)=old st(0); compare st(1) vs st(0) -> fxch then fcom st(1)
                if pop_cnt == 1:
                    # Plain ficom must keep the original st(0): swap it back before dropping the int.
                    return f'{{ {push_call} x87_fxch(c, 1); x87_fcom_st(c, 1, 0); x87_fxch(c, 1); x87_pop(c); }}'
                return f'{{ {push_call} x87_fxch(c, 1); x87_fcom_st(c, 1, {pop_cnt}); }}'


        if mn == 'fldpi':  return 'x87_fldpi(c);'
        if mn == 'fldln2': return 'x87_fldln2(c);'
        if mn == 'fldlg2': return 'x87_fldlg2(c);'
        if mn == 'fldl2e': return 'x87_fldl2e(c);'
        if mn == 'fldl2t': return 'x87_fldl2t(c);'
        if mn == 'fyl2x':   return 'x87_fyl2x(c);'
        if mn == 'fyl2xp1': return 'x87_fyl2xp1(c);'
        if mn == 'f2xm1':   return 'x87_f2xm1(c);'
        if mn == 'fscale':  return 'x87_fscale(c);'
        if mn == 'fprem':   return 'x87_fprem(c, 0);'
        if mn == 'fprem1':  return 'x87_fprem(c, 1);'
        if mn == 'fsin':    return 'x87_fsin(c);'
        if mn == 'fcos':    return 'x87_fcos(c);'
        if mn == 'fsincos': return 'x87_fsincos(c);'
        if mn == 'fptan':   return 'x87_fptan(c);'
        if mn == 'fpatan':  return 'x87_fpatan(c);'
        if mn == 'fxam':    return 'x87_fxam(c);'
        if mn in ('fcompi', 'fucompi'):
            idx = 1
            if len(ops) == 1: idx = get_st_idx(ops[0])
            elif len(ops) == 2: idx = get_st_idx(ops[1])
            if idx is not None: return f'x87_fcomi_st(c, {idx}, 1);'
        fcmov_map = {
            'fcmovb': 'c->cf', 'fcmove': 'c->zf', 'fcmovbe': '(c->cf || c->zf)', 'fcmovu': 'c->pf',
            'fcmovnb': '!c->cf', 'fcmovne': '!c->zf', 'fcmovnbe': '(!c->cf && !c->zf)', 'fcmovnu': '!c->pf',
        }
        if mn in fcmov_map and len(ops) == 2:
            idx = get_st_idx(ops[1])
            if idx is not None:
                return f'x87_fcmov(c, {idx}, {fcmov_map[mn]});'
        if mn in ('fnstenv', 'fstenv') and len(ops) == 1:
            ea, _ = read_mem_with_ea(ops[0])
            if ea: return f'x87_fnstenv(c, c->mem + {ea});'
        if mn == 'fldenv' and len(ops) == 1:
            ea, _ = read_mem_with_ea(ops[0])
            if ea: return f'x87_fldenv(c, c->mem + {ea});'
        if mn in ('fnsave', 'fsave') and len(ops) == 1:
            ea, _ = read_mem_with_ea(ops[0])
            if ea: return f'x87_fnsave(c, c->mem + {ea});'
        if mn == 'frstor' and len(ops) == 1:
            ea, _ = read_mem_with_ea(ops[0])
            if ea: return f'x87_frstor(c, c->mem + {ea});'

        if mn in ('fcomi', 'fcomip', 'fucomi', 'fucomip'):
            pop = 1 if mn.endswith('p') else 0
            idx = 1
            if len(ops) == 1:
                idx = get_st_idx(ops[0])
            elif len(ops) == 2:
                idx = get_st_idx(ops[1])
            if idx is not None:
                return f'x87_fcomi_st(c, {idx}, {pop});'

        return None


    def lift_sse(self, mn, ops):
        """Lift common SSE/SSE2 instructions (used by HTEsport.dll) using c->xmm[8][2]."""
        def xmm_id(op):
            return XMM_REGS.get(op.reg) if op.type == X86_OP_REG else None

        if len(ops) != 2:
            return None
        d, s = ops[0], ops[1]
        dx, sx = xmm_id(d), xmm_id(s)

        # movd
        if mn == 'movd':
            if dx is not None:
                src, _ = read_op(s, force_sz=4)
                if src:
                    return f'c->xmm[{dx}][0] = (uint64_t)(uint32_t)({src}); c->xmm[{dx}][1] = 0;'
            if sx is not None:
                w = write_op(d, f'(uint32_t)c->xmm[{sx}][0]')
                if w:
                    return w
            return None

        # movq
        if mn == 'movq':
            if dx is not None:
                if sx is not None:
                    return f'c->xmm[{dx}][0] = c->xmm[{sx}][0]; c->xmm[{dx}][1] = 0;'
                if s.type == X86_OP_MEM:
                    return f'c->xmm[{dx}][0] = mem_r64(c, {fmt_ea(s)}); c->xmm[{dx}][1] = 0;'
            if sx is not None and d.type == X86_OP_MEM:
                return f'mem_w64(c, {fmt_ea(d)}, c->xmm[{sx}][0]);'
            return None

        # movsd
        if mn == 'movsd':
            if dx is not None:
                if sx is not None:
                    return f'c->xmm[{dx}][0] = c->xmm[{sx}][0];'
                if s.type == X86_OP_MEM:
                    return f'c->xmm[{dx}][0] = mem_r64(c, {fmt_ea(s)}); c->xmm[{dx}][1] = 0;'
            if sx is not None and d.type == X86_OP_MEM:
                return f'mem_w64(c, {fmt_ea(d)}, c->xmm[{sx}][0]);'
            return None

        # movss
        if mn == 'movss':
            if dx is not None:
                if sx is not None:
                    return f'c->xmm[{dx}][0] = (c->xmm[{dx}][0] & 0xFFFFFFFF00000000ull) | (c->xmm[{sx}][0] & 0xFFFFFFFFull);'
                if s.type == X86_OP_MEM:
                    return f'c->xmm[{dx}][0] = (uint64_t)mem_r32(c, {fmt_ea(s)}); c->xmm[{dx}][1] = 0;'
            if sx is not None and d.type == X86_OP_MEM:
                return f'mem_w32(c, {fmt_ea(d)}, (uint32_t)c->xmm[{sx}][0]);'
            return None

        # movlpd / movlps
        if mn in ('movlpd', 'movlps'):
            if dx is not None and s.type == X86_OP_MEM:
                return f'c->xmm[{dx}][0] = mem_r64(c, {fmt_ea(s)});'
            if sx is not None and d.type == X86_OP_MEM:
                return f'mem_w64(c, {fmt_ea(d)}, c->xmm[{sx}][0]);'
            return None

        # movhpd / movhps
        if mn in ('movhpd', 'movhps'):
            if dx is not None and s.type == X86_OP_MEM:
                return f'c->xmm[{dx}][1] = mem_r64(c, {fmt_ea(s)});'
            if sx is not None and d.type == X86_OP_MEM:
                return f'mem_w64(c, {fmt_ea(d)}, c->xmm[{sx}][1]);'
            return None

        # 128-bit moves
        if mn in ('movapd', 'movaps', 'movupd', 'movups', 'movdqa', 'movdqu'):
            if dx is not None:
                if sx is not None:
                    return f'c->xmm[{dx}][0] = c->xmm[{sx}][0]; c->xmm[{dx}][1] = c->xmm[{sx}][1];'
                if s.type == X86_OP_MEM:
                    return f'{{ uint32_t _ea = {fmt_ea(s)}; c->xmm[{dx}][0] = mem_r64(c, _ea); c->xmm[{dx}][1] = mem_r64(c, _ea + 8u); }}'
            if sx is not None and d.type == X86_OP_MEM:
                return f'{{ uint32_t _ea = {fmt_ea(d)}; mem_w64(c, _ea, c->xmm[{sx}][0]); mem_w64(c, _ea + 8u, c->xmm[{sx}][1]); }}'
            return None

        # 128-bit bitwise ops
        bit_ops = {
            'xorps': '^', 'xorpd': '^', 'pxor': '^',
            'andps': '&', 'andpd': '&', 'pand': '&',
            'orps': '|', 'orpd': '|', 'por': '|',
        }
        if mn in bit_ops and dx is not None:
            op_ch = bit_ops[mn]
            if sx is not None:
                return f'c->xmm[{dx}][0] {op_ch}= c->xmm[{sx}][0]; c->xmm[{dx}][1] {op_ch}= c->xmm[{sx}][1];'
            if s.type == X86_OP_MEM:
                return f'{{ uint32_t _ea = {fmt_ea(s)}; c->xmm[{dx}][0] {op_ch}= mem_r64(c, _ea); c->xmm[{dx}][1] {op_ch}= mem_r64(c, _ea + 8u); }}'
            return None

        if mn in ('andnps', 'andnpd', 'pandn') and dx is not None:
            if sx is not None:
                return f'c->xmm[{dx}][0] = (~c->xmm[{dx}][0]) & c->xmm[{sx}][0]; c->xmm[{dx}][1] = (~c->xmm[{dx}][1]) & c->xmm[{sx}][1];'
            if s.type == X86_OP_MEM:
                return f'{{ uint32_t _ea = {fmt_ea(s)}; c->xmm[{dx}][0] = (~c->xmm[{dx}][0]) & mem_r64(c, _ea); c->xmm[{dx}][1] = (~c->xmm[{dx}][1]) & mem_r64(c, _ea + 8u); }}'
            return None

        # Scalar double arithmetic
        sd_ops = {'addsd': '+', 'subsd': '-', 'mulsd': '*', 'divsd': '/'}
        if mn in sd_ops and dx is not None:
            op_ch = sd_ops[mn]
            s_expr = f'c->xmm[{sx}][0]' if sx is not None else (f'mem_r64(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'c->xmm[{dx}][0] = f64_to_u64(u64_to_f64(c->xmm[{dx}][0]) {op_ch} u64_to_f64({s_expr}));'
            return None

        if mn == 'sqrtsd' and dx is not None:
            s_expr = f'c->xmm[{sx}][0]' if sx is not None else (f'mem_r64(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'c->xmm[{dx}][0] = f64_to_u64(sqrt(u64_to_f64({s_expr})));'
            return None

        # Packed 2x double arithmetic
        pd_ops = {'addpd': '+', 'subpd': '-', 'mulpd': '*', 'divpd': '/'}
        if mn in pd_ops and dx is not None:
            op_ch = pd_ops[mn]
            if sx is not None:
                return (f'c->xmm[{dx}][0] = f64_to_u64(u64_to_f64(c->xmm[{dx}][0]) {op_ch} u64_to_f64(c->xmm[{sx}][0])); '
                        f'c->xmm[{dx}][1] = f64_to_u64(u64_to_f64(c->xmm[{dx}][1]) {op_ch} u64_to_f64(c->xmm[{sx}][1]));')
            if s.type == X86_OP_MEM:
                return (f'{{ uint32_t _ea = {fmt_ea(s)}; '
                        f'c->xmm[{dx}][0] = f64_to_u64(u64_to_f64(c->xmm[{dx}][0]) {op_ch} u64_to_f64(mem_r64(c, _ea))); '
                        f'c->xmm[{dx}][1] = f64_to_u64(u64_to_f64(c->xmm[{dx}][1]) {op_ch} u64_to_f64(mem_r64(c, _ea + 8u))); }}')
            return None

        # Scalar float arithmetic
        ss_ops = {'addss': '+', 'subss': '-', 'mulss': '*', 'divss': '/'}
        if mn in ss_ops and dx is not None:
            op_ch = ss_ops[mn]
            s_expr = f'(uint32_t)c->xmm[{sx}][0]' if sx is not None else (f'mem_r32(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'c->xmm[{dx}][0] = (c->xmm[{dx}][0] & 0xFFFFFFFF00000000ull) | (uint64_t)f32_to_u32(u32_to_f32((uint32_t)c->xmm[{dx}][0]) {op_ch} u32_to_f32({s_expr}));'
            return None

        if mn == 'sqrtss' and dx is not None:
            s_expr = f'(uint32_t)c->xmm[{sx}][0]' if sx is not None else (f'mem_r32(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'c->xmm[{dx}][0] = (c->xmm[{dx}][0] & 0xFFFFFFFF00000000ull) | (uint64_t)f32_to_u32(sqrtf(u32_to_f32({s_expr})));'
            return None

        # Conversions
        if mn == 'cvtdq2pd' and dx is not None:
            s_expr = f'c->xmm[{sx}][0]' if sx is not None else (f'mem_r64(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'{{ uint64_t _v = {s_expr}; c->xmm[{dx}][0] = f64_to_u64((double)(int32_t)(uint32_t)_v); c->xmm[{dx}][1] = f64_to_u64((double)(int32_t)(uint32_t)(_v >> 32)); }}'
            return None

        if mn == 'cvtsi2sd' and dx is not None:
            src, _ = read_op(s, force_sz=4)
            if src:
                return f'c->xmm[{dx}][0] = f64_to_u64((double)(int32_t)({src}));'
            return None

        if mn == 'cvtsi2ss' and dx is not None:
            src, _ = read_op(s, force_sz=4)
            if src:
                return f'c->xmm[{dx}][0] = (c->xmm[{dx}][0] & 0xFFFFFFFF00000000ull) | (uint64_t)f32_to_u32((float)(int32_t)({src}));'
            return None

        if mn == 'cvtsd2ss' and dx is not None:
            s_expr = f'c->xmm[{sx}][0]' if sx is not None else (f'mem_r64(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'c->xmm[{dx}][0] = (c->xmm[{dx}][0] & 0xFFFFFFFF00000000ull) | (uint64_t)f32_to_u32((float)u64_to_f64({s_expr}));'
            return None

        if mn == 'cvtss2sd' and dx is not None:
            s_expr = f'(uint32_t)c->xmm[{sx}][0]' if sx is not None else (f'mem_r32(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'c->xmm[{dx}][0] = f64_to_u64((double)u32_to_f32({s_expr}));'
            return None

        if mn in ('cvttsd2si', 'cvtsd2si') and d.type == X86_OP_REG and d.reg in REG32:
            s_expr = f'c->xmm[{sx}][0]' if sx is not None else (f'mem_r64(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                fn = 'llrint' if mn == 'cvtsd2si' else '(int64_t)'
                return f'{REG32[d.reg]} = (uint32_t)(int32_t){fn}(u64_to_f64({s_expr}));'
            return None

        if mn in ('cvttss2si', 'cvtss2si') and d.type == X86_OP_REG and d.reg in REG32:
            s_expr = f'(uint32_t)c->xmm[{sx}][0]' if sx is not None else (f'mem_r32(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                fn = 'llrintf' if mn == 'cvtss2si' else '(int64_t)'
                return f'{REG32[d.reg]} = (uint32_t)(int32_t){fn}(u32_to_f32({s_expr}));'
            return None

        # Comparisons
        if mn in ('comisd', 'ucomisd') and dx is not None:
            s_expr = f'c->xmm[{sx}][0]' if sx is not None else (f'mem_r64(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'sse_comisd(c, u64_to_f64(c->xmm[{dx}][0]), u64_to_f64({s_expr}));'
            return None

        if mn in ('comiss', 'ucomiss') and dx is not None:
            s_expr = f'(uint32_t)c->xmm[{sx}][0]' if sx is not None else (f'mem_r32(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'sse_comiss(c, u32_to_f32((uint32_t)c->xmm[{dx}][0]), u32_to_f32({s_expr}));'
            return None

        # unpcklpd
        if mn == 'unpcklpd' and dx is not None:
            s_expr = f'c->xmm[{sx}][0]' if sx is not None else (f'mem_r64(c, {fmt_ea(s)})' if s.type == X86_OP_MEM else None)
            if s_expr:
                return f'c->xmm[{dx}][1] = {s_expr};'
            return None

        return None

    def lift_insn(self, insn, local_labels):
        mn = insn.mnemonic
        ops = insn.operands
        va = insn.address
        nxt = va + insn.size

        def emit_cold():
            self.stats['cold'] += 1
            self.cold_mnemonics[mn] += 1
            return f'    ra2_exec_cold(c, 0x{va:08x}u); /* {mn} {insn.op_str} */'

        # Strip lock / notrack prefixes
        if mn.startswith('lock '):
            mn = mn[5:]
        if mn.startswith('notrack '):
            mn = mn[8:]

        # NOPs
        if mn in ('nop', 'data16'):
            self.stats['lifted'] += 1
            return '    /* nop */'

        # Flag instructions
        if mn == 'cld':
            self.stats['lifted'] += 1
            return '    c->df = 0;'
        if mn == 'std':
            self.stats['lifted'] += 1
            return '    c->df = 1;'
        if mn == 'clc':
            self.stats['lifted'] += 1
            return '    c->cf = 0;'
        if mn == 'stc':
            self.stats['lifted'] += 1
            return '    c->cf = 1;'
        if mn == 'cmc':
            self.stats['lifted'] += 1
            return '    c->cf ^= 1u;'
        if mn == 'sahf':
            self.stats['lifted'] += 1
            return '    { uint8_t ah = reg_ah(c); c->sf = (ah>>7)&1u; c->zf = (ah>>6)&1u; c->af = (ah>>4)&1u; c->pf = (ah>>2)&1u; c->cf = ah&1u; }'
        if mn == 'lahf':
            self.stats['lifted'] += 1
            return '    set_ah(c, (uint8_t)(0x02u | (c->sf<<7) | (c->zf<<6) | (c->af<<4) | (c->pf<<2) | c->cf));'

        # String instructions (with or without rep/repe/repne)
        rep_mode = 0
        str_mn = mn
        if mn.startswith('rep '):
            rep_mode = 1
            str_mn = mn[4:]
        elif mn.startswith('repe ') or mn.startswith('repz '):
            rep_mode = 1
            str_mn = mn[5:]
        elif mn.startswith('repne ') or mn.startswith('repnz '):
            rep_mode = 2
            str_mn = mn[6:]

        if str_mn in ('movsb', 'movsw', 'movsd') and (len(ops) == 0 or ops[0].type == X86_OP_MEM):
            sz = {'movsb': 1, 'movsw': 2, 'movsd': 4}[str_mn]
            self.stats['lifted'] += 1
            return f'    str_movs(c, {sz}u, {1 if rep_mode else 0});'
        if str_mn in ('stosb', 'stosw', 'stosd'):
            sz = {'stosb': 1, 'stosw': 2, 'stosd': 4}[str_mn]
            self.stats['lifted'] += 1
            return f'    str_stos(c, {sz}u, {1 if rep_mode else 0});'
        if str_mn in ('lodsb', 'lodsw', 'lodsd'):
            sz = {'lodsb': 1, 'lodsw': 2, 'lodsd': 4}[str_mn]
            self.stats['lifted'] += 1
            return f'    str_lods(c, {sz}u, {1 if rep_mode else 0});'
        if str_mn in ('cmpsb', 'cmpsw', 'cmpsd') and (len(ops) == 0 or ops[0].type == X86_OP_MEM):
            sz = {'cmpsb': 1, 'cmpsw': 2, 'cmpsd': 4}[str_mn]
            self.stats['lifted'] += 1
            return f'    str_cmps(c, {sz}u, {rep_mode});'
        if str_mn in ('scasb', 'scasw', 'scasd'):
            sz = {'scasb': 1, 'scasw': 2, 'scasd': 4}[str_mn]
            self.stats['lifted'] += 1
            return f'    str_scas(c, {sz}u, {rep_mode});'

        # MOV / MOVZX / MOVSX / LEA / CMOVcc / XCHG / BSWAP
        if mn == 'mov' and len(ops) == 2:
            src, _ = read_op(ops[1], ops[0].size if ops[1].type == X86_OP_IMM else None)
            dst = write_op(ops[0], src) if src else None
            if dst:
                self.stats['lifted'] += 1
                return f'    {dst}'

        if mn == 'movzx' and len(ops) == 2:
            src, _ = read_op(ops[1])
            dst = write_op(ops[0], f'(uint32_t)({src})') if src else None
            if dst:
                self.stats['lifted'] += 1
                return f'    {dst}'

        if mn == 'movsx' and len(ops) == 2:
            src, ssz = read_op(ops[1])
            if src and ssz in (1, 2):
                cast = '(int32_t)(int8_t)' if ssz == 1 else '(int32_t)(int16_t)'
                dst = write_op(ops[0], f'(uint32_t)({cast}({src}))')
                if dst:
                    self.stats['lifted'] += 1
                    return f'    {dst}'

        if mn == 'lea' and len(ops) == 2 and ops[1].type == X86_OP_MEM:
            ea = fmt_ea(ops[1])
            dst = write_op(ops[0], ea) if ea else None
            if dst:
                self.stats['lifted'] += 1
                return f'    {dst}'

        if mn in CMOVCC_COND and len(ops) == 2:
            src, ssz = read_op(ops[1])
            dst = write_op(ops[0], src) if src else None
            if dst:
                self.stats['lifted'] += 1
                return f'    if ({CMOVCC_COND[mn]}) {{ {dst} }}'

        if mn == 'xchg' and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, sb = read_op(ops[1])
            if a and b and sa == sb and sa in (1, 2, 4):
                ty = SZ_TYPE[sa]
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    wa = write_op(ops[0], '_b', '_ea')
                    wb = write_op(ops[1], '_a')
                    if ea and wa and wb:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {ty} _a = mem_r{SZ_BITS[sa]}(c, _ea); {ty} _b = ({ty})({b}); {wa} {wb} }}'
                elif ops[1].type == X86_OP_MEM:
                    ea = fmt_ea(ops[1])
                    wa = write_op(ops[0], '_b')
                    wb = write_op(ops[1], '_a', '_ea')
                    if ea and wa and wb:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {ty} _a = ({ty})({a}); {ty} _b = mem_r{SZ_BITS[sa]}(c, _ea); {wa} {wb} }}'
                else:
                    wa = write_op(ops[0], '_b')
                    wb = write_op(ops[1], '_a')
                    if wa and wb:
                        self.stats['lifted'] += 1
                        return f'    {{ {ty} _a = ({ty})({a}); {ty} _b = ({ty})({b}); {wa} {wb} }}'

        if mn == 'bswap' and len(ops) == 1:
            a, sa = read_op(ops[0])
            if a and sa == 4:
                dst = write_op(ops[0], f'alu_bswap32({a})')
                if dst:
                    self.stats['lifted'] += 1
                    return f'    {dst}'

        # Sign extension helpers
        if mn == 'cdq':
            self.stats['lifted'] += 1
            return '    c->edx = ((int32_t)c->eax < 0) ? 0xFFFFFFFFu : 0u;'
        if mn == 'cwd':
            self.stats['lifted'] += 1
            return '    set_dx(c, ((int16_t)reg_ax(c) < 0) ? 0xFFFFu : 0u);'
        if mn == 'cwde':
            self.stats['lifted'] += 1
            return '    c->eax = (uint32_t)(int32_t)(int16_t)reg_ax(c);'
        if mn == 'cbw':
            self.stats['lifted'] += 1
            return '    set_ax(c, (uint16_t)(int16_t)(int8_t)reg_al(c));'

        # Stack ops
        if mn == 'push' and len(ops) == 1:
            if ops[0].type == X86_OP_IMM:
                self.stats['lifted'] += 1
                return f'    push32(c, 0x{ops[0].imm & 0xFFFFFFFF:x}u);'
            src, sz = read_op(ops[0])
            if src and sz == 4:
                self.stats['lifted'] += 1
                return f'    push32(c, {src});'
            if src and sz == 2:
                self.stats['lifted'] += 1
                return f'    push16(c, {src});'

        if mn == 'pop' and len(ops) == 1:
            if ops[0].size == 4:
                dst = write_op(ops[0], '_v')
                if dst:
                    self.stats['lifted'] += 1
                    return f'    {{ uint32_t _v = pop32(c); {dst} }}'
            elif ops[0].size == 2:
                dst = write_op(ops[0], '_v')
                if dst:
                    self.stats['lifted'] += 1
                    return f'    {{ uint16_t _v = pop16(c); {dst} }}'

        if mn in ('pushad', 'pushal'):
            self.stats['lifted'] += 1
            return '    cpu_pushad(c);'
        if mn in ('popad', 'popal'):
            self.stats['lifted'] += 1
            return '    cpu_popad(c);'
        if mn in ('pushfd', 'pushf'):
            self.stats['lifted'] += 1
            return '    push32(c, cpu_get_eflags(c));'
        if mn in ('popfd', 'popf'):
            self.stats['lifted'] += 1
            return '    cpu_set_eflags(c, pop32(c));'
        if mn == 'leave':
            self.stats['lifted'] += 1
            return '    c->esp = c->ebp; c->ebp = pop32(c);'
        if mn == 'enter' and len(ops) == 2 and ops[0].type == X86_OP_IMM and ops[1].type == X86_OP_IMM and ops[1].imm == 0:
            self.stats['lifted'] += 1
            return f'    push32(c, c->ebp); c->ebp = c->esp; c->esp -= 0x{ops[0].imm & 0xFFFF:x}u;'

        if mn in ('ret', 'retn'):
            self.stats['lifted'] += 1
            imm = ops[0].imm if (ops and ops[0].type == X86_OP_IMM) else 0
            if imm:
                return f'    c->eip = pop32(c); c->esp += {imm & 0xFFFF}u; return;'
            return '    c->eip = pop32(c); return;'

        # Logic: XOR, AND, OR, TEST, NOT
        if mn in ('xor', 'and', 'or') and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1], sa if ops[1].type == X86_OP_IMM else None)
            if a and b and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                if mn == 'xor' and ops[0].type == X86_OP_REG and ops[1].type == X86_OP_REG and ops[0].reg == ops[1].reg:
                    dst = write_op(ops[0], '0u')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst} set_flags_logic{bits}(c, 0u);'
                op_ch = {'xor': '^', 'and': '&', 'or': '|'}[mn]
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    dst = write_op(ops[0], '_t', '_ea')
                    if ea and dst:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {ty} _t = ({ty})(mem_r{bits}(c, _ea) {op_ch} ({ty})({b})); {dst} set_flags_logic{bits}(c, _t); }}'
                else:
                    dst = write_op(ops[0], '_t')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {{ {ty} _t = ({ty})(({a}) {op_ch} ({ty})({b})); {dst} set_flags_logic{bits}(c, _t); }}'

        if mn == 'test' and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1], sa if ops[1].type == X86_OP_IMM else None)
            if a and b and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                self.stats['lifted'] += 1
                return f'    set_flags_logic{bits}(c, ({ty})(({a}) & ({ty})({b})));'

        if mn == 'not' and len(ops) == 1:
            a, sa = read_op(ops[0])
            if a and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    dst = write_op(ops[0], f'~mem_r{bits}(c, _ea)', '_ea')
                    if ea and dst:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {dst} }}'
                else:
                    dst = write_op(ops[0], f'~({a})')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst}'

        # Arithmetic: ADD, ADC, SUB, SBB, CMP
        if mn in ('add', 'adc', 'sub', 'sbb') and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1], sa if ops[1].type == X86_OP_IMM else None)
            if a and b and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                fn = f'alu_{mn}{bits}'
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    dst = write_op(ops[0], f'{fn}(c, mem_r{bits}(c, _ea), ({ty})({b}))', '_ea')
                    if ea and dst:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {dst} }}'
                else:
                    dst = write_op(ops[0], f'{fn}(c, ({ty})({a}), ({ty})({b}))')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst}'

        if mn == 'cmp' and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1], sa if ops[1].type == X86_OP_IMM else None)
            if a and b and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                self.stats['lifted'] += 1
                return f'    (void)alu_sub{bits}(c, ({ty})({a}), ({ty})({b}));'

        # INC, DEC, NEG
        if mn in ('inc', 'dec', 'neg') and len(ops) == 1:
            a, sa = read_op(ops[0])
            if a and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                fn = f'alu_{mn}{bits}'
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    dst = write_op(ops[0], f'{fn}(c, mem_r{bits}(c, _ea))', '_ea')
                    if ea and dst:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {dst} }}'
                else:
                    dst = write_op(ops[0], f'{fn}(c, ({ty})({a}))')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst}'

        # Shifts & rotates
        if mn in ('shl', 'sal', 'shr', 'sar', 'rol', 'ror', 'rcl', 'rcr'):
            stem = 'shl' if mn == 'sal' else mn
            if len(ops) == 1:
                a, sa = read_op(ops[0])
                b = '1u'
            elif len(ops) == 2:
                a, sa = read_op(ops[0])
                b, _ = read_op(ops[1])
            else:
                a, sa, b = None, 0, None
            if a and b and sa in (1, 2, 4) and (stem not in ('rcl', 'rcr') or sa == 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                fn = f'alu_{stem}{bits}'
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    dst = write_op(ops[0], f'{fn}(c, mem_r{bits}(c, _ea), (uint32_t)({b}))', '_ea')
                    if ea and dst:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {dst} }}'
                else:
                    dst = write_op(ops[0], f'{fn}(c, ({ty})({a}), (uint32_t)({b}))')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst}'

        if mn in ('shld', 'shrd') and len(ops) == 3:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1])
            cnt, _ = read_op(ops[2])
            if a and b and cnt and sa in (2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                fn = f'alu_{mn}{bits}'
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    dst = write_op(ops[0], f'{fn}(c, mem_r{bits}(c, _ea), ({ty})({b}), (uint32_t)({cnt}))', '_ea')
                    if ea and dst:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {dst} }}'
                else:
                    dst = write_op(ops[0], f'{fn}(c, ({ty})({a}), ({ty})({b}), (uint32_t)({cnt}))')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst}'

        # MUL / IMUL / DIV / IDIV
        if mn == 'mul' and len(ops) == 1:
            a, sa = read_op(ops[0])
            if a and sa in (1, 2, 4):
                self.stats['lifted'] += 1
                return f'    alu_mul{SZ_BITS[sa]}(c, ({SZ_TYPE[sa]})({a}));'

        if mn == 'imul':
            if len(ops) == 1:
                a, sa = read_op(ops[0])
                if a and sa in (1, 2, 4):
                    self.stats['lifted'] += 1
                    return f'    alu_imul1_{SZ_BITS[sa]}(c, ({SZ_TYPE[sa]})({a}));'
            elif len(ops) == 2:
                a, sa = read_op(ops[0])
                b, _ = read_op(ops[1], sa if ops[1].type == X86_OP_IMM else None)
                if a and b and sa in (2, 4):
                    dst = write_op(ops[0], f'alu_imul{SZ_BITS[sa]}(c, ({SZ_TYPE[sa]})({a}), ({SZ_TYPE[sa]})({b}))')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst}'
            elif len(ops) == 3:
                sa = ops[0].size
                b, _ = read_op(ops[1])
                imm, _ = read_op(ops[2], sa)
                if b and imm and sa in (2, 4):
                    dst = write_op(ops[0], f'alu_imul{SZ_BITS[sa]}(c, ({SZ_TYPE[sa]})({b}), ({SZ_TYPE[sa]})({imm}))')
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {dst}'

        if mn in ('div', 'idiv') and len(ops) == 1:
            a, sa = read_op(ops[0])
            if a and sa in (1, 2, 4):
                self.stats['lifted'] += 1
                return f'    alu_{mn}{SZ_BITS[sa]}(c, ({SZ_TYPE[sa]})({a}));'

        # Bit test: bt, bts, btr, btc, bsf, bsr
        if mn in ('bt', 'bts', 'btr', 'btc') and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1])
            if a and b and sa in (2, 4):
                mask_bits = 15 if sa == 2 else 31
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                if ops[0].type == X86_OP_REG:
                    if mn == 'bt':
                        self.stats['lifted'] += 1
                        return f'    c->cf = (uint8_t)((({a}) >> (({b}) & {mask_bits}u)) & 1u);'
                    upd = {'bts': '_v | _m', 'btr': '_v & ~_m', 'btc': '_v ^ _m'}[mn]
                    dst = write_op(ops[0], upd)
                    if dst:
                        self.stats['lifted'] += 1
                        return f'    {{ {ty} _v = ({ty})({a}); {ty} _m = ({ty})(1u << (({b}) & {mask_bits}u)); c->cf = (_v & _m) != 0; {dst} }}'
                elif ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    if ea:
                        if ops[1].type == X86_OP_IMM:
                            bi = ops[1].imm & mask_bits
                            if mn == 'bt':
                                self.stats['lifted'] += 1
                                return f'    c->cf = (uint8_t)((mem_r{bits}(c, {ea}) >> {bi}u) & 1u);'
                            upd = {'bts': '_v | _m', 'btr': '_v & ~_m', 'btc': '_v ^ _m'}[mn]
                            self.stats['lifted'] += 1
                            return f'    {{ uint32_t _ea = {ea}; {ty} _v = mem_r{bits}(c, _ea); {ty} _m = ({ty})(1u << {bi}u); c->cf = (_v & _m) != 0; mem_w{bits}(c, _ea, ({ty})({upd})); }}'
                        else:
                            # Register bit index into memory: byte offset = (int32_t)idx >> 3
                            if mn == 'bt':
                                self.stats['lifted'] += 1
                                return f'    {{ int32_t _bi = (int32_t)({b}); uint32_t _ea = (uint32_t)({ea} + (uint32_t)(_bi >> 3)); c->cf = (mem_r8(c, _ea) >> (_bi & 7)) & 1u; }}'
                            upd = {'bts': '_v | _m', 'btr': '_v & ~_m', 'btc': '_v ^ _m'}[mn]
                            self.stats['lifted'] += 1
                            return f'    {{ int32_t _bi = (int32_t)({b}); uint32_t _ea = (uint32_t)({ea} + (uint32_t)(_bi >> 3)); uint8_t _v = mem_r8(c, _ea); uint8_t _m = (uint8_t)(1u << (_bi & 7)); c->cf = (_v & _m) != 0; mem_w8(c, _ea, (uint8_t)({upd})); }}'

        if mn in ('bsf', 'bsr') and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1])
            if a and b and sa == 4:
                dst = write_op(ops[0], f'alu_{mn}32(c, {a}, {b})')
                if dst:
                    self.stats['lifted'] += 1
                    return f'    {dst}'

        # XADD / CMPXCHG
        if mn == 'xadd' and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1])
            if a and b and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                wb = write_op(ops[1], '_old')
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    wa = write_op(ops[0], '_sum', '_ea')
                    if ea and wa and wb:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {ty} _old = mem_r{bits}(c, _ea); {ty} _sum = alu_add{bits}(c, _old, ({ty})({b})); {wa} {wb} }}'
                else:
                    wa = write_op(ops[0], '_sum')
                    if wa and wb:
                        self.stats['lifted'] += 1
                        return f'    {{ {ty} _old = ({ty})({a}); {ty} _sum = alu_add{bits}(c, _old, ({ty})({b})); {wa} {wb} }}'

        if mn == 'cmpxchg' and len(ops) == 2:
            a, sa = read_op(ops[0])
            b, _ = read_op(ops[1])
            if a and b and sa in (1, 2, 4):
                bits = SZ_BITS[sa]
                ty = SZ_TYPE[sa]
                acc_r = {1: 'reg_al(c)', 2: 'reg_ax(c)', 4: 'c->eax'}[sa]
                acc_w = {1: 'set_al(c, _d);', 2: 'set_ax(c, _d);', 4: 'c->eax = _d;'}[sa]
                if ops[0].type == X86_OP_MEM:
                    ea = fmt_ea(ops[0])
                    if ea:
                        self.stats['lifted'] += 1
                        return f'    {{ uint32_t _ea = {ea}; {ty} _d = mem_r{bits}(c, _ea); (void)alu_sub{bits}(c, {acc_r}, _d); if (c->zf) {{ mem_w{bits}(c, _ea, ({ty})({b})); }} else {{ {acc_w} }} }}'
                else:
                    wa = write_op(ops[0], b)
                    if wa:
                        self.stats['lifted'] += 1
                        return f'    {{ {ty} _d = ({ty})({a}); (void)alu_sub{bits}(c, {acc_r}, _d); if (c->zf) {{ {wa} }} else {{ {acc_w} }} }}'

        # SETcc
        if mn in SETCC_COND and len(ops) == 1:
            dst = write_op(ops[0], f'({SETCC_COND[mn]} ? 1u : 0u)')
            if dst:
                self.stats['lifted'] += 1
                return f'    {dst}'

        # RDTSC
        if mn == 'rdtsc':
            self.stats['lifted'] += 1
            return '    { uint64_t _tsc = c->call_count * 100u + 1u; c->eax = (uint32_t)_tsc; c->edx = (uint32_t)(_tsc >> 32); }'

        # CALL
        if mn == 'call' and len(ops) == 1:
            op = ops[0]
            if op.type == X86_OP_IMM:
                tgt = op.imm & 0xFFFFFFFF
                self.stats['lifted'] += 1
                return f'    push32(c, 0x{nxt:08x}u); ra2_dispatch_call(c, 0x{tgt:08x}u);'
            if op.type == X86_OP_MEM and op.mem.base == 0 and op.mem.index == 0 and op.mem.segment in FLAT_SEGS:
                disp = op.mem.disp & 0xFFFFFFFF
                if disp in self.iat_map:
                    dll, sym = self.iat_map[disp]
                    self.stats['lifted'] += 1
                    return f'    push32(c, 0x{nxt:08x}u); ra2_call_iat(c, 0x{disp:08x}u); /* {dll}!{sym} */'
            src, sz = read_op(op)
            if src and sz == 4:
                self.stats['lifted'] += 1
                return f'    {{ uint32_t _tgt = {src}; push32(c, 0x{nxt:08x}u); ra2_dispatch_call(c, _tgt); }}'

        # JMP
        if mn == 'jmp' and len(ops) == 1:
            op = ops[0]
            if op.type == X86_OP_IMM:
                tgt = op.imm & 0xFFFFFFFF
                self.stats['lifted'] += 1
                if tgt in local_labels:
                    return f'    goto L_{tgt:08x};'
                return f'    ra2_tail_jmp(c, 0x{tgt:08x}u); return;'
            if op.type == X86_OP_MEM and op.mem.base == 0 and op.mem.index == 0 and op.mem.segment in FLAT_SEGS:
                disp = op.mem.disp & 0xFFFFFFFF
                if disp in self.iat_map:
                    dll, sym = self.iat_map[disp]
                    self.stats['lifted'] += 1
                    return f'    ra2_call_iat(c, 0x{disp:08x}u); return; /* tail {dll}!{sym} */'
            src, sz = read_op(op)
            if src and sz == 4:
                self.stats['lifted'] += 1
                return f'    ra2_tail_jmp(c, {src}); return;'

        # Jcc / JECXZ / LOOP
        if mn in JCC_COND and len(ops) == 1 and ops[0].type == X86_OP_IMM:
            tgt = ops[0].imm & 0xFFFFFFFF
            cond = JCC_COND[mn]
            self.stats['lifted'] += 1
            if tgt in local_labels:
                return f'    if ({cond}) goto L_{tgt:08x};'
            return f'    if ({cond}) {{ ra2_tail_jmp(c, 0x{tgt:08x}u); return; }}'

        if mn in ('jecxz', 'jcxz') and len(ops) == 1 and ops[0].type == X86_OP_IMM:
            tgt = ops[0].imm & 0xFFFFFFFF
            cond = '(c->ecx == 0)' if mn == 'jecxz' else '(reg_cx(c) == 0)'
            self.stats['lifted'] += 1
            if tgt in local_labels:
                return f'    if {cond} goto L_{tgt:08x};'
            return f'    if {cond} {{ ra2_tail_jmp(c, 0x{tgt:08x}u); return; }}'

        if mn in ('loop', 'loope', 'loopz', 'loopne', 'loopnz') and len(ops) == 1 and ops[0].type == X86_OP_IMM:
            tgt = ops[0].imm & 0xFFFFFFFF
            if mn == 'loop':
                cond = '(--c->ecx != 0)'
            elif mn in ('loope', 'loopz'):
                cond = '(--c->ecx != 0 && c->zf)'
            else:
                cond = '(--c->ecx != 0 && !c->zf)'
            self.stats['lifted'] += 1
            if tgt in local_labels:
                return f'    if {cond} goto L_{tgt:08x};'
            return f'    if {cond} {{ ra2_tail_jmp(c, 0x{tgt:08x}u); return; }}'

        # x87 FPU
        if mn.startswith('f') or mn == 'wait':
            fpu_c = self.lift_x87(mn, ops)
            if fpu_c is not None:
                self.stats['lifted'] += 1
                return f'    {fpu_c}'

        # SSE / SSE2 (used by HTEsport.dll)
        sse_c = self.lift_sse(mn, ops)
        if sse_c is not None:
            self.stats['lifted'] += 1
            return f'    {sse_c}'

        return emit_cold()

    def lift_function(self, entry_va):
        blocks = self.collect_function_blocks(entry_va)
        if not blocks:
            return ''
        local_labels = set(blocks.keys())
        lines = [f'void fn_{entry_va:08x}(CPU *c) {{']
        ordered = [entry_va] + sorted(b for b in blocks if b != entry_va)
        for bva in ordered:
            lines.append(f'L_{bva:08x}:')
            insns = blocks[bva]
            for insn in insns:
                lines.append(self.lift_insn(insn, local_labels))
            last = insns[-1]
            lmn = last.mnemonic[8:] if last.mnemonic.startswith('notrack ') else last.mnemonic
            if lmn not in ('jmp', 'ret', 'retn', 'retf', 'int3', 'ud2', 'hlt'):
                nxt = last.address + last.size
                if nxt in local_labels:
                    lines.append(f'    goto L_{nxt:08x};')
                else:
                    lines.append(f'    ra2_tail_jmp(c, 0x{nxt:08x}u); return;')
        lines.append('}\n')
        return '\n'.join(lines)

    def lift_deduplicated(self, entry_vas, out_dir, nshards=64, max_insns=4000,
                          pinned_roots=(0x00409ff0, 0x1001dbf0), jobs=None):
        """Global instruction/block ownership pass: every basic block is lifted once.

        Multiple external entry points owned by the same C function share a single
        multi-entry function dispatching via switch (c->eip); cross-owner branches
        and fallthroughs transfer via ra2_tail_jmp() into dispatch.c's O(1)-stack
        trampoline loop.
        """
        session = DedupSession(self, max_insns=max_insns, pinned_roots=pinned_roots)
        session.add_roots(entry_vas, jobs=jobs)
        return session.emit(out_dir, nshards=nshards)


# Compact instruction record kinds (avoids retaining ~800k Capstone CsInsn/cs_detail objects)
TERM_NORMAL = 0
TERM_STOP = 1       # ret/retn/retf/int3/ud2/hlt
TERM_JMP_INDIR = 2  # jmp non-imm
TERM_JMP_IMM = 3    # jmp imm32
TERM_JCC_IMM = 4    # Jcc imm32
TERM_LOOP_IMM = 5   # jecxz/jcxz/loop* imm32
TERM_JCC_OTHER = 6  # defensive fallback

_EMPTY_LABELS = frozenset()
_STOP_MNS = frozenset(('ret', 'retn', 'retf', 'int3', 'ud2', 'hlt'))
_LOOP_MNS = frozenset(('jecxz', 'jcxz', 'loop', 'loope', 'loopz', 'loopne', 'loopnz'))

_WORKER_LIFTER = None


def default_jobs(jobs=None):
    if jobs is not None and jobs > 0:
        return int(jobs)
    env_j = os.environ.get('RA2_LIFT_JOBS')
    if env_j:
        try:
            v = int(env_j)
            if v > 0:
                return v
        except ValueError:
            pass
    return max(1, min(os.cpu_count() or 1, 6))


def _strip_notrack(mn):
    return mn[8:] if mn.startswith('notrack ') else mn


def _strip_lock_notrack(mn):
    if mn.startswith('lock '):
        mn = mn[5:]
    if mn.startswith('notrack '):
        mn = mn[8:]
    return mn


def _lift_non_branch(lifter, insn):
    prev_cold = lifter.stats['cold']
    c_line = lifter.lift_insn(insn, _EMPTY_LABELS)
    cold_mn = _strip_lock_notrack(insn.mnemonic) if lifter.stats['cold'] > prev_cold else None
    return c_line, cold_mn


def _lift_to_record(lifter, insn):
    """Lift one Capstone instruction into a compact immutable tuple.

    Returns (size, term_kind, br_tgt, payload, cold_mn).
    For TERM_JMP_IMM / TERM_JCC_IMM / TERM_LOOP_IMM, payload is None or the
    condition string so Pass 5 formats local vs tail-jmp branches identically to
    Lifter.lift_insn(). For all other instructions, payload is the exact C line.
    """
    mn = _strip_notrack(insn.mnemonic)
    ops = insn.operands
    size = insn.size
    if mn in _STOP_MNS:
        c_line, cold_mn = _lift_non_branch(lifter, insn)
        return (size, TERM_STOP, None, c_line, cold_mn)
    if mn == 'jmp':
        if len(ops) == 1 and ops[0].type == X86_OP_IMM:
            return (size, TERM_JMP_IMM, ops[0].imm & 0xFFFFFFFF, None, None)
        c_line, cold_mn = _lift_non_branch(lifter, insn)
        return (size, TERM_JMP_INDIR, None, c_line, cold_mn)
    if mn in JCC_COND:
        if len(ops) == 1 and ops[0].type == X86_OP_IMM:
            return (size, TERM_JCC_IMM, ops[0].imm & 0xFFFFFFFF, JCC_COND[mn], None)
        c_line, cold_mn = _lift_non_branch(lifter, insn)
        return (size, TERM_JCC_OTHER, None, c_line, cold_mn)
    if mn in _LOOP_MNS:
        if len(ops) == 1 and ops[0].type == X86_OP_IMM:
            if mn == 'jecxz':
                cond = '(c->ecx == 0)'
            elif mn == 'jcxz':
                cond = '(reg_cx(c) == 0)'
            elif mn == 'loop':
                cond = '(--c->ecx != 0)'
            elif mn in ('loope', 'loopz'):
                cond = '(--c->ecx != 0 && c->zf)'
            else:
                cond = '(--c->ecx != 0 && !c->zf)'
            return (size, TERM_LOOP_IMM, ops[0].imm & 0xFFFFFFFF, cond, None)
        c_line, cold_mn = _lift_non_branch(lifter, insn)
        return (size, TERM_JCC_OTHER, None, c_line, cold_mn)
    c_line, cold_mn = _lift_non_branch(lifter, insn)
    return (size, TERM_NORMAL, None, c_line, cold_mn)


def _discover_batch(lifter, entry_vas, existing_insns, max_insns):
    """Run Pass 1 BFS + per-insn lifting on a batch of entry VAs."""
    local_insns = {}
    local_leaders = set()
    in_exec = lifter.in_exec
    get_slice = lifter.get_slice
    disasm = lifter.md.disasm

    for entry_va in entry_vas:
        visited = set()
        work = deque([entry_va])
        while work and len(visited) < max_insns:
            bva = work.popleft()
            if bva in visited or not in_exec(bva):
                continue
            cur = bva
            while len(visited) < max_insns:
                if cur in visited:
                    break
                rec = existing_insns.get(cur)
                if rec is None:
                    rec = local_insns.get(cur)
                if rec is not None:
                    size, term_kind, br_tgt, _, _ = rec
                    visited.add(cur)
                    nxt = cur + size
                    cur = nxt
                    if term_kind in (TERM_STOP, TERM_JMP_INDIR):
                        break
                    if term_kind == TERM_JMP_IMM:
                        if in_exec(br_tgt) and abs(br_tgt - entry_va) < 0x10000:
                            local_leaders.add(br_tgt)
                            if br_tgt not in visited:
                                work.append(br_tgt)
                        break
                    if term_kind in (TERM_JCC_IMM, TERM_LOOP_IMM, TERM_JCC_OTHER):
                        if br_tgt is not None and in_exec(br_tgt) and abs(br_tgt - entry_va) < 0x10000:
                            local_leaders.add(br_tgt)
                            if br_tgt not in visited:
                                work.append(br_tgt)
                        if in_exec(nxt):
                            local_leaders.add(nxt)
                            if nxt not in visited:
                                work.append(nxt)
                        break
                    continue

                buf = get_slice(cur, 512)
                if not buf:
                    break
                progressed = False
                ended = False
                for insn in disasm(buf, cur):
                    iva = insn.address
                    if iva in visited:
                        ended = True
                        break
                    rec = existing_insns.get(iva)
                    if rec is None:
                        rec = local_insns.get(iva)
                    if rec is None:
                        rec = _lift_to_record(lifter, insn)
                        local_insns[iva] = rec
                    size, term_kind, br_tgt, _, _ = rec
                    visited.add(iva)
                    progressed = True
                    nxt = iva + size
                    cur = nxt
                    if term_kind in (TERM_STOP, TERM_JMP_INDIR):
                        ended = True
                        break
                    if term_kind == TERM_JMP_IMM:
                        if in_exec(br_tgt) and abs(br_tgt - entry_va) < 0x10000:
                            local_leaders.add(br_tgt)
                            if br_tgt not in visited:
                                work.append(br_tgt)
                        ended = True
                        break
                    if term_kind in (TERM_JCC_IMM, TERM_LOOP_IMM, TERM_JCC_OTHER):
                        if br_tgt is not None and in_exec(br_tgt) and abs(br_tgt - entry_va) < 0x10000:
                            local_leaders.add(br_tgt)
                            if br_tgt not in visited:
                                work.append(br_tgt)
                        if in_exec(nxt):
                            local_leaders.add(nxt)
                            if nxt not in visited:
                                work.append(nxt)
                        ended = True
                        break
                    if len(visited) >= max_insns:
                        ended = True
                        break
                    if cur in existing_insns or cur in local_insns:
                        break
                if ended or not progressed:
                    break

    return local_insns, local_leaders


def _worker_init():
    global _WORKER_LIFTER
    if _WORKER_LIFTER is None:
        _WORKER_LIFTER = Lifter()
    else:
        _WORKER_LIFTER.md = Cs(CS_ARCH_X86, CS_MODE_32)
        _WORKER_LIFTER.md.detail = True
        _WORKER_LIFTER.stats = {'lifted': 0, 'cold': 0}
        _WORKER_LIFTER.cold_mnemonics = Counter()


def _worker_discover(args):
    batch, max_insns = args
    return _discover_batch(_WORKER_LIFTER, batch, {}, max_insns)


class DedupSession:
    """Incremental CFG & deduplicated-emission state reusable across closure rounds."""

    def __init__(self, lifter, max_insns=4000, pinned_roots=(0x00409ff0, 0x1001dbf0)):
        self.lifter = lifter
        self.max_insns = max_insns
        self.pinned = {va for va in pinned_roots if lifter.in_exec(va)}
        self.entries = set()
        self.insns = {}
        self.leaders = set(self.pinned)
        self.ft_preds = Counter()
        self.ft_multi_leaders = set()

    def _merge_insns(self, local_insns, local_leaders):
        self.leaders.update(local_leaders)
        insns = self.insns
        ft_preds = self.ft_preds
        ft_multi = self.ft_multi_leaders
        new_ivas = []
        for iva, rec in local_insns.items():
            if iva not in insns:
                insns[iva] = rec
                new_ivas.append(iva)
                size, term_kind = rec[0], rec[1]
                if term_kind not in (TERM_STOP, TERM_JMP_INDIR, TERM_JMP_IMM):
                    nxt = iva + size
                    cnt = ft_preds[nxt] + 1
                    ft_preds[nxt] = cnt
                    if cnt == 2:
                        ft_multi.add(nxt)
        return new_ivas

    def add_roots(self, entry_vas, jobs=None):
        """Incrementally run Pass 1 on any new executable roots. Returns newly discovered VAs."""
        in_exec = self.lifter.in_exec
        todo = sorted({va for va in entry_vas if va not in self.entries and in_exec(va)})
        if not todo:
            return []
        self.entries.update(todo)
        self.leaders.update(todo)

        njobs = default_jobs(jobs)
        if njobs > 1 and len(todo) >= 256 and len(self.insns) == 0:
            import multiprocessing as mp
            global _WORKER_LIFTER
            methods = mp.get_all_start_methods()
            ctx = mp.get_context('fork' if 'fork' in methods else methods[0])
            chunk_size = max(64, (len(todo) + njobs * 4 - 1) // (njobs * 4))
            chunks = [(todo[i:i + chunk_size], self.max_insns)
                      for i in range(0, len(todo), chunk_size)]
            new_ivas = []
            _WORKER_LIFTER = self.lifter if ctx.get_start_method() == 'fork' else None
            try:
                with ctx.Pool(processes=njobs, initializer=_worker_init) as pool:
                    for local_insns, local_leaders in pool.imap_unordered(_worker_discover, chunks):
                        new_ivas.extend(self._merge_insns(local_insns, local_leaders))
            finally:
                _WORKER_LIFTER = None
            return new_ivas

        local_insns, local_leaders = _discover_batch(self.lifter, todo, self.insns, self.max_insns)
        return self._merge_insns(local_insns, local_leaders)

    def build_layout(self):
        """Run Pass 2 (blocks), Pass 3 (owners), Pass 4 (cross-owner entries) in memory."""
        insns = self.insns
        entries = sorted(self.entries)
        pinned = self.pinned
        max_insns = self.max_insns

        # Pass 2: Build disjoint global basic blocks
        all_leaders = self.leaders | self.ft_multi_leaders
        valid_leaders = sorted(l for l in all_leaders if l in insns)
        valid_leader_set = set(valid_leaders)
        blocks = {}
        block_succs = {}
        for lva in valid_leaders:
            blk = []
            cur = lva
            while cur in insns:
                if cur != lva and cur in valid_leader_set:
                    break
                rec = insns[cur]
                blk.append(cur)
                if rec[1] != TERM_NORMAL:
                    break
                cur = cur + rec[0]
            if blk:
                blocks[lva] = blk
                last_va = blk[-1]
                last_size, last_kind, last_br, _, _ = insns[last_va]
                ft_va = None if last_kind in (TERM_STOP, TERM_JMP_INDIR, TERM_JMP_IMM) else (last_va + last_size)
                block_succs[lva] = (ft_va, last_br)

        # Pass 3: Assign every basic block to exactly one owner C function
        block_owner = {}
        owner_blocks = {}
        owner_entries = {}

        def claim_from(root_va, allow_pinned=False):
            owner_blocks[root_va] = []
            owner_entries[root_va] = {root_va}
            q = deque([root_va])
            insns_in_owner = 0
            while q:
                bva = q.popleft()
                if bva in block_owner or bva not in blocks:
                    continue
                if not allow_pinned and bva != root_va and bva in pinned:
                    continue
                blen = len(blocks[bva])
                if insns_in_owner > 0 and insns_in_owner + blen > max_insns:
                    continue
                block_owner[bva] = root_va
                owner_blocks[root_va].append(bva)
                insns_in_owner += blen
                ft_va, br_va = block_succs[bva]
                for succ in (ft_va, br_va):
                    if succ is not None and succ in blocks and succ not in block_owner:
                        if abs(succ - root_va) < 0x10000 and (allow_pinned or succ not in pinned):
                            q.append(succ)

        for pva in sorted(pinned):
            if pva in blocks and pva not in block_owner:
                claim_from(pva, allow_pinned=True)

        for entry_va in entries:
            if entry_va not in blocks:
                continue
            if entry_va in block_owner:
                owner_entries[block_owner[entry_va]].add(entry_va)
            else:
                claim_from(entry_va)

        for bva in valid_leaders:
            if bva in blocks and bva not in block_owner:
                claim_from(bva)

        # Pass 4: Register all cross-owner jump/fallthrough targets as owner entries
        for owner_va, bvas in owner_blocks.items():
            local_set = set(bvas)
            for bva in bvas:
                ft_va, br_va = block_succs[bva]
                for succ in (ft_va, br_va):
                    if succ is not None and succ not in local_set and succ in block_owner:
                        owner_entries[block_owner[succ]].add(succ)

        return blocks, block_succs, block_owner, owner_blocks, owner_entries

    def emit(self, out_dir, nshards=64, layout=None):
        """Pass 5: Emit balanced sharded C11 files + dispatch_table.c."""
        import glob as _glob
        import heapq

        if layout is None:
            layout = self.build_layout()
        blocks, _block_succs, _block_owner, owner_blocks, owner_entries = layout
        insns = self.insns

        os.makedirs(out_dir, exist_ok=True)
        owners_sorted = sorted(owner_blocks.keys())
        nshards = max(1, min(nshards, len(owners_sorted)))
        header = '#include "../runtime/cpu_state.h"\n#include "../runtime/mem.h"\n#include "../runtime/x87_fpu.h"\n\n'
        shard_bufs = [[header] for _ in range(nshards)]
        shard_heap = [(0, i) for i in range(nshards)]
        heapq.heapify(shard_heap)

        lifted_cnt = 0
        cold_cnt = 0
        cold_mnemonics = Counter()

        for owner_va in owners_sorted:
            bvas = owner_blocks[owner_va]
            local_labels = set(bvas)
            ext_entries = sorted(owner_entries[owner_va])
            fn_lines = [f'void fn_{owner_va:08x}(CPU *c) {{']
            if len(ext_entries) > 1:
                fn_lines.append('    switch (c->eip) {')
                for eva in ext_entries:
                    fn_lines.append(f'    case 0x{eva:08x}u: goto L_{eva:08x};')
                fn_lines.append('    default: ra2_halt_fatal_error(c, 0xDEAD0009u, "invalid owner entry"); return;')
                fn_lines.append('    }')
                ordered = [owner_va] + sorted(b for b in bvas if b != owner_va)
            else:
                only_entry = ext_entries[0]
                ordered = [only_entry] + sorted(b for b in bvas if b != only_entry)

            fn_insns = 0
            for bva in ordered:
                fn_lines.append(f'L_{bva:08x}:')
                blk = blocks[bva]
                fn_insns += len(blk)
                for iva in blk:
                    size, term_kind, br_tgt, payload, cold_mn = insns[iva]
                    if cold_mn is not None:
                        cold_cnt += 1
                        cold_mnemonics[cold_mn] += 1
                        fn_lines.append(payload)
                    else:
                        lifted_cnt += 1
                        if term_kind == TERM_JMP_IMM:
                            if br_tgt in local_labels:
                                fn_lines.append(f'    goto L_{br_tgt:08x};')
                            else:
                                fn_lines.append(f'    ra2_tail_jmp(c, 0x{br_tgt:08x}u); return;')
                        elif term_kind == TERM_JCC_IMM:
                            if br_tgt in local_labels:
                                fn_lines.append(f'    if ({payload}) goto L_{br_tgt:08x};')
                            else:
                                fn_lines.append(f'    if ({payload}) {{ ra2_tail_jmp(c, 0x{br_tgt:08x}u); return; }}')
                        elif term_kind == TERM_LOOP_IMM:
                            if br_tgt in local_labels:
                                fn_lines.append(f'    if {payload} goto L_{br_tgt:08x};')
                            else:
                                fn_lines.append(f'    if {payload} {{ ra2_tail_jmp(c, 0x{br_tgt:08x}u); return; }}')
                        else:
                            fn_lines.append(payload)
                last_va = blk[-1]
                last_size, last_kind = insns[last_va][0], insns[last_va][1]
                if last_kind not in (TERM_STOP, TERM_JMP_INDIR, TERM_JMP_IMM):
                    nxt = last_va + last_size
                    if nxt in local_labels:
                        fn_lines.append(f'    goto L_{nxt:08x};')
                    else:
                        fn_lines.append(f'    ra2_tail_jmp(c, 0x{nxt:08x}u); return;')
            fn_lines.append('}\n')

            load, sidx = heapq.heappop(shard_heap)
            shard_bufs[sidx].append('\n'.join(fn_lines) + '\n')
            heapq.heappush(shard_heap, (load + fn_insns, sidx))

        self.lifter.stats = {'lifted': lifted_cnt, 'cold': cold_cnt}
        self.lifter.cold_mnemonics = cold_mnemonics

        # Remove stale extra/imm shards and excess numbered shards
        for stale in (_glob.glob(os.path.join(out_dir, 'shard_imm_*.c'))
                      + _glob.glob(os.path.join(out_dir, 'shard_extra*.c'))):
            os.remove(stale)
        for p in _glob.glob(os.path.join(out_dir, 'shard_[0-9][0-9].c')):
            bn = os.path.basename(p)
            idx = int(bn[6:8])
            if idx >= nshards:
                os.remove(p)

        changed = []
        for i in range(nshards):
            p = os.path.join(out_dir, f'shard_{i:02d}.c')
            content = ''.join(shard_bufs[i])
            old = open(p).read() if os.path.exists(p) else None
            if content != old:
                open(p, 'w').write(content)
                changed.append(f'shard_{i:02d}.c')

        # Generate dispatch_table.c mapping every entry VA to its owner function
        table_entries = []
        for owner_va in owners_sorted:
            for eva in owner_entries[owner_va]:
                table_entries.append((eva, owner_va))
        table_entries.sort()

        dt_path = os.path.join(out_dir, 'dispatch_table.c')
        with open(dt_path, 'w') as f:
            f.write('#include "../runtime/cpu_state.h"\n\n')
            f.write('typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;\n\n')
            for owner_va in owners_sorted:
                f.write(f'void fn_{owner_va:08x}(CPU *c);\n')
            f.write('\nconst ra2_fn_entry_t ra2_fn_table[] = {\n')
            for eva, owner_va in table_entries:
                f.write(f'    {{ 0x{eva:08x}u, fn_{owner_va:08x} }},\n')
            f.write('};\n')
            f.write(f'const size_t ra2_fn_table_count = {len(table_entries)}u;\n')

        return {
            'owners': len(owners_sorted),
            'dispatch_entries': len(table_entries),
            'blocks': len(blocks),
            'insns': len(insns),
            'shards': nshards,
            'changed': changed,
        }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--shards', type=int, default=64)
    ap.add_argument('--limit', type=int, default=0, help='0 = all functions')
    ap.add_argument('--jobs', type=int, default=None, help='Worker processes (default: RA2_LIFT_JOBS or min(cpu, 6))')
    args = ap.parse_args()

    t0 = time.time()
    lifter = Lifter()
    funcs = [int(x, 16) for x in json.load(open(os.path.join(BAKED_DIR, 'functions.json')))]
    # Ensure both entry points are present
    for ep in (0x007CD80F, 0x1003443B):
        if ep not in funcs:
            funcs.append(ep)
    funcs = sorted(set(funcs))
    if args.limit > 0:
        funcs = [0x007CD80F] + [f for f in funcs[:args.limit] if f != 0x007CD80F]

    res = lifter.lift_deduplicated(funcs, OUT_DIR, nshards=args.shards, jobs=args.jobs)
    changed = res['changed']
    print(f"Changed shards ({len(changed)}): {' '.join(changed[:15])}{'...' if len(changed)>15 else ''}")
    tot = lifter.stats['lifted'] + lifter.stats['cold']
    pct = 100.0 * lifter.stats['lifted'] / tot if tot else 0.0
    elapsed = time.time() - t0
    print(f"Lifted {res['owners']} owner functions ({res['dispatch_entries']} dispatch entries, "
          f"{res['blocks']} blocks) into {res['shards']} shards in {elapsed:.1f}s")
    print(f"Instructions: {tot} total, {lifter.stats['lifted']} lifted ({pct:.2f}%), {lifter.stats['cold']} cold fallback")
    print("Top 20 cold mnemonics:", lifter.cold_mnemonics.most_common(20))


if __name__ == '__main__':
    main()
