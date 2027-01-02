#!/usr/bin/env python3
"""Comprehensive offline regression suite for native HTPlatform wire protocol."""

from __future__ import annotations

import hashlib
import io
import json
import os
import queue
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import zipfile
import zlib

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

    def test_protobuf_wire_roundtrip_utf8_primary_gb18030_fallback_and_unpacked_repeated_compat(self):
        """Protobuf codec emits UTF-8 wire bytes, decodes UTF-8 first with GB18030 fallback, and handles negative/unpacked arrays."""
        cn_room = "\u9e3f\u56fe\u51b0\u5929\u5bf9\u6218 #8801"
        cn_map = "\u51b0\u5929\u96ea\u5730 [8]"
        cn_nick = "\u6307\u6325\u5b98\u4e00\u53f7"
        cn_wrong_pw = "\u5bc6\u7801\u9519\u8bef"

        # 1. Authoritative wire text encoding is UTF-8 (12 bytes for 4 CJK chars, NOT 8-byte GBK)
        utf8_wrong_pw = ht.encode_wire_text(cn_wrong_pw)
        self.assertEqual(utf8_wrong_pw, bytes.fromhex("e5af86e7a081e99499e8afaf"))
        self.assertEqual(len(utf8_wrong_pw), 12)
        self.assertEqual(ht.decode_wire_text(utf8_wrong_pw), cn_wrong_pw)
        self.assertEqual(ht.decode_gb(utf8_wrong_pw), cn_wrong_pw)

        # Demonstrate why GB18030-first decoding caused real-device mojibake on 12-byte UTF-8 restext
        mojibake_if_gb_first = utf8_wrong_pw.decode("gb18030", errors="replace")
        self.assertNotEqual(mojibake_if_gb_first, cn_wrong_pw)

        # 2. Strict UTF-8-first decoder cleanly falls back to GB18030/GBK on non-UTF-8 legacy bytes
        gb_wrong_pw = ht.encode_gb(cn_wrong_pw)
        self.assertEqual(len(gb_wrong_pw), 8)
        with self.assertRaises(UnicodeDecodeError):
            gb_wrong_pw.decode("utf-8")
        self.assertEqual(ht.decode_wire_text(gb_wrong_pw), cn_wrong_pw)
        self.assertEqual(ht.decode_gb(gb_wrong_pw), cn_wrong_pw)

        gb_raw = ht.encode_gb("\u51b0\u5929")
        self.assertEqual(len(gb_raw), 4)
        self.assertEqual(ht.decode_wire_text(gb_raw), "\u51b0\u5929")

        # Legacy GBK-encoded LoginReturn / RoomList / FriendLists frames also decode losslessly via fallback
        legacy_gb_lr = ht.pb_field_varint(1, ht.LOGIN_RES_PASSWORD_ERROR) + ht.pb_field_bytes(2, gb_wrong_pw)
        self.assertEqual(ht.decode_g2c_login_return(legacy_gb_lr)["restext"], cn_wrong_pw)
        legacy_gb_room_item = (
            ht.pb_field_varint(1, 301)
            + ht.pb_field_bytes(2, ht.encode_gb(cn_room))
            + ht.pb_field_bytes(3, ht.encode_gb(cn_map))
        )
        legacy_gb_rl = ht.decode_r2g_roomlist(ht.pb_field_bytes(1, legacy_gb_room_item))
        self.assertEqual(legacy_gb_rl["rooms"][0]["roomname"], cn_room)
        self.assertEqual(legacy_gb_rl["rooms"][0]["mapname"], cn_map)

        # RoomInfo with UTF-8 wire bytes and negative int32 fields (location = -1, occupied = -1)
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
        self.assertIn(cn_room.encode("utf-8"), ri_raw)
        self.assertIn(cn_nick.encode("utf-8"), ri_raw)
        ri_dec = ht.decode_r2g_roominfo(ri_raw)
        self.assertEqual(ri_dec["roomname"], cn_room)
        self.assertEqual(ri_dec["mapname"], cn_map)
        self.assertEqual(ri_dec["players"][0]["nick"], cn_nick)
        self.assertEqual(ri_dec["players"][0]["location"], -1)
        self.assertEqual(ri_dec["players"][0]["recentGameID"], [91, 92])
        self.assertEqual(ri_dec["players"][1]["occupied"], -1)
        self.assertEqual(ri_dec["params"], ht.DEFAULT_PARAMS_29)

        # Compatibility with non-packed repeated int32 (wire_type=0 per element) + GBK fallback field
        unpacked_params = b"".join(
            ht.pb_field_varint(4, v, emit_default=True) for v in [1, 0, 1, 1, -1, 10000]
        )
        cr_dec = ht.decode_c2g_create_room(
            ht.pb_field_bytes(1, ht.encode_gb(cn_room)) + unpacked_params
        )
        self.assertEqual(cr_dec["roomname"], cn_room)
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
        self.assertEqual(lr_dec["nick"], cn_nick)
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

        # 2. Wrong password (authentic 12-byte UTF-8 restext), banned account, and verifycode challenge
        bad_pw_outer, bad_pw = cli.login("commander_alpha", "wrong-pass")
        self.assertEqual(bad_pw["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)
        self.assertEqual(bad_pw["restext"], "\u5bc6\u7801\u9519\u8bef")
        raw_restext_wire = ht.pb_parse_fields(bad_pw_outer["any_bytes"])[2][-1][1]
        self.assertEqual(raw_restext_wire, bytes.fromhex("e5af86e7a081e99499e8afaf"))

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

        # 3. Authentic c2g_Login (only fields 1, 2, 4 emitted on wire) + UTF-8 MD5 password + clientver='50' succeeds
        non_ascii_pw = "Pass\u7ea2\u8b66123"
        expected_utf8_md5 = hashlib.md5(non_ascii_pw.encode("utf-8")).hexdigest().lower()
        gb_md5 = hashlib.md5(non_ascii_pw.encode("gb18030")).hexdigest().lower()
        self.assertNotEqual(expected_utf8_md5, gb_md5)
        self.assertEqual(ht.md5_password_hex(non_ascii_pw), expected_utf8_md5)

        with cluster.lock:
            cluster.accounts_by_username["utf8_pw_tester"] = ht.MockAccount(
                uid=19999,
                username="utf8_pw_tester",
                password=non_ascii_pw,
                nick="\u6d4b\u8bd5UTF8",
            )
            cluster.accounts_by_uid[19999] = cluster.accounts_by_username["utf8_pw_tester"]

        cli_utf8_pw = self._connect(cluster.host, cluster.primary_tcp_port)
        cli_utf8_pw.wait_for(ht.MTYPE_G2C_UPDATE_DATA)
        # GBK-hashed MD5 for non-ASCII password MUST fail with authentic 12-byte UTF-8 \u5bc6\u7801\u9519\u8bef
        cli_utf8_pw.send_bag(
            ht.MTYPE_C2G_LOGIN,
            "c2g_Login",
            ht.encode_c2g_login("utf8_pw_tester", gb_md5, hash_password=False),
        )
        gb_pw_rej = ht.decode_g2c_login_return(cli_utf8_pw.wait_for(ht.MTYPE_G2C_LOGIN_RETURN)["any_bytes"])
        self.assertEqual(gb_pw_rej["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)
        self.assertEqual(gb_pw_rej["restext"], "\u5bc6\u7801\u9519\u8bef")
        # UTF-8-hashed MD5 succeeds and returns UTF-8 nick on wire
        ok_utf8_outer, ok_utf8_lr = cli_utf8_pw.login("utf8_pw_tester", non_ascii_pw)
        self.assertEqual(ok_utf8_lr["loginres"], ht.LOGIN_RES_SUCCESS)
        self.assertEqual(ok_utf8_lr["nick"], "\u6d4b\u8bd5UTF8")
        self.assertIn("\u6d4b\u8bd5UTF8".encode("utf-8"), ok_utf8_outer["any_bytes"])
        cli_utf8_pw.close()

        # Unknown account returns UTF-8 \u8d26\u53f7\u4e0d\u5b58\u5728
        _, unknown_acc_rej = cli.login("nonexistent_commander", "some-pass")
        self.assertEqual(unknown_acc_rej["loginres"], ht.LOGIN_RES_PASSWORD_ERROR)
        self.assertEqual(unknown_acc_rej["restext"], "\u8d26\u53f7\u4e0d\u5b58\u5728")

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

        # 1. Host creates public 8-slot room on official 8P SHA-1 map (player_open=6 -> slots 6..7 occupied=2 Closed!)
        official_map = next(
            m for m in cluster.maps_catalog.values() if m["is_official"] and m["max_players"] == 8
        )
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "\u51b0\u5929\u51a0\u519b\u623f",
                official_map["key"],
                gamemode=2,
                player_open=6,
            ),
        )
        r_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(r_init["isInit"])
        self.assertEqual(r_init["datatype"], ht.ROOM_INFO_DATATYPE_FULL)
        self.assertEqual(len(r_init["players"]), 8)
        self.assertEqual(r_init["players"][0]["uid"], host.uid)
        self.assertEqual(r_init["players"][0]["isai"], ht.SLOT_ISAI_HUMAN_OR_NONE)
        self.assertEqual(r_init["players"][0]["side"], ht.SIDE_RANDOM_ALL)
        self.assertEqual(r_init["players"][0]["color"], ht.COLOR_RANDOM)
        self.assertEqual(r_init["players"][0]["location"], ht.LOCATION_RANDOM)
        self.assertEqual(r_init["players"][5]["occupied"], ht.SLOT_OCCUPIED_OPEN)
        self.assertEqual(r_init["players"][6]["occupied"], ht.SLOT_OCCUPIED_CLOSED)
        self.assertEqual(r_init["players"][7]["occupied"], ht.SLOT_OCCUPIED_CLOSED)
        host_state = ht.apply_r2g_roominfo_delta(None, r_init)

        # 2. Guest joins by fakeroomid -> Guest gets full datatype=20 isInit=True; Host gets single-slot datatype=1!
        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(r_init["fakeroomid"]),
        )
        g_init = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(g_init["isInit"])
        self.assertEqual(g_init["datatype"], ht.ROOM_INFO_DATATYPE_FULL)
        self.assertEqual(g_init["roomid"], r_init["roomid"])
        guest_state = ht.apply_r2g_roominfo_delta(None, g_init)

        h_join_delta = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertFalse(h_join_delta["isInit"])
        self.assertEqual(h_join_delta["datatype"], 1)
        self.assertEqual(len(h_join_delta["players"]), 1)
        host_state = ht.apply_r2g_roominfo_delta(host_state, h_join_delta)
        self.assertEqual(host_state["players"][0]["uid"], host.uid)
        self.assertEqual(host_state["players"][1]["uid"], guest.uid)

        # 3. Host tries starting (key=43 ROOM_KEY_START_MATCH) before Guest is ready -> ROOM_EVENT_NOT_READY (10)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_START_MATCH, valint1=0, valint2=0),
        )
        not_rdy = ht.decode_r2g_roomevent(host.wait_for(ht.MTYPE_R2G_ROOM_EVENT)["any_bytes"])
        self.assertEqual(not_rdy["eventid"], ht.ROOM_EVENT_NOT_READY)

        # 4. Slot mutations: 0-based sides, colors, locations, teams, Easy AI (valint2=3 -> isai=2) in slot 2, Credits=15000 (key=40), UnitCount=6 (key=40)
        for cli, slot_idx, side, color, loc, team in (
            (host, 0, 0, 1, 0, 1),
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

        # Host adds Easy AI in slot 2 (key=38, valint2=3 -> isai=2), sets AI explicit location=2 & team=1, sets Credits=15000 & UnitCount=6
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
            ht.encode_c2g_change_param(ht.ROOM_KEY_LOCATION, valint1=2, valint2=2),
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_TEAM, valint1=2, valint2=1),
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_PARAM_COMBO, valint1=27, valint2=15000),
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_PARAM_COMBO, valint1=26, valint2=6),
        )

        # Guest marks Ready (key=35, valint1=1, valint2=1), then Host switches to custom .ra2mp map -> must reset Guest ready to 0!
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1),
        )
        time.sleep(0.05)
        for pkt in host.drain_mtype(ht.MTYPE_R2G_ROOM_INFO):
            host_state = ht.apply_r2g_roominfo_delta(host_state, ht.decode_r2g_roominfo(pkt["any_bytes"]))
        for pkt in guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO):
            guest_state = ht.apply_r2g_roominfo_delta(guest_state, ht.decode_r2g_roominfo(pkt["any_bytes"]))
        self.assertEqual(host_state["players"][2]["isai"], ht.SLOT_ISAI_EASY)
        self.assertEqual(host_state["params"][27], 15000)

        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CHANGE_MAP,
                valint1=9,
                valint2=ht.HT_ENGINE_MODE_YR,
                valint3=4,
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
        self.assertEqual(after_map["players"][4]["occupied"], ht.SLOT_OCCUPIED_CLOSED)

        # 5. Guest downloads & unpacks authentic PKZIP + 3.txt + DES-ECB 1.txt custom_urban_duel.ra2mp over HTTP
        st_404, _ = http_bytes(f"{cluster.http_base_url}/maps/custom_urban_duel.map")
        self.assertEqual(st_404, 404)
        st_code, ra2mp_raw = http_bytes(f"{cluster.http_base_url}/maps/custom_urban_duel.ra2mp")
        self.assertEqual(st_code, 200)
        self.assertTrue(ra2mp_raw.startswith(b"PK\x03\x04"))
        self.assertFalse(ht.is_valid_ra2_map_ini(ra2mp_raw))
        unpacked = ht.unpack_ra2mp_archive("custom_urban_duel", ra2mp_raw)
        self.assertEqual(unpacked["ra2mp_ver"], "V2")
        self.assertEqual(unpacked["ares"], 0)
        self.assertIn("1.txt", unpacked["entries"])
        self.assertIn("3.txt", unpacked["entries"])
        self.assertNotIn(b"[Basic]", unpacked["entries"]["1.txt"])
        self.assertTrue(ht.is_valid_ra2_map_ini(unpacked["map_bytes"]))
        expected_sha1 = cluster.maps_catalog["custom_urban_duel"]["sha1"]
        self.assertEqual(hashlib.sha1(unpacked["map_bytes"]).hexdigest(), expected_sha1)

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

        # 6. Guest marks Ready (key=35) -> Host receives single-slot datatype=1 delta -> Host clicks Start (key=43)!
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1),
        )
        rdy_delta_pkt = host.wait_for(
            ht.MTYPE_R2G_ROOM_INFO,
            predicate=lambda p: (
                ht.decode_r2g_roominfo(p["any_bytes"])["datatype"] == 1
                and ht.decode_r2g_roominfo(p["any_bytes"])["players"][0]["isready"] == 1
            ),
        )
        host_state = ht.apply_r2g_roominfo_delta(
            host_state, ht.decode_r2g_roominfo(rdy_delta_pkt["any_bytes"])
        )
        self.assertEqual(host_state["players"][1]["isready"], 1)

        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_START_MATCH, valint1=0, valint2=0),
        )
        # Authentic Step-2 multiplayer pre-launch challenge: mtype=303, eventid=11 (eventint=2 humans)
        pre_mp = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                == ht.ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            )["any_bytes"]
        )
        self.assertEqual(pre_mp["eventint"], 2)
        self.assertEqual(pre_mp["eventtext"], f"{cluster.host}:{cluster.http_port}")
        self.assertEqual(pre_mp["eventint2"], f"{cluster.host}:{cluster.http_port}")
        self.assertEqual(pre_mp["eventint3"], host.uid)
        self.assertEqual(pre_mp["eventint4"], r_init["roomid"])
        self.assertGreater(pre_mp["eventlong1"], 0)
        self.assertTrue(pre_mp["eventtext2"].startswith("mock-tunnel-tok-"))

        # Host requests UDP tunnel ports via HTTP GET /request?clients=2&token=...&timestamp=...&uid=...&r=...&u=...
        u_q = urllib.parse.quote(pre_mp["eventtext3"], safe="")
        tok_q = urllib.parse.quote(pre_mp["eventtext2"], safe="")
        tunnel_url = (
            f"http://{pre_mp['eventtext']}/request"
            f"?clients={pre_mp['eventint']}&token={tok_q}&timestamp={pre_mp['eventlong1']}"
            f"&uid={pre_mp['eventint3']}&r={pre_mp['eventint4']}&u={u_q}"
        )
        t_code, t_raw = http_bytes(tunnel_url)
        self.assertEqual(t_code, 200)
        trimmed_tunnel_resp = t_raw.decode("utf-8").strip()
        self.assertTrue(trimmed_tunnel_resp)
        self.assertEqual(cluster.last_tunnel_requests[-1]["clients"], 2)
        self.assertEqual(cluster.last_tunnel_requests[-1]["uid"], str(host.uid))
        self.assertEqual(cluster.last_tunnel_requests[-1]["r"], str(r_init["roomid"]))

        # Host sends Step-2 confirmation mtype=102, key=42 (valint1=0, valint2=0, valstr=trimmed_tunnel_resp) -> 305!
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CONFIRM_START,
                valint1=0,
                valint2=0,
                valstr=trimmed_tunnel_resp,
            ),
        )
        gs_host = ht.decode_r2g_gamestart(host.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        gs_guest = ht.decode_r2g_gamestart(guest.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        host.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)
        self.assertEqual(gs_host["Seed"], gs_guest["Seed"])
        self.assertEqual(gs_host["PlayerCount"], 2)
        self.assertEqual(gs_host["AIPlayers"], 1)
        self.assertEqual(gs_host["Players"][0]["isai"], ht.SLOT_ISAI_HUMAN_OR_NONE)
        self.assertEqual(gs_host["Players"][2]["isai"], ht.SLOT_ISAI_EASY)
        self.assertEqual(gs_host["Tunnel"], "127.0.0.1")
        self.assertEqual(gs_host["TunnelPort"], cluster.udp_relay.port)

        # 7. Synthesize perspective-rotated spawn.ini for iPad (dotted IPv4) vs Windows (big-endian int32)
        ini_host = ht.synthesize_ht_spawn_ini(gs_host, host.uid, platform="ipad")
        ini_guest = ht.synthesize_ht_spawn_ini(gs_guest, guest.uid, platform="ipad")
        ini_win = ht.synthesize_ht_spawn_ini(gs_host, host.uid, platform="windows")

        self.assertIn(f"[Tunnel]\r\nIp=127.0.0.1\r\nPort={cluster.udp_relay.port}\r\n", ini_host)
        self.assertIn(f"[Tunnel]\r\nIp=2130706433\r\nPort={cluster.udp_relay.port}\r\n", ini_win)
        self.assertIn("Side=0\r\n", ini_host)
        self.assertIn("Ra2Mode=No\r\n", ini_host)
        self.assertIn("GameMode=9\r\n", ini_host)
        self.assertEqual(ht.resolve_ht_makemap_mode(gs_host), 9)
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

        # Reversed human Color + interleaved AI (isai=0 Hard, isai=2 Easy) + random Location (20 & -1) omission parity with MakeSpawn & Assign_Houses
        gs_color_order = dict(
            gs_host,
            Players=[
                {"Nick": "HostC6", "Side": 0, "Color": 6, "Location": 4, "Team": 1, "isai": -1, "Port": 28581, "UID": host.uid},
                {"Nick": "", "Side": 3, "Color": 0, "Location": 20, "Team": 2, "isai": 0, "Port": 28582, "UID": 0},
                {"Nick": "GuestC2", "Side": 8, "Color": 2, "Location": 1, "Team": 1, "isai": -1, "Port": 28583, "UID": guest.uid},
                {"Nick": "", "Side": 7, "Color": 4, "Location": 6, "Team": 2, "isai": 2, "Port": 28584, "UID": 0},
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

        # Mod compatibility guard rejects Ares=1 and GongHui GameMode=4 (while MapMode=2 is valid YR Standard.ini!)
        with self.assertRaises(ValueError):
            ht.synthesize_ht_spawn_ini(dict(gs_host, Ares=1), host.uid)
        with self.assertRaises(ValueError):
            ht.synthesize_ht_spawn_ini(dict(gs_host, GameMode=ht.HT_ENGINE_MODE_GONGHUI), host.uid)
        self.assertIn(
            "GameMode=2\r\n",
            ht.synthesize_ht_spawn_ini(dict(gs_host, GameMode=ht.HT_ENGINE_MODE_YR, MapMode=2), host.uid),
        )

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

        # 9. Post-match return (key=45) resets room waiting state, then kick guest via key=38 SLOT_ACTION_OPEN (1)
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

        # Kick guest via NickMenuSelect (key=38, valint1=1, valint2=SLOT_ACTION_OPEN=1) -> ROOM_EVENT_KICKED (2)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_SLOT_ADMIN, valint1=1, valint2=ht.SLOT_ACTION_OPEN
            ),
        )
        kicked_evt = ht.decode_r2g_roomevent(guest.wait_for(ht.MTYPE_R2G_ROOM_EVENT)["any_bytes"])
        self.assertEqual(kicked_evt["eventid"], ht.ROOM_EVENT_KICKED)

    def test_2p_private_room_incremental_302_datatypes_and_1p_vs_1ai_start(self):
        """Reproduces BOSS real-device 2P private room (The Alamo [2]) + datatype=0..7/21/22 deltas + 1P vs 1AI key=43 start."""
        cluster = self._make_cluster(seed_massive_rooms=4)
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        watcher = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        watcher.login("commander_bravo", "mock-bravo-password")
        host.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        watcher.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        alamo_map = next(
            m for m in cluster.maps_catalog.values() if m["title"] == "The Alamo [2]"
        )
        self.assertEqual(alamo_map["max_players"], 2)

        # 1. Host creates a password-protected private room (ispublic=False, gamemode=2 YR, player_open=2)
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "Alamo Private 1vAI",
                alamo_map["key"],
                password="alamo-secret",
                gamemode=2,
                ispublic=False,
                player_open=2,
            ),
        )
        init_info = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(init_info["isInit"])
        self.assertFalse(init_info["isPublic"])
        self.assertEqual(init_info["datatype"], ht.ROOM_INFO_DATATYPE_FULL)
        self.assertEqual(init_info["mapmaxplayers"], 2)

        # Private room MUST NOT appear in public hall _304RoomList pushes
        watcher.send_bag(
            ht.MTYPE_C2G_NOTIFY_MESSAGE,
            "c2g_NotifyMessage",
            ht.encode_c2g_notify_message(0),
        )
        hall_lists = [
            ht.decode_r2g_roomlist(ht.extract_roomlist_payload(p))
            for p in [watcher.wait_for(ht.MTYPE_R2G_ROOM_LIST)] + watcher.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        ]
        listed_fakes = {r["fakeroomid"] for rl in hall_lists for r in rl["rooms"]}
        self.assertNotIn(init_info["fakeroomid"], listed_fakes)

        # Verify initial 8-slot layout matches live server on 2P map:
        # Slot 0 = Host (occupied=1, isai=-1, side=20, color=20, location=20, isready=1)
        # Slot 1 = Open (occupied=0, uid=0, isai=-1)
        # Slots 2..7 = Closed (occupied=2, uid=0, isai=-1) -- NEVER phantom human players!
        self.assertEqual(init_info["players"][0]["occupied"], ht.SLOT_OCCUPIED_ACTIVE)
        self.assertEqual(init_info["players"][0]["uid"], host.uid)
        self.assertEqual(init_info["players"][0]["isai"], ht.SLOT_ISAI_HUMAN_OR_NONE)
        self.assertEqual(init_info["players"][0]["side"], ht.SIDE_RANDOM_ALL)
        self.assertEqual(init_info["players"][0]["color"], ht.COLOR_RANDOM)
        self.assertEqual(init_info["players"][0]["location"], ht.LOCATION_RANDOM)
        self.assertEqual(init_info["players"][0]["isready"], 1)
        self.assertEqual(init_info["players"][1]["occupied"], ht.SLOT_OCCUPIED_OPEN)
        for closed_idx in range(2, 8):
            self.assertEqual(init_info["players"][closed_idx]["occupied"], ht.SLOT_OCCUPIED_CLOSED)
            self.assertEqual(init_info["players"][closed_idx]["uid"], 0)
            self.assertEqual(init_info["players"][closed_idx]["isai"], ht.SLOT_ISAI_HUMAN_OR_NONE)

        room_cache = ht.apply_r2g_roominfo_delta(None, init_info)

        # 2. Host sends OnMapLoaded (key=44, valint1=2) + server pushes incremental datatype=0, 21, 22 frames (isInit=False)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_SYNC_MAP_INFO,
                valint1=2,
                valint2=0,
                valint3=0,
                valstr="The Alamo [2]",
                is_public=False,
            ),
        )
        sync_pkt = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        room_cache = ht.apply_r2g_roominfo_delta(room_cache, sync_pkt)

        # Inject background single-slot ping delta (datatype=0, 1-element players), params-only delta (21), and map-only delta (22)
        for dt_body, expected_dt, expected_plen in (
            ({"room_id": init_info["roomid"], "datatype": 0, "delay_ms": 23}, 0, 1),
            ({"room_id": init_info["roomid"], "datatype": 21}, 21, 0),
            ({"room_id": init_info["roomid"], "datatype": 22}, 22, 0),
        ):
            st_code, delta_ack = http_json(
                f"{cluster.http_base_url}/mock/room_delta", method="POST", body=dt_body
            )
            self.assertEqual(st_code, 200)
            self.assertEqual(delta_ack["pushed"], 1)
            delta_info = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
            self.assertFalse(delta_info["isInit"])
            self.assertEqual(delta_info["datatype"], expected_dt)
            self.assertEqual(len(delta_info["players"]), expected_plen)
            room_cache = ht.apply_r2g_roominfo_delta(room_cache, delta_info)

        # Incremental deltas MUST preserve all 8 slots, closed slots 2..7, host uid, map, and 29 params!
        self.assertEqual(len(room_cache["players"]), 8)
        self.assertEqual(room_cache["players"][0]["uid"], host.uid)
        self.assertEqual(room_cache["players"][0]["delay"], 23)
        self.assertEqual(room_cache["players"][1]["occupied"], ht.SLOT_OCCUPIED_OPEN)
        for closed_idx in range(2, 8):
            self.assertEqual(room_cache["players"][closed_idx]["occupied"], ht.SLOT_OCCUPIED_CLOSED)
        self.assertEqual(room_cache["map"], alamo_map["key"])
        self.assertEqual(len(room_cache["params"]), 29)

        # 3. Host adds Hard AI in slot 1 (key=38, valint1=1, valint2=5 -> occupied=1, isai=0)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_SLOT_ADMIN,
                valint1=1,
                valint2=ht.SLOT_ACTION_ADD_AI_HARD,
                is_public=False,
            ),
        )
        ai_delta = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertFalse(ai_delta["isInit"])
        self.assertEqual(ai_delta["datatype"], 1)
        self.assertEqual(len(ai_delta["players"]), 1)
        room_cache = ht.apply_r2g_roominfo_delta(room_cache, ai_delta)
        self.assertEqual(room_cache["players"][1]["occupied"], ht.SLOT_OCCUPIED_ACTIVE)
        self.assertEqual(room_cache["players"][1]["uid"], 0)
        self.assertEqual(room_cache["players"][1]["isai"], ht.SLOT_ISAI_HARD)

        # 4. Sending key=40 (ROOM_KEY_PARAM_COMBO) mutates params (datatype=21) and MUST NOT start match;
        #    sending key=43 (ROOM_KEY_START_MATCH) triggers mtype=305 r2g_gameStart for 1P vs 1AI!
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_PARAM_COMBO, valint1=27, valint2=12500, is_public=False
            ),
        )
        param_delta = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertEqual(param_delta["datatype"], ht.ROOM_INFO_DATATYPE_PARAMS_ONLY)
        self.assertEqual(param_delta["players"], [])
        room_cache = ht.apply_r2g_roominfo_delta(room_cache, param_delta)
        self.assertEqual(room_cache["params"][27], 12500)
        self.assertEqual(host.drain_mtype(ht.MTYPE_R2G_GAME_START, quiet_sec=0.05), [])

        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_START_MATCH, valint1=0, valint2=0, is_public=False
            ),
        )
        # Live server replies first with mtype=303, eventid=11 (eventint=1) single-player confirmation challenge!
        pre_1p = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                == ht.ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            )["any_bytes"]
        )
        self.assertEqual(pre_1p["eventint"], 1)
        self.assertEqual(host.drain_mtype(ht.MTYPE_R2G_GAME_START, quiet_sec=0.05), [])

        # Empty valstr="" on key=42 MUST NOT trigger _305GameStart; authentic valstr="0" (@ 0x562f81) triggers 305!
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CONFIRM_START, valint1=0, valint2=0, valstr="", is_public=False
            ),
        )
        self.assertEqual(host.drain_mtype(ht.MTYPE_R2G_GAME_START, quiet_sec=0.05), [])

        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CONFIRM_START, valint1=0, valint2=0, valstr="0", is_public=False
            ),
        )
        gs_1p_ai = ht.decode_r2g_gamestart(host.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        self.assertTrue(gs_1p_ai["isSinglePlayer"])
        self.assertEqual(gs_1p_ai["PlayerCount"], 1)
        self.assertEqual(gs_1p_ai["AIPlayers"], 1)
        self.assertEqual(len(gs_1p_ai["Players"]), 2)
        # Random Side=20 & Color=20 resolved to concrete 0..9 and unique 0..7; Random Location=20 kept as 20 on wire!
        self.assertTrue(0 <= gs_1p_ai["Players"][0]["Side"] <= 9)
        self.assertTrue(0 <= gs_1p_ai["Players"][1]["Side"] <= 9)
        self.assertTrue(0 <= gs_1p_ai["Players"][0]["Color"] <= 7)
        self.assertTrue(0 <= gs_1p_ai["Players"][1]["Color"] <= 7)
        self.assertNotEqual(gs_1p_ai["Players"][0]["Color"], gs_1p_ai["Players"][1]["Color"])
        self.assertEqual(gs_1p_ai["Players"][0]["Location"], ht.LOCATION_RANDOM)
        self.assertEqual(gs_1p_ai["Players"][1]["Location"], ht.LOCATION_RANDOM)
        self.assertEqual(gs_1p_ai["Players"][0]["isai"], ht.SLOT_ISAI_HUMAN_OR_NONE)
        self.assertEqual(gs_1p_ai["Players"][1]["isai"], ht.SLOT_ISAI_HARD)

        # Synthesize 1P vs 1AI spawn.ini: no [Tunnel], no [SpawnLocations] for Location=20, [HouseHandicaps] Multi2=0
        ini_1p_ai = ht.synthesize_ht_spawn_ini(gs_1p_ai, host.uid, platform="ipad")
        self.assertIn("PlayerCount=1\r\n", ini_1p_ai)
        self.assertIn("AIPlayers=1\r\n", ini_1p_ai)
        self.assertIn("Credits=12500\r\n", ini_1p_ai)
        self.assertNotIn("[Tunnel]", ini_1p_ai)
        self.assertNotIn("[SpawnLocations]", ini_1p_ai)
        self.assertIn("[HouseHandicaps]\r\nMulti2=0\r\n", ini_1p_ai)

    def test_friends_presence_private_chat_offline_queue_blacklist_and_room_invites(self):
        """Covers _308FriendInfo MSGType 1..7, 1v1 UTF-8 chat, offline queue, blacklist, and room invites."""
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
                valint3=1 if a_room["isPublic"] else 0,
                valint4=1 if a_room["isStarted"] else 0,
                valstr=a_room["mapname"],
                valstr2=a_room["password"],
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
        self.assertEqual(inv_friend["remark"], f"{a_room['mapname']}10")
        self.assertEqual(inv_friend["chats"][0]["chatdata"], "")
        parsed_inv = ht.parse_friend_room_invite(inv_friend)
        self.assertEqual(parsed_inv["mapName"], a_room["mapname"])
        self.assertTrue(parsed_inv["isPublic"])
        self.assertFalse(parsed_inv["isStarted"])
        self.assertEqual(parsed_inv["password"], "")

        # Bravo accepts invite by calling c2g_JoinRoom(roomID=parsed_inv["roomid"])
        bravo.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(
                parsed_inv["roomid"],
                password=parsed_inv["password"],
                is_public=parsed_inv["isPublic"],
                is_started=parsed_inv["isStarted"],
            ),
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

    def test_ra2mp_des_key_derivation_v2_v3_v1_ares_rules_and_corrupt_html_rejection(self):
        """Verifies exact Ra2mpMAP! DES-ECB key (ce864cb60eb2820a), V2/V3/V1/UTF16/rules, and 3,647 B HTML rejection."""
        # 1. Disassembled key derivation (0x522a20 XOR fold + 0x522860 bit-reverse) & NIST FIPS 46-3 vector
        self.assertEqual(ht.derive_ra2mp_des_key("Ra2mpMAP!"), bytes.fromhex("ce864cb60eb2820a"))
        self.assertEqual(ht.derive_ra2mp_des_key("159-*3PL"), bytes.fromhex("8cac9cb454cc0a32"))
        nist_ct = ht.des_ecb_crypt(bytes.fromhex("0123456789ABCDEF"), bytes.fromhex("133457799BBCDFF1"))
        self.assertEqual(nist_ct, bytes.fromhex("85E813540F0AB405"))
        self.assertEqual(
            ht.des_ecb_crypt(nist_ct, bytes.fromhex("133457799BBCDFF1"), decrypt=True),
            bytes.fromhex("0123456789ABCDEF"),
        )

        _, raw_map = ht.build_synthetic_map_bytes("Ra2mp Cipher Suite [4]", max_players=4)
        self.assertTrue(ht.is_valid_ra2_map_ini(raw_map))

        # 2. V2 without 3.txt defaults to Ra2mpVer="V2" (@ 0x527310) + UTF-16LE BOM 1.txt (@ 0x5273b6)
        utf16_map = b"\xff\xfe" + raw_map.decode("utf-8").encode("utf-16-le")
        pkg_v2_no3 = ht.pack_ra2mp_archive("utf16_v2.ra2mp", utf16_map, ra2mp_ver="V2", include_3txt=False)
        unp_v2 = ht.unpack_ra2mp_archive(pkg_v2_no3)
        self.assertEqual(unp_v2["ra2mp_ver"], "V2")
        self.assertEqual(unp_v2["map_bytes"], raw_map)

        # 3. V3 (DES-ECB + 8-byte [tag, uint32_le uncomp_len] + RFC 1950 zlib) + ck1i/ck2i/i2.ini rule merges
        pkg_v3 = ht.pack_ra2mp_archive(
            "rules_v3.ra2mp",
            raw_map,
            "Rules V3 [4]",
            ra2mp_ver="V3",
            ares=1,
            extra_files={
                "ck1i.txt": b"[General]\r\nCustomRuleCK1=yes\r\n",
                "ck2i.txt": b"[General]\r\nCustomRuleCK2=yes\r\n",
                "i1.ini": b"[General]\r\nTierMode=1\r\n",
                "i2.ini": b"[General]\r\nTierMode=2\r\n",
            },
        )
        params_rules = list(ht.DEFAULT_PARAMS_30)
        params_rules[18] = 1
        params_rules[19] = 1
        params_rules[29] = 1  # [ecx+0x7c] @ 0x528b36: 0-based index 29 -> i2.ini!
        unp_v3 = ht.unpack_ra2mp_archive("rules_v3.ra2mp", pkg_v3, params=params_rules)
        self.assertEqual(unp_v3["ra2mp_ver"], "V3")
        self.assertEqual(unp_v3["ares"], 1)
        self.assertEqual(unp_v3["map_bytes"], raw_map)
        self.assertEqual(unp_v3["cini_files"], [])  # V2/V3 MakeMap never emits CINI!
        self.assertIn(b"CustomRuleCK1=yes", unp_v3["merged_map_bytes"])
        self.assertIn(b"CustomRuleCK2=yes", unp_v3["merged_map_bytes"])
        self.assertIn(b"TierMode=2", unp_v3["merged_map_bytes"])
        self.assertNotIn(b"TierMode=1", unp_v3["merged_map_bytes"])

        pkg_v4 = ht.pack_ra2mp_archive(
            "rules_v4.ra2mp",
            raw_map,
            "Rules V4 [4]",
            ra2mp_ver="V4",
            extra_files={
                "ck1i.txt": b"[General]\r\nCustomRuleCK1=yes\r\n",
                "ck2i.txt": b"[General]\r\nCustomRuleCK2=yes\r\n",
                "i1.ini": b"[General]\r\nTierMode=1\r\n",
                "i2.ini": b"[General]\r\nTierMode=2\r\n",
            },
        )
        unp_v4 = ht.unpack_ra2mp_archive("rules_v4.ra2mp", pkg_v4, params=params_rules)
        self.assertEqual(unp_v4["cini_files"], ["ck1i.txt", "ck2i.txt", "i2.ini"])

        # 4. V1 plaintext 1.txt (@ 0x5273fc)
        pkg_v1 = ht.pack_ra2mp_archive("plain_v1.ra2mp", raw_map, ra2mp_ver="V1")
        unp_v1 = ht.unpack_ra2mp_archive(pkg_v1)
        self.assertEqual(unp_v1["ra2mp_ver"], "V1")
        self.assertIn(b"[Map]", unp_v1["entries"]["1.txt"])
        self.assertEqual(unp_v1["map_bytes"], raw_map)

        # 5. Legacy /Map.aspx returns 3,647-byte HTTP 200 HTML trap and MUST fail is_valid_ra2_map_ini
        cluster = self._make_cluster(seed_massive_rooms=0)
        trap_code, trap_raw = http_bytes(f"{cluster.http_base_url}/Map.aspx?fn=custom_desert_v3.ra2mp")
        self.assertEqual(trap_code, 200)
        self.assertEqual(len(trap_raw), 3647)
        self.assertFalse(ht.is_valid_ra2_map_ini(trap_raw))

    def test_4p_multiplayer_guest_join_verbatim_ra2mp_url_spectator_and_locked_params(self):
        """Reproduces 4P guest join on '*.ra2mp' room, verbatim URL fetch, [IsSpectator], and params[i]==2/3."""
        cluster = self._make_cluster(seed_massive_rooms=2)
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        g1 = self._connect(cluster.host, cluster.primary_tcp_port)
        g2 = self._connect(cluster.host, cluster.primary_tcp_port)
        g3 = self._connect(cluster.host, cluster.primary_tcp_port)

        host.login("commander_alpha", "mock-alpha-password")
        g1.login("commander_bravo", "mock-bravo-password")
        g2.login("commander_charlie", "mock-charlie-password")
        g3.login("guest_delta_4p", md5_hex := hashlib.md5(b"mock-delta-password").hexdigest())
        for c in (host, g1, g2, g3):
            c.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        # Host creates 4P room with mapKey ALREADY ending in '.ra2mp' and locked rules (params[1]=2 off, params[3]=3 on)
        locked_params = list(ht.DEFAULT_PARAMS_29)
        locked_params[1] = 2   # Map-locked Crates = OFF -> MUST emit Crates=No (@ 0x52972c)!
        locked_params[3] = 3   # Map-locked Superweapons = ON -> MUST emit Superweapons=Yes!
        locked_params[24] = 1  # game_version = 1 (@ 0x529570)
        locked_params[25] = 1  # ally_repair = true (@ 0x5295f8)
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "4P Verbatim RA2MP Room",
                "custom_desert_v3.ra2mp",
                gamemode=ht.HT_ENGINE_MODE_YR,
                mapmode=4,
                params=locked_params,
                player_open=4,
            ),
        )
        r_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertEqual(r_init["map"], "custom_desert_v3.ra2mp")

        # All 3 guests join by display fakeroomid
        for guest in (g1, g2, g3):
            guest.send_bag(
                ht.MTYPE_C2G_JOIN_ROOM,
                "c2g_JoinRoom",
                ht.encode_c2g_join_room(r_init["fakeroomid"]),
            )
            gi = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
            self.assertEqual(gi["map"], "custom_desert_v3.ra2mp")

        # Double-extension URLs MUST 404; verbatim <MapURL><mapKey> MUST 200 and unpack V3 DES-ECB + Zlib
        c_bad1, _ = http_bytes(f"{cluster.http_base_url}/maps/custom_desert_v3.ra2mp.map")
        c_bad2, _ = http_bytes(f"{cluster.http_base_url}/maps/custom_desert_v3.ra2mp.ra2mp")
        self.assertEqual(c_bad1, 404)
        self.assertEqual(c_bad2, 404)
        c_ok, v3_pkg = http_bytes(f"{cluster.http_base_url}/maps/{r_init['map']}")
        self.assertEqual(c_ok, 200)
        v3_unpacked = ht.unpack_ra2mp_archive(r_init["map"], v3_pkg)
        self.assertEqual(v3_unpacked["ra2mp_ver"], "V3")
        self.assertTrue(ht.is_valid_ra2_map_ini(v3_unpacked["map_bytes"]))

        # Assign colors matching BOSS Match 2 non-monotonic colors (3, 7, 1, 2) + make g2 (Color=1 -> Multi1!) Spectator (Side=10)
        for cli, slot_idx, side, color in (
            (host, 0, 2, 3),
            (g1, 1, 8, 7),
            (g2, 2, ht.SIDE_SPECTATOR, 1),
            (g3, 3, 2, 2),
        ):
            cli.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(ht.ROOM_KEY_SIDE, valint1=slot_idx, valint2=side),
            )
            cli.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(ht.ROOM_KEY_COLOR, valint1=slot_idx, valint2=color),
            )
        for idx, guest in enumerate((g1, g2, g3), start=1):
            guest.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=idx, valint2=1),
            )
        time.sleep(0.08)
        for c in (host, g1, g2, g3):
            c.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)

        # Host runs 2-step 4P launch (key=43 -> eventid=11 clients=4 -> HTTP /request -> key=42 -> 305)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_START_MATCH, valint1=0, valint2=0),
        )
        pre4 = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                == ht.ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            )["any_bytes"]
        )
        self.assertEqual(pre4["eventint"], 4)
        _, t_body = http_bytes(
            f"http://{pre4['eventtext']}/request?clients=4&token={pre4['eventtext2']}"
            f"&timestamp={pre4['eventlong1']}&uid={pre4['eventint3']}&r={pre4['eventint4']}&u=Alpha"
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CONFIRM_START, valint1=0, valint2=0, valstr=t_body.decode("utf-8").strip()
            ),
        )

        gs_by_uid = {
            c.uid: ht.decode_r2g_gamestart(c.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
            for c in (host, g1, g2, g3)
        }
        # Color order ascending: g2(Color=1 -> Multi1, Spectator!), g3(Color=2 -> Multi2), host(Color=3 -> Multi3), g1(Color=7 -> Multi4)
        ini_g3 = ht.synthesize_ht_spawn_ini(gs_by_uid[g3.uid], g3.uid, platform="ipad")
        ini_spec = ht.synthesize_ht_spawn_ini(gs_by_uid[g2.uid], g2.uid, platform="ipad")
        for ini_txt in (ini_g3, ini_spec):
            self.assertIn("PlayerCount=4\r\n", ini_txt)
            self.assertIn("GameMode=4\r\n", ini_txt)
            self.assertIn("Crates=No\r\n", ini_txt)
            self.assertIn("Superweapons=Yes\r\n", ini_txt)
            self.assertIn("game_version=1\r\n", ini_txt)
            self.assertIn("ally_repair=true\r\n", ini_txt)
            self.assertNotIn("[SpawnLocations]", ini_txt)
            self.assertIn("[IsSpectator]\r\nMulti1=Yes\r\n", ini_txt)
        self.assertIn("IsSpectator=False\r\nColor=2\r\n", ini_g3.split("[Other1]", 1)[0])
        self.assertIn("Side=0\r\nIsSpectator=True\r\nColor=1\r\n", ini_spec.split("[Other1]", 1)[0])
        self.assertIn("[Other3]\r\n", ini_g3)

    def test_v16_guest_ready_unready_ready_toggle_and_public_password_ispublic_routing(self):
        """Verifies key=35 Ready->Unready->Ready toggle and public password room isPublic=True shard routing."""
        cluster = self._make_cluster(seed_massive_rooms=0, strict_room_is_public_routing=True)
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        guest = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        guest.login("commander_bravo", "mock-bravo-password")
        host.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        # Public hall room WITH a password still has r2g_roominfo.isPublic == True on live HTPlatform!
        official_map = next(m for m in cluster.maps_catalog.values() if m["is_official"] and m["max_players"] == 8)
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "Public Locked Hall Room",
                official_map["key"],
                password="pub-password-77",
                ispublic=True,
                player_open=4,
            ),
        )
        h_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(h_init["isInit"])
        self.assertTrue(h_init["isPublic"])

        # Guest joins by display fakeroomid passing is_public=False in JoinRoom (direct number join),
        # and MUST adopt authoritative g_init['isPublic'] == True from _302RoomInfo!
        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(h_init["fakeroomid"], password="pub-password-77", is_public=False),
        )
        g_init = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(g_init["isInit"])
        self.assertTrue(g_init["isPublic"])
        guest_state = ht.apply_r2g_roominfo_delta(None, g_init)
        host_state = ht.apply_r2g_roominfo_delta(
            h_init, ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        self.assertEqual(guest_state["players"][1]["isready"], 0)

        # Incremental datatype=0..7 and datatype=20 (isInit=False with omitted tag 14) MUST preserve isPublic=True
        omit_pub_refresh = ht.decode_r2g_roominfo(
            ht.pb_field_varint(1, h_init["roomid"])
            + ht.pb_field_varint(11, ht.ROOM_INFO_DATATYPE_FULL)
        )
        self.assertFalse(omit_pub_refresh["has_isPublic"])
        merged_after_refresh = ht.apply_r2g_roominfo_delta(guest_state, omit_pub_refresh)
        self.assertTrue(merged_after_refresh["isPublic"])

        # 1. Mismatched is_public=False on mtype=102 key=35 is dropped silently by strict shard routing
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1, is_public=False
            ),
        )
        self.assertEqual(guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO, quiet_sec=0.06), [])

        # 2. Authentic v2.0 Ready (key=35, valint2=1) -> duplicate valint2=1 no-op -> Unready (valint2=0) -> Ready
        for send_v2, expected_ready in ((1, 1), (0, 0), (1, 1)):
            guest.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(
                    ht.ROOM_KEY_GUEST_READY,
                    valint1=1,
                    valint2=send_v2,
                    is_public=guest_state["isPublic"],
                ),
            )
            g_delta = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
            h_delta = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
            for delta in (g_delta, h_delta):
                self.assertFalse(delta["isInit"])
                self.assertEqual(delta["datatype"], 1)
                self.assertEqual(len(delta["players"]), 1)
                self.assertEqual(delta["players"][0]["isready"], expected_ready)
            guest_state = ht.apply_r2g_roominfo_delta(guest_state, g_delta)
            host_state = ht.apply_r2g_roominfo_delta(host_state, h_delta)
            self.assertEqual(guest_state["players"][1]["isready"], expected_ready)
            self.assertEqual(host_state["players"][1]["isready"], expected_ready)

    def test_v16_room_announcement_delta_preservation_and_utf8_room_chat_contract(self):
        """Verifies _302 announce preservation, key=49 VIP<=20c -> eventid=23, and key=46<=30c+2s -> eventid=16 raw body."""
        cluster = self._make_cluster(seed_massive_rooms=0, enforce_room_chat_cooldown=True)
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        guest = self._connect(cluster.host, cluster.primary_tcp_port)
        late = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        guest.login("commander_bravo", "mock-bravo-password")
        late.login("commander_charlie", "mock-charlie-password")
        for c in (host, guest, late):
            c.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        official_map = next(m for m in cluster.maps_catalog.values() if m["is_official"] and m["max_players"] == 8)
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room("Chat & Announce Room", official_map["key"], ispublic=True),
        )
        r_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(r_init["fakeroomid"]),
        )
        g_state = ht.apply_r2g_roominfo_delta(
            None, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)

        # 1. Guest (non-host) trying key=49 MUST NOT change room announcement
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_ANNOUNCE, valstr="Unauthorized", is_public=True),
        )
        self.assertEqual(host.drain_mtype(ht.MTYPE_R2G_ROOM_EVENT, quiet_sec=0.05), [])

        # 2. Host (VIP) sets UTF-8 announcement >20 chars -> truncated to 20 chars & pushed via 303 eventid=23
        long_announce = "\u6b22\u8fce\u6765\u5230\u51b0\u5929\u623f\u7981\u6b62\u5077\u5bb6ABCDEFGHIJ"
        self.assertGreater(len(long_announce), 20)
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_ANNOUNCE, valstr=long_announce, is_public=True),
        )
        for cli in (host, guest):
            ann_evt = ht.decode_r2g_roomevent(
                cli.wait_for(
                    ht.MTYPE_R2G_ROOM_EVENT,
                    predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                    == ht.ROOM_EVENT_ANNOUNCEMENT,
                )["any_bytes"]
            )
            self.assertEqual(ann_evt["eventtext"], long_announce[:20])
        g_state["announce"] = long_announce[:20]

        # Late joiner receives announce in datatype=20 isInit=True _302RoomInfo, and subsequent deltas preserve it!
        late.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(r_init["fakeroomid"]),
        )
        late_init = ht.decode_r2g_roominfo(late.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertEqual(late_init["announce"], long_announce[:20])
        late_state = ht.apply_r2g_roominfo_delta(None, late_init)
        for dt in (0, 21, 22):
            cluster.push_room_delta(r_init["roomid"], dt, delay_ms=19)
            d_pkt = ht.decode_r2g_roominfo(late.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
            late_state = ht.apply_r2g_roominfo_delta(late_state, d_pkt)
            self.assertEqual(late_state["announce"], long_announce[:20])
        host.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)

        # 3. Room Chat (key=46 -> 303 eventid=16): raw message body in eventtext (tag 2), sender nick in eventtext2 (tag 4)
        raw_chat_35 = "\u51c6\u5907\u5f00\u5c40\u4e86\uff011234567890ABCDEFGHIJKLMNOPQRSTUV"
        self.assertGreater(len(raw_chat_35), 30)
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_CHAT, valstr=raw_chat_35, is_public=True),
        )
        for cli in (host, guest, late):
            c_evt = ht.decode_r2g_roomevent(
                cli.wait_for(
                    ht.MTYPE_R2G_ROOM_EVENT,
                    predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                    == ht.ROOM_EVENT_CHAT,
                )["any_bytes"]
            )
            self.assertEqual(c_evt["eventtext"], raw_chat_35[:30])
            self.assertNotIn(":", c_evt["eventtext"])
            self.assertEqual(c_evt["eventtext2"], "\u6307\u6325\u5b98Bravo")
            parsed_chat = ht.parse_room_chat_event(c_evt)
            self.assertFalse(parsed_chat["isSystem"])
            self.assertEqual(parsed_chat["senderNickname"], "\u6307\u6325\u5b98Bravo")
            self.assertEqual(parsed_chat["text"], raw_chat_35[:30])

        # Immediate second chat within 2.0s anti-spam cooldown MUST be dropped
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_CHAT, valstr="Spam within 2s", is_public=True),
        )
        self.assertEqual(host.drain_mtype(ht.MTYPE_R2G_ROOM_EVENT, quiet_sec=0.06), [])

        # System room notice (eventid=16, empty eventtext2) parses as isSystem=True
        self.assertEqual(cluster.push_room_system_chat(r_init["roomid"], "System fairness check passed"), 3)
        sys_evt = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                == ht.ROOM_EVENT_CHAT,
            )["any_bytes"]
        )
        sys_parsed = ht.parse_room_chat_event(sys_evt)
        self.assertTrue(sys_parsed["isSystem"])
        self.assertEqual(sys_parsed["senderNickname"], "")
        self.assertEqual(sys_parsed["text"], "System fairness check passed")

    def test_v16_3p_4ai_closed_slot_and_ephemeral_tunnel_vports_no_5th_ai(self):
        """Reproduces 3P + 4AI + 1 Closed/Open slot with ephemeral ports (12009, 18580, 8361) and AIPlayers=4."""
        cluster = self._make_cluster(
            seed_massive_rooms=0,
            tunnel_vports=(12009, 18580, 8361),
        )
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        g1 = self._connect(cluster.host, cluster.primary_tcp_port)
        g2 = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        g1.login("commander_bravo", "mock-bravo-password")
        g2.login("commander_charlie", "mock-charlie-password")
        for c in (host, g1, g2):
            c.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        map8 = next(m for m in cluster.maps_catalog.values() if m["is_official"] and m["max_players"] == 8)
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room("3P vs 4AI Ephemeral Tunnel", map8["key"], gamemode=1, player_open=7),
        )
        r_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        # Slot 7 is CLOSED (occupied=2), slots 0..6 open/active
        self.assertEqual(r_init["players"][7]["occupied"], ht.SLOT_OCCUPIED_CLOSED)

        for g in (g1, g2):
            g.send_bag(
                ht.MTYPE_C2G_JOIN_ROOM,
                "c2g_JoinRoom",
                ht.encode_c2g_join_room(r_init["fakeroomid"]),
            )
            g.wait_for(ht.MTYPE_R2G_ROOM_INFO)

        # Configure 3 humans (Colors 0, 2, 4; Team 1) + 4 Hard AIs in slots 3..6 (Colors 1, 3, 5, 6; Team 2), slot 7 stays Closed!
        for cli, slot_idx, side, col in ((host, 0, 3, 0), (g1, 1, 2, 2), (g2, 2, 1, 4)):
            for key, val in ((ht.ROOM_KEY_SIDE, side), (ht.ROOM_KEY_COLOR, col), (ht.ROOM_KEY_TEAM, 1)):
                cli.send_bag(
                    ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                    "c2g_ChangeParam",
                    ht.encode_c2g_change_param(key, valint1=slot_idx, valint2=val),
                )
        for ai_slot, ai_side, ai_col in ((3, 3, 1), (4, 4, 3), (5, 5, 5), (6, 2, 6)):
            host.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(
                    ht.ROOM_KEY_SLOT_ADMIN, valint1=ai_slot, valint2=ht.SLOT_ACTION_ADD_AI_HARD
                ),
            )
            for key, val in ((ht.ROOM_KEY_SIDE, ai_side), (ht.ROOM_KEY_COLOR, ai_col), (ht.ROOM_KEY_TEAM, 2)):
                host.send_bag(
                    ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                    "c2g_ChangeParam",
                    ht.encode_c2g_change_param(key, valint1=ai_slot, valint2=val),
                )

        g1.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1),
        )
        g2.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=2, valint2=1),
        )
        time.sleep(0.08)
        for c in (host, g1, g2):
            c.drain_mtype(ht.MTYPE_R2G_ROOM_INFO)

        # Start 3P + 4AI match -> eventid=11 (clients=3) -> HTTP /request -> [12009, 18580, 8361] -> key=42 -> 305!
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_START_MATCH, valint1=0, valint2=0),
        )
        pre3 = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                == ht.ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            )["any_bytes"]
        )
        self.assertEqual(pre3["eventint"], 3)
        _, t_raw = http_bytes(
            f"http://{pre3['eventtext']}/request?clients=3&token={pre3['eventtext2']}"
            f"&timestamp={pre3['eventlong1']}&uid={pre3['eventint3']}&r={pre3['eventint4']}&u=Alpha"
        )
        self.assertEqual(json.loads(t_raw.decode("utf-8")), [12009, 18580, 8361])
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CONFIRM_START, valint1=0, valint2=0, valstr=t_raw.decode("utf-8").strip()
            ),
        )

        gs_g1 = ht.decode_r2g_gamestart(g1.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        self.assertEqual(gs_g1["PlayerCount"], 3)
        self.assertEqual(gs_g1["AIPlayers"], 4)
        self.assertEqual(len(gs_g1["Players"]), 7)
        self.assertEqual([gs_g1["Players"][i]["Port"] for i in range(3)], [12009, 18580, 8361])

        ini_g1 = ht.synthesize_ht_spawn_ini(gs_g1, g1.uid, platform="ipad")
        self.assertIn("PlayerCount=3\r\n", ini_g1)
        self.assertIn("AIPlayers=4\r\n", ini_g1)
        self.assertIn("Port=18580\r\n", ini_g1.split("[Other1]", 1)[0])
        self.assertIn("Ip=0.0.0.0\r\nPort=12009\r\n", ini_g1.split("[Other1]", 1)[1].split("[Other2]", 1)[0])
        self.assertIn("Ip=0.0.0.0\r\nPort=8361\r\n", ini_g1.split("[Other2]", 1)[1])
        self.assertIn("Multi4=0\r\nMulti5=0\r\nMulti6=0\r\nMulti7=0\r\n", ini_g1)
        self.assertNotIn("Multi8", ini_g1)

        # Even if a server/codec emits an 8th trailing proto3 default entry (UID=0, isai=0) while AIPlayers=4,
        # synthesize_ht_spawn_ini MUST honor AIPlayers=4 and NEVER inflate to AIPlayers=5 (Multi8)!
        gs_with_trailing_default = dict(
            gs_g1,
            Players=[*gs_g1["Players"], {"Nick": "", "Side": 0, "Color": 7, "Location": 20, "Team": 0, "isai": 0, "Port": 0, "UID": 0}],
        )
        ini_guarded = ht.synthesize_ht_spawn_ini(gs_with_trailing_default, g1.uid, platform="ipad")
        self.assertIn("AIPlayers=4\r\n", ini_guarded)
        self.assertNotIn("Multi8", ini_guarded)

        # Verify UDP Tunnel Relay forwards frames across ephemeral ports 18580 <-> 12009 <-> 8361
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s1, socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM
        ) as s2, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s3:
            for s, vp in ((s1, 12009), (s2, 18580), (s3, 8361)):
                s.settimeout(2.0)
                s.sendto(struct.pack("<HH", vp, 0), (gs_g1["Tunnel"], gs_g1["TunnelPort"]))
            time.sleep(0.03)
            s2.sendto(struct.pack("<HH", 18580, 12009) + b"LOAD_PCT_75", (gs_g1["Tunnel"], gs_g1["TunnelPort"]))
            s2.sendto(struct.pack("<HH", 18580, 8361) + b"LOAD_PCT_75", (gs_g1["Tunnel"], gs_g1["TunnelPort"]))
            self.assertEqual(s1.recvfrom(256)[0][4:], b"LOAD_PCT_75")
            self.assertEqual(s3.recvfrom(256)[0][4:], b"LOAD_PCT_75")

    def test_v17_makemap_inifile_byte_exact_serialization_and_tunnel_crc32_vectors(self):
        """Verify byte-exact HTIniFile, MakeMap INI2 rule order, double-CRLF EOF, and golden CRC32 vectors."""
        # 1. Asset-free golden vector S1_Synthetic: comments, '+' anonymous keys ($BA$), in-place replace,
        #    valueless key ('FlagOnly='), case-sensitive sections/keys, and double-CRLF EOF (0x5edf7e + 0x5edfa2).
        syn_base = (
            b"; header comment\r\n"
            b"[Basic]\r\n"
            b"Name = Test Map ; inline\r\n"
            b"Player = 1\r\n\r\n"
            b"[Animations]\r\n"
            b"+ = ANIM1\r\n"
            b"+=ANIM2\r\n\r\n"
            b"[Basic]\r\n"
            b"Player = 2\r\n"
            b"FlagOnly\r\n"
        )
        syn_overlay = (
            b"[MultiplayerDialogSettings]\r\n"
            b"AlliesAllowed=yes\r\n"
            b"[Basic]\r\n"
            b"NewKey = 99\r\n"
        )
        p_allies = [0] * 29
        p_allies[8] = 1
        mp_syn = ht.synthesize_ht_mp_dat(
            syn_base,
            params=p_allies,
            map_mode=1,
            ini2_overrides={"Allies Allowed.ini": syn_overlay, "Standard.ini": b""},
        )
        expected_syn = (
            b"[Basic]\r\n"
            b"Name=Test Map\r\n"
            b"Player=2\r\n"
            b"FlagOnly=\r\n"
            b"NewKey=99\r\n\r\n"
            b"[Animations]\r\n"
            b"+=ANIM1\r\n"
            b"+=ANIM2\r\n\r\n"
            b"[MultiplayerDialogSettings]\r\n"
            b"AlliesAllowed=yes\r\n\r\n\r\n"
        )
        self.assertEqual(mp_syn, expected_syn)
        self.assertEqual(len(mp_syn), 144)
        self.assertEqual(zlib.crc32(mp_syn) & 0xFFFFFFFF, 0xA17570D9)

        # 2. BuildIniList exact evaluation order (15, 20, 16, 9, 4, 8, 10, 17 + mapmode; 18/19/22 ignored!)
        all_ones = [1] * 29
        self.assertEqual(
            ht.build_ht_makemap_ini_list(all_ones, map_mode=7),
            [
                "Standard.ini",
                "Standard.ini",
                "Standard.ini",
                "No Spawn Previews.ini",
                "Brutal AI.ini",
                "Allies Allowed.ini",
                "No Dog Engi Eat.ini",
                "No_France.ini",
                "Meat Grinder.ini",
            ],
        )
        # Map-locked OFF (value 2) and negative -1 must NOT match signed (v % 2 == 1)
        even_and_neg = [2] * 29
        even_and_neg[4] = -1
        self.assertEqual(ht.build_ht_makemap_ini_list(even_and_neg, map_mode=11), ["PickBox.ini"])

        # 3. .ra2mp fake FF FE anti-editor BOM over GB2312 (0x5273b6 + 0x527620)
        # Pure-ASCII source literal for GB2312 bytes \xba\xec\xbe\xaf ("HongJing")
        gb_comment_and_body = (
            b"\xff\xfe; \xbd\xa8\xd4\xec\xb3\xa7\r\n"
            b"[Basic]\r\nName=\xba\xec\xbe\xaf\r\n"
        )
        mp_ra2mp = ht.synthesize_ht_mp_dat(
            gb_comment_and_body, params=[0] * 29, map_mode=1, is_ra2mp_v2_v3=True
        )
        self.assertEqual(mp_ra2mp, b"[Basic]\r\nName=\xba\xec\xbe\xaf\r\n\r\n\r\n")

        # 4. GF(2) crc32_ieee_combine matches direct zlib.crc32 chaining bit-for-bit
        fake_spawner = b"SPAWNER_XDP_TEST_PAYLOAD" * 31
        direct_k = ht.compute_cncnet_tunnel_xor_key(mp_syn, fake_spawner, game_id=23171827)
        combined_k = ht.compute_cncnet_tunnel_xor_key(
            mp_syn,
            None,
            game_id=23171827,
            spawner_xdp_crc32=zlib.crc32(fake_spawner) & 0xFFFFFFFF,
            spawner_xdp_size=len(fake_spawner),
        )
        self.assertEqual(direct_k, combined_k)

        # 5. Conditional read-only verification against local HTPlatform INI2/Map assets when present
        ra2_asset_root = os.environ.get("RA2_HT_ASSET_ROOT", "/workspace/ra2-dl/ht/x_all/RA2")
        ini2_dir = os.path.join(ra2_asset_root, "INI2")
        off_dir = os.path.join(ra2_asset_root, "Map", "Official")
        if os.path.isdir(ini2_dir) and os.path.isdir(off_dir):
            with open(os.path.join(off_dir, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), "rb") as mf:
                m_aaa = mf.read()
            for overrides, mm, gid, exp_len, exp_c1, exp_c2, exp_xk in (
                ({}, 1, 23171827, 115335, 0xB8B74329, 0x4F03B639, 0x4F03B79A),
                ({8: 1}, 1, 23171827, 115408, 0x100EA82F, 0x33BBA233, 0x33BBA394),
                ({4: 1, 8: 1, 9: 1, 10: 1, 17: 1}, 7, 23171827, 282755, 0x74A71897, 0x528625CE, 0x5286272F),
                ({8: 1}, 11, 23156659, 116882, 0x8DB70D5E, 0x8A66C11F, 0x8A66C280),
            ):
                par = [0] * 29
                for k_idx, k_val in overrides.items():
                    par[k_idx] = k_val
                mp_out = ht.synthesize_ht_mp_dat(m_aaa, params=par, map_mode=mm, ini2_dir=ini2_dir)
                self.assertEqual(len(mp_out), exp_len)
                res = ht.compute_cncnet_tunnel_xor_key(mp_out, None, game_id=gid)
                self.assertEqual(res["mp_dat_crc32"], exp_c1)
                self.assertEqual(res["combined_crc32"], exp_c2)
                self.assertEqual(res["xor_key"], exp_xk)

            with open(os.path.join(off_dir, "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"), "rb") as mf2:
                m_e95 = mf2.read()
            for overrides, exp_len, exp_c1 in (
                ({}, 246961, 0xE87CAAC5),
                ({8: 1}, 247034, 0x8D5552D7),
                ({4: 1, 8: 1}, 413210, 0x260CA323),
            ):
                par = [0] * 29
                for k_idx, k_val in overrides.items():
                    par[k_idx] = k_val
                mp_out = ht.synthesize_ht_mp_dat(m_e95, params=par, map_mode=1, ini2_dir=ini2_dir)
                self.assertEqual(len(mp_out), exp_len)
                self.assertEqual(zlib.crc32(mp_out) & 0xFFFFFFFF, exp_c1)

    def test_v18_gamemode_vs_mapmode_roominfo_parity_params29_and_0102c_vectors(self):
        """Covers v1.8 GameMode vs MapMode across _302/_304/_305/key=36, 0102-c Team Alliance vectors, and Map/Official."""
        cluster = self._make_cluster(seed_massive_rooms=0)
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        guest = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        guest.login("commander_bravo", "mock-bravo-password")
        host.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        # 1. Create room with YR engine variant (gamemode=2) and Team Alliance scenario ruleset (mapmode=9)
        arctic_meta = next(
            m for m in cluster.maps_catalog.values() if m["is_official"] and m["max_players"] == 8
        )
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "0102c Arctic Team Alliance",
                arctic_meta["key"],
                gamemode=ht.HT_ENGINE_MODE_YR,
                mapmode=9,
                player_open=8,
            ),
        )
        r_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        # _302RoomInfo tag 4 gamemode = engine variant (2=YR), tag 8 maptype = scenario ruleset mode (9=Team Alliance)!
        self.assertEqual(r_init["gamemode"], ht.HT_ENGINE_MODE_YR)
        self.assertEqual(r_init["maptype"], 9)
        self.assertFalse(ht.is_ht_room_unsupported_mod(r_init))

        # _304RoomList pushes matching tag 5 gamemode=2 and tag 4 maptype=9
        rl_pkt = ht.decode_r2g_roomlist(ht.extract_roomlist_payload(guest.wait_for(ht.MTYPE_R2G_ROOM_LIST)))
        rl_item = next(r for r in rl_pkt["rooms"] if r["roomid"] == r_init["roomid"])
        self.assertEqual(rl_item["gamemode"], ht.HT_ENGINE_MODE_YR)
        self.assertEqual(rl_item["maptype"], 9)
        self.assertFalse(ht.is_ht_room_unsupported_mod(rl_item))

        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(r_init["fakeroomid"]),
        )
        g_state = ht.apply_r2g_roominfo_delta(
            None, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)

        # 2. key=36 (0x24) ModeSelect changes engine variant to Classic RA2 (valint2=1) while keeping mapMode=9 (valint1=9),
        #    then back to YR (valint2=2) + Team Alliance (valint1=9); datatype=22 delta preserves both!
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CHANGE_MAP,
                valint1=9,
                valint2=ht.HT_ENGINE_MODE_RA2_CLASSIC,
                valint3=8,
                valstr=arctic_meta["key"],
            ),
        )
        ra2_info = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        self.assertEqual(ra2_info["gamemode"], ht.HT_ENGINE_MODE_RA2_CLASSIC)
        self.assertEqual(ra2_info["maptype"], 9)

        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CHANGE_MAP,
                valint1=9,
                valint2=ht.HT_ENGINE_MODE_YR,
                valint3=8,
                valstr=arctic_meta["key"],
            ),
        )
        yr_info = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        g_state = ht.apply_r2g_roominfo_delta(g_state, yr_info)
        self.assertEqual(g_state["gamemode"], ht.HT_ENGINE_MODE_YR)
        self.assertEqual(g_state["maptype"], 9)

        cluster.push_room_delta(r_init["roomid"], ht.ROOM_INFO_DATATYPE_MAP_ONLY)
        dt22_guest = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        g_state = ht.apply_r2g_roominfo_delta(g_state, dt22_guest)
        self.assertEqual(g_state["gamemode"], ht.HT_ENGINE_MODE_YR)
        self.assertEqual(g_state["maptype"], 9)

        # 3. Start match -> _305GameStart carries GameMode (tag 3) = 2 (YR) and MapMode (tag 4) = 9 (Team Alliance)!
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1),
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)

        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_START_MATCH),
        )
        pre = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                == ht.ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            )["any_bytes"]
        )
        _, t_raw = http_bytes(
            f"http://{pre['eventtext']}/request?clients={pre['eventint']}&token={pre['eventtext2']}"
            f"&timestamp={pre['eventlong1']}&uid={pre['eventint3']}&r={pre['eventint4']}&u=Alpha"
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_CONFIRM_START, valstr=t_raw.decode("utf-8").strip()),
        )
        gs = ht.decode_r2g_gamestart(guest.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        self.assertEqual(gs["GameMode"], ht.HT_ENGINE_MODE_YR)
        self.assertEqual(gs["MapMode"], 9)
        self.assertEqual(ht.resolve_ht_makemap_mode(gs), 9)
        self.assertEqual(
            ht.build_ht_makemap_ini_list([0] * 30, map_mode=ht.resolve_ht_makemap_mode(gs)),
            ["Team Alliance.ini"],
        )

        # MakeSpawn writes Ra2Mode=No (from GameMode=2) and GameMode=9 (from MapMode=9)!
        spawn_yr_ta = ht.synthesize_ht_spawn_ini(gs, guest.uid, platform="ipad")
        self.assertIn("Ra2Mode=No\r\n", spawn_yr_ta)
        self.assertIn("GameMode=9\r\n", spawn_yr_ta)
        # Classic RA2 (GameMode=1, MapMode=1) writes Ra2Mode=Yes and GameMode=1
        spawn_ra2 = ht.synthesize_ht_spawn_ini(
            dict(gs, GameMode=ht.HT_ENGINE_MODE_RA2_CLASSIC, MapMode=1), guest.uid, platform="ipad"
        )
        self.assertIn("Ra2Mode=Yes\r\n", spawn_ra2)
        self.assertIn("GameMode=1\r\n", spawn_ra2)
        # GongHui (GameMode=4) and Ares=1 are flagged by is_ht_room_unsupported_mod and rejected by MakeSpawn
        self.assertTrue(ht.is_ht_room_unsupported_mod({"gamemode": ht.HT_ENGINE_MODE_GONGHUI}))
        self.assertTrue(ht.is_ht_room_unsupported_mod({"GameMode": ht.HT_ENGINE_MODE_GONGHUI}))
        self.assertTrue(ht.is_ht_room_unsupported_mod({"Ares": 1, "GameMode": ht.HT_ENGINE_MODE_YR}))
        with self.assertRaises(ValueError):
            ht.synthesize_ht_spawn_ini(dict(gs, GameMode=ht.HT_ENGINE_MODE_GONGHUI), guest.uid)

        # 4. 0102-c golden tunnel_xor_key vectors (GameID=23197000) & Windows "159-*3PL" DES roundtrip
        self.assertEqual(
            ht.derive_ra2mp_des_key(ht.RA2MP_WIN_MPDAT_PASSWORD).hex(),
            "8cac9cb454cc0a32",
        )
        sample_mp = ht.synthesize_ht_mp_dat(
            arctic_meta["map_bytes"],
            params=[0] * 30,
            map_mode=ht.resolve_ht_makemap_mode(gs),
            ini2_overrides={"Team Alliance.ini": b"[MultiplayerDialogSettings]\r\nAlliesAllowed=yes\r\n"},
        )
        win_enc_mp = ht.ra2mp_des_encrypt_payload(sample_mp, ht.RA2MP_WIN_MPDAT_PASSWORD)
        win_dec_mp = ht.ra2mp_des_decrypt_payload(win_enc_mp, ht.RA2MP_WIN_MPDAT_PASSWORD)
        self.assertEqual(win_dec_mp, sample_mp)

        # Verify exact 0102-c GameID=23197000 XOR keys for A1 (0x79f34f38) vs A4 PC truth (0x3633355e)
        c2_a1 = ht.crc32_ieee_combine(0x79F34F38, ht.HT_SPAWNER_XDP_CRC32, ht.HT_SPAWNER_XDP_SIZE)
        c2_a4 = ht.crc32_ieee_combine(0x3633355E, ht.HT_SPAWNER_XDP_CRC32, ht.HT_SPAWNER_XDP_SIZE)
        self.assertEqual(c2_a1, 0xE0100833)
        self.assertEqual((c2_a1 + ((23197000 >> 16) & 0xFFFF)) & 0xFFFFFFFF, 0xE0100994)
        self.assertEqual(c2_a4, 0x9BFE1F87)
        self.assertEqual((c2_a4 + ((23197000 >> 16) & 0xFFFF)) & 0xFFFFFFFF, 0x9BFE20E8)

        # 5. Conditional read-only verification of RA2/Map/Official/ 2-file bundle inventory when present
        ra2_asset_root = os.environ.get("RA2_HT_ASSET_ROOT", "/workspace/ra2-dl/ht/x_all/RA2")
        off_dir = os.path.join(ra2_asset_root, "Map", "Official")
        if os.path.isdir(off_dir):
            non_thumbs = sorted(
                fn for fn in os.listdir(off_dir)
                if not fn.startswith("thumb_") and os.path.isfile(os.path.join(off_dir, fn))
            )
            self.assertEqual(non_thumbs, sorted(ht.HT_BUNDLED_OFFICIAL_MAPS.keys()))
            for key_name, (exp_sz, exp_crc) in ht.HT_BUNDLED_OFFICIAL_MAPS.items():
                with open(os.path.join(off_dir, key_name), "rb") as bf:
                    raw_b = bf.read()
                self.assertEqual(len(raw_b), exp_sz)
                self.assertEqual(zlib.crc32(raw_b) & 0xFFFFFFFF, exp_crc)
                # Official 40-char keys are historical IDs; actual SHA-1 differs and MUST NOT be rejected!
                self.assertNotEqual(hashlib.sha1(raw_b).hexdigest(), key_name)
                self.assertTrue(ht.is_valid_ra2_map_ini(raw_b))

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

    def test_v19_dynamic_mtype306_updater_7z_failover_and_zero_bundled_maps(self):
        """v1.9 mtype=306 UpdateData dynamic .7z sync, 1.txt/:90/:91 failover, and pure-code zero-bundled maps."""
        cluster = self._make_cluster(seed_massive_rooms=4)
        cli = self._connect(cluster.host, cluster.primary_tcp_port)

        # 1. Unsolicited mtype=306 UpdateData carries realistic Files manifest
        greet_pkt = cli.wait_for(ht.MTYPE_G2C_UPDATE_DATA)
        upd = ht.decode_update_data(greet_pkt["any_bytes"])
        self.assertEqual(upd["Version"], 50)
        paths = {fi["Path"]: fi for fi in upd["Files"]}
        self.assertIn(ht.HT_PICKBOX_SENTINEL_PATH, paths)
        self.assertIn(ht.HT_INSTALLN_SENTINEL_PATH, paths)
        self.assertIn("\\RA2\\Res\\InstallMN2.dat", paths)
        self.assertIn("\\Res\\Headata\\0.png", paths)
        self.assertTrue(paths["\\Res\\Headata\\0.png"]["IfExistThenUpdate"])
        self.assertFalse(paths[ht.HT_PICKBOX_SENTINEL_PATH]["IfExistThenUpdate"])
        self.assertEqual(paths[ht.HT_PICKBOX_SENTINEL_PATH]["Down"], "30/PickBox50.7z")

        # 2. ProbeURL (0x514e20): GET <baseUrl>1.txt == b"1", http<->https toggle, and backup failover
        st_u1, body_u1 = http_bytes(f"{cluster.http_base_url}/update/1.txt")
        st_m1, body_m1 = http_bytes(f"{cluster.http_base_url}/maps/1.txt")
        self.assertEqual((st_u1, body_u1), (200, b"1"))
        self.assertEqual((st_m1, body_m1), (200, b"1"))

        probe_log: list[str] = []

        def fake_probe_getter(url: str, _timeout: float) -> tuple[int, bytes]:
            probe_log.append(url)
            if url == "https://broken-primary.example/1.txt":
                raise OSError("SSL EOF")
            if url == "http://broken-primary.example/1.txt":
                return 200, b"1"
            return 404, b""

        resolved = ht.probe_ht_cdn_base_url(
            "https://broken-primary.example/",
            "http://8.140.28.142:91/",
            http_get=fake_probe_getter,
        )
        self.assertEqual(resolved, "http://broken-primary.example/")
        self.assertEqual(
            probe_log,
            [
                "https://broken-primary.example/1.txt",
                "http://broken-primary.example/1.txt",
            ],
        )

        # 3. Verify 7z CLI compatibility (when 7z is present) on pure-Python build_7z_archive
        sample_7z = ht.build_7z_archive({
            "RA2/INI2/Standard.ini": b"",
            "RA2/INI2/PickBox.ini": b"[General]\r\nCrateMinimum=1\r\n",
        })
        extracted_sample = ht.extract_7z_archive(sample_7z)
        self.assertEqual(extracted_sample["RA2/INI2/Standard.ini"], b"")
        self.assertEqual(extracted_sample["RA2/INI2/PickBox.ini"], b"[General]\r\nCrateMinimum=1\r\n")

        if shutil.which("7z"):
            with tempfile.TemporaryDirectory(prefix="ht_v19_7z_cli_") as td:
                arc_p = os.path.join(td, "test.7z")
                with open(arc_p, "wb") as wf:
                    wf.write(sample_7z)
                rc = subprocess.call(["7z", "t", arc_p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.assertEqual(rc, 0, "7z CLI must validate pure-Python LZMA2 .7z archive")

        # 4. Cold-boot dynamic sync into empty Application Support/RA2/HTUpdate + per-file :90 failover
        with tempfile.TemporaryDirectory(prefix="ht_v19_appsupport_") as td:
            ht_update_dir = os.path.join(td, "Application Support", "RA2", "HTUpdate")
            map_cache_dir = os.path.join(td, "Library", "Caches", "RA2", "HTMaps")
            user_game_dir = os.path.join(td, "Documents", "RA2")
            os.makedirs(user_game_dir, exist_ok=True)

            # Simulate live non-CN edge case: primary 1.txt passes (200 "1"), but primary .7z GET times out,
            # forcing per-file failover to backup_update_url (pointed at cluster.http_base_url + "/update/")!
            failover_calls: list[str] = []

            def simulated_live_getter(url: str, timeout_sec: float) -> tuple[int, bytes]:
                failover_calls.append(url)
                if url == "http://primary-timeout.htplat.invalid/1.txt":
                    return 200, b"1"
                if url.startswith("http://primary-timeout.htplat.invalid/"):
                    raise TimeoutError("Simulated primary archive download timeout")
                return ht._default_http_get(url, timeout_sec)

            upd_with_flaky_primary = dict(upd)
            upd_with_flaky_primary["DownloadURL"] = "http://primary-timeout.htplat.invalid/"
            res1 = ht.sync_ht_dynamic_updates(
                upd_with_flaky_primary,
                ht_update_dir,
                backup_update_url=f"{cluster.http_base_url}/update/",
                local_spawner_xdp_crc32=None,
                http_get=simulated_live_getter,
            )
            self.assertEqual(len(res1["downloaded"]), 2)
            self.assertTrue(any(u.endswith("/update/30/PickBox50.7z") for u in res1["downloaded"]))
            self.assertTrue(any(u.endswith("/update/22/InstallN89.7z") for u in res1["downloaded"]))
            self.assertTrue(any("primary-timeout.htplat.invalid/30/PickBox50.7z" in u for u in failover_calls))

            # Verify all 19 RA2/INI2/*.ini files + nested spawner.xdp extracted, and 0 Windows DLLs downloaded
            ini2_dir = os.path.join(ht_update_dir, "RA2", "INI2")
            for fn in ht.HT_INI2_BUNDLE_FILENAMES:
                self.assertTrue(os.path.isfile(os.path.join(ini2_dir, fn)), f"Missing {fn}")
            self.assertEqual(os.path.getsize(os.path.join(ini2_dir, "Standard.ini")), 0)
            self.assertTrue(os.path.isfile(os.path.join(ht_update_dir, "spawner.xdp")))
            self.assertFalse(os.path.exists(os.path.join(ht_update_dir, "RA2", "Res", "InstallMN2.dat")))
            self.assertFalse(os.path.exists(os.path.join(ht_update_dir, "Res", "Headata", "0.png")))

            # Second sync with matching CRCs must perform 0 downloads
            res2 = ht.sync_ht_dynamic_updates(
                upd,
                ht_update_dir,
                backup_update_url=f"{cluster.http_base_url}/update/",
            )
            self.assertEqual(res2["downloaded"], [])

            # Baseline InstallN.dat (0xb3ede000) skip rule when local MIX spawner.xdp has CRC 0xc3f6b9bb
            live_like_upd = {
                "Version": 50,
                "DownloadURL": f"{cluster.http_base_url}/update/",
                "Files": [
                    {
                        "Path": ht.HT_INSTALLN_SENTINEL_PATH,
                        "CRC": ht.HT_INSTALLN89_CRC32,
                        "Down": ht.HT_INSTALLN89_DOWN,
                        "IfExistThenUpdate": False,
                    }
                ],
            }
            self.assertEqual(
                ht.plan_ht_update_downloads(
                    live_like_upd,
                    {},
                    ipad_whitelist_only=True,
                    local_spawner_xdp_crc32=ht.HT_SPAWNER_XDP_CRC32,
                ),
                [],
            )
            self.assertEqual(
                len(
                    ht.plan_ht_update_downloads(
                        live_like_upd,
                        {},
                        ipad_whitelist_only=True,
                        local_spawner_xdp_crc32=0x11223344,
                    )
                ),
                1,
            )

            # 5. Live server hotfix rotation (PickBox50.7z -> PickBox51.7z) updates INI2 dynamically
            b_code, b_resp = http_json(
                f"{cluster.http_base_url}/mock/bump_update",
                method="POST",
                body={"version": 51, "pickbox_down": "31/PickBox51.7z", "pickbox_extra_rule": "CrateRegen=5"},
            )
            self.assertEqual(b_code, 200)
            cli2 = self._connect(cluster.host, cluster.primary_tcp_port)
            upd51 = ht.decode_update_data(cli2.wait_for(ht.MTYPE_G2C_UPDATE_DATA)["any_bytes"])
            self.assertEqual(upd51["Version"], 51)
            res3 = ht.sync_ht_dynamic_updates(
                upd51,
                ht_update_dir,
                backup_update_url=f"{cluster.http_base_url}/update/",
            )
            self.assertEqual(res3["downloaded"], [f"{cluster.http_base_url}/update/31/PickBox51.7z"])
            with open(os.path.join(ini2_dir, "PickBox.ini"), "rb") as pf:
                self.assertIn(b"CrateRegen=5", pf.read())

            # 6. Zero-bundled 40-char official map resolution: hosted .7z vs CDN-404 user_game_dir
            hosted_off = next(m for m in cluster.maps_catalog.values() if m.get("is_official"))
            # Seed a polluted cache entry first to prove self-healing eviction
            os.makedirs(map_cache_dir, exist_ok=True)
            with open(os.path.join(map_cache_dir, f"{hosted_off['key']}.map"), "wb") as df:
                df.write(b"<!DOCTYPE html><html>corrupt cache</html>")

            resolved_bytes, src = ht.resolve_ht_official_map_zero_bundled(
                hosted_off["key"],
                user_game_dir=user_game_dir,
                cache_dir=map_cache_dir,
                map_url=f"{cluster.http_base_url}/maps/",
                backup_map_url=f"{cluster.http_base_url}/maps/",
            )
            self.assertEqual(resolved_bytes, hosted_off["map_bytes"])
            self.assertTrue(src.endswith(f"/maps/{hosted_off['key']}.7z"))

            # Unhosted installer-only key returns 404 on CDN -> explicit English error (zero MIX fallback!)
            unhosted_key = "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
            with self.assertRaises(FileNotFoundError) as ctx404:
                ht.resolve_ht_official_map_zero_bundled(
                    unhosted_key,
                    user_game_dir=user_game_dir,
                    cache_dir=map_cache_dir,
                    map_url=f"{cluster.http_base_url}/maps/",
                    backup_map_url=f"{cluster.http_base_url}/maps/",
                )
            self.assertIn("Documents/RA2/Map/Official/", str(ctx404.exception))

            # Once placed in user's external Documents/RA2/Map/Official/<key> (outside .ipa), resolves cleanly
            _, syn_e95 = ht.build_synthetic_map_bytes("User Imported Official [8]", max_players=8)
            ext_off_dir = os.path.join(user_game_dir, "Map", "Official")
            os.makedirs(ext_off_dir, exist_ok=True)
            with open(os.path.join(ext_off_dir, unhosted_key), "wb") as uf:
                uf.write(syn_e95)
            ext_bytes, ext_src = ht.resolve_ht_official_map_zero_bundled(
                unhosted_key,
                user_game_dir=user_game_dir,
                cache_dir=map_cache_dir,
                map_url=f"{cluster.http_base_url}/maps/",
                backup_map_url=f"{cluster.http_base_url}/maps/",
            )
            self.assertEqual(ext_src, "user_game_dir")
            self.assertEqual(ext_bytes, syn_e95)

        # 7. Conditional read-only check against local PickBox50.7z when available on box
        real_pickbox_7z = "/workspace/ra2-dl/ht/updates/PickBox50.7z"
        if os.path.isfile(real_pickbox_7z):
            with open(real_pickbox_7z, "rb") as rf:
                real_entries = ht.extract_7z_archive(rf.read())
            self.assertEqual(len(real_entries), 19)
            self.assertEqual(
                zlib.crc32(real_entries["RA2/INI2/PickBox.ini"]) & 0xFFFFFFFF,
                ht.HT_PICKBOX50_CRC32,
            )

    def test_v19_ra2mp_v4_v5_v6_binkw64_crypto_and_cini_merger(self):
        """v1.9 .ra2mp V4/V5/V6 Binkw64.dll DES-ECB + 0x033e0f0d zlib and 4-point CINI= serializer."""
        self.assertEqual(ht.derive_ra2mp_des_key(ht.RA2MP_V4_PASSWORD).hex(), "848e0a6c949ccc5e")
        self.assertEqual(ht.derive_ra2mp_des_key(ht.RA2MP_V5_PASSWORD).hex(), "9cb40ab66c840e8a")
        self.assertEqual(ht.derive_ra2mp_des_key(ht.RA2MP_V6_PASSWORD).hex(), "84eaacba560caab6")

        _, base_map = ht.build_synthetic_map_bytes("Binkw64 V4 Arena [4]", max_players=4)
        for ver in ("V4", "V5", "V6"):
            pkg = ht.pack_ra2mp_archive(
                f"bink_{ver.lower()}.ra2mp",
                base_map,
                f"Binkw64 {ver}",
                ra2mp_ver=ver,
                extra_files={
                    "ck1i.txt": b"[General]\r\nRadarEventSuppressionDistances= 8 \r\n[EmptySec]\r\n; comment only\r\n",
                    "i1.ini": b"[Animations]\r\n+=NEWANIM1\r\n",
                    "i2.ini": b"[Animations]\r\n+=NEWANIM2\r\n",
                },
            )
            params30 = list(ht.DEFAULT_PARAMS_30)
            params30[18] = 1
            params30[29] = 1  # selects i<1+1>.ini = i2.ini
            unp = ht.unpack_ra2mp_archive(f"bink_{ver.lower()}.ra2mp", pkg, params=params30)
            self.assertEqual(unp["ra2mp_ver"], ver)
            self.assertEqual(unp["map_bytes"], base_map)
            self.assertEqual(unp["cini_files"], ["ck1i.txt", "i2.ini"])

        # Corrupt magic (!= 0x033e0f0d) inside V4 1.txt must be rejected
        bad_inner = ht.ra2mp_v3_compress(base_map, header_tag=0xDEADBEEF)
        bad_1txt = ht.ra2mp_des_encrypt_payload(bad_inner, ht.RA2MP_V4_PASSWORD)
        bad_buf = io.BytesIO()
        with zipfile.ZipFile(bad_buf, "w") as zf:
            zf.writestr("3.txt", b"[basic]\r\nRa2mpVer=V4\r\n")
            zf.writestr("1.txt", bad_1txt)
        with self.assertRaises(ValueError):
            ht.unpack_ra2mp_archive("bad_v4.ra2mp", bad_buf.getvalue())

        # Verify all 4 Binkw64.dll CINI= serializer byte rules
        bink_out = ht.synthesize_ht_binkw64_cini_mp_dat(
            b"[Basic]\r\nName = BaseName ; comment\r\n[EmptyBase]\r\n; empty\r\n[Animations]\r\n+=A1\r\n",
            [b"[Basic]\r\nName =  SpacedVal  ; keep spaces\r\n[Animations]\r\n+=A2\r\n[EmptyOverlay]\r\n"],
        )
        self.assertEqual(
            bink_out,
            b"[Basic]\r\nName=  SpacedVal  \r\n[Animations]\r\n+=A1\r\n+=A2\r\n",
        )

    def test_v20_unready_semantics_roomevent_table_reconnect_and_makespawn_protocol_parity(self):
        """v2.0 live idempotent key=35 + key=31..34 Unready, 303 eventid 1..29, key=21 rebind, and MakeSpawn Protocol=1."""
        # 1. Verify live server idempotent key=35 (valint2=1 -> Ready, duplicate valint2=1 -> no-op, valint2=0 -> Unready)
        #    plus guest slot mutation (key=31..34) auto-resetting isready=0!
        cluster = self._make_cluster(
            seed_massive_rooms=0,
            strict_room_is_public_routing=True,
        )
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        guest = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        guest.login("commander_bravo", "mock-bravo-password")
        host.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        off_map = next(m for m in cluster.maps_catalog.values() if m["is_official"] and m["max_players"] == 8)
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room("v20 Ice Room", off_map["key"], gamemode=ht.HT_ENGINE_MODE_RA2_CLASSIC),
        )
        h_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(h_init["fakeroomid"]),
        )
        g_init = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        guest_state = ht.apply_r2g_roominfo_delta(None, g_init)
        self.assertEqual(guest_state["players"][1]["isready"], 0)

        # Guest selects Side = 2 (France) while Not Ready
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_SIDE, valint1=1, valint2=2, is_public=True),
        )
        guest_state = ht.apply_r2g_roominfo_delta(
            guest_state, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        self.assertEqual(guest_state["players"][1]["side"], 2)
        self.assertEqual(guest_state["players"][1]["isready"], 0)

        # Guest clicks Ready -> key=35, valint1=1, valint2=1 -> isready becomes 1
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1, is_public=True),
        )
        guest_state = ht.apply_r2g_roominfo_delta(
            guest_state, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        self.assertEqual(guest_state["players"][1]["isready"], 1)

        # Sending key=35, valint2=1 AGAIN when already isready==1 emits ZERO 302 deltas (live v0.3.80 timeout repro!)
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1, is_public=True),
        )
        self.assertEqual(guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO, quiet_sec=0.06), [])
        self.assertEqual(cluster.rooms_by_id[h_init["roomid"]].slots[1]["isready"], 1)

        # Live-verified Cancel Ready (rid=534713): key=35, valint1=1, valint2=0 -> immediate 302 (datatype=1, isready=0)!
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=0, is_public=True),
        )
        unrdy0_delta = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        guest_state = ht.apply_r2g_roominfo_delta(guest_state, unrdy0_delta)
        self.assertEqual(guest_state["players"][1]["isready"], 0)

        # Re-ready -> modifying own slot side (key=31) ALSO resets isready=0 on the server
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1, is_public=True),
        )
        guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_SIDE, valint1=1, valint2=2, is_public=True),
        )
        unrdy_delta = ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        guest_state = ht.apply_r2g_roominfo_delta(guest_state, unrdy_delta)
        self.assertEqual(guest_state["players"][1]["side"], 2)
        self.assertEqual(guest_state["players"][1]["isready"], 0)

        # Re-set Ready, simulate abrupt TCP drop, and verify 3-attempt OnClose key=21 auto-rebind restores room & ready=1
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1, is_public=True),
        )
        guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        g_uid, g_tok = guest.uid, guest.token
        guest.close()

        guest_rebound = self._connect(cluster.host, cluster.primary_tcp_port)
        guest_rebound.wait_for(ht.MTYPE_G2C_UPDATE_DATA)
        guest_rebound.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_RECONNECT_REBIND, valint1=g_uid, valstr=g_tok),
        )
        rb_ret = ht.decode_g2c_generic_return(guest_rebound.wait_for(ht.MTYPE_G2C_GENERIC_RETURN)["any_bytes"])
        self.assertEqual(rb_ret["returncode"], 0)
        rebound_ri = ht.decode_r2g_roominfo(guest_rebound.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertEqual(rebound_ri["roomid"], h_init["roomid"])
        self.assertEqual(rebound_ri["players"][1]["uid"], g_uid)
        self.assertEqual(rebound_ri["players"][1]["isready"], 1)

        # 2. Verify complete _303RoomEvent 1..29 opcode constants & wire round-trip for newly documented events
        expected_events = {
            1: ht.ROOM_EVENT_HOST_DISBANDED,
            2: ht.ROOM_EVENT_KICKED,
            3: ht.ROOM_EVENT_DISBAND_EXTENDED,
            4: ht.ROOM_EVENT_NOOP_4,
            5: ht.ROOM_EVENT_NOOP_5,
            6: ht.ROOM_EVENT_NOOP_6,
            7: ht.ROOM_EVENT_DUP_LOCATION,
            8: ht.ROOM_EVENT_DUP_COLOR,
            9: ht.ROOM_EVENT_DUP_SIDE,
            10: ht.ROOM_EVENT_NOT_READY,
            11: ht.ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            12: ht.ROOM_EVENT_STARTING,
            13: ht.ROOM_EVENT_FULL_OR_STARTED,
            14: ht.ROOM_EVENT_NOT_FOUND,
            15: ht.ROOM_EVENT_TOO_MANY_PLAYERS,
            16: ht.ROOM_EVENT_CHAT,
            17: ht.ROOM_EVENT_DISBAND_CAPTCHA,
            18: ht.ROOM_EVENT_DISBAND_EXTEND_RESULT,
            19: ht.ROOM_EVENT_BLACKLISTED_OR_KICKED,
            20: ht.ROOM_EVENT_EXP_UPDATED,
            21: ht.ROOM_EVENT_WRONG_PASSWORD,
            22: ht.ROOM_EVENT_UI_CALLBACK_22,
            23: ht.ROOM_EVENT_ANNOUNCEMENT,
            24: ht.ROOM_EVENT_SIDE_BAN_CONFLICT,
            25: ht.ROOM_EVENT_CREATE_COMPLIANCE,
            26: ht.ROOM_EVENT_EXP_LIMIT,
            27: ht.ROOM_EVENT_UI_CALLBACK_27,
            28: ht.ROOM_EVENT_DISBAND_WARNING,
            29: ht.ROOM_EVENT_MAP_DISABLED,
        }
        for code, const_val in expected_events.items():
            self.assertEqual(const_val, code)
        ev20 = ht.decode_r2g_roomevent(ht.encode_r2g_roomevent(ht.ROOM_EVENT_EXP_UPDATED, eventint=1580))
        self.assertEqual(ev20["eventid"], 20)
        self.assertEqual(ev20["eventint"], 1580)

        # 3. Verify MakeSpawn [Settings] parity: Protocol=1 iff (!isSinglePlayer and params[23]==1) + all timeout/ext keys
        base_params = list(ht.DEFAULT_PARAMS_30)
        gs_common = {
            "Seed": 77777,
            "GameMode": ht.HT_ENGINE_MODE_RA2_CLASSIC,
            "MapMode": 1,
            "Tunnel": "101.200.231.187",
            "TunnelPort": 50000,
            "PlayerCount": 2,
            "AIPlayers": 0,
            "Ares": 0,
            "isSinglePlayer": False,
            "gameID": 23199999,
            "Players": [
                {"UID": 10001, "Nick": "HostPC", "Side": 0, "Color": 0, "Location": 0, "Team": 1, "isai": -1, "Port": 18580},
                {"UID": 10002, "Nick": "GuestPad", "Side": 2, "Color": 1, "Location": 1, "Team": 2, "isai": -1, "Port": 12009},
            ],
        }
        # Default params[23] == 0 -> Protocol MUST be omitted so gamemd-spawn.exe [0x00bb3340] == 1 (v2 FrameSendRate=2)
        ini_p0 = ht.synthesize_ht_spawn_ini({**gs_common, "params": base_params}, local_uid=10002)
        self.assertNotIn("\nProtocol=", ini_p0)
        self.assertIn("Ra2Mode=Yes", ini_p0)
        self.assertIn("AttackNeutralUnits=Yes", ini_p0)
        self.assertIn("ConnTimeout=600", ini_p0)
        self.assertIn("ReconnectTimeout=400", ini_p0)
        self.assertIn("DisableChat=False", ini_p0)
        self.assertIn("disable_reconn=False", ini_p0)
        self.assertIn("clicks=10", ini_p0)
        self.assertIn("quick_match=False", ini_p0)
        self.assertIn("fix_bug=True", ini_p0)
        self.assertIn("AST=True", ini_p0)
        self.assertIn("UU=10002", ini_p0)
        self.assertIn("block_t=false", ini_p0)

        # Multiplayer params[23] == 1 + params[12, 14, 21] == 1 -> Protocol=1 MUST be emitted!
        p23_params = list(base_params)
        p23_params[12] = 1
        p23_params[14] = 1
        p23_params[17] = 0
        p23_params[21] = 1
        p23_params[23] = 1
        ini_p1 = ht.synthesize_ht_spawn_ini({**gs_common, "params": p23_params}, local_uid=10002)
        self.assertIn("\nProtocol=1\n", ini_p1.replace("\r\n", "\n"))
        self.assertIn("DisableChat=True", ini_p1)
        self.assertIn("disable_reconn=True", ini_p1)
        self.assertIn("quick_match=True", ini_p1)
        self.assertIn("fix_bug=False", ini_p1)
        self.assertIn("AST=False", ini_p1)

        # Single-player with params[23] == 1 MUST still omit Protocol=1 (@ 0x52944a: cmp byte ptr [esi+0x14], 0; jne 0x529492)
        gs_sp = {
            **gs_common,
            "params": p23_params,
            "PlayerCount": 1,
            "isSinglePlayer": True,
            "Players": [gs_common["Players"][1]],
        }
        ini_sp = ht.synthesize_ht_spawn_ini(gs_sp, local_uid=10002)
        self.assertNotIn("Protocol=", ini_sp)

        # 4. Verify v2.0 HTTP 206 Partial Content (Range: bytes=...) zlb+LZMA1 on-demand official map extraction
        with tempfile.TemporaryDirectory(prefix="ht_v20_range_") as td:
            c_dir = os.path.join(td, "cache")
            ice_key = "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
            alamo_key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            ice_raw, ice_src = ht.resolve_ht_official_map_zero_bundled(
                ice_key,
                user_game_dir=None,
                cache_dir=c_dir,
                map_url=f"{cluster.http_base_url}/maps/",
                backup_map_url=f"{cluster.http_base_url}/maps/",
                installer_url=f"{cluster.http_base_url}/ndown/htesport.beta.1.0.1.1.exe",
                installer_range=cluster.mock_installer_range,
                installer_slice_table=cluster.mock_installer_slices,
            )
            self.assertEqual(ice_src, "installer_http_206_range")
            self.assertTrue(ht.is_valid_ra2_map_ini(ice_raw))
            # Both CDN-404 maps are cached in a single HTTP 206 Range pass -> second lookup hits disk_cache!
            alamo_raw, alamo_src = ht.resolve_ht_official_map_zero_bundled(
                alamo_key,
                user_game_dir=None,
                cache_dir=c_dir,
                map_url=f"{cluster.http_base_url}/maps/",
                backup_map_url=f"{cluster.http_base_url}/maps/",
            )
            self.assertEqual(alamo_src, "disk_cache")
            self.assertTrue(ht.is_valid_ra2_map_ini(alamo_raw))

        # Conditional read-only verification against real htesport.beta.1.0.1.1.exe range 845824..21359999 on box
        real_inst = "/workspace/ra2-dl/ht/htesport.beta.1.0.1.1.exe"
        if os.path.isfile(real_inst):
            with open(real_inst, "rb") as inf:
                inf.seek(ht.HT_INSTALLER_RANGE_START)
                real_slice = inf.read(ht.HT_INSTALLER_RANGE_END - ht.HT_INSTALLER_RANGE_START + 1)
            real_maps = ht.extract_ht_bundled_maps_from_zlb_lzma1_range(real_slice)
            self.assertEqual(len(real_maps["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]), 116383)
            self.assertEqual(len(real_maps["e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"]), 246957)

    def test_v21_friend_invite_password_public_and_private_rooms_unready_and_signed_vport(self):
        """v2.1 MSGType=6 remark/chatdata password invites across public & private locked rooms, key=35, and signed Int16 ports."""
        cluster = self._make_cluster(
            seed_massive_rooms=0,
            strict_room_is_public_routing=True,
            tunnel_vports=(65346, 57944),
            emit_signed_int16_vports=True,
        )
        host = self._connect(cluster.host, cluster.primary_tcp_port)
        guest = self._connect(cluster.host, cluster.primary_tcp_port)
        host.login("commander_alpha", "mock-alpha-password")
        guest.login("commander_bravo", "mock-bravo-password")
        host.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        ice_title = "\u51b0\u5929\u96ea\u5730 [8]"
        ice_meta = next(
            m for m in cluster.maps_catalog.values()
            if m.get("is_official") and m.get("title") == ice_title
        )

        # --- Scenario A: Public Password-Protected Room (ispublic=True, password="111") ---
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "Public Locked Ice Room",
                ice_meta["key"],
                password="111",
                ispublic=True,
                gamemode=ht.HT_ENGINE_MODE_RA2_CLASSIC,
                player_open=4,
            ),
        )
        pub_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(pub_init["isInit"])
        self.assertTrue(pub_init["isPublic"])
        self.assertEqual(pub_init["password"], "111")

        # Public locked room appears in _304RoomList and preserves password/isPublic across _302 deltas
        pub_rl = ht.decode_r2g_roomlist(
            ht.extract_roomlist_payload(guest.wait_for(ht.MTYPE_R2G_ROOM_LIST))
        )
        self.assertIn(pub_init["roomid"], {r["roomid"] for r in pub_rl["rooms"]})
        host_cached = ht.apply_r2g_roominfo_delta(None, pub_init)
        cluster.push_room_delta(pub_init["roomid"], 0, delay_ms=14)
        host_cached = ht.apply_r2g_roominfo_delta(
            host_cached, ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        self.assertEqual(host_cached["password"], "111")
        self.assertTrue(host_cached["isPublic"])

        # Host sends 1-on-1 friend invite (mtype=108, key=7) with all 7 disassembled fields
        host.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_ROOM_INVITE,
                valint1=guest.uid,
                valint2=host_cached["roomid"],
                valint3=1 if host_cached["isPublic"] else 0,
                valint4=1 if host_cached["isStarted"] else 0,
                valstr=host_cached["mapname"],
                valstr2=host_cached["password"],
            ),
        )
        pub_inv_pkt = ht.decode_g2c_friend_lists(
            guest.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_INVITED,
            )["any_bytes"]
        )
        pub_inv_raw = pub_inv_pkt["Friends"][0]
        # Wire truth: chats[0].chatdata is plaintext password "111" (NOT JSON!), remark is "<mapName>10"
        self.assertEqual(pub_inv_raw["chats"][0]["chatdata"], "111")
        self.assertEqual(pub_inv_raw["remark"], f"{ice_title}10")
        pub_inv = ht.parse_friend_room_invite(pub_inv_raw)
        self.assertEqual(pub_inv["mapName"], ice_title)
        self.assertNotIn("111", pub_inv["mapName"])
        self.assertEqual(pub_inv["password"], "111")
        self.assertTrue(pub_inv["isPublic"])
        self.assertFalse(pub_inv["isStarted"])

        # Guest joins passwordlessly via invite.password ("111") + invite.isPublic (True)
        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(
                pub_inv["roomid"],
                password=pub_inv["password"],
                is_public=pub_inv["isPublic"],
                is_started=pub_inv["isStarted"],
            ),
        )
        g_pub_state = ht.apply_r2g_roominfo_delta(
            None, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        self.assertTrue(g_pub_state["isPublic"])
        self.assertEqual(g_pub_state["players"][1]["isready"], 0)

        # Wrong isPublic=False on mtype=102 in a public locked room is dropped by strict shard routing!
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1, is_public=False),
        )
        self.assertEqual(guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO, quiet_sec=0.05), [])

        # Authoritative isPublic=True executes Not Ready -> Set Ready (1) -> Cancel Ready (0) -> Set Ready (1)
        for target_rdy in (1, 0, 1):
            guest.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(
                    ht.ROOM_KEY_GUEST_READY,
                    valint1=1,
                    valint2=target_rdy,
                    is_public=g_pub_state["isPublic"],
                ),
            )
            g_pub_state = ht.apply_r2g_roominfo_delta(
                g_pub_state, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
            )
            host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
            self.assertEqual(g_pub_state["players"][1]["isready"], target_rdy)

        # Guest & Host exit public room cleanly
        guest.send_bag(
            ht.MTYPE_C2G_NOTIFY_MESSAGE,
            "c2g_NotifyMessage",
            ht.encode_c2g_notify_message(1, is_public=True),
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        host.send_bag(
            ht.MTYPE_C2G_NOTIFY_MESSAGE,
            "c2g_NotifyMessage",
            ht.encode_c2g_notify_message(1, is_public=True),
        )
        guest.send_bag(
            ht.MTYPE_C2G_STATUS_CHANGED,
            "c2g_StatusChanged",
            ht.encode_c2g_status_changed(ht.PRESENCE_IN_LOBBY),
        )
        host.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)
        guest.drain_mtype(ht.MTYPE_R2G_ROOM_LIST)

        # --- Scenario B: Private / Hidden Password-Protected Room (ispublic=False, password="111") ---
        host.send_bag(
            ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            ht.encode_c2g_create_room(
                "Private Hidden Ice Room",
                ice_meta["key"],
                password="111",
                ispublic=False,
                gamemode=ht.HT_ENGINE_MODE_RA2_CLASSIC,
                player_open=2,
            ),
        )
        priv_init = ht.decode_r2g_roominfo(host.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        self.assertTrue(priv_init["isInit"])
        self.assertFalse(priv_init["isPublic"])
        self.assertEqual(priv_init["password"], "111")
        # Private room MUST NOT broadcast onto public _304RoomList
        self.assertEqual(guest.drain_mtype(ht.MTYPE_R2G_ROOM_LIST, quiet_sec=0.05), [])

        host.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_ROOM_INVITE,
                valint1=guest.uid,
                valint2=priv_init["roomid"],
                valint3=0,
                valint4=0,
                valstr=priv_init["mapname"],
                valstr2=priv_init["password"],
            ),
        )
        priv_inv_pkt = ht.decode_g2c_friend_lists(
            guest.wait_for(
                ht.MTYPE_G2C_FRIEND_LISTS,
                predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"]
                == ht.FRIEND_MSG_INVITED,
            )["any_bytes"]
        )
        priv_inv_raw = priv_inv_pkt["Friends"][0]
        self.assertEqual(priv_inv_raw["chats"][0]["chatdata"], "111")
        self.assertEqual(priv_inv_raw["remark"], f"{ice_title}00")
        priv_inv = ht.parse_friend_room_invite(priv_inv_raw)
        self.assertEqual(priv_inv["mapName"], ice_title)
        self.assertNotIn("111", priv_inv["mapName"])
        self.assertEqual(priv_inv["password"], "111")
        self.assertFalse(priv_inv["isPublic"])
        self.assertFalse(priv_inv["isStarted"])

        # Empty/wrong password rejected with eventid=21; invite.password ("111") + is_public=False joins cleanly!
        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(priv_inv["roomid"], password="", is_public=False),
        )
        rej_evt = ht.decode_r2g_roomevent(guest.wait_for(ht.MTYPE_R2G_ROOM_EVENT)["any_bytes"])
        self.assertEqual(rej_evt["eventid"], ht.ROOM_EVENT_WRONG_PASSWORD)

        guest.send_bag(
            ht.MTYPE_C2G_JOIN_ROOM,
            "c2g_JoinRoom",
            ht.encode_c2g_join_room(
                priv_inv["roomid"],
                password=priv_inv["password"],
                is_public=priv_inv["isPublic"],
                is_started=priv_inv["isStarted"],
            ),
        )
        g_priv_state = ht.apply_r2g_roominfo_delta(
            None, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
        )
        host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
        self.assertFalse(g_priv_state["isPublic"])

        # Wrong isPublic=True in private room is dropped; authoritative isPublic=False toggles 1 -> 0 -> 1 cleanly!
        guest.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_GUEST_READY, valint1=1, valint2=1, is_public=True),
        )
        self.assertEqual(guest.drain_mtype(ht.MTYPE_R2G_ROOM_INFO, quiet_sec=0.05), [])

        for target_rdy in (1, 0, 1):
            guest.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(
                    ht.ROOM_KEY_GUEST_READY,
                    valint1=1,
                    valint2=target_rdy,
                    is_public=g_priv_state["isPublic"],
                ),
            )
            g_priv_state = ht.apply_r2g_roominfo_delta(
                g_priv_state, ht.decode_r2g_roominfo(guest.wait_for(ht.MTYPE_R2G_ROOM_INFO)["any_bytes"])
            )
            host.wait_for(ht.MTYPE_R2G_ROOM_INFO)
            self.assertEqual(g_priv_state["players"][1]["isready"], target_rdy)

        # --- Scenario C: Signed Int16 -> UInt16 Tunnel Virtual Port Normalization (-190 -> 65346, -7592 -> 57944) ---
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.ROOM_KEY_START_MATCH, is_public=False),
        )
        pre = ht.decode_r2g_roomevent(
            host.wait_for(
                ht.MTYPE_R2G_ROOM_EVENT,
                predicate=lambda p: ht.decode_r2g_roomevent(p["any_bytes"])["eventid"]
                == ht.ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            )["any_bytes"]
        )
        _, t_body = http_bytes(
            f"http://{pre['eventtext']}/request?clients={pre['eventint']}&token={pre['eventtext2']}"
            f"&timestamp={pre['eventlong1']}&uid={pre['eventint3']}&r={pre['eventint4']}&u=HostAlpha"
        )
        host.send_bag(
            ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.ROOM_KEY_CONFIRM_START,
                valstr=t_body.decode("utf-8").strip(),
                is_public=False,
            ),
        )
        gs_priv = ht.decode_r2g_gamestart(guest.wait_for(ht.MTYPE_R2G_GAME_START)["any_bytes"])
        host.wait_for(ht.MTYPE_R2G_GAME_START)
        wire_ports = [p["Port"] for p in gs_priv["Players"]]
        self.assertEqual(wire_ports, [-190, -7592])
        ini_guest = ht.synthesize_ht_spawn_ini(gs_priv, guest.uid, platform="ipad")
        self.assertIn("Port=57944\r\n", ini_guest.split("[Other1]", 1)[0])
        self.assertIn("Port=65346\r\n", ini_guest.split("[Other1]", 1)[1])


if __name__ == "__main__":
    unittest.main()
