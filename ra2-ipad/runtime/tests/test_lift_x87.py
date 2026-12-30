#!/usr/bin/env python3
"""Regression test for x87 operand handling in tools/lift_c.py (needs capstone 5.0.7)."""
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'tools'))
from capstone import Cs, CS_ARCH_X86, CS_MODE_32
from lift_c import Lifter

md = Cs(CS_ARCH_X86, CS_MODE_32)
md.detail = True
lifter = Lifter.__new__(Lifter)


def lift(code):
    insn = next(md.disasm(bytes(code), 0x401000))
    return lifter.lift_x87(insn.mnemonic, insn.operands)


for i in range(8):
    got = lift([0xD9, 0xC8 + i])
    assert got == f'x87_fxch(c, {i});', (i, got)

for op in (0xDA, 0xDE):
    ficom = lift([op, 0x10])
    assert ficom.endswith('x87_fxch(c, 1); x87_fcom_st(c, 1, 0); x87_fxch(c, 1); x87_pop(c); }'), ficom
    ficomp = lift([op, 0x18])
    assert ficomp.endswith('x87_fxch(c, 1); x87_fcom_st(c, 1, 2); }'), ficomp

print('ALL LIFT X87 TESTS PASSED')
