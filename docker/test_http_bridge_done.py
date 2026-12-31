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


class ConfigurePrefixFontsTest(unittest.TestCase):
    SCRIPT = os.path.join(HERE, "configure_prefix_fonts.py")
    YAHEI_CN_ESC = r"\x5fae\x8f6f\x96c5\x9ed1"

    def test_configure_prefix_fonts_idempotent_yahei_cn_mapping(self):
        sample_reg = (
            "WINE REGISTRY Version 2\n"
            ";; All keys relative to REGISTRY\\\\Machine\n\n"
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\Fonts] 1700000000\n"
            "\"Arial (TrueType)\"=\"arial.ttf\"\n\n"
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontSubstitutes] 1700000000\n"
            "\"Microsoft YaHei\"=\"SimSun\"\n"
            "\"微软雅黑\"=\"Noto Sans CJK SC\"\n"
            "\"MS Shell Dlg\"=\"SimSun\"\n\n"
            "[Software\\\\OtherKey] 1700000000\n"
            "\"Keep\"=\"1\"\n"
        )
        tmp = tempfile.mkdtemp(prefix="ra2-fontcfg-test-")
        try:
            reg_path = os.path.join(tmp, "system.reg")
            with open(reg_path, "w", encoding="utf-8") as f:
                f.write(sample_reg)

            res1 = subprocess.run([sys.executable, self.SCRIPT, tmp], capture_output=True, text=True, check=True)
            self.assertIn("fonts configured", res1.stdout)
            with open(reg_path, "r", encoding="utf-8") as f:
                after_first = f.read()

            # Run a second time to verify strict idempotency.
            subprocess.run([sys.executable, self.SCRIPT, tmp], capture_output=True, text=True, check=True)
            with open(reg_path, "r", encoding="utf-8") as f:
                after_second = f.read()

            self.assertEqual(after_first, after_second)
            self.assertEqual(after_second.count(f'"{self.YAHEI_CN_ESC}"="Noto Serif CJK SC"'), 1)
            self.assertNotIn('"微软雅黑"=', after_second)
            for noto_key in ("SimSun", "NSimSun", "Tahoma", "MS Shell Dlg 2", "Microsoft YaHei"):
                self.assertEqual(after_second.count(f'"{noto_key}"="Noto Sans CJK SC"'), 1, noto_key)
            self.assertIn('"MS Shell Dlg"="SimSun"', after_second)
            self.assertEqual(after_second.count('"WenQuanYi Zen Hei (TrueType)"='), 1)
            self.assertEqual(after_second.count('"WenQuanYi Micro Hei (TrueType)"='), 1)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    @staticmethod
    def _read_ttc_12pt_line_height(path):
        import struct
        with open(path, "rb") as f:
            hdr = f.read(16)
            off0 = struct.unpack_from(">I", hdr, 12)[0] if hdr[:4] == b"ttcf" else 0
            f.seek(off0 + 4)
            num_tables = struct.unpack(">H", f.read(2))[0]
            f.seek(off0 + 12)
            tables = {}
            for _ in range(num_tables):
                tag, _, toff, tlen = struct.unpack(">4sIII", f.read(16))
                tables[tag.decode("latin1")] = (toff, tlen)
            f.seek(tables["head"][0] + 18)
            upm = struct.unpack(">H", f.read(2))[0]
            f.seek(tables["hhea"][0] + 4)
            asc, desc, gap = struct.unpack(">hhh", f.read(6))
            return 16.0 * (asc - desc + gap) / upm

    def test_yahei_cn_12pt_linelimit_23px_metrics_and_wine_gdiplus(self):
        noto_serif_reg = "/usr/share/fonts/opentype/noto/NotoSerifCJK-Regular.ttc"
        noto_serif_bold = "/usr/share/fonts/opentype/noto/NotoSerifCJK-Bold.ttc"
        for serif_ttc in (noto_serif_reg, noto_serif_bold):
            if os.path.isfile(serif_ttc):
                serif_h = self._read_ttc_12pt_line_height(serif_ttc)
                self.assertLessEqual(serif_h, 23.0, f"{serif_ttc} 12pt height {serif_h}px must fit in 23px cell")

        for noto_ttc in (
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
        ):
            if os.path.isfile(noto_ttc):
                noto_h = self._read_ttc_12pt_line_height(noto_ttc)
                self.assertGreater(noto_h, 23.0)

        wine = "/opt/wine-10.0/bin/wine"
        winegcc = "/opt/wine-10.0/bin/winegcc"
        wineserver = "/opt/wine-10.0/bin/wineserver"
        base_pfx = "/workspace/ra2-dl/prefix-test2"
        if not (os.path.isfile(wine) and os.path.isfile(winegcc)
                and os.path.isfile(noto_serif_reg) and os.path.isdir(base_pfx)):
            return

        c_src = r"""
#include <windows.h>
#include <stdio.h>
typedef int GpStatus;
typedef void GpBitmap, GpGraphics, GpFontFamily, GpFont, GpBrush, GpStringFormat;
typedef struct { float X, Y, Width, Height; } RectF;
typedef struct { ULONG GdiplusVersion; void *Cb; BOOL NoThread; BOOL NoCodecs; } StartupIn;
GpStatus __stdcall GdiplusStartup(ULONG_PTR*, const StartupIn*, void*);
GpStatus __stdcall GdipCreateBitmapFromScan0(int, int, int, int, BYTE*, GpBitmap**);
GpStatus __stdcall GdipGetImageGraphicsContext(GpBitmap*, GpGraphics**);
GpStatus __stdcall GdipCreateFontFamilyFromName(const WCHAR*, void*, GpFontFamily**);
GpStatus __stdcall GdipGetFamilyName(const GpFontFamily*, WCHAR*, LANGID);
GpStatus __stdcall GdipCreateFont(const GpFontFamily*, float, INT, int, GpFont**);
GpStatus __stdcall GdipGetFontHeight(const GpFont*, const GpGraphics*, float*);
GpStatus __stdcall GdipCreateSolidFill(DWORD, GpBrush**);
GpStatus __stdcall GdipCreateStringFormat(INT, LANGID, GpStringFormat**);
GpStatus __stdcall GdipSetStringFormatLineAlign(GpStringFormat*, int);
GpStatus __stdcall GdipDrawString(GpGraphics*, const WCHAR*, INT, const GpFont*, const RectF*, const GpStringFormat*, const GpBrush*);

int main(void) {
    ULONG_PTR tok = 0; StartupIn in = {1, NULL, FALSE, FALSE};
    GdiplusStartup(&tok, &in, NULL);
    BYTE px[600 * 40 * 4];
    memset(px, 0, sizeof(px));
    GpBitmap *bmp = NULL; GpGraphics *g = NULL; GpFontFamily *ff = NULL;
    GpFont *font = NULL; GpBrush *br = NULL; GpStringFormat *sf = NULL;
    GdipCreateBitmapFromScan0(600, 40, 600 * 4, 0x26200A, px, &bmp);
    GdipGetImageGraphicsContext(bmp, &g);
    const WCHAR yahei_cn[] = {0x5FAE, 0x8F6F, 0x96C5, 0x9ED1, 0};
    GpStatus st = GdipCreateFontFamilyFromName(yahei_cn, NULL, &ff);
    if (st != 0 || !ff) { printf("ERR_FAMILY=%d\n", st); return 2; }
    WCHAR actual_w[64] = {0};
    GdipGetFamilyName(ff, actual_w, 0);
    char actual[128] = {0};
    WideCharToMultiByte(CP_UTF8, 0, actual_w, -1, actual, sizeof(actual), NULL, NULL);
    float fh = 0.0f;
    GdipCreateFont(ff, 12.0f, 0, 3, &font);
    GdipGetFontHeight(font, g, &fh);
    GdipCreateSolidFill(0xFFFFFFFF, &br);
    GdipCreateStringFormat(0x3000, 0, &sf);
    GdipSetStringFormatLineAlign(sf, 1);
    RectF r = {6.0f, 6.0f, 568.0f, 23.0f};
    const WCHAR txt[] = {0x706B, 0x7EBF, 0x51B2, 0x7A81, L' ', L'[', L'2', L']', 0};
    GdipDrawString(g, txt, -1, font, &r, sf, br);
    int lit = 0;
    for (int i = 0; i < (int)sizeof(px); i += 4) if (px[i] || px[i + 1] || px[i + 2]) lit++;
    printf("FAMILY=%s HEIGHT=%.3f PIXELS=%d\n", actual, fh, lit);
    return (fh <= 23.0f && lit > 0) ? 0 : 3;
}
"""
        tmp = tempfile.mkdtemp(prefix="ra2-gdip-unit-")
        pfx = os.path.join(tmp, "pfx")
        os.makedirs(os.path.join(pfx, "dosdevices"), exist_ok=True)
        try:
            c_file = os.path.join(tmp, "gdip_chk.c")
            out_bin = os.path.join(tmp, "gdip_chk")
            with open(c_file, "w", encoding="utf-8") as f:
                f.write(c_src)
            subprocess.run([winegcc, c_file, "-lgdiplus", "-o", out_bin],
                           capture_output=True, text=True, check=True, timeout=20)

            for reg_name in ("system.reg", "user.reg", "userdef.reg"):
                src_reg = os.path.join(base_pfx, reg_name)
                if os.path.isfile(src_reg):
                    shutil.copy2(src_reg, os.path.join(pfx, reg_name))
            with open(os.path.join(pfx, ".update-timestamp"), "w", encoding="ascii") as f:
                f.write("disable\n")
            os.symlink(os.path.join(base_pfx, "drive_c"), os.path.join(pfx, "drive_c"))
            os.symlink("../drive_c", os.path.join(pfx, "dosdevices", "c:"))
            os.symlink("/", os.path.join(pfx, "dosdevices", "z:"))

            subprocess.run([sys.executable, self.SCRIPT, pfx],
                           capture_output=True, text=True, check=True, timeout=10)

            for locale_val in ("zh_CN.UTF-8", "C.UTF-8"):
                env = dict(os.environ, WINEPREFIX=pfx, WINEDEBUG="-all",
                           WINEDLLOVERRIDES="mscoree,mshtml=",
                           LANG=locale_val, LC_ALL=locale_val, DISPLAY="")
                res = subprocess.run([wine, out_bin + ".exe.so"],
                                     env=env, capture_output=True, text=True, timeout=25)
                self.assertEqual(res.returncode, 0, f"{locale_val}: {res.stdout}\n{res.stderr}")
                self.assertIn("FAMILY=Noto Serif CJK SC", res.stdout)
                m = re.search(r"HEIGHT=([0-9.]+)\s+PIXELS=(\d+)", res.stdout)
                self.assertIsNotNone(m, res.stdout)
                self.assertLessEqual(float(m.group(1)), 23.0)
                self.assertGreater(int(m.group(2)), 0)
        finally:
            subprocess.run([wineserver, "-k"], env=dict(os.environ, WINEPREFIX=pfx),
                           capture_output=True, timeout=10)
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    loader = unittest.TestLoader()
    suite = unittest.TestSuite([
        loader.loadTestsFromTestCase(DoneFieldTest),
        loader.loadTestsFromName("test_auth_required", DoneAuthTest),
        loader.loadTestsFromTestCase(FwdProxyAndPs1ClientTest),
        loader.loadTestsFromTestCase(ConfigurePrefixFontsTest),
    ])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
