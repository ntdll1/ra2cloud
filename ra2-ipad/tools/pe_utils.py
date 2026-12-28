#!/usr/bin/env python3
"""
Pure-stdlib PE32 parser and HTEsport.dll CRT jump-initializer scanner.
Replaces the external /workspace/ra2-static-analysis dependency for
bake_image.py and build_runnable_pe.py.
"""
import re
import struct


def parse_pe32(path_or_bytes):
    """Parse minimal PE32 headers and section table using Python stdlib only."""
    if isinstance(path_or_bytes, (bytes, bytearray, memoryview)):
        raw = bytes(path_or_bytes)
    else:
        with open(path_or_bytes, 'rb') as f:
            raw = f.read()

    if len(raw) < 0x40 or raw[:2] != b'MZ':
        raise ValueError('Not a valid MZ/PE file')
    e_lfanew = struct.unpack_from('<I', raw, 0x3C)[0]
    if raw[e_lfanew:e_lfanew + 4] != b'PE\x00\x00':
        raise ValueError('Missing PE signature')

    coff_off = e_lfanew + 4
    _machine, num_sections, _ts, _sym_ptr, _num_syms, opt_size, file_chars = (
        struct.unpack_from('<HHIIIHH', raw, coff_off)
    )
    opt_off = coff_off + 20
    magic = struct.unpack_from('<H', raw, opt_off)[0]
    if magic != 0x10B:
        raise ValueError(f'Unsupported PE optional header magic 0x{magic:x} (expected PE32 0x10b)')

    entry_rva = struct.unpack_from('<I', raw, opt_off + 0x10)[0]
    image_base = struct.unpack_from('<I', raw, opt_off + 0x1C)[0]
    size_of_image = struct.unpack_from('<I', raw, opt_off + 0x38)[0]
    size_of_headers = struct.unpack_from('<I', raw, opt_off + 0x3C)[0]

    sec_off = opt_off + opt_size
    sections = []
    for i in range(num_sections):
        off = sec_off + i * 40
        name_raw = raw[off:off + 8]
        name = name_raw.split(b'\x00', 1)[0].decode('ascii', errors='replace')
        vs, va, rs, rp, _p_rel, _p_ln, _n_rel, _n_ln, chars = struct.unpack_from(
            '<IIIIIIHHI', raw, off + 8
        )
        sections.append({
            'name': name,
            'va': va,
            'vs': vs,
            'rp': rp,
            'rs': rs,
            'chars': chars,
        })

    return {
        'e_lfanew': e_lfanew,
        'file_chars': file_chars,
        'imagebase': f'0x{image_base:08x}',
        'image_base_int': image_base,
        'entry_rva': entry_rva,
        'size_of_image': size_of_image,
        'size_of_headers': size_of_headers,
        'sections': sections,
    }


def rva_to_off(info, rva):
    for s in info['sections']:
        if s['va'] <= rva < s['va'] + max(s['vs'], s['rs']):
            off = rva - s['va']
            return s['rp'] + off if off < s['rs'] else None
    return None


def find_crt_jmp_inits(dll_raw, dll_info, exe_ib=0x00400000, exe_size=0x01000000, asm_path=None):
    """
    Find all HTEsport.dll CRT static initializers of the form:
        mov eax, <handler_va>       (B8 imm32)
        sub eax, <exe_site_va + 5>  (2D imm32  or  81 E8 imm32)
        mov ds:<dst_va>, eax        (A3 imm32)
    Scans executable sections of HTEsport.dll directly (no objdump/asm file needed).
    Returns dict: dst_va -> (handler_va, sub_va).
    """
    if asm_path:
        with open(asm_path, 'r', encoding='utf-8', errors='replace') as f:
            asm = f.read()
        pat = re.compile(
            r'mov\s+eax,0x([0-9a-f]+)\n'
            r'\s*[0-9a-f]+:\s+[0-9a-f ]+\tsub\s+eax,0x([0-9a-f]+)\n'
            r'\s*[0-9a-f]+:\s+[0-9a-f ]+\tmov\s+ds:0x([0-9a-f]+),eax'
        )
        return {
            int(dst_hex, 16): (int(h_hex, 16), int(sub_hex, 16))
            for h_hex, sub_hex, dst_hex in pat.findall(asm)
        }

    dll_ib = dll_info['image_base_int']
    dll_end = dll_ib + dll_info['size_of_image']
    exe_end = exe_ib + exe_size

    inits = {}
    for s in dll_info['sections']:
        # IMAGE_SCN_MEM_EXECUTE (0x20000000) or .text
        if not ((s['chars'] & 0x20000000) or s['name'] == '.text'):
            continue
        code = memoryview(dll_raw)[s['rp']:s['rp'] + s['rs']]
        n = len(code)
        pos = 0
        while pos + 15 <= n:
            if code[pos] == 0xB8:
                h = struct.unpack_from('<I', code, pos + 1)[0]
                if dll_ib <= h < dll_end:
                    # Short form: 2D <sub32> A3 <dst32>
                    if code[pos + 5] == 0x2D and code[pos + 10] == 0xA3:
                        sub = struct.unpack_from('<I', code, pos + 6)[0]
                        dst = struct.unpack_from('<I', code, pos + 11)[0]
                        if exe_ib <= sub < exe_end and dll_ib <= dst < dll_end:
                            inits[dst] = (h, sub)
                            pos += 15
                            continue
                    # Long form: 81 E8 <sub32> A3 <dst32>
                    if pos + 16 <= n and code[pos + 5] == 0x81 and code[pos + 6] == 0xE8 and code[pos + 11] == 0xA3:
                        sub = struct.unpack_from('<I', code, pos + 7)[0]
                        dst = struct.unpack_from('<I', code, pos + 12)[0]
                        if exe_ib <= sub < exe_end and dll_ib <= dst < dll_end:
                            inits[dst] = (h, sub)
                            pos += 16
                            continue
            pos += 1
    return inits


def _self_test():
    # Construct a minimal synthetic PE32 in memory with two CRT jmp inits
    buf = bytearray(0x600)
    buf[0:2] = b'MZ'
    e_lfanew = 0x80
    struct.pack_into('<I', buf, 0x3C, e_lfanew)
    buf[e_lfanew:e_lfanew + 4] = b'PE\x00\x00'
    # COFF: machine=0x14c, num_sections=2, opt_size=0xE0, chars=0x2102
    struct.pack_into('<HHIIIHH', buf, e_lfanew + 4, 0x14C, 2, 0, 0, 0, 0xE0, 0x2102)
    opt = e_lfanew + 24
    struct.pack_into('<H', buf, opt, 0x10B)
    struct.pack_into('<I', buf, opt + 0x10, 0x1000)       # entry_rva
    struct.pack_into('<I', buf, opt + 0x1C, 0x10000000)   # image_base
    struct.pack_into('<I', buf, opt + 0x38, 0x00100000)   # size_of_image
    struct.pack_into('<I', buf, opt + 0x3C, 0x200)        # size_of_headers
    sec = opt + 0xE0
    # .text @ RVA 0x1000, raw 0x200, size 0x200, exec
    buf[sec:sec + 8] = b'.text\x00\x00\x00'
    struct.pack_into('<IIIIIIHHI', buf, sec + 8, 0x200, 0x1000, 0x200, 0x200, 0, 0, 0, 0, 0x60000020)
    # .data @ RVA 0x2000, raw 0x400, size 0x200
    buf[sec + 40:sec + 48] = b'.data\x00\x00\x00'
    struct.pack_into('<IIIIIIHHI', buf, sec + 48, 0x200, 0x2000, 0x200, 0x400, 0, 0, 0, 0, 0xC0000040)

    # Emit 2D form and 81 E8 form into .text
    code = (
        b'\xB8' + struct.pack('<I', 0x10012345) +
        b'\x2D' + struct.pack('<I', 0x00555555) +
        b'\xA3' + struct.pack('<I', 0x10002010) +
        b'\x90\x90' +
        b'\xB8' + struct.pack('<I', 0x10023456) +
        b'\x81\xE8' + struct.pack('<I', 0x00666666) +
        b'\xA3' + struct.pack('<I', 0x10002020)
    )
    buf[0x200:0x200 + len(code)] = code

    info = parse_pe32(buf)
    assert info['image_base_int'] == 0x10000000
    assert rva_to_off(info, 0x1005) == 0x205
    inits = find_crt_jmp_inits(buf, info)
    assert inits == {
        0x10002010: (0x10012345, 0x00555555),
        0x10002020: (0x10023456, 0x00666666),
    }, f'Unexpected inits: {inits}'
    print('pe_utils self-test PASSED')


if __name__ == '__main__':
    _self_test()
