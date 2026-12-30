#!/usr/bin/env python3
"""Configurable two-match 0-OOS regression described in docs/PROGRESS_ra2.md.

Runs sequentially (parallel matches can starve qemu and miss the handshake):
  1. Wine (p1) vs aot-x86_64 (p2): p1 surrenders after 25 s by default.
  2. aot-x86_64 (p1) vs aot-aarch64 (p2, qemu): natural finish, 1200 s timeout.
Both matches use separate AOT user directories and auto-dismiss the AOT score screen.

Settle grace = score screen wait + exit animation wait + margin, unless --settle-grace
or a per-match override is given. run_match.py stops waiting as soon as both sides exit.
The default grace values are provisional and have not been verified in a real match.

Requires exclusive CPU use. Announce the run in the team chat before starting.
Exit codes: 0 pass, 1 failed match, 2 setup/prerequisite problem, 130/143 interrupted.
Dry-run returns 0 unless prerequisites are missing (2); it writes nothing and starts no match.
"""
import argparse
import fcntl
import json
import math
import os
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE))
import run_match as rm

DEFAULT_MAP = "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
DEFAULT_PREFIX = "/workspace/ra2-dl/prefix-test2"


def env(name, default=""):
    return os.environ.get(name) or default


def parser():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.ArgumentDefaultsHelpFormatter,
                                 allow_abbrev=False)
    ap.add_argument("runners", nargs="*", metavar="RUNNER",
                    help="optional positional runners: [x86_64_runner [aarch64_runner]]")
    ap.add_argument("--runner-x86-64", default=env("RA2_RUNNER_X86_64", "/workspace/ra2-build/bin/x86_64/ra2_aot_runner"),
                    help="x86_64 runner (RA2_RUNNER_X86_64)")
    ap.add_argument("--runner-aarch64", default=env("RA2_RUNNER_AARCH64", "/workspace/ra2-build/bin/aarch64/ra2_aot_runner"),
                    help="aarch64 runner (RA2_RUNNER_AARCH64)")
    ap.add_argument("--game-dir", default=env("RA2_GAME_DIR", "/workspace/HTRA2Game"), help="game assets (RA2_GAME_DIR)")
    ap.add_argument("--baked-dir", default=env("RA2_BAKED_DIR", "/workspace/ra2-build/baked"), help="baked images (RA2_BAKED_DIR)")
    ap.add_argument("--map", default=env("RA2_MAP", DEFAULT_MAP), help="map file or name in game dir (RA2_MAP)")
    ap.add_argument("--wine", default=env("RA2_WINE"), help="Wine executable (RA2_WINE); default: find Wine 10.0")
    ap.add_argument("--wine-prefix-template", default=env("RA2_WINE_PREFIX_TEMPLATE", DEFAULT_PREFIX),
                    help="initialized Wine prefix (RA2_WINE_PREFIX_TEMPLATE)")
    ap.add_argument("--work-dir", default=env("RA2_REGRESS_DIR"),
                    help="output directory outside the repo (RA2_REGRESS_DIR); default: new temp dir")
    ap.add_argument("--lock-file", default=env("RA2_REGRESS_LOCK", "/tmp/ra2-0oos-regression.lock"),
                    help="lock preventing concurrent runs of this regression (RA2_REGRESS_LOCK)")
    ap.add_argument("--only", choices=("both", "wine", "aot"), default="both", help="select which matches to run")
    ap.add_argument("--wine-repeat", type=int, default=1, help="number of Wine vs x86_64 matches")
    ap.add_argument("--aot-repeat", type=int, default=1, help="number of x86_64 vs aarch64 matches")

    g = ap.add_argument_group("settle grace (seconds after both sides write stats.dmp)")
    g.add_argument("--score-wait", type=float, default=env("RA2_SCORE_WAIT", "30"),
                   help="allowance for the score screen (RA2_SCORE_WAIT)")
    g.add_argument("--exit-animation-wait", type=float, default=env("RA2_EXIT_ANIMATION_WAIT", "5"),
                   help="allowance for the exit animation; docs say up to 5 s (RA2_EXIT_ANIMATION_WAIT)")
    g.add_argument("--settle-margin", type=float, default=env("RA2_SETTLE_MARGIN", "25"),
                   help="extra allowance, especially for slower AOT/qemu (RA2_SETTLE_MARGIN)")
    g.add_argument("--settle-grace", type=float, default=env("RA2_SETTLE_GRACE") or None,
                   help="override the sum above for both matches (RA2_SETTLE_GRACE)")
    g.add_argument("--wine-settle-grace", type=float, help="override settle grace for Wine vs x86_64")
    g.add_argument("--aot-settle-grace", type=float, help="override settle grace for x86_64 vs aarch64")

    m = ap.add_argument_group("match timing")
    m.add_argument("--wine-start-delay", type=float, default=5, help="Wine vs x86_64 start delay, seconds")
    m.add_argument("--aot-start-delay", type=float, default=18, help="x86_64 vs aarch64 start delay, seconds")
    m.add_argument("--wine-timeout", type=float, default=300, help="Wine vs x86_64 timeout, seconds")
    m.add_argument("--aot-timeout", type=float, default=1200, help="x86_64 vs aarch64 timeout, seconds")
    m.add_argument("--surrender-after", type=float, default=25, help="seconds before surrendering in Wine match; 0 = natural finish")
    m.add_argument("--surrender-side", choices=("p1", "p2"), default="p1", help="side that surrenders in Wine match")
    m.add_argument("--no-auto-exit-score", action="store_true", help="do not auto-dismiss the AOT score screen")
    m.add_argument("--seed", type=int, help="fixed random seed")

    p = ap.add_argument_group("ports (default: pick free ports)")
    p.add_argument("--wine-udp-port", type=int, help="Wine vs x86_64 tunnel UDP port")
    p.add_argument("--aot-udp-port", type=int, help="x86_64 vs aarch64 tunnel UDP port")
    p.add_argument("--wine-ports", type=int, nargs=2, metavar=("P1", "P2"), help="Wine vs x86_64 game ports")
    p.add_argument("--aot-ports", type=int, nargs=2, metavar=("P1", "P2"), help="x86_64 vs aarch64 game ports")
    ap.add_argument("--dry-run", action="store_true", help="print planned commands and prerequisite problems without running")
    return ap


def inside_repo(path):
    try:
        Path(path).resolve().relative_to(REPO)
        return True
    except ValueError:
        return False


def absolute(path):
    return os.path.abspath(os.path.expanduser(path))


def pick_ports(fixed, needed):
    socks = []
    chosen = []
    try:
        used = set(fixed)
        for port in used:
            if port is not None:
                if not 1 <= port <= 65535:
                    raise ValueError(f"invalid port: {port}")
        explicit = [p for p in fixed if p is not None]
        if len(explicit) != len(set(explicit)):
            raise ValueError("explicit ports must be distinct within a match")
        attempts = 0
        while len(chosen) < needed:
            attempts += 1
            if attempts > 1000:
                raise OSError("could not find free UDP ports")
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            socks.append(s)
            s.bind(("0.0.0.0", 0))
            port = s.getsockname()[1]
            if 20000 <= port <= 60000 and port not in used:
                chosen.append(port)
                used.add(port)
        return chosen
    finally:
        for s in socks:
            s.close()


def fmt(v):
    return format(v, "g")


def build_plan(ap, a, root):
    if len(a.runners) > 2:
        ap.error("at most two positional runners are allowed")
    if len(a.runners) >= 1:
        a.runner_x86_64 = a.runners[0]
    if len(a.runners) == 2:
        a.runner_aarch64 = a.runners[1]

    nonnegative = ["score_wait", "exit_animation_wait", "settle_margin", "settle_grace",
                   "wine_settle_grace", "aot_settle_grace", "wine_start_delay", "aot_start_delay",
                   "surrender_after"]
    for name in nonnegative + ["wine_timeout", "aot_timeout"]:
        v = getattr(a, name)
        if isinstance(v, str):
            try:
                v = float(v)
            except ValueError:
                ap.error(f"invalid time value for --{name.replace('_', '-')}: {v}")
            setattr(a, name, v)
        if v is not None and (not math.isfinite(v) or v < 0 or (name.endswith("timeout") and v == 0)):
            ap.error(f"invalid time value for --{name.replace('_', '-')}: {v}")
    for name in ("wine_repeat", "aot_repeat"):
        if getattr(a, name) < 1:
            ap.error(f"--{name.replace('_', '-')} must be at least 1")

    total = a.score_wait + a.exit_animation_wait + a.settle_margin
    default_grace = total if a.settle_grace is None else a.settle_grace

    for name in ("game_dir", "baked_dir", "runner_x86_64", "runner_aarch64", "wine_prefix_template", "lock_file"):
        setattr(a, name, absolute(getattr(a, name)))
    if os.path.isfile(a.map) or os.sep in a.map:
        a.map = absolute(a.map)
    if a.wine and os.sep in a.wine:
        a.wine = absolute(a.wine)

    matches = []
    reserved = []
    for kind, p1, p2 in (("wine", "wine", "aot-x86_64"), ("aot", "aot-x86_64", "aot-aarch64")):
        if a.only not in ("both", kind):
            continue
        count = getattr(a, f"{kind}_repeat")
        for i in range(1, count + 1):
            base = "wine_vs_x86" if kind == "wine" else "x86_vs_a64"
            name = base if i == 1 else f"{base}_{i}"
            game_ports = getattr(a, f"{kind}_ports") or [None, None]
            requested = [getattr(a, f"{kind}_udp_port"), *game_ports]
            try:
                # Keep automatically selected ports distinct across all planned matches.
                explicit = [x for x in requested if x is not None]
                if any(not 1 <= x <= 65535 for x in explicit):
                    raise ValueError("ports must be between 1 and 65535")
                if len(set(explicit)) != len(explicit):
                    raise ValueError("explicit ports must be distinct within a match")
                attempts = 0
                while True:
                    attempts += 1
                    free = pick_ports(explicit, 3)
                    if not any(x in reserved for x in free):
                        break
                    if attempts >= 100:
                        raise OSError("could not find distinct UDP ports")
            except (ValueError, OSError) as e:
                ap.error(str(e))
            it = iter(free)
            ports = [x if x is not None else next(it) for x in requested]
            reserved.extend(free)

            grace = getattr(a, f"{kind}_settle_grace")
            if grace is None:
                grace = default_grace
            work = root / name
            cmd = [sys.executable, "-B", str(HERE / "run_match.py"),
                   "--p1", p1, "--p2", p2, "--game-dir", a.game_dir, "--baked-dir", a.baked_dir,
                   "--map", a.map, "--aot-split-user-dir", "--aot-user-dir-args=--user-dir",
                   "--runner-x86-64", a.runner_x86_64, "--runner-aarch64", a.runner_aarch64,
                   "--udp-port", str(ports[0]), "--port1", str(ports[1]), "--port2", str(ports[2]),
                   "--http-port", "0",
                   "--start-delay", fmt(getattr(a, f"{kind}_start_delay")),
                   "--timeout", fmt(getattr(a, f"{kind}_timeout")),
                   "--settle-grace", fmt(grace), "--work-dir", str(work)]
            if not a.no_auto_exit_score:
                cmd.append("--auto-exit-score")
            if a.seed is not None:
                cmd += ["--seed", str(a.seed)]
            if kind == "wine":
                cmd += ["--wine-prefix-template", a.wine_prefix_template,
                        "--surrender-after", fmt(a.surrender_after), "--surrender-side", a.surrender_side]
                if a.wine:
                    cmd += ["--wine", a.wine]
            matches.append({"name": name, "kind": kind, "p1": p1, "p2": p2, "work": work, "cmd": cmd})
    return matches


def prerequisites(a, match):
    values = dict(vars(a))
    values.update(p1=match["p1"], p2=match["p2"], display="")
    args = argparse.Namespace(**values)
    problems, notes = rm.Runner(args).check_prereqs(fix=False)
    if match["kind"] == "wine":
        if not os.path.isdir(a.wine_prefix_template):
            problems.append(f"Wine prefix template missing: {a.wine_prefix_template}")
        if a.surrender_after and not shutil.which("xdotool"):
            problems.append("xdotool not found (needed for surrender)")
    return problems, notes


def evaluate(match, returncode):
    path = match["work"] / "summary.json"
    try:
        j = json.loads(path.read_text())
        if not isinstance(j, dict):
            raise ValueError("summary is not an object")
    except (OSError, ValueError) as e:
        return False, f"cannot read summary.json: {type(e).__name__}"
    why = []
    try:
        if j.get("ok") is not True:
            why.append("ok=false")
        if j.get("outcome") != "settled":
            why.append(f"outcome={j.get('outcome')}")
        sides = j.get("sides") or {}
        details = []
        for side in ("p1", "p2"):
            v = sides.get(side) or {}
            st = v.get("stats") or {}
            if v.get("exit_code") != 0:
                why.append(f"{side} exit={v.get('exit_code')}")
            if st.get("oosy") != 0:
                why.append(f"{side} OOSY={st.get('oosy')}")
            if not st.get("size"):
                why.append(f"{side} no stats.dmp")
            if v.get("done_http_status") != 200:
                why.append(f"{side} /api/done={v.get('done_http_status')}")
            details.append(f"{side}={v.get('kind')}:exit={v.get('exit_code')},OOSY={st.get('oosy')},"
                           f"stats={st.get('size')}B,dura={st.get('dura')},done={v.get('done_http_status')}")
        t = j.get("tunnel") or {}
        dropped = t.get("udp_packets_dropped")
        if dropped != 0:
            why.append(f"udp_dropped={dropped}")
        if returncode != 0:
            why.append(f"run_match exit={returncode}")
        text = (f"{j.get('duration_sec')}s udp={t.get('udp_packets_received')}/"
                f"{t.get('udp_packets_forwarded')}/drop{dropped} " + " ".join(details))
    except (AttributeError, TypeError) as e:
        return False, f"invalid summary.json: {type(e).__name__}"
    if why:
        text += "  <- " + "; ".join(why)
    return not why, text


class Interrupted(Exception):
    def __init__(self, signum):
        self.signum = signum


def main():
    ap = parser()
    a = ap.parse_args()
    os.environ["PATH"] = "/opt/wine-10.0/bin:" + os.environ.get("PATH", "")

    if a.work_dir:
        root = Path(absolute(a.work_dir))
    else:
        root = Path(tempfile.gettempdir()) / "regress_0oos.XXXXXX" if a.dry_run else None

    # Validate and build the plan before creating any output.
    placeholder = root or Path(tempfile.gettempdir()) / "regress_0oos.XXXXXX"
    matches = build_plan(ap, a, placeholder)

    def setup_fail(messages):
        for msg in messages:
            print(f"SETUP: {msg}", file=sys.stderr)
        print("0-OOS regression: FAIL")
        return 2

    if inside_repo(placeholder) or inside_repo(a.lock_file):
        return setup_fail(["work directory and lock file must be outside the repository"])
    if a.work_dir:
        used = []
        for m in matches:
            log = placeholder / f"{m['name']}.log"
            if m["work"].exists() or m["work"].is_symlink() or log.exists() or log.is_symlink():
                used.append(str(m["work"]))
        if used:
            return setup_fail(["work directory already used; choose a new one: " + ", ".join(used)])

    all_problems, all_notes = [], []
    for m in matches:
        problems, notes = prerequisites(a, m)
        for p in problems:
            if p not in all_problems:
                all_problems.append(p)
        for n in notes:
            if n not in all_notes:
                all_notes.append(n)

    if a.dry_run:
        for m in matches:
            print(f"DRY-RUN {m['name']}: {shlex.join(m['cmd'])}")
        for n in all_notes:
            print(f"note: {n}", file=sys.stderr)
        for p in all_problems:
            print(f"prereq: {p}", file=sys.stderr)
        print("dry-run: prerequisites missing" if all_problems else "dry-run: prerequisites present")
        return 2 if all_problems else 0

    if all_problems:
        for n in all_notes:
            print(f"note: {n}", file=sys.stderr)
        return setup_fail(all_problems)

    lock = None
    child = None
    try:
        fd = os.open(a.lock_file, os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
        lock = os.fdopen(fd, "a")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock.close()
            return setup_fail([f"another regression holds {a.lock_file}"])
        if root is None:
            root = Path(tempfile.mkdtemp(prefix="regress_0oos."))
            # Rebuild only output paths so the selected ports and options stay the same.
            for m in matches:
                m["work"] = root / m["name"]
                idx = m["cmd"].index("--work-dir")
                m["cmd"][idx + 1] = str(m["work"])
        else:
            root.mkdir(parents=True, exist_ok=True)
    except OSError as e:
        if lock:
            lock.close()
        return setup_fail([str(e)])

    def on_signal(signum, frame):
        raise Interrupted(signum)

    old_handlers = {}
    for s in (signal.SIGTERM, signal.SIGINT):
        old_handlers[s] = signal.signal(s, on_signal)

    allok = True
    interrupted = None
    try:
        print(f"work dir: {root}", flush=True)
        for m in matches:
            cmd = list(m["cmd"])
            if shutil.which("nice"):
                cmd = ["nice", "-n", "5"] + cmd
            logpath = root / f"{m['name']}.log"
            rc = 2
            try:
                # Exclusive creation prevents overwriting a previous run.
                with open(logpath, "x") as log:
                    m["work"].mkdir(exist_ok=False)
                    # Put the child in a separate process group so terminal interrupts
                    # are forwarded once, allowing run_match.py to clean up its children.
                    mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGINT})
                    try:
                        child = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT,
                                                 stdin=subprocess.DEVNULL, start_new_session=True,
                                                 preexec_fn=lambda: signal.pthread_sigmask(signal.SIG_SETMASK, mask))
                    finally:
                        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
                    rc = child.wait()
                    child = None
            except OSError as e:
                print(f"{m['name']}: {e}", file=sys.stderr)
                rc = 2
            ok, detail = evaluate(m, rc)
            allok = allok and ok
            print(f"{'PASS' if ok else 'FAIL'} {m['name']}: {detail}", flush=True)
    except Interrupted as e:
        interrupted = e.signum
        allok = False
        for s in (signal.SIGTERM, signal.SIGINT):
            signal.signal(s, signal.SIG_IGN)
        if child is not None and child.poll() is None:
            child.send_signal(signal.SIGTERM)
            child.wait()
        print("interrupted; remaining matches skipped", file=sys.stderr, flush=True)
    finally:
        for s, h in old_handlers.items():
            signal.signal(s, h)
        lock.close()

    print(f"work dir: {root}")
    print("0-OOS regression: " + ("PASS" if allok else "FAIL"))
    if interrupted is not None:
        return 128 + interrupted
    return 0 if allok else 1


if __name__ == "__main__":
    sys.exit(main())
