#!/usr/bin/env python3
"""Single-player (1P vs AI skirmish) RA2 test runner for Wine and the x86_64 AOT runner.

Starts an isolated Xvfb (1024x768), prepares a private game directory with
run_match.prepare_game_dir (the shared /workspace/HTRA2Game is only read through
symlinks), launches one side, plays a timed action script with xdotool XTEST,
takes periodic screenshots, optionally records the audio output to WAV, and
writes timeline.jsonl + summary.json.

Examples:
  python3 ra2-ipad/tools/run_solo.py --engine wine --duration 90 --set GameSpeed=1 \
      --actions acts.txt --work-dir /workspace/ra2-build/logs/solo/wine1
  python3 ra2-ipad/tools/run_solo.py --engine aot-x86_64 --duration 90 --record
  python3 ra2-ipad/tools/run_solo.py send --work-dir /workspace/ra2-build/logs/solo/wine1 click 400 300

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
import time
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE))
import run_match as rm  # noqa: E402  (reuse helpers; run_match is not modified)

DEFAULT_INI = REPO / "ra2-ipad" / "fixtures" / "skirmish" / "spawn_1p_skirmish_normal.ini"
DEFAULT_MAP = "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
DEFAULT_RUNNER = "/workspace/ra2-build/bin-cpuspeed/x86_64/ra2_aot_runner"
OLD_BIN = "/workspace/ra2-build/bin"
GAME_W, GAME_H = 1024, 768
AUDIO_RATE, AUDIO_CH = 48000, 2

ACTIONS = {"click", "rclick", "mclick", "move", "drag", "mousedown", "mouseup", "key", "keydown",
           "keyup", "type", "screenshot", "shot", "sleep", "wait", "mark"}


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
            rp = os.path.realpath(a.runner)
            if rp == OLD_BIN or rp.startswith(OLD_BIN + "/"):
                probs.append(f"refusing old pre-fix runner under {OLD_BIN}: {a.runner}")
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
            self.summary["notes"].append("ImageMagick import not found: no screenshots")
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
        name, args = act["name"], act["args"]
        info = {"action": name, "args": args, "source": source, "spec": act.get("raw", "").strip()}
        try:
            if name in ("click", "rclick", "mclick"):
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
        if not rm.which("import"):
            return None
        self.shot_n += 1
        now = time.monotonic()
        t = now - self.game_start_mono if self.game_start_mono else 0.0
        safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", label)[:40]
        prefix = "burst" if burst else "shot"
        fn = f"{prefix}_{self.shot_n:04d}_t{t:08.3f}" + (f"_{safe}" if safe else "") + ".png"
        path = os.path.join(self.burst_dir if burst else self.shots_dir, fn)
        env = dict(os.environ, DISPLAY=self.display)
        try:
            r = subprocess.run(["import", "-window", "root", path], env=env, capture_output=True, timeout=20)
            ok = r.returncode == 0 and os.path.isfile(path)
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
            wm = "openbox" if rm.which("openbox") else "none"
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
                                        "PULSE_SINK", "RA2_USER_DIR", "RA2_LOG") if k in env}
        self.game = self.start("game", cmd, cwd=gdir, env=env, logname="game.log")
        self.game_start_mono = time.monotonic()
        self.ev("process_start", pid=self.game.pid, engine=a.engine, cmd=cmd)
        Path(self.work, "run_solo.pid").write_text(str(os.getpid()))
        self.open_fifo()
        Path(self.work, "control.json").write_text(json.dumps({
            "display": self.display, "fifo": self.fifo, "game_pid": self.game.pid,
            "engine": a.engine, "coords": a.coords}, indent=2))

        sched = schedule(load_actions(a.actions)) if a.actions else []
        s["actions_loaded"] = len(sched)
        idx = 0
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
            while idx < len(sched) and sched[idx]["at"] <= now:
                self.do_action(sched[idx], "script")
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
                want = a.ring_seconds > 0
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
            if self.stats_seen and a.stop_after_stats >= 0 and \
                    time.monotonic() - self.stats_mono >= a.stop_after_stats:
                outcome = "stats_then_grace"
                break
            time.sleep(0.02 if self.burst_active else 0.1)
        s["outcome"] = outcome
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
    ap.add_argument("--wm", choices=("auto", "openbox", "none"), default="auto")
    ap.add_argument("--cpu", default="", help="taskset CPU list, e.g. 3 or 2-3")
    ap.add_argument("--runner", default=DEFAULT_RUNNER)
    ap.add_argument("--window-size", default="", help="AOT --window-size WxH (default runner choice)")
    ap.add_argument("--baked-dir", default=os.environ.get("RA2_BAKED_DIR", "/workspace/ra2-build/baked"))
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", "/workspace/HTRA2Game"))
    ap.add_argument("--wine", default=os.environ.get("RA2_WINE", ""))
    ap.add_argument("--winedebug", default="-all")
    ap.add_argument("--wine-prefix-template", default=os.environ.get("RA2_WINE_PREFIX_TEMPLATE",
                                                                      "/workspace/ra2-dl/prefix-test2"))
    ap.add_argument("--env", action="append", default=[], metavar="K=V", help="extra env for the game")
    ap.add_argument("--actions", default="", help="action script (text or JSON)")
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
    a = ap.parse_args()
    return Solo(a).run()


if __name__ == "__main__":
    sys.exit(main())
