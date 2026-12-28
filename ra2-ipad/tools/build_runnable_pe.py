#!/usr/bin/env python3
"""
Builds a directly runnable Wine-testable baked PE pair in /workspace/ra2-ipad/baked_pe/:
  - gamemd-baked.exe  (all 69 HTEsport hooks statically baked, imports HTEsprtb.dll)
  - HTEsprtb.dll      (HTEsport.dll statically rebased to fixed 0x12000000, ASLR off,
                       DllMain runtime patching NOPed out so zero runtime code patching occurs)
"""
import hashlib
import os
import re
import struct
import sys

sys.path.insert(0, '/workspace/ra2-static-analysis')
from pe import parse

GAME_DIR = '/workspace/ra2ol/wine/prefix/drive_c/HTRA2Game'
HT_ASM = '/workspace/ra2-static-analysis/htesport.asm'
OUT_DIR = '/workspace/ra2-ipad/baked_pe'
NEW_DLL_BASE = 0x12000000
NEW_DLL_NAME = b'HTEsprtb.dll'  # exact same length (12 bytes) as b'HTEsport.dll'


def rva_to_off(info, rva):
    for s in info['sections']:
        if s['va'] <= rva < s['va'] + max(s['vs'], s['rs']):
            off = rva - s['va']
            return s['rp'] + off if off < s['rs'] else None
    return None


def main():
    exe_path = os.path.join(GAME_DIR, 'gamemd-spawn.exe')
    dll_path = os.path.join(GAME_DIR, 'HTEsport.dll')

    exe_raw = bytearray(open(exe_path, 'rb').read())
    dll_raw = bytearray(open(dll_path, 'rb').read())
    exe_info = parse(exe_path)
    dll_info = parse(dll_path)

    exe_ib = int(exe_info['imagebase'], 16)
    old_dll_ib = int(dll_info['imagebase'], 16)
    delta = NEW_DLL_BASE - old_dll_ib

    # --- 1. Statically rebase HTEsport.dll to NEW_DLL_BASE (0x12000000) ---
    e_lfanew = struct.unpack_from('<I', dll_raw, 0x3C)[0]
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
    # Set IMAGE_FILE_RELOCS_STRIPPED (0x0001) and zero Base Relocation Directory
    file_chars = struct.unpack_from('<H', dll_raw, e_lfanew + 0x16)[0]
    struct.pack_into('<H', dll_raw, e_lfanew + 0x16, file_chars | 0x0001)
    struct.pack_into('<II', dll_raw, e_lfanew + 0xA0, 0, 0)

    # --- 2. NOP out runtime patching in HTEsport DllMain (RVA 0x1e0fc..0x1e112) ---
    # Original bytes:
    #   1e0fc: e8 cf fb ff ff        call 0x1001dcd0   (68 .ttopoo patches)
    #   1e101: 68 39 c2 b7 00        push 0xb7c239
    #   1e106: 68 23 c2 b7 00        push 0xb7c223
    #   1e10b: e8 80 fc ff ff        call 0x1001dd90   (0xb7c223 -> 0xb7c239)
    #   1e110: 83 c4 10              add  esp, 0x10    (8 bytes from 3f5f2 + 8 bytes from 1dd90)
    dm_off = rva_to_off(dll_info, 0x1E0FC)
    expected = bytes.fromhex('e8cffbffff6839c2b7006823c2b700e880fcffff83c410')
    actual = bytes(dll_raw[dm_off:dm_off + len(expected)])
    assert actual == expected, f"DllMain mismatch: {actual.hex()}"
    patched_dm = (b'\x90' * 20) + b'\x83\xc4\x08'  # NOP 20 bytes + add esp, 8
    dll_raw[dm_off:dm_off + len(expected)] = patched_dm

    # --- 3. Resolve all 48 CRT jump initializers targeting NEW_DLL_BASE ---
    asm = open(HT_ASM, 'r').read()
    pat = re.compile(
        r'mov\s+eax,0x([0-9a-f]+)\n'
        r'\s*[0-9a-f]+:\s+[0-9a-f ]+\tsub\s+eax,0x([0-9a-f]+)\n'
        r'\s*[0-9a-f]+:\s+[0-9a-f ]+\tmov\s+ds:0x([0-9a-f]+),eax'
    )
    inits = {}
    for h_hex, sub_hex, dst_hex in pat.findall(asm):
        h_rebased = int(h_hex, 16) + delta
        sub = int(sub_hex, 16)
        dst_rebased = int(dst_hex, 16) + delta
        inits[dst_rebased] = (h_rebased, sub)

    # --- 4. Statically bake all 68 .ttopoo hooks + 0xb7c223 into gamemd-baked.exe ---
    ttopoo = next(s for s in dll_info['sections'] if s['name'] == '.ttopoo')
    i = 0
    hook_count = 0
    while i + 12 <= ttopoo['rs']:
        tgt, size, ptr_rebased = struct.unpack_from('<III', dll_raw, ttopoo['rp'] + i)
        if tgt == 0:
            break
        # Note: ptr was relocated to NEW_DLL_BASE during step 1!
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

    # --- 5. Patch gamemd-baked.exe import DLL name HTEsport.dll -> HTEsprtb.dll ---
    old_name = b'HTEsport.dll'
    idx = exe_raw.find(old_name)
    assert idx != -1, "HTEsport.dll import string not found in gamemd-spawn.exe"
    assert exe_raw.find(old_name, idx + 1) == -1, "Multiple HTEsport.dll strings found"
    exe_raw[idx:idx + len(old_name)] = NEW_DLL_NAME

    os.makedirs(OUT_DIR, exist_ok=True)
    out_exe = os.path.join(OUT_DIR, 'gamemd-baked.exe')
    out_dll = os.path.join(OUT_DIR, 'HTEsprtb.dll')
    open(out_exe, 'wb').write(exe_raw)
    open(out_dll, 'wb').write(dll_raw)

    print(f"Built {out_exe} ({len(exe_raw):,} bytes, sha256={hashlib.sha256(exe_raw).hexdigest()[:16]})")
    print(f"Built {out_dll} ({len(dll_raw):,} bytes, base=0x{NEW_DLL_BASE:08x}, relocs_applied={reloc_count}, sha256={hashlib.sha256(dll_raw).hexdigest()[:16]})")
    print(f"Hooks baked: {hook_count} (68 .ttopoo + 1 DllMain), DllMain runtime patching NOPed out.")


if __name__ == '__main__':
    main()
