#!/usr/bin/env python3
"""
Local Mock Lobby HTTP Bridge + CnCNet/RA2OL UDP Tunnel Relay for RA2 iPad AOT testing.

Implements the exact ra2cloud single-port HTTP bridge contract:
  - GET  /api/health
  - GET  /api/launch?timeout=25   -> 204 or 200 JSON (optional gzip)
                                     {"job_id", "cmd", "files": {"spawn.ini", "mp.dat", "spawner.xdp"}}
  - POST /api/done/<job_id>       -> {"rc": int, "stats.dmp": "<base64>"}
  - POST /api/enqueue             -> (test helper) enqueue a launch job on demand

Also runs a local CnCNet/RA2OL UDP tunnel relay on UDP 127.0.0.1:<udp_port>
(CnCNet tunnel packet format: 2-byte big-endian src_id + 2-byte big-endian dst_id + payload).
"""
import argparse
import base64
import gzip
import json
import os
import queue
import socket
import struct
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

FIXTURE_DIR = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixtures"))


class UDPTunnelRelay(threading.Thread):
    """Minimal CnCNet/RA2OL UDP tunnel relay (4-byte header: uint16 src_id, uint16 dst_id)."""
    def __init__(self, host: str, port: int):
        super().__init__(daemon=True)
        self.host = host
        self.port = port
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind((host, port))
        self.clients = {}  # client_id (uint16) -> (ip, port)
        self.packets_forwarded = 0
        self.packets_received = 0
        self.packets_dropped = 0
        self.running = True
        self.log_path = os.environ.get("RA2_TUNNEL_LOG", "")
        self.log_left = 60
        # Packets whose destination client has not sent anything yet are held briefly
        # (dst_id -> [(time, data)]) and flushed as soon as that client registers,
        # so a peer that starts a few seconds earlier does not lose its handshake packets.
        self.pending = {}
        self.pending_ttl = 15.0
        self.packets_queued = 0

    def run(self):
        self.sock.settimeout(0.5)
        while self.running:
            try:
                data, addr = self.sock.recvfrom(65535)
            except socket.timeout:
                continue
            except OSError:
                break
            self.packets_received += 1
            if len(data) < 4:
                self.packets_dropped += 1
                continue
            # RA2OL / CnCNet5 tunnel v2: 4-byte header = uint16 BE sender_id + uint16 BE receiver_id.
            # sender_id/receiver_id are the players' spawn.ini Port values interpreted as uint16
            # (e.g. Port=-12353 -> 53183 = 0xcfbf, Port=28581 -> 0x6fa5).
            src_id, dst_id = struct.unpack("!HH", data[:4])
            if src_id != 0:
                self.clients[src_id] = addr
            action = "drop_unknown_dst"
            if dst_id == 0:
                # Registration / keepalive to the tunnel server itself: learn endpoint, no forward.
                action = "keepalive"
            else:
                target = self.clients.get(dst_id)
                if target:
                    self.sock.sendto(data, target)
                    self.packets_forwarded += 1
                    action = f"forward->{target[0]}:{target[1]}"
                else:
                    q = self.pending.setdefault(dst_id, [])
                    if len(q) < 512:
                        q.append((time.time(), data))
                        self.packets_queued += 1
                        action = "queued_unknown_dst"
                    else:
                        self.packets_dropped += 1
            # Flush any packets that were waiting for this sender to register.
            if src_id in self.pending:
                now = time.time()
                for ts, pdata in self.pending.pop(src_id):
                    if now - ts <= self.pending_ttl:
                        self.sock.sendto(pdata, addr)
                        self.packets_forwarded += 1
                    else:
                        self.packets_dropped += 1
            # Expire stale queued packets.
            now = time.time()
            for did in list(self.pending):
                keep = [(ts, pd) for ts, pd in self.pending[did] if now - ts <= self.pending_ttl]
                self.packets_dropped += len(self.pending[did]) - len(keep)
                if keep:
                    self.pending[did] = keep
                else:
                    del self.pending[did]
            if self.log_path and (self.log_left > 0 or self.packets_received % 200 == 0):
                self.log_left -= 1
                with open(self.log_path, "a") as lf:
                    lf.write(f"{time.strftime('%H:%M:%S')} #{self.packets_received} from {addr[0]}:{addr[1]} len={len(data)} "
                             f"src={src_id}(0x{src_id:04x}) dst={dst_id}(0x{dst_id:04x}) {action} "
                             f"fwd_total={self.packets_forwarded} hdr={data[:8].hex()}\n")

    def stop(self):
        self.running = False
        try:
            self.sock.close()
        except OSError:
            pass


class LobbyState:
    def __init__(self, token: str, fixture_dir: str, auto_enqueue: bool):
        self.token = token
        self.fixture_dir = fixture_dir
        self.jobs = queue.Queue()
        self.results = {}
        self.done_events = {}
        if auto_enqueue:
            self.enqueue_fixture_job()

    def build_fixture_files(self, spawn_override: bytes = None):
        files = {}
        for name, src in [
            ("spawn.ini", "spawn_2p_sample.ini"),
            ("mp.dat", "mp.dat"),
            ("spawner.xdp", "spawner.xdp"),
        ]:
            if name == "spawn.ini" and spawn_override is not None:
                raw = spawn_override
            else:
                with open(os.path.join(self.fixture_dir, src), "rb") as f:
                    raw = f.read()
            files[name] = base64.b64encode(raw).decode("ascii")
        return files

    def enqueue_fixture_job(self, spawn_override: bytes = None):
        job_id = f"mock-{uuid.uuid4().hex[:10]}"
        payload = {
            "job_id": job_id,
            "cmd": "gamemd-spawn.exe -SPAWN",
            "files": self.build_fixture_files(spawn_override),
        }
        self.done_events[job_id] = threading.Event()
        self.jobs.put(payload)
        return job_id


def make_handler(state: LobbyState, tunnel: UDPTunnelRelay):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            sys_ts = time.strftime("%H:%M:%S")
            print(f"[{sys_ts}] {self.address_string()} {fmt % args}", flush=True)

        def _auth_ok(self):
            if not state.token:
                return True
            auth = self.headers.get("Authorization", "")
            xtok = self.headers.get("X-Token", "")
            return auth == f"Bearer {state.token}" or xtok == state.token

        def _send_json(self, code: int, obj: dict, allow_gzip: bool = False):
            raw = json.dumps(obj).encode("utf-8")
            use_gz = allow_gzip and "gzip" in self.headers.get("Accept-Encoding", "").lower()
            if use_gz:
                raw = gzip.compress(raw)
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            if use_gz:
                self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            parsed = urlparse(self.path)
            if parsed.path == "/api/health":
                self._send_json(200, {
                    "ok": True,
                    "queued_jobs": state.jobs.qsize(),
                    "completed_jobs": len(state.results),
                    "udp_tunnel_port": tunnel.port if tunnel else None,
                    "udp_packets_forwarded": tunnel.packets_forwarded if tunnel else 0,
                    "udp_packets_received": tunnel.packets_received if tunnel else 0,
                    "udp_packets_dropped": tunnel.packets_dropped if tunnel else 0,
                    "udp_packets_queued_initially": tunnel.packets_queued if tunnel else 0,
                })
                return
            if not self._auth_ok():
                self._send_json(401, {"error": "unauthorized"})
                return
            if parsed.path == "/api/results":
                self._send_json(200, {"results": state.results})
                return
            if parsed.path == "/api/launch":
                qs = parse_qs(parsed.query)
                timeout = min(max(float(qs.get("timeout", ["25"])[0]), 0.1), 60.0)
                try:
                    job = state.jobs.get(timeout=timeout)
                except queue.Empty:
                    self.send_response(204)
                    self.end_headers()
                    return
                self._send_json(200, job, allow_gzip=True)
                return
            self._send_json(404, {"error": "not_found"})

        def do_POST(self):
            parsed = urlparse(self.path)
            if not self._auth_ok():
                self._send_json(401, {"error": "unauthorized"})
                return
            clen = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(clen) if clen > 0 else b"{}"
            if parsed.path == "/api/enqueue":
                job_id = state.enqueue_fixture_job(body if body and body != b"{}" else None)
                self._send_json(200, {"ok": True, "job_id": job_id})
                return
            if parsed.path.startswith("/api/done/"):
                job_id = parsed.path[len("/api/done/"):]
                try:
                    data = json.loads(body.decode("utf-8"))
                except Exception as e:
                    self._send_json(400, {"error": f"bad_json: {e}"})
                    return
                # Canonical field is "stats_dmp" (docs/ARCHITECTURE.md, docker/http_bridge.py).
                # The legacy "stats.dmp" key is still accepted, with a warning.
                if "stats_dmp" in data:
                    stats_b64 = data.get("stats_dmp") or ""
                elif "stats.dmp" in data:
                    stats_b64 = data.get("stats.dmp") or ""
                    print(f"[{time.strftime('%H:%M:%S')}] WARNING job_id={job_id}: legacy field "
                          f"'stats.dmp' used in /api/done; send 'stats_dmp' instead", flush=True)
                else:
                    stats_b64 = ""
                try:
                    stats_bytes = base64.b64decode(stats_b64) if stats_b64 else b""
                except Exception:
                    stats_bytes = b""
                rc = data.get("rc")
                ok = bool(stats_bytes) and rc in (0, "0", None)
                reason = None
                if not stats_bytes:
                    reason = "missing_or_empty_stats"
                elif not ok:
                    reason = f"nonzero_rc:{rc}"
                state.results[job_id] = {
                    "rc": rc,
                    "stats_len": len(stats_bytes),
                    "ok": ok,
                    "reason": reason,
                }
                if not ok:
                    print(f"[{time.strftime('%H:%M:%S')}] RESULT FAIL job_id={job_id} rc={rc} "
                          f"stats_len={len(stats_bytes)} reason={reason}", flush=True)
                if job_id in state.done_events:
                    state.done_events[job_id].set()
                # Transport succeeded (HTTP 200, same as the real bridge); the match
                # outcome is recorded in state.results and exposed via /api/results.
                self._send_json(200, {"ok": True, "job_id": job_id, "stats_len": len(stats_bytes),
                                      "result_ok": ok})
                return
            self._send_json(404, {"error": "not_found"})

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--http-port", type=int, default=16080)
    ap.add_argument("--udp-port", type=int, default=50000)
    ap.add_argument("--token", default="")
    ap.add_argument("--fixture-dir", default=FIXTURE_DIR)
    ap.add_argument("--auto-enqueue", action="store_true")
    args = ap.parse_args()

    tunnel = UDPTunnelRelay(args.host, args.udp_port) if args.udp_port > 0 else None
    if tunnel:
        tunnel.start()
    state = LobbyState(args.token, args.fixture_dir, args.auto_enqueue)
    srv = ThreadingHTTPServer((args.host, args.http_port), make_handler(state, tunnel))
    print(f"Mock lobby listening on http://{args.host}:{args.http_port} (UDP tunnel: {args.udp_port})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        if tunnel:
            tunnel.stop()
        srv.server_close()


if __name__ == "__main__":
    main()
