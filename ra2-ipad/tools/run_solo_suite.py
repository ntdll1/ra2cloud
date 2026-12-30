#!/usr/bin/env python3
"""Run the 1P skirmish scenarios in ra2-ipad/fixtures/solo/scenarios.json with run_solo.py.

  run_solo_suite.py list
  run_solo_suite.py run [--engine wine|aot-x86_64] [--runner PATH] [SCENARIO ...]
  run_solo_suite.py analyze WORK_DIR [SCENARIO]

Scenarios run one after another. Output goes to --out (default
/workspace/ra2-build/logs/solo-suite/<engine>-<time>), never into the repo.
The suite refuses to start, and stops the current scenario, while a lift is running.
"""
import argparse
import array
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
FIX = REPO / "ra2-ipad" / "fixtures" / "solo"
SOLO = HERE / "run_solo.py"
LIFT_RE = re.compile(r"(discover_cfg|lift_c|lift_imm|lift_missing)\.py")
MENU_ALIASES = {"ingame_menu": ("ingame_menu", "ingame_menu_mp", "ingame_menu_ff")}


def load_manifest():
    return json.loads((FIX / "scenarios.json").read_text(encoding="utf-8"))


def load_points():
    return json.loads((FIX / "layout.json").read_text(encoding="utf-8"))["points"]


def lift_running():
    for e in os.listdir("/proc"):
        if not e.isdigit() or int(e) == os.getpid():
            continue
        try:
            argv = Path(f"/proc/{e}/cmdline").read_bytes().split(b"\0")
        except OSError:
            continue
        for arg in argv[1:4]:
            name = os.path.basename(arg.decode("utf-8", "replace"))
            if LIFT_RE.fullmatch(name):
                return name
    return None


def mem_available_mb():
    for line in open("/proc/meminfo"):
        if line.startswith("MemAvailable:"):
            return int(line.split()[1]) // 1024
    return 1 << 30


def build_cmd(a, name, man, work):
    sc = man["scenarios"][name]
    cmd = [sys.executable, str(SOLO), "--engine", a.engine, "--work-dir", str(work),
           "--actions", str(FIX / sc["actions"]), "--layout", str(FIX / "layout.json"), "--probe",
           "--until-exit", "--max-seconds", str(sc.get("max_seconds", 600)),
           "--stop-after-actions", "2", "--shot-interval", "30", "--shot-interval-end", "0",
           "--burst-before-end", "0", "--burst-fps", str(sc.get("burst_fps", 0))]
    if sc.get("ring_seconds"):
        cmd += ["--ring-seconds", str(sc["ring_seconds"])]
    for kv in man.get("common_set", []) + sc.get("set", []) + a.set:
        cmd += ["--set", kv]
    if sc.get("record"):
        cmd.append("--record")
    if sc.get("probe_fire"):
        cmd.append("--probe-fire")
    if sc.get("no_music"):
        cmd.append("--no-music")
    if a.engine != "wine":
        cmd += ["--runner", a.runner, "--window-size", "1024x768", "--env", "RA2_LOG=input,diag"]
    for flag, val in (("--cpu", a.cpu), ("--map", a.map), ("--ini", a.ini)):
        if val:
            cmd += [flag, val]
    return cmd


# ---------------------------------------------------------------- analysis
def shots_by_label(summary, work):
    out = {}
    for s in summary.get("screenshots", []):
        if s.get("file") and s.get("label"):
            out[s["label"]] = Path(work, s["file"])
    return out


def image_diff(p1, p2):
    """Mean absolute luminance difference (0-255) over the battlefield, sidebar excluded."""
    from PIL import Image, ImageChops, ImageStat
    ims = []
    for p in (p1, p2):
        im = Image.open(p).convert("L").resize((1024, 768))
        ims.append(im.crop((0, 0, 856, 736)).resize((214, 184)))
    return round(ImageStat.Stat(ImageChops.difference(*ims)).mean[0], 2)


def audio_window(work, summary, t_from, t_to, clip=None):
    """Loudness and a 1 s repeat score for [t_from, t_to] seconds after game start."""
    au = summary.get("audio") or {}
    if not au.get("ok") or "start_rel_game" not in au:
        return {"error": "no aligned audio recording"}
    with wave.open(str(Path(work, au["wav"])), "rb") as w:
        rate, ch, n = w.getframerate(), w.getnchannels(), w.getnframes()
        i0 = max(0, int((t_from - au["start_rel_game"]) * rate))
        i1 = min(n, int((t_to - au["start_rel_game"]) * rate))
        if i1 <= i0:
            return {"error": "window outside recording"}
        w.setpos(i0)
        raw = w.readframes(i1 - i0)
    if clip:
        with wave.open(str(Path(work, clip)), "wb") as o:
            o.setnchannels(ch)
            o.setsampwidth(2)
            o.setframerate(rate)
            o.writeframes(raw)
    s = array.array("h")
    s.frombytes(raw)
    mono = s[::ch]
    step = rate // 4
    rms = []
    for i in range(0, len(mono) - step + 1, step):
        blk = mono[i:i + step:4]
        rms.append(round((sum(v * v for v in blk) / len(blk)) ** 0.5))
    return {"from": round(t_from, 2), "to": round(t_to, 2), "rms_250ms": rms,
            "repeat_1s": repeat_score(mono, rate)}


def repeat_score(mono, rate):
    """Share of loud 0.25 s blocks that nearly repeat the block about 1 s earlier (heuristic)."""
    try:
        import numpy as np
    except ImportError:
        return {"error": "numpy not installed"}
    x = np.frombuffer(mono.tobytes(), dtype=np.int16).astype(np.float32)[::4]
    r = rate // 4
    blk = r // 4
    lo, hi = int(r * 0.9), int(r * 1.1)
    loud = rep = 0
    for i in range(hi, len(x) - blk, blk):
        cur = x[i:i + blk]
        e = float(cur @ cur)
        if e / blk < 200 ** 2:
            continue
        loud += 1
        seg = x[i - hi:i - lo + blk]
        num = np.correlate(seg, cur, mode="valid")
        c2 = np.concatenate(([0.0], np.cumsum(seg.astype(np.float64) ** 2)))
        en = c2[blk:] - c2[:-blk]
        corr = num / np.sqrt(np.maximum(en * e, 1.0))
        if corr.max() > 0.95:
            rep += 1
    return {"loud_blocks": loud, "repeated_blocks": rep, "ratio": round(rep / loud, 3) if loud else 0.0}


def analyze(work, name=None):
    work = Path(work)
    summary = json.loads((work / "summary.json").read_text(encoding="utf-8"))
    name = name or work.name
    man = load_manifest()
    sc = man["scenarios"].get(name, {})
    probe = summary.get("probe") or {}
    seen = probe.get("dialogs_seen", [])
    res = {"scenario": name, "work_dir": str(work), "ok": summary.get("ok"), "outcome": summary.get("outcome"),
           "problems": summary.get("problems", []), "error": summary.get("error"),
           "probe_attached": probe.get("attached"), "dialogs_seen": seen,
           "stats": summary.get("stats"), "reports": summary.get("reports"),
           "failed_actions": len(summary.get("failed_actions", [])),
           "skipped_actions": summary.get("skipped_actions", []),
           "unmet_waits": [w["spec"] for w in summary.get("waits", []) if not w["met"]],
           "checks": {}}
    checks = res["checks"]
    for d in sc.get("expect_dialogs", []):
        checks[f"dialog_{d}"] = any(x in seen for x in MENU_ALIASES.get(d, (d,))) if probe.get("attached") else None

    tl = work / "timeline.jsonl"
    evs = [json.loads(l) for l in tl.read_text(encoding="utf-8").splitlines() if l.strip()] if tl.exists() else []
    guest_at = {e["label"]: e.get("guest") for e in evs if e["event"] == "screenshot" and e.get("label")}
    res["state_at_shots"] = {k: v for k, v in guest_at.items() if v and k not in ("periodic",)}
    shots = shots_by_label(summary, work)
    for label, want in sc.get("expect_state", {}).items():
        g = guest_at.get(label)
        if not g:
            checks[f"at_{label}"] = False if probe.get("attached") else None
        elif want is None:
            checks[f"at_{label}"] = not g["dialogs"]
        else:
            checks[f"at_{label}"] = any(x in g["dialogs"] for x in MENU_ALIASES.get(want, (want,)))

    def diff(a, b):
        if a in shots and b in shots:
            return image_diff(shots[a], shots[b])
        return None

    if name == "h_key":
        base = (guest_at.get("h_initial") or {}).get("camera")
        for sfx in ("", "2"):
            tag = f"h{sfx or '1'}"
            moved = diff("h_initial", "before_h" + sfx)
            back = diff("h_initial", "after_h" + sfx)
            c0 = (guest_at.get("before_h" + sfx) or {}).get("camera")
            c1 = (guest_at.get("after_h" + sfx) or {}).get("camera")
            res[f"{tag}_camera"] = {"base": base, "before": c0, "after": c1, "diff_scrolled": moved, "diff_after": back}
            if base and c0 and c1:
                d0 = abs(c0[0] - base[0]) + abs(c0[1] - base[1])
                d1 = abs(c1[0] - base[0]) + abs(c1[1] - base[1])
                checks[f"{tag}_centered"] = d0 > 200 and d1 < 64
            else:
                checks[f"{tag}_centered"] = (moved > 8 and back < moved / 2) if moved is not None and back is not None else None
    if name == "score_screen":
        checks["exited_after_continue"] = summary.get("outcome") == "exited"
    if name in ("end_audio", "score_screen"):
        mark = next((e["t"] for e in evs if e["event"] == "action" and e.get("mark") == "match_end"), None)
        if mark is not None:
            res["end_audio"] = audio_window(work, summary, max(0.0, mark - 12), mark + 8, "end_audio.wav")
    if name == "grizzly_fire":
        marks = {e["mark"]: e["t"] for e in evs if e["event"] == "action" and e.get("mark")}
        log_ = [f for f in probe.get("fire_log", []) if f["kind"].startswith("MTNK/")]
        t0, t1 = marks.get("fire_phase"), marks.get("ai_phase")
        forced = [f for f in log_ if t0 is not None and t1 is not None and t0 <= f["t"] <= t1 and f["kind"].endswith("/mine")]
        later = [f for f in log_ if t1 is not None and f["t"] > t1]
        res["grizzly_fire"] = {"all": probe.get("fire", {}), "forced": len(forced),
                               "ai_phase_mine": sum(f["kind"].endswith("/mine") for f in later),
                               "ai_phase_other": sum(f["kind"].endswith("/other") for f in later)}
        checks["grizzly_forced_fire"] = bool(forced) if probe.get("attached") else None
    au = summary.get("audio") or {}
    if not au.get("ok") or "start_rel_game" not in au:
        return {"error": "no aligned audio recording"}
    with wave.open(str(Path(work, au["wav"])), "rb") as w:
        rate, ch, n = w.getframerate(), w.getnchannels(), w.getnframes()
        i0 = max(0, int((t_from - au["start_rel_game"]) * rate))
        i1 = min(n, int((t_to - au["start_rel_game"]) * rate))
        if i1 <= i0:
            return {"error": "window outside recording"}
        w.setpos(i0)
        raw = w.readframes(i1 - i0)
    if clip:
        with wave.open(str(Path(work, clip)), "wb") as o:
            o.setnchannels(ch)
            o.setsampwidth(2)
            o.setframerate(rate)
            o.writeframes(raw)
    s = array.array("h")
    s.frombytes(raw)
    mono = s[::ch]
    step = rate // 4
    rms = []
    for i in range(0, len(mono) - step + 1, step):
        blk = mono[i:i + step:4]
        rms.append(round((sum(v * v for v in blk) / len(blk)) ** 0.5))
    return {"from": round(t_from, 2), "to": round(t_to, 2), "rms_250ms": rms,
            "repeat_1s": repeat_score(mono, rate)}


def repeat_score(mono, rate):
    """Share of loud 0.25 s blocks that nearly repeat the block about 1 s earlier (heuristic)."""
    try:
        import numpy as np
    except ImportError:
        return {"error": "numpy not installed"}
    x = np.frombuffer(mono.tobytes(), dtype=np.int16).astype(np.float32)[::4]
    r = rate // 4
    blk = r // 4
    lo, hi = int(r * 0.9), int(r * 1.1)
    loud = rep = 0
    for i in range(hi, len(x) - blk, blk):
        cur = x[i:i + blk]
        e = float(cur @ cur)
        if e / blk < 200 ** 2:
            continue
        loud += 1
        seg = x[i - hi:i - lo + blk]
        num = np.correlate(seg, cur, mode="valid")
        c2 = np.concatenate(([0.0], np.cumsum(seg.astype(np.float64) ** 2)))
        en = c2[blk:] - c2[:-blk]
        corr = num / np.sqrt(np.maximum(en * e, 1.0))
        if corr.max() > 0.95:
            rep += 1
    return {"loud_blocks": loud, "repeated_blocks": rep, "ratio": round(rep / loud, 3) if loud else 0.0}


def analyze(work, name=None):
    work = Path(work)
    summary = json.loads((work / "summary.json").read_text(encoding="utf-8"))
    name = name or work.name
    man = load_manifest()
    sc = man["scenarios"].get(name, {})
    probe = summary.get("probe") or {}
    seen = probe.get("dialogs_seen", [])
    res = {"scenario": name, "work_dir": str(work), "ok": summary.get("ok"), "outcome": summary.get("outcome"),
           "problems": summary.get("problems", []), "error": summary.get("error"),
           "probe_attached": probe.get("attached"), "dialogs_seen": seen,
           "stats": summary.get("stats"), "reports": summary.get("reports"),
           "failed_actions": len(summary.get("failed_actions", [])),
           "skipped_actions": summary.get("skipped_actions", []),
           "unmet_waits": [w["spec"] for w in summary.get("waits", []) if not w["met"]],
           "checks": {}}
    checks = res["checks"]
    for d in sc.get("expect_dialogs", []):
        checks[f"dialog_{d}"] = any(x in seen for x in MENU_ALIASES.get(d, (d,))) if probe.get("attached") else None

    tl = work / "timeline.jsonl"
    evs = [json.loads(l) for l in tl.read_text(encoding="utf-8").splitlines() if l.strip()] if tl.exists() else []
    guest_at = {e["label"]: e.get("guest") for e in evs if e["event"] == "screenshot" and e.get("label")}
    res["state_at_shots"] = {k: v for k, v in guest_at.items() if v and k not in ("periodic",)}
    shots = shots_by_label(summary, work)
    for label, want in sc.get("expect_state", {}).items():
        g = guest_at.get(label)
        if not g:
            checks[f"at_{label}"] = False if probe.get("attached") else None
        elif want is None:
            checks[f"at_{label}"] = not g["dialogs"]
        else:
            checks[f"at_{label}"] = any(x in g["dialogs"] for x in MENU_ALIASES.get(want, (want,)))

    def diff(a, b):
        if a in shots and b in shots:
            return image_diff(shots[a], shots[b])
        return None

    if name == "h_key":
        for sfx in ("", "2"):
            moved = diff("h_initial", "before_h" + sfx)
            back = diff("h_initial", "after_h" + sfx)
            res[f"h{sfx or '1'}_diff"] = {"scrolled": moved, "after": back}
            checks[f"h{sfx or '1'}_centered"] = (moved > 8 and back < moved / 2) if moved is not None and back is not None else None
    if name == "score_screen":
        g = guest_at.get("score_10s")
        checks["score_stays_10s"] = ("score" in g["dialogs"]) if g else (False if probe.get("attached") else None)
    if name in ("end_audio", "score_screen"):
        mark = next((e["t"] for e in evs if e["event"] == "action" and e.get("mark") == "match_end"), None)
        if mark is not None:
            res["end_audio"] = audio_window(work, summary, max(0.0, mark - 12), mark + 8, "end_audio.wav")
    if name == "grizzly_fire":
        res["grizzly_diff"] = {"selected_vs_fire_c": diff("selected", "fire_c"), "fire_a_vs_fire_e": diff("fire_a", "fire_e")}
        t = next((e["t"] for e in evs if e["event"] == "screenshot" and e.get("label") == "selected"), None)
        if t is not None:
            res["fire_audio"] = audio_window(work, summary, t, t + 8)
            res["fire_audio"].pop("repeat_1s", None)
    au = summary.get("audio") or {}
    if au.get("requested"):
        checks["audio_recorded"] = bool(au.get("ok")) and not au.get("silent")
    return res


# ---------------------------------------------------------------- run
def run_one(a, name, man, out):
    work = out / name
    cmd = build_cmd(a, name, man, work)
    logp = out / f"{name}.log"
    print(f"[suite] {name} -> {work}", flush=True)
    stopped_for_lift = None
    with open(logp, "w") as lf:
        p = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                             env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"), start_new_session=True)
        try:
            while p.poll() is None:
                time.sleep(2)
                lf_name = lift_running()
                if mem_available_mb() < a.min_mem_mb:
                    lf_name = lf_name or "low_memory"
                    stopped_for_lift = f"low_memory:{lf_name}"
                    p.send_signal(signal.SIGTERM)
                    p.wait(60)
                    continue
                if lf_name and not a.ignore_lift:
                    stopped_for_lift = lf_name
                    p.send_signal(signal.SIGTERM)
                    p.wait(60)
        except KeyboardInterrupt:
            p.send_signal(signal.SIGTERM)
            p.wait(60)
            raise
    try:
        res = analyze(work, name)
    except Exception as e:  # keep going with the next scenario
        res = {"scenario": name, "work_dir": str(work), "ok": False, "error": f"analyze: {e}"}
    res["exit_code"] = p.returncode
    if stopped_for_lift:
        res["stopped_for_lift"] = stopped_for_lift
    (out / f"{name}.result.json").write_text(json.dumps(res, indent=2, ensure_ascii=False) + "\n")
    if not a.keep:
        for d in ("prefix", "game"):
            shutil.rmtree(work / d, ignore_errors=True)
    brief = {k: res.get(k) for k in ("scenario", "outcome", "dialogs_seen", "checks", "unmet_waits",
                                     "skipped_actions", "error")}
    print(json.dumps(brief, ensure_ascii=False), flush=True)
    return res


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    r = sub.add_parser("run")
    r.add_argument("scenarios", nargs="*")
    r.add_argument("--engine", choices=("wine", "aot-x86_64"), default="wine")
    r.add_argument("--runner", default="/workspace/ra2-build/bin/x86_64/ra2_aot_runner")
    r.add_argument("--out", default="")
    r.add_argument("--cpu", default="")
    r.add_argument("--map", default="")
    r.add_argument("--ini", default="")
    r.add_argument("--set", action="append", default=[], metavar="KEY=VAL")
    r.add_argument("--keep", action="store_true", help="keep prefix and game dirs")
    r.add_argument("--dry-run", action="store_true")
    r.add_argument("--ignore-lift", action="store_true")
    r.add_argument("--min-mem-mb", type=int, default=2500, help="stop the scenario below this MemAvailable")
    an = sub.add_parser("analyze")
    an.add_argument("work_dir")
    an.add_argument("scenario", nargs="?")
    a = ap.parse_args()
    man = load_manifest()
    pts = load_points()

    if a.cmd == "list":
        for n, sc in man["scenarios"].items():
            miss = [p for p in sc.get("needs_points", []) if not pts.get(p)]
            print(f"{n:16} {sc['title']}" + (f"  (uncalibrated: {', '.join(miss)})" if miss else ""))
        return 0
    if a.cmd == "analyze":
        print(json.dumps(analyze(a.work_dir, a.scenario), indent=2, ensure_ascii=False))
        return 0

    names = a.scenarios or list(man["scenarios"])
    bad = [n for n in names if n not in man["scenarios"]]
    if bad:
        ap.error(f"unknown scenario(s): {', '.join(bad)}")
    out = Path(a.out or f"/workspace/ra2-build/logs/solo-suite/{a.engine}-{time.strftime('%Y%m%d-%H%M%S')}").resolve()
    if out == REPO or REPO in out.parents:
        ap.error("--out must be outside the repository")
    if a.dry_run:
        for n in names:
            print(" ".join(build_cmd(a, n, man, out / n)))
        return 0
    if a.engine != "wine" and not os.access(a.runner, os.X_OK):
        ap.error(f"runner missing: {a.runner}")
    if not a.ignore_lift and lift_running():
        print(f"[suite] lift in progress ({lift_running()}), not starting", file=sys.stderr)
        return 2
    out.mkdir(parents=True, exist_ok=True)
    results = []
    try:
        for n in names:
            if not a.ignore_lift and lift_running():
                print(f"[suite] lift in progress, stopping before {n}", file=sys.stderr)
                break
            res = run_one(a, n, man, out)
            results.append(res)
            (out / "suite.json").write_text(json.dumps(results, indent=2, ensure_ascii=False) + "\n")
            if res.get("stopped_for_lift"):
                break
    except KeyboardInterrupt:
        return 3
    print(f"[suite] results: {out / 'suite.json'}")
    return 0 if len(results) == len(names) and all(r.get("ok") for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
