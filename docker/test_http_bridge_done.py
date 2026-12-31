#!/usr/bin/env python3
"""Regression test for POST /api/done/<job_id> in docker/http_bridge.py.

Runs the real bridge handler on a local port with an in-memory fake Redis, so no
Redis server or the redis package is needed. Checks:
  - "stats_dmp" (canonical) is forwarded to ra2ol:done:<job_id>
  - legacy "stats.dmp" is still forwarded, with a warning in the log
  - "stats_dmp" wins when both are present
  - empty / missing stats still returns 200 (lobby contract) but logs a warning
  - a repeated report for one job_id is acknowledged but forwarded only once
  - auth is enforced when a token is configured

usage: python3 docker/test_http_bridge_done.py
"""
import base64
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import types
import unittest
import urllib.error
import urllib.request
from contextlib import redirect_stdout
from http.server import ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))


class FakeRedis:
    def __init__(self):
        self.lists = {}
        self.expiry = {}

    def rpush(self, key, value):
        self.lists.setdefault(key, []).append(value)
        return len(self.lists[key])

    def expire(self, key, ttl):
        self.expiry[key] = ttl
        return True

    def llen(self, key):
        return len(self.lists.get(key, []))

    def blpop(self, key, timeout=1):
        lst = self.lists.get(key)
        if lst:
            return (key.encode("ascii") if isinstance(key, str) else key, lst.pop(0))
        return None

    def ping(self):
        return True


def load_bridge():
    if "redis" not in sys.modules:
        try:
            import redis  # noqa: F401
        except ImportError:
            sys.modules["redis"] = types.ModuleType("redis")
    spec = importlib.util.spec_from_file_location("http_bridge", os.path.join(HERE, "http_bridge.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


BRIDGE = load_bridge()
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class DoneFieldTest(unittest.TestCase):
    token = ""

    def setUp(self):
        self.fake = FakeRedis()
        self.srv = BRIDGE.BridgeServer(("127.0.0.1", 0), None, "ra2ol:launch", self.token)
        self.srv.get_redis = lambda: self.fake
        self.port = self.srv.server_address[1]
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()
        self.log = io.StringIO()

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.thread.join(5)

    def post(self, job, body, token=None):
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}/api/done/{job}",
                                     data=json.dumps(body).encode(), method="POST", headers=headers)
        with redirect_stdout(self.log):
            try:
                with OPENER.open(req, timeout=5) as r:
                    return r.status, json.loads(r.read())
            except urllib.error.HTTPError as e:
                return e.code, json.loads(e.read())

    def done_lines(self, job):
        items = self.fake.lists.get(f"ra2ol:done:{job}", [])
        self.assertEqual(len(items), 1, items)
        return items[0].decode("ascii").splitlines()

    def test_canonical_field(self):
        stats = base64.b64encode(b"canonical-stats").decode()
        st, resp = self.post("job-a", {"rc": 0, "stats_dmp": stats})
        self.assertEqual(st, 200)
        self.assertTrue(resp["ok"])
        self.assertEqual(self.done_lines("job-a"), ["rc=0", f"stats.dmp={stats}"])
        self.assertEqual(self.fake.expiry[f"ra2ol:done:job-a"], 600)
        self.assertNotIn("legacy", self.log.getvalue())

    def test_legacy_field_accepted_with_warning(self):
        stats = base64.b64encode(b"legacy-stats").decode()
        st, _ = self.post("job-b", {"rc": 0, "stats.dmp": stats})
        self.assertEqual(st, 200)
        self.assertEqual(self.done_lines("job-b"), ["rc=0", f"stats.dmp={stats}"])
        self.assertIn("legacy field 'stats.dmp'", self.log.getvalue())

    def test_canonical_wins_over_legacy(self):
        new = base64.b64encode(b"new").decode()
        old = base64.b64encode(b"old").decode()
        st, _ = self.post("job-c", {"rc": 0, "stats_dmp": new, "stats.dmp": old})
        self.assertEqual(st, 200)
        self.assertEqual(self.done_lines("job-c"), ["rc=0", f"stats.dmp={new}"])

    def test_empty_stats_returns_200_and_warns(self):
        for job, body in (("job-d", {"rc": 0, "stats_dmp": ""}), ("job-e", {"rc": 3})):
            st, resp = self.post(job, body)
            self.assertEqual(st, 200)
            self.assertEqual(resp["rc"], body["rc"])
            self.assertEqual(self.done_lines(job), [f"rc={body['rc']}"])
        self.assertEqual(self.log.getvalue().count("without stats.dmp content"), 2)

    def test_duplicate_report_forwarded_once(self):
        first = base64.b64encode(b"first").decode()
        st, resp = self.post("job-dup", {"rc": 0, "stats_dmp": first})
        self.assertEqual((st, resp), (200, {"ok": True, "job_id": "job-dup", "rc": 0}))
        self.assertEqual(self.done_lines("job-dup"), ["rc=0", f"stats.dmp={first}"])
        self.fake.lists["ra2ol:done:job-dup"].clear()  # the lobby shim consumed it
        st, resp = self.post("job-dup", {"rc": 7, "stats_dmp": "QQ=="})
        self.assertEqual(st, 200)
        self.assertEqual(resp, {"ok": True, "job_id": "job-dup", "rc": 0, "duplicate": True})
        self.assertEqual(self.fake.lists["ra2ol:done:job-dup"], [])
        self.assertEqual(self.log.getvalue().count("completed job_id=job-dup"), 1)
        self.assertIn("duplicate /api/done ignored job_id=job-dup", self.log.getvalue())
        st, resp = self.post("job-dup-2", {"rc": 0, "stats_dmp": first})
        self.assertEqual(st, 200)
        self.assertNotIn("duplicate", resp)
        self.done_lines("job-dup-2")

    def test_concurrent_duplicates_forwarded_once(self):
        results = []
        with redirect_stdout(self.log):
            threads = [threading.Thread(target=lambda: results.append(
                self.srv.deliver_done("job-par", b"rc=0\n", 0))) for _ in range(8)]
            for t in threads:
                t.start()
            for t in threads:
                t.join(5)
        self.assertEqual(results.count(None), 1)
        self.assertEqual(results.count(0), 7)
        self.done_lines("job-par")

    def test_retry_after_redis_failure(self):
        def broken(*a):
            raise RuntimeError("redis down")
        rpush, expire = self.fake.rpush, self.fake.expire
        self.fake.rpush = broken
        self.assertEqual(self.post("job-r1", {"rc": 0, "stats_dmp": "QQ=="})[0], 503)
        self.fake.rpush = rpush
        st, resp = self.post("job-r1", {"rc": 0, "stats_dmp": "QQ=="})
        self.assertEqual(st, 200)
        self.assertNotIn("duplicate", resp)
        self.done_lines("job-r1")
        # RPUSH succeeded but EXPIRE failed: the retry must not push again.
        self.fake.expire = broken
        self.assertEqual(self.post("job-r2", {"rc": 0, "stats_dmp": "QQ=="})[0], 503)
        self.fake.expire = expire
        st, resp = self.post("job-r2", {"rc": 0, "stats_dmp": "QQ=="})
        self.assertEqual(st, 200)
        self.assertTrue(resp.get("duplicate"))
        self.done_lines("job-r2")

    def test_bad_job_id_rejected(self):
        st, _ = self.post("bad%20id", {"rc": 0, "stats_dmp": "QQ=="})
        self.assertEqual(st, 400)


class DoneAuthTest(DoneFieldTest):
    token = "secret"

    def test_auth_required(self):
        st, _ = self.post("job-f", {"rc": 0, "stats_dmp": "QQ=="})
        self.assertEqual(st, 401)
        st, _ = self.post("job-f", {"rc": 0, "stats_dmp": "QQ=="}, token="secret")
        self.assertEqual(st, 200)


class FwdProxyAndPs1ClientTest(unittest.TestCase):
    def test_fwd_proxy_splits_multi_proxy_list_and_prefers_last_good(self):
        spec = importlib.util.spec_from_file_location("fwd_proxy", os.path.join(HERE, "fwd_proxy.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as tf:
            tf.write("# comment\nhttp://203.0.113.30:8888\n")
            pfile = tf.name
        try:
            args = types.SimpleNamespace(
                log=None,
                target="127.0.0.1:17411",
                proxy="http://198.51.100.10:8080, socks5h://198.51.100.20:1080\nhttp://203.0.113.25:3128",
                proxies=pfile,
                timeout=2.0,
            )
            fwd = mod.ProxyForwarder(args)
            got = [p["display"] for p in fwd.get_proxies()]
            self.assertEqual(got, [
                "http://198.51.100.10:8080",
                "socks5h://198.51.100.20:1080",
                "http://203.0.113.25:3128",
                "http://203.0.113.30:8888",
            ])
            fwd.preferred = "http://203.0.113.25:3128"
            got_pref = [p["display"] for p in fwd.get_proxies()]
            self.assertEqual(got_pref[0], "http://203.0.113.25:3128")
        finally:
            os.unlink(pfile)

    def test_win_client_ps1_powershell51_compat_and_wine_mode(self):
        ps1_path = os.path.abspath(os.path.join(HERE, "..", "game-client", "ra2ol_win_client.ps1"))
        with open(ps1_path, "r", encoding="utf-8") as f:
            src = f.read()
        # Strip PS comments/strings and verify no PS 6.2+/7+ numeric literal suffixes (4294967295L, 0xFFFFFFFFL, 10U)
        code_only = re.sub(r"<#.*?#>|\"(?:`.)*?\"|\"[^\"\n]*\"|'[^'\n]*'|#[^\n]*", " ", src, flags=re.S)
        self.assertIsNone(
            re.search(r"(?<![A-Za-z0-9_$-])(?:-?0x[0-9A-Fa-f]+|-?\d+)[LlUuYySs]\b", code_only),
            "PS 6.2+ integer type suffixes break Windows PowerShell 5.1",
        )

        pwsh = shutil.which("pwsh") or ("/tmp/pwsh" if os.path.isfile("/tmp/pwsh") and os.access("/tmp/pwsh", os.X_OK) else None)
        if not pwsh:
            return

        fake = FakeRedis()
        token = "ps1-test-token"
        srv = BRIDGE.BridgeServer(("127.0.0.1", 0), None, "ra2ol:launch", token)
        srv.get_redis = lambda: fake
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        tmp = tempfile.mkdtemp(prefix="ra2-ps1-test-")
        try:
            # 198.51.100.10 == uint32 3325256714 == signed int32 -969710582
            spawn_ini = (
                "[Settings]\r\nName=PlayerA\r\nPort=-1084\r\n"
                "[Tunnel]\r\nIp=-969710582\r\nPort=50000\r\n"
                "[Other1]\r\nIp=-969710582\r\nPort=-28373\r\n"
            ).encode("latin1")
            payload = "\n".join([
                "job_id=job_ps1_1",
                "cmd=" + base64.b64encode(b'"C:\\HTRA2Game\\gamemd-spawn.exe" -SPAWN').decode("ascii"),
                "spawn.ini=" + base64.b64encode(spawn_ini).decode("ascii"),
            ]) + "\n"
            fake.lists["ra2ol:launch"] = [payload.encode("ascii")]

            fake_wine = os.path.join(tmp, "fake_wine.sh")
            with open(fake_wine, "w", encoding="utf-8") as fw:
                fw.write("#!/bin/sh\nprintf 'MOCKSTATS' > \"$PWD/stats.dmp\"\nexit 0\n")
            os.chmod(fake_wine, 0o755)
            with open(os.path.join(tmp, "gamemd-spawn.exe"), "wb") as fe:
                fe.write(b"MZ")

            env = dict(os.environ, RA2OL_API_TOKEN=token, WINEDLLPATH="/opt/ra2ol/wine_shims")
            res = subprocess.run(
                [pwsh, "-NoLogo", "-NoProfile", "-File", ps1_path,
                 "-Server", f"http://127.0.0.1:{port}", "-GameDir", tmp,
                 "-WineBin", fake_wine, "-PollTimeout", "2", "-Once"],
                env=env, capture_output=True, text=True, timeout=20,
            )

            self.assertEqual(res.returncode, 0, res.stdout + "\n" + res.stderr)
            with open(os.path.join(tmp, "spawn.ini"), "r", encoding="latin1", newline="") as sf:
                rewritten = sf.read()
            self.assertIn("[Tunnel]\r\nIp=198.51.100.10\r\n", rewritten)
            self.assertIn("[Other1]\r\nIp=-969710582\r\n", rewritten)
            done = fake.lists.get("ra2ol:done:job_ps1_1", [])
            self.assertEqual(len(done), 1)
            self.assertIn("rc=0", done[0].decode("ascii"))
            self.assertIn("stats.dmp=" + base64.b64encode(b"MOCKSTATS").decode("ascii"), done[0].decode("ascii"))
        finally:
            srv.shutdown()
            srv.server_close()
            th.join(5)
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    loader = unittest.TestLoader()
    suite = unittest.TestSuite([
        loader.loadTestsFromTestCase(DoneFieldTest),
        loader.loadTestsFromName("test_auth_required", DoneAuthTest),
        loader.loadTestsFromTestCase(FwdProxyAndPs1ClientTest),
    ])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
