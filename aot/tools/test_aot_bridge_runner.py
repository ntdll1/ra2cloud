#!/usr/bin/env python3
"""Self-test for aot/tools/run_aot_bridge.py against docker/http_bridge.py (in-memory FakeRedis).

Verifies:
  1. [Tunnel] Ip= classification & negative-int32 normalization (dotted, uint32, int32_negative)
  2. Dual-arch (x86_64 and qemu-aarch64) end-to-end poll -> files written to isolated --user-dir
     (leaving --game-dir untouched) -> runner execution -> stats.dmp POST /api/done/<job_id> -> Redis done queue.
"""
import base64
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE))

import run_aot_bridge as rab  # noqa: E402
import test_bridge_edges as tbe  # noqa: E402


class RunAotBridgeTest(unittest.TestCase):
    def test_tunnel_ip_formats_and_negative_int32_fix(self):
        # 1. Big-endian uint32 (Windows HTPlatform Binkw64 format, e.g. 192.168.1.190 -> 3232235966)
        c_u32 = rab.classify_ip_token("3232235966")
        self.assertEqual(c_u32["format"], "uint32")
        self.assertEqual(c_u32["resolved"], "192.168.1.190")
        self.assertTrue(c_u32["inet_addr_ok"])

        # 2. Dotted IPv4
        c_dot = rab.classify_ip_token("47.100.20.30")
        self.assertEqual(c_dot["format"], "dotted")
        self.assertEqual(c_dot["resolved"], "47.100.20.30")
        self.assertTrue(c_dot["inet_addr_ok"])

        # 3. Negative signed int32 (-1062731330 == 192.168.1.190) -> normalized in spawn.ini
        with tempfile.TemporaryDirectory() as td:
            sp = Path(td) / "spawn.ini"
            sp.write_bytes(
                b"[Settings]\r\nName=PlayerA\r\nScenario=mp.dat\r\nGameID=9988\r\nPort=28581\r\n"
                b"[Other1]\r\nName=PlayerB\r\nSide=2\r\nIp=0.0.0.0\r\nPort=28582\r\n"
                b"[Tunnel]\r\nIp=-1062731330\r\nPort=50000\r\n"
            )
            audit = rab.audit_and_fix_spawn_ini(sp)
            self.assertEqual(audit["tunnel_ip_format"], "int32_negative")
            self.assertEqual(audit["tunnel_ip_resolved"], "192.168.1.190")
            self.assertTrue(audit["tunnel_inet_addr_ok"])
            self.assertEqual(audit["local_bind_udp_port"], 0)
            self.assertIn(b"Ip=192.168.1.190\r\n", sp.read_bytes())

    def test_dual_arch_bridge_cycle_against_docker_http_bridge(self):
        tok = "unit_test_secret_token_do_not_log"
        br = tbe.Bridge(tbe.load_bridge(), token=tok)
        try:
            with tempfile.TemporaryDirectory() as td:
                td_path = Path(td)
                env_file = td_path / "test.env"
                env_file.write_text(f"RA2OL_API_TOKEN={tok}\n", encoding="utf-8")
                os.chmod(env_file, 0o600)

                for arch in ("x86_64", "aarch64"):
                    runner = rab.DEFAULT_RUNNER_A64 if arch == "aarch64" else rab.DEFAULT_RUNNER_X86
                    if not os.path.isfile(runner):
                        self.skipTest(f"runner not present: {runner}")
                    job_id = f"job_{arch}_01"
                    spawn_bytes = (
                        b"[Settings]\r\nName=PlayerA\r\nScenario=mp.dat\r\nGameID=12345\r\nGameSpeed=1\r\nPort=28581\r\n"
                        b"[Other1]\r\nName=PlayerB\r\nSide=1\r\nIp=0.0.0.0\r\nPort=28582\r\n"
                        b"[Tunnel]\r\nIp=3232235966\r\nPort=50000\r\n"
                    )
                    payload = "\n".join([
                        f"job_id={job_id}",
                        "cmd=" + base64.b64encode(b'"C:\\HTRA2Game\\gamemd-spawn.exe" -SPAWN').decode(),
                        "spawn.ini=" + base64.b64encode(spawn_bytes).decode(),
                        "mp.dat=" + base64.b64encode(b"MAPDATA" * 16).decode(),
                        "spawner.xdp=" + base64.b64encode(b"XDPDATA" * 8).decode(),
                    ]).encode("ascii")
                    br.fake.rpush("ra2ol:launch", payload)

                    user_dir = td_path / f"user_{arch}"
                    work_dir = td_path / f"work_{arch}"
                    res = subprocess.run(
                        [
                            sys.executable, str(HERE / "run_aot_bridge.py"),
                            "--arch", arch,
                            "--host", "127.0.0.1",
                            "--port", str(br.port),
                            "--env-file", str(env_file),
                            "--user-dir", str(user_dir),
                            "--work-dir", str(work_dir),
                            "--smoke-instead",
                            "--write-dummy-stats-on-smoke",
                        ],
                        capture_output=True,
                        text=True,
                        timeout=45,
                    )
                    self.assertNotIn(tok, res.stdout + res.stderr)
                    self.assertEqual(res.returncode, 0, msg=res.stderr + "\n" + res.stdout)
                    summary = json.loads(res.stdout)
                    self.assertTrue(summary["ok"])
                    self.assertEqual(summary["job_id"], job_id)
                    self.assertEqual(summary["post_done_rc"], 0)
                    self.assertEqual(summary["spawn_audit"]["tunnel_ip_format"], "uint32")
                    self.assertEqual(summary["spawn_audit"]["tunnel_ip_resolved"], "192.168.1.190")
                    self.assertEqual(summary["stats"]["oosy"], 0)

                    done_lines = br.done(job_id)
                    self.assertIsNotNone(done_lines)
                    done_txt = "\n".join(done_lines)
                    self.assertIn("rc=0", done_txt)
                    self.assertIn("stats.dmp=", done_txt)
        finally:
            br.close()

    def test_native_loader_bridge_cli_dual_arch(self):
        tok = "loader_cli_secret_token_never_echo"
        br = tbe.Bridge(tbe.load_bridge(), token=tok)
        try:
            with tempfile.TemporaryDirectory() as td:
                td_path = Path(td)
                # Minimal fake baked images so ra2_aot_run reaches lifted_stub entry and returns cleanly
                baked_dir = td_path / "baked"
                baked_dir.mkdir()
                (baked_dir / "gamemd_baked.bin").write_bytes(b"\x00" * 64)
                (baked_dir / "htesport_baked.bin").write_bytes(b"\x00" * 64)
                game_dir = td_path / "game_ro"
                game_dir.mkdir()

                rt_dir = REPO / "aot" / "runtime"
                for arch in ("x86_64", "aarch64"):
                    out_dir = td_path / f"bin_{arch}"
                    obj_dir = td_path / f"obj_{arch}"
                    subprocess.run(
                        [
                            "nice", "-n", "10", "make", "-C", str(rt_dir), "-j2", "all",
                            f"ARCH={arch}", "USE_SDL2=0",
                            f"OUT_DIR={out_dir}", f"OBJ_DIR={obj_dir}",
                            f"LIFTED_LIB={td_path / 'nonexistent_lifted.a'}",
                        ],
                        check=True,
                        capture_output=True,
                        text=True,
                        timeout=60,
                    )
                    runner_bin = out_dir / "ra2_aot_runner"
                    self.assertTrue(runner_bin.is_file())

                    job_id = f"native_loader_{arch}"
                    br.enqueue(job_id)
                    user_dir = td_path / f"loader_user_{arch}"
                    cmd = (["qemu-aarch64", "-L", "/usr/aarch64-linux-gnu"] if arch == "aarch64" else []) + [
                        str(runner_bin),
                        "--no-sdl2",
                        "--baked-dir", str(baked_dir),
                        "--game-dir", str(game_dir),
                        "--user-dir", str(user_dir),
                        "--bridge-host", "127.0.0.1",
                        "--bridge-port", str(br.port),
                        "--bridge-wait", "10",
                    ]
                    env = dict(os.environ, RA2OL_API_TOKEN=tok)
                    res = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=30)
                    self.assertNotIn(tok, res.stdout + res.stderr)
                    # Verify poll extracted all 3 files into user_dir (leaving game_dir untouched)
                    # and POST /api/done/<job_id> delivered completion to Redis
                    self.assertEqual(list(game_dir.iterdir()), [])
                    for fname in ("spawn.ini", "mp.dat", "spawner.xdp"):
                        self.assertTrue((user_dir / fname).is_file())
                    done_lines = br.done(job_id)
                    self.assertIsNotNone(done_lines, msg=res.stderr)
        finally:
            br.close()


if __name__ == "__main__":
    unittest.main()
