#!/usr/bin/env python3
"""One-command two-player RA2 match runner for lobby-decoupling acceptance.

Starts a mock lobby (HTTP bridge + [Tunnel] UDP relay), prepares two isolated
game directories, delivers a per-player spawn.ini through the directed mock
queue, launches both sides (wine | aot-x86_64 | aot-aarch64 under qemu),
waits for the match to settle, uploads stats.dmp via POST /api/done/<job_id>,
and writes a JSON acceptance summary.

Examples:
  python3 ra2-ipad/tools/run_match.py --p1 wine --p2 aot-aarch64 --map XDustbowl.MAP --dry-run
  python3 ra2-ipad/tools/run_match.py --p1 wine --p2 wine --map XDustbowl.MAP --timeout 600

Exit codes: 0 = acceptance passed, 1 = match ran but acceptance failed,
2 = prerequisite missing / setup error, 3 = timeout without settlement.
"""
import argparse
import base64
import configparser
import glob
import json
import os
import random
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
HARNESS = HERE / "mock_lobby_harness.py"
SAMPLE_SPAWN = REPO / "ra2-ipad" / "fixtures" / "spawn_2p_sample.ini"

KINDS = ("wine", "aot-x86_64", "aot-aarch64")
# Files that a game side may write; they are copied instead of symlinked so the
# shared asset directory is never modified.
PRIVATE_NAMES = {
    "ra2md.ini", "ra2.ini", "ddraw.ini", "spawn.ini", "spawnx.ini", "stats.dmp",
    "keyboard.ini", "keyboardmd.ini", "sun.ini", "rules.ini",
}
PRIVATE_PATTERNS = (re.compile(r"^except.*\.txt$", re.I), re.compile(r"^sync.*\.txt$", re.I),
                    re.compile(r".*\.log$", re.I), re.compile(r".*\.dmp$", re.I),
                    re.compile(r"^debug.*", re.I))

OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def log(msg):
    print(f"[run_match {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


def which(name):
    return shutil.which(name) if name else None


def find_wine(explicit):
    for cand in ([explicit] if explicit else []) + ["/opt/wine-10.0/bin/wine", "wine", "wine64"]:
        if not cand:
            continue
        if os.path.sep in cand:
            if os.path.isfile(cand) and os.access(cand, os.X_OK):
                return cand
        else:
            p = which(cand)
            if p:
                return p
    return None


def free_port(kind, host="127.0.0.1"):
    s = socket.socket(socket.AF_INET, kind)
    s.bind((host, 0))
    port = s.getsockname()[1]
    s.close()
    return port


def free_display():
    for n in range(20, 200):
        if not os.path.exists(f"/tmp/.X11-unix/X{n}") and not os.path.exists(f"/tmp/.X{n}-lock"):
            return f":{n}"
    raise RuntimeError("no free X display found")


def lo_has_wine_addr():
    try:
        out = subprocess.run(["ip", "-4", "addr", "show", "dev", "lo"], capture_output=True,
                             text=True, timeout=5).stdout
    except Exception:
        return False
    return "0.0.0.127/" in out


def http(method, url, token="", body=None, timeout=30):
    data = None
    headers = {}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with OPENER.open(req, timeout=timeout) as r:
            raw = r.read()
            if r.headers.get("Content-Encoding") == "gzip":
                import gzip
                raw = gzip.decompress(raw)
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except Exception:
            return e.code, raw.decode("utf-8", "replace")


def ci_find(directory, name):
    if not directory or not os.path.isdir(directory):
        return None
    low = name.lower()
    for e in os.listdir(directory):
        if e.lower() == low:
            return os.path.join(directory, e)
    return None


def is_private(name):
    low = name.lower()
    return low in PRIVATE_NAMES or any(p.match(name) for p in PRIVATE_PATTERNS)


def write_side_file(directory, fname, data):
    """Write a delivered file into a side dir without following a symlink into the game dir."""
    dest = Path(directory, fname)
    if dest.is_symlink():
        dest.unlink()
    dest.write_bytes(data)


def prepare_game_dir(game_dir, dst):
    os.makedirs(dst, exist_ok=True)
    for name in os.listdir(game_dir):
        src = os.path.join(game_dir, name)
        out = os.path.join(dst, name)
        if is_private(name):
            if os.path.isdir(src):
                shutil.copytree(src, out, symlinks=True)
            else:
                shutil.copy2(src, out)
        else:
            os.symlink(os.path.abspath(src), out)
    # cnc-ddraw windowed mode, as in the manual procedure.
    dd = ci_find(dst, "ddraw.ini")
    if dd and not os.path.islink(dd):
        txt = Path(dd).read_bytes()
        for key, val in ((b"windowed", b"true"), (b"border", b"false"), (b"devmode", b"true")):
            pat = rb"(?im)^(\s*" + key + rb"\s*=).*$"
            if re.search(pat, txt):
                txt = re.sub(pat, rb"\1" + val, txt)
            else:
                txt += b"\r\n" + key + b"=" + val + b"\r\n"
        Path(dd).write_bytes(txt)
    else:
        Path(dst, "ddraw.ini").write_bytes(b"[ddraw]\r\nwindowed=true\r\nborder=false\r\ndevmode=true\r\n")
    for stale in ("stats.dmp",):
        p = ci_find(dst, stale)
        if p and not os.path.islink(p):
            os.remove(p)


def build_spawn(sample_text, *, me, other, my_port, other_port, seed, game_id, udp_port,
                ai_players, tunnel_ip, swap_side=False):
    """Return spawn.ini text for one player, derived from the sample fixture."""
    lines = sample_text.replace("\r\n", "\n").split("\n")
    out, section = [], ""
    seen_other_ip = False
    mine, theirs = {}, {}
    if swap_side:
        # Player2 takes the sample's [Other1] Side/Color and vice versa.
        cur = ""
        for line in lines:
            st = line.strip()
            if st.startswith("[") and st.endswith("]"):
                cur = st[1:-1].lower()
            elif "=" in st and cur in ("settings", "other1"):
                k, v = st.split("=", 1)
                if k.strip().lower() in ("side", "color"):
                    (mine if cur == "settings" else theirs)[k.strip().lower()] = v.strip()
    for line in lines:
        s = line.strip()
        if s.startswith("[") and s.endswith("]"):
            section = s[1:-1]
            out.append(line)
            continue
        if "=" not in s:
            out.append(line)
            continue
        key = s.split("=", 1)[0].strip().lower()
        sec = section.lower()
        if sec == "settings":
            if key == "name":
                line = f"Name={me}"
            elif key == "port":
                line = f"Port={my_port}"
            elif key == "seed":
                line = f"Seed={seed}"
            elif key == "gameid":
                line = f"GameID={game_id}"
            elif key == "aiplayers":
                line = f"AIPlayers={ai_players}"
            elif key == "scenario":
                line = "Scenario=mp.dat"
            elif swap_side and key in theirs:
                line = f"{s.split('=', 1)[0].strip()}={theirs[key]}"
        elif sec == "other1":
            if key == "name":
                line = f"Name={other}"
            elif key == "port":
                line = f"Port={other_port}"
            elif swap_side and key in mine:
                line = f"{s.split('=', 1)[0].strip()}={mine[key]}"
            elif key == "ip":
                # Keep the sample value (0.0.0.0); the peer is identified by Port.
                seen_other_ip = True
        elif sec == "tunnel":
            if key == "ip":
                line = f"Ip={tunnel_ip}"
            elif key == "port":
                line = f"Port={udp_port}"
        out.append(line)
    text = "\r\n".join(out).rstrip("\r\n") + "\r\n"
    return text


def parse_stats(raw):
    """Parse stats.dmp.

    Real stats.dmp is a binary chunk file: 4-byte header, then records of
    4-byte key, big-endian uint16 type, big-endian uint16 length, value
    (big-endian integers), each value padded to a 4-byte boundary.
    Text "KEY=value" lines are also accepted (used by test doubles).
    """
    info = {"size": len(raw)}
    if b"OOSY=" in raw or b"DURA=" in raw:
        info["format"] = "text"
        text = raw.decode("latin-1")
        for key in ("OOSY", "DURA", "PLRS", "FINI"):
            m = re.search(rf"(?im)^\s*{key}\s*=\s*(-?\d+)", text)
            if m:
                info[key.lower()] = int(m.group(1))
        return info
    info["format"] = "binary"
    records = {}
    i = 4
    try:
        while i + 8 <= len(raw):
            key = raw[i:i + 4].decode("latin-1")
            _t, ln = struct.unpack_from(">HH", raw, i + 4)
            val = raw[i + 8:i + 8 + ln]
            if len(val) != ln:
                raise ValueError("truncated record")
            if ln in (1, 2, 4):
                records[key] = int.from_bytes(val, "big")
            elif ln:
                records[key] = val.rstrip(bytes([0])).decode("latin-1", "replace")
            i += 8 + ((ln + 3) & ~3)
    except Exception as e:
        info["parse_error"] = str(e)
    info["parsed_to_end"] = (i == len(raw))
    for key in ("OOSY", "DURA", "PLRS", "FINI", "LCN0", "LCN1", "LCN2", "LCN3"):
        if key in records:
            info[key.lower()] = records[key]
    return info


def list_reports(d):
    found = []
    for e in os.listdir(d):
        if re.match(r"(?i)^sync.*\.txt$", e) or re.match(r"(?i)^except.*\.txt$", e):
            found.append(e)
    return sorted(found)


class Runner:
    def __init__(self, args):
        self.a = args
        self.procs = []      # (name, Popen)
        self.work = None
        self.summary = {"ok": False, "sides": {}, "checks": {}, "problems": [], "commands": {}}

    # ---------- prerequisites ----------
    def side_runner(self, kind):
        if kind == "aot-x86_64":
            r = self.a.runner_x86_64
            # Some builds place the native runner directly in bin/.
            alt = "/workspace/ra2-build/bin/ra2_aot_runner"
            if not os.path.isfile(r) and r == "/workspace/ra2-build/bin/x86_64/ra2_aot_runner"                     and os.path.isfile(alt):
                return alt
            return r
        if kind == "aot-aarch64":
            return self.a.runner_aarch64
        return None

    def check_prereqs(self, fix):
        a = self.a
        problems, notes = [], []
        kinds = [a.p1, a.p2]
        game = a.game_dir
        if not os.path.isdir(game):
            problems.append(f"game assets not found: {game} (override with --game-dir or RA2_GAME_DIR)")
        else:
            if not ci_find(game, "gamemd-spawn.exe"):
                problems.append(f"gamemd-spawn.exe not found in {game}")
            if not a.map and not ci_find(game, "mp.dat"):
                problems.append("no map selected: pass --map <name.map> (no mp.dat in game dir)")
            elif a.map and not os.path.isfile(a.map) and not ci_find(game, a.map):
                problems.append(f"map {a.map!r} not found in {game}")
            if not (ci_find(game, "spawner.xdp") or ci_find(game, "spawner2.xdp")):
                problems.append(f"spawner.xdp / spawner2.xdp not found in {game}")
        wine = None
        if "wine" in kinds:
            wine = find_wine(a.wine)
            if not wine:
                problems.append("wine not found (looked at --wine, /opt/wine-10.0/bin/wine, PATH)")
        for k in set(kinds):
            r = self.side_runner(k)
            if r and not (os.path.isfile(r) and os.access(r, os.X_OK)):
                problems.append(f"{k} runner not found or not executable: {r}")
        if any(k.startswith("aot") for k in kinds):
            for b in ("gamemd_baked.bin", "htesport_baked.bin"):
                if not os.path.isfile(os.path.join(a.baked_dir, b)):
                    problems.append(f"baked image missing: {os.path.join(a.baked_dir, b)}")
        if "aot-aarch64" in kinds and not which("qemu-aarch64"):
            problems.append("qemu-aarch64 not found")
        if not a.display and not which("Xvfb"):
            problems.append("Xvfb not found and no --display given")
        if not which("ip"):
            notes.append("'ip' command not found; cannot check 0.0.0.127/32 on lo")
        elif not lo_has_wine_addr():
            cmd = "sudo ip addr replace 0.0.0.127/32 dev lo"
            if fix and "wine" in kinds:
                r = subprocess.run(["sudo", "-n", "ip", "addr", "replace", "0.0.0.127/32", "dev", "lo"],
                                   capture_output=True, text=True)
                if r.returncode == 0 and lo_has_wine_addr():
                    notes.append(f"added 0.0.0.127/32 to lo via passwordless sudo")
                else:
                    problems.append(f"lo lacks 0.0.0.127/32 (Wine sends from it); run: {cmd}")
            elif "wine" in kinds:
                notes.append(f"lo lacks 0.0.0.127/32 (Wine sends from it); run: {cmd}")
        self.wine = wine
        return problems, notes

    # ---------- commands ----------
    def side_command(self, kind, side_dir, prefix, user_dir=None):
        a = self.a
        env = {}
        if kind == "wine":
            cmd = [self.wine or a.wine or "/opt/wine-10.0/bin/wine", "gamemd-spawn.exe", "-SPAWN"]
            env["WINEPREFIX"] = prefix
            env["WINEDEBUG"] = a.winedebug
        else:
            cmd = []
            if kind == "aot-aarch64":
                cmd += ["qemu-aarch64", "-L", a.qemu_ld_prefix]
            cmd += [self.side_runner(kind), "--baked-dir", os.path.abspath(a.baked_dir),
                    "--sdl2", "--cmdline", "gamemd-spawn.exe -SPAWN"]
            if a.max_seconds:
                cmd += ["--max-seconds", str(a.max_seconds)]
            if user_dir and a.aot_user_dir_args:
                # Placeholder for the upcoming writable user_dir in the AOT runner.
                cmd += [a.aot_user_dir_args, os.path.abspath(user_dir)]
            env["SDL_AUDIODRIVER"] = a.sdl_audiodriver
            if a.auto_exit_score:
                # Opt-in hook in the runtime's dialog layer: press Continue on the
                # score screen. Runners without the hook ignore it.
                # Under Wine, spawn.ini sss=True patches out the score screen (0x5c9720);
                # that patch is not in the baked image, so AOT sides need this hook.
                env["RA2_AUTO_DISMISS_SCORE"] = "1"
            if user_dir:
                env[a.aot_user_dir_env] = os.path.abspath(user_dir)
        return cmd, env

    # ---------- lifecycle ----------
    def start(self, name, cmd, cwd=None, env=None, logname=None):
        lf = open(os.path.join(self.work, logname or f"{name}.log"), "wb")
        p = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=lf, stderr=subprocess.STDOUT,
                             stdin=subprocess.DEVNULL, start_new_session=True)
        self.procs.append((name, p, lf))
        log(f"started {name} pid={p.pid}: {' '.join(cmd)}")
        return p

    def cleanup(self):
        for name, p, lf in reversed(self.procs):
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        deadline = time.time() + 8
        for name, p, lf in reversed(self.procs):
            while p.poll() is None and time.time() < deadline:
                time.sleep(0.2)
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            try:
                p.wait(timeout=5)
            except Exception:
                pass
            lf.close()
        if "wine" in (self.a.p1, self.a.p2) and self.wine and self.work:
            for side in ("p1", "p2"):
                prefix = os.path.join(self.work, f"prefix_{side}")
                if os.path.isdir(prefix):
                    env = dict(os.environ, WINEPREFIX=prefix)
                    ws = os.path.join(os.path.dirname(self.wine), "wineserver")
                    if os.path.isfile(ws):
                        subprocess.run([ws, "-k"], env=env, capture_output=True, timeout=20)

    def _pick_wm(self):
        wm = self.a.wm
        if wm == "none":
            return None
        if wm == "auto":
            if not self.a.surrender_after:
                return None
            for cand in ("openbox", "xfwm4"):
                if which(cand):
                    return cand
            return None
        return wm if which(wm) else None

    @staticmethod
    def _is_descendant_pid(pid, ancestor_pid):
        if not pid or not ancestor_pid:
            return False
        cur = pid
        seen = set()
        while cur > 1 and cur not in seen:
            if cur == ancestor_pid:
                return True
            seen.add(cur)
            try:
                stat = Path(f"/proc/{cur}/stat").read_text()
                ppid = int(stat.rsplit(")", 1)[1].split()[1])
            except Exception:
                return False
            cur = ppid
        return False

    def surrender(self, display, side, side_pid=None):
        a = self.a
        if not which("xdotool"):
            log("surrender hook: xdotool not found")
            return False
        env = dict(os.environ, DISPLAY=display)
        try:
            wins = subprocess.run(["xdotool", "search", "--onlyvisible", "--name", a.surrender_window],
                                  env=env, capture_output=True, text=True, timeout=10).stdout.split()
        except Exception as e:
            log(f"surrender hook: xdotool search failed: {e}")
            return False
        if not wins:
            log(f"surrender hook: no window matching {a.surrender_window!r}")
            return False
        win = None
        if side_pid and len(wins) > 1:
            for cand in wins:
                r = subprocess.run(["xdotool", "getwindowpid", cand], env=env,
                                   capture_output=True, text=True, timeout=5)
                try:
                    wpid = int(r.stdout.strip())
                except ValueError:
                    continue
                if self._is_descendant_pid(wpid, side_pid):
                    win = cand
                    break
        if not win:
            win = wins[0] if side == "p1" or len(wins) == 1 else wins[-1]
        geo = subprocess.run(["xdotool", "getwindowgeometry", "--shell", win], env=env,
                             capture_output=True, text=True, timeout=10).stdout
        g = dict(l.split("=", 1) for l in geo.split() if "=" in l)
        wx, wy = int(g.get("X", 0)), int(g.get("Y", 0))
        w, h = int(g.get("WIDTH", 1024)), int(g.get("HEIGHT", 768))
        use_escape = not bool(a.surrender_clicks)
        clicks = []
        if a.surrender_clicks:
            for part in a.surrender_clicks.split(";"):
                x, y = part.split(",")
                clicks.append((int(x), int(y)))
        else:
            # Calibrated on a 1024x768 windowed Wine match: global Escape opens the
            # in-game sidebar menu; clicking the inactive flag area (918, 30) wakes
            # Wine/cnc-ddraw mouse input without closing the menu; then "放棄任務"
            # (938, 264) -> "退出" (938, 239).
            clicks = [(int(w * 918 / 1024), int(h * 30 / 768)),
                      (int(w * 938 / 1024), int(h * 264 / 768)),
                      (int(w * 938 / 1024), int(h * 239 / 768))]
        subprocess.run(["xdotool", "windowraise", win], env=env, capture_output=True, timeout=10)
        subprocess.run(["xdotool", "windowactivate", "--sync", win], env=env, capture_output=True, timeout=10)
        time.sleep(0.5)
        if use_escape:
            # Global XTest key event (without --window, which uses XSendEvent and
            # is ignored by Wine/DirectInput).
            subprocess.run(["xdotool", "key", "Escape"], env=env, capture_output=True, timeout=10)
            time.sleep(0.8)
        for x, y in clicks:
            rx, ry = wx + x, wy + y
            subprocess.run(["xdotool", "mousemove", "--sync", str(rx), str(ry)],
                           env=env, capture_output=True, timeout=10)
            time.sleep(0.35)
            subprocess.run(["xdotool", "mousedown", "1"], env=env, capture_output=True, timeout=10)
            time.sleep(0.25)
            subprocess.run(["xdotool", "mouseup", "1"], env=env, capture_output=True, timeout=10)
            time.sleep(0.8)
        log(f"surrender hook: {'Escape + ' if use_escape else ''}clicked {clicks} in window {win} ({side})")
        return True

    def run(self):
        a = self.a
        s = self.summary
        s["config"] = {k: getattr(a, k) for k in ("p1", "p2", "game_dir", "baked_dir", "runner_x86_64",
                                                   "runner_aarch64", "map", "timeout", "auto_exit_score")}
        problems, notes = self.check_prereqs(fix=not a.dry_run)
        s["prereq_problems"] = problems
        s["notes"] = notes

        if a.work_dir:
            self.work = os.path.abspath(a.work_dir)
            os.makedirs(self.work, exist_ok=True)
        else:
            self.work = tempfile.mkdtemp(prefix="ra2-match-")
        s["work_dir"] = self.work

        http_port = a.http_port or free_port(socket.SOCK_STREAM)
        udp_port = a.udp_port
        token = a.token or f"rm{random.randrange(16**8):08x}"
        seed = a.seed if a.seed is not None else random.randrange(1, 10**6)
        game_id = a.game_id if a.game_id is not None else random.randrange(10**7, 10**8)
        ports = {"p1": a.port1, "p2": a.port2}
        names = {"p1": "Player1", "p2": "Player2"}
        kinds = {"p1": a.p1, "p2": a.p2}

        sample = SAMPLE_SPAWN.read_bytes().decode("latin-1")
        spawns = {}
        for side, other in (("p1", "p2"), ("p2", "p1")):
            spawns[side] = build_spawn(sample, me=names[side], other=names[other],
                                       my_port=ports[side], other_port=ports[other],
                                       seed=seed, game_id=game_id, udp_port=udp_port,
                                       ai_players=a.ai_players, tunnel_ip=a.tunnel_ip,
                                       swap_side=(side == "p2"))
            Path(self.work, f"spawn_{side}.ini").write_bytes(spawns[side].encode("latin-1"))

        display = a.display or free_display()
        harness_cmd = [sys.executable, str(HARNESS), "--http-port", str(http_port),
                       "--udp-port", str(udp_port), "--udp-host", a.udp_bind,
                       "--token", token, "--game-dir", a.game_dir]
        if a.map:
            harness_cmd += ["--map", a.map]
        dirs = {side: os.path.join(self.work, side) for side in ("p1", "p2")}
        # Writable dir holding spawn.ini / mp.dat / spawner.xdp / stats.dmp for each side.
        # Default: the side's game dir. With --aot-split-user-dir, AOT sides get a
        # separate user dir (game assets stay read-only in the side dir).
        outs = {}
        for side in ("p1", "p2"):
            if a.aot_split_user_dir and kinds[side].startswith("aot"):
                outs[side] = os.path.join(self.work, f"user_{side}")
            else:
                outs[side] = dirs[side]
        prefixes = {side: os.path.join(self.work, f"prefix_{side}") for side in ("p1", "p2")}
        cmds = {}
        for side in ("p1", "p2"):
            cmd, env = self.side_command(kinds[side], dirs[side], prefixes[side],
                                         outs[side] if outs[side] != dirs[side] else None)
            cmds[side] = (cmd, env)
        # Start the slower side first (documented procedure: ARM64 first, Wine ~18 s later).
        order = ["p1", "p2"]
        if kinds["p1"] != "aot-aarch64" and kinds["p2"] == "aot-aarch64":
            order = ["p2", "p1"]
        if a.first:
            order = [a.first, "p2" if a.first == "p1" else "p1"]
        s["commands"] = {
            "harness": " ".join("<token>" if c == token else c for c in harness_cmd),
            "xvfb": None if a.display else f"Xvfb {display} -screen 0 {a.screen} -nolisten tcp",
            "order": order,
            "p1": " ".join(cmds["p1"][0]),
            "p2": " ".join(cmds["p2"][0]),
            "env": {side: cmds[side][1] for side in cmds},
        }
        s["spawn"] = {side: spawns[side] for side in spawns}

        if a.dry_run:
            s["dry_run"] = True
            s["ok"] = not problems
            print(json.dumps(s, indent=2, ensure_ascii=False))
            for n in notes:
                log(f"note: {n}")
            for p in problems:
                log(f"prereq: {p}")
            return 0 if not problems else 2

        if problems:
            for p in problems:
                log(f"prereq: {p}")
            s["error"] = "prerequisite missing"
            self.write_summary()
            return 2

        base = f"http://127.0.0.1:{http_port}"
        if a.harness_url:
            base = a.harness_url.rstrip("/")
        rc_exit = 1

        def _on_term(signum, frame):
            raise KeyboardInterrupt(f"signal {signum}")

        signal.signal(signal.SIGTERM, _on_term)
        signal.signal(signal.SIGINT, _on_term)
        try:
            if not a.display:
                self.start("xvfb", ["Xvfb", display, "-screen", "0", a.screen, "-nolisten", "tcp"])
                time.sleep(1.0)
                wm = self._pick_wm()
                if wm:
                    wm_cmd = [wm, "--compositor=off"] if wm == "xfwm4" else [wm]
                    self.start("wm", wm_cmd, env=dict(os.environ, DISPLAY=display), logname="wm.log")
                    time.sleep(0.5)
            if a.harness_url:
                # Reuse a long-lived lobby/tunnel started outside this run; never stop it.
                base = a.harness_url.rstrip("/")
                log(f"reusing external harness at {base}")
            else:
                henv = dict(os.environ, RA2_TUNNEL_LOG=os.path.join(self.work, "tunnel.log"))
                self.start("harness", harness_cmd, env=henv, logname="harness.log")
            for _ in range(50):
                try:
                    st, _h = http("GET", f"{base}/api/health", timeout=2)
                    if st == 200:
                        break
                except Exception:
                    pass
                time.sleep(0.1)
            else:
                raise RuntimeError("harness did not become healthy")

            jobs = {}
            for side in ("p1", "p2"):
                prepare_game_dir(a.game_dir, dirs[side])
                if outs[side] != dirs[side]:
                    os.makedirs(outs[side], exist_ok=True)
                st, resp = http("POST", f"{base}/api/enqueue", token,
                                {"target": side, "spawn_ini": spawns[side]})
                if st != 200:
                    raise RuntimeError(f"enqueue for {side} failed: HTTP {st} {resp}")
                st, job = http("GET", f"{base}/api/launch?timeout=5&client_id={side}", token, timeout=15)
                if st != 200 or not isinstance(job, dict):
                    raise RuntimeError(f"claim for {side} failed: HTTP {st} {job}")
                jobs[side] = job["job_id"]
                for fname, b64 in job["files"].items():
                    if fname not in ("spawn.ini", "mp.dat", "spawner.xdp"):
                        continue
                    data = base64.b64decode(b64)
                    write_side_file(outs[side], fname, data)
                    if outs[side] != dirs[side] and fname != "spawn.ini":
                        # mp.dat / spawner.xdp are read from the game dir by current runners.
                        write_side_file(dirs[side], fname, data)
                got = Path(outs[side], "spawn.ini").read_bytes().decode("latin-1")
                if got != spawns[side]:
                    raise RuntimeError(f"delivered spawn.ini for {side} differs from generated one")
                s["sides"][side] = {"kind": kinds[side], "dir": dirs[side], "out_dir": outs[side],
                                    "job_id": jobs[side], "port": ports[side]}
            log(f"delivered jobs: {jobs}")

            if a.wine_prefix_template:
                for side in ("p1", "p2"):
                    if kinds[side] == "wine":
                        shutil.copytree(a.wine_prefix_template, prefixes[side], symlinks=True)

            started = {}
            for i, side in enumerate(order):
                if i > 0 and a.start_delay > 0:
                    log(f"waiting {a.start_delay}s before starting {side}")
                    time.sleep(a.start_delay)
                cmd, extra = cmds[side]
                env = dict(os.environ, DISPLAY=display, **extra)
                started[side] = self.start(side, cmd, cwd=dirs[side], env=env, logname=f"{side}.log")
                s["sides"][side]["started_at"] = time.time()

            t0 = time.time()
            surrendered = False
            settled_at = None
            outcome = None
            while True:
                time.sleep(2)
                now = time.time()
                have = {side: os.path.isfile(os.path.join(outs[side], "stats.dmp")) and
                        os.path.getsize(os.path.join(outs[side], "stats.dmp")) > 0 for side in dirs}
                exited = {side: started[side].poll() is not None for side in started}
                if a.surrender_after and not surrendered and now - t0 >= a.surrender_after:
                    surrendered = True
                    side_proc = started.get(a.surrender_side)
                    self.surrender(display, a.surrender_side, side_pid=side_proc.pid if side_proc else None)
                if all(have.values()):
                    settled_at = settled_at or now
                    if now - settled_at >= a.settle_grace or all(exited.values()):
                        outcome = "settled"
                        break
                if all(exited.values()):
                    outcome = "settled" if any(have.values()) else "exited_without_stats"
                    break
                if now - t0 >= a.timeout:
                    outcome = "timeout"
                    break
            s["outcome"] = outcome
            s["duration_sec"] = round(time.time() - t0, 1)
            for side in started:
                s["sides"][side]["exit_code"] = started[side].poll()
            log(f"match outcome: {outcome}")

            # Stop game processes before reading results so files are complete.
            for side in started:
                p = started[side]
                if p.poll() is None:
                    try:
                        os.killpg(p.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
            time.sleep(2)

            # Upload stats through /api/done.
            for side in ("p1", "p2"):
                sp = os.path.join(outs[side], "stats.dmp")
                raw = Path(sp).read_bytes() if os.path.isfile(sp) else b""
                rc = started[side].poll()
                st, resp = http("POST", f"{base}/api/done/{jobs[side]}", token,
                                {"rc": rc if rc is not None else -1,
                                 "stats_dmp": base64.b64encode(raw).decode("ascii")})
                info = s["sides"][side]
                info["stats"] = parse_stats(raw) if raw else {"size": 0}
                info["done_http_status"] = st
                info["done_response"] = resp
                info["reports"] = sorted(set(list_reports(dirs[side])) | set(list_reports(outs[side])))
                if raw and a.keep_stats:
                    shutil.copy2(sp, os.path.join(self.work, f"stats_{side}.dmp"))
            st, results = http("GET", f"{base}/api/results", token)
            s["lobby_results"] = results.get("results") if isinstance(results, dict) else results
            st, health = http("GET", f"{base}/api/health")
            s["tunnel"] = {k: health.get(k) for k in health if k.startswith("udp_")} if isinstance(health, dict) else health

            rc_exit = self.evaluate(outcome)
        except (Exception, KeyboardInterrupt) as e:
            s["error"] = f"{type(e).__name__}: {e}"
            log(f"error: {s['error']}")
            rc_exit = 2
        finally:
            self.cleanup()
            self.write_summary()
        return rc_exit

    def evaluate(self, outcome):
        s = self.summary
        checks = s["checks"]
        checks["settled"] = outcome == "settled"
        tun = s.get("tunnel") or {}
        checks["tunnel_zero_dropped"] = tun.get("udp_packets_dropped") == 0
        checks["tunnel_forwarded"] = (tun.get("udp_packets_forwarded") or 0) > 0
        stats_ok, oosy_ok, reports_ok, done_ok = True, True, True, True
        for side, info in s["sides"].items():
            st = info.get("stats") or {}
            if not st.get("size"):
                stats_ok = False
            if st.get("oosy") != 0:
                oosy_ok = False
            if info.get("reports"):
                reports_ok = False
            res = (s.get("lobby_results") or {}).get(info.get("job_id"))
            if not res or not res.get("ok") or res.get("stats_len") != st.get("size"):
                done_ok = False
        checks["stats_present"] = stats_ok
        checks["oosy_zero"] = oosy_ok
        checks["no_sync_or_except"] = reports_ok
        checks["done_uploaded"] = done_ok
        p1 = os.path.join(s["sides"]["p1"]["out_dir"], "stats.dmp")
        p2 = os.path.join(s["sides"]["p2"]["out_dir"], "stats.dmp")
        if os.path.isfile(p1) and os.path.isfile(p2):
            s["stats_identical"] = Path(p1).read_bytes() == Path(p2).read_bytes()
        s["ok"] = all(checks.values())
        if s["ok"]:
            return 0
        return 3 if outcome == "timeout" else 1

    def write_summary(self):
        path = self.a.summary or os.path.join(self.work, "summary.json")
        Path(path).write_text(json.dumps(self.summary, indent=2, ensure_ascii=False) + "\n")
        self.summary["summary_path"] = path
        print(json.dumps(self.summary, indent=2, ensure_ascii=False))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--p1", choices=KINDS, default="wine", help="Player1 (port 28581)")
    ap.add_argument("--p2", choices=KINDS, default="aot-aarch64", help="Player2 (port 28582)")
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", "/workspace/HTRA2Game"))
    ap.add_argument("--baked-dir", default=os.environ.get("RA2_BAKED_DIR", "/workspace/ra2-build/baked"))
    ap.add_argument("--runner-x86-64", default="/workspace/ra2-build/bin/x86_64/ra2_aot_runner")
    ap.add_argument("--runner-aarch64", default="/workspace/ra2-build/bin/aarch64/ra2_aot_runner")
    ap.add_argument("--qemu-ld-prefix", default="/usr/aarch64-linux-gnu")
    ap.add_argument("--wine", default=os.environ.get("RA2_WINE", ""))
    ap.add_argument("--winedebug", default="-all")
    ap.add_argument("--map", default=os.environ.get("RA2_MAP", ""), help="map file (name inside game dir or path)")
    ap.add_argument("--ai-players", type=int, default=0)
    ap.add_argument("--seed", type=int)
    ap.add_argument("--game-id", type=int)
    ap.add_argument("--port1", type=int, default=28581)
    ap.add_argument("--port2", type=int, default=28582)
    ap.add_argument("--http-port", type=int, default=0, help="0 = pick a free port")
    ap.add_argument("--udp-port", type=int, default=50000)
    ap.add_argument("--udp-bind", default="0.0.0.0",
                    help="UDP bind address of the mock tunnel relay (default 0.0.0.0). "
                         "LOCAL TESTING ONLY: do not run on a publicly reachable machine.")
    ap.add_argument("--tunnel-ip", default="127.0.0.1",
                    help="[Tunnel] Ip= written to spawn.ini (Wine rewrites 127.0.0.1 to 0.0.0.127)")
    ap.add_argument("--harness-url", default="",
                    help="reuse an already running mock_lobby_harness.py at this URL instead of "
                         "starting (and stopping) a private one; pass its --token via --token")
    ap.add_argument("--token", default="")
    ap.add_argument("--display", default="", help="use an existing X display instead of starting Xvfb")
    ap.add_argument("--screen", default="1024x768x16")
    ap.add_argument("--aot-split-user-dir", action="store_true",
                    help="give AOT sides a separate writable user dir for spawn.ini/stats.dmp")
    ap.add_argument("--aot-user-dir-args", default="",
                    help="runner option that takes the user dir (e.g. --user-dir); empty = do not pass")
    ap.add_argument("--aot-user-dir-env", default="RA2_USER_DIR",
                    help="environment variable set to the user dir for AOT sides when split")
    ap.add_argument("--wine-prefix-template", default=os.environ.get("RA2_WINE_PREFIX_TEMPLATE", ""),
                    help="initialized Wine prefix copied for each Wine side (faster than wineboot)")
    ap.add_argument("--sdl-audiodriver", default="dummy")
    ap.add_argument("--start-delay", type=float, default=18.0)
    ap.add_argument("--first", choices=("p1", "p2"), help="which side starts first")
    ap.add_argument("--timeout", type=float, default=900.0, help="seconds before giving up")
    ap.add_argument("--max-seconds", type=int, default=0, help="pass --max-seconds to AOT runners")
    ap.add_argument("--settle-grace", type=float, default=20.0,
                    help="seconds to wait after both stats.dmp appear before stopping")
    ap.add_argument("--auto-exit-score", action="store_true",
                    help="set RA2_AUTO_DISMISS_SCORE=1 for AOT sides so they leave the score screen "
                         "by themselves (Wine sides are unchanged)")
    ap.add_argument("--surrender-after", type=float, default=0,
                    help="seconds after start to try the xdotool surrender hook (0 = disabled)")
    ap.add_argument("--surrender-side", choices=("p1", "p2"), default="p1")
    ap.add_argument("--wm", choices=("auto", "openbox", "xfwm4", "none"), default="auto",
                    help="lightweight X11 window manager inside Xvfb (auto starts openbox/xfwm4 when --surrender-after > 0)")
    ap.add_argument("--surrender-window", default="Yuris Revenge", help="xdotool window name regex")
    ap.add_argument("--surrender-clicks", default="",
                    help='window-relative clicks "x,y;x,y" (default: calibrated flag, abandon, exit)')
    ap.add_argument("--work-dir", default="")
    ap.add_argument("--keep-stats", action="store_true", default=True)
    ap.add_argument("--summary", default="", help="write JSON summary here (default <work_dir>/summary.json)")
    ap.add_argument("--dry-run", action="store_true", help="generate configs and print commands only")
    a = ap.parse_args()
    return Runner(a).run()


if __name__ == "__main__":
    sys.exit(main())
