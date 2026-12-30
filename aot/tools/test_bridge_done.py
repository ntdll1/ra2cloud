#!/usr/bin/env python3
"""Regression test for the C bridge client (runtime/ra2_bridge_client.c) against
lobby/lan_lobby.py.

Compiles tools/test_bridge_client.c with gcc into a temporary directory and checks:
  - the client sends the canonical "stats_dmp" field (not legacy "stats.dmp")
  - a normal stats.dmp gives RA2_BRIDGE_OK and the mock records ok=true
  - missing or empty stats.dmp gives RA2_BRIDGE_NO_STATS and the mock records ok=false
  - the mock still accepts the legacy field name, with a warning

usage: python3 aot/tools/test_bridge_done.py
"""
import base64
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
HARNESS = os.path.join(os.path.dirname(ROOT), "lobby", "lan_lobby.py")
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
TOKEN = "t"


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def req(port, method, path, body=None):
    data = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    r = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, method=method,
                               headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with OPENER.open(r, timeout=10) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, None


def main():
    import urllib.error  # noqa: F401  (used in req)
    failures = []

    def check(cond, msg):
        print(("PASS " if cond else "FAIL ") + msg)
        if not cond:
            failures.append(msg)

    tmp = tempfile.mkdtemp(prefix="ra2-bridge-test-")
    proc = None
    try:
        exe = os.path.join(tmp, "test_bridge_client")
        cc = subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-o", exe,
                             os.path.join(HERE, "test_bridge_client.c"),
                             os.path.join(ROOT, "runtime", "ra2_bridge_client.c")],
                            capture_output=True, text=True)
        check(cc.returncode == 0, "gcc build of test_bridge_client" + ("" if cc.returncode == 0 else ": " + cc.stderr))
        if cc.returncode != 0:
            return 1

        fx = os.path.join(tmp, "fx")
        out = os.path.join(tmp, "out")
        os.makedirs(fx)
        os.makedirs(out)
        shutil.copy(os.path.join(ROOT, "fixtures", "spawn_2p_sample.ini"), fx)
        with open(os.path.join(fx, "mp.dat"), "wb") as f:
            f.write(b"dummy map")
        with open(os.path.join(fx, "spawner.xdp"), "wb") as f:
            f.write(b"dummy spawner")

        port = free_port()
        logf = open(os.path.join(tmp, "harness.log"), "w+")
        proc = subprocess.Popen([sys.executable, HARNESS, "--http-port", str(port), "--udp-port", "0",
                                 "--token", TOKEN, "--fixture-dir", fx], stdout=logf, stderr=logf,
                                env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        for _ in range(50):
            try:
                if req(port, "GET", "/api/health")[0] == 200:
                    break
            except Exception:
                time.sleep(0.1)

        jobs = {}
        for mode in ("normal", "missing", "empty"):
            st, resp = req(port, "POST", "/api/enqueue", b"{}")
            check(st == 200, f"enqueue for mode={mode} (HTTP {st})")
            run = subprocess.run([exe, str(port), out, TOKEN, mode], capture_output=True, text=True, timeout=30)
            jobs[mode] = resp["job_id"] if resp else None
            check(run.returncode == 0, f"client mode={mode} exit={run.returncode}: {run.stdout.strip()} {run.stderr.strip()}")

        _, results = req(port, "GET", "/api/results")
        res = (results or {}).get("results", {})
        n = res.get(jobs["normal"], {})
        check(n.get("stats_field") == "stats_dmp", f"normal: field sent is stats_dmp (got {n.get('stats_field')!r})")
        check(n.get("stats_len") == 2416 and n.get("ok") is True, f"normal: mock recorded ok with 2416 bytes ({n})")
        for mode in ("missing", "empty"):
            m = res.get(jobs[mode], {})
            check(m.get("ok") is False and m.get("reason") == "missing_or_empty_stats",
                  f"{mode}: mock recorded failure ({m})")

        st, _ = req(port, "POST", "/api/done/legacy-1", {"rc": 0, "stats.dmp": base64.b64encode(b"abc").decode()})
        _, results = req(port, "GET", "/api/results")
        lg = (results or {}).get("results", {}).get("legacy-1", {})
        check(st == 200 and lg.get("stats_field") == "stats.dmp" and lg.get("stats_len") == 3,
              f"legacy field accepted by mock ({lg})")
        logf.seek(0)
        check("legacy field 'stats.dmp'" in logf.read(), "mock logs warning for legacy field")
        logf.close()
    finally:
        if proc:
            proc.terminate()
            proc.wait(5)
        shutil.rmtree(tmp, ignore_errors=True)

    print("ALL PASSED" if not failures else f"{len(failures)} FAILED")
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
