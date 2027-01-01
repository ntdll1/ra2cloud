#!/usr/bin/env python3
"""Tests for the 8-slot zero-dependency LAN lobby Web UI & Windows PS1 client."""
import base64
import json
import os
import re
import shutil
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
REPO = os.path.dirname(HERE)
HARNESS = os.path.join(HERE, "lan_lobby.py")
WIN_PS1 = os.path.join(REPO, "game-client", "ra2ol_win_client.ps1")
FIXTURE_DIR = os.path.join(REPO, "aot", "fixtures")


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
        self.assertIn("<title>RA2 LAN Lobby</title>", html)
        self.assertIn("<h1>RA2 LAN Lobby</h1>", html)
        self.assertIsNone(re.search(r'<script[^>]+src=["\']https?://', html, re.I))
        self.assertIsNone(re.search(r'<link[^>]+href=["\']https?://', html, re.I))
        self.assertIn("border-radius: 0", html)
        self.assertNotIn("gradient(", html.lower())
        self.assertIn('<details id="advDetails">', html)
        for label in (
            "Room Slots (1-8)", "Map", "Starting Units", "Starting Credits", "Game Settings",
            "Superweapons", "Crates", "Start Match", "Clear Queue", "game-client/ra2ol_win_client.ps1",
            "python3 lobby/lan_lobby.py",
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
        self.assertIn("1 - Default (62.5 fps)", html)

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
                "network_mode": "tunnel",
                "tunnel_ip": "192.168.1.50",
            })
            self.assertEqual(code, 400)

            code, _, _ = http_req(f"{base}/api/ui/start", "POST", {
                "slots": [
                    {"kind": "human", "client_id": "ipad@127.0.0.1", "side": 1, "color": 1},
                    {"kind": "human", "client_id": "win-PC1-a1b2", "side": 8, "color": 2},
                ],
                "network_mode": "tunnel",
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
                "network_mode": "tunnel",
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

            # Swapped local/other ports & names, while Multi1..Multi4 spawn positions & alliances stay identical!
            self.assertIn("Name=iPadHost\r\n", ipad_ini)
            self.assertIn("Port=28581\r\n", ipad_ini)
            self.assertIn("[Other1]\r\nName=WinPC1\r\nSide=8\r\nIsSpectator=False\r\nColor=2\r\nIp=0.0.0.0\r\nPort=28582", ipad_ini)
            self.assertIn("[SpawnLocations]\r\nMulti1=0\r\nMulti2=4\r\nMulti3=1\r\nMulti4=5", ipad_ini)
            self.assertIn("[Multi1_Alliances]\r\nHouseAllyOne=2", ipad_ini)
            self.assertIn("[Multi2_Alliances]\r\nHouseAllyOne=3", ipad_ini)

            self.assertIn("Name=WinPC1\r\n", win_ini)
            self.assertIn("Port=28582\r\n", win_ini)
            self.assertIn("[Other1]\r\nName=iPadHost\r\nSide=1\r\nIsSpectator=False\r\nColor=1\r\nIp=0.0.0.0\r\nPort=28581", win_ini)
            self.assertIn("[SpawnLocations]\r\nMulti1=0\r\nMulti2=4\r\nMulti3=1\r\nMulti4=5", win_ini)
            self.assertIn("[Multi1_Alliances]\r\nHouseAllyOne=2", win_ini)
            self.assertIn("[Multi2_Alliances]\r\nHouseAllyOne=3", win_ini)

            # spawn.ini is delivered to clients; there is no separate download endpoint.
            for job in res2["jobs"]:
                self.assertNotIn("download_url", job)
            job_id = res2["jobs"][1]["job_id"]
            code, _, _ = http_req(f"{base}/api/ui/download/{job_id}/spawn.ini")
            self.assertEqual(code, 404)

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
                "network_mode": "tunnel",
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
            "slots": base_slots, "network_mode": "tunnel", "tunnel_ip": "192.168.1.190", "tunnel_port": 50000})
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
                relay = html.split('<details id="relayDetails">', 1)[1].split("</details>", 1)[0]
                self.assertIn('id="relayPanel"', relay)
                self.assertIn('id="fNetMode"', relay)
                advanced = html.split('<details id="advDetails">', 1)[1].split("</details>", 1)[0]
                self.assertNotIn('id="relayPanel"', advanced)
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


FRONTEND_TEST_JS = r'''
const fs = require("fs");
const vm = require("vm");
const assert = require("assert");
const input = JSON.parse(fs.readFileSync(0, "utf8"));

function makePage(initialClients, storage) {
  storage = storage || new Map();
  const elements = {};
  let state = JSON.parse(JSON.stringify(input.state));
  const client = (id, online = true) => ({
    client_id: id, player_id: id, name: id, ip: "192.168.1.20", kind: "windows",
    online: online, last_seen_ago: online ? 0 : 60
  });
  state.clients = initialClients.map(id => client(id));
  let submitted = null;

  class Element {
    set id(v) { this._id = v; elements[v] = this; }
  get id() { return this._id; }
  constructor(tag) {
      this.tagName = tag; this.children = []; this.value = ""; this.checked = false;
      this.textContent = ""; this.disabled = false; this._html = ""; this.attrs = {};
      this.className = ""; this.style = {}; this.placeholder = "";
    }
    appendChild(c) { this.children.push(c); return c; }
    get options() {
      const out = [];
      const walk = e => { for (const c of e.children) { if (c.tagName === "option") out.push(c); else walk(c); } };
      walk(this); return out;
    }
    set innerHTML(v) { this._html = v; this.children = []; }
    get innerHTML() { return this._html; }
    setAttribute(k, v) { this.attrs[k] = String(v); }
    getAttribute(k) { return this.attrs[k]; }
    querySelectorAll() { return this.children.filter(c => c.tagName === "input"); }
  }
  const get = id => elements[id] || (elements[id] = new Element("div"));
  for (const m of input.html.matchAll(/<input\b[^>]*\bid="([^"]+)"[^>]*>/g)) {
    const id = m[1];
    const tag = m[0];
    const value = /\bvalue="([^"]*)"/.exec(tag);
    get(id).value = value ? value[1] : "";
    get(id).checked = /\bchecked\b/.test(tag);
  }
  const modeSelect = input.html.match(/<select id="fNetMode"[^>]*>([\s\S]*?)<\/select>/)[1];
  const selectedMode = modeSelect.match(/<option value="([^"]+)" selected>/);
  get("fNetMode").value = selectedMode ? selectedMode[1] : "";

  const context = {
    console, Set, Map, Array, Object, String, Number, JSON, Error, parseInt,
    document: { getElementById: get, createElement: tag => new Element(tag) },
    sessionStorage: {
      getItem: k => storage.has(k) ? storage.get(k) : null,
      setItem: (k, v) => storage.set(k, String(v))
    },
    setInterval: () => 0,
    fetch: async (path, opts) => {
      if (path === "/api/ui/start") {
        submitted = JSON.parse(opts.body);
        return { ok: true, text: async () => JSON.stringify({jobs: [], seed: 1}) };
      }
      return { ok: true, text: async () => JSON.stringify(state) };
    }
  };
  vm.createContext(context);
  const script = input.html.match(/<script>([\s\S]*?)<\/script>/)[1];
  vm.runInContext(script, context);
  const flush = () => new Promise(resolve => setImmediate(resolve));
  return {
    get, storage, flush, context,
    roles: () => Array.from({length: 8}, (_, i) => get("slotRole_" + i).value),
    set(i, value) { const e = get("slotRole_" + i); e.value = value; e.onchange(); },
    async poll(ids, offline = []) {
      state.clients = ids.map(id => client(id)).concat(offline.map(id => client(id, false)));
      await vm.runInContext("refreshState()", context);
      await flush();
    },
    async start() {
      await vm.runInContext("startMatch()", context);
      assert(submitted, "startMatch did not submit: " + get("startMsg").textContent);
      return submitted;
    },
    run(code) { return vm.runInContext(code, context); }
  };
}

(async () => {
  // Initial load: all already-online players are filled, skipping default AI slots.
  const initial = makePage(["A", "B", "A"]);
  await initial.flush();
  assert.deepStrictEqual(initial.roles(), [
    "client:A", "client:B", "empty", "empty", "empty", "empty", "empty", "ai:2"
  ]);
  assert.strictEqual(initial.get("fShortGame").checked, true);
  const defaults = await initial.start();
  assert.strictEqual(defaults.settings.ShortGame, true);
  assert.deepStrictEqual(defaults.slots[defaults.slots.length - 1], {
    slot: 8, side: 7, color: 7, pos: "", team: 0, kind: "ai", difficulty: 2
  });

  // With nobody online, slots 1-7 are empty and only slot 8 contains an Easy AI.
  const p = makePage([]);
  await p.flush();
  assert.deepStrictEqual(p.roles().slice(0, 7), Array(7).fill("empty"));
  assert.strictEqual(p.roles()[7], "ai:2");
  assert.strictEqual(JSON.stringify(p.run("collectSlots()").map(s => [s.slot, s.kind, s.difficulty])),
                     JSON.stringify([[8, "ai", 2]]));
  await p.poll([]);
  assert.deepStrictEqual(p.roles().slice(0, 7), Array(7).fill("empty"));
  assert.strictEqual(p.roles()[7], "ai:2");

  const pair = makePage([]);
  await pair.flush();
  await pair.poll(["First", "Second"]);
  assert.deepStrictEqual(pair.roles(), [
    "client:First", "client:Second", "empty", "empty", "empty", "empty", "empty", "ai:2"
  ]);

  await p.poll(["A"]);
  assert.strictEqual(p.roles()[0], "client:A");

  // Manually reserved empty slot and manually configured AI slot must not be overwritten.
  p.set(1, "empty");
  p.set(2, "empty");
  p.set(3, "ai:0");
  await p.poll(["A", "B"], ["Offline"]);
  assert.deepStrictEqual(p.roles(), [
    "client:A", "empty", "empty", "ai:0", "client:B", "empty", "empty", "ai:2"
  ]);

  // Removing A dismisses it for the session, including after offline/online transitions.
  p.set(0, "empty");
  await p.poll(["A", "B"]);
  await p.poll(["B"], ["A"]);
  await p.poll(["A", "B", "C"]);
  assert(!p.roles().includes("client:A"));
  assert.strictEqual(p.roles()[0], "empty");
  assert.strictEqual(p.roles()[5], "client:C");

  // Replacing B also dismisses B.
  p.set(4, "ai:1");
  await p.poll(["A", "B", "C"]);
  assert(!p.roles().includes("client:B"));

  // Manual placement is respected and never duplicated.
  p.set(6, "client:D");
  p.set(3, "client:E");
  await p.poll(["A", "B", "C", "D", "E"]);
  for (const id of ["C", "D", "E"]) {
    assert.strictEqual(p.roles().filter(r => r === "client:" + id).length, 1);
  }

  // Changing a player's attributes protects that slot without dismissing the player.
  p.get("slotSide_5").value = "8";
  p.get("slotSide_5").onchange();
  await p.poll(["A", "C", "D", "E"]);
  assert.strictEqual(p.roles()[5], "client:C");
  assert.strictEqual(p.get("slotSide_5").value, "8");

  // User can clear slot 8; polling must not restore the default AI.
  p.set(7, "empty");
  p.set(7, "ai:0");
  p.set(7, "empty");
  await p.poll(["A", "C", "D", "E", "F"]);
  assert.strictEqual(p.roles()[7], "empty");
  p.run("initDefaultSlot8()");
  assert.strictEqual(p.roles()[7], "empty");

  // Dismissals survive a reload in the same browser session.
  const reloaded = makePage(["A", "B", "C"], p.storage);
  await reloaded.flush();
  assert.deepStrictEqual(reloaded.roles(), [
    "client:C", "empty", "empty", "empty", "empty", "empty", "empty", "ai:2"
  ]);

  // A player can still be added back manually after dismissal.
  reloaded.set(3, "client:A");
  await reloaded.poll(["A", "B", "C"]);
  assert.strictEqual(reloaded.roles().filter(r => r === "client:A").length, 1);

  // When the room is full, pending players are added once a later slot is available.
  const full = makePage(["1", "2", "3", "4", "5", "6", "7", "8"]);
  await full.flush();
  assert.deepStrictEqual(full.roles().slice(0, 7), ["1", "2", "3", "4", "5", "6", "7"].map(id => "client:" + id));
  assert.strictEqual(full.roles().filter(r => r.startsWith("client:")).length, 7);
  assert.strictEqual(full.roles()[7], "ai:2");

  const boxes = initial.run("MATCH_RULES");
  for (const [, id] of boxes) initial.get(id).checked = !initial.get(id).checked;
  initial.get("fSw").checked = false;
  initial.get("fCrates").checked = false;
  const toggled = await initial.start();

  // Rendered English labels and dynamic status values.
  const english = makePage(["Alice"]);
  await english.flush();
  const roleLabels = english.get("slotRole_0").options.map(o => o.textContent);
  for (const label of ["Easy AI", "Normal AI", "Hard AI"]) assert(roleLabels.includes(label), label);
  if (english.get("clientTable").children.length) {
    assert(english.get("clientTable").children[0].innerHTML.includes("<td>Windows</td>"));
    assert(english.get("clientTable").children[0].innerHTML.includes("Online"));
  } else {
    assert.fail("Expected a client row");
  }
  const rendered = JSON.parse(JSON.stringify(input.state));
  rendered.clients = [{client_id: "offline", player_id: "P1", name: "Bob", ip: "192.168.1.20",
                        kind: "ipad", online: false, last_seen_ago: 5}];
  rendered.results = {
    a: {rc: 0, stats_len: 12, ok: true},
    b: {rc: 1, stats_len: 0, ok: false, reason: "missing_or_empty_stats"}
  };
  english.context.__state = rendered;
  english.run("renderState(__state)");
  assert(english.get("clientTable").children[0].innerHTML.includes("Offline for 5 s"));
  assert(english.get("clientTable").children[0].innerHTML.includes("<td>iPad</td>"));
  const done = english.get("doneTable").children.map(c => c.innerHTML).join("");
  assert(done.includes("Success"));
  assert(done.includes("Failed: missing or empty stats"));

  process.stdout.write(JSON.stringify({
    defaults, toggled,
    game_dir: initial.get("cfgGameDir").value,
    fixture_dir: initial.get("cfgFixtureDir").value,
    fixture_placeholder: initial.get("cfgFixtureDir").placeholder
  }));
})().catch(e => { console.error(e.stack || e); process.exit(1); });
'''

ROOM_RULE_FIXTURE = {
    # key: (frontend id, default value, toggled value)
    "ShortGame": ("fShortGame", b"True", b"False"),
    "MCVRedeploy": ("fMCVRedeploy", b"True", b"False"),
    "BuildOffAlly": ("fBuildOffAlly", b"True", b"False"),
    "MultiEngineer": ("fMultiEngineer", b"False", b"True"),
    "BridgeDestroy": ("fBridgeDestroy", b"True", b"False"),
    "AlliesAllowed": ("fAlliesAllowed", b"True", b"False"),
    "FogOfWar": ("fFogOfWar", b"No", b"Yes"),
    "Ra2Mode": ("fRa2Mode", b"False", b"True"),
    "Bases": ("fBases", b"Yes", b"No"),
    "AttackNeutralUnits": ("fAttackNeutralUnits", b"Yes", b"No"),
    "DisableChat": ("fDisableChat", b"False", b"True"),
}


class MockLobbyPolishTest(unittest.TestCase):
    _kill = staticmethod(MockLobbyWebTest._kill)

    def setUp(self):
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp_obj.cleanup)
        self.tmp = self.tmp_obj.name

    def start_server(self, extra=()):
        port = free_port()
        env = dict(os.environ)
        env.pop("RA2_GAME_DIR", None)
        env.pop("RA2_MAP", None)
        proc = subprocess.Popen(
            [sys.executable, HARNESS, "--host", "127.0.0.1",
             "--http-port", str(port), "--udp-port", "0", *extra],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env, cwd=self.tmp,
        )
        self.addCleanup(self._kill, proc)
        base = f"http://127.0.0.1:{port}"
        wait_health(base, proc)
        return base

    def request_json(self, base, path, body=None, expected=200):
        code, _, raw = http_req(base + path, "POST" if body is not None else "GET", body)
        self.assertEqual(code, expected, raw)
        return json.loads(raw)

    def module(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("mlh_polish", HARNESS)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def make_game(self):
        game = os.path.join(self.tmp, "maps")
        os.makedirs(game, exist_ok=True)
        for name, data in (
            ("alpha.map", b"ALPHA-MAP-DATA" * 8),
            ("mp.dat", b"DEFAULT-MAP-DATA" * 8),
            ("spawner.xdp", b"FAKE-SPAWNER" * 8),
        ):
            with open(os.path.join(game, name), "wb") as f:
                f.write(data)
        return game

    def assert_rules(self, raw, toggled=False):
        settings = raw.split(b"\r\n\r\n", 1)[0]
        lines = settings.split(b"\r\n")
        for key, (_, default, changed) in ROOM_RULE_FIXTURE.items():
            expected = key.encode() + b"=" + (changed if toggled else default)
            matching = [line for line in lines if line.split(b"=", 1)[0].lower() == key.encode().lower()]
            self.assertEqual(matching, [expected])
        self.assertNotIn(b"\n", raw.replace(b"\r\n", b""))

    def test_match_settings_defaults_and_toggles_in_delivered_bytes(self):
        game = self.make_game()
        base = self.start_server(["--game-dir", game])
        targets = ["ipad-test", "win-test"]

        def launch_round(extra):
            body = {
                "map_name": os.path.join(game, "alpha.map"),
                "slots": [
                    {"kind": "human", "client_id": targets[0], "name": "One"},
                    {"kind": "human", "client_id": targets[1], "name": "Two"},
                    {"kind": "ai", "difficulty": 2},
                ],
                "network_mode": "tunnel",
                "tunnel_ip": "192.168.1.50",
            }
            body.update(extra)
            result = self.request_json(base, "/api/ui/start", body)
            delivered = []
            for target in targets:
                job = self.request_json(
                    base, "/api/launch?timeout=1&target=" + urllib.parse.quote(target))
                delivered.append(base64.b64decode(job["files"]["spawn.ini"]))
            return result, delivered

        result, delivered = launch_round({})
        for raw in delivered:
            self.assert_rules(raw)
            self.assertIn(b"Superweapons=True\r\n", raw)
            self.assertIn(b"Crates=True\r\n", raw)

        toggles = {key: changed in (b"True", b"Yes")
                   for key, (_, _, changed) in ROOM_RULE_FIXTURE.items()}
        _, delivered = launch_round({"settings": toggles, "superweapons": False, "crates": False})
        for raw in delivered:
            self.assert_rules(raw, toggled=True)
            self.assertIn(b"Superweapons=False\r\n", raw)
            self.assertIn(b"Crates=False\r\n", raw)

        # Toggling one option must leave every other option at its default.
        for key, (_, _, changed) in ROOM_RULE_FIXTURE.items():
            res = self.request_json(base, "/api/ui/start", {
                "map_name": os.path.join(game, "alpha.map"),
                "slots": [{"kind": "human", "client_id": "__default__"}, {"kind": "ai", "difficulty": 2}],
                "settings": {key: changed in (b"True", b"Yes")},
            })
            raw = res["jobs"][0]["spawn_ini"].encode("utf-8")
            for other, (_, default, other_changed) in ROOM_RULE_FIXTURE.items():
                value = other_changed if other == key else default
                self.assertIn(b"\r\n" + other.encode() + b"=" + value + b"\r\n", raw)

        for bad in ([], {"UnknownRule": True}, {"ShortGame": "False"}):
            self.request_json(base, "/api/ui/start", {
                "map_name": os.path.join(game, "alpha.map"),
                "slots": [{"kind": "human", "client_id": "__default__"}, {"kind": "ai", "difficulty": 2}],
                "settings": bad,
            }, expected=400)

        # Remaining defaults match the sample; the lobby now enables Short Game by default.
        with open(os.path.join(FIXTURE_DIR, "spawn_2p_sample.ini"), "rb") as f:
            sample = f.read()
        self.assertIn(b"ShortGame=False", sample)
        self.assert_rules(sample.replace(b"ShortGame=False", b"ShortGame=True"))

    def test_frontend_autofill_defaults_and_session_dismissals(self):
        base = self.start_server()
        code, _, raw = http_req(base + "/")
        self.assertEqual(code, 200)
        html = raw.decode("utf-8")
        for key, (fid, default, _) in ROOM_RULE_FIXTURE.items():
            m = re.search(r'<input id="' + re.escape(fid) + r'" type="checkbox"( checked)?>', html)
            self.assertIsNotNone(m, key)
            self.assertEqual(bool(m.group(1)), default in (b"True", b"Yes"), key)
        for token in (
            "function autoFillOnlinePlayers(clients)",
            "autoFillOnlinePlayers(latestClients);",
            "manuallyEditedSlots[i] = true",
            "dismissedClients.add(cid)",
            "dismissedClients.has(cid)",
            "placed.has(cid)",
            "sessionStorage.setItem(DISMISSED_STORAGE_KEY",
            "function initDefaultSlot8()",
            'role.value = "ai:2"',
        ):
            self.assertIn(token, html)
        self.assertIn("border-radius: 0", html)
        self.assertNotIn("gradient(", html.lower())

        node = shutil.which("node") or shutil.which("nodejs")
        if not node:
            self.skipTest("Node.js is unavailable for executing the frontend behavior test")
        state = self.request_json(base, "/api/ui/state")
        run = subprocess.run(
            [node, "-e", FRONTEND_TEST_JS],
            input=json.dumps({"html": html, "state": state}).encode("utf-8"),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=20,
        )
        self.assertEqual(run.returncode, 0, run.stderr.decode("utf-8", "replace"))
        out = json.loads(run.stdout)
        self.assertEqual(out["game_dir"], "")
        self.assertEqual(out["fixture_dir"], "")
        self.assertIn("Use bundled presets automatically", out["fixture_placeholder"])

        # Feed the actual frontend payloads through the backend generator.
        mod = self.module()
        for name, toggled in (("defaults", False), ("toggled", True)):
            payload = dict(out[name])
            self.assertEqual(payload["network_mode"], "direct")
            payload["tunnel_ip"] = "192.168.1.50"
            for i, slot in enumerate(payload["slots"]):
                if slot["kind"] == "human":
                    slot["lan_ip"] = f"192.168.1.{60 + i}"
            entries, _, _, _, _ = mod.build_room_spawn_inis(payload)
            for entry in entries:
                raw_ini = entry["spawn_ini"].encode("utf-8")
                self.assert_rules(raw_ini, toggled=toggled)
                value = b"False" if toggled else b"True"
                self.assertIn(b"Superweapons=" + value + b"\r\n", raw_ini)
                self.assertIn(b"Crates=" + value + b"\r\n", raw_ini)

    def test_spawn_download_removed(self):
        game = self.make_game()
        base = self.start_server(["--game-dir", game])
        _, _, raw = http_req(base + "/")
        html = raw.decode("utf-8")
        for token in ("dlList", "download_url", "/api/ui/download", "a.download", "Download"):
            self.assertNotIn(token, html)

        res = self.request_json(base, "/api/ui/start", {
            "slots": [{"kind": "human", "client_id": "__default__"}, {"kind": "ai", "difficulty": 2}],
        })
        job = res["jobs"][0]
        self.assertNotIn("download_url", job)
        self.assertIn("[Settings]", job["spawn_ini"])
        code, _, _ = http_req(f"{base}/api/ui/download/{job['job_id']}/spawn.ini")
        self.assertEqual(code, 404)

        legacy = self.request_json(base, "/api/ui/start", {"mode": "2p", "tunnel_ip": "192.168.1.50"})
        self.assertNotIn("win_download_url", legacy)
        self.assertIn("win_spawn_ini", legacy)

    def test_default_directories_and_optional_scanning(self):
        base = self.start_server()
        state = self.request_json(base, "/api/ui/state")
        cfg = state["config"]
        self.assertEqual(cfg["game_dir"], "")
        self.assertFalse(cfg["game_dir_exists"])
        self.assertEqual(cfg["fixture_dir"], FIXTURE_DIR)
        self.assertTrue(cfg["fixture_dir_exists"])
        self.assertEqual(cfg["bundled_fixture_dir"], FIXTURE_DIR)
        self.assertIn(os.path.join(FIXTURE_DIR, "spawn_2p_sample.ini"),
                      [p["path"] for p in state["presets"]])
        self.assertFalse([m for m in state["maps"] if m["label"].startswith("[game]")])

        _, _, raw = http_req(base + "/")
        html = raw.decode("utf-8")
        self.assertNotIn("/workspace/HTRA2Game", html)
        self.assertIn("Additional Map Directory (optional", html)
        self.assertIn("Preset Directory (optional", html)
        with open(HARNESS, "r", encoding="utf-8") as f:
            self.assertNotIn("/workspace/HTRA2Game", f.read())

        missing = os.path.join(self.tmp, "missing")
        missing_state = self.start_server(["--game-dir", missing])
        st = self.request_json(missing_state, "/api/ui/state")
        self.assertFalse(st["config"]["game_dir_exists"])
        self.assertFalse([m for m in st["maps"] if m["label"].startswith("[game]")])

        game = self.make_game()
        self.request_json(base, "/api/ui/config", {"game_dir": game})
        st = self.request_json(base, "/api/ui/state")
        self.assertTrue(st["config"]["game_dir_exists"])
        self.assertIn(os.path.join(game, "alpha.map"), [m["path"] for m in st["maps"]])

        custom = os.path.join(self.tmp, "custom-presets")
        os.makedirs(custom)
        shutil.copyfile(os.path.join(FIXTURE_DIR, "spawn_2p_sample.ini"),
                        os.path.join(custom, "custom.ini"))
        self.request_json(base, "/api/ui/config", {"fixture_dir": custom})
        self.assertEqual(self.request_json(base, "/api/ui/state")["config"]["fixture_dir"], custom)
        self.request_json(base, "/api/ui/config", {"game_dir": "", "fixture_dir": ""})
        st = self.request_json(base, "/api/ui/state")
        self.assertEqual(st["config"]["game_dir"], "")
        self.assertEqual(st["config"]["fixture_dir"], FIXTURE_DIR)
        self.assertFalse([m for m in st["maps"] if m["label"].startswith("[game]")])



    def test_slim_player_facing_ui_and_default_direct(self):
        from html.parser import HTMLParser

        game = self.make_game()
        base = self.start_server(["--game-dir", game, "--udp-host", "127.0.0.1"])
        code, _, raw = http_req(base + "/")
        self.assertEqual(code, 200)
        html = raw.decode("utf-8")

        self.assertIn("<title>RA2 LAN Lobby</title>", html)
        self.assertIn("<h1>RA2 LAN Lobby</h1>", html)
        self.assertIsNone(re.search(r"mock", html, re.I))
        self.assertNotIn("unmodified iPad client", html)
        self.assertIn("How to Join", html)

        # The Web status bar has no leading whitespace before its status text.
        bar = re.search(r'<div class="bar">([\s\S]*?)<div class="layout">', html).group(1)
        self.assertIsNone(re.search(r'(?:>|\n)[^\S\n]+Polling', bar))
        self.assertIsNone(re.search(r'(?:&nbsp;|\s)+Polling', html))
        self.assertIn("<span>Online players:", bar)

        # "Polling Bridge" itself is displayed by the iPad client's top-left status label.
        swift = os.path.join(REPO, "targets", "ipad", "app", "Sources", "App", "RA2GameViewController.swift")
        with open(swift, "r", encoding="utf-8") as f:
            swift_text = f.read()
        self.assertIn("self?.statusLabel.text = text.trimmingCharacters(in: .whitespacesAndNewlines)", swift_text)
        self.assertIn('statusLabel.text = "Initializing..."', swift_text)
        self.assertIsNone(re.search(r'statusLabel\.text\s*=\s*"\s+', swift_text))

        class Scan(HTMLParser):
            def __init__(self):
                super().__init__()
                self.stack = []
                self.elements = []
                self.outside_text = []

            def handle_starttag(self, tag, attrs):
                d = dict(attrs)
                inside = any(t == "details" and a.get("id") == "advDetails" for t, a in self.stack)
                self.elements.append((tag, d, inside))
                if tag not in ("meta", "input", "br", "link", "img", "hr"):
                    self.stack.append((tag, d))

            def handle_endtag(self, tag):
                if self.stack and self.stack[-1][0] == tag:
                    self.stack.pop()

            def handle_data(self, data):
                inside = any(t == "details" and a.get("id") in ("advDetails", "relayDetails") for t, a in self.stack)
                hidden = any(t in ("script", "style") for t, _ in self.stack)
                if not inside and not hidden:
                    self.outside_text.append(data)

        scan = Scan()
        scan.feed(html)
        details = [d for t, d, _ in scan.elements if t == "details" and d.get("id") == "advDetails"]
        self.assertEqual(len(details), 1)
        self.assertNotIn("open", details[0])
        for eid in ("clientTable", "cfgGameDir", "cfgFixtureDir", "cfgToken", "doneTable"):
            found = [(d, inside) for _, d, inside in scan.elements if d.get("id") == eid]
            self.assertEqual(len(found), 1, eid)
            self.assertTrue(found[0][1], eid)
        self.assertNotIn('id="fTunnelPort"', html)
        self.assertNotIn('id="stUdp"', html)
        self.assertIn('<option value="direct" selected>', html)
        outside = "".join(scan.outside_text)
        for text in ("Network Mode", "Detected LAN IP", "Save UDP Relay Settings", "UDP Relay Listening Address"):
            self.assertNotIn(text, outside)

        for text in ("Manual raw spawn.ini", 'id="rawIni"', 'id="rawTarget"',
                     'id="presetSelect"', "enqueueRaw", "loadPreset"):
            self.assertNotIn(text, html)

        # The automated enqueue endpoint remains available.
        ini = "[Settings]\r\nName=Auto\r\n"
        queued = self.request_json(base, "/api/enqueue", {"spawn_ini": ini, "target": "auto-player"})
        self.assertTrue(queued["ok"])
        self.assertRegex(queued["job_id"], r"^match-[0-9a-f]{10}$")
        delivered = self.request_json(base, "/api/launch?timeout=1&target=auto-player")
        self.assertEqual(delivered["job_id"], queued["job_id"])
        self.assertEqual(base64.b64decode(delivered["files"]["spawn.ini"]).decode("utf-8"), ini)

        # Register two players, whose source IPs are used by the default direct mode.
        for target in ("direct-a", "direct-b"):
            code, _, _ = http_req(base + f"/api/launch?timeout=0.1&target={target}")
            self.assertEqual(code, 204)
        slots = [
            {"kind": "human", "client_id": "direct-a", "name": "A"},
            {"kind": "human", "client_id": "direct-b", "name": "B"},
        ]
        default = self.request_json(base, "/api/ui/start", {"slots": slots})
        self.assertEqual(len(default["jobs"]), 2)
        for job in default["jobs"]:
            self.assertTrue(job["job_id"].startswith("match-"))
            self.assertNotIn("[Tunnel]", job["spawn_ini"])
            self.assertIn("Ip=127.0.0.1\r\n", job["spawn_ini"].split("[Other1]", 1)[1])
        self.assertEqual(self.request_json(base, "/api/ui/state")["last_match"]["network_mode"], "direct")

        tunnel = self.request_json(base, "/api/ui/start", {
            "slots": slots, "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.190", "tunnel_port": 50000,
        })
        for job in tunnel["jobs"]:
            self.assertIn("[Tunnel]\r\n", job["spawn_ini"])
        self.assertEqual(self.request_json(base, "/api/ui/state")["last_match"]["network_mode"], "tunnel")

    def test_short_game_enabled_by_default_and_can_be_disabled(self):
        mod = self.module()
        slots = [{"kind": "human", "client_id": "__default__"}, {"kind": "ai", "difficulty": 2}]
        for extra, expected in (
            ({}, "ShortGame=True"),
            ({"settings": {}}, "ShortGame=True"),
            ({"settings": None}, "ShortGame=True"),
            ({"settings": {"ShortGame": True}}, "ShortGame=True"),
            ({"settings": {"ShortGame": False}}, "ShortGame=False"),
        ):
            entries, _, _, _, _ = mod.build_room_spawn_inis(dict({"slots": slots}, **extra))
            self.assertIn("\r\n" + expected + "\r\n", entries[0]["spawn_ini"])
        self.assertIn('<label><input id="fShortGame" type="checkbox" checked> Short Game</label>',
                      mod.WEB_UI_HTML)

    def test_relay_and_advanced_settings_are_separate_collapsed_groups(self):
        from html.parser import HTMLParser

        html = self.module().WEB_UI_HTML
        parents = {}
        stack = []
        details = []

        class Parser(HTMLParser):
            def handle_starttag(self, tag, attrs):
                d = dict(attrs)
                group = [a.get("id") for t, a in stack if t == "details"]
                if tag == "details":
                    sibling = [a.get("id") or a.get("class") for a in [x[1] for x in stack]]
                    details.append((d.get("id"), d, group, sibling))
                key = d.get("id") or d.get("onclick")
                if key:
                    parents[key] = group
                if tag not in ("meta", "input", "br", "link", "img", "hr"):
                    stack.append((tag, d))

            def handle_endtag(self, tag):
                if stack and stack[-1][0] == tag:
                    stack.pop()

        Parser().feed(html)
        self.assertEqual([d[0] for d in details], ["relayDetails", "advDetails"])
        for _, attrs, nested, ancestors in details:
            self.assertNotIn("open", attrs)
            self.assertEqual(nested, [])
        self.assertEqual(details[0][3], details[1][3])
        self.assertRegex(html, r'<details id="relayDetails">\s*<summary>UDP Tunnel Relay</summary>')
        self.assertRegex(html, r'<details id="advDetails">\s*<summary>Advanced Settings</summary>')
        for key in ("networkSettings", "fNetMode", "fTunnelIpSelect", "fTunnelIp",
                    "cfgUdpHost", "cfgUdpPort", "directIpRows", "relayPanel",
                    "relaySaveActions", "saveRelayConfig()"):
            self.assertEqual(parents.get(key), ["relayDetails"], key)
        for key in ("clientTable", "cfgGameDir", "cfgFixtureDir", "cfgToken", "doneTable"):
            self.assertEqual(parents.get(key), ["advDetails"], key)
        self.assertRegex(html, r"\.relay-save-actions\s*\{[^}]*margin:\s*4px 0 12px;")
        self.assertRegex(html, r"#networkSettings #relayPanel\s*\{[^}]*margin-top:\s*12px;")
        between = html.split('id="relaySaveActions"', 1)[1].split('id="relayPanel"', 1)[0]
        self.assertIn("Save UDP Relay Settings", between)

    def test_default_fixtures_resolve_from_any_working_directory(self):
        code = (
            "import json, runpy, sys\n"
            "m = runpy.run_path(sys.argv[1])\n"
            "d = m['FIXTURE_DIR']\n"
            "print(json.dumps({'fixture_dir': d, 'presets': [p['path'] for p in m['_discover_presets'](d)]}))\n"
        )
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        env.pop("PYTHONPATH", None)
        skirmish = os.path.join(REPO, "aot", "fixtures", "skirmish")
        for cwd in ("/tmp" if os.path.isdir("/tmp") else self.tmp, self.tmp, HERE, REPO):
            with self.subTest(cwd=cwd):
                out = subprocess.run([sys.executable, "-c", code, HARNESS], cwd=cwd, env=env,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=15)
                self.assertEqual(out.returncode, 0, out.stderr)
                data = json.loads(out.stdout)
                self.assertEqual(os.path.realpath(data["fixture_dir"]), os.path.realpath(FIXTURE_DIR))
                presets = {os.path.realpath(p) for p in data["presets"]}
                for fn in os.listdir(skirmish):
                    if fn.lower().endswith(".ini"):
                        self.assertIn(os.path.realpath(os.path.join(skirmish, fn)), presets)
                self.assertIn(os.path.realpath(os.path.join(FIXTURE_DIR, "spawn_2p_sample.ini")), presets)
                helped = subprocess.run([sys.executable, HARNESS, "--help"], cwd=cwd, env=env,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=15)
                self.assertEqual(helped.returncode, 0, helped.stderr)
                self.assertIn("RA2 LAN Lobby", helped.stdout)

    def test_lobby_files_and_ui_are_english_only(self):
        cjk = re.compile("[\u3000-\u303f\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uff00-\uffef]")
        swift = os.path.join(REPO, "targets", "ipad", "app", "Sources", "App", "RA2GameViewController.swift")
        for path in (HARNESS, WIN_PS1, os.path.abspath(__file__), swift):
            with open(path, "r", encoding="utf-8") as f:
                text = f.read()
            hits = [n for n, line in enumerate(text.splitlines(), 1) if cjk.search(line)]
            self.assertEqual(hits, [], os.path.basename(path))

        base = self.start_server()
        code, _, raw = http_req(base + "/")
        self.assertEqual(code, 200)
        html = raw.decode("utf-8")
        self.assertIsNone(cjk.search(html))
        self.assertIn('<html lang="en">', html)
        for label in ("RA2 LAN Lobby", "Room Slots (1-8)", "Game Settings", "Game Rules",
                      "UDP Tunnel Relay", "Advanced Settings", "Start Match", "Clear Queue",
                      "Easy AI", "Normal AI", "Hard AI", "Short Game"):
            self.assertIn(label, html)
        error = self.request_json(base, "/api/ui/start", {
            "slots": [{"kind": "ai", "difficulty": 2}],
        }, expected=400)
        self.assertEqual(error["detail"], "At least 1 human player is required")


class BridgeRoomAndDiscoveryProtocolTest(unittest.TestCase):
    _kill = staticmethod(MockLobbyWebTest._kill)

    def setUp(self):
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp_obj.cleanup)
        self.tmp = self.tmp_obj.name
        self.game_dir = os.path.join(self.tmp, "game")
        os.makedirs(self.game_dir, exist_ok=True)
        with open(os.path.join(self.game_dir, "mp.dat"), "wb") as f:
            f.write(b"ROOM-PROTO-MAP" * 8)
        with open(os.path.join(self.game_dir, "spawner.xdp"), "wb") as f:
            f.write(b"ROOM-PROTO-SPAWNER" * 8)

    def _spawn_lobby(self, extra=()):
        hport = free_port(socket.SOCK_STREAM)
        uport = free_port(socket.SOCK_DGRAM)
        dport = free_port(socket.SOCK_DGRAM)
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        proc = subprocess.Popen(
            [
                sys.executable, HARNESS,
                "--host", "127.0.0.1",
                "--http-port", str(hport),
                "--udp-port", str(uport),
                "--discovery-port", str(dport),
                "--game-dir", self.game_dir,
                *extra,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=env,
        )
        self.addCleanup(self._kill, proc)
        base = f"http://127.0.0.1:{hport}"
        wait_health(base, proc)
        return proc, base, hport, uport, dport

    def test_udp_discovery_responder_and_occupied_port_degradation(self):
        """UDP discovery responds with RA2BRIDGE_ROOM_V1 and degrades gracefully when port is busy."""
        _, base, hport, _, dport = self._spawn_lobby([
            "--room-name", "Commander's Room",
            "--host-name", "Player1",
        ])

        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.settimeout(2.0)
            # Noise / unknown magic packets must be ignored without crashing the responder.
            s.sendto(b"not-json", ("127.0.0.1", dport))
            s.sendto(json.dumps({"magic": "WRONG_MAGIC"}).encode("utf-8"), ("127.0.0.1", dport))

            probe = json.dumps({
                "magic": "RA2BRIDGE_DISCOVER_V1",
                "client_id": "ipad-probe-1",
            }).encode("utf-8")
            s.sendto(probe, ("127.0.0.1", dport))
            raw, _ = s.recvfrom(4096)

        self.assertLessEqual(len(raw), 1400)
        beacon = json.loads(raw.decode("utf-8"))
        self.assertEqual(beacon["magic"], "RA2BRIDGE_ROOM_V1")
        self.assertEqual(beacon["protocol_version"], 1)
        self.assertEqual(beacon["adapter"], "bridge")
        self.assertTrue(beacon["room_id"].startswith("room-"))
        self.assertEqual(beacon["room_name"], "Commander's Room")
        self.assertEqual(beacon["host_name"], "Player1")
        self.assertEqual(beacon["http_port"], hport)
        self.assertFalse(beacon["use_https"])
        self.assertFalse(beacon["requires_token"])
        self.assertEqual(beacon["map_name"], "mp.dat")
        self.assertEqual(beacon["human_count"], 0)
        self.assertEqual(beacon["ai_count"], 1)
        self.assertEqual(beacon["max_slots"], 8)
        self.assertEqual(beacon["status"], "waiting")
        self.assertGreaterEqual(beacon["rev"], 1)

        # GET /api/room/info matches beacon fields + ok=True and remains public even with a token.
        code, _, info_raw = http_req(f"{base}/api/room/info")
        self.assertEqual(code, 200)
        info = json.loads(info_raw)
        self.assertTrue(info["ok"])
        for k, v in beacon.items():
            self.assertEqual(info[k], v, k)

        # Occupied discovery port must log a warning and keep HTTP bridge healthy.
        busy_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        busy_sock.bind(("127.0.0.1", 0))
        self.addCleanup(busy_sock.close)
        busy_port = busy_sock.getsockname()[1]

        hport2 = free_port(socket.SOCK_STREAM)
        proc2 = subprocess.Popen(
            [
                sys.executable, HARNESS,
                "--host", "127.0.0.1",
                "--http-port", str(hport2),
                "--udp-port", "0",
                "--discovery-port", str(busy_port),
                "--token", "room-tok-1",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        self.addCleanup(self._kill, proc2)
        base2 = f"http://127.0.0.1:{hport2}"
        wait_health(base2, proc2)

        # /api/room/info is public even when --token is set; /api/room/state requires token.
        code_info, _, info2_raw = http_req(f"{base2}/api/room/info")
        self.assertEqual(code_info, 200)
        self.assertTrue(json.loads(info2_raw)["requires_token"])
        code_unauth, _, _ = http_req(f"{base2}/api/room/state")
        self.assertEqual(code_unauth, 401)
        code_auth, _, _ = http_req(
            f"{base2}/api/room/state",
            headers={"Authorization": "Bearer room-tok-1"},
        )
        self.assertEqual(code_auth, 200)

    def test_room_slots_join_leave_default_ai_replacement_and_since_rev_wakeup(self):
        """8-slot join replaces unlocked default AI on 8th human, returns 409 on 9th, and wakes since_rev in <0.5s."""
        _, base, _, _, _ = self._spawn_lobby()

        # Join 7 interactive iPad guests into slots 1..7; slot 8 still holds default Easy AI.
        snap = None
        for i in range(1, 8):
            code, _, raw = http_req(f"{base}/api/room/join", "POST", {
                "client_id": f"ipad-g{i}",
                "name": f"Guest{i}",
                "platform": "ipad",
            })
            self.assertEqual(code, 200, raw)
            snap = json.loads(raw)
            self.assertEqual(snap["slots"][i - 1]["kind"], "human")
            self.assertEqual(snap["slots"][i - 1]["client_id"], f"ipad-g{i}")
            self.assertFalse(snap["slots"][i - 1]["ready"])
        self.assertEqual(snap["slots"][7]["kind"], "ai")
        self.assertEqual(snap["slots"][7]["difficulty"], 2)

        # 8th human replaces the unedited default AI in slot 8.
        code, _, raw = http_req(f"{base}/api/room/join", "POST", {
            "client_id": "ipad-g8",
            "name": "Guest8",
            "platform": "ipad",
        })
        self.assertEqual(code, 200, raw)
        snap8 = json.loads(raw)
        self.assertEqual(snap8["slots"][7]["kind"], "human")
        self.assertEqual(snap8["slots"][7]["client_id"], "ipad-g8")

        # 9th human gets 409 room_full.
        code9, _, raw9 = http_req(f"{base}/api/room/join", "POST", {
            "client_id": "ipad-g9",
            "name": "Guest9",
            "platform": "ipad",
        })
        self.assertEqual(code9, 409, raw9)
        self.assertEqual(json.loads(raw9)["error"], "room_full")

        # Guest 3 leaves -> slot 3 becomes empty -> Guest 9 can now join into slot 3.
        code_lv, _, _ = http_req(f"{base}/api/room/leave", "POST", {"client_id": "ipad-g3"})
        self.assertEqual(code_lv, 200)
        code9b, _, raw9b = http_req(f"{base}/api/room/join", "POST", {
            "client_id": "ipad-g9",
            "name": "Guest9",
            "platform": "ipad",
        })
        self.assertEqual(code9b, 200, raw9b)
        snap9 = json.loads(raw9b)
        self.assertEqual(snap9["slots"][2]["client_id"], "ipad-g9")

        # Sub-second long-poll wakeup on /api/room/state?since_rev=<rev>&timeout=8.
        cur_rev = snap9["rev"]
        polled = {}

        def long_poll_state():
            t0 = time.monotonic()
            c, _, body = http_req(
                f"{base}/api/room/state?client_id=ipad-g1&since_rev={cur_rev}&timeout=8",
                timeout=10,
            )
            polled["elapsed"] = time.monotonic() - t0
            polled["code"] = c
            polled["snap"] = json.loads(body)

        th = threading.Thread(target=long_poll_state)
        th.start()
        time.sleep(0.08)
        code_upd, _, raw_upd = http_req(f"{base}/api/room/update", "POST", {
            "room_name": "Updated LAN Arena",
            "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.77",
            "settings": {
                "credits": 30000,
                "unit_count": 5,
                "game_speed": 2,
                "superweapons": False,
                "rules": {"FogOfWar": True, "MultiEngineer": True},
            },
        })
        self.assertEqual(code_upd, 200, raw_upd)
        th.join(timeout=3.0)
        self.assertFalse(th.is_alive())
        self.assertEqual(polled["code"], 200)
        self.assertLess(polled["elapsed"], 0.8)
        self.assertGreater(polled["snap"]["rev"], cur_rev)
        self.assertEqual(polled["snap"]["room_name"], "Updated LAN Arena")
        self.assertEqual(polled["snap"]["network_mode"], "tunnel")
        self.assertEqual(polled["snap"]["tunnel_ip"], "192.168.1.77")
        self.assertEqual(polled["snap"]["settings"]["credits"], 30000)
        self.assertTrue(polled["snap"]["settings"]["rules"]["FogOfWar"])
        self.assertFalse(polled["snap"]["settings"]["superweapons"])

    def test_ipad_ready_gating_mixed_windows_auto_ready_launch_and_post_match_reset(self):
        """iPad interactive guest gates start until ready; headless win client auto-readies; /api/done resets room."""
        _, base, _, uport, _ = self._spawn_lobby()

        # 1. Interactive iPad guest joins (ready=False).
        code, _, raw = http_req(f"{base}/api/room/join", "POST", {
            "client_id": "ipad-guest-a",
            "name": "iPadAlpha",
            "platform": "ipad",
        })
        self.assertEqual(code, 200, raw)
        s1 = json.loads(raw)
        self.assertEqual(s1["slots"][0]["client_id"], "ipad-guest-a")
        self.assertFalse(s1["slots"][0]["ready"])

        # 2. Headless Windows client starts polling /api/launch?target=...&platform=win.
        win_claim = {}

        def win_poller():
            win_claim["resp"] = http_req(
                f"{base}/api/launch?target=win-Desk-01&name=WinDesk&platform=win&timeout=8",
                timeout=12,
            )

        t_win = threading.Thread(target=win_poller)
        t_win.start()

        # Wait for win-Desk-01 to appear auto-seated and ready=True in slot 2.
        room = None
        for _ in range(40):
            _, _, rraw = http_req(f"{base}/api/room/state?client_id=ipad-guest-a")
            room = json.loads(rraw)
            if room["slots"][1]["kind"] == "human":
                break
            time.sleep(0.05)
        self.assertEqual(room["slots"][1]["client_id"], "win-Desk-01")
        self.assertEqual(room["slots"][1]["platform"], "win")
        self.assertTrue(room["slots"][1]["ready"])

        # Configure tunnel mode on the room.
        code, _, raw = http_req(f"{base}/api/room/update", "POST", {
            "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.88",
            "settings": {"credits": 25000, "rules": {"FogOfWar": True}},
        })
        self.assertEqual(code, 200, raw)

        # 3. Starting match while iPadAlpha is unready must be gated with 409 players_not_ready.
        code_gate1, _, raw_gate1 = http_req(f"{base}/api/room/start", "POST", {})
        self.assertEqual(code_gate1, 409, raw_gate1)
        self.assertEqual(json.loads(raw_gate1)["error"], "players_not_ready")

        code_gate2, _, raw_gate2 = http_req(f"{base}/api/ui/start", "POST", {
            "slots": [
                {"slot": 1, "kind": "human", "client_id": "ipad-guest-a", "name": "iPadAlpha", "side": 1, "color": 1},
                {"slot": 2, "kind": "human", "client_id": "win-Desk-01", "name": "WinDesk", "side": 8, "color": 2},
            ],
            "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.88",
            "tunnel_port": uport,
        })
        self.assertEqual(code_gate2, 409, raw_gate2)

        # 4. iPadAlpha toggles ready=True, then blocks on /api/room/state?since_rev=... waiting for launch.
        code_rdy, _, raw_rdy = http_req(f"{base}/api/room/ready", "POST", {
            "client_id": "ipad-guest-a",
            "ready": True,
        })
        self.assertEqual(code_rdy, 200, raw_rdy)
        ready_rev = json.loads(raw_rdy)["rev"]

        ipad_state_wake = {}

        def ipad_watch():
            t0 = time.monotonic()
            c, _, b = http_req(
                f"{base}/api/room/state?client_id=ipad-guest-a&since_rev={ready_rev}&timeout=8",
                timeout=10,
            )
            ipad_state_wake["elapsed"] = time.monotonic() - t0
            ipad_state_wake["code"] = c
            ipad_state_wake["snap"] = json.loads(b)

        t_watch = threading.Thread(target=ipad_watch)
        t_watch.start()
        time.sleep(0.06)

        # 5. Host starts the match -> succeeds immediately!
        code_go, _, raw_go = http_req(f"{base}/api/room/start", "POST", {})
        self.assertEqual(code_go, 200, raw_go)
        started = json.loads(raw_go)
        self.assertEqual(started["player_count"], 2)
        self.assertEqual(started["ai_count"], 1)

        t_watch.join(timeout=3.0)
        t_win.join(timeout=5.0)
        self.assertEqual(ipad_state_wake["code"], 200)
        self.assertLess(ipad_state_wake["elapsed"], 0.8)
        self.assertEqual(ipad_state_wake["snap"]["status"], "in_game")
        self.assertTrue(ipad_state_wake["snap"]["pending_launch_for_client"])

        # Windows headless client got big-endian uint32 [Tunnel] Ip=3232235864 (192.168.1.88).
        self.assertEqual(win_claim["resp"][0], 200)
        win_job = json.loads(win_claim["resp"][2])
        win_ini = base64.b64decode(win_job["files"]["spawn.ini"]).decode("utf-8")
        self.assertIn(f"[Tunnel]\r\nIp=3232235864\r\nPort={uport}", win_ini)
        self.assertIn("Credits=25000\r\n", win_ini)
        self.assertIn("FogOfWar=Yes\r\n", win_ini)

        # iPad guest claims /api/launch?client_id=ipad-guest-a&platform=ipad -> gets dotted [Tunnel] Ip.
        c_ip, _, b_ip = http_req(f"{base}/api/launch?client_id=ipad-guest-a&platform=ipad&timeout=2")
        self.assertEqual(c_ip, 200)
        ipad_job = json.loads(b_ip)
        ipad_ini = base64.b64decode(ipad_job["files"]["spawn.ini"]).decode("utf-8")
        self.assertIn(f"[Tunnel]\r\nIp=192.168.1.88\r\nPort={uport}", ipad_ini)
        self.assertIn("Credits=25000\r\n", ipad_ini)
        self.assertIn("FogOfWar=Yes\r\n", ipad_ini)

        # Once claimed, pending_launch_for_client turns False while match is still in_game.
        _, _, mid_raw = http_req(f"{base}/api/room/state?client_id=ipad-guest-a")
        mid_snap = json.loads(mid_raw)
        self.assertFalse(mid_snap["pending_launch_for_client"])
        self.assertEqual(mid_snap["status"], "in_game")

        # 6. Post-match /api/done/<job_id> resets status="waiting" and interactive guest ready=False,
        #    while headless Windows client stays ready=True.
        fake_stats = base64.b64encode(b"STATS-OK").decode("ascii")
        c_done, _, _ = http_req(f"{base}/api/done/{ipad_job['job_id']}", "POST", {
            "rc": 0,
            "stats_dmp": fake_stats,
        })
        self.assertEqual(c_done, 200)
        _, _, after_raw = http_req(f"{base}/api/room/state?client_id=ipad-guest-a")
        after_snap = json.loads(after_raw)
        self.assertEqual(after_snap["status"], "waiting")
        self.assertFalse(after_snap["slots"][0]["ready"])
        self.assertTrue(after_snap["slots"][1]["ready"])

    def test_win_client_ps1_udp_discovery_single_and_multi_room(self):
        """ra2ol_win_client.ps1 discovers single room automatically and selects from multiple rooms."""
        pwsh = shutil.which("pwsh") or (
            "/tmp/pwsh" if os.path.isfile("/tmp/pwsh") and os.access("/tmp/pwsh", os.X_OK) else None
        )
        if not pwsh:
            self.skipTest("pwsh not installed on test host")

        _, base1, _, _, dport1 = self._spawn_lobby(["--room-name", "Alpha Room", "--host-name", "iPadHost1"])
        _, base2, _, _, dport2 = self._spawn_lobby(["--room-name", "Bravo Room", "--host-name", "iPadHost2"])

        client_dir = os.path.join(self.tmp, "win_game")
        os.makedirs(client_dir, exist_ok=True)
        fake_wine = os.path.join(client_dir, "fake_wine.sh")
        with open(fake_wine, "w", encoding="utf-8") as fw:
            fw.write("#!/bin/sh\nprintf 'DISCOVER-STATS' > \"$PWD/stats.dmp\"\nexit 0\n")
        os.chmod(fake_wine, 0o755)
        with open(os.path.join(client_dir, "gamemd-spawn.exe"), "wb") as fe:
            fe.write(b"MZ")

        # Case 1: Omitted -Server (single room discovered -> auto-connects and completes match).
        code_q1, _, q1_raw = http_req(f"{base1}/api/enqueue", "POST", {
            "target": "win-disc-1",
            "spawn_ini": "[Settings]\r\nName=WinDisc1\r\n",
        })
        self.assertEqual(code_q1, 200)
        job1_id = json.loads(q1_raw)["job_id"]

        run1 = subprocess.run(
            [
                pwsh, "-NoLogo", "-NoProfile", "-File", WIN_PS1,
                "-DiscoveryHost", "127.0.0.1",
                "-DiscoveryPort", str(dport1),
                "-DiscoveryTimeoutMs", "300",
                "-Target", "win-disc-1",
                "-Name", "WinDisc1",
                "-GameDir", client_dir,
                "-WineBin", fake_wine,
                "-PollTimeout", "2",
                "-Once",
            ],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(run1.returncode, 0, run1.stdout + "\n" + run1.stderr)
        self.assertIn("Alpha Room", run1.stdout)
        _, _, res1_raw = http_req(f"{base1}/api/results")
        self.assertTrue(json.loads(res1_raw)["results"][job1_id]["ok"])

        # Case 2: Multi-room discovery with -Discover and -RoomIndex 2 -> connects to Bravo Room.
        code_q2, _, q2_raw = http_req(f"{base2}/api/enqueue", "POST", {
            "target": "win-disc-2",
            "spawn_ini": "[Settings]\r\nName=WinDisc2\r\n",
        })
        self.assertEqual(code_q2, 200)
        job2_id = json.loads(q2_raw)["job_id"]

        run2 = subprocess.run(
            [
                pwsh, "-NoLogo", "-NoProfile", "-File", WIN_PS1,
                "-Discover",
                "-DiscoveryHost", f"127.0.0.1:{dport1},127.0.0.1:{dport2}",
                "-DiscoveryTimeoutMs", "300",
                "-RoomIndex", "2",
                "-Target", "win-disc-2",
                "-Name", "WinDisc2",
                "-GameDir", client_dir,
                "-WineBin", fake_wine,
                "-PollTimeout", "2",
                "-Once",
            ],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(run2.returncode, 0, run2.stdout + "\n" + run2.stderr)
        self.assertIn("[1] Alpha Room", run2.stdout)
        self.assertIn("[2] Bravo Room", run2.stdout)
        _, _, res2_raw = http_req(f"{base2}/api/results")
        self.assertTrue(json.loads(res2_raw)["results"][job2_id]["ok"])

        # Case 3: Multi-room discovery with reversed probe order (Bravo probed before Alpha),
        #         -Server auto, and interactive prompt stdin ("2\n") -> deterministic RoomName/Url sort.
        code_q3, _, q3_raw = http_req(f"{base2}/api/enqueue", "POST", {
            "target": "win-disc-3",
            "spawn_ini": "[Settings]\r\nName=WinDisc3\r\n",
        })
        self.assertEqual(code_q3, 200)
        job3_id = json.loads(q3_raw)["job_id"]

        run3 = subprocess.run(
            [
                pwsh, "-NoLogo", "-NoProfile", "-File", WIN_PS1,
                "-Server", "auto",
                "-DiscoveryHost", f"127.0.0.1:{dport2},127.0.0.1:{dport1}",
                "-DiscoveryTimeoutMs", "300",
                "-Target", "win-disc-3",
                "-Name", "WinDisc3",
                "-GameDir", client_dir,
                "-WineBin", fake_wine,
                "-PollTimeout", "2",
                "-Once",
            ],
            input="2\n",
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(run3.returncode, 0, run3.stdout + "\n" + run3.stderr)
        self.assertIn("[1] Alpha Room", run3.stdout)
        self.assertIn("[2] Bravo Room", run3.stdout)
        self.assertLess(run3.stdout.index("[1] Alpha Room"), run3.stdout.index("[2] Bravo Room"))
        self.assertIn("Selected room [2]: Bravo Room", run3.stdout)
        _, _, res3_raw = http_req(f"{base2}/api/results")
        self.assertTrue(json.loads(res3_raw)["results"][job3_id]["ok"])

    def test_room_map_preview_active_query_auth_and_unavailable(self):
        """GET /api/room/map-preview returns lightweight preview INI sections, 404 when absent, and enforces auth."""
        import importlib.util
        spec = importlib.util.spec_from_file_location("mlh_preview", HARNESS)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        # 1. Direct unit checks on extract_map_preview_ini (CRLF/LF, BOM, Latin-1, section filtering, rejections).
        self.assertIsNone(mod.extract_map_preview_ini(b""))
        self.assertIsNone(mod.extract_map_preview_ini(b"ROOM-PROTO-MAP" * 8))
        self.assertIsNone(mod.extract_map_preview_ini(
            b"[Header]\nWidth=60\n[Preview]\nSize=0,0,0,0\n[PreviewPack]\n1=AAAA\n"
        ))
        self.assertIsNone(mod.extract_map_preview_ini(
            b"[Preview]\nSize=0,0,116,59\n[PreviewPack]\n1= ; empty\n"
        ))

        lf_bom_sample = (
            b"\xef\xbb\xbf; map banner\n"
            b"[preview]\nSize=0,0,116,59\n\n"
            b"[IsoMapPack5]\n1=" + (b"Z" * 2048) + b"\n"
            b"[basic]\nName=Caf\xe9 Ridge\nMaxPlayer=4\n"
            b"[waypoints]\n0=85025\n1=76136\n;************ Other Settings ***********\n"
            b"[header]\nWidth=73\nHeight=69\nWaypoint1=226,55\nWaypoint2=286,106\n"
            b"[OverlayPack]\n1=BBBB\n"
            b"[PREVIEWPACK]\n1=xxIAIAaiqFCjp1Cjp1BAAUo=\n2=ABSABAAUgAQAFIAEABSABAA=\n"
        )
        extracted = mod.extract_map_preview_ini(lf_bom_sample)
        self.assertIsNotNone(extracted)
        self.assertNotIn("\n", extracted.replace("\r\n", ""))
        self.assertTrue(extracted.endswith("\r\n"))
        for wanted in (
            "[Header]\r\nWidth=73\r\nHeight=69\r\nWaypoint1=226,55\r\nWaypoint2=286,106\r\n",
            "[Basic]\r\nName=Caf\xe9 Ridge\r\nMaxPlayer=4\r\n",
            "[Waypoints]\r\n0=85025\r\n1=76136\r\n",
            "[Preview]\r\nSize=0,0,116,59\r\n",
            "[PreviewPack]\r\n1=xxIAIAaiqFCjp1Cjp1BAAUo=\r\n2=ABSABAAUgAQAFIAEABSABAA=\r\n",
        ):
            self.assertIn(wanted, extracted)
        for excluded in ("IsoMapPack5", "OverlayPack", "Other Settings", "map banner"):
            self.assertNotIn(excluded, extracted)

        official_sample = "/workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        if os.path.isfile(official_sample):
            with open(official_sample, "rb") as f:
                real_raw = f.read()
            real_prev = mod.extract_map_preview_ini(real_raw)
            self.assertIsNotNone(real_prev)
            self.assertLess(len(real_prev), len(real_raw))
            self.assertIn("[Preview]\r\nSize=0,0,160,80\r\n", real_prev)
            self.assertIn("[PreviewPack]\r\n1=", real_prev)
            self.assertNotIn("[IsoMapPack5]", real_prev)

        # 2. HTTP endpoint checks: default previewless mp.dat -> 404 preview_unavailable.
        _, base, _, _, _ = self._spawn_lobby()
        c0, _, r0 = http_req(f"{base}/api/room/map-preview")
        self.assertEqual(c0, 404, r0)
        self.assertEqual(json.loads(r0), {"ok": False, "error": "preview_unavailable"})

        # Write custom_2p.yrm (with preview), bare.map (no preview), and Maps/sub_2p.map (with preview).
        custom_path = os.path.join(self.game_dir, "custom_2p.yrm")
        with open(custom_path, "wb") as f:
            f.write(
                b"[Header]\r\nWidth=80\r\nHeight=80\r\nWaypoint1=120,40\r\nWaypoint2=220,90\r\n"
                b"[Basic]\r\nName=Custom Arena\r\nMinPlayer=2\r\nMaxPlayer=2\r\nGameMode=standard\r\n"
                b"[Map]\r\nSize=0,0,80,80\r\nLocalSize=2,4,76,72\r\n"
                b"[Waypoints]\r\n0=40030\r\n1=60070\r\n"
                b"[IsoMapPack5]\r\n1=" + (b"Q" * 4096) + b"\r\n"
                b"[Preview]\r\nSize=0,0,116,59\r\n"
                b"[PreviewPack]\r\n1=xxIAIAaiqFCjp1Cjp1BAAUoAo6d4AUABSAA=\r\n2=ABSABAAUgAQAFIAEABSABAA=\r\n"
            )
        bare_path = os.path.join(self.game_dir, "bare.map")
        with open(bare_path, "wb") as f:
            f.write(b"[Header]\r\nWidth=50\r\nHeight=50\r\n[Basic]\r\nName=NoPreview\r\n")
        sub_dir = os.path.join(self.game_dir, "Maps")
        os.makedirs(sub_dir, exist_ok=True)
        with open(os.path.join(sub_dir, "sub_2p.map"), "wb") as f:
            f.write(
                b"[Preview]\r\nSize=0,0,64,32\r\n"
                b"[PreviewPack]\r\n1=SUBMAP_PACK_DATA=\r\n"
            )

        # Host switches active room map to custom_2p.yrm -> GET /api/room/map-preview returns 200.
        cu, _, ru = http_req(f"{base}/api/room/update", "POST", {
            "settings": {"map_name": "custom_2p.yrm"},
        })
        self.assertEqual(cu, 200, ru)

        c1, _, r1 = http_req(f"{base}/api/room/map-preview")
        self.assertEqual(c1, 200, r1)
        p1 = json.loads(r1)
        self.assertTrue(p1["ok"])
        self.assertEqual(p1["map_name"], "custom_2p.yrm")
        self.assertIn("[Header]\r\n", p1["preview_ini"])
        self.assertIn("[Basic]\r\n", p1["preview_ini"])
        self.assertIn("[Waypoints]\r\n0=40030\r\n1=60070\r\n", p1["preview_ini"])
        self.assertIn("[Preview]\r\nSize=0,0,116,59\r\n", p1["preview_ini"])
        self.assertIn("[PreviewPack]\r\n1=xxIAIAaiqFCjp1Cjp1BAAUoAo6d4AUABSAA=\r\n", p1["preview_ini"])
        self.assertNotIn("[IsoMapPack5]", p1["preview_ini"])
        self.assertNotIn("[Map]", p1["preview_ini"])

        # Host switches active map to bare.map -> active preview returns 404, while ?map= queries still resolve.
        http_req(f"{base}/api/room/update", "POST", {"settings": {"map_name": "bare.map"}})
        cb, _, rb = http_req(f"{base}/api/room/map-preview")
        self.assertEqual(cb, 404, rb)
        self.assertEqual(json.loads(rb)["error"], "preview_unavailable")

        for q, expected_name, expected_size in (
            ("CUSTOM_2P.YRM", "custom_2p.yrm", "Size=0,0,116,59"),
            (custom_path, "custom_2p.yrm", "Size=0,0,116,59"),
            ("sub_2p.map", "sub_2p.map", "Size=0,0,64,32"),
            ("Maps/sub_2p.map", "sub_2p.map", "Size=0,0,64,32"),
        ):
            cq, _, rq = http_req(f"{base}/api/room/map-preview?map=" + urllib.parse.quote(q))
            self.assertEqual(cq, 200, (q, rq))
            pq = json.loads(rq)
            self.assertTrue(pq["ok"])
            self.assertEqual(pq["map_name"], expected_name)
            self.assertIn(expected_size, pq["preview_ini"])

        # Non-existent and path-traversal ?map= probes must return 404 preview_unavailable.
        for bad_q in ("missing_map.yrm", "../../etc/passwd", "/etc/passwd"):
            cbad, _, rbad = http_req(f"{base}/api/room/map-preview?map=" + urllib.parse.quote(bad_q))
            self.assertEqual(cbad, 404, (bad_q, rbad))
            self.assertEqual(json.loads(rbad), {"ok": False, "error": "preview_unavailable"})

        # 3. Bearer / X-Token auth enforcement when a server token is configured.
        ctok, _, _ = http_req(f"{base}/api/ui/config", "POST", {"token": "preview-tok-1"})
        self.assertEqual(ctok, 200)
        cunauth, _, _ = http_req(f"{base}/api/room/map-preview?map=custom_2p.yrm")
        self.assertEqual(cunauth, 401)
        cbearer, _, rbearer = http_req(
            f"{base}/api/room/map-preview?map=custom_2p.yrm",
            headers={"Authorization": "Bearer preview-tok-1"},
        )
        self.assertEqual(cbearer, 200, rbearer)
        self.assertEqual(json.loads(rbearer)["map_name"], "custom_2p.yrm")
        cx, _, rx = http_req(
            f"{base}/api/room/map-preview?map=custom_2p.yrm",
            headers={"X-Token": "preview-tok-1"},
        )
        self.assertEqual(cx, 200, rx)

    def test_deterministic_spawn_locations_color_sort_and_random_omission(self):
        """Verifies Assign_Houses Color-ascending Multi1..Multi8 mapping, random omission, and validation."""
        import importlib.util
        spec = importlib.util.spec_from_file_location("mlh_spawn_contract", HARNESS)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        # 1. BOSS log repro: Host fixed at pos "0" (Position 1), Guest left random ("") -> Multi2 MUST be omitted!
        repro_entries, _, _, _, _ = mod.build_room_spawn_inis({
            "slots": [
                {"kind": "human", "client_id": "host", "name": "Commander", "side": 1, "color": 1, "pos": "0"},
                {"kind": "human", "client_id": "guest", "name": "HEAVENSEA3E6E", "side": 8, "color": 2, "pos": ""},
            ],
            "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.50",
            "tunnel_port": 50000,
        })
        for ent in repro_entries:
            ini = ent["spawn_ini"]
            self.assertIn("[SpawnLocations]\r\nMulti1=0\r\n\r\n[Tunnel]", ini)
            self.assertNotIn("Multi2=", ini)
            self.assertNotIn("=-1\r\n", ini)

        # 2. Reversed human colors + interleaved AI + mixed fixed/random positions + teams:
        #    Slot 1 Human (Host, color=6, pos="3", team=1)
        #    Slot 2 AI    (Hard, side=3, color=1, pos="",  team=2)
        #    Slot 3 Human (Guest, color=2, pos="0", team=1)
        #    Slot 4 AI    (Easy, side=7, color=4, pos="5", team=2)
        #    Expected ordered_houses:
        #      Multi1 (0): Guest (color=2, pos="0", team=1)
        #      Multi2 (1): Host  (color=6, pos="3", team=1)
        #      Multi3 (2): AI 1  (color=1, pos="",  team=2 -> omitted in [SpawnLocations])
        #      Multi4 (3): AI 2  (color=4, pos="5", team=2)
        mixed_entries, _, _, nh, nai = mod.build_room_spawn_inis({
            "slots": [
                {"kind": "human", "client_id": "h1", "name": "HostC6", "side": 1, "color": 6, "pos": "3", "team": 1},
                {"kind": "ai", "difficulty": 0, "side": 3, "color": 1, "pos": "", "team": 2},
                {"kind": "human", "client_id": "h2", "name": "GuestC2", "side": 8, "color": 2, "pos": "0", "team": 1},
                {"kind": "ai", "difficulty": 2, "side": 7, "color": 4, "pos": "5", "team": 2},
            ],
            "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.50",
            "tunnel_port": 50000,
        })
        self.assertEqual((nh, nai), (2, 2))
        host_ini = mixed_entries[0]["spawn_ini"]
        guest_ini = mixed_entries[1]["spawn_ini"]
        expected_tail = (
            "[HouseHandicaps]\r\nMulti3=0\r\nMulti4=2\r\n\r\n"
            "[HouseCountries]\r\nMulti3=3\r\nMulti4=7\r\n\r\n"
            "[HouseColors]\r\nMulti3=1\r\nMulti4=4\r\n\r\n"
            "[Multi1_Alliances]\r\nHouseAllyOne=1\r\n\r\n"
            "[Multi2_Alliances]\r\nHouseAllyOne=0\r\n\r\n"
            "[Multi3_Alliances]\r\nHouseAllyOne=3\r\n\r\n"
            "[Multi4_Alliances]\r\nHouseAllyOne=2\r\n\r\n"
            "[SpawnLocations]\r\nMulti1=0\r\nMulti2=3\r\nMulti4=5\r\n\r\n"
            "[Tunnel]\r\nIp=192.168.1.50\r\nPort=50000\r\n"
        )
        self.assertTrue(host_ini.endswith(expected_tail), host_ini)
        self.assertTrue(guest_ini.endswith(expected_tail), guest_ini)
        self.assertNotIn("Multi3=", host_ini.split("[SpawnLocations]", 1)[1])

        # 3. All-random positions -> [SpawnLocations] omitted entirely, zero empty MultiX= lines.
        rand_entries, _, _, _, _ = mod.build_room_spawn_inis({
            "slots": [
                {"kind": "human", "client_id": "h1", "name": "H1", "side": 1, "color": 4, "pos": ""},
                {"kind": "human", "client_id": "h2", "name": "H2", "side": 8, "color": 1, "pos": "random"},
                {"kind": "ai", "difficulty": 1, "side": 2, "color": 3, "pos": -1},
            ],
            "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.50",
            "tunnel_port": 50000,
        })
        for ent in rand_entries:
            self.assertNotIn("[SpawnLocations]", ent["spawn_ini"])
            self.assertIsNone(re.search(r"^Multi\d+=\s*$", ent["spawn_ini"], re.M))

        # 4. Duplicate human colors are deterministically deduplicated in room slot order across all peers.
        dup_color_entries, _, _, _, _ = mod.build_room_spawn_inis({
            "slots": [
                {"kind": "human", "client_id": "h1", "name": "First", "side": 1, "color": 2, "pos": "1"},
                {"kind": "human", "client_id": "h2", "name": "Second", "side": 8, "color": 2, "pos": "4"},
                {"kind": "ai", "difficulty": 1, "side": 3, "color": 0, "pos": ""},
            ],
            "network_mode": "tunnel",
            "tunnel_ip": "192.168.1.50",
            "tunnel_port": 50000,
        })
        # Slot 1 keeps Color=2; Slot 2 gets lowest unused non-AI color (1), so Multi1=Second (pos=4), Multi2=First (pos=1).
        self.assertIn("Color=2\r\n", dup_color_entries[0]["spawn_ini"].split("[Other1]", 1)[0])
        self.assertIn("Color=1\r\n", dup_color_entries[0]["spawn_ini"].split("[Other1]", 1)[1])
        self.assertIn("Color=1\r\n", dup_color_entries[1]["spawn_ini"].split("[Other1]", 1)[0])
        self.assertIn("Color=2\r\n", dup_color_entries[1]["spawn_ini"].split("[Other1]", 1)[1])
        for ent in dup_color_entries:
            self.assertIn("[SpawnLocations]\r\nMulti1=4\r\nMulti2=1\r\n", ent["spawn_ini"])

        # 5. Duplicate explicit start positions and out-of-range positions must raise ValueError (HTTP 400).
        with self.assertRaises(ValueError):
            mod.build_room_spawn_inis({
                "slots": [
                    {"kind": "human", "client_id": "h1", "name": "H1", "side": 1, "color": 1, "pos": "2"},
                    {"kind": "human", "client_id": "h2", "name": "H2", "side": 8, "color": 3, "pos": "2"},
                ],
                "network_mode": "tunnel",
                "tunnel_ip": "192.168.1.50",
                "tunnel_port": 50000,
            })
        with self.assertRaises(ValueError):
            mod.build_room_spawn_inis({
                "slots": [
                    {"kind": "human", "client_id": "h1", "name": "H1", "side": 1, "color": 1, "pos": "8"},
                    {"kind": "ai", "difficulty": 1, "side": 2, "color": 2, "pos": ""},
                ],
            })

        # 6. Legacy skirmish / 2p builders also never emit empty MultiX= lines.
        sk_ini = mod.build_skirmish_spawn_ini({"total_players": 4})
        self.assertNotIn("[SpawnLocations]", sk_ini)
        self.assertIsNone(re.search(r"^Multi\d+=\s*$", sk_ini, re.M))
        p1_2p, p2_2p, _, _ = mod.build_2p_spawn_inis({
            "tunnel_ip": "192.168.1.50", "color": 5, "p2_color": 2, "p1_pos": "0", "p2_pos": "3",
        })
        self.assertIn("[SpawnLocations]\nMulti1=3\nMulti2=0\n", p1_2p)
        self.assertIn("[SpawnLocations]\nMulti1=3\nMulti2=0\n", p2_2p)


if __name__ == "__main__":
    unittest.main(verbosity=2)
