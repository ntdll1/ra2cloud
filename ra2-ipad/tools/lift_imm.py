#!/usr/bin/env python3
"""Lift all code-pointer immediate candidates + transitive closure into shard_imm_0..7.c."""
import glob, json, os, re, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lift_c import Lifter, BAKED_DIR, OUT_DIR

t0 = time.time()
lifter = Lifter()
funcs_path = os.path.join(BAKED_DIR, 'functions.json')

emitted = set()
pat_fn = re.compile(r'^void fn_([0-9a-f]{8})\(CPU \*c\)', re.M)
pat_imm = re.compile(r'0x([4-7b][0-9a-f]{5}|00[4-7b][0-9a-f]{5}|100[0-9a-f]{5})u')
pat_ref = re.compile(r'ra2_dispatch_(?:jmp|call)\(c, 0x([0-9a-f]+)u\)')

def prev_curr(va):
    s = lifter.get_slice(va - 1, 2)
    return (s[0], s[1]) if len(s) == 2 else (0, 0)

pending = set()
for p in sorted(glob.glob(os.path.join(OUT_DIR, 'shard_*.c'))):
    if 'shard_imm_' in p:
        continue
    txt = open(p).read()
    for m in pat_fn.finditer(txt):
        emitted.add(int(m.group(1), 16))
    for m in pat_imm.finditer(txt):
        va = int(m.group(1), 16)
        if lifter.in_exec(va):
            pb, b0 = prev_curr(va)
            if (va % 16 == 0 or pb in (0xCC, 0x90, 0xC3)) and b0 not in (0x00, 0xCC, 0x90):
                pending.add(va)

nshards = 8
header = '#include "../runtime/cpu_state.h"\n#include "../runtime/mem.h"\n#include "../runtime/x87_fpu.h"\n\n'
bufs = [[header] for _ in range(nshards)]
added = 0
rounds = 0
while True:
    todo = sorted(va for va in pending if va not in emitted)
    if not todo:
        break
    rounds += 1
    new_refs = set()
    for va in todo:
        code = lifter.lift_function(va)
        if code:
            bufs[added % nshards].append(code + '\n')
            emitted.add(va)
            added += 1
            for m in pat_ref.finditer(code):
                rva = int(m.group(1), 16)
                if lifter.in_exec(rva):
                    new_refs.add(rva)
    pending = new_refs

for i in range(nshards):
    open(os.path.join(OUT_DIR, f'shard_imm_{i}.c'), 'w').write(''.join(bufs[i]))

all_vas = sorted(emitted)
open(funcs_path, 'w').write(json.dumps([f'0x{x:08x}' for x in all_vas]))

dt_path = os.path.join(OUT_DIR, 'dispatch_table.c')
with open(dt_path, 'w') as f:
    f.write('#include "../runtime/cpu_state.h"\n\n')
    f.write('typedef struct { uint32_t va; lifted_fn_t fn; } ra2_fn_entry_t;\n\n')
    for va in all_vas:
        f.write(f'void fn_{va:08x}(CPU *c);\n')
    f.write('\nconst ra2_fn_entry_t ra2_fn_table[] = {\n')
    for va in all_vas:
        f.write(f'    {{ 0x{va:08x}u, fn_{va:08x} }},\n')
    f.write('};\n')
    f.write(f'const size_t ra2_fn_table_count = {len(all_vas)}u;\n')

print(f"Lifted {added} immediate-target functions in {rounds} rounds ({time.time()-t0:.1f}s). Total functions: {len(all_vas)}")
