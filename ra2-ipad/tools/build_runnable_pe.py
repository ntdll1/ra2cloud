#!/usr/bin/env python3
"""
Builds a directly runnable Wine-testable baked PE pair in baked_pe/:
  - gamemd-baked.exe  (all 69 HTEsport hooks statically baked, imports HTEsprtb.dll)
  - HTEsprtb.dll      (HTEsport.dll statically rebased to fixed 0x12000000, ASLR off,
                       DllMain runtime patching NOPed out so zero runtime code patching occurs)
"""
import argparse
import hashlib
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pe_utils import find_crt_jmp_inits, parse_pe32, rva_to_off

_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
DEFAULT_GAME_DIR = os.environ.get('RA2_GAME_DIR', '/workspace/HTRA2Game')
DEFAULT_OUT_DIR = os.environ.get('RA2_BAKED_PE_DIR', os.path.join(_ROOT, 'baked_pe'))
NEW_DLL_BASE = 0x12000000
NEW_DLL_NAME = b'HTEsprtb.dll'  # exact same length (12 bytes) as b'HTEsport.dll'


def main():
    ap = argparse.ArgumentParser(description='Build Wine-testable baked PE pair (gamemd-baked.exe + HTEsprtb.dll)')
    ap.add_argument('--game-dir', default=DEFAULT_GAME_DIR, help='Path to HTRA2Game directory')
    ap.add_argument('--out-dir', default=DEFAULT_OUT_DIR, help='Output directory for baked PE pair')
    ap.add_argument('--ht-asm', default=os.environ.get('RA2_HT_ASM') or None,
                    help='Optional objdump listing of HTEsport.dll (auto-scanned from DLL binary if omitted)')
    args = ap.parse_args()

    exe_path = os.path.join(args.game_dir, 'gamemd-spawn.exe')
    dll_path = os.path.join(args.game_dir, 'HTEsport.dll')

    with open(exe_path, 'rb') as f:
        exe_raw = bytearray(f.read())
    with open(dll_path, 'rb') as f:
        dll_orig = f.read()
    dll_raw = bytearray(dll_orig)

    exe_info = parse_pe32(exe_raw)
    dll_info = parse_pe32(dll_orig)

    exe_ib = exe_info['image_base_int']
    old_dll_ib = dll_info['image_base_int']
    delta = NEW_DLL_BASE - old_dll_ib

    # Resolve all 48 CRT jump initializers from original (unrebased) HTEsport.dll first
    raw_inits = find_crt_jmp_inits(
        dll_orig, dll_info,
        exe_ib=exe_ib, exe_size=exe_info['size_of_image'],
        asm_path=args.ht_asm,
    )
    inits = {
        (dst + delta) & 0xFFFFFFFF: ((h + delta) & 0xFFFFFFFF, sub)
        for dst, (h, sub) in raw_inits.items()
    }

    # --- 1. Statically rebase HTEsport.dll to NEW_DLL_BASE (0x12000000) ---
    e_lfanew = dll_info['e_lfanew']
    reloc_rva, reloc_sz = struct.unpack_from('<II', dll_raw, e_lfanew + 0xA0)
    reloc_off = rva_to_off(dll_info, reloc_rva)

    pos = 0
    reloc_count = 0
    while pos < reloc_sz:
        page_rva, blk_sz = struct.unpack_from('<II', dll_raw, reloc_off + pos)
        if blk_sz == 0:
            break
        n_entries = (blk_sz - 8) // 2
        for k in range(n_entries):
            entry = struct.unpack_from('<H', dll_raw, reloc_off + pos + 8 + k * 2)[0]
            rtype = entry >> 12
            roff = entry & 0x0FFF
            if rtype == 0:
                continue
            assert rtype == 3, f"Unexpected reloc type {rtype}"
            target_rva = page_rva + roff
            target_off = rva_to_off(dll_info, target_rva)
            assert target_off is not None, f"Unmapped reloc RVA 0x{target_rva:x}"
            old_val = struct.unpack_from('<I', dll_raw, target_off)[0]
            struct.pack_into('<I', dll_raw, target_off, (old_val + delta) & 0xFFFFFFFF)
            reloc_count += 1
        pos += blk_sz

    # Update PE ImageBase, disable ASLR (DYNAMIC_BASE 0x40), strip reloc dir so loader keeps 0x12000000
    struct.pack_into('<I', dll_raw, e_lfanew + 0x34, NEW_DLL_BASE)
    dll_chars = struct.unpack_from('<H', dll_raw, e_lfanew + 0x5E)[0]
    struct.pack_into('<H', dll_raw, e_lfanew + 0x5E, dll_chars & ~0x0040)
    file_chars = struct.unpack_from('<H', dll_raw, e_lfanew + 0x16)[0]
    struct.pack_into('<H', dll_raw, e_lfanew + 0x16, file_chars | 0x0001)
    struct.pack_into('<II', dll_raw, e_lfanew + 0xA0, 0, 0)

    # --- 2. NOP out runtime patching in HTEsport DllMain (RVA 0x1e0fc..0x1e112) ---
    dm_off = rva_to_off(dll_info, 0x1E0FC)
    expected = bytes.fromhex('e8cffbffff6839c2b7006823c2b700e880fcffff83c410')
    actual = bytes(dll_raw[dm_off:dm_off + len(expected)])
    assert actual == expected, f"DllMain mismatch: {actual.hex()}"
    patched_dm = (b'\x90' * 20) + b'\x83\xc4\x08'
    dll_raw[dm_off:dm_off + len(expected)] = patched_dm

    # --- 3. Statically bake all 68 .ttopoo hooks + 0xb7c223 into gamemd-baked.exe ---
    ttopoo = next(s for s in dll_info['sections'] if s['name'] == '.ttopoo')
    i = 0
    hook_count = 0
    while i + 12 <= ttopoo['rs']:
        tgt, size, ptr_rebased = struct.unpack_from('<III', dll_raw, ttopoo['rp'] + i)
        if tgt == 0:
            break
        ptr_rva = ptr_rebased - NEW_DLL_BASE
        ptr_off = rva_to_off(dll_info, ptr_rva)
        payload = bytearray(dll_raw[ptr_off:ptr_off + size]) if ptr_off is not None else bytearray(size)
        if (ptr_rebased + 1) in inits:
            h_rebased, sub = inits[ptr_rebased + 1]
            assert sub == tgt + 5
            rel = (h_rebased - sub) & 0xFFFFFFFF
            struct.pack_into('<I', payload, 1, rel)
        exe_off = rva_to_off(exe_info, tgt - exe_ib)
        assert exe_off is not None, f"Unmapped exe target 0x{tgt:08x}"
        exe_raw[exe_off:exe_off + size] = payload
        hook_count += 1
        i += 12

    # Extra DllMain hook: 0xb7c223 -> 0xb7c239
    ex_off = rva_to_off(exe_info, 0x00B7C223 - exe_ib)
    exe_raw[ex_off:ex_off + 5] = b'\xE9' + struct.pack('<i', 0x00B7C239 - (0x00B7C223 + 5))
    hook_count += 1

    # --- 4. Patch gamemd-baked.exe import DLL name HTEsport.dll -> HTEsprtb.dll ---
    old_name = b'HTEsport.dll'
    idx = exe_raw.find(old_name)
    assert idx != -1, "HTEsport.dll import string not found in gamemd-spawn.exe"
    assert exe_raw.find(old_name, idx + 1) == -1, "Multiple HTEsport.dll strings found"
    exe_raw[idx:idx + len(old_name)] = NEW_DLL_NAME

    os.makedirs(args.out_dir, exist_ok=True)
    out_exe = os.path.join(args.out_dir, 'gamemd-baked.exe')
    out_dll = os.path.join(args.out_dir, 'HTEsprtb.dll')
    with open(out_exe, 'wb') as f:
        f.write(exe_raw)
    with open(out_dll, 'wb') as f:
        f.write(dll_raw)

    print(f"Built {out_exe} ({len(exe_raw):,} bytes, sha256={hashlib.sha256(exe_raw).hexdigest()[:16]})")
    print(f"Built {out_dll} ({len(dll_raw):,} bytes, base=0x{NEW_DLL_BASE:08x}, relocs_applied={reloc_count}, sha256={hashlib.sha256(dll_raw).hexdigest()[:16]})")
    print(f"Hooks baked: {hook_count} (68 .ttopoo + 1 DllMain), DllMain runtime patching NOPed out.")


if __name__ == '__main__':
    main()
