#!/usr/bin/env python3
"""Edge-case regression for the lobby bridge protocol (stdlib only).

Covers runtime/ra2_bridge_client.c against docker/http_bridge.py (fake in-memory
Redis), ra2-ipad/tools/mock_lobby_harness.py and small raw-socket fault servers:
  - 204 long-poll (empty queue) returns 0
  - 401 on missing / wrong token returns -1
  - connection refused, server closing before / in the middle of a response,
    truncated Content-Length, and a server that never answers (socket timeout)
  - large POST to a peer that closes early does not die from SIGPIPE
  - chunked transfer encoding is decoded
  - partial launch job (missing file) is rejected
  - non-loopback bind / "localhost" / 127.0.0.2 / IPv6 ::1 and the Host header
  - non-zero rc reporting with and without stats.dmp to http_bridge.py and the mock
  - malformed /api/done bodies on http_bridge.py return 400 instead of 500
  - two consecutive jobs through ra2_bridge_client.c + http_bridge.py
  - a new job drops the previous match's stats.dmp; 204 and partial jobs keep it

usage: python3 ra2-ipad/tools/test_bridge_edges.py
"""
import base64
import importlib.util
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
REPO = os.path.dirname(ROOT)
HARNESS = os.path.join(HERE, "mock_lobby_harness.py")
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
TOKEN = "edge-token"

failures = []


def check(cond, msg):
    print(("PASS " if cond else "FAIL ") + msg, flush=True)
    if not cond:
        failures.append(msg)


def free_port(host="127.0.0.1", family=socket.AF_INET):
    s = socket.socket(family)
    s.bind((host, 0))
    p = s.getsockname()[1]
    s.close()
    return p


def b64(b):
    return base64.b64encode(b).decode()


JOB_FILES = {"spawn.ini": b"[Settings]\nName=Edge\n", "mp.dat": b"map-bytes", "spawner.xdp": b"xdp-bytes"}


def job_json(job_id, files=None):
    files = JOB_FILES if files is None else files
    return json.dumps({"job_id": job_id, "cmd": "gamemd-spawn.exe -SPAWN",
                       "files": {k: b64(v) for k, v in files.items()}}).encode()


class FakeRedis:
    def __init__(self):
        self.lists = {}
        self.expiry = {}
        self.cv = threading.Condition()

    def rpush(self, key, value):
        with self.cv:
            self.lists.setdefault(key, []).append(value)
            self.cv.notify_all()
            return len(self.lists[key])

    def blpop(self, key, timeout=0):
        deadline = time.time() + timeout
        with self.cv:
            while not self.lists.get(key):
                left = deadline - time.time()
                if left <= 0:
                    return None
                self.cv.wait(left)
            return key, self.lists[key].pop(0)

    def llen(self, key):
        return len(self.lists.get(key, []))

    def expire(self, key, ttl):
        self.expiry[key] = ttl
        return True

    def ping(self):
        return True


def load_bridge():
    if "redis" not in sys.modules:
        try:
            import redis  # noqa: F401
        except ImportError:
            sys.modules["redis"] = types.ModuleType("redis")
    spec = importlib.util.spec_from_file_location("http_bridge", os.path.join(REPO, "docker", "http_bridge.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def shim_payload(job_id, files=None):
    files = JOB_FILES if files is None else files
    lines = [f"job_id={job_id}", "cmd=gamemd-spawn.exe -SPAWN"]
    lines += [f"{k}={b64(v)}" for k, v in files.items()]
    return ("\n".join(lines) + "\n").encode()


class Bridge:
    def __init__(self, mod, token=TOKEN, host="127.0.0.1"):
        self.fake = FakeRedis()
        self.srv = mod.BridgeServer((host, 0), None, "ra2ol:launch", token)
        self.srv.get_redis = lambda: self.fake
        self.port = self.srv.server_address[1]
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()

    def enqueue(self, job_id, files=None):
        self.fake.rpush("ra2ol:launch", shim_payload(job_id, files))

    def done(self, job_id):
        items = self.fake.lists.get(f"ra2ol:done:{job_id}", [])
        return items[-1].decode("ascii").splitlines() if items else None

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.thread.join(5)


class RawServer:
    """Tiny TCP server; handler(conn, request_bytes) writes the response."""
    def __init__(self, handler, host="127.0.0.1", family=socket.AF_INET):
        self.handler = handler
        self.sock = socket.socket(family)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind((host, 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.requests = []
        self.stop = False
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self):
        while not self.stop:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn):
        conn.settimeout(10)
        data = b""
        try:
            while b"\r\n\r\n" not in data:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
            head, _, rest = data.partition(b"\r\n\r\n")
            clen = 0
            for line in head.split(b"\r\n")[1:]:
                if line.lower().startswith(b"content-length:"):
                    clen = int(line.split(b":", 1)[1])
            while len(rest) < clen:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                rest += chunk
            self.requests.append(head)
            self.handler(conn, head + b"\r\n\r\n" + rest)
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def close(self):
        self.stop = True
        self.sock.close()


def http_response(status, body=b"", extra=""):
    reason = {200: "OK", 204: "No Content", 401: "Unauthorized"}.get(status, "X")
    return (f"HTTP/1.1 {status} {reason}\r\nContent-Length: {len(body)}\r\n{extra}"
            f"Connection: close\r\n\r\n").encode() + body


def host_header(req_head):
    for line in req_head.decode("latin-1").split("\r\n"):
        if line.lower().startswith("host:"):
            return line.split(":", 1)[1].strip()
    return None


def main():
    tmp = tempfile.mkdtemp(prefix="ra2-bridge-edges-")
    procs = []
    servers = []
    try:
        exe = os.path.join(tmp, "edge_client")
        cc = subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-o", exe,
                             os.path.join(HERE, "test_bridge_edge_client.c"),
                             os.path.join(ROOT, "runtime", "ra2_bridge_client.c")],
                            capture_output=True, text=True)
        check(cc.returncode == 0, "gcc -Werror build of edge client" + ("" if cc.returncode == 0 else ": " + cc.stderr))
        if cc.returncode != 0:
            return 1

        def run(host, port, token, op, *args, timeout=60, sub="a"):
            d = os.path.join(tmp, sub)
            os.makedirs(d, exist_ok=True)
            t0 = time.time()
            p = subprocess.run([exe, host, str(port), token, d, op, *[str(a) for a in args]],
                               capture_output=True, text=True, timeout=timeout)
            return p, d, time.time() - t0

        mod = load_bridge()

        # ---- 204 long poll, 401, partial job on http_bridge.py ----
        br = Bridge(mod)
        servers.append(br)
        p, _, dt = run("127.0.0.1", br.port, TOKEN, "poll", 1)
        check(p.returncode == 0 and "poll=0" in p.stdout and dt < 10,
              f"204 long-poll timeout -> poll returns 0 ({p.stdout.strip()}, {dt:.1f}s)")
        p, _, _ = run("127.0.0.1", br.port, "wrong-token", "poll", 1)
        check(p.returncode == 0 and "poll=-1" in p.stdout, f"401 wrong token -> poll returns -1 ({p.stdout.strip()})")
        p, _, _ = run("127.0.0.1", br.port, "", "poll", 1)
        check(p.returncode == 0 and "poll=-1" in p.stdout, f"401 missing token -> poll returns -1 ({p.stdout.strip()})")
        p, d, _ = run("127.0.0.1", br.port, "wrong-token", "done", "job-401", 0)
        check(p.returncode == 0 and "done=-1" in p.stdout and br.done("job-401") is None,
              f"401 wrong token -> post_done returns -1 and nothing recorded ({p.stdout.strip()})")

        br.enqueue("job-partial", {"spawn.ini": b"x", "mp.dat": b"y"})
        p, d, _ = run("127.0.0.1", br.port, TOKEN, "poll", 2, sub="partial")
        check(p.returncode == 0 and "poll=-1" in p.stdout and not os.path.exists(os.path.join(d, "spawner.xdp")),
              f"launch job missing spawner.xdp -> poll returns -1 ({p.stdout.strip()})")

        # ---- consecutive two-job cycle ----
        br.enqueue("job-cycle-1")
        br.enqueue("job-cycle-2")
        seen = []
        for i in (1, 2):
            p, d, _ = run("127.0.0.1", br.port, TOKEN, "cycle", 3, 0, sub=f"cycle{i}")
            seen.append(p.stdout.strip())
        check(seen[0] == "cycle job_id=job-cycle-1 files=3 done=0" and seen[1] == "cycle job_id=job-cycle-2 files=3 done=0",
              f"two consecutive jobs on one bridge ({seen})")
        check(br.done("job-cycle-1") == ["rc=0", "stats.dmp=" + b64(bytes((i * 17) & 0xFF for i in range(1716)))]
              and br.done("job-cycle-2") is not None,
              "both consecutive jobs recorded rc=0 + stats in ra2ol:done:<job_id>")
        p, _, _ = run("127.0.0.1", br.port, TOKEN, "poll", 1)
        check("poll=0" in p.stdout, f"queue empty after two jobs -> 204 -> 0 ({p.stdout.strip()})")

        # ---- stale stats.dmp from the previous match in the same directory ----
        br.enqueue("job-stale-1")
        p, d, _ = run("127.0.0.1", br.port, TOKEN, "cycle", 3, 0, sub="stale")
        sp = os.path.join(d, "stats.dmp")
        check("done=0" in p.stdout and os.path.exists(sp), "stale-stats setup: first job left stats.dmp")
        p, _, _ = run("127.0.0.1", br.port, TOKEN, "poll", 1, sub="stale")
        check("poll=0" in p.stdout and os.path.exists(sp), "204 poll keeps stats.dmp")
        br.enqueue("job-stale-partial", {"spawn.ini": b"x"})
        p, _, _ = run("127.0.0.1", br.port, TOKEN, "poll", 2, sub="stale")
        check("poll=-1" in p.stdout and os.path.exists(sp), "partial job keeps stats.dmp")
        br.enqueue("job-stale-2")
        p, _, _ = run("127.0.0.1", br.port, TOKEN, "poll", 3, sub="stale")
        cleared = "poll=1" in p.stdout and not os.path.exists(sp)
        p2, _, _ = run("127.0.0.1", br.port, TOKEN, "done", "job-stale-2", 0, sub="stale")
        check(cleared and "done=-2" in p2.stdout and br.done("job-stale-2") == ["rc=0"],
              f"new job drops previous stats.dmp -> no-stats report ({p2.stdout.strip()})")

        # ---- non-zero rc reporting to http_bridge.py ----
        stats = bytes((i * 17) & 0xFF for i in range(1716))
        for sub, rc_in, with_stats in (("nz-stats", 139, True), ("nz-nostats", 139, False)):
            d = os.path.join(tmp, sub)
            os.makedirs(d, exist_ok=True)
            sp = os.path.join(d, "stats.dmp")
            if os.path.exists(sp):
                os.remove(sp)
            if with_stats:
                open(sp, "wb").write(stats)
            p, _, _ = run("127.0.0.1", br.port, TOKEN, "done", sub, rc_in, sub=sub)
            lines = br.done(sub)
            want = [f"rc={rc_in}"] + (["stats.dmp=" + b64(stats)] if with_stats else [])
            expect_ret = "done=0" if with_stats else "done=-2"
            check(expect_ret in p.stdout and lines == want,
                  f"http_bridge: rc={rc_in} {'with' if with_stats else 'without'} stats.dmp -> {p.stdout.strip()} recorded {lines}")

        # ---- malformed /api/done bodies ----
        def post_raw(port, path, body, token=TOKEN):
            req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=body, method="POST",
                                         headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
            try:
                with OPENER.open(req, timeout=5) as r:
                    return r.status
            except urllib.error.HTTPError as e:
                return e.code
        for label, body in (("invalid JSON", b"{not json"), ("JSON array", b"[1,2]"),
                            ("non-numeric rc", b'{"rc":"abc","stats_dmp":"QQ=="}'),
                            ("object rc", b'{"rc":{"a":1}}')):
            st = post_raw(br.port, "/api/done/job-bad", body)
            check(st == 400, f"http_bridge: {label} -> HTTP {st} (want 400)")
        # Oversized body: the bridge answers 400 from Content-Length without reading
        # the body, so use a raw socket and only send the headers.
        with socket.create_connection(("127.0.0.1", br.port), timeout=5) as sk:
            sk.sendall((f"POST /api/done/job-bad HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                        f"Authorization: Bearer {TOKEN}\r\nContent-Length: {16 * 1024 * 1024 + 1}\r\n"
                        "Connection: close\r\n\r\n").encode())
            resp = b""
            while True:
                chunk = sk.recv(65536)
                if not chunk:
                    break
                resp += chunk
        st = int(resp.split(b" ", 2)[1]) if resp.startswith(b"HTTP/") else None
        check(st == 400, f"http_bridge: oversized body -> HTTP {st} (want 400)")
        st = post_raw(br.port, "/api/done/job-bad", b'{"rc":0}', token="nope")
        check(st == 401, f"http_bridge: wrong token on /api/done -> HTTP {st} (want 401)")
        br.close()

        # ---- connection refused ----
        dead = free_port()
        p, _, dt = run("127.0.0.1", dead, TOKEN, "poll", 1)
        check(p.returncode == 0 and "poll=-1" in p.stdout, f"connection refused -> poll -1 ({p.stdout.strip()})")
        p, _, _ = run("127.0.0.1", dead, TOKEN, "done", "job-x", 0)
        check(p.returncode == 0 and "done=-1" in p.stdout, f"connection refused -> post_done -1 ({p.stdout.strip()})")

        # ---- disconnect before any response ----
        def close_now(conn, req):
            conn.close()
        rs = RawServer(close_now); servers.append(rs)
        p, _, _ = run("127.0.0.1", rs.port, TOKEN, "poll", 1)
        check(p.returncode == 0 and "poll=-1" in p.stdout, f"server closes before response -> poll -1 ({p.stdout.strip()})")

        # ---- disconnect mid-response (headers cut) ----
        def cut_headers(conn, req):
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Len")
            conn.close()
        rs = RawServer(cut_headers); servers.append(rs)
        p, _, _ = run("127.0.0.1", rs.port, TOKEN, "poll", 1)
        check(p.returncode == 0 and "poll=-1" in p.stdout, f"disconnect inside headers -> poll -1 ({p.stdout.strip()})")

        # ---- truncated body (Content-Length larger than delivered) ----
        def truncated(conn, req):
            body = job_json("job-trunc")
            conn.sendall(f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body[: len(body) // 2])
            conn.close()
        rs = RawServer(truncated); servers.append(rs)
        p, d, _ = run("127.0.0.1", rs.port, TOKEN, "poll", 1, sub="trunc")
        check(p.returncode == 0 and "poll=-1" in p.stdout,
              f"premature EOF with short body -> poll -1, no partial job ({p.stdout.strip()})")

        # ---- server never answers: socket timeout ----
        def hang(conn, req):
            time.sleep(25)
        rs = RawServer(hang); servers.append(rs)
        p, _, dt = run("127.0.0.1", rs.port, TOKEN, "poll", 1, timeout=40)
        check(p.returncode == 0 and "poll=-1" in p.stdout and 14 <= dt < 30,
              f"silent server -> socket timeout -> poll -1 after {dt:.1f}s")

        # ---- SIGPIPE: peer closes before reading a large POST body ----
        def close_early(conn, req):
            conn.close()
        rs = RawServer(lambda conn, req: None); servers.append(rs)
        d = os.path.join(tmp, "sigpipe")
        os.makedirs(d, exist_ok=True)
        open(os.path.join(d, "stats.dmp"), "wb").write(os.urandom(4 * 1024 * 1024))
        # Close as soon as the request headers arrive, before the body is read.
        rs.handler = close_early
        crashed = False
        outs = []
        for _ in range(5):
            p = subprocess.run([exe, "127.0.0.1", str(rs.port), TOKEN, d, "done", "job-pipe", "0"],
                               capture_output=True, text=True, timeout=30)
            outs.append((p.returncode, p.stdout.strip()))
            if p.returncode != 0:
                crashed = True
        check(not crashed and all("done=-1" in o for _, o in outs),
              f"peer closes before large POST body -> no SIGPIPE crash, done -1 ({outs[0]})")

        # ---- chunked transfer encoding ----
        def chunked(conn, req):
            body = job_json("job-chunked")
            parts = [body[:50], body[50:200], body[200:]]
            out = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            for part in parts:
                out += f"{len(part):x}\r\n".encode() + part + b"\r\n"
            out += b"0\r\n\r\n"
            conn.sendall(out)
            conn.close()
        rs = RawServer(chunked); servers.append(rs)
        p, d, _ = run("127.0.0.1", rs.port, TOKEN, "poll", 1, sub="chunked")
        ok_files = all(os.path.exists(os.path.join(d, n)) and open(os.path.join(d, n), "rb").read() == c
                       for n, c in JOB_FILES.items())
        check("poll=1" in p.stdout and "job_chunked" not in p.stdout and "job-chunked" in p.stdout and ok_files,
              f"chunked 200 response decoded and files written ({p.stdout.strip()})")

        # ---- reconnect recovery: refused, then server comes back ----
        port_re = free_port()
        p, _, _ = run("127.0.0.1", port_re, TOKEN, "poll", 1)
        first = p.stdout.strip()
        br2 = mod.BridgeServer(("127.0.0.1", port_re), None, "ra2ol:launch", TOKEN)
        fake2 = FakeRedis()
        br2.get_redis = lambda: fake2
        threading.Thread(target=br2.serve_forever, daemon=True).start()
        fake2.rpush("ra2ol:launch", shim_payload("job-after-restart"))
        p, _, _ = run("127.0.0.1", port_re, TOKEN, "poll", 2, sub="restart")
        second = p.stdout.strip()
        br2.shutdown(); br2.server_close()
        check("poll=-1" in first and "poll=1" in second and "job-after-restart" in second,
              f"lobby down then restarted on same port -> next poll succeeds ({first} / {second})")

        # ---- non-loopback / hostname / Host header ----
        for host, bind in (("localhost", "127.0.0.1"), ("127.0.0.2", "127.0.0.2")):
            try:
                rs = RawServer(lambda conn, req: (conn.sendall(http_response(204)), conn.close()), host=bind)
            except OSError as e:
                check(False, f"bind {bind}: {e}")
                continue
            servers.append(rs)
            p, _, _ = run(host, rs.port, TOKEN, "poll", 1)
            hh = host_header(rs.requests[-1]) if rs.requests else None
            check("poll=0" in p.stdout and hh == f"{host}:{rs.port}",
                  f"host {host!r} (server on {bind}) -> poll 0, Host header {hh!r}")
        try:
            rs = RawServer(lambda conn, req: (conn.sendall(http_response(204)), conn.close()),
                           host="::1", family=socket.AF_INET6)
            servers.append(rs)
            for host in ("::1", "[::1]"):
                p, _, _ = run(host, rs.port, TOKEN, "poll", 1)
                hh = host_header(rs.requests[-1]) if rs.requests else None
                check("poll=0" in p.stdout and hh == f"[::1]:{rs.port}",
                      f"IPv6 host {host!r} -> poll 0, Host header {hh!r}")
        except OSError as e:
            print(f"SKIP IPv6 ::1 unavailable: {e}")

        # ---- mock_lobby_harness.py: non-zero rc reporting ----
        fx = os.path.join(tmp, "fx")
        os.makedirs(fx)
        shutil.copy(os.path.join(ROOT, "fixtures", "spawn_2p_sample.ini"), fx)
        open(os.path.join(fx, "mp.dat"), "wb").write(b"dummy map")
        open(os.path.join(fx, "spawner.xdp"), "wb").write(b"dummy spawner")
        mport = free_port()
        mlog = open(os.path.join(tmp, "mock.log"), "w+")
        mock = subprocess.Popen([sys.executable, HARNESS, "--http-port", str(mport), "--udp-port", "0",
                                 "--token", TOKEN, "--fixture-dir", fx], stdout=mlog, stderr=mlog,
                                env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        procs.append(mock)
        for _ in range(50):
            try:
                OPENER.open(f"http://127.0.0.1:{mport}/api/health", timeout=2).read()
                break
            except Exception:
                time.sleep(0.1)

        def mreq(method, path, body=None):
            data = None if body is None else json.dumps(body).encode()
            req = urllib.request.Request(f"http://127.0.0.1:{mport}{path}", data=data, method=method,
                                         headers={"Authorization": f"Bearer {TOKEN}"})
            with OPENER.open(req, timeout=10) as r:
                raw = r.read()
                return r.status, (json.loads(raw) if raw else None)

        for label, with_stats in (("mock-nz-stats", True), ("mock-nz-nostats", False)):
            _, resp = mreq("POST", "/api/enqueue", {})
            jid = resp["job_id"]
            d = os.path.join(tmp, label)
            os.makedirs(d, exist_ok=True)
            p, _, _ = run("127.0.0.1", mport, TOKEN, "poll", 3, sub=label)
            got_job = "poll=1" in p.stdout and jid in p.stdout
            if with_stats:
                open(os.path.join(d, "stats.dmp"), "wb").write(stats)
            p2, _, _ = run("127.0.0.1", mport, TOKEN, "done", jid, 139, sub=label)
            _, results = mreq("GET", "/api/results")
            rec = results["results"].get(jid, {})
            want_reason = "nonzero_rc:139" if with_stats else "missing_or_empty_stats"
            expect_ret = "done=0" if with_stats else "done=-2"
            check(got_job and expect_ret in p2.stdout and rec.get("rc") == 139 and rec.get("ok") is False
                  and rec.get("reason") == want_reason,
                  f"mock: rc=139 {'with' if with_stats else 'without'} stats.dmp -> {p2.stdout.strip()} recorded {rec}")
        p, _, _ = run("127.0.0.1", mport, "bad", "poll", 1)
        check("poll=-1" in p.stdout, f"mock: 401 wrong token -> poll -1 ({p.stdout.strip()})")
    finally:
        for pr in procs:
            pr.terminate()
            try:
                pr.wait(5)
            except Exception:
                pr.kill()
        for s in servers:
            try:
                s.close()
            except Exception:
                pass
        shutil.rmtree(tmp, ignore_errors=True)

    print("ALL EDGE TESTS PASSED" if not failures else f"{len(failures)} EDGE TESTS FAILED")
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
