#!/usr/bin/env python3
"""
Phase 2 Step 1: Fast recursive-descent + pointer-scan CFG & function discovery
on baked gamemd_baked.bin + htesport_baked.bin.
"""
import json
import os
import re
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

PAT_HEX = re.compile(r'0x([0-9a-fA-F]+)')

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

    def read_u32(va):
        s = get_slice(va, 4)
        if len(s) == 4:
            return struct.unpack_from('<I', s, 0)[0]
        return None

    seeds = set()
    for info in man['modules'].values():
        seeds.add(int(info['entry_point'], 16))
    for h in man['baked_hooks']:
        if 'jmp_dest' in h:
            d = int(h['jmp_dest'], 16)
            if in_exec(d):
                seeds.add(d)
        # Also decode any rel32/rel8 jmp/call patched into target_va (E8, E9, EB)
        if 'target_va' in h and 'patched_hex' in h:
            tva = int(h['target_va'], 16)
            pbytes = bytes.fromhex(h['patched_hex'])
            if len(pbytes) >= 5 and pbytes[0] in (0xE8, 0xE9):
                rel = struct.unpack_from('<i', pbytes, 1)[0]
                dest = (tva + 5 + rel) & 0xFFFFFFFF
                if in_exec(dest):
                    seeds.add(dest)
            elif len(pbytes) >= 2 and pbytes[0] == 0xEB:
                rel = struct.unpack_from('<b', pbytes, 1)[0]
                dest = (tva + 2 + rel) & 0xFFFFFFFF
                if in_exec(dest):
                    seeds.add(dest)
        # Seed hook continuation address (target_va + size, plus after any trailing NOP pad)
        if 'target_va' in h and 'size' in h:
            ret_va = int(h['target_va'], 16) + int(h['size'])
            if in_exec(ret_va):
                seeds.add(ret_va)
            cur = ret_va
            while in_exec(cur) and get_slice(cur, 1) == b'\x90':
                cur += 1
            if cur != ret_va and in_exec(cur):
                seeds.add(cur)

    # Scan all executable sections for non-IAT 'jmp dword ptr [mem]' (FF 25) thunk sites,
    # seeding their targets, thunk sites, post-jmp fallthroughs, and post-pad neighbor entries.
    thunk_seeds = set()
    for lo, hi, mod_name, sname in exec_ranges:
        ib, raw = images[mod_name]
        sec = raw[lo - ib : hi - ib]
        for i in range(len(sec) - 6):
            if sec[i] == 0xFF and sec[i + 1] == 0x25:
                ptr = struct.unpack_from('<I', sec, i + 2)[0]
                if ptr in iat_vas:
                    continue
                tgt = read_u32(ptr)
                if tgt is None or not in_exec(tgt):
                    continue
                tb0 = get_slice(tgt, 1)
                if not tb0 or tb0[0] in (0x00, 0xCC, 0x90):
                    continue
                va = lo + i
                thunk_seeds.add(va)
                thunk_seeds.add(tgt)
                aft = va + 6
                ab0 = get_slice(aft, 1)
                if in_exec(aft) and ab0 and ab0[0] not in (0x00, 0xCC, 0x90):
                    thunk_seeds.add(aft)
                cur = aft
                while in_exec(cur) and get_slice(cur, 1) in (b'\x90', b'\xcc'):
                    cur += 1
                nb0 = get_slice(cur, 1)
                if cur != aft and in_exec(cur) and nb0 and nb0[0] not in (0x00, 0xCC, 0x90):
                    thunk_seeds.add(cur)
    seeds |= thunk_seeds

    # Scan PE .reloc (IMAGE_REL_BASED_HIGHLOW) fixed dwords in all modules for code targets
    # and embedded .text jump tables.
    reloc_candidates = set()
    reloc_jtbl_vas = set()
    for mod_name, info in man['modules'].items():
        ib, raw = images[mod_name]
        for rs in info['sections']:
            if rs['name'] != '.reloc' or rs['rsize'] == 0:
                continue
            pos = rs['va'] - ib
            end = pos + rs['rsize']
            while pos + 8 <= end:
                page_rva, block_size = struct.unpack_from('<II', raw, pos)
                if block_size < 8:
                    break
                count = (block_size - 8) // 2
                for i in range(count):
                    entry = struct.unpack_from('<H', raw, pos + 8 + i * 2)[0]
                    if (entry >> 12) == 3:  # IMAGE_REL_BASED_HIGHLOW
                        fix_va = ib + page_rva + (entry & 0xFFF)
                        val = read_u32(fix_va)
                        if val is not None and in_exec(val):
                            b0 = get_slice(val, 1)
                            if b0 and b0[0] not in (0x00, 0xCC, 0x90):
                                # Distinguish embedded .text jump tables from actual code
                                v0 = read_u32(val) if (val & 3) == 0 else None
                                v1 = read_u32(val + 4) if (val & 3) == 0 else None
                                if v0 is not None and v1 is not None and in_exec(v0) and in_exec(v1):
                                    reloc_jtbl_vas.add(val)
                                else:
                                    reloc_candidates.add(val)
                pos += block_size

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
    jtbl_targets = set()
    scanned_tables = set()
    iat_call_sites = 0
    indirect_calls = 0
    indirect_jmps = 0
    covered_bytes = 0

    def scan_jump_table(tva, work_q):
        if tva in scanned_tables or tva in iat_vas:
            return
        scanned_tables.add(tva)
        for step in (4, -4):
            start_i = 0 if step > 0 else 1
            limit = 512 if step > 0 else 64
            for i in range(start_i, limit):
                val = read_u32(tva + i * step)
                b0 = get_slice(val, 1) if val is not None else b''
                if val is None or not in_exec(val) or abs(val - tva) > 0x20000 or not b0 or b0[0] in (0x00, 0xCC):
                    if step > 0 and i == 0:
                        continue  # 1-based jump table (e.g. MSVC memcpy alignment table)
                    break
                jtbl_targets.add(val)
                if val not in visited_insns:
                    work_q.append(val)

    ptr_candidates |= reloc_candidates
    work = deque(seeds | ptr_candidates)
    for tva in sorted(reloc_jtbl_vas):
        scan_jump_table(tva, work)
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

            if mn.startswith('notrack '):
                mn = mn[8:]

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
                    if (op_str.startswith('dword ptr [0x') or op_str.startswith('dword ptr ds:[0x')) and op_str.endswith(']'):
                        disp = int(op_str[op_str.index('[') + 1:-1], 16)
                        if disp in iat_vas:
                            iat_call_sites += 1
                        else:
                            tgt = read_u32(disp)
                            if tgt is not None and in_exec(tgt):
                                direct_call_targets.add(tgt)
                                if tgt not in visited_insns:
                                    work.append(tgt)
                    elif op_str.startswith('dword ptr ['):
                        for hm in PAT_HEX.finditer(op_str):
                            tva = int(hm.group(1), 16)
                            if read_u32(tva) is not None:
                                scan_jump_table(tva, work)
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
        'jump_table_targets': len(jtbl_targets),
        'thunk_seeds': len(thunk_seeds),
        'reloc_candidates': len(reloc_candidates),
        'reloc_jump_tables': len(reloc_jtbl_vas),
        'data_ptr_candidates': len(ptr_candidates),
        'iat_call_sites': iat_call_sites,
        'indirect_calls': indirect_calls,
        'indirect_jmps': indirect_jmps,
    }
    open(os.path.join(BAKED_DIR, 'cfg_summary.json'), 'w').write(json.dumps(summary, indent=2))
    # Save sorted function entry table for lifter
    # Data pointers that land on any decoded instruction boundary are entry points
    # (e.g. CRT .CRT$XCU initializers that are also reached by fall-through).
    funcs = sorted(direct_call_targets | jtbl_targets | (ptr_candidates & (block_starts | visited_insns)))
    open(os.path.join(BAKED_DIR, 'functions.json'), 'w').write(json.dumps([f'0x{x:08x}' for x in funcs]))
    print(json.dumps(summary, indent=2))

if __name__ == '__main__':
    main()
