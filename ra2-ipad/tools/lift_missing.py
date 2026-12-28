#!/usr/bin/env python3
"""Close all missing literal ra2_dispatch_jmp / ra2_dispatch_call targets into shard_extra.c."""
import glob, json, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lift_c import Lifter, BAKED_DIR, OUT_DIR

lifter = Lifter()
funcs_path = os.path.join(BAKED_DIR, 'functions.json')
existing = set(int(x, 16) for x in json.load(open(funcs_path)))
for ep in (0x007CD80F, 0x1003443B):
    existing.add(ep)

# Gather all already-emitted function VAs from shard_00..63.c
emitted = set()
pat_fn = re.compile(r'^void fn_([0-9a-f]{8})\(CPU \*c\)', re.M)
pat_ref = re.compile(r'ra2_dispatch_(?:jmp|call)\(c, 0x([0-9a-f]+)u\)')

pending = set()
for p in sorted(glob.glob(os.path.join(OUT_DIR, 'shard_[0-9][0-9].c'))):
    txt = open(p).read()
    for m in pat_fn.finditer(txt):
        emitted.add(int(m.group(1), 16))
    for m in pat_ref.finditer(txt):
        va = int(m.group(1), 16)
        if lifter.in_exec(va):
            pending.add(va)

extra_chunks = ['#include "../runtime/cpu_state.h"\n#include "../runtime/mem.h"\n#include "../runtime/x87_fpu.h"\n\n']
extra_vas = []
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
            extra_chunks.append(code + '\n')
            emitted.add(va)
            extra_vas.append(va)
            for m in pat_ref.finditer(code):
                rva = int(m.group(1), 16)
                if lifter.in_exec(rva):
                    new_refs.add(rva)
    pending = new_refs

open(os.path.join(OUT_DIR, 'shard_extra.c'), 'w').write(''.join(extra_chunks))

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

print(f"Closed {len(extra_vas)} extra trampoline/call targets in {rounds} rounds. Total functions: {len(all_vas)}")
