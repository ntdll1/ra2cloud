#!/usr/bin/env python3
"""Deployment and cmd-encoding regression for the lobby bridge (local only)."""
import base64
import contextlib
import http.client
import io
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import test_bridge_edges as edges  # noqa: E402

ROOT = edges.ROOT
REPO = edges.REPO
TOKEN = "deploy-test-token-7f3a"
REDIS_PASSWORD = "redis-test-password-9c2b"
def b64(data):
    if isinstance(data, str):
        data = data.encode("utf-8")
    return base64.b64encode(data).decode("ascii")


class Capture(io.StringIO):
    """Thread-safe capture of server log output."""
    def write(self, s):
        return super().write(s)


class DeploymentTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="ra2-bridge-deploy-")
        cls.mod = edges.load_bridge()
        cls.exe = os.path.join(cls.tmp, "client")
        subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-o", cls.exe,
                        os.path.join(HERE, "test_bridge_edge_client.c"),
                        os.path.join(ROOT, "runtime", "ra2_bridge_client.c")], check=True)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def setUp(self):
        self.logs = io.StringIO()
        self.redir = contextlib.redirect_stdout(self.logs)
        self.redir.__enter__()
        self.old_timeout = self.mod.BridgeHandler.timeout
        self.br = edges.Bridge(self.mod, token=TOKEN)

    def tearDown(self):
        self.mod.BridgeHandler.timeout = self.old_timeout
        self.br.close()
        self.redir.__exit__(None, None, None)

    def request(self, method, path, body=None, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.br.port, timeout=5)
        try:
            data = json.dumps(body).encode() if isinstance(body, dict) else body
            c.request(method, path, body=data, headers=headers or {})
            r = c.getresponse()
            raw = r.read()
            return r.status, dict(r.getheaders()), (json.loads(raw) if raw.startswith(b"{") else raw)
        finally:
            c.close()

    def auth(self):
        return {"Authorization": "Bearer " + TOKEN}

    def poll_cmd(self, wire, port=None, token=TOKEN, host="127.0.0.1"):
        d = tempfile.mkdtemp(dir=self.tmp)
        if wire is not None:
            lines = [b"job_id=cmd-test", b"cmd=" + wire.encode("utf-8")]
            lines += [f"{k}=".encode() + b64(v).encode() for k, v in edges.JOB_FILES.items()]
            self.br.fake.rpush("ra2ol:launch", b"\n".join(lines) + b"\n")
        p = subprocess.run([self.exe, host, str(port or self.br.port), token, d, "pollcmd"],
                           capture_output=True, timeout=10)
        self.assertEqual(p.returncode, 0, p.stderr)
        first, hexdata = p.stdout.decode().strip().split(" cmdhex=")
        return int(first.split("=")[1]), bytes.fromhex(hexdata), d

    def test_real_shim_base64_cmd_is_preserved_and_decoded(self):
        commands = [
            b"gamemd-spawn.exe -SPAWN",
            b'"C:\\HTRA2Game\\gamemd-spawn.exe" -SPAWN',
            b"gamemd-spawn.exe -SPAWN -x=1",
            "gamemd-spawn.exe -SPAWN -name=红警".encode("gbk"),
            b"a", b"ab", b"abc",
            b"gamemd-spawn.exe " + b"x" * 220,  # encoded form exceeds 255 chars; decoded form fits
        ]
        for cmd in commands:
            with self.subTest(cmd=cmd):
                wire = b64(cmd)
                self.br.fake.rpush("ra2ol:launch", f"job_id=wire\ncmd={wire}\n".encode())
                st, _, job = self.request("GET", "/api/launch?timeout=1", headers=self.auth())
                self.assertEqual(st, 200)
                self.assertEqual(job["cmd"], wire)
                rc, got, _ = self.poll_cmd(wire)
                self.assertEqual((rc, got), (1, cmd))

    def test_legacy_plain_and_invalid_cmd(self):
        for plain in ("", "gamemd-spawn.exe -SPAWN", "gamemd.exe -SPAWN"):
            rc, got, _ = self.poll_cmd(plain)
            self.assertEqual((rc, got), (1, plain.encode()))
        for wire in (b64(b"gamemd-spawn.exe " + b"x" * 300), b64(b"gamemd\x00.exe -SPAWN")):
            rc, _, d = self.poll_cmd(wire)
            self.assertEqual(rc, -1)
            self.assertEqual(os.listdir(d), [])

    def test_mock_emits_canonical_base64(self):
        spec = edges.importlib.util.spec_from_file_location("mock_lobby_harness", edges.HARNESS)
        mock = edges.importlib.util.module_from_spec(spec)
        # The harness imports no optional modules at import time.
        spec.loader.exec_module(mock)
        state = mock.LobbyState.__new__(mock.LobbyState)
        state.cond = threading.Condition()
        state.jobs = mock.queue.Queue()
        state.done_events = {}
        state.build_fixture_files = lambda *a: {k: b64(v) for k, v in edges.JOB_FILES.items()}
        state.enqueue_fixture_job()
        self.assertEqual(state.jobs.get()["cmd"], b64("gamemd-spawn.exe -SPAWN"))
        state.enqueue_fixture_job(cmd="gamemd-spawn.exe -SPAWN custom")
        self.assertEqual(state.jobs.get()["cmd"], b64("gamemd-spawn.exe -SPAWN custom"))

    def test_auth_and_no_permissive_cors(self):
        self.assertEqual(self.request("GET", "/api/health", headers=self.auth())[0], 200)
        self.assertEqual(self.request("GET", "/api/health", headers={"X-Token": TOKEN})[0], 200)
        self.assertEqual(self.request("GET", "/api/health?token=" + TOKEN)[0], 401)
        self.assertEqual(self.request("GET", "/api/health", headers={"X-Bridge-Token": TOKEN})[0], 401)
        self.assertEqual(self.request("GET", "/api/health", headers={"X-Token": "\xe9"})[0], 401)
        st, headers, _ = self.request("GET", "/api/health", headers={**self.auth(), "Origin": "http://example.invalid"})
        self.assertEqual(st, 200)
        self.assertNotIn("Access-Control-Allow-Origin", headers)
        st, headers, _ = self.request("OPTIONS", "/api/launch", headers={"Origin": "http://example.invalid"})
        self.assertEqual(st, 501)
        self.assertNotIn("Access-Control-Allow-Origin", headers)

        self.br.srv.api_token = "令牌"
        c = http.client.HTTPConnection("127.0.0.1", self.br.port, timeout=5)
        c.putrequest("GET", "/api/health")
        c.putheader("X-Token", "令牌".encode("utf-8").decode("latin-1"))
        c.endheaders()
        r = c.getresponse()
        self.assertEqual(r.status, 200)
        r.read()
        c.close()

    def raw(self, data, wait_eof=True):
        with socket.create_connection(("127.0.0.1", self.br.port), timeout=3) as s:
            if data:
                s.sendall(data)
            out = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                out += chunk
            return out

    def test_rejected_post_closes_connection_without_parsing_body(self):
        body = ("SECRET-BODY-" + TOKEN).encode()
        for auth, route, expected in (
            ("", "/api/done/x", 401),
            ("Authorization: Bearer " + TOKEN + "\r\n", "/api/done/bad%20id", 400),
            ("Authorization: Bearer " + TOKEN + "\r\n", "/api/unknown", 404),
        ):
            req = (f"POST {route} HTTP/1.1\r\nHost: x\r\n{auth}Content-Length: {len(body)}\r\n\r\n").encode() + body
            out = self.raw(req)
            self.assertTrue(out.startswith(f"HTTP/1.1 {expected} ".encode()), out)
            self.assertIn(b"Connection: close", out)
            self.assertEqual(out.count(b"HTTP/1.1 "), 1, out)
        self.assertNotIn(TOKEN, self.logs.getvalue())
        self.assertNotIn("SECRET-BODY", self.logs.getvalue())

    def test_body_validation_and_keepalive(self):
        for stats in ("非ASCII", "QQ==\nrc=1"):
            st, _, _ = self.request("POST", "/api/done/bad-stats", {"rc": 0, "stats_dmp": stats}, self.auth())
            self.assertEqual(st, 400)
        self.assertIsNone(self.br.done("bad-stats"))

        out = self.raw((f"POST /api/done/x HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {TOKEN}\r\n"
                        "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n").encode())
        self.assertTrue(out.startswith(b"HTTP/1.1 400 "), out)

        with socket.create_connection(("127.0.0.1", self.br.port), timeout=3) as s:
            s.sendall((f"POST /api/done/x HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {TOKEN}\r\n"
                       'Content-Length: 100\r\n\r\n{"rc":0}').encode())
            s.shutdown(socket.SHUT_WR)
            out = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                out += chunk
            self.assertTrue(out.startswith(b"HTTP/1.1 400 "), out)
        self.assertIsNone(self.br.done("x"))

        # Successfully consumed POST bodies and GET requests still support keep-alive.
        c = http.client.HTTPConnection("127.0.0.1", self.br.port, timeout=5)
        try:
            c.request("POST", "/api/done/ok", body='{"rc":0,"stats_dmp":"QQ=="}', headers=self.auth())
            r = c.getresponse()
            self.assertEqual(r.status, 200)
            r.read()
            c.request("GET", "/api/health", headers=self.auth())
            r = c.getresponse()
            self.assertEqual(r.status, 200)
            r.read()
        finally:
            c.close()
        out = self.raw(("GET http://[ HTTP/1.1" + "\r\n" + "Host: x\r\nAuthorization: Bearer " + TOKEN +
                        "\r\nConnection: close\r\n\r\n").encode())
        self.assertTrue(out.startswith(b"HTTP/1.1 400 "), out)

    def test_stalled_clients_time_out(self):
        self.assertEqual(self.old_timeout, 30)
        self.mod.BridgeHandler.timeout = 0.3
        requests = [
            b"",
            b"GET /api/health HTTP/1.1\r\nHost: x\r\n",
            (f"POST /api/done/stalled HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {TOKEN}\r\n"
             "Content-Length: 100\r\n\r\n{").encode(),
            (f"GET /api/health HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {TOKEN}\r\n\r\n").encode(),
        ]
        socks = []
        try:
            for data in requests:
                s = socket.create_connection(("127.0.0.1", self.br.port), timeout=3)
                socks.append(s)
                if data:
                    s.sendall(data)
            # A healthy client is served while the others are stalled.
            self.assertEqual(self.request("GET", "/api/health", headers=self.auth())[0], 200)
            for s in socks:
                try:
                    while s.recv(65536):
                        pass
                except ConnectionResetError:
                    pass
            deadline = time.time() + 3
            while time.time() < deadline:
                with self.br.srv._conn_lock:
                    if not self.br.srv._connections:
                        break
                time.sleep(0.05)
            with self.br.srv._conn_lock:
                self.assertEqual(len(self.br.srv._connections), 0)
        finally:
            for s in socks:
                s.close()
        self.assertIsNone(self.br.done("stalled"))

    def test_ipv6_bind(self):
        if not socket.has_ipv6:
            self.skipTest("IPv6 unavailable")
        try:
            br = edges.Bridge(self.mod, token=TOKEN, host="::1")
        except OSError as e:
            self.skipTest(f"IPv6 loopback unavailable: {e}")
        try:
            lines = ["job_id=v6", "cmd=" + b64("gamemd-spawn.exe -SPAWN")]
            lines += [f"{k}={b64(v)}" for k, v in edges.JOB_FILES.items()]
            br.fake.rpush("ra2ol:launch", ("\n".join(lines) + "\n").encode())
            rc, got, _ = self.poll_cmd(None, port=br.port, host="[::1]")
            self.assertEqual((rc, got), (1, b"gamemd-spawn.exe -SPAWN"))
        finally:
            br.close()

    def test_logs_and_errors_redact_secrets(self):
        self.request("GET", "/api/health?token=" + TOKEN)
        self.request("GET", "/api/launch?timeout=1&token=" + TOKEN, headers={"Authorization": "Bearer wrong-" + TOKEN})
        self.request("GET", "/api/health?x=another-private-value", headers=self.auth())
        self.raw(("GET /api/health " + TOKEN + " extra HTTP/1.1\r\n\r\n").encode())
        self.raw(("Bearer " + TOKEN + "\r\n\r\n").encode())

        def fail():
            raise RuntimeError("redis failure " + TOKEN + " Bearer external-secret")
        self.br.fake.ping = fail
        st, _, body = self.request("GET", "/api/health", headers=self.auth())
        self.assertEqual(st, 503)
        self.assertNotIn(TOKEN, json.dumps(body))
        self.assertNotIn("external-secret", json.dumps(body))

        def broken(*a, **k):
            raise RuntimeError("unexpected " + TOKEN)
        self.br.fake.rpush = broken
        with contextlib.redirect_stderr(io.StringIO()) as err:
            st, _, body = self.request("POST", "/api/done/x", {"rc": 0}, self.auth())
            self.assertEqual(st, 503)
            self.assertNotIn(TOKEN, json.dumps(body))
            original = self.mod.parse_shim_payload
            self.mod.parse_shim_payload = lambda raw: broken()
            try:
                self.br.fake.lists["ra2ol:launch"] = [b"job_id=x\n"]
                with self.assertRaises((http.client.RemoteDisconnected, ConnectionError)):
                    self.request("GET", "/api/launch?timeout=1", headers=self.auth())
            finally:
                self.mod.parse_shim_payload = original
        time.sleep(0.05)
        logs = self.logs.getvalue() + err.getvalue()
        self.assertNotIn(TOKEN, logs)
        self.assertNotIn("another-private-value", logs)
        self.assertIn("/api/health?[redacted]", logs)
        self.assertIn("401", logs)
        self.assertIn("RuntimeError", logs)


class FakeRespRedis:
    """Minimal RESP server using only the standard library."""
    def __init__(self):
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        self.conns = []
        self.drop = False
        self.silent = False
        self.queue = []
        self.stopping = False
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while not self.stopping:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            self.conns.append(c)
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    def serve(self, c):
        f = c.makefile("rb")
        try:
            while True:
                line = f.readline()
                if not line:
                    return
                n = int(line[1:])
                args = []
                for _ in range(n):
                    size = int(f.readline()[1:])
                    args.append(f.read(size))
                    f.read(2)
                cmd = args[0].decode().upper()
                if self.drop:
                    return
                if cmd == "AUTH":
                    c.sendall(b"+OK\r\n")
                elif cmd == "PING":
                    if self.silent:
                        continue
                    c.sendall(b"+PONG\r\n")
                elif cmd == "LLEN":
                    c.sendall(b":" + str(len(self.queue)).encode() + b"\r\n")
                elif cmd == "BLPOP":
                    if self.queue:
                        key, val = args[1], self.queue.pop(0)
                        c.sendall(b"*2\r\n$%d\r\n%s\r\n$%d\r\n%s\r\n" % (len(key), key, len(val), val))
                    else:
                        c.sendall(b"*-1\r\n")
                elif cmd == "RPUSH":
                    c.sendall(b":1\r\n")
                elif cmd == "EXPIRE":
                    c.sendall(b":1\r\n")
                else:
                    c.sendall(b"+OK\r\n")
        except (OSError, ValueError):
            pass
        finally:
            try:
                f.close()
            except OSError:
                pass
            c.close()

    def close_connections(self):
        for c in self.conns:
            try:
                c.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        self.conns.clear()

    def close(self):
        self.stopping = True
        self.close_connections()
        self.sock.close()


class ProcessTest(unittest.TestCase):
    def test_redis_recovery_and_sigterm(self):
        try:
            import redis  # noqa: F401
        except ImportError:
            self.skipTest("redis package not installed")
        redis_srv = FakeRespRedis()
        tmp = tempfile.mkdtemp(prefix="ra2-bridge-proc-")
        proc = None
        idle = None
        try:
            port = edges.free_port()
            logfile = os.path.join(tmp, "bridge.log")
            env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", RA2OL_API_TOKEN=TOKEN,
                       RA2OL_REDIS_PASSWORD=REDIS_PASSWORD)
            launcher = (
                "import runpy,sys; import importlib.util;"
                f"s=importlib.util.spec_from_file_location('bridge',{os.path.join(REPO, 'docker', 'http_bridge.py')!r});"
                "m=importlib.util.module_from_spec(s);s.loader.exec_module(m);"
                "m.REDIS_SOCKET_TIMEOUT=0.5;m.main()"
            )
            with open(logfile, "w+") as lf:
                proc = subprocess.Popen(
                    [sys.executable, "-c", launcher, "--port", str(port), "--redis-port", str(redis_srv.port)],
                    stdout=lf, stderr=subprocess.STDOUT, env=env)

            def health():
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                try:
                    c.request("GET", "/api/health", headers={"Authorization": "Bearer " + TOKEN})
                    r = c.getresponse()
                    r.read()
                    return r.status
                finally:
                    c.close()

            deadline = time.time() + 5
            while True:
                try:
                    self.assertEqual(health(), 200)
                    break
                except ConnectionRefusedError:
                    if time.time() > deadline:
                        raise
                    time.sleep(0.05)

            # Redis goes away -> 503; it comes back -> the next request reconnects.
            redis_srv.drop = True
            redis_srv.close_connections()
            self.assertEqual(health(), 503)
            redis_srv.drop = False
            self.assertEqual(health(), 200)

            # Redis accepts commands but never answers -> bounded 503.
            redis_srv.silent = True
            t0 = time.time()
            self.assertEqual(health(), 503)
            self.assertLess(time.time() - t0, 4)
            redis_srv.silent = False
            self.assertEqual(health(), 200)

            idle = socket.create_connection(("127.0.0.1", port), timeout=3)
            idle.sendall(b"GET /api/health HTTP/1.1\r\n")
            time.sleep(0.1)
            t0 = time.time()
            proc.send_signal(signal.SIGTERM)
            self.assertEqual(proc.wait(timeout=5), 0)
            self.assertLess(time.time() - t0, 4)
            with open(logfile) as lf:
                logs = lf.read()
            self.assertIn("listening on http://127.0.0.1:", logs)
            self.assertIn("auth=set", logs)
            self.assertNotIn(TOKEN, logs)
            self.assertNotIn(REDIS_PASSWORD, logs)
        finally:
            if idle:
                idle.close()
            if proc and proc.poll() is None:
                proc.kill()
                proc.wait()
            redis_srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    def test_proxy_error_does_not_echo_credentials(self):
        spec = edges.importlib.util.spec_from_file_location("fwd_proxy", os.path.join(REPO, "docker", "fwd_proxy.py"))
        mod = edges.importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with self.assertRaises(ValueError) as cm:
            mod.parse_proxy_url("http://user:" + TOKEN + "@")
        self.assertNotIn(TOKEN, str(cm.exception))


if __name__ == "__main__":
    unittest.main(verbosity=2)
