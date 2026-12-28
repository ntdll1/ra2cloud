#!/usr/bin/env python3
"""Close all missing literal ra2_dispatch_jmp / ra2_dispatch_call and jump-table targets into shard_extra_0..7.c."""
import glob, json, os, re, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lift_c import Lifter, BAKED_DIR, OUT_DIR

lifter = Lifter()
funcs_path = os.path.join(BAKED_DIR, 'functions.json')
existing = set(int(x, 16) for x in json.load(open(funcs_path)))
for ep in (0x007CD80F, 0x1003443B):
    existing.add(ep)

def read_u32(va):
    s = lifter.get_slice(va, 4)
    if len(s) == 4:
        return struct.unpack_from('<I', s, 0)[0]
    return None

# Gather all already-emitted function VAs from all shard_*.c except shard_extra*.c
emitted = set()
pat_fn = re.compile(r'^void fn_([0-9a-f]{8})\(CPU \*c\)', re.M)
pat_ref = re.compile(r'ra2_dispatch_(?:jmp|call)\(c, 0x([0-9a-f]+)u\)')
pat_jtbl = re.compile(r'ra2_dispatch_jmp\(c, (mem_r32\([^;]+)\);')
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
                    b0 = lifter.get_slice(val, 1) if val is not None else b''
                    if val is None or not lifter.in_exec(val) or abs(val - tva) > 0x20000 or not b0 or b0[0] in (0x00, 0xCC):
                        if step > 0 and i == 0:
                            continue
                        break
                    out_set.add(val)

pending = set()
man = json.load(open(os.path.join(BAKED_DIR, 'manifest.json')))
for h in man.get('baked_hooks', []):
    if 'jmp_dest' in h:
        d = int(h['jmp_dest'], 16)
        if lifter.in_exec(d):
            pending.add(d)
    if 'target_va' in h and 'size' in h:
        ret_va = int(h['target_va'], 16) + int(h['size'])
        if lifter.in_exec(ret_va):
            pending.add(ret_va)
        cur = ret_va
        while lifter.in_exec(cur) and lifter.get_slice(cur, 1) == b'\x90':
            cur += 1
        if cur != ret_va and lifter.in_exec(cur):
            pending.add(cur)
for p in sorted(glob.glob(os.path.join(OUT_DIR, 'shard_*.c'))):
    bn = os.path.basename(p)
    if bn == 'shard_extra.c' or bn.startswith('shard_extra_'):
        continue
    txt = open(p).read()
    for m in pat_fn.finditer(txt):
        emitted.add(int(m.group(1), 16))
    for m in pat_ref.finditer(txt):
        va = int(m.group(1), 16)
        if lifter.in_exec(va):
            pending.add(va)
    extract_jtbl_targets(txt, pending)
    # Any immediate in HTEsport.dll (>= 0x10000000) pointing into gamemd .text is a hook return/call target
    parts = pat_fn.split(txt)
    for i in range(1, len(parts), 2):
        if int(parts[i], 16) >= 0x10000000:
            for gm in pat_gm_imm.finditer(parts[i + 1]):
                gva = int(gm.group(1), 16)
                if lifter.in_exec(gva):
                    pending.add(gva)

nshards = 8
header = '#include "../runtime/cpu_state.h"\n#include "../runtime/mem.h"\n#include "../runtime/x87_fpu.h"\n\n'
bufs = [[header] for _ in range(nshards)]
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
            bufs[len(extra_vas) % nshards].append(code + '\n')
            emitted.add(va)
            extra_vas.append(va)
            for m in pat_ref.finditer(code):
                rva = int(m.group(1), 16)
                if lifter.in_exec(rva):
                    new_refs.add(rva)
            extract_jtbl_targets(code, new_refs)
    pending = new_refs

stale = os.path.join(OUT_DIR, 'shard_extra.c')
if os.path.exists(stale):
    os.remove(stale)
for i in range(nshards):
    open(os.path.join(OUT_DIR, f'shard_extra_{i}.c'), 'w').write(''.join(bufs[i]))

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

print(f"Closed {len(extra_vas)} extra trampoline/call/jump-table targets into {nshards} shards in {rounds} rounds (tables={len(scanned_tables)}). Total functions: {len(all_vas)}")
