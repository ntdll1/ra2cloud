#!/usr/bin/env python3
"""Single-player (1P vs AI skirmish) RA2 test runner for Wine and the x86_64 AOT runner.

Starts an isolated Xvfb (1024x768), prepares a private game directory with
run_match.prepare_game_dir (the shared /workspace/HTRA2Game is only read through
symlinks), launches one side, plays a timed action script with xdotool XTEST,
takes periodic screenshots, optionally records the audio output to WAV, and
writes timeline.jsonl + summary.json.

Examples:
  python3 aot/tools/run_solo.py --engine wine --duration 90 --set GameSpeed=1 \
      --actions acts.txt --work-dir /workspace/ra2-build/logs/solo/wine1
  python3 aot/tools/run_solo.py --engine aot-x86_64 --duration 90 --record
  python3 aot/tools/run_solo.py send --work-dir /workspace/ra2-build/logs/solo/wine1 click 400 300

Action file (text, one action per line; or JSON list of objects / {"actions": [...]}):
  # seconds_since_game_start  action  args...      (time may be omitted = right after previous)
  30      drag 300 250 520 420
  +1      keydown ctrl
  +0.2    click 560 380
  +0.3    keyup ctrl
  +1      screenshot after_ctrl
  60      key Escape
  +1.5    click 938 339
Actions: click X Y [button] | rclick X Y | mclick X Y | move X Y | drag X1 Y1 X2 Y2 [button]
         mousedown [button] | mouseup [button] | key NAME | keydown NAME | keyup NAME
         type TEXT | screenshot [label] | sleep SECONDS | wait SECONDS | mark TEXT
         wait_for stats TIMEOUT | wait_for frame N TIMEOUT | wait_for menu N TIMEOUT
         wait_for dialog ID TIMEOUT | wait_for nodialog TIMEOUT | wait_for end TIMEOUT
         burst on|off
wait_for holds the script until the condition is met or TIMEOUT seconds pass; later
actions are shifted by the time spent waiting. frame/menu/dialog/nodialog need --probe.
"end" is stats.dmp or the score dialog (0x108). burst on|off toggles --burst-fps capture.
A click may name a --layout entry instead of coordinates: click @resume. Entries that
are missing or null are skipped and recorded as skipped.
Coordinates are game pixels (1024x768 game image) by default; prefix with "s:" for
absolute X screen pixels, e.g. "click s:500 s:300". See --coords.

Exit codes: 0 = run finished, 2 = prerequisite / setup error, 3 = interrupted.
"""
import argparse
import array
import json
import os
import re
import select
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE))
import run_match as rm  # noqa: E402  (reuse helpers; run_match is not modified)

DEFAULT_INI = REPO / "aot" / "fixtures" / "skirmish" / "spawn_1p_skirmish_normal.ini"
DEFAULT_MAP = "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
DEFAULT_RUNNER = "/workspace/ra2-build/bin/x86_64/ra2_aot_runner"
GAME_W, GAME_H = 1024, 768
AUDIO_RATE, AUDIO_CH = 48000, 2

ACTIONS = {"click", "rclick", "mclick", "move", "drag", "mousedown", "mouseup", "key", "keydown",
           "keyup", "type", "screenshot", "shot", "sleep", "wait", "mark", "wait_for", "burst"}

# Guest addresses: docs/ra2-dialogs.md and tools/calib/calib.py.
G_FRAME, G_ACTIVE = 0xA8ED84, 0xA8E9A0
G_MENU, G_MODE, G_SKIP_SCORE = 0xA8EDA0, 0xA8B238, 0xBB342C
G_DLG_STACK, G_DLG_DEPTH = 0xB72D28, 0xB72F50
G_SIG_VA, G_SIG = 0x8332E8, b"GameSpeed\0"
DIALOGS = {0xB5: "ingame_menu", 0xBBA: "ingame_menu_mp", 0xFF: "ingame_menu_ff", 0xB6: "abort_confirm",
           0x73: "diplomacy", 0x108: "score"}
SCORE_DIALOG = 0x108
# YR 1.001 object layout, checked under Wine.
G_TACTICAL, TACTICAL_POS = 0x887324, 0xB0
G_BULLETS, G_UNITS, G_PLAYER = 0xA8ED40, 0x8B4108, 0xA83D4C
BULLET_TYPE, BULLET_OWNER, UNIT_TYPE, TECHNO_OWNER, TYPE_ID = 0xAC, 0xB0, 0x6C4, 0x21C, 0x24


def log(msg):
    print(f"[run_solo {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


# ---------------------------------------------------------------- actions
def parse_actions_text(text):
    acts = []
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].strip() if not raw.lstrip().startswith("{") else raw.strip()
        if not line:
            continue
        if line.startswith("{"):
            acts.append(normalize_obj(json.loads(line), n))
            continue
        parts = shlex.split(line)
        t = None
        if re.fullmatch(r"\+?\d+(\.\d+)?", parts[0]):
            t = parts.pop(0)
        if not parts:
            raise ValueError(f"line {n}: no action")
        acts.append(make_action(t, parts[0], parts[1:], n))
    return acts


def normalize_obj(o, n):
    o = dict(o)
    t = o.pop("t", o.pop("time", o.pop("at", None)))
    name = o.pop("action", o.pop("do", o.pop("cmd", None)))
    if name is None:
        raise ValueError(f"action {n}: missing 'action'")
    args = o.pop("args", None)
    if args is None:
        args = []
        if "x" in o and "y" in o:
            args += [o.pop("x"), o.pop("y")]
        if "x2" in o and "y2" in o:
            args += [o.pop("x2"), o.pop("y2")]
        for k in ("button", "key", "label", "seconds", "text"):
            if k in o:
                args.append(o.pop(k))
    if isinstance(args, str):
        args = shlex.split(args)
    return make_action(t, name, [str(a) for a in args], n)


def make_action(t, name, args, n):
    name = name.lower()
    if name not in ACTIONS:
        raise ValueError(f"action {n}: unknown action {name!r}")
    rel = False
    tv = None
    if t is not None:
        s = str(t)
        rel = s.startswith("+")
        tv = float(s[1:] if rel else s)
    return {"line": n, "t": tv, "rel": rel, "name": "screenshot" if name == "shot" else name,
            "args": list(args), "raw": " ".join([str(t)] if t is not None else []) + " " + name + " " + " ".join(args)}


def load_actions(path):
    text = Path(path).read_text(encoding="utf-8")
    if text.lstrip().startswith("[") or text.lstrip().startswith('{"actions"'):
        data = json.loads(text)
        if isinstance(data, dict):
            data = data["actions"]
        return [normalize_obj(o, i + 1) for i, o in enumerate(data)]
    return parse_actions_text(text)


def schedule(acts):
    """Resolve times: absolute = seconds since game start; +N = N seconds after previous."""
    prev = 0.0
    for a in acts:
        if a["t"] is None:
            a["at"] = prev
        elif a["rel"]:
            a["at"] = prev + a["t"]
        else:
            a["at"] = a["t"]
        prev = a["at"]
    return sorted(acts, key=lambda a: a["at"])


class GuestMem:
    """Read-only view of guest memory through /proc/<pid>/mem."""

    def __init__(self, pid, aot):
        self.fd = os.open(f"/proc/{pid}/mem", os.O_RDONLY)
        cands = [0]
        if aot:  # the runtime reserves one 4 GiB anonymous arena
            cands = []
            for line in open(f"/proc/{pid}/maps"):
                a, b = (int(x, 16) for x in line.split()[0].split("-"))
                if b - a >= 1 << 32:
                    cands += [a, b - (1 << 32)] + [a + o for o in range(4096, min(b - a - (1 << 32), 1 << 26) + 1, 4096)]
        for c in cands:
            self.base = c
            try:
                if self.read(G_SIG_VA, len(G_SIG)) == G_SIG:
                    return
            except OSError:
                pass
        self.close()
        raise OSError("guest memory not found")

    def read(self, va, n):
        b = os.pread(self.fd, n, self.base + va)
        if len(b) != n:
            raise OSError("short read")
        return b

    def u32(self, va):
        return int.from_bytes(self.read(va, 4), "little")

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None

    def state(self):
        depth = self.u32(G_DLG_DEPTH)
        dlgs = []
        if 0 < depth <= 16:
            raw = self.read(G_DLG_STACK, 8 * depth)
            for i in range(depth):
                hwnd = int.from_bytes(raw[8 * i:8 * i + 4], "little")
                did = int.from_bytes(raw[8 * i + 4:8 * i + 8], "little")
                if did or hwnd:
                    dlgs.append({"id": did, "name": DIALOGS.get(did, f"0x{did:x}"), "hwnd": hwnd})
        return {"frame": self.u32(G_FRAME), "active": self.read(G_ACTIVE, 1)[0], "menu": self.u32(G_MENU),
                "mode": self.u32(G_MODE), "skip_score": self.read(G_SKIP_SCORE, 1)[0],
                "depth": depth, "dialogs": dlgs}

    def camera(self):
        tac = self.u32(G_TACTICAL)
        if not tac:
            return None
        b = self.read(tac + TACTICAL_POS, 8)
        return [int.from_bytes(b[:4], "little", signed=True), int.from_bytes(b[4:], "little", signed=True)]

    def vector(self, va, cap=512):
        items, n = self.u32(va + 4), self.u32(va + 0x10)
        if not items or not n or n > cap:
            return []
        raw = self.read(items, 4 * n)
        return [int.from_bytes(raw[i:i + 4], "little") for i in range(0, 4 * n, 4)]

    def type_id(self, t):
        return self.read(t + TYPE_ID, 24).split(b"\0")[0].decode("latin-1")


class XCapture:
    """Root-window capture through libX11, used when ImageMagick import is missing."""

    def __init__(self, display):
        import ctypes
        import ctypes.util

        class XImage(ctypes.Structure):
            _fields_ = [("width", ctypes.c_int), ("height", ctypes.c_int), ("xoffset", ctypes.c_int),
                        ("format", ctypes.c_int), ("data", ctypes.c_void_p), ("byte_order", ctypes.c_int),
                        ("bitmap_unit", ctypes.c_int), ("bitmap_bit_order", ctypes.c_int),
                        ("bitmap_pad", ctypes.c_int), ("depth", ctypes.c_int), ("bytes_per_line", ctypes.c_int),
                        ("bits_per_pixel", ctypes.c_int), ("red_mask", ctypes.c_ulong),
                        ("green_mask", ctypes.c_ulong), ("blue_mask", ctypes.c_ulong)]
        x = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")
        x.XOpenDisplay.restype = ctypes.c_void_p
        x.XDefaultRootWindow.restype = ctypes.c_ulong
        x.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
        for fn in (x.XDisplayWidth, x.XDisplayHeight):
            fn.argtypes = [ctypes.c_void_p, ctypes.c_int]
        x.XGetImage.restype = ctypes.POINTER(XImage)
        x.XGetImage.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int, ctypes.c_uint,
                                ctypes.c_uint, ctypes.c_ulong, ctypes.c_int]
        x.XDestroyImage.argtypes = [ctypes.POINTER(XImage)]
        x.XCloseDisplay.argtypes = [ctypes.c_void_p]
        self.ct, self.x = ctypes, x
        self.d = x.XOpenDisplay(display.encode())
        if not self.d:
            raise OSError(f"cannot open display {display}")
        self.root = x.XDefaultRootWindow(self.d)
        self.w, self.h = x.XDisplayWidth(self.d, 0), x.XDisplayHeight(self.d, 0)

    def save(self, path):
        from PIL import Image
        ip = self.x.XGetImage(self.d, self.root, 0, 0, self.w, self.h, 0xFFFFFFFF, 2)
        if not ip:
            raise OSError("XGetImage failed")
        try:
            im = ip.contents
            buf = self.ct.string_at(im.data, im.bytes_per_line * im.height)
            if im.bits_per_pixel == 16 and im.red_mask == 0xF800:
                mode = "BGR;16"
            elif im.bits_per_pixel == 32 and im.red_mask == 0xFF0000:
                mode = "BGRX"
            else:
                raise OSError(f"unsupported X visual {im.bits_per_pixel}bpp")
            Image.frombuffer("RGB", (im.width, im.height), buf, "raw", mode, im.bytes_per_line, 1).save(path)
        finally:
            self.x.XDestroyImage(ip)

    def close(self):
        if self.d:
            self.x.XCloseDisplay(self.d)
            self.d = None


# ---------------------------------------------------------------- runner
class Solo:
    def __init__(self, a):
        self.a = a
        self.procs = []          # (name, Popen, file)
        self.work = None
        self.t0_mono = time.monotonic()
        self.t0_wall = time.time()
        self.game_start_mono = None
        self.timeline = None
        self.summary = {"ok": False, "events": {}, "problems": [], "notes": []}
        self.shot_n = 0
        self.shots = []
        self.burst = []
        self.burst_pruned = 0
        self.burst_keep_all = False
        self.burst_active = False
        self.last_nonblack = None
        self.next_burst = 0.0
        self.held_keys = set()
        self.held_buttons = set()
        self.win = None
        self.win_seen = False
        self.stats_seen = False
        self.audio = {"requested": a.record, "ok": False, "method": None}
        self.sink_module = None
        self.pulse_server = None
        self.parec = None
        self.fifo_fd = None
        self.fifo_buf = b""
        self.pending_live = []
        self.exit_code = None
        self.exit_mono = None
        self.mem = None
        self.gstate = None
        self.next_probe = 0.0
        self.probe_log = []
        self.burst_forced = False
        self.xcap = None
        self.layout = {}
        self.skipped = []
        self.waits = []
        self.shots_seen = {}
        self.live_bullets = set()
        self.fire_log = []

    # ---- timeline
    def ev(self, kind, **kw):
        now = time.monotonic()
        rec = {"event": kind, "mono": round(now, 3),
               "t": round(now - self.game_start_mono, 3) if self.game_start_mono else None,
               "wall": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime()) + f".{int((time.time() % 1) * 1000):03d}"}
        rec.update(kw)
        if self.timeline:
            self.timeline.write(json.dumps(rec, ensure_ascii=False) + "\n")
            self.timeline.flush()
        return rec

    def start(self, name, cmd, cwd=None, env=None, logname=None, stdout=None):
        lf = stdout or open(os.path.join(self.work, logname or f"{name}.log"), "wb")
        p = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=lf, stderr=subprocess.STDOUT,
                             stdin=subprocess.DEVNULL, start_new_session=True)
        self.procs.append((name, p, lf))
        log(f"started {name} pid={p.pid}: {' '.join(cmd)}")
        return p

    # ---- setup
    def check(self):
        a = self.a
        probs = []
        if not os.path.isdir(a.game_dir):
            probs.append(f"game dir missing: {a.game_dir}")
        if not os.path.isfile(a.ini):
            probs.append(f"spawn ini missing: {a.ini}")
        if not os.path.isfile(a.map):
            probs.append(f"map missing: {a.map}")
        if a.engine == "wine":
            self.wine = rm.find_wine(a.wine)
            if not self.wine:
                probs.append("wine not found")
        else:
            if not (os.path.isfile(a.runner) and os.access(a.runner, os.X_OK)):
                probs.append(f"runner missing: {a.runner}")
            for b in ("gamemd_baked.bin", "htesport_baked.bin"):
                if not os.path.isfile(os.path.join(a.baked_dir, b)):
                    probs.append(f"baked image missing: {b}")
        if not a.display and not rm.which("Xvfb"):
            probs.append("Xvfb not found")
        if not rm.which("xdotool"):
            self.summary["notes"].append("xdotool not found: actions will fail")
        if not rm.which("import"):
            self.summary["notes"].append("ImageMagick import not found: capturing through libX11")
        if a.layout:
            try:
                self.layout = json.loads(Path(a.layout).read_text(encoding="utf-8")).get("points", {})
            except (OSError, ValueError) as e:
                probs.append(f"bad --layout {a.layout}: {e}")
        for s in a.set:
            if "=" not in s:
                probs.append(f"--set expects KEY=VAL: {s}")
        if a.actions and not os.path.isfile(a.actions):
            probs.append(f"actions file missing: {a.actions}")
        return probs

    def apply_overrides(self, text):
        applied = {}
        lines = text.replace("\r\n", "\n").split("\n")
        for s in self.a.set:
            key, val = s.split("=", 1)
            key = key.strip()
            sec = None
            if "." in key:
                sec, key = key.split(".", 1)
            done = False
            cur = ""
            for i, line in enumerate(lines):
                st = line.strip()
                if st.startswith("[") and st.endswith("]"):
                    cur = st[1:-1]
                    continue
                if "=" in st and st.split("=", 1)[0].strip().lower() == key.lower() and \
                        (sec is None or cur.lower() == sec.lower()):
                    lines[i] = f"{st.split('=', 1)[0].strip()}={val}"
                    done = True
                    break
            if not done:
                # insert into [Settings] (or the named section)
                target = (sec or "Settings").lower()
                idx = None
                cur = ""
                for i, line in enumerate(lines):
                    st = line.strip()
                    if st.startswith("[") and st.endswith("]"):
                        if cur.lower() == target and idx is None:
                            idx = i
                        cur = st[1:-1]
                if cur.lower() == target and idx is None:
                    idx = len(lines)
                if idx is None:
                    lines += [f"[{sec or 'Settings'}]", f"{key}={val}"]
                else:
                    lines.insert(idx, f"{key}={val}")
            applied[s] = "replaced" if done else "added"
        return "\r\n".join(lines), applied

    # ---- window / coordinates
    def xdo(self, *args, timeout=10):
        env = dict(os.environ, DISPLAY=self.display)
        return subprocess.run(["xdotool", *args], env=env, capture_output=True, text=True, timeout=timeout)

    def find_window(self):
        try:
            ids = self.xdo("search", "--onlyvisible", "--name", ".").stdout.split()
        except Exception:
            return None
        best = None
        for wid in ids:
            try:
                pid = int(self.xdo("getwindowpid", wid).stdout.strip())
            except Exception:
                continue
            if not self.game or (pid != self.game.pid and not rm.Runner._is_descendant_pid(pid, self.game.pid)):
                continue
            g = self.geom(wid)
            if not g or g[2] < 200 or g[3] < 150:
                continue
            if best is None or g[2] * g[3] > best[1][2] * best[1][3]:
                best = (wid, g)
        return best

    def geom(self, wid):
        env = dict(os.environ, DISPLAY=self.display)
        try:
            out = subprocess.run(["xwininfo", "-id", wid], env=env, capture_output=True, text=True,
                                 timeout=5).stdout
        except Exception:
            return None
        def f(pat):
            m = re.search(pat + r":\s+(-?\d+)", out)
            return int(m.group(1)) if m else None
        x, y = f("Absolute upper-left X"), f("Absolute upper-left Y")
        w, h = f("Width"), f("Height")
        if None in (x, y, w, h):
            return None
        return (x, y, w, h)

    def refresh_window(self):
        if self.win:
            g = self.geom(self.win[0])
            if g:
                self.win = (self.win[0], g)
                return self.win
            self.win = None
        self.win = self.find_window()
        return self.win

    def to_screen(self, tok):
        tok = str(tok)
        if tok.startswith("s:"):
            return int(round(float(tok[2:]))), None
        return None, float(tok)

    def point(self, tx, ty):
        sx, gx = self.to_screen(tx)
        sy, gy = self.to_screen(ty)
        if sx is not None and sy is not None:
            return sx, sy, None
        w = self.refresh_window()
        if self.a.coords == "screen":
            return int(round(gx if gx is not None else sx)), int(round(gy if gy is not None else sy)), None
        if not w:
            raise RuntimeError("game window not found; cannot map game coordinates")
        wx, wy, ww, wh = w[1]
        px = sx if sx is not None else int(round(wx + gx * ww / GAME_W))
        py = sy if sy is not None else int(round(wy + gy * wh / GAME_H))
        return px, py, {"window": w[0], "geom": list(w[1])}

    # ---- input primitives (XTEST, never --window)
    def move(self, x, y):
        self.xdo("mousemove", "--sync", str(x), str(y))
        time.sleep(0.05)

    def click_at(self, x, y, button="1", hold=0.12):
        self.move(x, y)
        time.sleep(0.1)
        self.xdo("mousedown", button)
        time.sleep(hold)
        self.xdo("mouseup", button)

    def do_action(self, act, source):
        name, args = act["name"], list(act["args"])
        info = {"action": name, "args": args, "source": source, "spec": act.get("raw", "").strip()}
        if args and str(args[0]).startswith("@") and name in ("click", "rclick", "mclick", "move"):
            pt = self.layout.get(args[0][1:])
            if not pt:
                info.update(ok=True, skipped=f"layout point {args[0]} not calibrated")
                self.skipped.append(args[0])
                self.ev("action", **info)
                log(f"action[{source}] {info['spec']} -> skipped (not calibrated)")
                return info
            args = [str(pt[0]), str(pt[1])] + args[1:]
            info["resolved"] = args
        try:
            if name == "wait_for":
                raise RuntimeError("wait_for is only supported in --actions scripts")
            if name == "burst":
                self.burst_forced = bool(args) and args[0].lower() == "on"
            elif name in ("click", "rclick", "mclick"):
                x, y, w = self.point(args[0], args[1])
                btn = args[2] if len(args) > 2 else {"click": "1", "rclick": "3", "mclick": "2"}[name]
                self.click_at(x, y, btn)
                info.update(screen=[x, y], window=w)
            elif name == "move":
                x, y, w = self.point(args[0], args[1])
                self.move(x, y)
                info.update(screen=[x, y], window=w)
            elif name == "drag":
                x1, y1, w = self.point(args[0], args[1])
                x2, y2, _ = self.point(args[2], args[3])
                btn = args[4] if len(args) > 4 else "1"
                self.move(x1, y1)
                time.sleep(0.15)
                self.xdo("mousedown", btn)
                self.held_buttons.add(btn)
                steps = 12
                for i in range(1, steps + 1):
                    self.xdo("mousemove", str(int(x1 + (x2 - x1) * i / steps)), str(int(y1 + (y2 - y1) * i / steps)))
                    time.sleep(0.03)
                time.sleep(0.15)
                self.xdo("mouseup", btn)
                self.held_buttons.discard(btn)
                info.update(screen=[[x1, y1], [x2, y2]], window=w)
            elif name in ("mousedown", "mouseup"):
                btn = args[0] if args else "1"
                if len(args) >= 3:
                    x, y, w = self.point(args[1], args[2])
                    self.move(x, y)
                    info.update(screen=[x, y])
                self.xdo(name, btn)
                (self.held_buttons.add if name == "mousedown" else self.held_buttons.discard)(btn)
            elif name in ("key", "keydown", "keyup"):
                k = args[0]
                self.xdo(name, k)
                if name == "keydown":
                    self.held_keys.add(k)
                elif name == "keyup":
                    self.held_keys.discard(k)
                time.sleep(0.05)
            elif name == "type":
                self.xdo("type", " ".join(args))
            elif name in ("sleep", "wait"):
                time.sleep(float(args[0]) if args else 1.0)
            elif name == "mark":
                info["mark"] = " ".join(args)
            if name == "screenshot":
                self.screenshot(args[0] if args else "action")
            info["ok"] = True
        except Exception as e:
            info["ok"] = False
            info["error"] = f"{type(e).__name__}: {e}"
        self.ev("action", **info)
        log(f"action[{source}] {info['spec']} -> {'ok' if info['ok'] else info.get('error')}")
        return info

    def release_held(self):
        for k in list(self.held_keys):
            try:
                self.xdo("keyup", k)
            except Exception:
                pass
        for b in list(self.held_buttons):
            try:
                self.xdo("mouseup", b)
            except Exception:
                pass
        self.held_keys.clear()
        self.held_buttons.clear()

    # ---- screenshots
    def frame_stats(self, path):
        """Return (mean, max) of the luminance, or None."""
        try:
            from PIL import Image
            im = Image.open(path).convert("L")
            lo, hi = im.getextrema()
            hist = im.histogram()
            n = sum(hist) or 1
            mean = sum(i * c for i, c in enumerate(hist)) / n
            return round(mean, 3), hi
        except Exception:
            try:
                out = subprocess.run(["identify", "-format", "%[fx:mean*255] %[fx:maxima*255]", path],
                                     capture_output=True, text=True, timeout=10).stdout.split()
                return round(float(out[0]), 3), float(out[1])
            except Exception:
                return None

    def screenshot(self, label="", burst=False):
        self.shot_n += 1
        now = time.monotonic()
        t = now - self.game_start_mono if self.game_start_mono else 0.0
        safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", label)[:40]
        prefix = "burst" if burst else "shot"
        fn = f"{prefix}_{self.shot_n:04d}_t{t:08.3f}" + (f"_{safe}" if safe else "") + ".png"
        path = os.path.join(self.burst_dir if burst else self.shots_dir, fn)
        env = dict(os.environ, DISPLAY=self.display)
        try:
            if rm.which("import"):
                r = subprocess.run(["import", "-window", "root", path], env=env, capture_output=True, timeout=20)
                ok = r.returncode == 0 and os.path.isfile(path)
            else:
                if self.xcap is None:
                    self.xcap = XCapture(self.display)
                self.xcap.save(path)
                ok = os.path.isfile(path)
        except Exception:
            ok = False
        done = time.monotonic()
        fs = self.frame_stats(path) if ok else None
        nonblack = None
        if fs:
            nonblack = fs[1] > self.a.black_threshold
            if nonblack:
                self.last_nonblack = {"file": os.path.relpath(path, self.work), "mono": round(now, 3),
                                      "t": round(t, 3), "mean": fs[0], "max": fs[1]}
        if not burst:
            w = self.refresh_window()
            rec = {"file": os.path.relpath(path, self.work) if ok else None, "label": label, "ok": ok,
                   "capture_done_mono": round(done, 3), "nonblack": nonblack,
                   "window": {"id": w[0], "geom": list(w[1])} if w else None}
            if self.gstate:
                rec["guest"] = self.brief_state()
            self.ev("screenshot", **rec)
        if ok:
            ent = {"file": os.path.relpath(path, self.work), "t": round(t, 3), "mono": round(now, 3),
                   "label": label, "nonblack": nonblack}
            if burst:
                self.burst.append(ent)
                with open(os.path.join(self.burst_dir, "burst_index.jsonl"), "a") as bf:
                    bf.write(json.dumps(ent) + "\n")
            else:
                self.shots.append(ent)
        return path if ok else None

    def prune_ring(self):
        """Ring mode: drop burst frames older than ring_seconds, keeping the last non-black one."""
        if self.a.ring_seconds <= 0 or self.burst_keep_all:
            return
        cutoff = time.monotonic() - self.a.ring_seconds
        keep = []
        for e in self.burst:
            if e["mono"] < cutoff and not (self.last_nonblack and e["file"] == self.last_nonblack["file"]): 
                try:
                    os.remove(os.path.join(self.work, e["file"]))
                    self.burst_pruned += 1
                except OSError:
                    pass
            else:
                keep.append(e)
        self.burst = keep

    # ---- audio
    def start_private_pulse(self, sink):
        if not rm.which("pulseaudio"):
            raise RuntimeError("pulseaudio not found")
        d = os.path.join(self.work, "pulse")
        os.makedirs(d, mode=0o700, exist_ok=True)
        sock = os.path.join(d, "native")
        penv = dict(os.environ, DBUS_SESSION_BUS_ADDRESS="unix:path=" + os.path.join(d, "nodbus"))
        cmd = ["pulseaudio", "--daemonize=no", "--exit-idle-time=-1", "--use-pid-file=no", "-n",
               "--load=module-native-protocol-unix socket=" + sock + " auth-anonymous=1",
               f"--load=module-null-sink sink_name={sink} rate={AUDIO_RATE} channels=2"]
        self.start("pulseaudio", cmd, env=penv, logname="pulseaudio.log")
        for _ in range(50):
            if os.path.exists(sock):
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("private pulseaudio did not start (see pulseaudio.log)")
        self.pulse_server = "unix:" + sock
        time.sleep(0.3)

    def audio_start(self, env):
        a = self.a
        if not a.record:
            self.audio["method"] = "disabled"
            return
        self.audio_wav = os.path.join(self.work, "audio.wav")
        method = a.audio
        if method in ("auto", "pulse"):
            try:
                if not (rm.which("pactl") and rm.which("parec")):
                    raise RuntimeError("pactl/parec not found")
                name = f"ra2solo_{os.getpid()}"
                r = subprocess.run(["pactl", "load-module", "module-null-sink", f"sink_name={name}",
                                    f"rate={AUDIO_RATE}", "channels=2",
                                    "sink_properties=device.description=ra2solo"],
                                   capture_output=True, text=True, timeout=10)
                if r.returncode == 0:
                    self.sink_module = r.stdout.strip()
                else:
                    # Shared server may forbid module loading; run a private PulseAudio instead.
                    self.audio["shared_pulse_error"] = r.stderr.strip()
                    name = "solo"
                    self.start_private_pulse(name)
                self.sink_name = name
                self.audio_raw = os.path.join(self.work, "audio.raw")
                penv = dict(os.environ)
                if self.pulse_server:
                    penv["PULSE_SERVER"] = self.pulse_server
                    env["PULSE_SERVER"] = self.pulse_server
                self.parec = self.start("parec", ["parec", "-d", f"{name}.monitor", "--format=s16le",
                                                  f"--rate={AUDIO_RATE}", "--channels=2", self.audio_raw],
                                        logname="parec.log", env=penv)
                time.sleep(0.3)
                if self.parec.poll() is not None:
                    raise RuntimeError("parec exited immediately")
                env["PULSE_SINK"] = name
                if a.engine != "wine":
                    env["SDL_AUDIODRIVER"] = "pulseaudio"
                self.audio.update(method="pulse-null-sink", sink=name,
                                  server=self.pulse_server or "default",
                                  note="PulseAudio null sink + parec monitor; playback timing unchanged")
                self.audio_t0 = time.monotonic()
                return
            except Exception as e:
                self.audio["pulse_error"] = str(e)
                self.audio_stop_parec()
                self.unload_sink()
                if method == "pulse":
                    self.audio["method"] = "failed"
                    return
        if a.engine != "wine" and method in ("auto", "disk"):
            self.audio_disk = os.path.join(self.work, "audio_disk.raw")
            env["SDL_AUDIODRIVER"] = "disk"
            env["SDL_DISKAUDIOFILE"] = self.audio_disk
            self.audio.update(method="sdl-disk",
                              note="SDL disk audio driver; may change playback pacing")
            return
        self.audio["method"] = "failed"
        if a.engine == "wine":
            self.audio.setdefault("note", "Wine recording needs PulseAudio (no disk fallback)")

    def audio_stop_parec(self):
        if self.parec and self.parec.poll() is None:
            try:
                os.killpg(self.parec.pid, signal.SIGINT)
                self.parec.wait(timeout=5)
            except Exception:
                try:
                    os.killpg(self.parec.pid, signal.SIGKILL)
                except Exception:
                    pass

    def unload_sink(self):
        if self.sink_module:
            subprocess.run(["pactl", "unload-module", self.sink_module], capture_output=True, timeout=10)
            self.sink_module = None

    def audio_finish(self):
        au = self.audio
        try:
            raw = None
            src_rate = AUDIO_RATE
            if au.get("method") == "pulse-null-sink":
                self.audio_stop_parec()
                raw = Path(self.audio_raw).read_bytes() if os.path.isfile(self.audio_raw) else b""
            elif au.get("method") == "sdl-disk":
                raw = Path(self.audio_disk).read_bytes() if os.path.isfile(self.audio_disk) else b""
                au["note"] += "; disk file assumed s16le 44100 Hz stereo (SDL disk defaults), not verified"
                src_rate = 44100
            if raw is None:
                return
            raw = raw[: len(raw) - (len(raw) % (2 * AUDIO_CH))]
            with wave.open(self.audio_wav, "wb") as w:
                w.setnchannels(AUDIO_CH)
                w.setsampwidth(2)
                w.setframerate(src_rate)
                w.writeframes(raw)
            s = array.array("h")
            s.frombytes(raw)
            n = len(s)
            peak = max((abs(v) for v in s), default=0) if n else 0
            rms = (sum(v * v for v in s) / n) ** 0.5 if n else 0.0
            nz = sum(1 for v in s if v) if n else 0
            au.update(ok=True, wav=os.path.relpath(self.audio_wav, self.work), bytes=len(raw),
                      seconds=round(n / (AUDIO_CH * src_rate), 2), peak=peak, rms=round(rms, 1),
                      nonzero_fraction=round(nz / n, 4) if n else 0.0, silent=(peak < 50))
            if getattr(self, "audio_t0", None) and self.game_start_mono:
                au["start_rel_game"] = round(self.audio_t0 - self.game_start_mono, 3)
            for p in (getattr(self, "audio_raw", None), getattr(self, "audio_disk", None)):
                if p and os.path.isfile(p) and au.get("method") == "pulse-null-sink":
                    os.remove(p)
        except Exception as e:
            au["ok"] = False
            au["error"] = f"{type(e).__name__}: {e}"
        finally:
            self.unload_sink()

    # ---- live input
    def open_fifo(self):
        self.fifo = os.path.join(self.work, "actions.fifo")
        if os.path.exists(self.fifo):
            os.remove(self.fifo)
        os.mkfifo(self.fifo)
        self.fifo_fd = os.open(self.fifo, os.O_RDWR | os.O_NONBLOCK)

    def poll_fifo(self):
        if self.fifo_fd is None:
            return []
        out = []
        try:
            r, _, _ = select.select([self.fifo_fd], [], [], 0)
            if r:
                data = os.read(self.fifo_fd, 65536)
                self.fifo_buf += data
        except Exception:
            pass
        while b"\n" in self.fifo_buf:
            line, self.fifo_buf = self.fifo_buf.split(b"\n", 1)
            if line.strip():
                out.append(line.decode("utf-8", "replace"))
        return out

    def handle_live(self, line):
        s = line.strip()
        if s.lower() in ("stop", "quit"):
            self.ev("live_stop", line=s)
            return "stop"
        try:
            if s.startswith("{"):
                acts = [normalize_obj(json.loads(s), 0)]
            else:
                acts = parse_actions_text(s)
        except Exception as e:
            self.ev("live_error", line=s, error=str(e))
            return None
        now = time.monotonic() - self.game_start_mono
        # chain relative times onto the last queued live action, across FIFO lines
        last = getattr(self, "last_live_at", None)
        base = max(now, last) if last is not None else now
        prev = base if last is not None and last >= now else None
        for a in acts:
            if a["t"] is None:
                at = base if prev is None else prev
            elif a["rel"]:
                at = (base if prev is None else prev) + a["t"]
            else:
                at = max(a["t"], now)
            a["live_at"] = at
            prev = at
            self.last_live_at = at
            self.pending_live.append(a)
        self.ev("live_received", line=s, count=len(acts))
        return None

    # ---- monitoring
    def monitor(self):
        outs = self.out_dirs
        if not self.stats_seen:
            for d in outs:
                p = rm.ci_find(d, "stats.dmp")
                if p and os.path.getsize(p) > 0:
                    self.stats_seen = True
                    self.stats_mono = time.monotonic()
                    self.ev("stats_dmp", path=p, size=os.path.getsize(p))
                    break
        w = self.refresh_window()
        if w and not self.win_seen:
            self.win_seen = True
            self.ev("window_appeared", id=w[0], geom=list(w[1]))
        elif not w and self.win_seen and not getattr(self, "win_gone", False):
            self.win_gone = True
            self.ev("window_gone")
        if self.game and self.exit_code is None:
            rc = self.game.poll()
            if rc is not None:
                self.exit_code = rc
                self.exit_mono = time.monotonic()
                self.ev("process_exit", exit_code=rc)

    # ---- guest probe
    def brief_state(self):
        g = self.gstate
        out = {"frame": g["frame"], "menu": g["menu"], "dialogs": [d["name"] for d in g["dialogs"]]}
        if self.mem is not None and g["active"]:
            try:
                out["camera"] = self.mem.camera()
            except OSError:
                pass
        if self.shots_seen:
            out["fire"] = dict(self.shots_seen)
        return out

    def fire_thread(self):
        """Sample projectiles off the main loop, which blocks on screenshots and input."""
        m = None
        while not self.fire_stop.is_set() and self.game.poll() is None:
            if m is None:
                try:
                    m = GuestMem(self.game.pid, self.a.engine != "wine")
                except OSError:
                    self.fire_stop.wait(1.0)
                    continue
            try:
                if m.read(G_ACTIVE, 1)[0]:
                    self.track_fire(m)
            except OSError:
                pass
            self.fire_stop.wait(0.01)
        if m is not None:
            m.close()

    def track_fire(self, m):
        """Count new projectiles by owner unit type, e.g. MTNK/Cannon/mine."""
        try:
            cur = set(m.vector(G_BULLETS))
            new = cur - self.live_bullets
            self.live_bullets = cur
            if not new:
                return
            units = set(m.vector(G_UNITS, 4096))
            me = m.u32(G_PLAYER)
            for b in new:
                try:
                    owner = m.u32(b + BULLET_OWNER)
                    if owner not in units:
                        continue
                    key = f"{m.type_id(m.u32(owner + UNIT_TYPE))}/{m.type_id(m.u32(b + BULLET_TYPE))}/" \
                          f"{'mine' if m.u32(owner + TECHNO_OWNER) == me else 'other'}"
                except OSError:
                    continue
                self.shots_seen[key] = self.shots_seen.get(key, 0) + 1
                self.fire_log.append({"t": round(time.monotonic() - self.game_start_mono, 2),
                                      "frame": m.u32(G_FRAME), "kind": key})
        except OSError:
            pass

    def probe(self, force=False):
        if not self.a.probe or not self.game or self.exit_code is not None:
            return
        now = time.monotonic()
        if not force and now < self.next_probe:
            return
        self.next_probe = now + 0.2
        try:
            if self.mem is None:
                self.mem = GuestMem(self.game.pid, self.a.engine != "wine")
                self.ev("probe_attached")
            st = self.mem.state()
        except OSError:
            if self.mem is not None:
                self.mem.close()
                self.mem = None
            self.next_probe = now + 1.0
            return
        key = (st["active"], st["menu"], st["mode"], st["skip_score"], st["depth"],
               tuple(d["id"] for d in st["dialogs"]))
        self.gstate = st
        if key != getattr(self, "probe_key", None):
            self.probe_key = key
            rec = self.ev("guest", **st)
            self.probe_log.append({"t": rec["t"], **st})

    def wait_met(self, args):
        kind = args[0].lower()
        g = self.gstate
        ids = [d["id"] for d in g["dialogs"]] if g else []
        if kind == "stats":
            return self.stats_seen
        if kind == "end":
            return self.stats_seen or SCORE_DIALOG in ids
        if g is None:
            return False
        if kind == "frame":
            return bool(g["active"]) and g["frame"] >= int(args[1], 0)
        if kind == "menu":
            return g["menu"] == int(args[1], 0)
        if kind == "dialog":
            return int(args[1], 0) in ids
        if kind == "nodialog":
            return g["depth"] == 0
        raise ValueError(f"unknown wait_for condition {kind!r}")

    # ---- main
    def run(self):
        a = self.a
        s = self.summary
        probs = self.check()
        if a.work_dir:
            self.work = os.path.abspath(a.work_dir)
        else:
            self.work = f"/workspace/ra2-build/logs/solo/{a.engine}-{time.strftime('%Y%m%d-%H%M%S')}"
        if os.path.isdir(self.work) and os.listdir(self.work) and not a.reuse_work_dir:
            probs.append(f"work dir not empty: {self.work} (use --reuse-work-dir)")
        os.makedirs(self.work, exist_ok=True)
        s["work_dir"] = self.work
        if probs:
            s["problems"] = probs
            for p in probs:
                log(f"prereq: {p}")
            self.write_summary()
            return 2
        self.timeline = open(os.path.join(self.work, "timeline.jsonl"), "w", encoding="utf-8")
        self.shots_dir = os.path.join(self.work, "shots")
        self.burst_dir = os.path.join(self.work, "burst")
        os.makedirs(self.burst_dir, exist_ok=True)
        os.makedirs(self.shots_dir, exist_ok=True)
        rc = 0
        self.game = None

        def _on_term(signum, frame):
            raise KeyboardInterrupt(f"signal {signum}")
        signal.signal(signal.SIGTERM, _on_term)
        signal.signal(signal.SIGINT, _on_term)
        try:
            rc = self.run_game()
        except (Exception, KeyboardInterrupt) as e:
            s["error"] = f"{type(e).__name__}: {e}"
            log(f"error: {s['error']}")
            self.ev("error", error=s["error"])
            rc = 3 if isinstance(e, KeyboardInterrupt) else 2
        finally:
            try:
                self.release_held()
            except Exception:
                pass
            self.finish()
        return rc

    def run_game(self):
        a = self.a
        s = self.summary
        # display
        self.display = a.display or rm.free_display()
        if not a.display:
            self.start("xvfb", ["Xvfb", self.display, "-screen", "0", f"{a.screen}x16", "-nolisten", "tcp"])
            time.sleep(1.0)
            self.ev("xvfb_start", display=self.display)
        wm = a.wm
        if wm == "auto":
            wm = next((c for c in ("openbox", "xfwm4") if rm.which(c)), "none")
        if wm != "none" and rm.which(wm):
            self.start("wm", [wm], env=dict(os.environ, DISPLAY=self.display), logname="wm.log")
            time.sleep(0.7)
        s["display"] = self.display
        s["wm"] = wm

        # game dir
        gdir = os.path.join(self.work, "game")
        rm.prepare_game_dir(a.game_dir, gdir)
        udir = os.path.join(self.work, "user")
        if a.engine != "wine":
            os.makedirs(udir, exist_ok=True)
        if a.no_music:
            ini = rm.ci_find(gdir, "ra2md.ini")
            if ini and not os.path.islink(ini):
                txt = Path(ini).read_bytes()
                txt = re.sub(rb"(?im)^(\s*ScoreVolume\s*=)[^\r\n]*", rb"\g<1>0.000000", txt)
                txt = re.sub(rb"(?im)^(\s*InGameMusic\s*=)[^\r\n]*", rb"\g<1>no", txt)
                Path(ini).write_bytes(txt)
                if a.engine != "wine":
                    Path(udir, os.path.basename(ini)).write_bytes(txt)
        self.game_dir = gdir
        self.out_dirs = [gdir] if a.engine == "wine" else [udir, gdir]
        spawn = Path(a.ini).read_bytes().decode("latin-1")
        spawn, applied = self.apply_overrides(spawn)
        s["set"] = applied
        targets = [gdir] if a.engine == "wine" else [gdir, udir]
        for d in targets:
            rm.write_side_file(d, "spawn.ini", spawn.encode("latin-1"))
            dst = Path(d, "mp.dat")
            if dst.is_symlink() or dst.exists():
                dst.unlink()
            shutil.copyfile(a.map, dst)
        import hashlib
        s["map_sha256"] = hashlib.sha256(Path(a.map).read_bytes()).hexdigest()
        Path(self.work, "spawn.used.ini").write_bytes(spawn.encode("latin-1"))
        spawner = rm.ci_find(gdir, "spawner.xdp")
        if not spawner and os.path.isfile(a.spawner):
            shutil.copyfile(a.spawner, os.path.join(gdir, "spawner.xdp"))

        env = dict(os.environ, DISPLAY=self.display)
        prefix = os.path.join(self.work, "prefix")
        if a.engine == "wine":
            cmd = [self.wine, "gamemd-spawn.exe", "-SPAWN"]
            if a.wine_prefix_template and os.path.isdir(a.wine_prefix_template):
                shutil.copytree(a.wine_prefix_template, prefix, symlinks=True)
            env["WINEPREFIX"] = prefix
            env["WINEDEBUG"] = a.winedebug
            self.prefix = prefix
        else:
            cmd = [os.path.abspath(a.runner), "--baked-dir", os.path.abspath(a.baked_dir), "--sdl2",
                   "--game-dir", gdir, "--user-dir", udir, "--cmdline", "gamemd-spawn.exe -SPAWN"]
            if a.window_size:
                cmd += ["--window-size", a.window_size]
            env["RA2_USER_DIR"] = udir
            # The Linux SDL2 frontend presents with PRESENTVSYNC on the game thread, which caps
            # AOT at about half the game's frame rate under Xvfb. Tests run without vsync unless
            # --vsync is given or SDL_RENDER_VSYNC is already set; --env still overrides.
            if not a.vsync:
                env.setdefault("SDL_RENDER_VSYNC", "0")
            env["SDL_AUDIODRIVER"] = "dummy" if not a.record else env.get("SDL_AUDIODRIVER", "dummy")
            import hashlib
            s["runner_sha256"] = hashlib.sha256(Path(a.runner).read_bytes()).hexdigest()
        for kv in a.env:
            k, v = kv.split("=", 1)
            env[k] = v
        self.audio_start(env)
        if a.cpu:
            cmd = ["taskset", "-c", a.cpu] + cmd
        s["command"] = " ".join(cmd)
        s["env"] = {k: env[k] for k in ("DISPLAY", "WINEPREFIX", "SDL_AUDIODRIVER", "SDL_DISKAUDIOFILE",
                                        "PULSE_SINK", "RA2_USER_DIR", "RA2_LOG", "SDL_RENDER_VSYNC") if k in env}
        self.game = self.start("game", cmd, cwd=gdir, env=env, logname="game.log")
        self.game_start_mono = time.monotonic()
        self.ev("process_start", pid=self.game.pid, engine=a.engine, cmd=cmd)
        if a.probe_fire:
            self.fire_stop = threading.Event()
            self.fire_t = threading.Thread(target=self.fire_thread, daemon=True)
            self.fire_t.start()
        Path(self.work, "run_solo.pid").write_text(str(os.getpid()))
        self.open_fifo()
        Path(self.work, "control.json").write_text(json.dumps({
            "display": self.display, "fifo": self.fifo, "game_pid": self.game.pid,
            "engine": a.engine, "coords": a.coords}, indent=2))

        sched = schedule(load_actions(a.actions)) if a.actions else []
        s["actions_loaded"] = len(sched)
        idx = 0
        shift = 0.0
        waiting = None
        script_done = None
        duration = a.duration
        next_shot = 0.0
        outcome = None
        stop_live = False
        last_shot_check = 0.0
        while True:
            now = time.monotonic() - self.game_start_mono
            self.monitor()
            for line in self.poll_fifo():
                if self.handle_live(line) == "stop":
                    stop_live = True
            self.probe()
            while idx < len(sched) and sched[idx]["at"] + shift <= now:
                act = sched[idx]
                if act["name"] == "wait_for":
                    if waiting is None:
                        waiting = now
                    args = act["args"]
                    kind = args[0].lower() if args else ""
                    n_args = 2 if kind in ("stats", "end", "nodialog") else 3
                    limit_w = float(args[n_args - 1]) if len(args) >= n_args else 30.0
                    try:
                        met = self.wait_met(args)
                    except (ValueError, IndexError) as e:
                        met = None
                        self.ev("wait_error", spec=act["raw"], error=str(e))
                    if met is False and self.gstate is None and kind not in ("stats", "end") \
                            and now - waiting >= min(limit_w, 20.0 if kind == "frame" else 2.0):
                        met = None  # no probe: fall back to a fixed delay
                    if met is False and now - waiting < limit_w and self.exit_code is None:
                        break
                    spent = now - waiting
                    shift += max(0.0, now - (act["at"] + shift))
                    w = {"spec": act["raw"].strip(), "met": bool(met), "waited": round(spent, 2),
                         "t": round(now, 2)}
                    self.waits.append(w)
                    self.ev("wait_for", **w)
                    log(f"wait_for {w['spec']} -> {'met' if met else 'not met'} after {w['waited']}s")
                    waiting = None
                    idx += 1
                    continue
                self.do_action(act, "script")
                idx += 1
            due = [x for x in self.pending_live if x["live_at"] <= now]
            for x in due:
                self.pending_live.remove(x)
                self.do_action(x, "live")
            # screenshots
            if a.shot_interval > 0 and self.exit_code is None:
                iv = a.shot_interval
                if a.shot_interval_end > 0 and not a.until_exit and duration - now <= a.end_phase:
                    iv = a.shot_interval_end
                if self.stats_seen and a.shot_interval_end > 0:
                    iv = min(iv, a.shot_interval_end)
                if now >= next_shot:
                    self.screenshot("periodic")
                    next_shot = now + iv
            # high-rate burst capture (ring buffer and/or end phase / around stats.dmp)
            if a.burst_fps > 0 and self.exit_code is None:
                want = a.ring_seconds > 0 or self.burst_forced
                limit = a.max_seconds if a.until_exit else duration
                if limit and limit - now <= a.burst_before_end:
                    want = True
                if now >= a.burst_from >= 0:
                    want = True
                if self.stats_seen:
                    want = True
                if want and not self.burst_active:
                    self.burst_active = True
                    self.ev("burst_start", fps=a.burst_fps, ring_seconds=a.ring_seconds)
                if self.stats_seen and a.burst_keep_after_stats:
                    self.burst_keep_all = True
                if want and now >= self.next_burst:
                    self.screenshot("burst", burst=True)
                    self.next_burst = max(self.next_burst + 1.0 / a.burst_fps, now)
                    self.prune_ring()
            # end conditions
            if stop_live:
                outcome = "stopped_by_live_command"
                break
            if self.exit_code is not None:
                if self.exit_mono and time.monotonic() - self.exit_mono >= 0.5:
                    outcome = "exited"
                    break
            if a.until_exit:
                if a.max_seconds and now >= a.max_seconds:
                    outcome = "max_seconds"
                    break
            elif now >= duration:
                if a.until_stats and self.stats_seen and now < duration + a.settle_grace:
                    pass
                else:
                    outcome = "duration"
                    break
            if a.stop_after_actions >= 0 and sched and idx >= len(sched):
                if script_done is None:
                    script_done = now
                elif now - script_done >= a.stop_after_actions:
                    outcome = "actions_done"
                    break
            if self.stats_seen and a.stop_after_stats >= 0 and \
                    time.monotonic() - self.stats_mono >= a.stop_after_stats:
                outcome = "stats_then_grace"
                break
            time.sleep(0.02 if self.burst_active else 0.1)
        s["outcome"] = outcome
        s["actions_done"] = idx
        self.monitor()
        if self.exit_code is None:
            self.screenshot("final")
        return 0

    def descendants(self, root):
        pids = {}
        for e in os.listdir("/proc"):
            if e.isdigit():
                try:
                    st = Path(f"/proc/{e}/stat").read_text()
                    pids[int(e)] = int(st.rsplit(")", 1)[1].split()[1])
                except Exception:
                    pass
        out, changed = {root}, True
        while changed:
            changed = False
            for p, pp in pids.items():
                if pp in out and p not in out:
                    out.add(p)
                    changed = True
        return out

    def finish(self):
        a = self.a
        s = self.summary
        if self.game:
            self.monitor()
            s["game_exit_code_before_cleanup"] = self.game.poll()
            s["stats_seen"] = self.stats_seen
        if self.xcap is not None:
            xvfb_dead = any(name == "xvfb" and p.poll() is not None for name, p, _ in self.procs)
            if xvfb_dead:
                self.xcap.d = None
            else:
                self.xcap.close()
            self.xcap = None
        # stop only processes we started
        for name, p, lf in reversed(self.procs):
            if name == "parec":
                continue
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        deadline = time.time() + 8
        for name, p, lf in reversed(self.procs):
            if name == "parec":
                continue
            while p.poll() is None and time.time() < deadline:
                time.sleep(0.2)
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        if self.game and self.exit_code is None and self.game.poll() is not None:
            self.exit_code = self.game.poll()
            self.ev("process_exit", exit_code=self.exit_code, killed_by_runner=True)
        if getattr(self, "fire_t", None):
            self.fire_stop.set()
            self.fire_t.join(5)
        if self.xcap is not None:
            self.xcap.close()
            self.xcap = None
        if self.mem is not None:
            self.mem.close()
            self.mem = None
        if a.engine == "wine" and getattr(self, "wine", None) and getattr(self, "prefix", None) \
                and os.path.isdir(self.prefix):
            ws = os.path.join(os.path.dirname(self.wine), "wineserver")
            if os.path.isfile(ws):
                subprocess.run([ws, "-k"], env=dict(os.environ, WINEPREFIX=self.prefix),
                               capture_output=True, timeout=20)
                subprocess.run([ws, "-w"], env=dict(os.environ, WINEPREFIX=self.prefix),
                               capture_output=True, timeout=20)
        time.sleep(0.5)
        self.audio_finish()
        # leftovers: descendants of our game still alive?
        left = []
        if self.game:
            for pid in self.descendants(self.game.pid):
                if pid != self.game.pid and os.path.exists(f"/proc/{pid}"):
                    left.append(pid)
        for name, p, lf in self.procs:
            if p.poll() is None:
                left.append(p.pid)
            try:
                lf.close()
            except Exception:
                pass
        s["leftover_pids"] = sorted(set(left))
        self.collect()
        if self.fifo_fd is not None:
            os.close(self.fifo_fd)
        s["screenshots"] = self.shots
        s["waits"] = self.waits
        s["skipped_actions"] = self.skipped
        if a.probe:
            s["probe"] = {"attached": self.gstate is not None, "changes": self.probe_log,
                          "dialogs_seen": sorted({d["name"] for c in self.probe_log for d in c["dialogs"]})}
            if a.probe_fire:
                s["probe"]["fire"] = self.shots_seen
                s["probe"]["fire_log"] = self.fire_log[:2000]
        s["burst"] = {"fps": a.burst_fps, "ring_seconds": a.ring_seconds, "kept": len(self.burst),
                      "pruned": self.burst_pruned, "dir": "burst"}
        s["last_nonblack_frame"] = self.last_nonblack
        s["ok"] = not s.get("error") and not s["problems"]
        self.write_summary()
        if self.timeline:
            self.timeline.close()

    def collect(self):
        s = self.summary
        if not self.work or not getattr(self, "out_dirs", None):
            return
        art = os.path.join(self.work, "artifacts")
        os.makedirs(art, exist_ok=True)
        stats = None
        reports = []
        for d in self.out_dirs:
            if not os.path.isdir(d):
                continue
            p = rm.ci_find(d, "stats.dmp")
            if p and stats is None and not os.path.islink(p):
                raw = Path(p).read_bytes()
                stats = rm.parse_stats(raw) if raw else {"size": 0}
                shutil.copy2(p, os.path.join(art, "stats.dmp"))
            for r in rm.list_reports(d):
                src = os.path.join(d, r)
                if not os.path.islink(src):
                    shutil.copy2(src, os.path.join(art, r))
                    reports.append(r)
        s["stats"] = stats or {"size": 0}
        s["reports"] = sorted(set(reports))
        tl = os.path.join(self.work, "timeline.jsonl")
        s["game_exit_code"] = self.exit_code
        if self.game_start_mono and self.timeline and not self.timeline.closed:
            if self.last_nonblack:
                self.ev("last_nonblack_frame", **self.last_nonblack)
            marks = {}
            for e in [json.loads(l) for l in open(tl, encoding="utf-8") if l.strip()]:
                if e["event"] in ("stats_dmp", "window_gone", "process_exit", "last_nonblack_frame"):
                    marks.setdefault(e["event"], e["mono"])
            s["end_timing_mono"] = marks
            if "stats_dmp" in marks:
                s["end_timing_rel_stats"] = {k: round(v - marks["stats_dmp"], 3) for k, v in marks.items()}
        if self.game_start_mono:
            end = self.exit_mono or time.monotonic()
            s["game_runtime_sec"] = round(end - self.game_start_mono, 2)
        if self.stats_seen:
            s["stats_at_sec"] = round(self.stats_mono - self.game_start_mono, 2)
        s["audio"] = self.audio
        if os.path.isfile(tl):
            evs = [json.loads(l) for l in open(tl, encoding="utf-8") if l.strip()]
            s["timeline_counts"] = {}
            for e in evs:
                s["timeline_counts"][e["event"]] = s["timeline_counts"].get(e["event"], 0) + 1
            s["failed_actions"] = [e for e in evs if e["event"] == "action" and not e.get("ok")]

    def write_summary(self):
        if not self.work:
            return
        p = os.path.join(self.work, "summary.json")
        Path(p).write_text(json.dumps(self.summary, indent=2, ensure_ascii=False) + "\n")
        brief = {k: self.summary.get(k) for k in ("ok", "outcome", "work_dir", "game_exit_code", "stats",
                                                  "audio", "leftover_pids", "error", "problems")}
        print(json.dumps(brief, indent=2, ensure_ascii=False))


def cmd_send(argv):
    ap = argparse.ArgumentParser(prog="run_solo.py send")
    ap.add_argument("--work-dir", required=True)
    ap.add_argument("action", nargs="+", help="action line, e.g. click 400 300 (quote if it contains ';')")
    a = ap.parse_args(argv)
    fifo = os.path.join(a.work_dir, "actions.fifo")
    if not os.path.exists(fifo):
        print(f"no FIFO at {fifo}; is run_solo.py running with this --work-dir?", file=sys.stderr)
        return 2
    text = " ".join(a.action)
    lines = [x.strip() for x in re.split(r"\s*;\s*|\n", text) if x.strip()]
    fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
    try:
        os.write(fd, "".join(l + "\n" for l in lines).encode("utf-8"))
    finally:
        os.close(fd)
    print(f"sent {len(lines)} action(s) to {fifo}")
    return 0


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "send":
        return cmd_send(sys.argv[2:])
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--engine", choices=("wine", "aot-x86_64"), default="wine")
    ap.add_argument("--ini", default=str(DEFAULT_INI))
    ap.add_argument("--map", default=DEFAULT_MAP)
    ap.add_argument("--spawner", default="/workspace/HTRA2Game/spawner.xdp")
    ap.add_argument("--set", action="append", default=[], metavar="KEY=VAL",
                    help="override spawn.ini (Section.Key=VAL to pick a section); repeatable")
    ap.add_argument("--duration", type=float, default=90.0, help="seconds to run after game start")
    ap.add_argument("--until-exit", action="store_true", help="run until the game exits")
    ap.add_argument("--max-seconds", type=float, default=1800.0, help="cap for --until-exit (0 = none)")
    ap.add_argument("--until-stats", action="store_true", help="after --duration keep waiting if stats.dmp exists")
    ap.add_argument("--settle-grace", type=float, default=30.0)
    ap.add_argument("--stop-after-stats", type=float, default=-1,
                    help="stop N seconds after stats.dmp appears (-1 = disabled)")
    ap.add_argument("--work-dir", default="")
    ap.add_argument("--reuse-work-dir", action="store_true")
    ap.add_argument("--display", default="", help="use an existing X display instead of starting Xvfb")
    ap.add_argument("--screen", default="1024x768")
    ap.add_argument("--wm", choices=("auto", "openbox", "xfwm4", "none"), default="auto")
    ap.add_argument("--cpu", default="", help="taskset CPU list, e.g. 3 or 2-3")
    ap.add_argument("--runner", default=DEFAULT_RUNNER)
    ap.add_argument("--window-size", default="", help="AOT --window-size WxH (default runner choice)")
    ap.add_argument("--baked-dir", default=os.environ.get("RA2_BAKED_DIR", "/workspace/ra2-build/baked"))
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", "/workspace/HTRA2Game"))
    ap.add_argument("--wine", default=os.environ.get("RA2_WINE", ""))
    ap.add_argument("--winedebug", default="-all")
    ap.add_argument("--wine-prefix-template", default=os.environ.get("RA2_WINE_PREFIX_TEMPLATE",
                                                                      "/workspace/ra2-dl/prefix-test2"))
    ap.add_argument("--vsync", action="store_true",
                    help="aot: keep the SDL2 frontend's vsync (default sets SDL_RENDER_VSYNC=0)")
    ap.add_argument("--env", action="append", default=[], metavar="K=V", help="extra env for the game")
    ap.add_argument("--actions", default="", help="action script (text or JSON)")
    ap.add_argument("--stop-after-actions", type=float, default=-1,
                    help="stop N seconds after the last scripted action (-1 = disabled)")
    ap.add_argument("--layout", default="", help='JSON {"points": {"name": [x, y]}} for @name clicks')
    ap.add_argument("--probe", action="store_true",
                    help="sample guest frame, menu state and dialog stack read-only from /proc/<pid>/mem")
    ap.add_argument("--coords", choices=("game", "screen"), default="game",
                    help="default coordinate system for action coordinates")
    ap.add_argument("--shot-interval", type=float, default=10.0, help="periodic screenshot interval (0 = off)")
    ap.add_argument("--shot-interval-end", type=float, default=2.0,
                    help="denser interval in the end phase / after stats.dmp (0 = off)")
    ap.add_argument("--end-phase", type=float, default=15.0, help="seconds before --duration using the dense interval")
    ap.add_argument("--burst-fps", type=float, default=8.0,
                    help="high-rate capture for settlement timing, ~5-10 (0 = off)")
    ap.add_argument("--ring-seconds", type=float, default=0.0,
                    help="always capture at --burst-fps but keep only the last N seconds (ring buffer); 0 = off")
    ap.add_argument("--burst-before-end", type=float, default=20.0,
                    help="start burst capture this many seconds before --duration")
    ap.add_argument("--burst-from", type=float, default=-1.0,
                    help="start burst capture at this many seconds after game start (-1 = off)")
    ap.add_argument("--burst-keep-after-stats", action="store_true", default=True,
                    help="once stats.dmp appears keep every burst frame (default)")
    ap.add_argument("--black-threshold", type=float, default=8.0,
                    help="a frame is black when its brightest luminance is <= this (0-255)")
    ap.add_argument("--record", action="store_true", help="record audio output to audio.wav")
    ap.add_argument("--audio", choices=("auto", "pulse", "disk"), default="auto",
                    help="auto = PulseAudio private null sink for both engines, SDL disk driver fallback for AOT")
    ap.add_argument("--probe-fire", action="store_true",
                    help="with --probe, count projectiles fired by vehicles")
    ap.add_argument("--no-music", action="store_true",
                    help="turn off music in the private RA2MD.INI so sound effects are easier to hear")
    a = ap.parse_args()
    if a.probe_fire:
        a.probe = True
    return Solo(a).run()


if __name__ == "__main__":
    sys.exit(main())
