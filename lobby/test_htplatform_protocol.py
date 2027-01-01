#!/usr/bin/env python3
"""Comprehensive offline regression suite for native HTPlatform wire protocol."""

from __future__ import annotations

import hashlib
import json
import os
import queue
import re
import socket
import struct
import subprocess
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import htplatform_mock_server as ht


def http_json(url: str, method: str = "GET", body: dict | None = None, timeout: float = 5.0):
    data = None
    headers = {}
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read().decode("utf-8"))


def http_bytes(url: str, timeout: float = 5.0) -> tuple[int, bytes]:
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()


class MockHTWireClient:
    """Test TCP client driving HP-Socket framed NetBag / NetBagReturn packets."""

    def __init__(self, host: str, port: int, timeout: float = 5.0):
        self.host = host
        self.port = port
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.uid: int = 0
        self.token: str = ""
        self._inbox: queue.Queue[dict | None] = queue.Queue()
        self._closed = False
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()

    def _read_loop(self) -> None:
        decoder = ht.HPSocketFrameStreamDecoder()
        try:
            while not self._closed:
                chunk = self.sock.recv(16384)
                if not chunk:
                    break
                for raw_frame in decoder.feed(chunk):
                    self._inbox.put(ht.decode_netbag_return(raw_frame))
        except Exception:
            pass
        finally:
            self._inbox.put(None)

    def send_bag(
        self,
        mtype: int,
        any_type: str,
        any_payload: bytes,
        *,
        clientver: str = ht.DEFAULT_CLIENT_VER,
    ) -> None:
        raw = ht.encode_netbag(
            mtype,
            any_type,
            any_payload,
            uid=self.uid,
            token=self.token,
            clientver=clientver,
        )
        self.sock.sendall(ht.pack_hpsocket_frame(raw))

    def wait_for(self, mtype: int, timeout: float = 4.0, predicate=None) -> dict:
        deadline = time.monotonic() + timeout
        stashed: list[dict] = []
        try:
            while time.monotonic() < deadline:
                rem = max(0.05, deadline - time.monotonic())
                try:
                    pkt = self._inbox.get(timeout=rem)
                except queue.Empty:
                    break
                if pkt is None:
                    break
                if pkt["mtype"] == mtype and (predicate is None or predicate(pkt)):
                    return pkt
                stashed.append(pkt)
        finally:
            for item in stashed:
                self._inbox.put(item)
        raise TimeoutError(f"Timed out waiting for NetBagReturn mtype={mtype}")

    def drain_mtype(self, mtype: int, quiet_sec: float = 0.08) -> list[dict]:
        matched: list[dict] = []
        stashed: list[dict] = []
        try:
            while True:
                try:
                    pkt = self._inbox.get(timeout=quiet_sec)
                except queue.Empty:
                    break
                if pkt is None:
                    break
                if pkt["mtype"] == mtype:
                    matched.append(pkt)
                else:
                    stashed.append(pkt)
        finally:
            for item in stashed:
                self._inbox.put(item)
        return matched

    def login(self, username: str, password: str, verifycode: str = "") -> tuple[dict, dict]:
        self.send_bag(
            ht.MTYPE_C2G_LOGIN,
            "c2g_Login",
            ht.encode_c2g_login(username, password, verifycode=verifycode),
        )
        outer = self.wait_for(ht.MTYPE_G2C_LOGIN_RETURN)
        inner = ht.decode_g2c_login_return(outer["any_bytes"])
        if inner["loginres"] == ht.LOGIN_RES_SUCCESS:
            self.uid = inner["uid"]
            self.token = inner["token"]
        return outer, inner

    def close(self) -> None:
        self._closed = True
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


class HTPlatformWireAndMockServerTest(unittest.TestCase):
    def _make_cluster(self, **kwargs) -> ht.HTPlatformMockCluster:
        cluster = ht.HTPlatformMockCluster(**kwargs)
        self.addCleanup(cluster.close)
        return cluster

    def _connect(self, host: str, port: int) -> MockHTWireClient:
        cli = MockHTWireClient(host, port)
        self.addCleanup(cli.close)
        return cli

    def test_source_hygiene_ascii_only_and_zero_secrets(self):
        """Mock and test sources in lobby/ stay pure-ASCII and free of real credentials."""
        cjk_re = re.compile("[\u3000-\u303f\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uff00-\uffef]")
        forbidden_parts = [
            "g" + r"ua[12]\b",
            "m" + r"aj1a\b",
            "xox" + r"[baprs]-",
            "gh" + r"p_",
            "github_" + r"pat_",
            "/" + "workspace/HTRA2Game",
        ]
        secret_re = re.compile("(" + "|".join(forbidden_parts) + ")", re.IGNORECASE)
        for fname in ("htplatform_mock_server.py", "test_htplatform_protocol.py"):
            fpath = os.path.join(HERE, fname)
            with open(fpath, "r", encoding="utf-8") as f:
                content = f.read()
            cjk_lines = [idx for idx, line in enumerate(content.splitlines(), 1) if cjk_re.search(line)]
            self.assertEqual(cjk_lines, [], f"Raw CJK characters in {fname}: {cjk_lines}")
            self.assertIsNone(secret_re.search(content), f"Forbidden token in {fname}")

    def test_hpsocket_framing_fragmentation_coalescing_and_bounds(self):
        """4-byte LE HP-Socket Pack framing handles fragmentation, coalescing, and header guards."""
        p1 = ht.encode_netbag(ht.MTYPE_C2G_NOTIFY_MESSAGE, "c2g_NotifyMessage", ht.encode_c2g_notify_message(0))
        p2 = ht.encode_netbag(ht.MTYPE_C2G_STATUS_CHANGED, "c2g_StatusChanged", ht.encode_c2g_status_changed(3))
        p3 = ht.encode_netbag_return(ht.MTYPE_G2C_GENERIC_RETURN, "g2c_genericreturn_class", ht.encode_g2c_generic_return(0, "OK"))

        coalesced = ht.pack_hpsocket_frame(p1) + ht.pack_hpsocket_frame(p2) + ht.pack_hpsocket_frame(p3)
        dec_fast = ht.HPSocketFrameStreamDecoder()
        self.assertEqual(dec_fast.feed(coalesced), [p1, p2, p3])

        # 1-byte drip feed TCP stream reassembly
        dec_drip = ht.HPSocketFrameStreamDecoder()
        out: list[bytes] = []
        for idx in range(len(coalesced)):
            out.extend(dec_drip.feed(coalesced[idx : idx + 1]))
        self.assertEqual(out, [p1, p2, p3])

        # Bounds & flag guards
        with self.assertRaises(ValueError):
            ht.pack_hpsocket_frame(b"")
        with self.assertRaises(ValueError):
            ht.pack_hpsocket_frame(b"x" * (ht.HP_MAX_PACK_SIZE + 1))

        # Non-zero top-10 PackHeaderFlag bits must be rejected
        bad_flag_hdr = struct.pack("<I", (1 << 22) | 8) + (b"\x00" * 8)
        with self.assertRaises(ValueError):
            ht.HPSocketFrameStreamDecoder().feed(bad_flag_hdr)

    def test_protobuf_wire_roundtrip_gb18030_and_unpacked_repeated_compat(self):
        """Protobuf codec round-trips GB18030 text, UTF-8 DynamicData, negative int32s, and unpacked arrays."""
        cn_room = "\u9e3f\u56fe\u51b0\u5929\u5bf9\u6218 #8801"
        cn_map = "\u51b0\u5929\u96ea\u5730 [8]"
        cn_nick = "\u6307\u6325\u5b98\u4e00\u53f7"

        # Verify wire bytes are actually GB18030/GBK (2 bytes per common CJK char), not 3-byte UTF-8
        gb_raw = ht.encode_gb("\u51b0\u5929")
        self.assertEqual(len(gb_raw), 4)
        self.assertEqual(ht.decode_gb(gb_raw), "\u51b0\u5929")

        # RoomInfo with negative int32 fields (location = -1, occupied = -1)
        ri_raw = ht.encode_r2g_roominfo({
            "roomid": 20055,
            "fakeroomid": 85055,
            "roomname": cn_room,
            "map": "a" * 40,
            "mapname": cn_map,
            "params": ht.DEFAULT_PARAMS_29,
            "isInit": True,
            "isPublic": True,
            "mapmaxplayers": 8,
            "players": [
                {"uid": 10001, "nick": cn_nick, "location": -1, "occupied": 1, "isready": 1, "recentGameID": [91, 92]},
                {"uid": 0, "nick": "", "location": -1, "occupied": -1, "isready": 0},
            ],
        })
        ri_dec = ht.decode_r2g_roominfo(ri_raw)
        self.assertEqual(ri_dec["roomname"], cn_room)
        self.assertEqual(ri_dec["mapname"], cn_map)
        self.assertEqual(ri_dec["players"][0]["nick"], cn_nick)
        self.assertEqual(ri_dec["players"][0]["location"], -1)
        self.assertEqual(ri_dec["players"][0]["recentGameID"], [91, 92])
        self.assertEqual(ri_dec["players"][1]["occupied"], -1)
        self.assertEqual(ri_dec["params"], ht.DEFAULT_PARAMS_29)

        # Compatibility with non-packed repeated int32 (wire_type=0 per element)
        unpacked_params = b"".join(
            ht.pb_field_varint(4, v, emit_default=True) for v in [1, 0, 1, 1, -1, 10000]
        )
        cr_dec = ht.decode_c2g_create_room(
            ht.pb_field_bytes(1, ht.encode_gb(cn_room)) + unpacked_params
        )
        self.assertEqual(cr_dec["params"], [1, 0, 1, 1, -1, 10000])

        # UTF-8 DynamicData inside LoginReturn + negative extra (-1) in NetBagReturn
        lr_raw = ht.encode_g2c_login_return({
            "loginres": ht.LOGIN_RES_SUCCESS,
            "uid": 10001,
            "token": "tok-abc",
            "nick": cn_nick,
            "DynamicData": {
                "VoiceIP": "127.0.0.1",
                "VoicePort": 9987,
                "DownHead": "http://127.0.0.1/avatars/",
                "JSON": b'{"ok":true}',
            },
        })
        ret_dec = ht.decode_netbag_return(
            ht.encode_netbag_return(ht.MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", lr_raw, extra=-1)
        )
        self.assertEqual(ret_dec["extra"], -1)
        self.assertEqual(ret_dec["any_type"], "g2c_LoginReturn")
        lr_dec = ht.decode_g2c_login_return(ret_dec["any_bytes"])
        self.assertEqual(lr_dec["DynamicData"]["DownHead"], "http://127.0.0.1/avatars/")
        self.assertEqual(lr_dec["DynamicData"]["JSON"], b'{"ok":true}')

    def test_login_errors_verify_qr_first_nickname_and_key21_reconnect(self):
        """Covers pre-login UpdateData, auth errors, QR ticket flow, first-login nick, and key=21 re-bind."""
        cluster = self._make_cluster(seed_massive_rooms=10)
        cli = self._connect(cluster.host, cluster.primary_tcp_port)

        # 1. Unsolicited connect greeting UpdateData (mtype=306) + explicit mtype=110 query
        greet_pkt = cli.wait_for(ht.MTYPE_G2C_UPDATE_DATA)
        greet_upd = ht.decode_update_data(greet_pkt["any_bytes"])
        self.assertEqual(greet_upd["Version"], ht.DEFAULT_PROTOCOL_VERSION_INT)
        self.assertEqual(greet_upd["VerText"], "1")
        self.assertTrue(greet_upd["DownloadURL"].startswith(cluster.http_base_url))
        self.assertTrue(greet_upd["MapURL"].startswith(cluster.http_base_url))

        cli.send_bag(
            ht.MTYPE_C2G_PRELOGIN_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(1, valint1=ht.DEFAULT_PROTOCOL_VERSION_INT),
        )
        upd_pkt = cli.wait_for(ht.MTYPE_G2C_UPDATE_DATA)
        upd = ht.decode_update_data(upd_pkt["any_bytes"])
        self.assertEqual(upd["Version"], ht.DEFAULT_PROTOCOL_VERSION_INT)
        self.assertTrue(upd["MapURL"].startswith(cluster.http_base_url))

        # 2. Wrong password, banned account, and verifycode challenge
        _, bad_pw = cli.login("commander_alpha", "wrong-pass")
        self.assertEqual(bad_pw["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)

        _, banned = cli.login("banned_tester", "mock-banned-password")
        self.assertEqual(banned["loginres"], ht.LOGIN_RES_BANNED)

        _, need_v = cli.login("verify_tester", "mock-verify-password")
        self.assertEqual(need_v["loginres"], ht.LOGIN_RES_NEED_VERIFY)
        _, ok_v = cli.login("verify_tester", "mock-verify-password", verifycode="8888")
        self.assertEqual(ok_v["loginres"], ht.LOGIN_RES_SUCCESS)

        # 3. WeChat QR ticket mock flow over companion HTTP + TCP login
        st_code, qr_init = http_json(f"{cluster.http_base_url}/api/QR", method="POST", body={})
        self.assertEqual(st_code, 200)
        ticket = qr_init["ticket"]
        _, qr_poll1 = http_json(f"{cluster.http_base_url}/checklogin?ticket={ticket}")
        self.assertEqual(qr_poll1["status"], "pending")
        st_code, _ = http_json(
            f"{cluster.http_base_url}/api/QR/confirm",
            method="POST",
            body={"ticket": ticket, "username": "commander_alpha", "password": "mock-alpha-password"},
        )
        self.assertEqual(st_code, 200)
        _, qr_poll2 = http_json(f"{cluster.http_base_url}/checklogin?ticket={ticket}")
        self.assertEqual(qr_poll2["status"], "confirmed")

        # 4. First-time nickname setup flow (newbie_nonick -> extra=2 -> check -> set)
        cli_new = self._connect(cluster.host, cluster.primary_tcp_port)
        outer_new, lr_new = cli_new.login("newbie_nonick", "mock-newbie-password")
        self.assertEqual(lr_new["loginres"], ht.LOGIN_RES_SUCCESS)
        self.assertEqual(lr_new["nick"], "")
        self.assertEqual(outer_new["extra"], 2)

        # Taken nickname check
        cli_new.send_bag(
            ht.MTYPE_C2G_PRELOGIN_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(1, valstr="CharlieYR"),
        )
        chk_taken = ht.decode_g2c_generic_return(
            cli_new.wait_for(ht.MTYPE_G2C_GENERIC_RETURN)["any_bytes"]
        )
        self.assertNotEqual(chk_taken["returncode"], 0)

        # Valid new Chinese+ASCII nickname commit (mtype=106, key=1)
        chosen_nick = "\u65b0\u5175Commander"
        cli_new.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_SET_NICK, valstr=chosen_nick),
        )
        set_res = ht.decode_g2c_generic_return(
            cli_new.wait_for(ht.MTYPE_G2C_GENERIC_RETURN)["any_bytes"]
        )
        self.assertEqual(set_res["returncode"], 0)
        # Post-nick hydration pushes roomlist (304) and friend roster (308)
        self.assertIsNotNone(cli_new.wait_for(ht.MTYPE_R2G_ROOM_LIST))
        self.assertIsNotNone(cli_new.wait_for(ht.MTYPE_G2C_FRIEND_LISTS))

        # 5. Create room, drop TCP socket abruptly, and fast-rebind via mtype=106 key=21
        saved_uid = cli_new.uid
        saved_token = cli_new.token
        cli_new.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room("Reconnect Persist Room", ""),
        )
        created_info = ht.decode_r2g_roominfo(
            cli_new.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"]
        )
        cli_new.close()

        # Invalid token rebind must fail with 401
        cli_bad_rebind = self._connect(cluster.host, cluster.primary_tcp_port)
        cli_bad_rebind.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.GLOBAL_KEY_RECONNECT_REBIND, valint1=saved_uid, valstr="forged-token"
            ),
        )
        bad_rb = ht.decode_g2c_generic_return(
            cli_bad_rebind.wait_for(ht.MTYPE_G2C_GENERIC_RETURN)["any_bytes"]
        )
        self.assertEqual(bad_rb["returncode"], 401)

        # Valid token rebind restores session AND active roominfo snapshot
        cli_rebind = self._connect(cluster.host, cluster.primary_tcp_port)
        cli_rebind.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.GLOBAL_KEY_RECONNECT_REBIND, valint1=saved_uid, valstr=saved_token
            ),
        )
        ok_rb = ht.decode_g2c_generic_return(
            cli_rebind.wait_for(ht.MTYPE_G2C_GENERIC_RETURN)["any_bytes"]
        )
        self.assertEqual(ok_rb["returncode"], 0)
        cli_rebind.uid = saved_uid
        cli_rebind.token = saved_token
        restored_room = ht.decode_r2g_roominfo(
            cli_rebind.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"]
        )
        self.assertEqual(restored_room["roomid"], created_info["roomid"])

        # Graceful logout (key=22)
        cli_rebind.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_LOGOUT),
        )
        time.sleep(0.05)
        self.assertEqual(cluster.accounts_by_uid[saved_uid].status, ht.PRESENCE_OFFLINE)

    def test_live_wire_contract_strict_login_md5_clientver_connect_306_and_304_zlib_databytes(self):
        """Enforces live svr.htplat.com wire rules: MD5 lower32 password, clientver='50', 306, and 304 zlib databytes."""
        cluster = self._make_cluster(seed_massive_rooms=10, auto_register_unknown_users=False)
        cli = self._connect(cluster.host, cluster.primary_tcp_port)

        # Unsolicited mtype=306 UpdateData arrives immediately on TCP accept
        greet = ht.decode_update_data(cli.wait_for(ht.MTYPE_G2C_UPDATE_DATA)["any_bytes"])
        self.assertEqual(greet["Version"], 50)
        self.assertEqual(greet["MainexeDown"], "50/HTEsport.Client17.7z")

        # 1. Dotted clientver='1.1.1.0' and outdated clientver='49' MUST be rejected with restext
        for bad_ver in ("1.1.1.0", "49", ""):
            cli.send_bag(
                ht.MTYPE_C2G_LOGIN,
                "c2g_Login",
                ht.encode_c2g_login("commander_alpha", "mock-alpha-password"),
                clientver=bad_ver,
            )
            ver_rej = ht.decode_g2c_login_return(
                cli.wait_for(ht.MTYPE_G2C_LOGIN_RETURN)["any_bytes"]
            )
            self.assertEqual(ver_rej["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)
            self.assertIn("clientver", ver_rej["restext"])

        # 2. Raw plaintext password, uppercase 32-char MD5 hex, and empty machinecode MUST be rejected
        cli.send_bag(
            ht.MTYPE_C2G_LOGIN,
            "c2g_Login",
            ht.encode_c2g_login("commander_alpha", "mock-alpha-password", hash_password=False),
        )
        plain_rej = ht.decode_g2c_login_return(cli.wait_for(ht.MTYPE_G2C_LOGIN_RETURN)["any_bytes"])
        self.assertEqual(plain_rej["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)
        self.assertIn("32-char lowercase MD5", plain_rej["restext"])

        upper_md5 = ht.md5_password_hex("mock-alpha-password").upper()
        cli.send_bag(
            ht.MTYPE_C2G_LOGIN,
            "c2g_Login",
            ht.encode_c2g_login("commander_alpha", upper_md5, hash_password=False),
        )
        upper_rej = ht.decode_g2c_login_return(cli.wait_for(ht.MTYPE_G2C_LOGIN_RETURN)["any_bytes"])
        self.assertEqual(upper_rej["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)
        self.assertIn("32-char lowercase MD5", upper_rej["restext"])

        cli.send_bag(
            ht.MTYPE_C2G_LOGIN,
            "c2g_Login",
            ht.encode_c2g_login("commander_alpha", "mock-alpha-password", machinecode=""),
        )
        mc_rej = ht.decode_g2c_login_return(cli.wait_for(ht.MTYPE_G2C_LOGIN_RETURN)["any_bytes"])
        self.assertEqual(mc_rej["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)
        self.assertIn("machinecode", mc_rej["restext"])

        # 3. Authentic c2g_Login (only fields 1, 2, 4 emitted on wire) + clientver='50' succeeds
        authentic_login_bytes = ht.encode_c2g_login("commander_alpha", "mock-alpha-password")
        parsed_login_fields = ht.pb_parse_fields(authentic_login_bytes)
        self.assertEqual(sorted(parsed_login_fields.keys()), [1, 2, 4])

        _, ok_lr = cli.login("commander_alpha", "mock-alpha-password")
        self.assertEqual(ok_lr["loginres"], ht.LOGIN_RES_SUCCESS)

        # 4. mtype=304 RoomList uses empty Any (field 2) + RFC 1950 zlib-compressed databytes (field 3)
        rl_outer = cli.wait_for(ht.MTYPE_R2G_ROOM_LIST)
        self.assertEqual(rl_outer["any_type"], "")
        self.assertEqual(rl_outer["any_bytes"], b"")
        self.assertTrue(ht.is_zlib_wrapped(rl_outer["databytes"]))
        self.assertEqual(rl_outer["databytes"][0], 0x78)
        rl_decoded = ht.decode_r2g_roomlist(ht.extract_roomlist_payload(rl_outer))
        self.assertGreater(len(rl_decoded["rooms"]), 0)

        # 5. Live server dtime == 0 consecutive snapshots MUST NOT be dropped by coalescer
        coalescer = ht.HTRoomDirectoryCoalescer(coalesce_interval_sec=0.0)
        self.assertTrue(
            coalescer.ingest_roomlist_packet({
                "roomsvrid": 0,
                "dtime": 0,
                "rooms": [{"roomid": 101, "fakeroomid": 8801, "roomname": "R1", "mapname": "M1", "playersNum": 1, "maxPlayersNum": 8}],
            })
        )
        self.assertTrue(
            coalescer.ingest_roomlist_packet({
                "roomsvrid": 0,
                "dtime": 0,
                "rooms": [{"roomid": 101, "fakeroomid": 8801, "roomname": "R1", "mapname": "M1", "playersNum": 4, "maxPlayersNum": 8}],
            })
        )
        self.assertEqual(coalescer.visible_snapshot["rooms"][0]["currentPlayers"], 4)

    def test_multi_gateway_rtt_probing_and_cross_gateway_session_switch(self):
        """3-sample RTT probing ranks multi-gateway nodes and supports seamless gateway switching."""
        cluster = self._make_cluster(secondary_rtts_ms=(35, 85), seed_massive_rooms=12)
        gws = cluster.endpoints_info()["gateways"]
        self.assertEqual(len(gws), 3)

        measured_ms: dict[str, float] = {}
        for gw in gws:
            samples = []
            for _ in range(3):
                t0 = time.monotonic()
                c = MockHTWireClient(gw["host"], gw["port"])
                try:
                    c.wait_for(ht.MTYPE_G2C_UPDATE_DATA)
                    samples.append((time.monotonic() - t0) * 1000.0)
                finally:
                    c.close()
            measured_ms[gw["id"]] = sum(samples) / len(samples)

        self.assertLess(measured_ms["official-main"], measured_ms["direct-line-1"])
        self.assertLess(measured_ms["direct-line-1"], measured_ms["direct-line-2"])

        # Login on official-main, then switch to direct-line-1 via key=22 teardown + key=21 rebind
        c1 = self._connect(gws[0]["host"], gws[0]["port"])
        _, lr = c1.login("commander_alpha", "mock-alpha-password")
        self.assertEqual(lr["loginres"], ht.LOGIN_RES_SUCCESS)
        uid, tok = c1.uid, c1.token
        c1.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_LOGOUT),
        )
        c1.close()

        c2 = self._connect(gws[1]["host"], gws[1]["port"])
        c2.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_RECONNECT_REBIND, valint1=uid, valstr=tok),
        )
        rb = ht.decode_g2c_generic_return(c2.wait_for(ht.MTYPE_G2C_GENERIC_RETURN)["any_bytes"])
        self.assertEqual(rb["returncode"], 0)
        self.assertEqual(cluster.accounts_by_uid[uid].gateway_id, "direct-line-1")

    def test_massive_roomlist_burst_anti_jitter_freeze_and_unlisted_room_number_join(self):
        """High-rate _304RoomList stream obeys dtime ordering, 500ms coalescing, scroll freeze, and # join."""
        cluster = self._make_cluster(seed_massive_rooms=60)
        cli = self._connect(cluster.host, cluster.primary_tcp_port)
        _, lr = cli.login("commander_alpha", "mock-alpha-password")
        self.assertEqual(lr["loginres"], ht.LOGIN_RES_SUCCESS)

        fake_clock = [10.0]
        coalescer = ht.HTRoomDirectoryCoalescer(
            coalesce_interval_sec=0.5, clock=lambda: fake_clock[0]
        )

        # Ingest initial multi-shard roomlist packets (roomsvrid 1 and 2, delivered via zlib databytes)
        init_pkts = [
            ht.decode_r2g_roomlist(ht.extract_roomlist_payload(cli.wait_for(ht.MTYPE_R2G_ROOM_LIST))),
            ht.decode_r2g_roomlist(ht.extract_roomlist_payload(cli.wait_for(ht.MTYPE_R2G_ROOM_LIST))),
        ]
        for idx, p in enumerate(init_pkts):
            fake_clock[0] += 0.6 * idx
            self.assertTrue(coalescer.ingest_roomlist_packet(p))
        coalescer.flush_due()

        snap0 = coalescer.visible_snapshot
        self.assertEqual(snap0["availablePartitions"], [1, 2])
        # 59 public rooms seeded (60th room is unlisted private!)
        self.assertEqual(snap0["totalOnlineRoomsCount"], 59)
        # Default waitingOnly=True hides started rooms
        self.assertTrue(all(not r["isStarted"] for r in snap0["rooms"]))
        initial_order = [r["id"] for r in snap0["rooms"]]

        # Out-of-order stale dtime packet MUST be rejected
        self.assertFalse(
            coalescer.ingest_roomlist_packet({"roomsvrid": 1, "dtime": 1, "rooms": []})
        )

        # High-frequency burst: 8 rapid churn ticks within 100ms (< 500ms coalesce window)
        rev_before_burst = coalescer.revision
        st_code, burst_res = http_json(
            f"{cluster.http_base_url}/mock/burst",
            method="POST",
            body={"ticks": 8, "interval_ms": 5, "shard_id": 1},
        )
        self.assertEqual(st_code, 200)
        self.assertEqual(burst_res["emitted"], 8)

        burst_pkts = []
        while len(burst_pkts) < 8:
            burst_pkts.append(
                ht.decode_r2g_roomlist(ht.extract_roomlist_payload(cli.wait_for(ht.MTYPE_R2G_ROOM_LIST)))
            )

        # Advance clock by only 20ms per packet (< 500ms window): only at most 1 emit after >500ms!
        fake_clock[0] += 0.05
        for p in burst_pkts:
            fake_clock[0] += 0.02
            coalescer.ingest_roomlist_packet(p)
        self.assertEqual(coalescer.revision, rev_before_burst)
        fake_clock[0] += 0.60
        self.assertTrue(coalescer.flush_due())
        self.assertEqual(coalescer.revision, rev_before_burst + 1)
        # Row ordering MUST NOT jump despite volatile playersNum churn!
        self.assertEqual([r["id"] for r in coalescer.visible_snapshot["rooms"]], initial_order)

        # Scroll freeze: set_frozen(True) pauses live mutations while counting buffered updates
        coalescer.set_frozen(True)
        frozen_ids = [r["id"] for r in coalescer.visible_snapshot["rooms"]]
        cluster.trigger_roomlist_burst(ticks=3, interval_ms=0, shard_id=1)
        for _ in range(3):
            p = ht.decode_r2g_roomlist(ht.extract_roomlist_payload(cli.wait_for(ht.MTYPE_R2G_ROOM_LIST)))
            coalescer.ingest_roomlist_packet(p)
        self.assertTrue(coalescer.visible_snapshot["isFrozen"])
        self.assertEqual(coalescer.visible_snapshot["pendingBufferedUpdatesCount"], 3)
        self.assertEqual([r["id"] for r in coalescer.visible_snapshot["rooms"]], frozen_ids)

        # Local search filtering while frozen responds immediately (0ms lag)
        target_disp_num = coalescer.visible_snapshot["rooms"][0]["displayRoomNumber"]
        filtered_frozen = coalescer.update_query(search_text=str(target_disp_num))
        self.assertEqual(len(filtered_frozen["rooms"]), 1)
        self.assertEqual(filtered_frozen["rooms"][0]["displayRoomNumber"], target_disp_num)

        # Unfreezing flushes buffered updates and resets pendingBufferedUpdatesCount to 0
        coalescer.update_query(search_text="")
        unfrozen = coalescer.set_frozen(False)
        self.assertFalse(unfrozen["isFrozen"])
        self.assertEqual(unfrozen["pendingBufferedUpdatesCount"], 0)

        # Direct room-number join into the 60th UNLISTED private room via fakeroomid
        unlisted = next(r for r in cluster.rooms_by_id.values() if not r.is_public)
        self.assertNotIn(
            unlisted.fakeroomid,
            {r["displayRoomNumber"] for r in unfrozen["rooms"]},
        )
        # Wrong password -> eventid=21
        cli.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(unlisted.fakeroomid, password="wrong", is_public=False),
        )
        pw_err = ht.decode_r2g_roomevent(cli.wait_for(ht.MTYPE_R2G_ROOM_EVENT)["any_bytes"])
        self.assertEqual(pw_err["eventid"], ht.ROOM_EVENT_WRONG_PASSWORD)

        # Correct password + fakeroomid -> joins unlisted room!
        cli.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(unlisted.fakeroomid, password=unlisted.password, is_public=False),
        )
        joined_unlisted = ht.decode_r2g_roominfo(cli.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertEqual(joined_unlisted["roomid"], unlisted.roomid)
        self.assertEqual(joined_unlisted["fakeroomid"], unlisted.fakeroomid)

    def test_8slot_room_lifecycle_map_ra2mp_download_gamestart_spawn_ini_and_udp_relay(self):
        """Full 2P+AI room lifecycle, custom .ra2mp download, MakeSpawn dotted-IPv4, and UDP relay."""
        cluster = self._make_cluster(seed_massive_rooms=4)
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        guest = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        guest.login("commander_bravo", "mock-bravo-password")
        host.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        # 1. Host creates public 8-slot room on official SHA-1 map
        official_map = next(m for m in cluster.maps_catalog.values() if m["is_official"])
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "\u51b0\u5929\u51a0\u519b\u623f",
                official_map["key"],
                player_open=6,
            ),
        )
        r_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(r_init["isInit"])
        self.assertEqual(len(r_init["players"]), 8)
        self.assertEqual(r_init["players"][0]["uid"], host.uid)
        self.assertEqual(r_init["players"][5]["occupied"], 0)
        self.assertEqual(r_init["players"][6]["occupied"], -1)

        # 2. Guest joins by fakeroomid
        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(r_init["fakeroomid"]),
        )
        g_init = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertEqual(g_init["roomid"], r_init["roomid"])
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)

        # 3. Host tries starting before Guest is ready -> ROOM_EVENT_NOT_READY (10)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_READY_START, valint1=1),
        )
        not_rdy = ht.decode_r2g_roomevent(host.wait_for(ht.MTYPE_R2G_ROOM_EVENT)["any_bytes"])
        self.assertEqual(not_rdy["eventid"], ht.ROOM_EVENT_NOT_READY)

        # 4. Slot mutations: sides, colors, locations, teams, Easy AI in slot 2, Credits=15000, UnitCount=6
        for cli, slot_idx, side, color, loc, team in (
            (host, 0, 1, 1, 0, 1),
            (guest, 1, 6, 4, 3, 2),
        ):
            for key, val in (
                (ht.ROOM_KEY_SIDE, side),
                (ht.ROOM_KEY_COLOR, color),
                (ht.ROOM_KEY_LOCATION, loc),
                (ht.ROOM_KEY_TEAM, team),
            ):
                cli.send_bag(
                    ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                    "c2g_ChangeParam",
                    ht.encode_c2g_change_param(key, valint1=slot_idx, valint2=val),
                )

        # Host adds Easy AI in slot 2 & allies AI with Host (team=1), sets Credits=15000 & UnitCount=6
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_SLOT_ADMIN, valint1=2, valint2=ht.SLOT_ACTION_ADD_AI_EASY
            ),
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_TEAM, valint1=2, valint2=1),
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_PARAM_RULE, valint1=27, valint2=15000),
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_PARAM_RULE, valint1=26, valint2=6),
        )

        # Guest marks Ready, then Host switches to custom .ra2mp map -> must reset Guest ready to 0!
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_READY_START, valint1=1),
        )
        time.sleep(0.05)
        host.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)

        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CHANGE_MAP,
                valint1=4,
                valstr="custom_urban_duel",
                valstr2="Custom Urban Duel [4]",
            ),
        )
        after_map_pkt = guest.wait_for(
            ht.MTYPE_R2G_ROOM_INFO,
            predicate=lambda p: ht.decode_r2g_roominfo(p["any_bytes"])["map"] == "custom_urban_duel",
        )
        after_map = ht.decode_r2g_roominfo(after_map_pkt["any_bytes"])
        self.assertEqual(after_map["players"][1]["isready"], 0)

        # 5. Guest downloads & unpacks custom_urban_duel.ra2mp over companion HTTP
        st_code, ra2mp_raw = http_bytes(f"{cluster.http_base_url}/maps/custom_urban_duel.ra2mp")
        self.assertEqual(st_code, 200)
        self.assertTrue(ra2mp_raw.startswith(b"RA2MP1\x00\x00"))
        unpacked = ht.unpack_ra2mp_archive("custom_urban_duel", ra2mp_raw)
        self.assertIn("custom_urban_duel.map", unpacked)
        self.assertIn("info.ini", unpacked)
        expected_sha1 = cluster.maps_catalog["custom_urban_duel"]["sha1"]
        self.assertEqual(hashlib.sha1(unpacked["custom_urban_duel.map"]).hexdigest(), expected_sha1)

        # Room chat & announcement events
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_CHAT, valstr="Map synced, ready!"),
        )
        chat_evt = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"] == ht.ROOM_EVENT_CHAT,
            )["any_bytes"]
        )
        self.assertIn("Map synced, ready!", chat_evt["eventtext"])
        guest_chat_echo = ht.decode_r2g_roomevent(
            guest.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"] == ht.ROOM_EVENT_CHAT,
            )["any_bytes"]
        )
        self.assertIn("Map synced, ready!", guest_chat_echo["eventtext"])

        # 6. Guest marks Ready -> Host clicks Start -> both receive mtype=305 r2g_gameStart
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_READY_START, valint1=1),
        )
        host.wait_for(
            ht.MTYPE_R2G_ROOM_INFO,
            predicate=lambda p: ht.decode_r2g_roominfo(p["any_bytes"])["players"][1]["isready"] == 1,
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_READY_START, valint1=1),
        )
        gs_host = ht.decode_r2g_gamestart(host.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        gs_guest = ht.decode_r2g_gamestart(guest.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        host.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)
        self.assertEqual(gs_host["Seed"], gs_guest["Seed"])
        self.assertEqual(gs_host["PlayerCount"], 2)
        self.assertEqual(gs_host["AIPlayers"], 1)
        self.assertEqual(gs_host["Tunnel"], "127.0.0.1")
        self.assertEqual(gs_host["TunnelPort"], cluster.udp_relay.port)

        # 7. Synthesize perspective-rotated spawn.ini for iPad (dotted IPv4) vs Windows (big-endian int32)
        ini_host = ht.synthesize_ht_spawn_ini(gs_host, host.uid, platform="ipad")
        ini_guest = ht.synthesize_ht_spawn_ini(gs_guest, guest.uid, platform="ipad")
        ini_win = ht.synthesize_ht_spawn_ini(gs_host, host.uid, platform="windows")

        self.assertIn(f"[Tunnel]\r\nIp=127.0.0.1\r\nPort={cluster.udp_relay.port}\r\n", ini_host)
        self.assertIn(f"[Tunnel]\r\nIp=2130706433\r\nPort={cluster.udp_relay.port}\r\n", ini_win)
        self.assertIn("Port=28581\r\n", ini_host)
        self.assertIn("[Other1]\r\n", ini_host)
        self.assertIn("Port=28582\r\n", ini_host.split("[Other1]", 1)[1])
        self.assertIn("Port=28582\r\n", ini_guest.split("[Other1]", 1)[0])
        self.assertIn("Port=28581\r\n", ini_guest.split("[Other1]", 1)[1])
        self.assertIn("Credits=15000\r\n", ini_host)
        self.assertIn("UnitCount=6\r\n", ini_host)
        self.assertIn("[SpawnLocations]\r\nMulti1=0\r\nMulti2=3\r\nMulti3=2\r\n", ini_host)
        self.assertIn("[SpawnLocations]\r\nMulti1=0\r\nMulti2=3\r\nMulti3=2\r\n", ini_guest)
        self.assertIn("[HouseHandicaps]\r\nMulti3=2\r\n", ini_host)
        self.assertIn("[Multi1_Alliances]\r\nHouseAllyOne=2\r\n", ini_host)

        # Reversed human Color + interleaved AI + random Location (-1) omission parity with Assign_Houses
        gs_color_order = dict(
            gs_host,
            Players=[
                {"Nick": "HostC6", "Side": 1, "Color": 6, "Location": 4, "Team": 1, "isai": 0, "Port": 28581, "UID": host.uid},
                {"Nick": "BotSlot2", "Side": 3, "Color": 0, "Location": -1, "Team": 2, "isai": 1, "Port": 28582, "UID": 0},
                {"Nick": "GuestC2", "Side": 8, "Color": 2, "Location": 1, "Team": 1, "isai": 0, "Port": 28583, "UID": guest.uid},
                {"Nick": "BotSlot4", "Side": 7, "Color": 4, "Location": 6, "Team": 2, "isai": 3, "Port": 28584, "UID": 0},
            ],
            PlayerCount=2,
            AIPlayers=2,
        )
        cs_host = ht.synthesize_ht_spawn_ini(gs_color_order, host.uid, platform="ipad")
        cs_guest = ht.synthesize_ht_spawn_ini(gs_color_order, guest.uid, platform="ipad")
        for synthesized in (cs_host, cs_guest):
            self.assertIn("[SpawnLocations]\r\nMulti1=1\r\nMulti2=4\r\nMulti4=6\r\n", synthesized)
            self.assertNotIn("Multi3=", synthesized.split("[SpawnLocations]", 1)[1].split("\r\n\r\n", 1)[0])
            self.assertIn("[HouseHandicaps]\r\nMulti3=0\r\nMulti4=2\r\n", synthesized)
            self.assertIn("[Multi1_Alliances]\r\nHouseAllyOne=1\r\n", synthesized)
            self.assertIn("[Multi2_Alliances]\r\nHouseAllyOne=0\r\n", synthesized)
            self.assertIn("[Multi3_Alliances]\r\nHouseAllyOne=3\r\n", synthesized)
            self.assertIn("[Multi4_Alliances]\r\nHouseAllyOne=2\r\n", synthesized)

        # Mod compatibility guard rejects Ares=1 and GongHui MapMode=2
        with self.assertRaises(ValueError):
            ht.synthesize_ht_spawn_ini(dict(gs_host, Ares=1), host.uid)
        with self.assertRaises(ValueError):
            ht.synthesize_ht_spawn_ini(dict(gs_host, MapMode=2), host.uid)

        # 8. Real UDP Tunnel Relay forwarding between virtual ports 28581 <-> 28582
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s_host, socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM
        ) as s_guest:
            s_host.settimeout(2.0)
            s_guest.settimeout(2.0)
            relay_addr = (gs_host["Tunnel"], gs_host["TunnelPort"])
            # Register both virtual ports with initial keepalive packets
            s_host.sendto(struct.pack("<HH", 28581, 0), relay_addr)
            s_guest.sendto(struct.pack("<HH", 28582, 0), relay_addr)
            time.sleep(0.03)

            s_host.sendto(struct.pack("<HH", 28581, 28582) + b"FRAME_SYNC_1", relay_addr)
            pkt_g, _ = s_guest.recvfrom(1024)
            self.assertEqual(pkt_g[4:], b"FRAME_SYNC_1")

            s_guest.sendto(struct.pack("<HH", 28582, 28581) + b"FRAME_ACK_1", relay_addr)
            pkt_h, _ = s_host.recvfrom(1024)
            self.assertEqual(pkt_h[4:], b"FRAME_ACK_1")

        # 9. Post-match return (key=45) resets room waiting state, then kick & disband
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GAME_END, valint1=0),
        )
        reset_info = ht.decode_r2g_roominfo(
            guest.wait_for(
                ht.MTYPE_R2G_ROOM_INFO,
                predicate=lambda p: not ht.decode_r2g_roominfo(p["any_bytes"])["isStarted"],
            )["any_bytes"]
        )
        self.assertFalse(reset_info["isStarted"])
        self.assertEqual(reset_info["players"][1]["isready"], 0)

        # Kick guest (key=38, SLOT_ACTION_KICK) -> ROOM_EVENT_KICKED (2)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_SLOT_ADMIN, valint1=1, valint2=ht.SLOT_ACTION_KICK
            ),
        )
        kicked_evt = ht.decode_r2g_roomevent(guest.wait_for(ht.MTYPE_R2G_ROOM_EVENT)["any_bytes"])
        self.assertEqual(kicked_evt["eventid"], ht.ROOM_EVENT_KICKED)

    def test_friends_presence_private_chat_offline_queue_blacklist_and_room_invites(self):
        """Covers _308FriendInfo MSGType 1..7, 1v1 GB18030 chat, offline queue, blacklist, and room invites."""
        cluster = self._make_cluster(seed_massive_rooms=2)
        alpha = self._connect(cluster.host, cluster.primary_tcp_port)
        bravo = self._connect(cluster.host, cluster.primary_tcp_port)

        alpha.login("commander_alpha", "mock-alpha-password")
        a_init_friends = ht.decode_g2c_friend_lists(
            alpha.wait_for(ht.MTYPE_G2C_FRIEND_LISTS)["any_bytes"]
        )
        self.assertEqual(a_init_friends["MSGType"], ht.FRIEND_MSG_SET_LIST)

        # Alpha sends an additional offline message before Bravo logs in
        alpha.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_SEND_CHAT,
                valint1=10002,
                valstr="\u4e0a\u7ebf\u6765\u4e00\u628a\u51b0\u5929\uff01",
            ),
        )

        # Bravo logs in and receives initial roster WITH both seeded + new offline chats
        bravo.login("commander_bravo", "mock-bravo-password")
        b_roster = ht.decode_g2c_friend_lists(
            bravo.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_SET_LIST,
            )["any_bytes"]
        )
        alpha_entry = next(f for f in b_roster["Friends"] if f["uid"] == alpha.uid)
        self.assertEqual(len(alpha_entry["chats"]), 2)
        self.assertEqual(
            alpha_entry["chats"][1]["chatdata"],
            "\u4e0a\u7ebf\u6765\u4e00\u628a\u51b0\u5929\uff01",
        )

        # Alpha receives MSGType=4 (Message_UpdateFriend) showing Bravo online (status=0)
        upd_b = ht.decode_g2c_friend_lists(
            alpha.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_UPDATE_FRIEND,
            )["any_bytes"]
        )
        self.assertEqual(upd_b["Friends"][0]["uid"], bravo.uid)
        self.assertEqual(upd_b["Friends"][0]["status"], ht.PRESENCE_IN_LOBBY)

        # Live 1-on-1 private chat (Bravo -> Alpha, MSGType=5)
        bravo.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_SEND_CHAT,
                valint1=alpha.uid,
                valstr="I am online! Invite me.",
            ),
        )
        live_chat = ht.decode_g2c_friend_lists(
            alpha.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_NEW_CHAT,
            )["any_bytes"]
        )
        self.assertEqual(live_chat["Friends"][0]["chats"][0]["chatdata"], "I am online! Invite me.")

        # Set friend remark (key=5 -> MSGType=7)
        alpha.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_SET_REMARK, valint1=bravo.uid, valstr="ProYR"
            ),
        )
        rem_ack = ht.decode_g2c_friend_lists(
            alpha.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_REMARK_UPDATED,
            )["any_bytes"]
        )
        self.assertEqual(rem_ack["Friends"][0]["remark"], "ProYR")

        # Alpha creates a room -> Bravo gets MSGType=4 (status=1 InRoom, roomid>0)
        official_map = next(m for m in cluster.maps_catalog.values() if m["is_official"])
        alpha.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room("Alpha Invite Room", official_map["key"]),
        )
        a_room = ht.decode_r2g_roominfo(alpha.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        in_room_upd = ht.decode_g2c_friend_lists(
            bravo.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: (
                    ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                    == ht.FRIEND_MSG_UPDATE_FRIEND
                    and ht.decode_g2c_friend_lists(p["any_bytes"])["Friends"][0]["status"]
                    == ht.PRESENCE_IN_ROOM
                ),
            )["any_bytes"]
        )
        self.assertEqual(in_room_upd["Friends"][0]["roomid"], a_room["roomid"])

        # Hall broadcast invite (mtype=106, key=16) + 60s cooldown rejection on immediate repeat
        alpha.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_HALL_INVITE),
        )
        hall_evt = ht.decode_r2g_roomevent(bravo.wait_for(ht.MTYPE_R2G_ROOM_EVENT)["any_bytes"])
        self.assertIn(str(a_room["fakeroomid"]), hall_evt["eventtext"])

        alpha.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_HALL_INVITE),
        )
        cd_err = ht.decode_g2c_generic_return(
            alpha.wait_for(ht.MTYPE_G2C_GENERIC_RETURN)["any_bytes"]
        )
        self.assertEqual(cd_err["returncode"], 2)

        # 1-on-1 friend room invite (mtype=108, key=7) -> Bravo receives MSGType=6 & joins!
        alpha.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_ROOM_INVITE,
                valint1=bravo.uid,
                valint2=a_room["roomid"],
                valstr=a_room["mapname"],
            ),
        )
        inv_pkt = ht.decode_g2c_friend_lists(
            bravo.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_INVITED,
            )["any_bytes"]
        )
        inv_friend = inv_pkt["Friends"][0]
        self.assertEqual(inv_friend["uid"], alpha.uid)
        self.assertEqual(inv_friend["roomid"], a_room["roomid"])
        inv_meta = json.loads(inv_friend["chats"][0]["chatdata"])
        self.assertEqual(inv_meta["displayRoomNumber"], a_room["fakeroomid"])

        # Bravo accepts invite by calling c2g_JoinRoom(roomID=inv_friend["roomid"])
        bravo.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(inv_friend["roomid"]),
        )
        b_joined = ht.decode_r2g_roominfo(bravo.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertEqual(b_joined["roomid"], a_room["roomid"])

        # Friend request & accept + blacklist (Charlie -> Bravo)
        charlie = self._connect(cluster.host, cluster.primary_tcp_port)
        charlie.login("commander_charlie", "mock-charlie-password")
        charlie.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.FRIEND_KEY_ADD, valstr="\u6307\u6325\u5b98Bravo"),
        )
        req_pkt = ht.decode_g2c_friend_lists(
            bravo.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_ADD_FRIEND,
            )["any_bytes"]
        )
        self.assertEqual(req_pkt["Friends"][0]["uid"], charlie.uid)

        bravo.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.FRIEND_KEY_ACCEPT, valint1=charlie.uid),
        )
        charlie_added = ht.decode_g2c_friend_lists(
            charlie.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_ADD_FRIEND,
            )["any_bytes"]
        )
        self.assertEqual(charlie_added["Friends"][0]["uid"], bravo.uid)

        # Blacklist add & query (key=9 -> mtype=310 g2c_BlackLists)
        bravo.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.FRIEND_KEY_SET_BLACKLIST, valint1=charlie.uid, valint2=1),
        )
        bl = ht.decode_g2c_black_lists(bravo.wait_for(ht.MTYPE_G2C_BLACK_LISTS)["any_bytes"])
        self.assertEqual([u["uid"] for u in bl["BlackUsers"]], [charlie.uid])

    def test_cli_subprocess_ready_json_manifest(self):
        """Standalone CLI --print-ready-json starts cleanly for Swift/CI cross-process harness."""
        script = os.path.join(HERE, "htplatform_mock_server.py")
        proc = subprocess.Popen(
            [sys.executable, script, "--seed-rooms", "6", "--print-ready-json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            ready_line = proc.stdout.readline().strip()
            self.assertTrue(ready_line, "Expected JSON manifest line on stdout")
            manifest = json.loads(ready_line)
            self.assertTrue(manifest["ok"])
            self.assertGreater(manifest["tcp_port"], 0)
            self.assertGreater(manifest["http_port"], 0)
            self.assertGreater(manifest["udp_tunnel_port"], 0)

            code, health = http_json(f"{manifest['http_base_url']}/health")
            self.assertEqual(code, 200)
            self.assertEqual(health["tcp_port"], manifest["tcp_port"])

            cli = MockHTWireClient(manifest["host"], manifest["tcp_port"])
            try:
                _, lr = cli.login("commander_alpha", "mock-alpha-password")
                self.assertEqual(lr["loginres"], ht.LOGIN_RES_SUCCESS)
            finally:
                cli.close()
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=3)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()


if __name__ == "__main__":
    unittest.main()
