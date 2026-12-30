#!/usr/bin/env python3
"""Close all missing literal dispatch/tail_jmp and jump-table targets via deduplicated emission."""
import argparse
import glob
import json
import os
import re
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lift_c import (
    Lifter,
    DedupSession,
    BAKED_DIR,
    OUT_DIR,
    TERM_JMP_INDIR,
    TERM_JMP_IMM,
    TERM_JCC_IMM,
    TERM_LOOP_IMM,
)

_DIRECT_BR_KINDS = (TERM_JMP_IMM, TERM_JCC_IMM, TERM_LOOP_IMM)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--shards', type=int, default=64)
    ap.add_argument('--jobs', type=int, default=None, help='Worker processes (default: RA2_LIFT_JOBS or min(cpu, 6))')
    args = ap.parse_args()

    t0 = time.time()
    lifter = Lifter()
    funcs_path = os.path.join(BAKED_DIR, 'functions.json')
    all_roots = {int(x, 16) for x in json.load(open(funcs_path))} if os.path.exists(funcs_path) else set()
    for ep in (0x007CD80F, 0x1003443B):
        all_roots.add(ep)

    in_exec = lifter.in_exec
    get_slice = lifter.get_slice

    def read_u32(va):
        s = get_slice(va, 4)
        if len(s) == 4:
            return struct.unpack_from('<I', s, 0)[0]
        return None

    pat_dt = re.compile(r'\{\s*0x([0-9a-f]{8})u,\s*fn_')
    pat_fn = re.compile(r'^void fn_([0-9a-f]{8})\(CPU \*c\)', re.M)
    pat_ref = re.compile(r'(?:ra2_dispatch_(?:jmp|call)|ra2_tail_jmp)\(c, 0x([0-9a-f]+)u\)')
    pat_jtbl = re.compile(r'(?:ra2_dispatch_jmp|ra2_tail_jmp)\(c, (mem_r32\([^;]+)\);')
    pat_hex = re.compile(r'0x([0-9a-f]+)u')
    pat_gm_imm = re.compile(r'0x(?:00)?([4-7][0-9a-f]{5})u')

    scanned_tables = set()

    def extract_jtbl_targets(txt, out_set):
        for m in pat_jtbl.finditer(txt):
            expr = m.group(1)
            for hm in pat_hex.finditer(expr):
                tva = int(hm.group(1), 16)
                if tva in scanned_tables or tva in lifter.iat_map:
                    continue
                if read_u32(tva) is None:
                    continue
                scanned_tables.add(tva)
                for step in (4, -4):
                    start_i = 0 if step > 0 else 1
                    limit = 512 if step > 0 else 64
                    for i in range(start_i, limit):
                        val = read_u32(tva + i * step)
                        b0 = get_slice(val, 1) if val is not None else b''
                        if val is None or not in_exec(val) or abs(val - tva) > 0x20000 or not b0 or b0[0] in (0x00, 0xCC):
                            if step > 0 and i == 0:
                                continue
                            break
                        out_set.add(val)

    dt_path = os.path.join(OUT_DIR, 'dispatch_table.c')

    def load_emitted():
        em = set()
        if os.path.exists(dt_path):
            for m in pat_dt.finditer(open(dt_path).read()):
                em.add(int(m.group(1), 16))
        return em

    hook_seeds = set()
    man = json.load(open(os.path.join(BAKED_DIR, 'manifest.json')))
    for h in man.get('baked_hooks', []):
        if 'jmp_dest' in h:
            d = int(h['jmp_dest'], 16)
            if in_exec(d):
                hook_seeds.add(d)
        if 'target_va' in h and 'size' in h:
            ret_va = int(h['target_va'], 16) + int(h['size'])
            if in_exec(ret_va):
                hook_seeds.add(ret_va)
            cur = ret_va
            while in_exec(cur) and get_slice(cur, 1) == b'\x90':
                cur += 1
            if cur != ret_va and in_exec(cur):
                hook_seeds.add(cur)

    attempted = load_emitted() | set(all_roots)
    added = 0
    rounds = 0

    # Round 0: scan existing shards on disk once to seed closure
    pending = set(hook_seeds)
    for p in sorted(glob.glob(os.path.join(OUT_DIR, 'shard_*.c'))):
        txt = open(p).read()
        for m in pat_ref.finditer(txt):
            va = int(m.group(1), 16)
            if in_exec(va):
                pending.add(va)
        extract_jtbl_targets(txt, pending)
        parts = pat_fn.split(txt)
        for i in range(1, len(parts), 2):
            if int(parts[i], 16) >= 0x10000000:
                for gm in pat_gm_imm.finditer(parts[i + 1]):
                    gva = int(gm.group(1), 16)
                    if in_exec(gva):
                        pending.add(gva)

    todo = sorted(va for va in pending if va not in attempted)

    if todo:
        session = DedupSession(lifter)
        discovered_refs = set()
        discovered_jtbl = set()
        discovered_gm = set()
        scanned_ht_ivas = set()
        layout = None

        def extract_insn_targets(new_ivas):
            insns = session.insns
            for iva in new_ivas:
                rec = insns[iva]
                term_kind, payload = rec[1], rec[3]
                if term_kind not in _DIRECT_BR_KINDS and payload:
                    for m in pat_ref.finditer(payload):
                        va = int(m.group(1), 16)
                        if in_exec(va):
                            discovered_refs.add(va)
                    if term_kind == TERM_JMP_INDIR:
                        extract_jtbl_targets(payload, discovered_jtbl)

        while todo:
            rounds += 1
            added += len(todo)
            attempted.update(todo)
            all_roots.update(todo)

            if rounds == 1:
                new_ivas = session.add_roots(all_roots, jobs=args.jobs)
            else:
                new_ivas = session.add_roots(todo, jobs=1)
            extract_insn_targets(new_ivas)

            layout = session.build_layout()
            blocks, block_succs, _block_owner, owner_blocks, owner_entries = layout
            for evas in owner_entries.values():
                attempted.update(evas)

            insns = session.insns
            for owner_va, bvas in owner_blocks.items():
                if owner_va >= 0x10000000:
                    for bva in bvas:
                        for iva in blocks[bva]:
                            if iva not in scanned_ht_ivas:
                                scanned_ht_ivas.add(iva)
                                rec = insns[iva]
                                if rec[1] not in _DIRECT_BR_KINDS and rec[3]:
                                    for gm in pat_gm_imm.finditer(rec[3]):
                                        gva = int(gm.group(1), 16)
                                        if in_exec(gva):
                                            discovered_gm.add(gva)

            pending = set(hook_seeds) | discovered_refs | discovered_jtbl | discovered_gm
            for ft_va, br_va in block_succs.values():
                if ft_va is not None and ft_va not in blocks and in_exec(ft_va):
                    pending.add(ft_va)
                if br_va is not None and br_va not in blocks and in_exec(br_va):
                    pending.add(br_va)

            todo = sorted(va for va in pending if va not in attempted)

        res = session.emit(OUT_DIR, nshards=args.shards, layout=layout)
        dt_count = res['dispatch_entries']
    else:
        dt_count = len(load_emitted())

    if added > 0:
        open(funcs_path, 'w').write(json.dumps([f'0x{x:08x}' for x in sorted(all_roots)]))

    print(f"Closed {added} extra trampoline/call/jump-table targets in {rounds} rounds ({time.time()-t0:.1f}s, tables={len(scanned_tables)}). Total dispatch entries: {dt_count}")


if __name__ == '__main__':
    main()
