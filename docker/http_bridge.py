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
import ipaddress
import json
import os
import re
import signal
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, quote_plus, urlparse

import redis


JOB_ID_RE = re.compile(r"^[A-Za-z0-9_.-]{1,128}$")
CLIENT_IO_TIMEOUT = 30          # idle / stalled client socket, seconds
REDIS_CONNECT_TIMEOUT = 5
REDIS_SOCKET_TIMEOUT = 65       # must exceed the maximum /api/launch BLPOP (55 s)
SHUTDOWN_GRACE = 2.0
SHUTDOWN_DRAIN = 0.5
DONE_TTL = 600                  # lifetime of ra2ol:done:<job_id> in Redis
DONE_DEDUP_TTL = 3600           # how long a delivered job_id is remembered
DONE_DEDUP_MAX = 4096

_secrets = set()
_secrets_lock = threading.Lock()


def register_secret(value) -> None:
    if value:
        value = str(value)
        with _secrets_lock:
            _secrets.update((value, quote(value, safe=""), quote_plus(value, safe="")))


def redact(msg) -> str:
    text = str(msg)
    with _secrets_lock:
        secrets = sorted(_secrets, key=len, reverse=True)
    for secret in secrets:
        text = text.replace(secret, "[REDACTED]")
    text = re.sub(r"(?i)\b(Bearer\s+)[^\s\"',;]+", r"\1[REDACTED]", text)
    text = re.sub(r"(?i)((?:token|password|passwd|secret|authorization)\s*[=:]\s*)[^\s&,;]+",
                  r"\1[REDACTED]", text)
    return "".join(c if c.isprintable() else "?" for c in text)


def ts() -> str:
    return time.strftime("%Y-%m-%d %H:%M:%S")


_log_lock = threading.Lock()
_log_closed = False


def log(msg: str) -> None:
    line = f"[http_bridge {ts()}] {redact(msg)}"
    with _log_lock:
        if not _log_closed:
            print(line, flush=True)


def close_log() -> None:
    """Stop logging before interpreter exit.

    Handler threads are daemons. If one is writing to stdout while the
    interpreter finalizes, CPython aborts with _enter_buffered_busy.
    """
    global _log_closed
    with _log_lock:
        _log_closed = True


def parse_shim_payload(raw_bytes: bytes) -> dict:
    """Parse key=value lines pushed by htesport_shim.c into a structured JSON dict.

    cmd is standard padded Base64 of the original command-line bytes, just like
    the three file fields. The bridge forwards it unchanged; clients decode it.
    """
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
        host = addr[0]
        if isinstance(host, str) and host.startswith("[") and host.endswith("]"):
            host = host[1:-1]
            addr = (host, addr[1])
        if isinstance(host, str) and ":" in host:
            try:
                ipaddress.IPv6Address(host.split("%", 1)[0])
                self.address_family = socket.AF_INET6
            except ValueError:
                pass
        self._conn_lock = threading.Lock()
        self._connections = {}
        register_secret(api_token)
        self.redis_pool = redis_pool
        self.queue_name = queue_name
        self.api_token = api_token
        self._done_lock = threading.Lock()
        self._done_stripes = [threading.Lock() for _ in range(32)]
        self._done_seen = {}  # job_id -> (monotonic time, rc), oldest first
        super().__init__(addr, BridgeHandler)

    def get_redis(self) -> redis.Redis:
        return redis.Redis(connection_pool=self.redis_pool, decode_responses=False)

    def deliver_done(self, job_id: str, payload: bytes, rc: int):
        """Forward the first result for job_id to Redis.

        Returns None when this result was delivered, or the rc of the earlier
        result when job_id was already delivered (e.g. a client retry after a
        lost response). A failed RPUSH is not remembered, so a retry delivers.
        """
        done_key = f"ra2ol:done:{job_id}"
        with self._done_stripes[hash(job_id) % len(self._done_stripes)]:
            with self._done_lock:
                now = time.monotonic()
                while self._done_seen:
                    oldest = next(iter(self._done_seen))
                    if now - self._done_seen[oldest][0] < DONE_DEDUP_TTL:
                        break
                    del self._done_seen[oldest]
                seen = self._done_seen.get(job_id)
            if seen is not None:
                return seen[1]
            r = self.get_redis()
            r.rpush(done_key, payload)
            # Remember before EXPIRE: the result is already in Redis.
            with self._done_lock:
                self._done_seen[job_id] = (time.monotonic(), rc)
                while len(self._done_seen) > DONE_DEDUP_MAX:
                    del self._done_seen[next(iter(self._done_seen))]
            r.expire(done_key, DONE_TTL)
            return None

    def process_request(self, request, client_address):
        with self._conn_lock:
            self._connections[request] = {"busy": False}
        try:
            super().process_request(request, client_address)
        except BaseException:
            with self._conn_lock:
                self._connections.pop(request, None)
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            with self._conn_lock:
                self._connections.pop(request, None)

    def mark_busy(self, request, busy: bool) -> None:
        with self._conn_lock:
            state = self._connections.get(request)
            if state is not None:
                state["busy"] = busy

    def close_connections(self, grace: float = SHUTDOWN_GRACE) -> None:
        """Give active requests a short grace period, then close remaining clients."""
        def interrupt(active_too: bool):
            with self._conn_lock:
                for conn, state in self._connections.items():
                    if active_too or not state["busy"]:
                        try:
                            conn.shutdown(socket.SHUT_RDWR)
                        except OSError:
                            pass

        interrupt(False)
        deadline = time.monotonic() + grace
        while time.monotonic() < deadline:
            with self._conn_lock:
                if not any(s["busy"] for s in self._connections.values()):
                    break
            time.sleep(0.05)
        interrupt(True)

    def handle_error(self, request, client_address):
        exc_type, exc, _ = sys.exc_info()
        # Mobile clients commonly disappear when Wi-Fi or a tunnel drops.
        if exc_type is not None and issubclass(exc_type, (ConnectionError, TimeoutError)):
            return
        # Exception messages and tracebacks may contain request data; log the type only.
        log(f"{client_address[0]} request handler error: {exc_type.__name__ if exc_type else 'unknown'}")


class BridgeHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = CLIENT_IO_TIMEOUT

    def log_message(self, fmt, *args):
        log(f"{self.address_string()} {fmt % args}")

    def log_request(self, code="-", size="-"):
        # Never write query strings (which a misconfigured client may use to send
        # a token) or unparsed request lines to the log.
        try:
            code = int(code)
        except (TypeError, ValueError):
            code = "-"
        command = getattr(self, "command", None)
        path = getattr(self, "path", None)
        if command and path:
            safe_path, sep, _ = path.partition("?")
            safe_path = safe_path.split("#", 1)[0]
            if sep:
                safe_path += "?[redacted]"
            version = getattr(self, "request_version", "") or ""
            line = f"{command} {safe_path} {version}".strip()
        else:
            line = "[invalid request]"
        self.log_message('"%s" %s %s', line, str(code), str(size))

    def log_error(self, fmt, *args):
        # BaseHTTPRequestHandler error details echo the raw request line / headers.
        if fmt == "code %d, message %s" and args:
            self.log_message("code %s", args[0])
        elif fmt.startswith("Request timed out"):
            self.log_message("Request timed out")
        else:
            self.log_message("request error")

    def send_error(self, code, message=None, explain=None):
        # Also avoid reflecting raw input in the error response.
        super().send_error(code)

    def handle_one_request(self):
        self._unread_body = False
        super().handle_one_request()

    def parse_request(self):
        ok = super().parse_request()
        if ok:
            self.server.mark_busy(self.request, True)
            lengths = self.headers.get_all("Content-Length") or []
            self._unread_body = (
                self.headers.get("Transfer-Encoding") is not None
                or any(v.strip() not in ("", "0") for v in lengths)
            )
            if self.command not in ("GET", "POST") and self._unread_body:
                self.close_connection = True
        return ok

    def handle(self):
        self.close_connection = True
        try:
            while True:
                self.handle_one_request()
                self.server.mark_busy(self.request, False)
                if self.close_connection:
                    break
        finally:
            self.server.mark_busy(self.request, False)

    def finish(self):
        try:
            super().finish()
        finally:
            # If we rejected a request without reading its body, half-close and
            # briefly drain so the client receives the response instead of a reset.
            if getattr(self, "_unread_body", False):
                try:
                    self.connection.shutdown(socket.SHUT_WR)
                    deadline = time.monotonic() + 0.2
                    remaining = 64 * 1024
                    while remaining > 0:
                        left = deadline - time.monotonic()
                        if left <= 0:
                            break
                        self.connection.settimeout(left)
                        chunk = self.connection.recv(min(remaining, 16384))
                        if not chunk:
                            break
                        remaining -= len(chunk)
                except OSError:
                    pass

    def _connection_headers(self):
        if self._unread_body:
            # An unread request body must never be parsed as the next HTTP request.
            self.close_connection = True
        if self.close_connection:
            self.send_header("Connection", "close")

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
        self._connection_headers()
        self.end_headers()
        self.wfile.write(body)

    def _send_empty(self, code: int):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.send_header("Cache-Control", "no-store")
        self._connection_headers()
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
        if token:
            # http.server decodes header bytes as ISO-8859-1. Recover the wire
            # bytes and compare them with the UTF-8 encoding of the configured token.
            try:
                token_bytes = token.encode("latin-1")
            except UnicodeEncodeError:
                token_bytes = token.encode("utf-8")
            if hmac.compare_digest(token_bytes, expected.encode("utf-8")):
                return True
            # Also accept a non-ASCII token represented directly by the caller.
            if hmac.compare_digest(token.encode("utf-8", errors="replace"), expected.encode("utf-8")):
                return True
        self._send_json(401, {"error": "unauthorized"})
        return False

    def _parse_url(self):
        try:
            return urlparse(self.path)
        except ValueError:
            self._send_json(400, {"error": "invalid request URL"})
            return None

    def do_GET(self):
        if not self._check_auth():
            return
        parsed = self._parse_url()
        if parsed is None:
            return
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
                self._send_json(503, {"ok": False, "error": redact(e)})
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
                self._send_json(503, {"error": f"redis error: {redact(e)}"})
                return
            if not item:
                self._send_empty(204)
                return
            _, raw_payload = item
            job = parse_shim_payload(raw_payload)
            logged_id = job["job_id"] if JOB_ID_RE.match(job["job_id"]) else "[invalid]"
            log(f"dispatched job_id={logged_id} files={list(job['files'].keys())}")
            self._send_json(200, job, allow_gzip=True)
            return

        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self._check_auth():
            return
        parsed = self._parse_url()
        if parsed is None:
            return
        path = parsed.path.rstrip("/")

        if path.startswith("/api/done/"):
            job_id = path[len("/api/done/"):]
            if not JOB_ID_RE.match(job_id):
                self._send_json(400, {"error": "invalid job_id"})
                return
            if self.headers.get("Transfer-Encoding") is not None:
                self.close_connection = True
                self._send_json(400, {"error": "Transfer-Encoding not supported; use Content-Length"})
                return
            lengths = self.headers.get_all("Content-Length") or []
            try:
                if len(lengths) > 1:
                    raise ValueError("duplicate Content-Length")
                length = int(self.headers.get("Content-Length") or "0")
            except ValueError:
                self.close_connection = True
                self._send_json(400, {"error": "invalid Content-Length"})
                return
            if length <= 0 or length > 16 * 1024 * 1024:
                self.close_connection = True
                self._send_json(400, {"error": "body size out of range"})
                return
            raw = self.rfile.read(length)
            if len(raw) != length:
                self.close_connection = True
                self._send_json(400, {"error": "truncated request body"})
                return
            self._unread_body = False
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
                log(f"WARNING job_id={job_id}: /api/done without stats.dmp content (rc={rc})")
            lines = [f"rc={rc}"]
            if stats_b64:
                lines.append(f"stats.dmp={stats_b64}")
            if "\n" in stats_b64 or "\r" in stats_b64:
                self._send_json(400, {"error": "invalid stats_dmp"})
                return
            try:
                done_payload = ("\n".join(lines) + "\n").encode("ascii")
            except UnicodeEncodeError:
                self._send_json(400, {"error": "invalid stats_dmp"})
                return
            try:
                first_rc = self.server.deliver_done(job_id, done_payload, rc)
            except Exception as e:
                self._send_json(503, {"error": f"redis error: {redact(e)}"})
                return
            if first_rc is not None:
                # 200 so that a retrying client stops; the first result stands.
                log(f"duplicate /api/done ignored job_id={job_id} rc={rc} kept_rc={first_rc}")
                self._send_json(200, {"ok": True, "job_id": job_id, "rc": first_rc, "duplicate": True})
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

    register_secret(args.token)
    register_secret(args.redis_password)
    pool = redis.ConnectionPool(
        host=args.redis_host,
        port=args.redis_port,
        username=args.redis_username,
        password=args.redis_password,
        max_connections=32,
        socket_connect_timeout=REDIS_CONNECT_TIMEOUT,
        socket_timeout=REDIS_SOCKET_TIMEOUT,
        socket_keepalive=True,
        health_check_interval=30,
        # Do not retry BLPOP / RPUSH automatically: they are not idempotent.
        # redis-py reconnects on the next request after a dropped connection.
        retry_on_timeout=False,
    )
    server = BridgeServer((args.bind, args.port), pool, args.queue, args.token)

    def _stop(signum, frame):
        log(f"received signal {signum}, shutting down...")
        raise KeyboardInterrupt()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    if not args.token and args.bind not in ("127.0.0.1", "localhost", "::1", "[::1]"):
        log("WARNING: listening on a non-loopback address without RA2OL_API_TOKEN; API is unauthenticated")
    listen_host = f"[{args.bind}]" if ":" in args.bind and not args.bind.startswith("[") else args.bind
    log(f"listening on http://{listen_host}:{args.port} (redis={args.redis_host}:{args.redis_port} queue={args.queue} auth={'set' if args.token else 'none'})")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        server.close_connections()
        pool.disconnect()
        close_log()


if __name__ == "__main__":
    main()
