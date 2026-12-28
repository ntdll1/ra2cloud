#!/usr/bin/env python3
"""
Phase 2 Step 1: Fast recursive-descent + pointer-scan CFG & function discovery
on baked gamemd_baked.bin + htesport_baked.bin.
"""
import json
import os
import struct
import time
from collections import deque
from capstone import Cs, CS_ARCH_X86, CS_MODE_32

BAKED_DIR = os.environ.get('RA2_BAKED_DIR', os.path.abspath(os.path.join(os.path.dirname(__file__), '..', 'baked')))

COND_JMPS = {
    'ja','jae','jb','jbe','jc','jcxz','jecxz','je','jg','jge','jl','jle',
    'jna','jnae','jnb','jnbe','jnc','jne','jng','jnge','jnl','jnle','jno',
    'jnp','jns','jnz','jo','jp','jpe','jpo','js','jz','loop','loope','loopne'
}

def main():
    t0 = time.time()
    man = json.load(open(os.path.join(BAKED_DIR, 'manifest.json')))

    images = {}
    exec_ranges = []
    data_ranges = []
    iat_vas = set()

    for mod_name, info in man['modules'].items():
        ib = int(info['image_base'], 16)
        raw = open(os.path.join(BAKED_DIR, info['file']), 'rb').read()
        images[mod_name] = (ib, raw)
        for slot in info['iat']:
            iat_vas.add(slot['va'])
        for s in info['sections']:
            va, size = s['va'], s['rsize']
            if size == 0:
                continue
            if s['name'] in ('.text', '.p_text'):
                exec_ranges.append((va, va + size, mod_name, s['name']))
            elif s['name'] in ('.rdata', '.data', '.p_rdata', '.p_data'):
                data_ranges.append((va, va + size, mod_name, s['name']))

    def in_exec(va):
        for lo, hi, _, _ in exec_ranges:
            if lo <= va < hi:
                return True
        return False

    def get_slice(va, n):
        for mod_name, (ib, raw) in images.items():
            if ib <= va < ib + len(raw):
                off = va - ib
                return raw[off:off + n]
        return b''

    seeds = set()
    for info in man['modules'].values():
        seeds.add(int(info['entry_point'], 16))
    for h in man['baked_hooks']:
        if 'jmp_dest' in h:
            d = int(h['jmp_dest'], 16)
            if in_exec(d):
                seeds.add(d)

    # Scan .rdata/.data for 32-bit pointers into executable sections
    ptr_candidates = set()
    for lo, hi, mod_name, sname in data_ranges:
        ib, raw = images[mod_name]
        for off in range(lo - ib, hi - ib - 3, 4):
            val = struct.unpack_from('<I', raw, off)[0]
            if in_exec(val):
                b0 = get_slice(val, 1)
                if b0 and b0[0] not in (0x00, 0xCC, 0x90):
                    ptr_candidates.add(val)

    md = Cs(CS_ARCH_X86, CS_MODE_32)
    md.detail = False

    visited_insns = set()
    block_starts = set()
    direct_call_targets = set(seeds)
    iat_call_sites = 0
    indirect_calls = 0
    indirect_jmps = 0
    covered_bytes = 0

    work = deque(seeds | ptr_candidates)
    while work:
        bva = work.popleft()
        if bva in visited_insns or not in_exec(bva):
            continue
        block_starts.add(bva)
        cur = bva
        buf = get_slice(cur, 512)
        if not buf:
            continue
        for addr, size, mn, op_str in md.disasm_lite(buf, cur):
            if addr in visited_insns:
                break
            visited_insns.add(addr)
            covered_bytes += size

            if mn == 'call':
                if op_str.startswith('0x'):
                    tgt = int(op_str, 16)
                    if in_exec(tgt):
                        direct_call_targets.add(tgt)
                        if tgt not in visited_insns:
                            work.append(tgt)
                elif op_str.startswith('dword ptr [0x') and op_str.endswith(']'):
                    disp = int(op_str[len('dword ptr ['):-1], 16)
                    if disp in iat_vas:
                        iat_call_sites += 1
                    else:
                        indirect_calls += 1
                else:
                    indirect_calls += 1
                continue

            if mn in ('ret', 'retn', 'retf', 'int3', 'ud2', 'hlt'):
                break

            if mn == 'jmp':
                if op_str.startswith('0x'):
                    tgt = int(op_str, 16)
                    if in_exec(tgt) and tgt not in visited_insns:
                        work.append(tgt)
                else:
                    indirect_jmps += 1
                    if op_str.startswith('dword ptr [0x') and op_str.endswith(']'):
                        disp = int(op_str[len('dword ptr ['):-1], 16)
                        if disp in iat_vas:
                            iat_call_sites += 1
                break

            if mn in COND_JMPS:
                if op_str.startswith('0x'):
                    tgt = int(op_str, 16)
                    if in_exec(tgt) and tgt not in visited_insns:
                        work.append(tgt)
                nxt = addr + size
                if in_exec(nxt) and nxt not in visited_insns:
                    work.append(nxt)
                break
        else:
            # Reached end of 512B chunk without terminator
            nxt = addr + size
            if in_exec(nxt) and nxt not in visited_insns:
                work.append(nxt)

    total_exec_bytes = sum(hi - lo for lo, hi, _, _ in exec_ranges)
    summary = {
        'elapsed_sec': round(time.time() - t0, 2),
        'total_exec_bytes': total_exec_bytes,
        'covered_bytes': covered_bytes,
        'coverage_pct': round(100.0 * covered_bytes / total_exec_bytes, 2),
        'discovered_blocks': len(block_starts),
        'discovered_insns': len(visited_insns),
        'direct_call_targets': len(direct_call_targets),
        'data_ptr_candidates': len(ptr_candidates),
        'iat_call_sites': iat_call_sites,
        'indirect_calls': indirect_calls,
        'indirect_jmps': indirect_jmps,
    }
    open(os.path.join(BAKED_DIR, 'cfg_summary.json'), 'w').write(json.dumps(summary, indent=2))
    # Save sorted function entry table for lifter
    funcs = sorted(direct_call_targets | (ptr_candidates & block_starts))
    open(os.path.join(BAKED_DIR, 'functions.json'), 'w').write(json.dumps([f'0x{x:08x}' for x in funcs]))
    print(json.dumps(summary, indent=2))

if __name__ == '__main__':
    main()
