#!/usr/bin/env python3
"""Scenario: request stop while an AOT runner waits in the multiplayer handshake.

One AOT side starts a 2-player game. Its [Tunnel] points at a UDP sink owned by
this script, which counts packets and never answers, so the opponent never joins.
--stop-after seconds after the first handshake packet, SIGALRM is sent; the
runner's handler calls ra2_aot_request_stop(0), the same path as --max-seconds.

usage: python3 ra2-ipad/tools/test_handshake_stop.py --runner <ra2_aot_runner> [--arch aarch64]

Not part of test_bridge_all.sh: it needs game assets and a full AOT runner.

Exit codes: 0 the stop request ended the run with exit 0 within --limit; 1 stop too slow / watchdog 142 /
nonzero exit; 2 setup problem; 3 handshake wait was not reached or ended early.
Writes summary.json and runner.log into the work dir.
"""
import argparse, json, os, signal, socket, struct, subprocess, sys, tempfile, time
from pathlib import Path

DEFAULT_MAP = "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"


def free_game_ports(n=2):
    socks, ports = [], []
    while len(ports) < n:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("0.0.0.0", 0))
        socks.append(s)
        p = s.getsockname()[1]
        if 20000 <= p <= 60000:
            ports.append(p)
    for s in socks:
        s.close()
    return ports


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--runner", required=True, help="ra2_aot_runner built with the full lifted library")
    ap.add_argument("--arch", choices=("x86_64", "aarch64"), default="x86_64")
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", "/workspace/HTRA2Game"))
    ap.add_argument("--baked-dir", default=os.environ.get("RA2_BAKED_DIR", "/workspace/ra2-build/baked"))
    ap.add_argument("--map", default=os.environ.get("RA2_MAP", DEFAULT_MAP))
    ap.add_argument("--side", choices=("p1", "p2"), default="p1")
    ap.add_argument("--wait-first", type=float, help="max seconds until the first UDP packet (default 120, aarch64 400)")
    ap.add_argument("--stop-after", type=float, default=5.0, help="seconds after the first packet before stopping")
    ap.add_argument("--limit", type=float, default=5.0, help="max accepted seconds from stop to exit")
    ap.add_argument("--display", default="", help="use this X display instead of the SDL dummy driver")
    ap.add_argument("--log", default="wsock,stats,thread", help="RA2_LOG categories")
    ap.add_argument("--dump-after", type=float, default=0,
                    help="diagnostic: if still running this many seconds after stop, send SIGTERM so the runner prints a backtrace")
    ap.add_argument("--work-dir", default="")
    a = ap.parse_args()
    wait_first = a.wait_first or (400 if a.arch == "aarch64" else 120)

    tools = os.path.dirname(os.path.abspath(__file__))
    sys.dont_write_bytecode = True
    sys.path.insert(0, tools)
    import run_match as rm

    problems = []
    if not os.access(a.runner, os.X_OK):
        problems.append(f"runner not executable: {a.runner}")
    for d in (a.game_dir, a.baked_dir):
        if not os.path.isdir(d):
            problems.append(f"missing dir: {d}")
    if not os.path.isfile(a.map):
        problems.append(f"missing map: {a.map}")
    spawner = rm.ci_find(a.game_dir, "spawner.xdp") or rm.ci_find(a.game_dir, "spawner2.xdp")
    if os.path.isdir(a.game_dir) and not spawner:
        problems.append(f"no spawner.xdp in {a.game_dir}")
    if problems:
        print("SETUP: " + "; ".join(problems))
        return 2

    work = os.path.abspath(a.work_dir) if a.work_dir else tempfile.mkdtemp(prefix="ra2-hs-stop-")
    gdir, udir = os.path.join(work, "game"), os.path.join(work, "user")
    if os.path.exists(gdir):
        print(f"SETUP: work dir already used: {work}")
        return 2
    rm.prepare_game_dir(a.game_dir, gdir)
    os.makedirs(udir)

    sink = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sink.bind(("127.0.0.1", 0))
    sink.settimeout(0.05)
    udp = sink.getsockname()[1]
    me, other = free_game_ports()
    names = ("Player1", "Player2") if a.side == "p1" else ("Player2", "Player1")
    spawn = rm.build_spawn(rm.SAMPLE_SPAWN.read_bytes().decode("latin-1"), me=names[0], other=names[1],
                           my_port=me, other_port=other, seed=12345, game_id=4242, udp_port=udp,
                           ai_players=0, tunnel_ip="127.0.0.1", swap_side=a.side == "p2").encode("latin-1")
    rm.write_side_file(udir, "spawn.ini", spawn)
    for name, src in (("mp.dat", a.map), ("spawner.xdp", spawner)):
        data = Path(src).read_bytes()
        rm.write_side_file(udir, name, data)
        rm.write_side_file(gdir, name, data)

    cmd = ["qemu-aarch64", "-L", "/usr/aarch64-linux-gnu"] if a.arch == "aarch64" else []
    cmd += [os.path.abspath(a.runner), "--baked-dir", os.path.abspath(a.baked_dir), "--sdl2",
            "--game-dir", gdir, "--user-dir", udir, "--cmdline", "gamemd-spawn.exe -SPAWN"]
    env = dict(os.environ, RA2_USER_DIR=udir, SDL_AUDIODRIVER="dummy", RA2_LOG=a.log)
    if a.display:
        env["DISPLAY"] = a.display
    else:
        env["SDL_VIDEODRIVER"] = "dummy"

    def on_term(signum, frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, on_term)

    logpath = os.path.join(work, "runner.log")
    s = {"runner": os.path.abspath(a.runner), "arch": a.arch, "side": a.side, "tunnel_port": udp,
         "packets": 0, "first_packet_s": None, "stop_to_exit_s": None, "exit_code": None, "work_dir": work}
    first = stop = None
    code = 1
    with open(logpath, "wb") as lf:
        t0 = time.monotonic()
        proc = subprocess.Popen(cmd, cwd=gdir, env=env, stdout=lf, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, start_new_session=True)
        try:
            while proc.poll() is None:
                try:
                    pkt = sink.recv(65535)
                    if len(pkt) >= 4:
                        s["packets"] += 1
                        if first is None:
                            first = time.monotonic()
                            s["first_packet_s"] = round(first - t0, 2)
                            s["first_packet_ids"] = list(struct.unpack("!HH", pkt[:4]))
                            print(f"handshake started after {s['first_packet_s']}s", flush=True)
                except socket.timeout:
                    pass
                now = time.monotonic()
                if stop is None and first is None and now - t0 > wait_first:
                    s["outcome"], code = "no_handshake_packets", 3
                    break
                if stop is None and first is not None and now - first >= a.stop_after:
                    stop = now
                    proc.send_signal(signal.SIGALRM)
                    print("stop requested (SIGALRM)", flush=True)
                if stop is not None and a.dump_after and now - stop > a.dump_after:
                    proc.send_signal(signal.SIGTERM)
                    try:
                        proc.wait(5)
                    except subprocess.TimeoutExpired:
                        pass
                    s["outcome"], code = "dumped_after_stop", 1
                    break
                if stop is not None and now - stop > max(a.limit, 5.0) + 10:
                    s["outcome"], code = "hung_after_stop", 1
                    break
            else:
                rc = s["exit_code"] = proc.returncode
                if stop is None:
                    s["outcome"], code = "exited_before_stop", 3
                else:
                    dt = s["stop_to_exit_s"] = round(time.monotonic() - stop, 2)
                    if rc == 142:
                        s["outcome"] = "watchdog_142"
                    elif rc != 0:
                        s["outcome"] = "nonzero_exit"
                    elif b"[HALT] stop requested" not in Path(logpath).read_bytes():
                        s["outcome"], code = "exited_without_stop", 3
                    elif dt > a.limit:
                        s["outcome"] = "stop_too_slow"
                    else:
                        s["outcome"], code = "stopped", 0
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
            sink.close()
    s["ok"] = code == 0
    Path(work, "summary.json").write_text(json.dumps(s, indent=2))
    print(json.dumps(s, indent=2))
    print(f"handshake stop: {'PASS' if code == 0 else 'FAIL'} ({s['outcome']})")
    return code


if __name__ == "__main__":
    sys.exit(main())
