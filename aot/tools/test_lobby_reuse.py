#!/usr/bin/env python3
"""Two consecutive matches against ONE long-lived lobby/lan_lobby.py.

Starts a single mock lobby (HTTP + UDP tunnel on 50000), then runs run_match.py
twice with --harness-url so both matches share the same lobby process, job
queues and tunnel port. Between the matches it records /api/health and
/api/results to check job ids, queue cleanup and tunnel counters.

  python3 aot/tools/test_lobby_reuse.py --work-dir /tmp/ra2net-reuse -- \
      --p1 aot-x86_64 --p2 aot-x86_64 --map <map> --aot-split-user-dir --aot-user-dir-args=--user-dir

Exit code 0 when both matches pass and the reuse checks hold.
"""
import argparse
import json
import os
import secrets
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
HARNESS = HERE.parent.parent / "lobby" / "lan_lobby.py"
RUN_MATCH = HERE / "run_match.py"
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def get(url, token=""):
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"} if token else {})
    with OPENER.open(req, timeout=10) as r:
        return json.loads(r.read())


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--work-dir", required=True)
    ap.add_argument("--rounds", type=int, default=2)
    ap.add_argument("--udp-port", type=int, default=50000)
    ap.add_argument("--gap", type=float, default=3.0, help="seconds between matches")
    ap.add_argument("match_args", nargs=argparse.REMAINDER,
                    help="arguments passed to each run_match.py (after --)")
    a = ap.parse_args()
    extra = [x for x in a.match_args if x != "--"]
    work = Path(a.work_dir).resolve()
    work.mkdir(parents=True, exist_ok=True)

    http_port = free_port()
    token = "reuse" + secrets.token_hex(4)
    base = f"http://127.0.0.1:{http_port}"
    map_name = ""
    for i, x in enumerate(extra):
        if x == "--map" and i + 1 < len(extra):
            map_name = extra[i + 1]
        elif x.startswith("--map="):
            map_name = x.split("=", 1)[1]
    hcmd = [sys.executable, str(HARNESS), "--http-port", str(http_port), "--udp-port", str(a.udp_port),
            "--udp-host", "0.0.0.0", "--token", token, "--game-dir",
            os.environ.get("RA2_GAME_DIR", "/workspace/HTRA2Game")]
    if map_name:
        hcmd += ["--map", map_name]
    hlog = open(work / "harness.log", "wb")
    henv = dict(os.environ, RA2_TUNNEL_LOG=str(work / "tunnel.log"))
    harness = subprocess.Popen(hcmd, env=henv, stdout=hlog, stderr=subprocess.STDOUT,
                               stdin=subprocess.DEVNULL, start_new_session=True)
    report = {"harness_pid": harness.pid, "http_port": http_port, "udp_port": a.udp_port,
              "rounds": [], "checks": {}}
    try:
        for _ in range(50):
            try:
                if get(f"{base}/api/health").get("ok"):
                    break
            except Exception:
                pass
            time.sleep(0.1)
        else:
            raise RuntimeError("harness did not become healthy")
        report["health_before"] = get(f"{base}/api/health")

        for n in range(1, a.rounds + 1):
            if harness.poll() is not None:
                raise RuntimeError("harness exited before round %d" % n)
            rdir = work / f"round{n}"
            cmd = [sys.executable, str(RUN_MATCH), *extra, "--harness-url", base, "--token", token,
                   "--udp-port", str(a.udp_port), "--work-dir", str(rdir)]
            t0 = time.time()
            with open(work / f"round{n}.out", "wb") as out:
                rc = subprocess.run(cmd, stdout=out, stderr=subprocess.STDOUT).returncode
            summ = json.loads((rdir / "summary.json").read_text())
            health = get(f"{base}/api/health")
            results = get(f"{base}/api/results", token).get("results", {})
            jobs = {s: summ.get("sides", {}).get(s, {}).get("job_id") for s in ("p1", "p2")}
            report["rounds"].append({
                "round": n, "exit_code": rc, "ok": summ.get("ok"), "outcome": summ.get("outcome"),
                "duration_sec": summ.get("duration_sec"), "wall_sec": round(time.time() - t0, 1),
                "jobs": jobs, "sides": summ.get("sides"), "checks": summ.get("checks"),
                "tunnel_cumulative": summ.get("tunnel"), "health_after": health,
                "results_after": results, "harness_alive": harness.poll() is None,
                "harness_pid": harness.pid,
            })
            print(f"[reuse] round {n}: rc={rc} ok={summ.get('ok')} outcome={summ.get('outcome')} "
                  f"jobs={jobs} health={health}", flush=True)
            if n < a.rounds:
                time.sleep(a.gap)
    finally:
        harness.terminate()
        try:
            harness.wait(timeout=10)
        except Exception:
            harness.kill()
        hlog.close()

    rounds = report["rounds"]
    c = report["checks"]
    c["all_rounds_ran"] = len(rounds) == a.rounds
    c["all_rounds_ok"] = all(r["exit_code"] == 0 and r["ok"] for r in rounds)
    ids = [j for r in rounds for j in r["jobs"].values()]
    c["distinct_job_ids"] = len(ids) == len(set(ids)) and all(ids)
    c["same_harness_alive"] = all(r["harness_alive"] and r["harness_pid"] == harness.pid for r in rounds)
    c["queues_empty_after_each"] = all(
        r["health_after"].get("queued_jobs") == 0 and not r["health_after"].get("queued_targeted")
        for r in rounds)
    c["results_accumulate"] = all(
        all(j in r["results_after"] for j in r["jobs"].values()) for r in rounds)
    c["completed_jobs_count"] = all(
        r["health_after"].get("completed_jobs") == 2 * r["round"] for r in rounds)
    dropped = [r["health_after"].get("udp_packets_dropped") for r in rounds]
    c["tunnel_zero_dropped_total"] = all(d == 0 for d in dropped)
    report["ok"] = all(c.values())
    (work / "reuse_report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    print(json.dumps({"ok": report["ok"], "checks": c}, indent=2))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
