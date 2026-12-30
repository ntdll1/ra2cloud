#!/usr/bin/env python3
"""
Local Mock Lobby HTTP Bridge + CnCNet/RA2OL UDP Tunnel Relay for RA2 iPad AOT testing.

Implements the exact ra2cloud single-port HTTP bridge contract:
  - GET  /api/health
  - GET  /api/launch?timeout=25   -> 204 or 200 JSON (optional gzip)
                                     {"job_id", "cmd" (Base64), "files": {"spawn.ini", "mp.dat", "spawner.xdp"}}
  - GET  /api/launch?timeout=25&client_id=<id>
                                  -> directed claim: only jobs enqueued with target=<id>
  - POST /api/done/<job_id>       -> {"rc": int, "stats_dmp": "<base64>"} (legacy "stats.dmp" accepted)
  - GET  /api/results             -> recorded /api/done results
  - POST /api/enqueue             -> (test helper) enqueue a launch job on demand.
                                     Body may be raw spawn.ini (legacy) or JSON
                                     {"target", "spawn_ini" | "spawn_ini_b64", "files", "cmd"}.
                                     /api/enqueue takes cmd as a plain command line and the
                                     harness encodes it as Base64, like the real lobby shim.
                                     Missing mp.dat / spawner.xdp are taken from the game dir.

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
        # Lobby reuse: client_id -> endpoint mappings survive the end of a match.
        # A mapping whose local UDP port is no longer bound by any socket is stale
        # (that game process has exited), so packets for it are queued like packets
        # for an unknown destination instead of being sent to a dead port.
        self.stale_mappings_cleared = 0

    @staticmethod
    def _bound_udp_ports():
        """Local UDP ports currently bound on this host, or None if unknown."""
        ports = set()
        seen = False
        for path in ("/proc/net/udp", "/proc/net/udp6"):
            try:
                with open(path) as f:
                    lines = f.read().splitlines()[1:]
            except OSError:
                continue
            seen = True
            for line in lines:
                parts = line.split()
                if len(parts) > 1 and ":" in parts[1]:
                    try:
                        ports.add(int(parts[1].rsplit(":", 1)[1], 16))
                    except ValueError:
                        pass
        return ports if seen else None

    def _drop_stale_target(self, dst_id):
        target = self.clients.get(dst_id)
        if not target:
            return None
        bound = self._bound_udp_ports()
        if bound is not None and target[1] not in bound:
            del self.clients[dst_id]
            self.stale_mappings_cleared += 1
            return None
        return target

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
                target = self._drop_stale_target(dst_id)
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


def _find_ci(directory: str, names):
    """Case-insensitive lookup of the first existing name inside directory."""
    if not directory or not os.path.isdir(directory):
        return None
    try:
        entries = {e.lower(): e for e in os.listdir(directory)}
    except OSError:
        return None
    for n in names:
        real = entries.get(n.lower())
        if real:
            path = os.path.join(directory, real)
            if os.path.isfile(path) and os.path.getsize(path) > 0:
                return path
    return None


class FixtureError(Exception):
    pass


class LobbyState:
    """Job queues.

    Jobs without a target go to the legacy FIFO queue (old clients keep the old
    behaviour).  Jobs with a target go to a per-client queue and are only handed
    to GET /api/launch?...&client_id=<target>.
    """

    def __init__(self, token: str, fixture_dir: str, auto_enqueue: bool,
                 game_dir: str = "", map_name: str = "", spawn_ini: str = ""):
        self.token = token
        self.spawn_ini = spawn_ini
        self.fixture_dir = fixture_dir
        self.game_dir = game_dir
        self.map_name = map_name
        self.jobs = queue.Queue()          # legacy untargeted FIFO
        self.targeted = {}                 # target -> [payload, ...]
        self.cond = threading.Condition()
        self.results = {}
        self.done_events = {}
        self.lock = threading.Lock()
        if auto_enqueue:
            try:
                self.enqueue_fixture_job()
            except FixtureError as e:
                print(f"[mock] WARNING --auto-enqueue skipped: {e}", flush=True)

    # ---- fixtures -------------------------------------------------------
    def _spawn_bytes(self):
        if self.spawn_ini:
            # --spawn-ini: explicit default spawn.ini (e.g. a 1P-vs-AI fixture).
            if not os.path.isfile(self.spawn_ini):
                raise FixtureError(f"--spawn-ini file not found: {self.spawn_ini}")
            with open(self.spawn_ini, "rb") as f:
                return f.read()
        path = _find_ci(self.fixture_dir, ["spawn_2p_sample.ini"])
        if not path:
            raise FixtureError(f"spawn_2p_sample.ini not found in fixture dir {self.fixture_dir}")
        with open(path, "rb") as f:
            return f.read()

    def _map_bytes(self):
        path = _find_ci(self.fixture_dir, ["mp.dat"])
        if not path and self.map_name:
            if os.path.isfile(self.map_name):
                path = self.map_name
            else:
                path = _find_ci(self.game_dir, [self.map_name])
            if not path:
                raise FixtureError(f"map {self.map_name!r} not found (game dir {self.game_dir!r})")
        if not path:
            path = _find_ci(self.game_dir, ["mp.dat"])
        if not path:
            raise FixtureError(
                "no map for mp.dat: put mp.dat in the fixture dir, or pass --map <name.map> "
                f"with the game assets available (game dir {self.game_dir!r}"
                f"{'' if os.path.isdir(self.game_dir) else ' does not exist'}; override with --game-dir or RA2_GAME_DIR)")
        with open(path, "rb") as f:
            return f.read()

    def _spawner_bytes(self):
        path = _find_ci(self.fixture_dir, ["spawner.xdp"]) or \
            _find_ci(self.game_dir, ["spawner.xdp", "spawner2.xdp"])
        if not path:
            raise FixtureError(
                "no spawner.xdp: put it in the fixture dir, or make the game assets available "
                f"(looked for spawner.xdp / spawner2.xdp in game dir {self.game_dir!r}"
                f"{'' if os.path.isdir(self.game_dir) else ', which does not exist'}; override with --game-dir or RA2_GAME_DIR)")
        with open(path, "rb") as f:
            return f.read()

    def build_fixture_files(self, spawn_override: bytes = None, file_overrides: dict = None):
        file_overrides = file_overrides or {}
        raw = {
            "spawn.ini": spawn_override if spawn_override is not None else None,
            "mp.dat": None,
            "spawner.xdp": None,
        }
        for name, b64 in file_overrides.items():
            if name in raw:
                raw[name] = base64.b64decode(b64)
        if raw["spawn.ini"] is None:
            raw["spawn.ini"] = self._spawn_bytes()
        if raw["mp.dat"] is None:
            raw["mp.dat"] = self._map_bytes()
        if raw["spawner.xdp"] is None:
            raw["spawner.xdp"] = self._spawner_bytes()
        return {k: base64.b64encode(v).decode("ascii") for k, v in raw.items()}

    # ---- queue ----------------------------------------------------------
    def enqueue_fixture_job(self, spawn_override: bytes = None, target: str = None,
                            file_overrides: dict = None, cmd: str = None):
        payload = {
            "job_id": f"mock-{uuid.uuid4().hex[:10]}",
            "cmd": base64.b64encode((cmd or "gamemd-spawn.exe -SPAWN").encode("utf-8")).decode("ascii"),
            "files": self.build_fixture_files(spawn_override, file_overrides),
        }
        if target:
            payload["target"] = target
        with self.cond:
            self.done_events[payload["job_id"]] = threading.Event()
            if target:
                self.targeted.setdefault(target, []).append(payload)
            else:
                self.jobs.put(payload)
            self.cond.notify_all()
        return payload["job_id"]

    def claim(self, client_id: str, timeout: float):
        """Return a job for client_id (or an untargeted job when client_id is empty)."""
        deadline = time.time() + timeout
        with self.cond:
            while True:
                if client_id:
                    q = self.targeted.get(client_id)
                    if q:
                        return q.pop(0)
                else:
                    try:
                        return self.jobs.get_nowait()
                    except queue.Empty:
                        pass
                remaining = deadline - time.time()
                if remaining <= 0:
                    return None
                self.cond.wait(remaining)

    def queue_summary(self):
        with self.cond:
            return {
                "queued_jobs": self.jobs.qsize(),
                "queued_targeted": {k: len(v) for k, v in self.targeted.items() if v},
            }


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
                    **state.queue_summary(),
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
                # Optional directed claim: only jobs enqueued with target == client_id.
                # Without client_id the legacy untargeted FIFO queue is used.
                client_id = (qs.get("client_id", [""])[0] or "").strip()
                job = state.claim(client_id, timeout)
                if job is None:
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
                target = None
                spawn_override = None
                file_overrides = None
                cmd = None
                stripped = body.strip()
                if stripped.startswith(b"{"):
                    # JSON form: {"target": "...", "spawn_ini": "<text>" | "spawn_ini_b64": "...",
                    #             "files": {"spawn.ini"|"mp.dat"|"spawner.xdp": "<base64>"}, "cmd": "..."}
                    try:
                        spec = json.loads(stripped.decode("utf-8")) if stripped != b"{}" else {}
                    except Exception as e:
                        self._send_json(400, {"error": f"bad_json: {e}"})
                        return
                    if not isinstance(spec, dict):
                        self._send_json(400, {"error": "enqueue body must be a JSON object"})
                        return
                    target = spec.get("target") or None
                    if spec.get("spawn_ini_b64"):
                        spawn_override = base64.b64decode(spec["spawn_ini_b64"])
                    elif spec.get("spawn_ini") is not None:
                        spawn_override = str(spec["spawn_ini"]).encode("utf-8")
                    file_overrides = spec.get("files") or None
                    cmd = spec.get("cmd") or None
                elif body and body != b"{}":
                    # Legacy form: raw spawn.ini bytes.
                    spawn_override = body
                if target is not None and not isinstance(target, str):
                    self._send_json(400, {"error": "target must be a string"})
                    return
                try:
                    job_id = state.enqueue_fixture_job(spawn_override, target, file_overrides, cmd)
                except FixtureError as e:
                    self._send_json(503, {"error": "fixture_unavailable", "detail": str(e)})
                    return
                except Exception as e:
                    self._send_json(400, {"error": f"enqueue_failed: {e}"})
                    return
                self._send_json(200, {"ok": True, "job_id": job_id, "target": target})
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
                stats_field = None
                if "stats_dmp" in data:
                    stats_b64 = data.get("stats_dmp") or ""
                    stats_field = "stats_dmp"
                elif "stats.dmp" in data:
                    stats_field = "stats.dmp"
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
                    "stats_field": stats_field,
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
    ap = argparse.ArgumentParser(epilog="Mock lobby for local testing only; do not run on a publicly reachable machine.")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--http-port", type=int, default=16080)
    ap.add_argument("--udp-port", type=int, default=50000)
    ap.add_argument("--udp-host", default=None,
                    help="bind address for the UDP tunnel (default: --host). Wine rewrites "
                         "[Tunnel] Ip=127.0.0.1 to 0.0.0.127 in spawn.ini, so use 0.0.0.0 to receive those packets. "
                         "LOCAL TESTING ONLY: do not run on a publicly reachable machine.")
    ap.add_argument("--token", default="")
    ap.add_argument("--fixture-dir", default=FIXTURE_DIR)
    ap.add_argument("--auto-enqueue", action="store_true")
    ap.add_argument("--spawn-ini", default="",
                    help="spawn.ini used for --auto-enqueue and for /api/enqueue requests without a "
                         "spawn_ini (default: spawn_2p_sample.ini in --fixture-dir)")
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", "/workspace/HTRA2Game"),
                    help="game assets used to supply mp.dat / spawner.xdp when the fixture dir lacks them")
    ap.add_argument("--map", default=os.environ.get("RA2_MAP", ""),
                    help="map file name inside --game-dir (or a path) delivered as mp.dat")
    args = ap.parse_args()
    if args.spawn_ini and not os.path.isfile(args.spawn_ini):
        ap.error(f"--spawn-ini file not found: {args.spawn_ini}")

    tunnel = UDPTunnelRelay(args.udp_host or args.host, args.udp_port) if args.udp_port > 0 else None
    if tunnel:
        tunnel.start()
    state = LobbyState(args.token, args.fixture_dir, args.auto_enqueue, args.game_dir, args.map,
                       args.spawn_ini)
    srv = ThreadingHTTPServer((args.host, args.http_port), make_handler(state, tunnel))
    print(f"Mock lobby listening on http://{args.host}:{args.http_port} "
          f"(UDP tunnel: {args.udp_host or args.host}:{args.udp_port}; default spawn.ini: "
          f"{args.spawn_ini or os.path.join(args.fixture_dir, 'spawn_2p_sample.ini')})", flush=True)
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
