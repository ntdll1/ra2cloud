#!/usr/bin/env python3
"""
Record exact Win32 IAT call frequency table for gamemd-spawn.exe + HTEsport.dll
during a real RA2OL match under Wine (WINEDEBUG=+relay,+loaddll),
cross-referenced against /workspace/ra2-ipad/baked/manifest.json (414 unique IAT symbols).
"""
import json
import os
import re
import signal
import subprocess
import sys
import time
from collections import Counter, defaultdict

MANIFEST_PATH = "/workspace/ra2-ipad/baked/manifest.json"
WINE_BIN = "/opt/wine-10.0/bin/wine"
PREFIX = "/workspace/ra2ol/wine/prefix"
GAME_DIR = os.path.join(PREFIX, "drive_c", "HTRA2Game")
SHIM_DIR = "/workspace/ra2ol/decouple/wine_shims_game"

CALL_RE = re.compile(r'^[0-9a-fA-F]+:Call\s+([^\s.(]+)\.([^\s(]+)\(.*\)\s+ret=([0-9a-fA-F]+)')
LOAD_RE = re.compile(r'trace:loaddll:build_module\s+Loaded\s+L"([^"]+)"\s+at\s+([0-9a-fA-F]+):')

# Wine forwarded exports -> canonical manifest (dll_lower, symbol_lower)
FORWARD_MAP = {
    ("ntdll.dll", "rtlallocateheap"): ("kernel32.dll", "heapalloc"),
    ("ntdll.dll", "rtlreallocateheap"): ("kernel32.dll", "heaprealloc"),
    ("ntdll.dll", "rtlsizeheap"): ("kernel32.dll", "heapsize"),
    ("ntdll.dll", "rtlfreeheap"): ("kernel32.dll", "heapfree"),
    ("ntdll.dll", "rtlentercriticalsection"): ("kernel32.dll", "entercriticalsection"),
    ("ntdll.dll", "rtlleavecriticalsection"): ("kernel32.dll", "leavecriticalsection"),
    ("ntdll.dll", "rtlinitializecriticalsection"): ("kernel32.dll", "initializecriticalsection"),
    ("ntdll.dll", "rtldeletecriticalsection"): ("kernel32.dll", "deletecriticalsection"),
    ("ntdll.dll", "rtlunwind"): ("kernel32.dll", "rtlunwind"),
    ("ntdll.dll", "ntdlldefwindowproc_a"): ("user32.dll", "defwindowproca"),
    ("ntdll.dll", "ntdlldefwindowproc_w"): ("user32.dll", "defwindowprocw"),
    ("dsound.dll", "directsoundcreate"): ("dsound.dll", "ord#1"),
    ("comctl32.dll", "initcommoncontrols"): ("comctl32.dll", "ord#17"),
}

WSOCK32_NAME_TO_ORD = {
    "accept": "ord#1", "bind": "ord#2", "closesocket": "ord#3", "connect": "ord#4",
    "getpeername": "ord#5", "getsockname": "ord#6", "getsockopt": "ord#7",
    "htonl": "ord#8", "htons": "ord#9", "inet_addr": "ord#10", "inet_ntoa": "ord#11",
    "ioctlsocket": "ord#12", "listen": "ord#13", "ntohl": "ord#14", "ntohs": "ord#15",
    "recv": "ord#16", "recvfrom": "ord#17", "select": "ord#18", "send": "ord#19",
    "sendto": "ord#20", "setsockopt": "ord#21", "shutdown": "ord#22", "socket": "ord#23",
    "gethostbyaddr": "ord#51", "gethostbyname": "ord#52", "getprotobyname": "ord#53",
    "getprotobynumber": "ord#54", "getservbyname": "ord#55", "getservbyport": "ord#56",
    "gethostname": "ord#57",
    "wsaasyncselect": "ord#101", "wsaasyncgethostbyaddr": "ord#102",
    "wsaasyncgethostbyname": "ord#103", "wsagetlasterror": "ord#111",
    "wsasetlasterror": "ord#112", "wsacancelblockingcall": "ord#113",
    "wsaisblocking": "ord#114", "wsastartup": "ord#115", "wsacleanup": "ord#116",
    "__wsafdisset": "ord#151", "enumprotocolsa": "ord#1111",
}

OLEAUT32_NAME_TO_ORD = {
    "sysallocstring": "ord#2", "sysreallocstring": "ord#3", "sysallocstringlen": "ord#4",
    "sysreallocstringlen": "ord#5", "sysfreestring": "ord#6", "sysstringlen": "ord#7",
    "variantinit": "ord#8", "variantclear": "ord#9", "variantcopy": "ord#10",
    "variantcopyind": "ord#11", "variantchangetype": "ord#12",
    "registeractiveobject": "ord#33", "revokeactiveobject": "ord#34",
    "getactiveobject": "ord#35", "loadtypelib": "ord#161",
    "geterrorinfo": "ord#200", "seterrorinfo": "ord#201", "createerrorinfo": "ord#202",
}

def load_manifest():
    with open(MANIFEST_PATH) as f:
        m = json.load(f)
    sizes = {}
    default_bases = {}
    manifest_syms = {}
    manifest_by_sym = defaultdict(list)
    for modname, mod in m["modules"].items():
        default_bases[modname] = int(mod["image_base"], 16)
        sizes[modname] = int(mod["size_of_image"])
        for e in mod["iat"]:
            dll = e["dll"].lower()
            sym = e["symbol"]
            key = (dll, sym.lower())
            if key not in manifest_syms:
                manifest_syms[key] = {"dll": e["dll"], "symbol": sym, "modules": []}
            if modname not in manifest_syms[key]["modules"]:
                manifest_syms[key]["modules"].append(modname)
            manifest_by_sym[sym.lower()].append(key)
    return m, default_bases, sizes, manifest_syms, manifest_by_sym

def resolve_manifest_key(dll_l, sym, manifest_syms, manifest_by_sym):
    sym_l = sym.lower()
    if (dll_l, sym_l) in manifest_syms:
        return (dll_l, sym_l)
    if (dll_l, sym_l) in FORWARD_MAP:
        fk = FORWARD_MAP[(dll_l, sym_l)]
        if fk in manifest_syms:
            return fk
    if dll_l in ("wsock32.dll", "ws2_32.dll"):
        if sym_l in WSOCK32_NAME_TO_ORD:
            ok = ("wsock32.dll", WSOCK32_NAME_TO_ORD[sym_l])
            if ok in manifest_syms:
                return ok
        s_num = sym_l.replace("ord_", "").replace("ord#", "")
        if ("wsock32.dll", f"ord#{s_num}") in manifest_syms:
            return ("wsock32.dll", f"ord#{s_num}")
    if dll_l == "oleaut32.dll":
        if sym_l in OLEAUT32_NAME_TO_ORD:
            ok = ("oleaut32.dll", OLEAUT32_NAME_TO_ORD[sym_l])
            if ok in manifest_syms:
                return ok
    if sym_l in manifest_by_sym:
        cands = manifest_by_sym[sym_l]
        for c in cands:
            if c[0] == dll_l:
                return c
        return cands[0]
    return None

def main():
    max_sec = int(sys.argv[1]) if len(sys.argv) > 1 else 95
    out_json = sys.argv[2] if len(sys.argv) > 2 else "/workspace/ra2-ipad/iat-trace/iat_freq_full.json"
    display = os.environ.get("DISPLAY", ":22")
    game_dir = os.environ.get("RA2_GAME_DIR", GAME_DIR)

    m, default_bases, sizes, manifest_syms, manifest_by_sym = load_manifest()
    bases = dict(default_bases)
    loaded_bases_seen = {}

    env = os.environ.copy()
    env["WINEPREFIX"] = PREFIX
    env["DISPLAY"] = display
    env["LC_ALL"] = "zh_CN.UTF-8"
    env["LANG"] = "zh_CN.UTF-8"
    env["WINEDLLPATH"] = SHIM_DIR
    env["WINEDLLOVERRIDES"] = "binkw64=b"
    env["WINEDEBUG"] = "+relay,+loaddll"

    stats_path = os.path.join(game_dir, "stats.dmp")
    if os.path.exists(stats_path):
        os.remove(stats_path)

    exe_name = os.environ.get("RA2_EXE", "gamemd-spawn.exe")
    cmd = [WINE_BIN, exe_name, "-SPAWN"]
    t0 = time.time()
    proc = subprocess.Popen(
        cmd,
        cwd=game_dir,
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        errors="replace",
        bufsize=1,
    )

    total_relay_lines = 0
    caller_counts = Counter()
    phase_counts = Counter()  # (phase, dll_l, sym) -> count
    unique_call_sites = defaultdict(set)
    timed_out = False

    def stop_proc():
        if proc.poll() is None:
            try:
                proc.send_signal(signal.SIGTERM)
                proc.wait(timeout=5)
            except Exception:
                proc.kill()

    try:
        for line in proc.stderr:
            now = time.time() - t0
            if now > max_sec:
                timed_out = True
                stop_proc()
                break
            if "trace:loaddll:build_module" in line:
                ml = LOAD_RE.search(line)
                if ml:
                    path_l = ml.group(1).lower()
                    addr = int(ml.group(2), 16)
                    if path_l.endswith("gamemd-spawn.exe") or path_l.endswith("gamemd-baked.exe"):
                        bases["gamemd-spawn.exe"] = addr
                        loaded_bases_seen["gamemd-spawn.exe"] = f"0x{addr:08x}"
                    elif path_l.endswith("htesport.dll") or path_l.endswith("htesprtb.dll"):
                        bases["HTEsport.dll"] = addr
                        loaded_bases_seen["HTEsport.dll"] = f"0x{addr:08x}"
                continue

            m_call = CALL_RE.match(line)
            if not m_call:
                continue
            total_relay_lines += 1
            dll_raw, sym_raw, ret_hex = m_call.group(1), m_call.group(2), m_call.group(3)
            ret = int(ret_hex, 16)

            g_lo = bases["gamemd-spawn.exe"]
            h_lo = bases["HTEsport.dll"]
            if g_lo <= ret < g_lo + sizes["gamemd-spawn.exe"]:
                caller = "gamemd-spawn.exe"
                rva = ret - g_lo
            elif h_lo <= ret < h_lo + sizes["HTEsport.dll"]:
                caller = "HTEsport.dll"
                rva = ret - h_lo
            else:
                continue

            dll_l = dll_raw.lower()
            if not dll_l.endswith(".dll"):
                dll_l += ".dll"
            sym = sym_raw
            phase = "startup_0_10s" if now < 10.0 else "gameplay_10s_plus"
            caller_counts[(caller, dll_l, sym)] += 1
            phase_counts[(phase, dll_l, sym)] += 1
            unique_call_sites[(dll_l, sym)].add(f"{caller}+0x{rva:x}")
    finally:
        stop_proc()
        rc = proc.wait()

    elapsed = round(time.time() - t0, 2)
    stats_written = os.path.exists(stats_path) and os.path.getsize(stats_path) > 0

    hit_manifest = {}
    dynamic_or_extra = {}

    for (caller, dll_l, sym), cnt in caller_counts.items():
        mk = resolve_manifest_key(dll_l, sym, manifest_syms, manifest_by_sym)
        if mk:
            info = manifest_syms[mk]
            canon = f"{info['dll']}!{info['symbol']}"
            entry = hit_manifest.setdefault(canon, {
                "dll": info["dll"],
                "symbol": info["symbol"],
                "manifest_modules": info["modules"],
                "total_calls": 0,
                "by_caller": {},
                "by_phase": {},
                "call_site_count": 0,
                "observed_as": set(),
            })
            entry["total_calls"] += cnt
            entry["by_caller"][caller] = entry["by_caller"].get(caller, 0) + cnt
            entry["observed_as"].add(f"{dll_l}!{sym}")
        else:
            canon = f"{dll_l}!{sym}"
            entry = dynamic_or_extra.setdefault(canon, {
                "dll": dll_l,
                "symbol": sym,
                "total_calls": 0,
                "by_caller": {},
                "by_phase": {},
                "call_site_count": 0,
            })
            entry["total_calls"] += cnt
            entry["by_caller"][caller] = entry["by_caller"].get(caller, 0) + cnt

    for (phase, dll_l, sym), cnt in phase_counts.items():
        mk = resolve_manifest_key(dll_l, sym, manifest_syms, manifest_by_sym)
        if mk:
            info = manifest_syms[mk]
            canon = f"{info['dll']}!{info['symbol']}"
            hit_manifest[canon]["by_phase"][phase] = hit_manifest[canon]["by_phase"].get(phase, 0) + cnt
        else:
            canon = f"{dll_l}!{sym}"
            dynamic_or_extra[canon]["by_phase"][phase] = dynamic_or_extra[canon]["by_phase"].get(phase, 0) + cnt

    for entry in hit_manifest.values():
        sites = set()
        for obs in entry["observed_as"]:
            d, s = obs.split("!", 1)
            sites |= unique_call_sites[(d, s)]
        entry["call_site_count"] = len(sites)
        entry["observed_as"] = sorted(entry["observed_as"])

    for entry in dynamic_or_extra.values():
        entry["call_site_count"] = len(unique_call_sites[(entry["dll"], entry["symbol"])])

    hit_sorted = sorted(hit_manifest.values(), key=lambda x: -x["total_calls"])
    extra_sorted = sorted(dynamic_or_extra.values(), key=lambda x: -x["total_calls"])

    hit_set = {(x["dll"].lower(), x["symbol"].lower()) for x in hit_sorted}
    unhit = [
        {"dll": info["dll"], "symbol": info["symbol"], "manifest_modules": info["modules"]}
        for (d, s_l), info in sorted(manifest_syms.items())
        if (d, s_l) not in hit_set
    ]

    # Note: EDRAW.dll and binkw64.dll are native/stub; check binkw64_shim.log if present
    bink_log = os.path.join(game_dir, "binkw64_shim.log")
    bink_calls = []
    if os.path.exists(bink_log):
        with open(bink_log) as bf:
            bink_calls = [l.strip() for l in bf if l.strip()]

    result = {
        "elapsed_sec": elapsed,
        "exit_code": rc,
        "timed_out": timed_out,
        "stats_dmp_written": stats_written,
        "loaded_bases": loaded_bases_seen,
        "total_relay_lines_seen": total_relay_lines,
        "manifest_total_unique": len(manifest_syms),
        "manifest_hit_count": len(hit_sorted),
        "manifest_unhit_count": len(unhit),
        "dynamic_or_extra_count": len(extra_sorted),
        "hit_manifest_symbols": hit_sorted,
        "dynamic_or_extra_symbols": extra_sorted,
        "unhit_manifest_symbols": unhit,
        "binkw64_shim_log_lines": bink_calls,
    }
    with open(out_json, "w") as f:
        json.dump(result, f, indent=2)
    print(f"DONE elapsed={elapsed}s rc={rc} timed_out={timed_out} stats_dmp={stats_written} "
          f"bases={loaded_bases_seen} relay_lines={total_relay_lines} "
          f"manifest_hit={len(hit_sorted)}/{len(manifest_syms)} extra={len(extra_sorted)}")

if __name__ == "__main__":
    main()
