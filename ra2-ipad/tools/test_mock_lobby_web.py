#!/usr/bin/env python3
"""Tests for the zero-dependency Web UI in mock_lobby_harness.py."""
import base64
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
HARNESS = os.path.join(HERE, "mock_lobby_harness.py")
FIXTURE_DIR = os.path.normpath(os.path.join(HERE, "..", "fixtures"))


def free_port(kind=socket.SOCK_STREAM):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def http_req(url, method="GET", body=None, headers=None):
    hdrs = dict(headers or {})
    data = None
    if body is not None:
        if isinstance(body, (dict, list)):
            data = json.dumps(body).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
        else:
            data = body
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


def wait_health(base_url, proc, timeout=5.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            out = proc.stdout.read().decode("utf-8", "replace")
            raise RuntimeError(f"harness exited early ({proc.returncode}): {out}")
        try:
            code, _, _ = http_req(f"{base_url}/api/health")
            if code == 200:
                return
        except Exception:
            pass
        time.sleep(0.05)
    raise TimeoutError("harness did not become healthy")


class MockLobbyWebTest(unittest.TestCase):
    def _spawn(self, args):
        proc = subprocess.Popen(
            [sys.executable, HARNESS, *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        self.addCleanup(self._kill, proc)
        return proc

    @staticmethod
    def _kill(proc):
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=3)
        if proc.stdout:
            proc.stdout.close()

    def test_zero_arg_startup_and_style(self):
        """Running mock_lobby_harness.py with no CLI args starts HTTP + UDP + light flat Web UI."""
        for port, kind in ((16080, socket.SOCK_STREAM), (50000, socket.SOCK_DGRAM)):
            s = socket.socket(socket.AF_INET, kind)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                s.bind(("127.0.0.1", port))
            except OSError:
                self.skipTest(f"default port {port} in use")
            finally:
                s.close()

        proc = self._spawn([])
        base = "http://127.0.0.1:16080"
        wait_health(base, proc)

        code, hdrs, raw = http_req(f"{base}/")
        self.assertEqual(code, 200)
        self.assertIn("text/html", hdrs.get("Content-Type", ""))
        html = raw.decode("utf-8")
        self.assertIn("RA2Cloud Mock Lobby", html)
        # Zero external dependencies
        self.assertIsNone(re.search(r'<script[^>]+src=["\']https?://', html, re.I))
        self.assertIsNone(re.search(r'<link[^>]+href=["\']https?://', html, re.I))
        # Light theme, square corners, no gradients, advanced settings collapsed in <details>
        self.assertIn("border-radius: 0", html)
        self.assertNotIn("gradient(", html.lower())
        self.assertIn('<details id="advDetails">', html)
        for label in ("地图", "人数", "电脑难度", "国家", "颜色", "初始部队", "初始金钱", "游戏速度", "超级武器", "升级工具箱"):
            self.assertIn(label, html)

        code, _, raw = http_req(f"{base}/api/ui/state")
        self.assertEqual(code, 200)
        st = json.loads(raw)
        self.assertEqual(st["config"]["http_port"], 16080)
        self.assertEqual(st["config"]["udp_port"], 50000)
        self.assertTrue(st["config"]["udp_running"])
        self.assertFalse(st["config"]["has_token"])

    def test_start_match_generates_spawn_ini_and_enqueues(self):
        hport = free_port(socket.SOCK_STREAM)
        uport = free_port(socket.SOCK_DGRAM)
        with tempfile.TemporaryDirectory() as tmp:
            fake_game = os.path.join(tmp, "game")
            os.makedirs(fake_game)
            map_a = os.path.join(fake_game, "alpha.map")
            with open(map_a, "wb") as f:
                f.write(b"ALPHA-MAP-DATA")
            with open(os.path.join(fake_game, "spawner.xdp"), "wb") as f:
                f.write(b"FAKE-SPAWNER")

            proc = self._spawn([
                "--host", "127.0.0.1",
                "--http-port", str(hport),
                "--udp-port", str(uport),
                "--game-dir", fake_game,
            ])
            base = f"http://127.0.0.1:{hport}"
            wait_health(base, proc)

            code, _, raw = http_req(f"{base}/api/ui/start", "POST", {
                "map_name": map_a,
                "total_players": 4,
                "difficulty": 0,
                "side": 8,
                "color": 2,
                "unit_count": 5,
                "credits": 25000,
                "game_speed": 2,
                "superweapons": False,
                "crates": False,
            })
            self.assertEqual(code, 200)
            res = json.loads(raw)
            self.assertTrue(res["ok"])

            # Claim via /api/launch and inspect generated spawn.ini and selected map
            code, _, raw = http_req(f"{base}/api/launch?timeout=2")
            self.assertEqual(code, 200)
            job = json.loads(raw)
            self.assertEqual(job["job_id"], res["job_id"])
            self.assertEqual(base64.b64decode(job["files"]["mp.dat"]), b"ALPHA-MAP-DATA")
            ini = base64.b64decode(job["files"]["spawn.ini"]).decode("utf-8")
            for expected in (
                "AIPlayers=3",
                "Side=8",
                "Color=2",
                "UnitCount=5",
                "Credits=25000",
                "GameSpeed=2",
                "Superweapons=False",
                "Crates=False",
                "Multi2=0",
                "Multi4=0",
            ):
                self.assertIn(expected, ini)

    def test_ui_config_presets_auth_and_clear(self):
        hport = free_port(socket.SOCK_STREAM)
        uport1 = free_port(socket.SOCK_DGRAM)
        uport2 = free_port(socket.SOCK_DGRAM)
        with tempfile.TemporaryDirectory() as tmp:
            fake_game = os.path.join(tmp, "game")
            os.makedirs(fake_game)
            with open(os.path.join(fake_game, "mp.dat"), "wb") as f:
                f.write(b"FAKE-MAP")
            with open(os.path.join(fake_game, "spawner.xdp"), "wb") as f:
                f.write(b"FAKE-SPAWNER")

            proc = self._spawn([
                "--host", "127.0.0.1",
                "--http-port", str(hport),
                "--udp-port", str(uport1),
                "--game-dir", fake_game,
            ])
            base = f"http://127.0.0.1:{hport}"
            wait_health(base, proc)

            preset_path = os.path.join(FIXTURE_DIR, "spawn_2p_sample.ini")
            code, _, raw = http_req(f"{base}/api/ui/preset?path=" + urllib.parse.quote(preset_path))
            self.assertEqual(code, 200)
            self.assertIn("[Settings]", json.loads(raw)["content"])

            code, _, _ = http_req(f"{base}/api/ui/preset?path=" + urllib.parse.quote("/etc/passwd"))
            self.assertEqual(code, 403)

            code, _, raw = http_req(f"{base}/api/ui/config", "POST", {"udp_port": 0})
            self.assertEqual(code, 200)
            self.assertFalse(json.loads(raw)["config"]["udp_running"])

            code, _, raw = http_req(f"{base}/api/ui/config", "POST", {"udp_host": "127.0.0.1", "udp_port": uport2})
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(raw)["config"]["udp_port"], uport2)

            code, _, _ = http_req(f"{base}/api/enqueue", "POST", {"target": "p1", "spawn_ini": "[Settings]\nPort=1234\n"})
            self.assertEqual(code, 200)
            code, _, raw = http_req(f"{base}/api/ui/clear", "POST", {"queues": True})
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(raw)["queued_targeted"], {})

            secret = "s3cr3t-ui-token"
            code, _, raw = http_req(f"{base}/api/ui/config", "POST", {"token": secret})
            self.assertEqual(code, 200)
            self.assertNotIn(secret, raw.decode("utf-8"))
            code, _, _ = http_req(f"{base}/api/ui/state")
            self.assertEqual(code, 401)
            code, _, raw = http_req(f"{base}/api/ui/state", headers={"Authorization": f"Bearer {secret}"})
            self.assertEqual(code, 200)
            self.assertNotIn(secret, raw.decode("utf-8"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
