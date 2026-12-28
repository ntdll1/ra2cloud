#!/usr/bin/env python3
"""
Phase 1 Offline Static Baker for RA2 (Ares=0) iPad Battle Client.
Produces flat virtual-address images for:
  - gamemd-spawn.exe @ 0x00400000 (with all 68 HTEsport .ttopoo hooks + 0xb7c223->0xb7c239 baked)
  - HTEsport.dll     @ 0x10000000 (preferred ImageBase, zero relocs needed)
  - manifest.json    (sections, entry points, combined IAT slots, baked hooks, hashes)
"""
import hashlib
import json
import os
import re
import struct
import sys

sys.path.insert(0, '/workspace/ra2-static-analysis')
from pe import parse

GAME_DIR = '/workspace/ra2ol/wine/prefix/drive_c/HTRA2Game'
HT_ASM = '/workspace/ra2-static-analysis/htesport.asm'
OUT_DIR = '/workspace/ra2-ipad/baked'


def load_pe_flat(path):
    raw = open(path, 'rb').read()
    info = parse(path)
    ib = int(info['imagebase'], 16)
    e_lfanew = struct.unpack_from('<I', raw, 0x3C)[0]
    size_of_image = struct.unpack_from('<I', raw, e_lfanew + 0x50)[0]
    size_of_headers = struct.unpack_from('<I', raw, e_lfanew + 0x54)[0]
    entry_rva = struct.unpack_from('<I', raw, e_lfanew + 0x28)[0]

    img = bytearray(size_of_image)
    img[:size_of_headers] = raw[:size_of_headers]
    secs = []
    for s in info['sections']:
        va, vs, rp, rs = s['va'], s['vs'], s['rp'], s['rs']
        copy_len = min(rs, size_of_image - va)
        if copy_len > 0:
            img[va:va + copy_len] = raw[rp:rp + copy_len]
        secs.append({
            'name': s['name'],
            'va': ib + va,
            'rva': va,
            'vsize': vs,
            'rsize': rs,
            'chars': s.get('chars', 0),
        })
    return img, ib, ib + entry_rva, secs, info


def parse_iat_slots(path):
    """Parse exact IAT VA -> (dll, name_or_ordinal) from PE import directory."""
    raw = open(path, 'rb').read()
    info = parse(path)
    ib = int(info['imagebase'], 16)
    e_lfanew = struct.unpack_from('<I', raw, 0x3C)[0]
    imp_rva, imp_size = struct.unpack_from('<II', raw, e_lfanew + 0x80)

    def rva_to_off(rva):
        for s in info['sections']:
            if s['va'] <= rva < s['va'] + max(s['vs'], s['rs']):
                off = rva - s['va']
                return s['rp'] + off if off < s['rs'] else None
        return None

    def read_cstr(rva):
        off = rva_to_off(rva)
        if off is None:
            return ''
        end = raw.index(b'\x00', off)
        return raw[off:end].decode('ascii', errors='replace')

    slots = []
    if imp_rva == 0:
        return slots
    off = rva_to_off(imp_rva)
    while True:
        ilt_rva, ts, fwd, name_rva, iat_rva = struct.unpack_from('<IIIII', raw, off)
        if ilt_rva == 0 and name_rva == 0 and iat_rva == 0:
            break
        dll = read_cstr(name_rva)
        thunk_rva = ilt_rva if ilt_rva else iat_rva
        t_off = rva_to_off(thunk_rva)
        idx = 0
        while True:
            val = struct.unpack_from('<I', raw, t_off + idx * 4)[0]
            if val == 0:
                break
            slot_va = ib + iat_rva + idx * 4
            if val & 0x80000000:
                sym = f'ord#{val & 0xFFFF}'
            else:
                sym = read_cstr(val + 2)
            slots.append({
                'va': slot_va,
                'va_hex': f'0x{slot_va:08x}',
                'dll': dll,
                'symbol': sym,
            })
            idx += 1
        off += 20
    return slots


def main():
    exe_path = os.path.join(GAME_DIR, 'gamemd-spawn.exe')
    dll_path = os.path.join(GAME_DIR, 'HTEsport.dll')

    exe_img, exe_ib, exe_entry, exe_secs, _ = load_pe_flat(exe_path)
    dll_img, dll_ib, dll_entry, dll_secs, _ = load_pe_flat(dll_path)

    # 1. Resolve all 48 CRT jump-offset initializers in HTEsport.dll (.data)
    asm = open(HT_ASM, 'r').read()
    pat = re.compile(
        r'mov\s+eax,0x([0-9a-f]+)\n'
        r'\s*[0-9a-f]+:\s+[0-9a-f ]+\tsub\s+eax,0x([0-9a-f]+)\n'
        r'\s*[0-9a-f]+:\s+[0-9a-f ]+\tmov\s+ds:0x([0-9a-f]+),eax'
    )
    inits = {}
    for h_hex, sub_hex, dst_hex in pat.findall(asm):
        h, sub, dst = int(h_hex, 16), int(sub_hex, 16), int(dst_hex, 16)
        inits[dst] = (h, sub)
        rel = (h - sub) & 0xFFFFFFFF
        struct.pack_into('<I', dll_img, dst - dll_ib, rel)

    # 2. Set HTEsport.dll saved hModule (ds:0x1009075c = 0x10000000)
    struct.pack_into('<I', dll_img, 0x1009075C - dll_ib, dll_ib)

    # 3. Apply all 68 .ttopoo hooks onto exe_img
    ttopoo = next(s for s in dll_secs if s['name'] == '.ttopoo')
    tb_off = ttopoo['rva']
    baked_hooks = []
    i = 0
    while i + 12 <= ttopoo['rsize']:
        tgt, size, ptr = struct.unpack_from('<III', dll_img, tb_off + i)
        if tgt == 0:
            break
        payload = bytes(dll_img[ptr - dll_ib:ptr - dll_ib + size])
        orig = bytes(exe_img[tgt - exe_ib:tgt - exe_ib + size])
        exe_img[tgt - exe_ib:tgt - exe_ib + size] = payload
        rec = {
            'target_va': f'0x{tgt:08x}',
            'size': size,
            'src_ptr': f'0x{ptr:08x}',
            'orig_hex': orig.hex(),
            'patched_hex': payload.hex(),
        }
        if (ptr + 1) in inits:
            h, sub = inits[ptr + 1]
            assert sub == tgt + 5
            rec['jmp_dest'] = f'0x{h:08x}'
        baked_hooks.append(rec)
        i += 12

    # 4. Apply DllMain extra patch: 0x1001dd90(0xb7c223, 0xb7c239) -> E9 rel32
    extra_tgt, extra_dst = 0x00B7C223, 0x00B7C239
    extra_orig = bytes(exe_img[extra_tgt - exe_ib:extra_tgt - exe_ib + 5])
    extra_payload = b'\xE9' + struct.pack('<i', extra_dst - (extra_tgt + 5))
    exe_img[extra_tgt - exe_ib:extra_tgt - exe_ib + 5] = extra_payload
    baked_hooks.append({
        'target_va': f'0x{extra_tgt:08x}',
        'size': 5,
        'src_ptr': 'DllMain:0x1001e10b',
        'orig_hex': extra_orig.hex(),
        'patched_hex': extra_payload.hex(),
        'jmp_dest': f'0x{extra_dst:08x}',
    })

    # 5. Extract full IAT maps
    exe_iat = parse_iat_slots(exe_path)
    dll_iat = parse_iat_slots(dll_path)

    os.makedirs(OUT_DIR, exist_ok=True)
    exe_out = os.path.join(OUT_DIR, 'gamemd_baked.bin')
    dll_out = os.path.join(OUT_DIR, 'htesport_baked.bin')
    open(exe_out, 'wb').write(exe_img)
    open(dll_out, 'wb').write(dll_img)

    manifest = {
        'modules': {
            'gamemd-spawn.exe': {
                'file': 'gamemd_baked.bin',
                'image_base': f'0x{exe_ib:08x}',
                'size_of_image': len(exe_img),
                'entry_point': f'0x{exe_entry:08x}',
                'sha256': hashlib.sha256(exe_img).hexdigest(),
                'sections': exe_secs,
                'iat_count': len(exe_iat),
                'iat': exe_iat,
            },
            'HTEsport.dll': {
                'file': 'htesport_baked.bin',
                'image_base': f'0x{dll_ib:08x}',
                'size_of_image': len(dll_img),
                'entry_point': f'0x{dll_entry:08x}',
                'sha256': hashlib.sha256(dll_img).hexdigest(),
                'sections': dll_secs,
                'iat_count': len(dll_iat),
                'iat': dll_iat,
            },
        },
        'crt_jump_inits_resolved': len(inits),
        'baked_hooks_count': len(baked_hooks),
        'baked_hooks': baked_hooks,
    }
    man_out = os.path.join(OUT_DIR, 'manifest.json')
    open(man_out, 'w').write(json.dumps(manifest, indent=2))

    print(f"Baked gamemd_baked.bin:   {len(exe_img):,} bytes @ 0x{exe_ib:08x} (entry 0x{exe_entry:08x}, IAT={len(exe_iat)})")
    print(f"Baked htesport_baked.bin: {len(dll_img):,} bytes @ 0x{dll_ib:08x} (entry 0x{dll_entry:08x}, IAT={len(dll_iat)})")
    print(f"Resolved CRT jmp inits:   {len(inits)}")
    print(f"Total hooks baked:        {len(baked_hooks)} (68 .ttopoo + 1 DllMain)")
    print(f"Manifest written to:      {man_out}")


if __name__ == '__main__':
    main()
