#!/usr/bin/env python3
"""Compare two lifted output directories (or a sha256sum manifest vs a directory) byte-for-byte.

Checks all shard_*.c files and dispatch_table.c via SHA-256 and reports missing,
extra, or differing files. Exits 0 iff every file matches byte-for-byte.
"""
import argparse
import glob
import hashlib
import os
import sys


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest(), os.path.getsize(path)


def collect_dir_hashes(d):
    files = sorted(glob.glob(os.path.join(d, 'shard_*.c')))
    dt = os.path.join(d, 'dispatch_table.c')
    if os.path.exists(dt):
        files.append(dt)
    out = {}
    for p in files:
        out[os.path.basename(p)] = sha256_file(p)
    return out


def load_manifest_hashes(path):
    """Parse standard 'sha256sum' lines: '<hex>  <path>' -> {basename: (hex, None)}."""
    out = {}
    with open(path, 'r') as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            parts = line.split(None, 1)
            if len(parts) != 2:
                continue
            digest, fname = parts[0].lower(), os.path.basename(parts[1].lstrip('*'))
            if fname == 'dispatch_table.c' or (fname.startswith('shard_') and fname.endswith('.c')):
                out[fname] = (digest, None)
    return out


def main():
    ap = argparse.ArgumentParser(description='SHA-256 comparison for lifted C shards and dispatch_table.c')
    ap.add_argument('ref', help='Reference lifted directory, or sha256sum manifest file (when --manifest is set)')
    ap.add_argument('target', help='Target lifted directory to verify')
    ap.add_argument('--manifest', action='store_true', help='Treat REF as a sha256sum manifest file instead of a directory')
    ap.add_argument('--verbose', '-v', action='store_true', help='Print matching files too')
    args = ap.parse_args()

    if args.manifest:
        if not os.path.isfile(args.ref):
            print(f'ERROR: manifest file not found: {args.ref}', file=sys.stderr)
            return 2
        ref_map = load_manifest_hashes(args.ref)
    else:
        if not os.path.isdir(args.ref):
            print(f'ERROR: reference directory not found: {args.ref}', file=sys.stderr)
            return 2
        ref_map = collect_dir_hashes(args.ref)

    if not os.path.isdir(args.target):
        print(f'ERROR: target directory not found: {args.target}', file=sys.stderr)
        return 2
    tgt_map = collect_dir_hashes(args.target)

    if not ref_map:
        print('ERROR: no shard_*.c or dispatch_table.c entries found in reference', file=sys.stderr)
        return 2

    all_names = sorted(set(ref_map) | set(tgt_map))
    missing = []
    extra = []
    diffs = []
    matched = 0

    for name in all_names:
        in_ref = name in ref_map
        in_tgt = name in tgt_map
        if in_ref and not in_tgt:
            missing.append(name)
            print(f'MISSING  {name}')
        elif in_tgt and not in_ref:
            extra.append(name)
            print(f'EXTRA    {name}')
        else:
            rh, rsz = ref_map[name]
            th, tsz = tgt_map[name]
            if rh == th:
                matched += 1
                if args.verbose:
                    print(f'OK       {name}  {th}')
            else:
                diffs.append(name)
                sz_info = f' (size {rsz} vs {tsz})' if rsz is not None else f' (target size {tsz})'
                print(f'DIFF     {name}{sz_info}')
                print(f'         ref: {rh}')
                print(f'         tgt: {th}')

    total = len(all_names)
    if not missing and not extra and not diffs:
        print(f'IDENTICAL: {matched}/{total} files match byte-for-byte (SHA-256).')
        return 0
    print(f'MISMATCH: {matched}/{total} matched, {len(diffs)} diff, {len(missing)} missing, {len(extra)} extra.')
    return 1


if __name__ == '__main__':
    sys.exit(main())
