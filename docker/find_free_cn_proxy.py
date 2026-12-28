#!/usr/bin/env python3
"""Discover working free proxies for GitHub Actions FETCH_GAME builds.

GitHub-hosted runners sit overseas, and svr.htplat.com:17411 drops those
direct connections after about 8 seconds. This script:

  1. Downloads public free HTTP and SOCKS5 proxy lists (individual source
     failures are ignored), including CN and neighbouring HK/TW/SG/JP/KR lists.
  2. Keeps IPv4 addresses in CN, HK, TW, SG, JP or KR using the current
     month's db-ip country lite CSV, falling back to the previous month.
  3. Stage 1: concurrently probes candidates (mainland CN first, then the
     neighbouring regions) with a plain HTTP GET of
     http://update.htplat.com/30/PickBox50.7z (Range: bytes=0-65535). Only
     HTTP 200/206 whose body starts with the 7z signature is accepted; 407,
     403, HTML block pages, empty or stalled replies are rejected.
  4. Stage 2: re-tests every stage-1 survivor with a ~1 MiB Range download of
     http://update.htplat.com/50/HTEsport.Client17.7z, verifies the 7z bytes
     and measures sustained throughput. Survivors are ranked by that speed.
     The HTTPS tunnel to ndown.ra2ol.com:443 and the lobby tunnel to
     svr.htplat.com:17411 are checked for the top candidates and reported,
     and lobby-capable proxies are preferred when speeds are comparable.
  5. Prints up to --limit ranked proxies, comma-separated, as URLs
     (http://<ip>:<port> or socks5h://<ip>:<port>) on one stdout line.
     curl --proxy and fwd_proxy.py support both schemes.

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
USER_AGENT = "ra2cloud-find-free-cn-proxy/3.0"
# Regions accepted as proxy exits, in probing priority order.
REGION_PRIORITY = ("CN", "HK", "TW", "SG", "JP", "KR")
# Larger object used for the sustained-throughput ranking (10,053,680 bytes).
BULK_HTTP_PATH = "/50/HTEsport.Client17.7z"
BULK_RANGE = "bytes=0-1048575"
BULK_TARGET_BYTES = 1048576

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
    # Neighbouring regions (HK/TW/SG/JP/KR) and additional maintained lists.
    ("http", "https://api.proxyscrape.com/v2/?request=displayproxies&protocol=http&timeout=10000&country=HK,TW,SG,JP,KR&ssl=all&anonymity=all"),
    ("socks5", "https://api.proxyscrape.com/v2/?request=displayproxies&protocol=socks5&timeout=10000&country=HK,TW,SG,JP,KR"),
    ("http", "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/countries/HK/data.txt"),
    ("http", "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/countries/TW/data.txt"),
    ("http", "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/countries/SG/data.txt"),
    ("http", "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/countries/JP/data.txt"),
    ("http", "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/countries/KR/data.txt"),
    ("http", "https://www.proxy-list.download/api/v1/get?type=http&country=CN"),
    ("socks5", "https://www.proxy-list.download/api/v1/get?type=socks5&country=CN"),
    ("socks5", "https://raw.githubusercontent.com/TheSpeedX/SOCKS-List/master/socks5.txt"),
    ("socks5", "https://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/socks5.txt"),
    ("socks5", "https://raw.githubusercontent.com/MuRongPIG/Proxy-Master/main/socks5.txt"),
    ("socks5", "https://raw.githubusercontent.com/zloi-user/hideip.me/main/socks5.txt"),
    ("socks5", "https://raw.githubusercontent.com/sunny9577/proxy-scraper/master/generated/socks5_proxies.txt"),
    ("socks5", "https://raw.githubusercontent.com/roosterkid/openproxylist/main/SOCKS5_RAW.txt"),
    ("http", "https://raw.githubusercontent.com/ErcinDedeoglu/proxies/main/proxies/http.txt"),
    ("socks5", "https://raw.githubusercontent.com/ErcinDedeoglu/proxies/main/proxies/socks5.txt"),
    ("http", "https://raw.githubusercontent.com/ALIILAPRO/Proxy/main/http.txt"),
    ("socks5", "https://raw.githubusercontent.com/ALIILAPRO/Proxy/main/socks5.txt"),
    ("http", "https://raw.githubusercontent.com/prxchk/proxy-list/main/http.txt"),
    ("socks5", "https://raw.githubusercontent.com/prxchk/proxy-list/main/socks5.txt"),
    ("http", "https://raw.githubusercontent.com/mmpx12/proxy-list/master/http.txt"),
    ("socks5", "https://raw.githubusercontent.com/mmpx12/proxy-list/master/socks5.txt"),
    ("http", "https://raw.githubusercontent.com/jetkai/proxy-list/main/online-proxies/txt/proxies-http.txt"),
    ("socks5", "https://raw.githubusercontent.com/jetkai/proxy-list/main/online-proxies/txt/proxies-socks5.txt"),
    ("http", "https://api.openproxylist.xyz/http.txt"),
    ("socks5", "https://api.openproxylist.xyz/socks5.txt"),
    ("http", "https://raw.githubusercontent.com/databay-labs/free-proxy-list/master/http.txt"),
    ("socks5", "https://raw.githubusercontent.com/databay-labs/free-proxy-list/master/socks5.txt"),
    ("http", "https://raw.githubusercontent.com/iplocate/free-proxy-list/main/protocols/http.txt"),
    ("socks5", "https://raw.githubusercontent.com/iplocate/free-proxy-list/main/protocols/socks5.txt"),
    ("http", "https://raw.githubusercontent.com/ClearProxy/checked-proxy-list/main/http/raw/all.txt"),
    ("socks5", "https://raw.githubusercontent.com/ClearProxy/checked-proxy-list/main/socks5/raw/all.txt"),
    ("http", "https://raw.githubusercontent.com/dpangestuw/Free-Proxy/main/http_proxies.txt"),
    ("socks5", "https://raw.githubusercontent.com/dpangestuw/Free-Proxy/main/socks5_proxies.txt"),
    ("http", "https://raw.githubusercontent.com/Anonym0usWork1221/Free-Proxies/main/proxy_files/http_proxies.txt"),
    ("socks5", "https://raw.githubusercontent.com/Anonym0usWork1221/Free-Proxies/main/proxy_files/socks5_proxies.txt"),
    ("http", "https://raw.githubusercontent.com/TuanMinPay/live-proxy/master/http.txt"),
    ("socks5", "https://raw.githubusercontent.com/TuanMinPay/live-proxy/master/socks5.txt"),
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


def load_cn_ranges(csv_gz: bytes) -> list[tuple[int, int, str]]:
    ranges: list[tuple[int, int, str]] = []
    with gzip.GzipFile(fileobj=io.BytesIO(csv_gz)) as gz:
        text = io.TextIOWrapper(gz, encoding="utf-8", errors="replace", newline="")
        for row in csv.reader(text):
            if len(row) < 3 or row[2] not in REGION_PRIORITY:
                continue
            try:
                start = int(ipaddress.IPv4Address(row[0]))
                end = int(ipaddress.IPv4Address(row[1]))
            except (ValueError, ipaddress.AddressValueError):
                continue
            if start <= end:
                ranges.append((start, end, row[2]))
    ranges.sort()
    if not ranges:
        raise RuntimeError("db-ip CSV contained no CN/HK/TW/SG/JP/KR IPv4 ranges")
    log(f"loaded {len(ranges)} CN/HK/TW/SG/JP/KR IPv4 ranges")
    return ranges


def load_cn_ranges_with_fallback() -> list[tuple[int, int, str]]:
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


def ip_in_ranges(ip: str, ranges: list) -> bool:
    return ip_region(ip, ranges) is not None


def ip_region(ip: str, ranges: list[tuple[int, int, str]]) -> str | None:
    n = int(ipaddress.IPv4Address(ip))
    lo, hi = 0, len(ranges) - 1
    while lo <= hi:
        mid = (lo + hi) // 2
        start, end = ranges[mid][0], ranges[mid][1]
        if n < start:
            hi = mid - 1
        elif n > end:
            lo = mid + 1
        else:
            return ranges[mid][2]
    return None


def filter_cn_proxies(
    proxies: list[Candidate], ranges: list[tuple[int, int, str]]
) -> list[tuple[Candidate, str]]:
    """Keep candidates whose IPv4 is in REGION_PRIORITY; returns (candidate, country)."""
    kept: list[tuple[Candidate, str]] = []
    per_cc: dict[str, int] = {}
    for cand in proxies:
        host = cand[1].rsplit(":", 1)[0]
        try:
            cc = ip_region(host, ranges)
        except (ValueError, ipaddress.AddressValueError):
            continue
        if cc:
            kept.append((cand, cc))
            per_cc[cc] = per_cc.get(cc, 0) + 1
    n_http = sum(1 for c, _ in kept if c[0] == "http")
    by_cc = ", ".join(f"{cc}={per_cc[cc]}" for cc in REGION_PRIORITY if cc in per_cc)
    log(
        f"regional proxies: {len(kept)} / {len(proxies)} ({n_http} http, "
        f"{len(kept) - n_http} socks5; {by_cc})"
    )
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


def check_plain_http(
    cand: Candidate,
    timeout: float = 20.0,
    path: str = PLAIN_HTTP_PATH,
    range_header: str = RANGE_HEADER,
    cap: int = 65536,
    min_body: int = 1024,
) -> tuple[bool, str, int, float]:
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
            request_target = path
        else:
            sock = socket.create_connection((host, int(port_s)), timeout=6.0)
            sock.settimeout(timeout)
            request_target = f"http://{PLAIN_HTTP_HOST}{path}"
        req = (
            f"GET {request_target} HTTP/1.1\r\n"
            f"Host: {PLAIN_HTTP_HOST}\r\n"
            f"Range: {range_header}\r\n"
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
            want = min(int(headers["content-length"]), cap)
        while True:
            if want is not None and len(body) >= want:
                break
            if len(body) >= cap + 4096:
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
        if len(body) < min_body:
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
    __slots__ = ("cand", "ok", "status", "connect_s", "speed", "nbytes", "cc", "https_ok", "lobby_ok")

    def __init__(self, cand: Candidate, ok: bool, status: str, connect_s: float, speed: float, nbytes: int):
        self.cand = cand
        self.ok = ok
        self.status = status
        self.connect_s = connect_s
        self.speed = speed
        self.nbytes = nbytes
        self.cc = ""
        self.https_ok = False
        self.lobby_ok = False


def screen_candidate(cand: Candidate) -> Result:
    """Stage 1: cheap plain-HTTP 7z probe of the update server."""
    ok, status, nbytes, speed = check_plain_http(cand, timeout=12.0)
    return Result(cand, ok, status, 0.0, speed, nbytes)


def bulk_candidate(res: Result, timeout: float) -> Result:
    """Stage 2: ~1 MiB Range download of a real update file; measures sustained speed."""
    ok, status, nbytes, speed = check_plain_http(
        res.cand,
        timeout=timeout,
        path=BULK_HTTP_PATH,
        range_header=BULK_RANGE,
        cap=BULK_TARGET_BYTES,
        min_body=131072,
    )
    if not ok:
        res.ok = False
        res.status = "bulk_" + status
        return res
    res.ok = True
    res.status = "ok"
    res.speed = speed
    res.nbytes = nbytes
    return res


def _run_pool(fn, items, concurrency, budget_seconds, on_result, t_start) -> None:
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=concurrency)
    futures = {pool.submit(fn, item): item for item in items}
    try:
        for fut in concurrent.futures.as_completed(futures):
            if fut.cancelled():
                continue
            try:
                res = fut.result()
            except Exception as exc:  # noqa: BLE001
                res = Result(futures[fut], False, "err:" + type(exc).__name__, 0.0, 0.0, 0)
            on_result(res)
            if time.time() - t_start > budget_seconds:
                break
    finally:
        pool.shutdown(wait=False, cancel_futures=True)


def find_working_proxies(
    regional: list[tuple[Candidate, str]],
    *,
    concurrency: int,
    hold_seconds: float,
    min_bytes: int,
    want: int,
    budget_seconds: float,
) -> list[Result]:
    t_start = time.time()
    survivors: list[Result] = []
    rejected: dict[str, int] = {}
    stop_event = threading.Event()

    # Stage 1, region by region: CN first, then HK/TW/SG/JP/KR.
    for cc in REGION_PRIORITY:
        group = [c for c, ccc in regional if ccc == cc]
        if not group:
            continue
        if time.time() - t_start > budget_seconds * 0.6:
            log(f"stage 1 budget reached; skipping region {cc}")
            break
        random.shuffle(group)
        log(
            f"stage 1 [{cc}]: probing {len(group)} proxies with plain HTTP GET {PLAIN_HTTP_URL} "
            f"(Range {RANGE_HEADER}, must be 200/206 + 7z)"
        )
        tested = 0
        found_here = 0

        def on_stage1(res: Result, cc=cc) -> None:
            nonlocal tested, found_here
            tested += 1
            if res.ok:
                res.cc = cc
                survivors.append(res)
                found_here += 1
            elif res.status != "skipped":
                key = res.status.split(":", 1)[0] if not res.status.startswith("plain_http_") else res.status
                rejected[key] = rejected.get(key, 0) + 1
            if tested % 250 == 0:
                log(f"stage 1 [{cc}] progress tested={tested}/{len(group)} passed={found_here}")

        _run_pool(screen_candidate, group, concurrency, budget_seconds * 0.6, on_stage1, t_start)
        log(f"stage 1 [{cc}] done: tested={tested}/{len(group)} passed={found_here}")
        # Enough CN survivors: don't spend budget on neighbouring regions.
        if cc == "CN" and len(survivors) >= max(want * 3, 12):
            break

    if rejected:
        summary = ", ".join(f"{k}={v}" for k, v in sorted(rejected.items(), key=lambda kv: -kv[1])[:12])
        log(f"stage 1 rejections: {summary}")
    if not survivors:
        return []

    # Stage 2: sustained throughput on a ~1 MiB slice of a real update archive.
    log(f"stage 2: measuring {len(survivors)} survivors on {BULK_HTTP_PATH} (Range {BULK_RANGE})")
    ranked: list[Result] = []
    bulk_rejected: dict[str, int] = {}

    def on_stage2(res: Result) -> None:
        if res.ok:
            ranked.append(res)
        else:
            bulk_rejected[res.status] = bulk_rejected.get(res.status, 0) + 1

    remaining = max(30.0, budget_seconds - (time.time() - t_start))
    _run_pool(lambda r: bulk_candidate(r, 25.0), survivors, min(concurrency, 48), remaining, on_stage2, time.time())
    if bulk_rejected:
        summary = ", ".join(f"{k}={v}" for k, v in sorted(bulk_rejected.items(), key=lambda kv: -kv[1])[:12])
        log(f"stage 2 rejections: {summary}")
    if not ranked:
        return []
    ranked.sort(key=lambda r: (-r.speed, r.cand))

    # Stage 3: annotate the best candidates with HTTPS + lobby tunnel capability.
    top = ranked[: max(want * 2, 8)]

    def annotate(res: Result) -> Result:
        res.https_ok = check_https_tunnel(res.cand)[0]
        if res.https_ok:
            ok_lobby, _st, connect_s, _got = check_lobby_tunnel(res.cand, hold_seconds, min_bytes)
            res.lobby_ok = ok_lobby
            res.connect_s = connect_s
        return res

    with concurrent.futures.ThreadPoolExecutor(max_workers=len(top)) as pool:
        top = list(pool.map(annotate, top))

    # Prefer proxies that can also carry the lobby tunnel, as long as they are
    # not drastically slower (>= 25% of the fastest measured throughput).
    best_speed = top[0].speed if top else 0.0
    top.sort(key=lambda r: (0 if (r.lobby_ok and r.speed >= best_speed * 0.25) else 1, -r.speed, r.cand))
    return top


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Find free CN/HK/TW/SG/JP/KR proxies that download real 7z bytes from "
        f"{PLAIN_HTTP_URL}; prints a comma-separated ranked list."
    )
    parser.add_argument("--concurrency", type=int, default=200)
    parser.add_argument("--hold-seconds", type=float, default=18.0)
    parser.add_argument("--min-bytes", type=int, default=800)
    parser.add_argument(
        "--want",
        type=int,
        default=6,
        help="target number of good proxies (also controls early stop after the CN wave)",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=6,
        help="maximum number of ranked proxies to print (1-10)",
    )
    parser.add_argument(
        "--budget-seconds",
        type=float,
        default=600.0,
        help="overall probing time budget",
    )
    parser.add_argument(
        "--max-test",
        type=int,
        default=0,
        help="optional cap on regional proxies to test (0 = no cap)",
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
    limit = max(1, min(args.limit, 10))
    hold_seconds = min(max(args.hold_seconds, 15.0), 25.0)
    min_bytes = max(500, args.min_bytes)
    concurrency = max(1, args.concurrency)

    try:
        proxies = collect_proxies()
        ranges = load_cn_ranges_with_fallback()
        regional = filter_cn_proxies(proxies, ranges)
    except Exception as exc:  # noqa: BLE001
        log(f"error: {exc}")
        return 1

    if args.no_socks5:
        regional = [rc for rc in regional if rc[0][0] == "http"]

    if not regional:
        log("error: no CN/HK/TW/SG/JP/KR proxies found in downloaded lists")
        return 1

    if args.max_test and args.max_test > 0:
        regional = regional[: args.max_test]
        log(f"testing a capped subset of {len(regional)} regional proxies")

    working = find_working_proxies(
        regional,
        concurrency=concurrency,
        hold_seconds=hold_seconds,
        min_bytes=min_bytes,
        want=want,
        budget_seconds=max(60.0, args.budget_seconds),
    )
    if not working:
        log(
            "error: no free proxy delivered real 7z bytes from "
            f"http://{PLAIN_HTTP_HOST}{BULK_HTTP_PATH}"
        )
        return 1

    for res in working:
        log(
            f"candidate {proxy_url(res.cand)} [{res.cc}] speed={res.speed / 1024:.1f} KiB/s "
            f"bytes={res.nbytes} https={'ok' if res.https_ok else 'no'} "
            f"lobby={'ok' if res.lobby_ok else 'no'}"
        )
    chosen = working[:limit]
    log(
        f"selected {len(chosen)} ranked proxies, best {proxy_url(chosen[0].cand)} "
        f"({chosen[0].speed / 1024:.1f} KiB/s) among {len(working)} checked"
    )
    print(",".join(proxy_url(r.cand) for r in chosen), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
