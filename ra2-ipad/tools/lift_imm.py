#!/usr/bin/env python3
"""Discover code-pointer immediate candidates + transitive closure and re-emit deduplicated shards."""
import glob, json, os, re, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lift_c import Lifter, BAKED_DIR, OUT_DIR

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

def prev_curr(va):
    s = lifter.get_slice(va - 1, 2)
    return (s[0], s[1]) if len(s) == 2 else (0, 0)

def scan_shards_for_imms():
    found = set()
    for p in sorted(glob.glob(os.path.join(OUT_DIR, 'shard_*.c'))):
        txt = open(p).read()
        for m in pat_imm.finditer(txt):
            va = int(m.group(1), 16)
            if lifter.in_exec(va):
                pb, b0 = prev_curr(va)
                if (va % 16 == 0 or pb in (0xCC, 0x90, 0xC3)) and b0 not in (0x00, 0xCC, 0x90):
                    found.add(va)
        for m in pat_ref.finditer(txt):
            rva = int(m.group(1), 16)
            if lifter.in_exec(rva):
                found.add(rva)
    return found

all_roots = set(existing)
added = 0
rounds = 0
while True:
    cand = scan_shards_for_imms()
    todo = sorted(va for va in cand if va not in attempted)
    if not todo:
        break
    rounds += 1
    added += len(todo)
    attempted.update(todo)
    all_roots.update(todo)
    lifter.lift_deduplicated(all_roots, OUT_DIR, nshards=64)
    if os.path.exists(dt_path):
        for m in pat_dt.finditer(open(dt_path).read()):
            attempted.add(int(m.group(1), 16))

if added > 0:
    open(funcs_path, 'w').write(json.dumps([f'0x{x:08x}' for x in sorted(all_roots)]))

dt_count = len(pat_dt.findall(open(dt_path).read())) if os.path.exists(dt_path) else 0
print(f"Discovered {added} immediate-target roots in {rounds} rounds ({time.time()-t0:.1f}s). Total roots: {len(all_roots)}, dispatch entries: {dt_count}")
