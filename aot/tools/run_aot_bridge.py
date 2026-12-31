#!/usr/bin/env python3
"""Run x86_64 or aarch64 (qemu-aarch64) AOT runner against a RA2OL HTTP bridge.

Uses aot/runtime/ra2_bridge_client.c (via ctypes) for GET /api/launch and
POST /api/done/<job_id>, keeps --game-dir read-only by extracting match files
into an isolated 0700 --user-dir, runs inside an isolated Xvfb display, audits
spawn.ini [Tunnel] Ip/Port format, probes in-game frame progress, and verifies
stats.dmp (OOSY=0, no SYNC*.TXT / EXCEPT*.TXT) before reporting completion.

Never prints or logs API tokens, passwords, or raw .env contents.
"""
import argparse
import configparser
import ctypes
import ipaddress
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE))
import run_match as rm  # noqa: E402
import run_solo as rs  # noqa: E402

DEFAULT_RUNNER_X86 = "/workspace/ra2-build/bin/x86_64/ra2_aot_runner"
DEFAULT_RUNNER_A64 = "/workspace/ra2-build/bin/aarch64/ra2_aot_runner"
DEFAULT_BAKED = "/workspace/ra2-build/baked"
DEFAULT_GAME = "/workspace/HTRA2Game"
BRIDGE_SO_DIR = Path("/tmp/ra2-bridge-c-lib")


def log(msg: str) -> None:
    print(f"[aot_bridge {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


def read_token_from_env_file(env_file: str, key: str = "RA2OL_API_TOKEN") -> str:
    if not env_file or not os.path.isfile(env_file):
        return ""
    for raw in Path(env_file).read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].strip()
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k.strip() == key:
            v = v.strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                v = v[1:-1]
            return v
    return ""


class BridgeCfgC(ctypes.Structure):
    _fields_ = [
        ("host", ctypes.c_char * 256),
        ("port", ctypes.c_int),
        ("token", ctypes.c_char * 256),
    ]


class LaunchJobC(ctypes.Structure):
    _fields_ = [
        ("job_id", ctypes.c_char * 128),
        ("cmd", ctypes.c_char * 256),
        ("files_written", ctypes.c_int),
    ]


def load_bridge_clib() -> ctypes.CDLL:
    src = REPO / "aot" / "runtime" / "ra2_bridge_client.c"
    hdr = REPO / "aot" / "runtime" / "ra2_bridge_client.h"
    BRIDGE_SO_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    so_path = BRIDGE_SO_DIR / "libra2_bridge_client.so"
    need_build = not so_path.exists()
    if not need_build:
        so_mtime = so_path.stat().st_mtime
        need_build = src.stat().st_mtime > so_mtime or hdr.stat().st_mtime > so_mtime
    if need_build:
        tmp_so = BRIDGE_SO_DIR / f"libra2_bridge_client.{os.getpid()}.so"
        subprocess.run(
            ["gcc", "-std=c11", "-O2", "-fPIC", "-shared", "-Wall", "-Wextra",
             "-I", str(src.parent), str(src), "-o", str(tmp_so)],
            check=True,
        )
        os.replace(tmp_so, so_path)
    lib = ctypes.CDLL(str(so_path))
    lib.ra2_bridge_poll_launch.argtypes = [
        ctypes.POINTER(BridgeCfgC), ctypes.c_int, ctypes.c_char_p, ctypes.POINTER(LaunchJobC)
    ]
    lib.ra2_bridge_poll_launch.restype = ctypes.c_int
    lib.ra2_bridge_post_done.argtypes = [
        ctypes.POINTER(BridgeCfgC), ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p
    ]
    lib.ra2_bridge_post_done.restype = ctypes.c_int
    return lib


def make_c_cfg(host: str, port: int, token: str) -> BridgeCfgC:
    cfg = BridgeCfgC()
    hb = host.encode("utf-8")[:255]
    tb = token.encode("utf-8")[:255]
    cfg.host = hb
    cfg.port = int(port)
    cfg.token = tb
    return cfg


def classify_ip_token(raw_ip: str):
    """Classify spawn.ini Ip= value (dotted, uint32, int32_negative, empty, other)."""
    s = (raw_ip or "").strip()
    if not s:
        return {"format": "empty", "resolved": "", "inet_addr_ok": False}
    libc = ctypes.CDLL("libc.so.6")
    libc.inet_addr.argtypes = [ctypes.c_char_p]
    libc.inet_addr.restype = ctypes.c_uint32
    in_res = libc.inet_addr(s.encode("latin-1", "replace"))
    if re.fullmatch(r"\d+\.\d+\.\d+\.\d+", s):
        try:
            ip_obj = ipaddress.IPv4Address(s)
            return {
                "format": "dotted",
                "resolved": str(ip_obj),
                "inet_addr_ok": (in_res != 0xFFFFFFFF or s == "255.255.255.255"),
            }
        except ValueError:
            pass
    if re.fullmatch(r"\d+", s):
        val = int(s)
        if 0 <= val <= 0xFFFFFFFF:
            resolved = str(ipaddress.IPv4Address(val))
            exp_nbo = struct.unpack("<I", socket.inet_aton(resolved))[0]
            return {
                "format": "uint32",
                "resolved": resolved,
                "inet_addr_ok": (in_res == exp_nbo),
            }
    if re.fullmatch(r"-\d+", s):
        val = int(s)
        if -0x80000000 <= val < 0:
            uval = val & 0xFFFFFFFF
            resolved = str(ipaddress.IPv4Address(uval))
            return {
                "format": "int32_negative",
                "resolved": resolved,
                "inet_addr_ok": False,
            }
    return {"format": "other", "resolved": "", "inet_addr_ok": (in_res != 0xFFFFFFFF)}


def audit_and_fix_spawn_ini(spawn_path: Path) -> dict:
    """Inspect spawn.ini [Settings], [Tunnel], and [Other*] without exposing secrets.

    Only rewrites spawn.ini if [Tunnel] Ip or [Other*] Ip is a negative signed
    32-bit decimal integer (which POSIX inet_addr rejects); positive uint32 and
    dotted-quad IPv4 are both handled natively by inet_addr and left untouched.
    """
    raw = spawn_path.read_bytes()
    text = raw.decode("latin-1")
    cp = configparser.ConfigParser(strict=False)
    cp.optionxform = str
    cp.read_string(text)

    def get_s(sec, key, default=""):
        for sname in cp.sections():
            if sname.lower() == sec.lower():
                for k, v in cp.items(sname):
                    if k.lower() == key.lower():
                        return v.strip()
        return default

    tun_ip_raw = get_s("Tunnel", "Ip", "")
    tun_port_raw = get_s("Tunnel", "Port", "")
    tun_info = classify_ip_token(tun_ip_raw)

    others = []
    rewritten_neg = False
    new_lines = []
    cur_sec = ""
    for line in text.replace("\r\n", "\n").split("\n"):
        st = line.strip()
        if st.startswith("[") and st.endswith("]"):
            cur_sec = st[1:-1]
            new_lines.append(line)
            continue
        if "=" in st and cur_sec.lower() in ("tunnel",) or (
            "=" in st and re.fullmatch(r"other[1-7]", cur_sec.lower())
        ):
            k, v = line.split("=", 1)
            if k.strip().lower() == "ip":
                cinfo = classify_ip_token(v.strip())
                if cinfo["format"] == "int32_negative" and cinfo["resolved"]:
                    line = f"{k.strip()}={cinfo['resolved']}"
                    rewritten_neg = True
        new_lines.append(line)

    if rewritten_neg:
        fixed_bytes = ("\r\n".join(new_lines).rstrip("\r\n") + "\r\n").encode("latin-1")
        spawn_path.write_bytes(fixed_bytes)
        tun_info["normalized_negative_int32"] = True

    for idx in range(1, 8):
        sec = f"Other{idx}"
        oname = get_s(sec, "Name", "")
        oport = get_s(sec, "Port", "")
        oip = get_s(sec, "Ip", "")
        if oname or oport or oip:
            others.append({
                "section": sec,
                "port": int(oport) if oport.isdigit() else oport,
                "ip_format": classify_ip_token(oip)["format"],
                "side": get_s(sec, "Side", ""),
            })

    my_port_s = get_s("Settings", "Port", "")
    tun_port = int(tun_port_raw) if tun_port_raw.isdigit() else 0
    return {
        "bytes": len(raw),
        "scenario": get_s("Settings", "Scenario", ""),
        "game_id": get_s("Settings", "GameID", ""),
        "game_speed": get_s("Settings", "GameSpeed", ""),
        "short_game": get_s("Settings", "ShortGame", ""),
        "unit_count": get_s("Settings", "UnitCount", ""),
        "credits": get_s("Settings", "Credits", ""),
        "ai_players": get_s("Settings", "AIPlayers", ""),
        "sss": get_s("Settings", "sss", ""),
        "settings_port": int(my_port_s) if my_port_s.isdigit() else my_port_s,
        "local_bind_udp_port": 0 if tun_port > 0 else (int(my_port_s) if my_port_s.isdigit() else 1234),
        "tunnel_present": bool(tun_ip_raw or tun_port_raw),
        "tunnel_ip_format": tun_info["format"],
        "tunnel_ip_resolved": tun_info["resolved"],
        "tunnel_inet_addr_ok": tun_info["inet_addr_ok"] or bool(rewritten_neg),
        "tunnel_port": tun_port,
        "others_count": len(others),
        "others": others,
    }


def pick_free_display(min_n: int = 80, max_n: int = 96) -> str:
    for n in range(min_n, max_n + 1):
        if not os.path.exists(f"/tmp/.X11-unix/X{n}") and not os.path.exists(f"/tmp/.X{n}-lock"):
            return f":{n}"
    return rm.free_display()


def wait_x_ready(display: str, timeout: float = 10.0) -> bool:
    num = display.lstrip(":").split(".")[0]
    sock_path = f"/tmp/.X11-unix/X{num}"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(sock_path):
            return True
        time.sleep(0.1)
    return False


def xdotool_surrender(display: str, multiplayer: bool = False) -> bool:
    """Surrender cleanly via ESC -> Abort -> Quit at 1024x768 game coords inside Xvfb."""
    xdo = shutil.which("xdotool")
    if not xdo:
        return False
    env = dict(os.environ, DISPLAY=display)
    try:
        res = subprocess.run([xdo, "search", "--onlyvisible", "--name", "Red Alert 2"], env=env,
                             capture_output=True, text=True, timeout=5)
        wids = [w.strip() for w in res.stdout.splitlines() if w.strip()]
        wx, wy, ww, wh = 0, 0, 1024, 768
        if wids:
            best = (0, 0, 1024, 768, wids[-1])
            if shutil.which("xwininfo"):
                for cand in wids:
                    info = subprocess.run(["xwininfo", "-id", cand], env=env,
                                          capture_output=True, text=True, timeout=5).stdout
                    def _f(pat, dflt):
                        m = re.search(pat + r":\s+(-?\d+)", info)
                        return int(m.group(1)) if m else dflt
                    cx = _f("Absolute upper-left X", 0)
                    cy = _f("Absolute upper-left Y", 0)
                    cw = max(200, _f("Width", 1024))
                    ch = max(150, _f("Height", 768))
                    if cy >= best[1]:
                        best = (cx, cy, cw, ch, cand)
            wx, wy, ww, wh, wid = best
            subprocess.run([xdo, "windowactivate", "--sync", wid], env=env, timeout=5, check=False)

        def map_pt(gx: int, gy: int) -> tuple[str, str]:
            return str(int(round(wx + gx * ww / 1024.0))), str(int(round(wy + gy * wh / 768.0)))

        subprocess.run([xdo, "key", "Escape"], env=env, timeout=5, check=False)
        time.sleep(1.2)
        abort_pt = (938, 264) if multiplayer else (935, 338)
        quit_pt = (938, 239) if multiplayer else (935, 238)
        ax, ay = map_pt(*abort_pt)
        subprocess.run([xdo, "mousemove", "--sync", ax, ay, "mousedown", "1", "sleep", "0.2", "mouseup", "1"],
                       env=env, timeout=5, check=False)
        time.sleep(1.2)
        qx, qy = map_pt(*quit_pt)
        subprocess.run([xdo, "mousemove", "--sync", qx, qy, "mousedown", "1", "sleep", "0.2", "mouseup", "1"],
                       env=env, timeout=5, check=False)
        return True
    except Exception as e:
        log(f"xdotool_surrender warning: {e}")
        return False


def run_once(a) -> tuple[int, dict]:
    token = os.environ.get(a.token_env, "")
    if not token and a.env_file:
        token = read_token_from_env_file(a.env_file, a.token_env)

    runner = a.runner or (DEFAULT_RUNNER_A64 if a.arch == "aarch64" else DEFAULT_RUNNER_X86)
    if not (os.path.isfile(runner) and os.access(runner, os.X_OK)):
        raise SystemExit(f"runner missing or not executable: {runner}")
    if a.arch == "aarch64" and not shutil.which("qemu-aarch64"):
        raise SystemExit("qemu-aarch64 not found")

    work = Path(a.work_dir or f"/workspace/ra2-build/logs/docker-bridge/aot-{a.arch}-{time.strftime('%Y%m%d-%H%M%S')}").resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=True)

    user_dir = Path(a.user_dir or (work / "user")).resolve()
    if a.clean_user_dir and user_dir.exists():
        shutil.rmtree(user_dir)
    user_dir.mkdir(mode=0o700, parents=True, exist_ok=True)

    clib = load_bridge_clib()
    bcfg = make_c_cfg(a.host, a.port, token)
    cjob = LaunchJobC()

    log(f"polling http://{a.host}:{a.port}/api/launch (arch={a.arch}, user_dir={user_dir}, wait={a.wait_timeout}s)...")
    t_poll_start = time.monotonic()
    deadline = t_poll_start + a.wait_timeout if a.wait_timeout > 0 else float("inf")
    poll_errors = 0
    got_job = False
    while time.monotonic() < deadline:
        rem = deadline - time.monotonic()
        slice_sec = max(1, min(int(a.poll_timeout), int(rem) if rem != float("inf") else int(a.poll_timeout)))
        rc = clib.ra2_bridge_poll_launch(
            ctypes.byref(bcfg), slice_sec, str(user_dir).encode("utf-8"), ctypes.byref(cjob)
        )
        if rc == 1:
            got_job = True
            break
        if rc == 0:
            continue
        poll_errors += 1
        log(f"poll error (rc={rc}, count={poll_errors}); retrying in 2s...")
        time.sleep(2.0)

    if not got_job:
        summary = {"ok": False, "error": "poll_timeout_no_job", "arch": a.arch, "poll_errors": poll_errors}
        (work / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
        os.chmod(work / "summary.json", 0o600)
        print(json.dumps(summary, indent=2), flush=True)
        return 2, summary

    job_id = cjob.job_id.decode("utf-8", "replace")
    wire_cmd = cjob.cmd.decode("utf-8", "replace").strip()
    cmdline = wire_cmd if "-SPAWN" in wire_cmd.upper() else "gamemd-spawn.exe -SPAWN"
    spawn_audit = audit_and_fix_spawn_ini(user_dir / "spawn.ini")
    mp_size = (user_dir / "mp.dat").stat().st_size if (user_dir / "mp.dat").exists() else 0
    xdp_size = (user_dir / "spawner.xdp").stat().st_size if (user_dir / "spawner.xdp").exists() else 0

    log(f"claimed job_id={job_id} files={cjob.files_written} mp.dat={mp_size}B spawner.xdp={xdp_size}B "
        f"tunnel_fmt={spawn_audit['tunnel_ip_format']}->{spawn_audit['tunnel_ip_resolved']}:{spawn_audit['tunnel_port']} "
        f"my_port={spawn_audit['settings_port']} bind_port={spawn_audit['local_bind_udp_port']}")

    xvfb_proc = None
    wm_proc = None
    xvfb_log = None
    wm_log = None
    display = a.display
    started_xvfb = False
    game_proc = None
    gm = None
    max_frame = 0
    active_seen = False
    in_game_t0 = None
    surrendered = False

    try:
        if not display and not a.headless_dummy:
            display = pick_free_display()
            xvfb_log = open(work / "xvfb.log", "wb")
            xvfb_proc = subprocess.Popen(
                ["Xvfb", display, "-screen", "0", "1024x768x24", "-ac", "+extension", "GLX", "+render", "-noreset"],
                stdout=xvfb_log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True,
            )
            started_xvfb = True
            if not wait_x_ready(display, 10.0):
                raise RuntimeError(f"Xvfb failed to start on {display}")
            wm_bin = next((c for c in ("openbox", "xfwm4") if shutil.which(c)), None)
            if wm_bin:
                wm_log = open(work / "wm.log", "wb")
                wm_proc = subprocess.Popen(
                    [wm_bin], env=dict(os.environ, DISPLAY=display),
                    stdout=wm_log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True,
                )
                time.sleep(0.5)

        cmd = []
        if a.arch == "aarch64":
            cmd += ["qemu-aarch64", "-L", a.qemu_ld_prefix]
        cmd += [
            os.path.abspath(runner),
            "--baked-dir", os.path.abspath(a.baked_dir),
            "--game-dir", os.path.abspath(a.game_dir),
            "--user-dir", str(user_dir),
            "--sdl2",
            "--window-size", "1024x768",
            "--cmdline", cmdline,
        ]
        if a.smoke_instead:
            # Test-only flag to validate full C bridge cycle quickly without starting an online match
            cmd = ([ "qemu-aarch64", "-L", a.qemu_ld_prefix ] if a.arch == "aarch64" else []) + [
                os.path.abspath(runner), "--smoke"
            ]

        env = dict(os.environ)
        env.pop(a.token_env, None)  # never expose API token to child game process
        env["RA2_USER_DIR"] = str(user_dir)
        env["SDL_RENDER_VSYNC"] = "0"
        env["SDL_AUDIODRIVER"] = "dummy"
        if a.headless_dummy or a.smoke_instead:
            env["SDL_VIDEODRIVER"] = "dummy"
        else:
            env["DISPLAY"] = display
        if a.auto_dismiss_score:
            env["RA2_AUTO_DISMISS_SCORE"] = "1"
        if a.ra2_log:
            env["RA2_LOG"] = a.ra2_log

        t_game_start = time.monotonic()
        with open(work / "runner.log", "wb") as rlf:
            game_proc = subprocess.Popen(
                cmd, cwd=str(user_dir), env=env,
                stdout=rlf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True,
            )

        last_frame_log = -1
        while game_proc.poll() is None:
            elapsed = time.monotonic() - t_game_start
            if elapsed > a.match_timeout:
                log(f"match timeout ({a.match_timeout}s) exceeded; sending SIGTERM to runner")
                os.killpg(game_proc.pid, signal.SIGTERM)
                try:
                    game_proc.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    os.killpg(game_proc.pid, signal.SIGKILL)
                    game_proc.wait(timeout=5)
                break

            if a.probe and not a.smoke_instead:
                if gm is None:
                    try:
                        gm = rs.GuestMem(game_proc.pid, aot=True)
                        log(f"attached read-only GuestMem to pid={game_proc.pid} base=0x{gm.base:x}")
                    except OSError:
                        gm = None
                if gm is not None:
                    try:
                        st = gm.state()
                        fr = st["frame"]
                        if st["active"]:
                            active_seen = True
                        if fr > max_frame:
                            max_frame = fr
                            if in_game_t0 is None and fr >= 1:
                                in_game_t0 = time.monotonic()
                                log(f"entered match frame={fr} after {round(in_game_t0 - t_game_start, 1)}s")
                            elif fr - last_frame_log >= 300:
                                last_frame_log = fr
                                log(f"progress frame={fr} elapsed={round(elapsed, 1)}s dialogs={[d['name'] for d in st['dialogs']]}")
                        if (
                            a.surrender_after > 0
                            and not surrendered
                            and in_game_t0 is not None
                            and fr >= 60
                            and (time.monotonic() - in_game_t0) >= a.surrender_after
                            and not a.headless_dummy
                        ):
                            log(f"triggering scripted surrender at frame={fr} (+{a.surrender_after}s in-game)")
                            is_mp = bool(spawn_audit.get("tunnel_present") or spawn_audit.get("others_count"))
                            surrendered = xdotool_surrender(display, multiplayer=is_mp)
                    except OSError:
                        pass
            time.sleep(0.5)

        runner_rc = game_proc.returncode if game_proc.returncode is not None else -1
        match_sec = round(time.monotonic() - t_game_start, 2)
    finally:
        if gm is not None:
            gm.close()
        if game_proc is not None and game_proc.poll() is None:
            try:
                os.killpg(game_proc.pid, signal.SIGTERM)
                game_proc.wait(timeout=10)
            except Exception:
                pass
        if wm_proc is not None and wm_proc.poll() is None:
            try:
                os.killpg(wm_proc.pid, signal.SIGTERM)
                wm_proc.wait(timeout=5)
            except Exception:
                pass
        if started_xvfb and xvfb_proc is not None and xvfb_proc.poll() is None:
            try:
                os.killpg(xvfb_proc.pid, signal.SIGTERM)
                xvfb_proc.wait(timeout=5)
            except Exception:
                pass
        for fh in (wm_log, xvfb_log):
            if fh is not None:
                fh.close()

    if a.smoke_instead and a.write_dummy_stats_on_smoke and runner_rc == 0:
        (user_dir / "stats.dmp").write_bytes(b"OOSY=0\nDURA=10\nFINI=1\nPLRS=2\n")

    stats_path = rm.ci_find(str(user_dir), "stats.dmp")
    if stats_path and os.path.basename(stats_path) != "stats.dmp":
        canon = user_dir / "stats.dmp"
        shutil.copy2(stats_path, canon)
        stats_path = str(canon)

    stats_info = rm.parse_stats(Path(stats_path).read_bytes()) if (stats_path and os.path.isfile(stats_path)) else {"size": 0}
    reports = rm.list_reports(str(user_dir))

    # Report completion via C ra2_bridge_post_done with retry backoff (1s, 2s, 4s) on transport error
    post_rc = -1
    for attempt, delay in enumerate((0.0, 1.0, 2.0, 4.0)):
        if delay > 0:
            log(f"retrying POST /api/done/{job_id} in {delay}s (attempt {attempt}/3)...")
            time.sleep(delay)
        post_rc = clib.ra2_bridge_post_done(
            ctypes.byref(bcfg), job_id.encode("utf-8"), int(runner_rc), str(user_dir).encode("utf-8")
        )
        if post_rc in (0, -2):  # RA2_BRIDGE_OK or RA2_BRIDGE_NO_STATS
            break

    oosy = stats_info.get("oosy", 0)
    ok = (
        runner_rc == 0
        and post_rc == 0  # RA2_BRIDGE_OK (HTTP 200 + non-empty stats.dmp delivered)
        and stats_info.get("size", 0) > 0
        and oosy == 0
        and len(reports) == 0
    )
    summary = {
        "ok": ok,
        "arch": a.arch,
        "job_id": job_id,
        "work_dir": str(work),
        "user_dir": str(user_dir),
        "display": display or "dummy",
        "runner_exit_code": runner_rc,
        "post_done_rc": post_rc,
        "duration_sec": match_sec,
        "active_seen": active_seen,
        "max_frame": max_frame,
        "surrendered": surrendered,
        "mp_dat_bytes": mp_size,
        "spawner_xdp_bytes": xdp_size,
        "spawn_audit": spawn_audit,
        "stats": stats_info,
        "reports": reports,
    }
    (work / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    os.chmod(work / "summary.json", 0o600)
    log(f"done job_id={job_id} ok={ok} runner_rc={runner_rc} post_done_rc={post_rc} "
        f"stats={stats_info.get('size', 0)}B oosy={oosy} max_frame={max_frame} reports={reports}")
    print(json.dumps(summary, indent=2), flush=True)
    return (0 if ok else 1), summary


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.ArgumentDefaultsHelpFormatter)
    ap.add_argument("--arch", choices=("x86_64", "aarch64"), default="x86_64")
    ap.add_argument("--runner", default="", help="override ra2_aot_runner path")
    ap.add_argument("--qemu-ld-prefix", default="/usr/aarch64-linux-gnu")
    ap.add_argument("--baked-dir", default=os.environ.get("RA2_BAKED_DIR", DEFAULT_BAKED))
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", DEFAULT_GAME))
    ap.add_argument("--user-dir", default="", help="isolated writable user overlay dir")
    ap.add_argument("--no-clean-user-dir", dest="clean_user_dir", action="store_false", default=True)
    ap.add_argument("--work-dir", default="", help="log/summary dir outside the repository")
    ap.add_argument("--host", default="127.0.0.1", help="HTTP bridge host")
    ap.add_argument("--port", type=int, default=16088, help="HTTP bridge port")
    ap.add_argument("--token-env", default="RA2OL_API_TOKEN", help="environment variable holding Bearer token")
    ap.add_argument("--env-file", default="", help="optional 0600 env file to read --token-env from without echoing")
    ap.add_argument("--poll-timeout", type=int, default=25, help="long-poll timeout per request (1..55s)")
    ap.add_argument("--wait-timeout", type=float, default=300.0, help="max total seconds to wait for a job (0 = infinite)")
    ap.add_argument("--match-timeout", type=float, default=1200.0, help="max seconds for match execution")
    ap.add_argument("--display", default="", help="use an existing X11 display instead of starting isolated Xvfb")
    ap.add_argument("--headless-dummy", action="store_true", help="use SDL_VIDEODRIVER=dummy instead of Xvfb")
    ap.add_argument("--no-auto-dismiss-score", dest="auto_dismiss_score", action="store_false", default=True)
    ap.add_argument("--no-probe", dest="probe", action="store_false", default=True)
    ap.add_argument("--surrender-after", type=float, default=0.0,
                    help="optional seconds after entering match (frame>=60) to surrender via xdotool (0 = off)")
    ap.add_argument("--ra2-log", default="", help="optional RA2_LOG categories (e.g. wsock,diag)")
    ap.add_argument("--smoke-instead", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--write-dummy-stats-on-smoke", action="store_true", help=argparse.SUPPRESS)
    return ap


def main() -> int:
    a = build_parser().parse_args()
    rc, _ = run_once(a)
    return rc


if __name__ == "__main__":
    sys.exit(main())
