#!/usr/bin/env python3
"""HTTP bridge between the container's local Redis (used by Wine builtin htesport.dll)
and remote game-side clients over a single HTTP/HTTPS port (shared with noVNC via nginx).

Endpoints:
  GET  /api/health                -> 200 JSON status
  GET  /api/launch?timeout=25     -> 200 JSON job payload (gzip if accepted) or 204 No Content
  POST /api/done/<job_id>         -> 200 JSON {"ok": true}, forwards rc + stats.dmp to Redis

Auth:
  If RA2OL_API_TOKEN is set, every /api/* request must include either:
    Authorization: Bearer <token>
    or X-Token: <token>
"""
import argparse
import gzip
import hmac
import json
import os
import re
import signal
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import redis


JOB_ID_RE = re.compile(r"^[A-Za-z0-9_.-]{1,128}$")


def ts() -> str:
    return time.strftime("%Y-%m-%d %H:%M:%S")


def log(msg: str) -> None:
    print(f"[http_bridge {ts()}] {msg}", flush=True)


def parse_shim_payload(raw_bytes: bytes) -> dict:
    """Parse key=value lines pushed by htesport_shim.c into a structured JSON dict."""
    text = raw_bytes.decode("ascii", errors="replace")
    kv = {}
    for line in text.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            kv[k] = v
    files = {}
    for fname in ("spawn.ini", "mp.dat", "spawner.xdp"):
        if fname in kv:
            files[fname] = kv[fname]
    return {
        "job_id": kv.get("job_id", ""),
        "cmd": kv.get("cmd", ""),
        "files": files,
    }


class BridgeServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, addr, redis_pool, queue_name: str, api_token: str):
        super().__init__(addr, BridgeHandler)
        self.redis_pool = redis_pool
        self.queue_name = queue_name
        self.api_token = api_token

    def get_redis(self) -> redis.Redis:
        return redis.Redis(connection_pool=self.redis_pool, decode_responses=False)


class BridgeHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        log(f"{self.address_string()} {fmt % args}")

    def _send_json(self, code: int, obj: dict, allow_gzip: bool = False):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        use_gzip = allow_gzip and "gzip" in (self.headers.get("Accept-Encoding") or "").lower()
        if use_gzip:
            body = gzip.compress(body, compresslevel=5)
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        if use_gzip:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_empty(self, code: int):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

    def _check_auth(self) -> bool:
        expected = self.server.api_token
        if not expected:
            return True
        auth = self.headers.get("Authorization") or ""
        token = ""
        if auth.lower().startswith("bearer "):
            token = auth[7:].strip()
        if not token:
            token = (self.headers.get("X-Token") or "").strip()
        if token and hmac.compare_digest(token, expected):
            return True
        self._send_json(401, {"error": "unauthorized"})
        return False

    def do_GET(self):
        if not self._check_auth():
            return
        parsed = urlparse(self.path)
        path = parsed.path.rstrip("/")

        if path == "/api/health":
            try:
                r = self.server.get_redis()
                r.ping()
                qlen = r.llen(self.server.queue_name)
                self._send_json(200, {
                    "ok": True,
                    "transport": "http",
                    "queue": self.server.queue_name,
                    "queue_len": qlen,
                    "auth": bool(self.server.api_token),
                })
            except Exception as e:
                self._send_json(503, {"ok": False, "error": str(e)})
            return

        if path == "/api/launch":
            qs = parse_qs(parsed.query)
            try:
                timeout = int(qs.get("timeout", ["25"])[0])
            except ValueError:
                timeout = 25
            timeout = max(1, min(timeout, 55))
            try:
                r = self.server.get_redis()
                item = r.blpop(self.server.queue_name, timeout=timeout)
            except Exception as e:
                self._send_json(503, {"error": f"redis error: {e}"})
                return
            if not item:
                self._send_empty(204)
                return
            _, raw_payload = item
            job = parse_shim_payload(raw_payload)
            log(f"dispatched job_id={job['job_id']} files={list(job['files'].keys())}")
            self._send_json(200, job, allow_gzip=True)
            return

        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self._check_auth():
            return
        parsed = urlparse(self.path)
        path = parsed.path.rstrip("/")

        if path.startswith("/api/done/"):
            job_id = path[len("/api/done/"):]
            if not JOB_ID_RE.match(job_id):
                self._send_json(400, {"error": "invalid job_id"})
                return
            try:
                length = int(self.headers.get("Content-Length") or "0")
            except ValueError:
                self._send_json(400, {"error": "invalid Content-Length"})
                return
            if length <= 0 or length > 16 * 1024 * 1024:
                self._send_json(400, {"error": "body size out of range"})
                return
            raw = self.rfile.read(length)
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:
                self._send_json(400, {"error": "invalid JSON"})
                return
            if not isinstance(data, dict):
                self._send_json(400, {"error": "JSON body must be an object"})
                return
            try:
                rc_raw = data.get("rc", 0)
                if isinstance(rc_raw, bool) or not isinstance(rc_raw, (int, str)):
                    raise ValueError("rc must be an integer")
                rc = int(rc_raw)
            except (TypeError, ValueError):
                self._send_json(400, {"error": "invalid rc"})
                return
            # Canonical field is "stats_dmp". Older clients (early ra2_bridge_client.c
            # builds) sent "stats.dmp"; accept it so their match results are not lost.
            if data.get("stats_dmp"):
                stats_b64 = str(data.get("stats_dmp")).strip()
            elif data.get("stats.dmp"):
                stats_b64 = str(data.get("stats.dmp")).strip()
                log(f"WARNING job_id={job_id}: legacy field 'stats.dmp' used in /api/done; send 'stats_dmp' instead")
            else:
                stats_b64 = ""
            if not stats_b64:
                log(f"WARNING job_id={job_id}: /api/done without stats.dmp content (rc={data.get('rc', 0)})")
            lines = [f"rc={rc}"]
            if stats_b64:
                lines.append(f"stats.dmp={stats_b64}")
            done_payload = ("\n".join(lines) + "\n").encode("ascii")
            done_key = f"ra2ol:done:{job_id}"
            try:
                r = self.server.get_redis()
                r.rpush(done_key, done_payload)
                r.expire(done_key, 600)
            except Exception as e:
                self._send_json(503, {"error": f"redis error: {e}"})
                return
            log(f"completed job_id={job_id} rc={rc} stats_b64_len={len(stats_b64)}")
            self._send_json(200, {"ok": True, "job_id": job_id, "rc": rc})
            return

        self._send_json(404, {"error": "not found"})


def main():
    ap = argparse.ArgumentParser(description="RA2OL HTTP bridge over local Redis")
    ap.add_argument("--bind", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=6081)
    ap.add_argument("--redis-host", default=os.environ.get("RA2OL_REDIS_HOST", "127.0.0.1"))
    ap.add_argument("--redis-port", type=int, default=int(os.environ.get("RA2OL_REDIS_PORT", "6379")))
    ap.add_argument("--redis-password", default=os.environ.get("RA2OL_REDIS_PASSWORD", "") or None)
    ap.add_argument("--redis-username", default=os.environ.get("RA2OL_REDIS_USERNAME", "") or None)
    ap.add_argument("--queue", default=os.environ.get("RA2OL_REDIS_QUEUE", "ra2ol:launch"))
    ap.add_argument("--token", default=os.environ.get("RA2OL_API_TOKEN", ""))
    args = ap.parse_args()

    pool = redis.ConnectionPool(
        host=args.redis_host,
        port=args.redis_port,
        username=args.redis_username,
        password=args.redis_password,
        max_connections=32,
    )
    server = BridgeServer((args.bind, args.port), pool, args.queue, args.token)

    def _stop(signum, frame):
        log(f"received signal {signum}, shutting down...")
        raise KeyboardInterrupt()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    log(f"listening on http://{args.bind}:{args.port} (redis={args.redis_host}:{args.redis_port} queue={args.queue} token={'set' if args.token else 'none'})")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
