#!/usr/bin/env python3
"""Discover a working free mainland-China proxy for GitHub Actions builds.

GitHub-hosted runners sit overseas, and svr.htplat.com:17411 drops those
direct connections after about 8 seconds. This script:

  1. Downloads public free HTTP and SOCKS5 proxy lists (individual source
     failures are ignored).
  2. Keeps mainland China (CN) IPv4 addresses using the current month's
     db-ip country lite CSV, falling back to the previous month if needed.
  3. Concurrently tests every CN candidate against ALL of:
       a) svr.htplat.com:17411 tunnel (HTTP CONNECT, or SOCKS5 handshake +
          CONNECT) held long enough to reject overseas-style drops;
       b) a plain HTTP GET of http://update.htplat.com/30/PickBox50.7z with
          Range: bytes=0-65535 through the proxy. Only HTTP 200/206 whose
          body starts with the 7z signature is accepted; 407 (Proxy
          Authentication Required), 403, 502, HTML error pages, etc. are
          rejected. Throughput of this transfer is measured;
       c) an HTTPS tunnel to ndown.ra2ol.com:443 (CONNECT / SOCKS5 CONNECT).
  4. Prints the fully-qualified proxy with the highest measured plain-HTTP
     download speed as a URL (http://<ip>:<port> or socks5h://<ip>:<port>)
     to stdout. Both schemes are supported by curl --proxy and fwd_proxy.py.

Progress logs go to stderr so callers can capture stdout cleanly.
Exit status is non-zero when no working proxy is found.

Stdlib only; no third-party packages.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import csv
import gzip
import io
import ipaddress
import random
import re
import socket
import struct
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

TARGET = "svr.htplat.com:17411"
HTTPS_TARGET = "ndown.ra2ol.com:443"
PLAIN_HTTP_HOST = "update.htplat.com"
PLAIN_HTTP_PATH = "/30/PickBox50.7z"
PLAIN_HTTP_URL = f"http://{PLAIN_HTTP_HOST}{PLAIN_HTTP_PATH}"
RANGE_HEADER = "bytes=0-65535"
SEVENZ_MAGIC = b"7z\xbc\xaf\x27\x1c"
PROXY_RE = re.compile(r"(?:(?:\d{1,3}\.){3}\d{1,3}):(?:\d{2,5})")
SCHEME_RE = re.compile(r"^(https?|socks5h?|socks4a?)://", re.IGNORECASE)
USER_AGENT = "ra2cloud-find-free-cn-proxy/2.0"

# Public list sources. Each entry is (default_scheme, url). A line that
# carries its own scheme prefix (e.g. proxifly "socks5://1.2.3.4:1080")
# overrides the default; socks4 entries are skipped.
PROXY_SOURCES: tuple[tuple[str, str], ...] = (
    ("http", "https://api.proxyscrape.com/v2/?request=displayproxies&protocol=http&timeout=10000&country=CN&ssl=all&anonymity=all"),
    ("http", "https://raw.githubusercontent.com/TheSpeedX/PROXY-List/master/http.txt"),
    ("http", "https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/http.txt"),
    ("http", "https://raw.githubusercontent.com/proxifly/free-proxy-list/main/proxies/protocols/http/data.txt"),
    ("http", "https://raw.githubusercontent.com/clarketm/proxy-list/master/proxy-list-raw.txt"),
    ("http", "https://raw.githubusercontent.com/roosterkid/openproxylist/main/HTTPS_RAW.txt"),
    ("http", "https://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/http.txt"),
    ("http", "https://raw.githubusercontent.com/MuRongPIG/Proxy-Master/main/http.txt"),
    ("http", "https://raw.githubusercontent.com/zloi-user/hideip.me/main/http.txt"),
    ("http", "https://raw.githubusercontent.com/sunny9577/proxy-scraper/master/generated/http_proxies.txt"),
    ("http", "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/countries/CN/data.txt"),
    # SOCKS5 candidates: fwd_proxy.py and curl both support socks5h://.
    ("socks5", "https://api.proxyscrape.com/v2/?request=displayproxies&protocol=socks5&timeout=10000&country=CN"),
    ("socks5", "https://raw.githubusercontent.com/TheSpeedX/PROXY-List/master/socks5.txt"),
    ("socks5", "https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/socks5.txt"),
    ("socks5", "https://raw.githubusercontent.com/proxifly/free-proxy-list/main/proxies/protocols/socks5/data.txt"),
    ("socks5", "https://raw.githubusercontent.com/hookzof/socks5_list/master/proxy.txt"),
)

DBIP_URL = "https://download.db-ip.com/free/dbip-country-lite-{ym}.csv.gz"

Candidate = tuple[str, str]  # (scheme, "ip:port")


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def proxy_url(cand: Candidate) -> str:
    scheme, addr = cand
    return f"socks5h://{addr}" if scheme == "socks5" else f"http://{addr}"


def utc_year_month(when: datetime | None = None) -> str:
    dt = when or datetime.now(timezone.utc)
    return f"{dt.year:04d}-{dt.month:02d}"


def previous_year_month(ym: str) -> str:
    year, month = (int(part) for part in ym.split("-", 1))
    if month == 1:
        return f"{year - 1:04d}-12"
    return f"{year:04d}-{month - 1:02d}"


def http_get(url: str, timeout: float = 45.0) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def fetch_source(item: tuple[str, str]) -> tuple[str, str]:
    scheme, url = item
    try:
        data = http_get(url, timeout=40.0)
    except (urllib.error.URLError, TimeoutError, OSError, ValueError) as exc:
        log(f"source failed: {url} ({type(exc).__name__}: {exc})")
        return scheme, ""
    text = data.decode("utf-8", errors="replace")
    log(f"source ok [{scheme}]: {url} ({len(text)} bytes)")
    return scheme, text


def parse_proxy_lines(default_scheme: str, text: str) -> set[Candidate]:
    found: set[Candidate] = set()
    for raw in text.replace("\r", "").split("\n"):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        scheme = default_scheme
        m = SCHEME_RE.match(line)
        if m:
            prefix = m.group(1).lower()
            if prefix.startswith("socks4"):
                continue
            scheme = "socks5" if prefix.startswith("socks5") else "http"
            line = line[m.end():]
        match = PROXY_RE.search(line)
        if not match:
            continue
        host, port_s = match.group(0).rsplit(":", 1)
        try:
            ipaddress.IPv4Address(host)
            port = int(port_s)
        except (ValueError, ipaddress.AddressValueError):
            continue
        if 1 <= port <= 65535:
            found.add((scheme, f"{host}:{port}"))
    return found


def collect_proxies(
    sources: tuple[tuple[str, str], ...] = PROXY_SOURCES,
) -> list[Candidate]:
    found: set[Candidate] = set()
    ok_sources = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(sources))) as pool:
        for scheme, text in pool.map(fetch_source, sources):
            if not text:
                continue
            ok_sources += 1
            found |= parse_proxy_lines(scheme, text)
    n_http = sum(1 for s, _ in found if s == "http")
    log(
        f"downloaded {ok_sources}/{len(sources)} sources, {len(found)} unique proxies "
        f"({n_http} http, {len(found) - n_http} socks5)"
    )
    if ok_sources == 0:
        raise RuntimeError("all free proxy list sources failed")
    return sorted(found)


def download_dbip_csv(ym: str) -> bytes:
    url = DBIP_URL.format(ym=ym)
    log(f"downloading db-ip country lite {ym}")
    data = http_get(url, timeout=90.0)
    if len(data) < 1024:
        raise RuntimeError(f"db-ip file for {ym} is too small ({len(data)} bytes)")
    # Validate gzip header early so a HTML error page is not treated as CSV.
    with gzip.GzipFile(fileobj=io.BytesIO(data)) as gz:
        sample = gz.read(64)
    if not sample:
        raise RuntimeError(f"db-ip file for {ym} is empty after decompression")
    log(f"db-ip {ym}: {len(data)} compressed bytes")
    return data


def load_cn_ranges(csv_gz: bytes) -> list[tuple[int, int]]:
    ranges: list[tuple[int, int]] = []
    with gzip.GzipFile(fileobj=io.BytesIO(csv_gz)) as gz:
        text = io.TextIOWrapper(gz, encoding="utf-8", errors="replace", newline="")
        for row in csv.reader(text):
            if len(row) < 3 or row[2] != "CN":
                continue
            try:
                start = int(ipaddress.IPv4Address(row[0]))
                end = int(ipaddress.IPv4Address(row[1]))
            except (ValueError, ipaddress.AddressValueError):
                continue
            if start <= end:
                ranges.append((start, end))
    ranges.sort()
    if not ranges:
        raise RuntimeError("db-ip CSV contained no CN IPv4 ranges")
    log(f"loaded {len(ranges)} CN IPv4 ranges")
    return ranges


def load_cn_ranges_with_fallback() -> list[tuple[int, int]]:
    current = utc_year_month()
    previous = previous_year_month(current)
    last_error: Exception | None = None
    for ym in (current, previous):
        try:
            return load_cn_ranges(download_dbip_csv(ym))
        except (urllib.error.URLError, TimeoutError, OSError, RuntimeError, gzip.BadGzipFile) as exc:
            last_error = exc
            log(f"db-ip {ym} unavailable ({type(exc).__name__}: {exc})")
    raise RuntimeError(f"could not download db-ip country lite CSV: {last_error}")


def ip_in_ranges(ip: str, ranges: list[tuple[int, int]]) -> bool:
    n = int(ipaddress.IPv4Address(ip))
    lo, hi = 0, len(ranges) - 1
    while lo <= hi:
        mid = (lo + hi) // 2
        start, end = ranges[mid]
        if n < start:
            hi = mid - 1
        elif n > end:
            lo = mid + 1
        else:
            return True
    return False


def filter_cn_proxies(proxies: list[Candidate], ranges: list[tuple[int, int]]) -> list[Candidate]:
    kept: list[Candidate] = []
    for cand in proxies:
        host = cand[1].rsplit(":", 1)[0]
        try:
            if ip_in_ranges(host, ranges):
                kept.append(cand)
        except (ValueError, ipaddress.AddressValueError):
            continue
    n_http = sum(1 for s, _ in kept if s == "http")
    log(f"CN proxies: {len(kept)} / {len(proxies)} ({n_http} http, {len(kept) - n_http} socks5)")
    return kept


# ---------------------------------------------------------------- transport helpers


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("EOF")
        buf += chunk
    return buf


def _recv_headers(sock: socket.socket, limit: int = 16384) -> tuple[bytes, bytes]:
    buf = b""
    while b"\r\n\r\n" not in buf and len(buf) < limit:
        chunk = sock.recv(4096)
        if not chunk:
            break
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    return head, rest


def _status_code(head: bytes) -> int:
    line = head.split(b"\r\n", 1)[0].decode("latin1", errors="replace")
    parts = line.split()
    if len(parts) >= 2 and parts[0].upper().startswith("HTTP/") and parts[1].isdigit():
        return int(parts[1])
    return 0


def _parse_headers(head: bytes) -> dict[str, str]:
    headers: dict[str, str] = {}
    for line in head.split(b"\r\n")[1:]:
        if b":" in line:
            k, v = line.split(b":", 1)
            headers[k.decode("latin1").strip().lower()] = v.decode("latin1").strip()
    return headers


def socks5_handshake_connect(sock: socket.socket, target: str) -> None:
    """No-auth SOCKS5 greeting followed by CONNECT target (domain name form)."""
    host, port_s = target.rsplit(":", 1)
    sock.sendall(b"\x05\x01\x00")
    resp = _recv_exact(sock, 2)
    if resp[0] != 0x05 or resp[1] != 0x00:
        raise ConnectionError(f"socks5 greeting rejected: {resp.hex()}")
    hb = host.encode("ascii")
    sock.sendall(bytes([0x05, 0x01, 0x00, 0x03, len(hb)]) + hb + struct.pack("!H", int(port_s)))
    hdr = _recv_exact(sock, 4)
    if hdr[0] != 0x05 or hdr[1] != 0x00:
        raise ConnectionError(f"socks5 connect failed: rep={hdr[1]}")
    atyp = hdr[3]
    if atyp == 0x01:
        _recv_exact(sock, 4 + 2)
    elif atyp == 0x03:
        dlen = _recv_exact(sock, 1)[0]
        _recv_exact(sock, dlen + 2)
    elif atyp == 0x04:
        _recv_exact(sock, 16 + 2)
    else:
        raise ConnectionError(f"socks5 unknown atyp {atyp}")


def http_connect_tunnel(sock: socket.socket, target: str) -> tuple[int, bytes]:
    req = (
        f"CONNECT {target} HTTP/1.1\r\n"
        f"Host: {target}\r\n"
        f"Proxy-Connection: keep-alive\r\n"
        f"\r\n"
    )
    sock.sendall(req.encode("ascii"))
    head, rest = _recv_headers(sock)
    if not head:
        return 0, b""
    return _status_code(head), rest


def open_tunnel(cand: Candidate, target: str, timeout: float = 6.0) -> tuple[socket.socket, bytes]:
    """Open a TCP tunnel to target through cand. Returns (socket, extra_bytes)."""
    scheme, addr = cand
    host, port_s = addr.rsplit(":", 1)
    sock = socket.create_connection((host, int(port_s)), timeout=timeout)
    try:
        sock.settimeout(8.0)
        if scheme == "socks5":
            socks5_handshake_connect(sock, target)
            return sock, b""
        code, rest = http_connect_tunnel(sock, target)
        if code != 200:
            raise ConnectionError(f"CONNECT {target} -> {code or 'no response'}")
        return sock, rest
    except Exception:
        sock.close()
        raise


# ---------------------------------------------------------------- checks


def check_lobby_tunnel(
    cand: Candidate, hold_seconds: float, min_bytes: int
) -> tuple[bool, str, float, int]:
    """Tunnel to svr.htplat.com:17411 and hold it. Returns (ok, status, connect_s, bytes)."""
    t0 = time.time()
    sock: socket.socket | None = None
    try:
        sock, extra = open_tunnel(cand, TARGET)
        connect_s = time.time() - t0
        got = len(extra)
        t_hold = time.time()
        closed = False
        while time.time() - t_hold < hold_seconds:
            remaining = hold_seconds - (time.time() - t_hold)
            sock.settimeout(max(0.5, remaining))
            try:
                chunk = sock.recv(4096)
            except socket.timeout:
                break
            except OSError:
                closed = True
                break
            if not chunk:
                closed = True
                break
            got += len(chunk)
        held_s = time.time() - t_hold
        if closed:
            return False, "tunnel_closed", connect_s, got
        # A successful candidate must keep the tunnel up for most of the hold
        # window; overseas exits are dropped after ~8s.
        if got >= min_bytes and held_s >= hold_seconds * 0.8:
            return True, "tunnel_open", connect_s, got
        return False, "short_read", connect_s, got
    except Exception as exc:  # noqa: BLE001 - probe many untrusted endpoints
        return False, "lobby_err:" + (str(exc)[:40] if isinstance(exc, ConnectionError) else type(exc).__name__), time.time() - t0, 0
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


def _decode_chunked(data: bytes) -> bytes:
    out = b""
    while data:
        line, sep, rest = data.partition(b"\r\n")
        if not sep:
            break
        try:
            size = int(line.split(b";", 1)[0].strip(), 16)
        except ValueError:
            break
        if size == 0:
            break
        out += rest[:size]
        data = rest[size + 2:]
    return out


def check_plain_http(cand: Candidate, timeout: float = 20.0) -> tuple[bool, str, int, float]:
    """Plain HTTP GET (not CONNECT) of the update server through the proxy.

    Returns (ok, status, body_bytes, speed_bytes_per_s). Accepts only 200/206
    with a body starting with the 7z signature; 407/403/502/... are rejected.
    """
    scheme, addr = cand
    host, port_s = addr.rsplit(":", 1)
    sock: socket.socket | None = None
    t0 = time.time()
    deadline = t0 + timeout
    try:
        if scheme == "socks5":
            sock = socket.create_connection((host, int(port_s)), timeout=6.0)
            sock.settimeout(timeout)
            socks5_handshake_connect(sock, f"{PLAIN_HTTP_HOST}:80")
            request_target = PLAIN_HTTP_PATH
        else:
            sock = socket.create_connection((host, int(port_s)), timeout=6.0)
            sock.settimeout(timeout)
            request_target = PLAIN_HTTP_URL
        req = (
            f"GET {request_target} HTTP/1.1\r\n"
            f"Host: {PLAIN_HTTP_HOST}\r\n"
            f"Range: {RANGE_HEADER}\r\n"
            f"User-Agent: {USER_AGENT}\r\n"
            f"Accept: */*\r\n"
            f"Connection: close\r\n"
            f"\r\n"
        )
        t_req = time.time()
        sock.sendall(req.encode("ascii"))
        raw = b""
        while b"\r\n\r\n" not in raw:
            if time.time() > deadline:
                return False, "plain_http_timeout_headers", 0, 0.0
            sock.settimeout(max(0.5, deadline - time.time()))
            chunk = sock.recv(4096)
            if not chunk:
                break
            raw += chunk
            if len(raw) > 65536:
                break
        if not raw:
            return False, "plain_http_empty", 0, 0.0
        head, _, body = raw.partition(b"\r\n\r\n")
        code = _status_code(head)
        if code not in (200, 206):
            return False, f"plain_http_{code or 'bad_status'}", 0, 0.0
        headers = _parse_headers(head)
        chunked = "chunked" in headers.get("transfer-encoding", "").lower()
        want = None
        if not chunked and headers.get("content-length", "").isdigit():
            want = min(int(headers["content-length"]), 65536)
        while True:
            if want is not None and len(body) >= want:
                break
            if len(body) >= 65536 + 4096:
                break
            if time.time() > deadline:
                break
            sock.settimeout(max(0.5, deadline - time.time()))
            try:
                chunk = sock.recv(16384)
            except socket.timeout:
                break
            if not chunk:
                break
            body += chunk
        elapsed = max(time.time() - t_req, 0.001)
        if chunked:
            body = _decode_chunked(body)
        if not body.startswith(SEVENZ_MAGIC):
            return False, f"plain_http_{code}_not_7z", len(body), 0.0
        if len(body) < 1024:
            return False, f"plain_http_{code}_short_body", len(body), 0.0
        speed = len(body) / elapsed
        return True, f"plain_http_{code}", len(body), speed
    except Exception as exc:  # noqa: BLE001
        return False, "plain_http_err:" + (str(exc)[:40] if isinstance(exc, ConnectionError) else type(exc).__name__), 0, 0.0
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


def check_https_tunnel(cand: Candidate) -> tuple[bool, str]:
    """HTTPS download host ndown.ra2ol.com:443 must be reachable via tunnel."""
    sock: socket.socket | None = None
    try:
        sock, _ = open_tunnel(cand, HTTPS_TARGET, timeout=6.0)
        return True, "https_tunnel_ok"
    except Exception as exc:  # noqa: BLE001
        return False, "https_err:" + (str(exc)[:40] if isinstance(exc, ConnectionError) else type(exc).__name__)
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


class Result:
    __slots__ = ("cand", "ok", "status", "connect_s", "speed", "nbytes")

    def __init__(self, cand: Candidate, ok: bool, status: str, connect_s: float, speed: float, nbytes: int):
        self.cand = cand
        self.ok = ok
        self.status = status
        self.connect_s = connect_s
        self.speed = speed
        self.nbytes = nbytes


def test_candidate(
    cand: Candidate,
    hold_seconds: float,
    min_bytes: int,
    stop_event: threading.Event,
) -> Result:
    if stop_event.is_set():
        return Result(cand, False, "skipped", 0.0, 0.0, 0)
    # (b) plain HTTP first: cheap, and rejects the common 407-on-plain-HTTP proxies
    # before spending the 18s lobby hold.
    ok, status, nbytes, speed = check_plain_http(cand)
    if not ok:
        return Result(cand, False, status, 0.0, 0.0, nbytes)
    if stop_event.is_set():
        return Result(cand, False, "skipped", 0.0, 0.0, nbytes)
    # (c) HTTPS tunnel to ndown.ra2ol.com:443
    ok_https, st_https = check_https_tunnel(cand)
    if not ok_https:
        return Result(cand, False, st_https, 0.0, speed, nbytes)
    if stop_event.is_set():
        return Result(cand, False, "skipped", 0.0, speed, nbytes)
    # (a) lobby tunnel hold
    ok_lobby, st_lobby, connect_s, _got = check_lobby_tunnel(cand, hold_seconds, min_bytes)
    if not ok_lobby:
        return Result(cand, False, st_lobby, connect_s, speed, nbytes)
    return Result(cand, True, "ok", connect_s, speed, nbytes)


def find_working_proxies(
    proxies: list[Candidate],
    *,
    concurrency: int,
    hold_seconds: float,
    min_bytes: int,
    want: int,
    budget_seconds: float,
) -> list[Result]:
    working: list[Result] = []
    stop_event = threading.Event()
    tested = 0
    rejected: dict[str, int] = {}
    log(
        f"testing {len(proxies)} CN proxies: plain HTTP GET {PLAIN_HTTP_URL} "
        f"(Range {RANGE_HEADER}, must be 200/206 + 7z), HTTPS tunnel {HTTPS_TARGET}, "
        f"lobby tunnel {TARGET} held {hold_seconds:.0f}s "
        f"(concurrency={concurrency}, want={want}, budget={budget_seconds:.0f}s)"
    )
    t_start = time.time()
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=concurrency)
    futures = {
        pool.submit(test_candidate, cand, hold_seconds, min_bytes, stop_event): cand
        for cand in proxies
    }
    try:
        for fut in concurrent.futures.as_completed(futures):
            if fut.cancelled():
                continue
            try:
                res = fut.result()
            except Exception as exc:  # noqa: BLE001
                res = Result(futures[fut], False, "err:" + type(exc).__name__, 0.0, 0.0, 0)
            tested += 1
            if res.ok:
                working.append(res)
                log(
                    f"qualified {proxy_url(res.cand)} speed={res.speed / 1024:.1f} KiB/s "
                    f"bytes={res.nbytes} connect={res.connect_s:.2f}s ({len(working)}/{want})"
                )
                if len(working) >= want:
                    break
            else:
                key = res.status.split(":", 1)[0] if not res.status.startswith("plain_http_") else res.status
                rejected[key] = rejected.get(key, 0) + 1
                if tested % 50 == 0:
                    log(
                        f"progress tested={tested}/{len(proxies)} qualified={len(working)} "
                        f"last={proxy_url(res.cand)} {res.status}"
                    )
            if time.time() - t_start > budget_seconds:
                log(f"time budget {budget_seconds:.0f}s reached after testing {tested}")
                break
    finally:
        stop_event.set()
        pool.shutdown(wait=False, cancel_futures=True)
    if rejected:
        summary = ", ".join(f"{k}={v}" for k, v in sorted(rejected.items(), key=lambda kv: -kv[1])[:12])
        log(f"rejections: {summary}")
    # Fastest plain-HTTP download first.
    working.sort(key=lambda r: (-r.speed, r.connect_s, r.cand))
    return working


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Find a free mainland-China proxy that passes plain HTTP GET "
        f"{PLAIN_HTTP_URL} (no 407), HTTPS {HTTPS_TARGET} and holds CONNECT {TARGET}."
    )
    parser.add_argument("--concurrency", type=int, default=120)
    parser.add_argument("--hold-seconds", type=float, default=18.0)
    parser.add_argument("--min-bytes", type=int, default=800)
    parser.add_argument(
        "--want",
        type=int,
        default=5,
        help="stop after this many fully qualified proxies, then print the fastest (1-10)",
    )
    parser.add_argument(
        "--budget-seconds",
        type=float,
        default=600.0,
        help="stop scanning after this many seconds and use the best qualified proxy so far",
    )
    parser.add_argument(
        "--max-test",
        type=int,
        default=0,
        help="optional cap on CN proxies to test (0 = no cap)",
    )
    parser.add_argument(
        "--no-socks5",
        action="store_true",
        help="only consider HTTP proxies",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    want = max(1, min(args.want, 10))
    hold_seconds = min(max(args.hold_seconds, 15.0), 25.0)
    min_bytes = max(500, args.min_bytes)
    concurrency = max(1, args.concurrency)

    try:
        proxies = collect_proxies()
        ranges = load_cn_ranges_with_fallback()
        cn_proxies = filter_cn_proxies(proxies, ranges)
    except Exception as exc:  # noqa: BLE001
        log(f"error: {exc}")
        return 1

    if args.no_socks5:
        cn_proxies = [c for c in cn_proxies if c[0] == "http"]

    if not cn_proxies:
        log("error: no mainland China proxies found in downloaded lists")
        return 1

    random.shuffle(cn_proxies)
    if args.max_test and args.max_test > 0:
        cn_proxies = cn_proxies[: args.max_test]
        log(f"testing a capped subset of {len(cn_proxies)} CN proxies")

    working = find_working_proxies(
        cn_proxies,
        concurrency=concurrency,
        hold_seconds=hold_seconds,
        min_bytes=min_bytes,
        want=want,
        budget_seconds=max(60.0, args.budget_seconds),
    )
    if not working:
        log(
            "error: no free mainland China proxy passed all checks "
            f"(plain HTTP {PLAIN_HTTP_URL} 200/206, HTTPS {HTTPS_TARGET}, lobby {TARGET})"
        )
        return 1

    for res in working:
        log(
            f"candidate {proxy_url(res.cand)} speed={res.speed / 1024:.1f} KiB/s "
            f"connect={res.connect_s:.2f}s"
        )
    best = working[0]
    log(
        f"selected fastest fully qualified proxy {proxy_url(best.cand)} "
        f"({best.speed / 1024:.1f} KiB/s) among {len(working)} qualified"
    )
    print(proxy_url(best.cand), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
