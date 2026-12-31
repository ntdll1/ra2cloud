#!/usr/bin/env python3
"""GameSpeed and AI difficulty calibration for 1P skirmish, built on run_solo.py.

  calib.py gen                          write the spawn.ini scenarios only
  calib.py speed [--engine wine|aot-x86_64 --runner PATH] [--speeds 0,1,2,3,4]
  calib.py diff  [--engine ...] [--play-frames 0]
  calib.py all   [...]

Reads guest memory read-only through /proc/<pid>/mem, so no menu clicks or
stats.dmp are needed. Expected: GameSpeed N waits N*16 ms per frame
(62.5/N fps); HouseHandicaps 0 = hardest, 2 = easiest.
"""
import argparse, json, os, shutil, signal, struct, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
FRAME, ACTIVE, SPEED = 0xA8ED84, 0xA8E9A0, 0xA8EB60
HOUSES, NHOUSES, PLAYER, RULES = 0xA8022C, 0xA80238, 0xA83D4C, 0x8871E0
SIG_VA, SIG = 0x8332E8, b"GameSpeed\0"
DIFFS = {"easy": 2, "normal": 1, "hard": 0}
# HouseClass bias offsets and RulesClass difficulty table (0x1538, stride 0x50).
BIAS = {"armor": (0x1A0, 0x18), "rof": (0x1A8, 0x20), "buildtime": (0x1B8, 0x30)}


def set_key(text, section, key, val):
    out, cur, hit = [], "", False
    for line in text.replace("\r\n", "\n").split("\n"):
        s = line.strip()
        if s.startswith("["):
            cur = s.strip("[]").lower()
        elif cur == section.lower() and s.split("=")[0].strip().lower() == key.lower():
            line, hit = f"{key}={val}", True
        out.append(line)
    if not hit:
        raise SystemExit(f"[{section}] {key} missing in fixture")
    return "\r\n".join(out)


def scenarios(repo, speeds):
    fx = Path(repo, "aot/fixtures/skirmish")
    base = (fx / "spawn_1p_skirmish_normal.ini").read_bytes().decode("latin-1")
    d = HERE / "scenarios"; d.mkdir(exist_ok=True)
    def fixed(t):  # same spawns and no crates in every run
        t = set_key(t, "Settings", "Crates", "False")
        return set_key(set_key(t, "SpawnLocations", "Multi1", 0), "SpawnLocations", "Multi2", 4)
    sp, df = [], []
    for n in speeds:
        p = d / f"speed_{n}.ini"; p.write_bytes(fixed(set_key(base, "Settings", "GameSpeed", n)).encode("latin-1"))
        sp.append((n, p))
    for name, v in DIFFS.items():
        t = (fx / f"spawn_1p_skirmish_{name}.ini").read_bytes().decode("latin-1")
        t = set_key(fixed(t), "Settings", "GameSpeed", 0)
        p = d / f"diff_{name}_{v}.ini"; p.write_bytes(t.encode("latin-1"))
        df.append((name, v, p))
    (d / "spawn_1p_skirmish_fast.ini").write_bytes(set_key(base, "Settings", "GameSpeed", 0).encode("latin-1"))
    return sp, df


class Mem:
    def __init__(self, pid, aot):
        self.fd = os.open(f"/proc/{pid}/mem", os.O_RDONLY)
        self.base = None
        cands = [0]
        if aot:  # the runtime reserves one 4 GiB anonymous arena
            cands = []
            for line in open(f"/proc/{pid}/maps"):
                a, b = (int(x, 16) for x in line.split()[0].split("-"))
                if b - a >= 1 << 32:  # may have merged with a neighbour mapping
                    cands += [a, b - (1 << 32)] + [a + o for o in range(4096, min(b - a - (1 << 32), 1 << 26) + 1, 4096)]
        for c in cands:
            self.base = c
            try:
                if self.read(SIG_VA, len(SIG)) == SIG:
                    return
            except OSError:
                pass
        self.close()
        raise OSError("guest memory not found")

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None

    def read(self, va, n):
        b = os.pread(self.fd, n, self.base + va)
        if len(b) != n:
            raise OSError("short read")
        return b
    def u32(self, va): return struct.unpack("<I", self.read(va, 4))[0]
    def i32(self, va): return struct.unpack("<i", self.read(va, 4))[0]
    def f64(self, va): return round(struct.unpack("<d", self.read(va, 8))[0], 4)


def houses(m):
    arr, n, me, rules = m.u32(HOUSES), m.u32(NHOUSES), m.u32(PLAYER), m.u32(RULES)
    out = []
    for i in range(min(n, 2)):  # human first, then the single AI
        h = m.u32(arr + 4 * i)
        r = {"human": h == me, "difficulty": m.i32(h + 0x184), "credits": m.i32(h + 0x30C)}
        for k, (ho, ro) in BIAS.items():
            r[k] = m.f64(h + ho)
            if 0 <= r["difficulty"] <= 2:
                r["rules_" + k] = m.f64(rules + 0x1538 + 0x50 * r["difficulty"] + ro)
        out.append(r)
    return out


def send(work, line):
    try:
        fd = os.open(f"{work}/actions.fifo", os.O_WRONLY | os.O_NONBLOCK)
        os.write(fd, (line + "\n").encode()); os.close(fd)
    except OSError:
        pass


def run(a, name, ini, body):
    work = os.path.join(a.out, name)
    solo = os.path.join(a.repo, "aot/tools/run_solo.py")
    cmd = [sys.executable, solo, "--engine", a.engine, "--ini", str(ini), "--work-dir", work,
           "--duration", str(a.timeout), "--shot-interval", "0", "--burst-fps", "0",
           "--env", "RA2_AUTO_DISMISS_SCORE=1"]
    for kv in a.env: cmd += ["--env", kv]
    if a.engine != "wine" and a.runner: cmd += ["--runner", a.runner]
    if a.cpu: cmd += ["--cpu", a.cpu]
    if a.map: cmd += ["--map", a.map]
    res = {"scenario": name, "load1": round(os.getloadavg()[0], 1)}
    with open(work + ".log", "w") as lf:
        p = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                             env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        try:
            t0, m = time.monotonic(), None
            while p.poll() is None and time.monotonic() - t0 < a.timeout:
                time.sleep(0.2)
                try:
                    if m is None:
                        pid = json.load(open(f"{work}/control.json"))["game_pid"]
                        m = Mem(pid, a.engine != "wine")
                    if m.read(ACTIVE, 1)[0] and m.u32(FRAME) > 0:
                        break
                except (OSError, ValueError):
                    m = None
            else:
                raise OSError(f"game did not start, see {work}.log")
            res["start_sec"] = round(time.monotonic() - t0, 1)
            res["guest_base"] = f"0x{m.base:x}"
            body(m, res, t0 + a.timeout)
        except OSError as e:
            res["error"] = str(e)
        finally:
            if m is not None:
                m.close()
            send(work, "stop")
            try:
                p.wait(30)
            except subprocess.TimeoutExpired:
                p.send_signal(signal.SIGTERM); p.wait(30)
            if not a.keep:
                for d in ("prefix", "game", "user"):
                    shutil.rmtree(os.path.join(work, d), ignore_errors=True)
    return res


def wait_frame(m, target, deadline):
    while m.u32(FRAME) < target:
        if time.monotonic() > deadline or not m.read(ACTIVE, 1)[0]:
            raise OSError(f"did not reach frame {target}")
        time.sleep(0.05)


def speed_body(a, n):
    def body(m, r, deadline):
        wait_frame(m, 60, deadline)
        r["gamespeed"] = n; r["mem_gamespeed"] = m.u32(SPEED)
        f0, t0 = m.u32(FRAME), time.monotonic()
        time.sleep(a.seconds)
        f1, t1 = m.u32(FRAME), time.monotonic()
        r["fps"] = round((f1 - f0) / (t1 - t0), 2)
        r["expected_fps"] = round(62.5 / n, 2) if n else None
    return body


def diff_body(a, name, v):
    def body(m, r, deadline):
        wait_frame(m, 30, deadline)
        hs = houses(m)
        ai = next(h for h in hs if not h["human"])
        r.update(label=name, handicap=v, ai=ai, human=next(h for h in hs if h["human"]))
        if a.play_frames:
            try:
                wait_frame(m, a.play_frames, deadline)
                r["reached"] = True
            except OSError:
                r["reached"] = False
            r["end_frame"] = m.u32(FRAME)
            r["ai_credits_end"] = next(h for h in houses(m) if not h["human"])["credits"]
    return body


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=("gen", "speed", "diff", "all"))
    ap.add_argument("--repo", default=str(HERE.parents[2]))
    ap.add_argument("--engine", choices=("wine", "aot-x86_64"), default="wine")
    ap.add_argument("--runner", default=os.environ.get("RA2_RUNNER_X86_64", "/workspace/ra2-build/bin/x86_64/ra2_aot_runner"))
    ap.add_argument("--speeds", default="0,1,2,3,4")
    ap.add_argument("--seconds", type=float, default=20, help="measurement window per speed")
    ap.add_argument("--play-frames", type=int, default=0, help="also let each difficulty run this many frames")
    ap.add_argument("--timeout", type=float, default=300)
    ap.add_argument("--cpu", default=""); ap.add_argument("--map", default="")
    ap.add_argument("--out", default="", help="default /workspace/ra2-build/logs/calib-<engine>-<time>")
    ap.add_argument("--env", action="append", default=[], metavar="K=V",
                    help="extra env for the game (AOT runs already get SDL_RENDER_VSYNC=0 from run_solo.py)")
    ap.add_argument("--repeat", type=int, default=1, help="runs per speed or difficulty")
    ap.add_argument("--keep", action="store_true", help="keep prefix and game dirs")
    a = ap.parse_args()
    sp, df = scenarios(a.repo, [int(x) for x in a.speeds.split(",")])
    if a.mode == "gen":
        print(HERE / "scenarios"); return 0
    if a.engine != "wine" and not os.access(a.runner, os.X_OK):
        ap.error("--runner PATH is required for AOT")
    a.out = os.path.abspath(a.out or Path("/workspace/ra2-build/logs") / f"calib-{a.engine}-{time.strftime('%m%d-%H%M%S')}")
    os.makedirs(a.out, exist_ok=True)
    results = []
    def rec(r):
        results.append(r); print(json.dumps(r), flush=True)
        Path(a.out, "results.json").write_text(json.dumps(results, indent=1))
    if a.mode in ("speed", "all"):
        for n, p in sp:
            for i in range(a.repeat):
                rec(run(a, f"speed_{n}" + (f"_r{i + 1}" if a.repeat > 1 else ""), p, speed_body(a, n)))
        for n, _ in sp:
            fps = sorted(r["fps"] for r in results if r.get("gamespeed") == n and "fps" in r)
            if fps:
                print(f"GameSpeed {n}: median fps {fps[len(fps) // 2]} over {len(fps)} run(s)"
                      + (f", expected {round(62.5 / n, 2)}" if n else ""), flush=True)
    if a.mode in ("diff", "all"):
        for name, v, p in df:
            for i in range(a.repeat):
                rec(run(a, f"diff_{name}_{v}" + (f"_r{i + 1}" if a.repeat > 1 else ""), p, diff_body(a, name, v)))
        ok = {r["handicap"]: r["ai"] for r in results if "ai" in r}
        if len(ok) == 3:
            good = ok[0]["armor"] >= ok[1]["armor"] >= ok[2]["armor"] and ok[0]["rof"] <= ok[1]["rof"] <= ok[2]["rof"] \
                and ok[0] != ok[2]
            print("difficulty order 0=hardest .. 2=easiest:", "CONFIRMED" if good else "NOT CONFIRMED")
    print("results:", os.path.join(a.out, "results.json"))
    return 1 if any("error" in r for r in results) else 0

if __name__ == "__main__":
    sys.exit(main())
