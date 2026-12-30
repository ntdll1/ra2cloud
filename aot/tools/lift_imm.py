#!/usr/bin/env python3
"""Discover code-pointer immediate candidates + transitive closure and emit deduplicated shards once."""
import argparse
import glob
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lift_c import (
    Lifter,
    DedupSession,
    BAKED_DIR,
    OUT_DIR,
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
    existing = {int(x, 16) for x in json.load(open(funcs_path))} if os.path.exists(funcs_path) else set()

    attempted = set(existing)
    pat_dt = re.compile(r'\{\s*0x([0-9a-f]{8})u,\s*fn_')
    pat_imm = re.compile(r'0x([4-7b][0-9a-f]{5}|00[4-7b][0-9a-f]{5}|100[0-9a-f]{5})u')
    pat_ref = re.compile(r'(?:ra2_dispatch_(?:jmp|call)|ra2_tail_jmp)\(c, 0x([0-9a-f]+)u\)')

    dt_path = os.path.join(OUT_DIR, 'dispatch_table.c')
    if os.path.exists(dt_path):
        for m in pat_dt.finditer(open(dt_path).read()):
            attempted.add(int(m.group(1), 16))

    in_exec = lifter.in_exec
    get_slice = lifter.get_slice

    def prev_curr(va):
        s = get_slice(va - 1, 2)
        return (s[0], s[1]) if len(s) == 2 else (0, 0)

    def scan_text_for_imms(txt, out_set):
        for m in pat_imm.finditer(txt):
            va = int(m.group(1), 16)
            if in_exec(va):
                pb, b0 = prev_curr(va)
                if (va % 16 == 0 or pb in (0xCC, 0x90, 0xC3)) and b0 not in (0x00, 0xCC, 0x90):
                    out_set.add(va)
        for m in pat_ref.finditer(txt):
            rva = int(m.group(1), 16)
            if in_exec(rva):
                out_set.add(rva)

    def scan_shards_for_imms():
        found = set()
        for p in sorted(glob.glob(os.path.join(OUT_DIR, 'shard_*.c'))):
            scan_text_for_imms(open(p).read(), found)
        return found

    all_roots = set(existing)
    added = 0
    rounds = 0

    # Round 0: scan existing shards on disk once to seed closure
    cand = scan_shards_for_imms()
    todo = sorted(va for va in cand if va not in attempted)

    if todo:
        session = DedupSession(lifter)
        discovered_cands = set()
        layout = None

        def extract_insn_cands(new_ivas):
            insns = session.insns
            for iva in new_ivas:
                rec = insns[iva]
                if rec[1] not in _DIRECT_BR_KINDS and rec[3]:
                    scan_text_for_imms(rec[3], discovered_cands)

        while todo:
            rounds += 1
            added += len(todo)
            attempted.update(todo)
            all_roots.update(todo)

            if rounds == 1:
                new_ivas = session.add_roots(all_roots, jobs=args.jobs)
            else:
                new_ivas = session.add_roots(todo, jobs=1)
            extract_insn_cands(new_ivas)

            layout = session.build_layout()
            blocks, block_succs, _block_owner, _owner_blocks, owner_entries = layout
            for evas in owner_entries.values():
                attempted.update(evas)

            pending = set(discovered_cands)
            for ft_va, br_va in block_succs.values():
                if ft_va is not None and ft_va not in blocks and in_exec(ft_va):
                    pending.add(ft_va)
                if br_va is not None and br_va not in blocks and in_exec(br_va):
                    pending.add(br_va)

            todo = sorted(va for va in pending if va not in attempted)

        res = session.emit(OUT_DIR, nshards=args.shards, layout=layout)
        dt_count = res['dispatch_entries']
    else:
        dt_count = len(pat_dt.findall(open(dt_path).read())) if os.path.exists(dt_path) else 0

    if added > 0:
        open(funcs_path, 'w').write(json.dumps([f'0x{x:08x}' for x in sorted(all_roots)]))

    print(f"Discovered {added} immediate-target roots in {rounds} rounds ({time.time()-t0:.1f}s). Total roots: {len(all_roots)}, dispatch entries: {dt_count}")


if __name__ == '__main__':
    main()
