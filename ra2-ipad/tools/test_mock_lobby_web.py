#!/usr/bin/env python3
"""Tests for the 8-slot zero-dependency LAN lobby Web UI & Windows PS1 client."""
import base64
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
HARNESS = os.path.join(HERE, "mock_lobby_harness.py")
WIN_PS1 = os.path.join(HERE, "ra2ol_win_client.ps1")
FIXTURE_DIR = os.path.normpath(os.path.join(HERE, "..", "fixtures"))


def free_port(kind=socket.SOCK_STREAM):
    with socket.socket(socket.AF_INET, kind) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def http_req(url, method="GET", body=None, headers=None, timeout=10):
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
        with urllib.request.urlopen(req, timeout=timeout) as resp:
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

    def test_zero_arg_startup_and_8slot_style(self):
        """Zero-arg startup serves pure light, square-cornered, no-gradient 8-slot Web UI."""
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
        self.assertIn("RA2Cloud 局域网大厅", html)
        self.assertIsNone(re.search(r'<script[^>]+src=["\']https?://', html, re.I))
        self.assertIsNone(re.search(r'<link[^>]+href=["\']https?://', html, re.I))
        self.assertIn("border-radius: 0", html)
        self.assertNotIn("gradient(", html.lower())
        self.assertIn('<details id="advDetails">', html)
        for label in (
            "房间槽位（1 ~ 8）", "地图", "初始部队", "初始金钱", "游戏速度",
            "超级武器", "升级工具箱", "开始游戏", "ra2ol_win_client.ps1",
        ):
            self.assertIn(label, html)

        code, _, raw = http_req(f"{base}/api/ui/state")
        self.assertEqual(code, 200)
        st = json.loads(raw)
        self.assertEqual(st["config"]["http_port"], 16080)
        self.assertEqual(st["config"]["udp_port"], 50000)
        self.assertTrue(st["config"]["udp_running"])
        self.assertFalse(st["config"]["has_token"])
        self.assertNotEqual(st["config"]["detected_lan_ip"], "127.0.0.1")
        self.assertIsInstance(st["config"]["detected_lan_ips"], list)
        self.assertIn('id="fTunnelIpSelect"', html)
        self.assertIn("1 - 默认 (62.5fps)", html)

    def test_multi_client_online_and_8slot_1p_2p_3p_protocol(self):
        """Online iPad (no target) + Windows (targeted) clients get paired spawn.ini delivered."""
        hport = free_port(socket.SOCK_STREAM)
        uport = free_port(socket.SOCK_DGRAM)
        with tempfile.TemporaryDirectory() as tmp:
            fake_game = os.path.join(tmp, "game")
            os.makedirs(fake_game)
            map_a = os.path.join(fake_game, "alpha.map")
            with open(map_a, "wb") as f:
                f.write(b"ALPHA-MAP-DATA" * 8)
            with open(os.path.join(fake_game, "spawner.xdp"), "wb") as f:
                f.write(b"FAKE-SPAWNER" * 8)

            proc = self._spawn([
                "--host", "127.0.0.1",
                "--http-port", str(hport),
                "--udp-port", str(uport),
                "--game-dir", fake_game,
            ])
            base = f"http://127.0.0.1:{hport}"
            wait_health(base, proc)

            # 1. Start two concurrent long-pollers:
            #    - Existing iPad client (NO target param!)
            #    - Windows PS1 client (?target=win-PC1-a1b2&name=WinPC1)
            results = {}
            def poll_worker(key, url):
                results[key] = http_req(url, timeout=10)

            t_ipad = threading.Thread(target=poll_worker, args=("ipad", f"{base}/api/launch?timeout=6"))
            t_win = threading.Thread(target=poll_worker, args=("win", f"{base}/api/launch?target=win-PC1-a1b2&name=WinPC1&timeout=6"))
            t_ipad.start()
            t_win.start()

            # Wait until both clients show up online in /api/ui/state
            clients = []
            for _ in range(40):
                code, _, raw = http_req(f"{base}/api/ui/state")
                self.assertEqual(code, 200)
                clients = json.loads(raw)["clients"]
                if len([c for c in clients if c["online"]]) >= 2:
                    break
                time.sleep(0.05)

            online_ids = {c["client_id"]: c for c in clients if c["online"]}
            self.assertIn("ipad@127.0.0.1", online_ids)
            self.assertIn("win-PC1-a1b2", online_ids)
            self.assertEqual(online_ids["ipad@127.0.0.1"]["kind"], "ipad")
            self.assertEqual(online_ids["win-PC1-a1b2"]["kind"], "windows")
            self.assertEqual(online_ids["win-PC1-a1b2"]["name"], "WinPC1")
            # Sequential player_ids assigned (P1, P2)
            self.assertEqual({c["player_id"] for c in online_ids.values()}, {"P1", "P2"})

            # Validation errors: 1P + 0 AI (<2 total), duplicate client, missing tunnel_ip
            code, _, _ = http_req(f"{base}/api/ui/start", "POST", {
                "map_name": map_a,
                "slots": [{"kind": "human", "client_id": "win-PC1-a1b2", "side": 1, "color": 1}],
            })
            self.assertEqual(code, 400)
            code, _, _ = http_req(f"{base}/api/ui/start", "POST", {
                "slots": [
                    {"kind": "human", "client_id": "win-PC1-a1b2", "side": 1, "color": 1},
                    {"kind": "human", "client_id": "win-PC1-a1b2", "side": 8, "color": 2},
                ],
                "tunnel_ip": "192.168.1.50",
            })
            self.assertEqual(code, 400)

            code, _, _ = http_req(f"{base}/api/ui/start", "POST", {
                "slots": [
                    {"kind": "human", "client_id": "ipad@127.0.0.1", "side": 1, "color": 1},
                    {"kind": "human", "client_id": "win-PC1-a1b2", "side": 8, "color": 2},
                ],
                "tunnel_ip": "",
            })
            self.assertEqual(code, 400)

            # 2. Start 2P + 2 AI match with teams and fixed spawn positions
            code, _, raw = http_req(f"{base}/api/ui/start", "POST", {
                "map_name": map_a,
                "slots": [
                    {"kind": "human", "client_id": "ipad@127.0.0.1", "name": "iPadHost", "side": 1, "color": 1, "pos": "0", "team": 1},
                    {"kind": "human", "client_id": "win-PC1-a1b2", "name": "WinPC1", "side": 8, "color": 2, "pos": "4", "team": 2},
                    {"kind": "ai", "difficulty": 2, "side": 3, "color": 3, "pos": "1", "team": 1},
                    {"kind": "ai", "difficulty": 0, "side": 7, "color": 4, "pos": "5", "team": 2},
                ],
                "unit_count": 7,
                "credits": 15000,
                "game_speed": 2,
                "superweapons": True,
                "crates": False,
                "tunnel_ip": "192.168.1.50",
                "tunnel_port": uport,
            })
            self.assertEqual(code, 200)
            res2 = json.loads(raw)
            self.assertEqual(res2["player_count"], 2)
            self.assertEqual(res2["ai_count"], 2)
            seed, gid = res2["seed"], res2["game_id"]

            t_ipad.join(timeout=8)
            t_win.join(timeout=8)
            self.assertEqual(results["ipad"][0], 200)
            self.assertEqual(results["win"][0], 200)

            ipad_job = json.loads(results["ipad"][2])
            win_job = json.loads(results["win"][2])
            self.assertEqual(base64.b64decode(ipad_job["files"]["mp.dat"]), b"ALPHA-MAP-DATA" * 8)
            self.assertEqual(base64.b64decode(win_job["files"]["mp.dat"]), b"ALPHA-MAP-DATA" * 8)
            ipad_ini = base64.b64decode(ipad_job["files"]["spawn.ini"]).decode("utf-8")
            win_ini = base64.b64decode(win_job["files"]["spawn.ini"]).decode("utf-8")

            # Shared fields identical across both copies
            for shared in (
                "Scenario=mp.dat", "PlayerCount=2", "AIPlayers=2",
                f"Seed={seed}", f"GameID={gid}",
                "UnitCount=7", "Credits=15000", "GameSpeed=2",
                "Superweapons=True", "Crates=False",
                "[HouseHandicaps]\r\nMulti3=2\r\nMulti4=0",
                "[HouseCountries]\r\nMulti3=3\r\nMulti4=7",
                "[HouseColors]\r\nMulti3=3\r\nMulti4=4",
            ):
                self.assertIn(shared, ipad_ini)
                self.assertIn(shared, win_ini)
            # iPad keeps the dotted [Tunnel] Ip; Windows (kind windows) gets big-endian uint32 for Binkw64
            self.assertIn(f"[Tunnel]\r\nIp=192.168.1.50\r\nPort={uport}", ipad_ini)
            self.assertIn(f"[Tunnel]\r\nIp=3232235826\r\nPort={uport}", win_ini)

            # Swapped local/other ports, names, spawn positions, and team alliances
            self.assertIn("Name=iPadHost\r\n", ipad_ini)
            self.assertIn("Port=28581\r\n", ipad_ini)
            self.assertIn("[Other1]\r\nName=WinPC1\r\nSide=8\r\nIsSpectator=False\r\nColor=2\r\nIp=0.0.0.0\r\nPort=28582", ipad_ini)
            self.assertIn("[SpawnLocations]\r\nMulti1=0\r\nMulti2=4\r\nMulti3=1\r\nMulti4=5", ipad_ini)
            self.assertIn("[Multi1_Alliances]\r\nHouseAllyOne=2", ipad_ini)
            self.assertIn("[Multi2_Alliances]\r\nHouseAllyOne=3", ipad_ini)

            self.assertIn("Name=WinPC1\r\n", win_ini)
            self.assertIn("Port=28582\r\n", win_ini)
            self.assertIn("[Other1]\r\nName=iPadHost\r\nSide=1\r\nIsSpectator=False\r\nColor=1\r\nIp=0.0.0.0\r\nPort=28581", win_ini)
            self.assertIn("[SpawnLocations]\r\nMulti1=4\r\nMulti2=0\r\nMulti3=1\r\nMulti4=5", win_ini)
            self.assertIn("[Multi1_Alliances]\r\nHouseAllyOne=3", win_ini)
            self.assertIn("[Multi2_Alliances]\r\nHouseAllyOne=2", win_ini)

            # Download endpoint works for each dispatched job
            code, hdrs, raw = http_req(f"{base}{res2['jobs'][1]['download_url']}")
            self.assertEqual(code, 200)
            self.assertIn('filename="spawn.ini"', hdrs.get("Content-Disposition", ""))
            self.assertEqual(raw.decode("utf-8"), win_ini)

            # 3. 1P vs 3 AI (skirmish mode: no [Tunnel], no [Other1])
            code, _, raw = http_req(f"{base}/api/ui/start", "POST", {
                "map_name": map_a,
                "slots": [
                    {"kind": "human", "client_id": "__default__", "name": "Solo", "side": 1, "color": 1},
                    {"kind": "ai", "difficulty": 2, "side": 2, "color": 2},
                    {"kind": "ai", "difficulty": 1, "side": 8, "color": 3},
                    {"kind": "ai", "difficulty": 0, "side": 10, "color": 4},
                ],
                "game_speed": 2,
            })
            self.assertEqual(code, 200)
            res1 = json.loads(raw)
            self.assertEqual(len(res1["jobs"]), 1)
            ini1 = res1["jobs"][0]["spawn_ini"]
            self.assertIn("PlayerCount=1\r\n", ini1)
            self.assertIn("AIPlayers=3\r\n", ini1)
            self.assertNotIn("[Tunnel]", ini1)
            self.assertNotIn("[Other1]", ini1)
            self.assertIn("[HouseHandicaps]\r\nMulti2=2\r\nMulti3=1\r\nMulti4=0", ini1)
            # Clear default queue
            http_req(f"{base}/api/ui/clear", "POST", {"queues": True})

            # 4. 3P LAN (verifies [Other1] + [Other2] and 28581/28582/28583)
            code, _, raw = http_req(f"{base}/api/ui/start", "POST", {
                "map_name": map_a,
                "slots": [
                    {"kind": "human", "client_id": "p1", "name": "A", "side": 1, "color": 1},
                    {"kind": "human", "client_id": "p2", "name": "B", "side": 2, "color": 2},
                    {"kind": "human", "client_id": "p3", "name": "C", "side": 8, "color": 3},
                ],
                "tunnel_ip": "192.168.1.50",
                "tunnel_port": uport,
            })
            self.assertEqual(code, 200)
            res3 = json.loads(raw)
            self.assertEqual([j["port"] for j in res3["jobs"]], [28581, 28582, 28583])
            for j in res3["jobs"]:
                self.assertIn("PlayerCount=3\r\n", j["spawn_ini"])
                self.assertIn("[Other1]", j["spawn_ini"])
                self.assertIn("GameSpeed=1\r\n", j["spawn_ini"])
                self.assertIn("[Other2]", j["spawn_ini"])
            import importlib.util
            spec = importlib.util.spec_from_file_location("mlh_unit", HARNESS)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            _, s_lan, _ = mod._score_lan_candidate("192.168.1.50", "en0")
            _, s_vpn, _ = mod._score_lan_candidate("100.64.0.10", "utun3")
            _, s_fake, _ = mod._score_lan_candidate("198.18.0.1", "utun4")
            self.assertFalse(mod._score_lan_candidate("127.0.0.1", "lo")[0])
            self.assertFalse(mod._score_lan_candidate("169.254.10.2", "en0")[0])
            self.assertGreater(s_lan, s_vpn)
            self.assertGreater(s_vpn, s_fake)
            relay = mod.UDPTunnelRelay.__new__(mod.UDPTunnelRelay)
            relay.clients = {28581: ("192.168.1.42", 54321)}
            relay.stale_mappings_cleared = 0
            self.assertEqual(relay._drop_stale_target(28581), ("192.168.1.42", 54321))

    def test_ui_config_presets_auth_and_ps1_script(self):
        """Server config, preset safety, auth, and Windows PowerShell client static checks."""
        self.assertTrue(os.path.isfile(WIN_PS1))
        with open(WIN_PS1, "r", encoding="utf-8") as f:
            ps1 = f.read()
        for token in (
            "[string]$Server", "/api/launch?target=", "/api/done/",
            "stats_dmp", "FromBase64String", "gamemd-spawn.exe", "Start-Process",
            "Invoke-WebRequest -UseBasicParsing",
        ):
            self.assertIn(token, ps1)
        self.assertNotIn("Import-Module", ps1)
        self.assertEqual(ps1.count("{"), ps1.count("}"))
        self.assertEqual(ps1.count("("), ps1.count(")"))

        hport = free_port(socket.SOCK_STREAM)
        uport1 = free_port(socket.SOCK_DGRAM)
        uport2 = free_port(socket.SOCK_DGRAM)
        with tempfile.TemporaryDirectory() as tmp:
            fake_game = os.path.join(tmp, "game")
            os.makedirs(fake_game)
            with open(os.path.join(fake_game, "mp.dat"), "wb") as f:
                f.write(b"FAKE-MAP" * 10)
            with open(os.path.join(fake_game, "spawner.xdp"), "wb") as f:
                f.write(b"FAKE-SPAWNER" * 8)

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

            secret = "s3cr3t-ui-token"
            code, _, raw = http_req(f"{base}/api/ui/config", "POST", {"token": secret})
            self.assertEqual(code, 200)
            self.assertNotIn(secret, raw.decode("utf-8"))
            code, _, _ = http_req(f"{base}/api/ui/state")
            self.assertEqual(code, 401)
            code, _, raw = http_req(f"{base}/api/ui/state", headers={"Authorization": f"Bearer {secret}"})
            self.assertEqual(code, 200)
            self.assertNotIn(secret, raw.decode("utf-8"))

    def test_direct_mode_and_relay_diagnostics(self):
        """LAN direct mode writes peer IPs without [Tunnel]; UI exposes live relay stats."""
        import importlib.util
        spec = importlib.util.spec_from_file_location("mlh_direct", HARNESS)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        base_slots = [
            {"kind": "human", "client_id": "ipad@192.168.1.57", "name": "iPad", "side": 1, "color": 1,
             "lan_ip": "192.168.1.57"},
            {"kind": "human", "client_id": "win-PC", "name": "Win", "side": 6, "color": 5,
             "lan_ip": "192.168.1.37"},
        ]
        entries, _, _, nh, _ = mod.build_room_spawn_inis({
            "slots": base_slots, "network_mode": "direct", "tunnel_ip": ""})
        self.assertEqual(nh, 2)
        a, b = entries[0]["spawn_ini"], entries[1]["spawn_ini"]
        self.assertNotIn("[Tunnel]", a)
        self.assertNotIn("[Tunnel]", b)
        self.assertIn("[Other1]\r\nName=Win\r\n", a)
        self.assertIn("Ip=192.168.1.37\r\nPort=28582", a)
        self.assertIn("Ip=192.168.1.57\r\nPort=28581", b)
        self.assertIn("Port=28581\r\n", a.split("[Other1]")[0])
        self.assertTrue(a.endswith("\r\n"))
        tun, _, _, _, _ = mod.build_room_spawn_inis({
            "slots": base_slots, "tunnel_ip": "192.168.1.190", "tunnel_port": 50000})
        self.assertIn("[Tunnel]\r\nIp=192.168.1.190\r\nPort=50000", tun[0]["spawn_ini"])
        self.assertIn("Ip=0.0.0.0\r\nPort=28582", tun[0]["spawn_ini"])
        bad = [dict(base_slots[0]), dict(base_slots[1], lan_ip="")]
        with self.assertRaises(ValueError):
            mod.build_room_spawn_inis({"slots": bad, "network_mode": "direct"})

        with tempfile.TemporaryDirectory() as tmp:
            fake_game = os.path.join(tmp, "game")
            os.makedirs(fake_game)
            with open(os.path.join(fake_game, "mp.dat"), "wb") as f:
                f.write(b"FAKE-MAP" * 10)
            with open(os.path.join(fake_game, "spawner.xdp"), "wb") as f:
                f.write(b"FAKE-SPAWNER" * 8)
            hport = free_port()
            proc = self._spawn([
                "--host", "127.0.0.1", "--http-port", str(hport), "--udp-host", "127.0.0.1",
                "--udp-port", str(free_port(socket.SOCK_DGRAM)), "--fixture-dir", os.path.join(tmp, "fx"),
                "--game-dir", fake_game,
            ])
            try:
                base = f"http://127.0.0.1:{hport}"
                wait_health(base, proc)
                code, _, html = http_req(f"{base}/")
                self.assertEqual(code, 200)
                html = html.decode("utf-8")
                self.assertIn('id="relayPanel"', html)
                self.assertIn('id="fNetMode"', html)
                self.assertLess(html.index('id="relayPanel"'), html.index('<details id="advDetails">'))
                code, _, raw = http_req(f"{base}/api/ui/state")
                st = json.loads(raw)
                self.assertIn("udp_sources", st["health"])
                self.assertIsNone(st["last_match"])
            finally:
                proc.terminate()
                proc.wait(timeout=5)


    def test_windows_binkw64_tunnel_ip_uint32(self):
        """Windows clients get [Tunnel] Ip= as big-endian decimal uint32; iPad keeps dotted quad."""
        with tempfile.TemporaryDirectory() as tmp:
            fake_game = os.path.join(tmp, "game")
            os.makedirs(fake_game)
            with open(os.path.join(fake_game, "mp.dat"), "wb") as f:
                f.write(b"FAKE-MAP" * 10)
            with open(os.path.join(fake_game, "spawner.xdp"), "wb") as f:
                f.write(b"FAKE-SPAWNER" * 8)
            hport = free_port()
            proc = self._spawn([
                "--host", "127.0.0.1", "--http-port", str(hport), "--udp-host", "127.0.0.1",
                "--udp-port", str(free_port(socket.SOCK_DGRAM)), "--fixture-dir", os.path.join(tmp, "fx"),
                "--game-dir", fake_game,
            ])
            base = f"http://127.0.0.1:{hport}"
            wait_health(base, proc)
            ps_ua = {"User-Agent": "Mozilla/5.0 (Windows NT 10.0) WindowsPowerShell/5.1.19041.1"}
            cases = [
                ("tunnel", "target=win-PC-a1&name=WinA&timeout=6", ps_ua,
                 "target=pc2&name=WinB&timeout=6&platform=win"),
            ]
            for mode in ("tunnel", "direct"):
                results = {}

                def poll(key, query, headers):
                    results[key] = http_req(f"{base}/api/launch?{query}", headers=headers, timeout=15)

                threads = [
                    threading.Thread(target=poll, args=("ipad", "timeout=6", None)),
                    threading.Thread(target=poll, args=("winua", "target=win-PC-a1&name=WinA&timeout=6", ps_ua)),
                    threading.Thread(target=poll, args=("winplat", "target=pc2&name=WinB&timeout=6&platform=win", None)),
                ]
                for t in threads:
                    t.start()
                time.sleep(0.8)
                st = json.loads(http_req(f"{base}/api/ui/state")[2])
                ipad = [c["client_id"] for c in st["clients"] if c["kind"] == "ipad"][0]
                slots = [
                    {"kind": "human", "client_id": "win-PC-a1", "name": "WinA", "side": 1, "color": 1},
                    {"kind": "human", "client_id": "pc2", "name": "WinB", "side": 2, "color": 2},
                    {"kind": "human", "client_id": ipad, "name": "iPadX", "side": 6, "color": 5},
                ]
                code, _, raw = http_req(f"{base}/api/ui/start", "POST", {
                    "slots": slots, "network_mode": mode,
                    "tunnel_ip": "192.168.1.190", "tunnel_port": 50000,
                })
                self.assertEqual(code, 200, raw)
                for t in threads:
                    t.join(timeout=15)
                inis = {}
                for key, (c, _, body) in results.items():
                    self.assertEqual(c, 200, key)
                    inis[key] = base64.b64decode(json.loads(body)["files"]["spawn.ini"]).decode("utf-8")
                if mode == "tunnel":
                    for key in ("winua", "winplat"):
                        self.assertIn("[Tunnel]\r\nIp=3232235966\r\nPort=50000", inis[key])
                        self.assertIn("Ip=0.0.0.0\r\n", inis[key])
                        self.assertNotIn("Ip=192.168.1.190", inis[key])
                    self.assertIn("[Tunnel]\r\nIp=192.168.1.190\r\nPort=50000", inis["ipad"])
                    self.assertIn("Ip=0.0.0.0\r\n", inis["ipad"])
                    self.assertNotIn("3232235966", inis["ipad"])
                    lm = json.loads(http_req(f"{base}/api/ui/state")[2])["last_match"]
                    fmts = {p["name"]: (p["tunnel"], p["tunnel_ip_format"]) for p in lm["players"]}
                    self.assertEqual(fmts["WinA"], ("3232235966:50000", "uint32"))
                    self.assertEqual(fmts["iPadX"], ("192.168.1.190:50000", "dotted"))
                else:
                    for key, ini in inis.items():
                        self.assertNotIn("[Tunnel]", ini, key)
                        self.assertNotIn("3232235966", ini, key)
                        self.assertIn("Ip=127.0.0.1\r\n", ini, key)


if __name__ == "__main__":
    unittest.main(verbosity=2)
