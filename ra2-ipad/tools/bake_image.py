#!/usr/bin/env python3
"""
Phase 1 Offline Static Baker for RA2 (Ares=0) iPad Battle Client.
Produces flat virtual-address images for:
  - gamemd-spawn.exe @ 0x00400000 (with all 68 HTEsport .ttopoo hooks + 0xb7c223->0xb7c239 baked)
  - HTEsport.dll     @ 0x10000000 (preferred ImageBase, zero relocs needed)
  - manifest.json    (sections, entry points, combined IAT slots, baked hooks, hashes)
"""
import argparse
import hashlib
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pe_utils import find_crt_jmp_inits, parse_pe32, rva_to_off

_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
DEFAULT_GAME_DIR = os.environ.get('RA2_GAME_DIR', '/workspace/HTRA2Game')
DEFAULT_OUT_DIR = os.environ.get('RA2_BAKED_DIR', os.path.join(_ROOT, 'baked'))


def load_pe_flat(path):
    with open(path, 'rb') as f:
        raw = f.read()
    info = parse_pe32(raw)
    ib = info['image_base_int']
    size_of_image = info['size_of_image']
    size_of_headers = info['size_of_headers']
    entry_rva = info['entry_rva']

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
    return raw, img, ib, ib + entry_rva, secs, info


def parse_iat_slots(raw, info):
    """Parse exact IAT VA -> (dll, name_or_ordinal) from PE import directory."""
    ib = info['image_base_int']
    e_lfanew = info['e_lfanew']
    imp_rva, _imp_size = struct.unpack_from('<II', raw, e_lfanew + 0x80)

    def read_cstr(rva):
        off = rva_to_off(info, rva)
        if off is None:
            return ''
        end = raw.index(b'\x00', off)
        return raw[off:end].decode('ascii', errors='replace')

    slots = []
    if imp_rva == 0:
        return slots
    off = rva_to_off(info, imp_rva)
    while True:
        ilt_rva, _ts, _fwd, name_rva, iat_rva = struct.unpack_from('<IIIII', raw, off)
        if ilt_rva == 0 and name_rva == 0 and iat_rva == 0:
            break
        dll = read_cstr(name_rva)
        thunk_rva = ilt_rva if ilt_rva else iat_rva
        t_off = rva_to_off(info, thunk_rva)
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
    ap = argparse.ArgumentParser(description='Offline static baker for gamemd-spawn.exe + HTEsport.dll')
    ap.add_argument('--game-dir', default=DEFAULT_GAME_DIR, help='Path to HTRA2Game directory')
    ap.add_argument('--out-dir', default=DEFAULT_OUT_DIR, help='Output directory for baked images')
    ap.add_argument('--ht-asm', default=os.environ.get('RA2_HT_ASM') or None,
                    help='Optional objdump listing of HTEsport.dll (auto-scanned from DLL binary if omitted)')
    args = ap.parse_args()

    exe_path = os.path.join(args.game_dir, 'gamemd-spawn.exe')
    dll_path = os.path.join(args.game_dir, 'HTEsport.dll')

    exe_raw, exe_img, exe_ib, exe_entry, exe_secs, exe_info = load_pe_flat(exe_path)
    dll_raw, dll_img, dll_ib, dll_entry, dll_secs, dll_info = load_pe_flat(dll_path)

    # 1. Resolve all 48 CRT jump-offset initializers directly from HTEsport.dll (.text)
    inits = find_crt_jmp_inits(
        dll_raw, dll_info,
        exe_ib=exe_ib, exe_size=len(exe_img),
        asm_path=args.ht_asm,
    )
    for dst, (h, sub) in inits.items():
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
    exe_iat = parse_iat_slots(exe_raw, exe_info)
    dll_iat = parse_iat_slots(dll_raw, dll_info)

    os.makedirs(args.out_dir, exist_ok=True)
    exe_out = os.path.join(args.out_dir, 'gamemd_baked.bin')
    dll_out = os.path.join(args.out_dir, 'htesport_baked.bin')
    with open(exe_out, 'wb') as f:
        f.write(exe_img)
    with open(dll_out, 'wb') as f:
        f.write(dll_img)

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
    man_out = os.path.join(args.out_dir, 'manifest.json')
    with open(man_out, 'w', encoding='utf-8') as f:
        json.dump(manifest, f, indent=2)

    print(f"Baked gamemd_baked.bin:   {len(exe_img):,} bytes @ 0x{exe_ib:08x} (entry 0x{exe_entry:08x}, IAT={len(exe_iat)})")
    print(f"Baked htesport_baked.bin: {len(dll_img):,} bytes @ 0x{dll_ib:08x} (entry 0x{dll_entry:08x}, IAT={len(dll_iat)})")
    print(f"Resolved CRT jmp inits:   {len(inits)}")
    print(f"Total hooks baked:        {len(baked_hooks)} (68 .ttopoo + 1 DllMain)")
    print(f"Manifest written to:      {man_out}")


if __name__ == '__main__':
    main()
