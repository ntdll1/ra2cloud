#!/usr/bin/env python3
"""Discover a working free mainland-China HTTP proxy for GitHub Actions builds.

GitHub-hosted runners sit overseas, and svr.htplat.com:17411 drops those
direct connections after about 8 seconds. This script:

  1. Downloads public free HTTP proxy lists (individual source failures are ignored).
  2. Keeps mainland China (CN) IPv4 addresses using the current month's
     db-ip country lite CSV, falling back to the previous month if needed.
  3. Concurrently tests CONNECT svr.htplat.com:17411 and holds the tunnel
     long enough to reject overseas-style drops.
  4. Stops after finding 1-3 working proxies and prints the fastest
     http://<ip>:<port> to stdout.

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
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

TARGET = "svr.htplat.com:17411"
PROXY_RE = re.compile(r"(?:(?:\d{1,3}\.){3}\d{1,3}):(?:\d{2,5})")
USER_AGENT = "ra2cloud-find-free-cn-proxy/1.0"

# Same public list sources used by the working fetch_and_test_proxies.sh helper.
PROXY_SOURCES = (
    "https://api.proxyscrape.com/v2/?request=displayproxies&protocol=http&timeout=10000&country=CN&ssl=all&anonymity=all",
    "https://raw.githubusercontent.com/TheSpeedX/PROXY-List/master/http.txt",
    "https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/http.txt",
    "https://raw.githubusercontent.com/proxifly/free-proxy-list/main/proxies/protocols/http/data.txt",
    "https://raw.githubusercontent.com/clarketm/proxy-list/master/proxy-list-raw.txt",
    "https://raw.githubusercontent.com/roosterkid/openproxylist/main/HTTPS_RAW.txt",
    "https://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/http.txt",
    "https://raw.githubusercontent.com/MuRongPIG/Proxy-Master/main/http.txt",
    "https://raw.githubusercontent.com/zloi-user/hideip.me/main/http.txt",
    "https://raw.githubusercontent.com/sunny9577/proxy-scraper/master/generated/http_proxies.txt",
    "https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/countries/CN/data.txt",
)

DBIP_URL = "https://download.db-ip.com/free/dbip-country-lite-{ym}.csv.gz"


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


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


def fetch_source(url: str) -> str:
    try:
        data = http_get(url, timeout=40.0)
    except (urllib.error.URLError, TimeoutError, OSError, ValueError) as exc:
        log(f"source failed: {url} ({type(exc).__name__}: {exc})")
        return ""
    text = data.decode("utf-8", errors="replace")
    log(f"source ok: {url} ({len(text)} bytes)")
    return text


def collect_proxies(sources: tuple[str, ...] = PROXY_SOURCES) -> list[str]:
    found: set[str] = set()
    ok_sources = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(sources))) as pool:
        for text in pool.map(fetch_source, sources):
            if not text:
                continue
            ok_sources += 1
            for match in PROXY_RE.findall(text.replace("\r", "")):
                host, port_s = match.rsplit(":", 1)
                try:
                    ipaddress.IPv4Address(host)
                    port = int(port_s)
                except (ValueError, ipaddress.AddressValueError):
                    continue
                if 1 <= port <= 65535:
                    found.add(f"{host}:{port}")
    log(f"downloaded {ok_sources}/{len(sources)} sources, {len(found)} unique HTTP proxies")
    if ok_sources == 0:
        raise RuntimeError("all free HTTP proxy list sources failed")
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


def filter_cn_proxies(proxies: list[str], ranges: list[tuple[int, int]]) -> list[str]:
    kept: list[str] = []
    for proxy in proxies:
        host = proxy.rsplit(":", 1)[0]
        try:
            if ip_in_ranges(host, ranges):
                kept.append(proxy)
        except (ValueError, ipaddress.AddressValueError):
            continue
    log(f"CN proxies: {len(kept)} / {len(proxies)}")
    return kept


def test_proxy(
    proxy: str,
    hold_seconds: float,
    min_bytes: int,
    stop_event: threading.Event,
) -> tuple[str, str, float, float, int]:
    """Return (proxy, status, connect_s, held_s, bytes_received)."""
    if stop_event.is_set():
        return (proxy, "skipped", 0.0, 0.0, 0)
    host, port_s = proxy.rsplit(":", 1)
    t0 = time.time()
    sock: socket.socket | None = None
    try:
        if stop_event.is_set():
            return (proxy, "skipped", 0.0, 0.0, 0)
        sock = socket.create_connection((host, int(port_s)), timeout=6.0)
        if stop_event.is_set():
            return (proxy, "skipped", time.time() - t0, 0.0, 0)
        sock.settimeout(8.0)
        req = (
            f"CONNECT {TARGET} HTTP/1.1\r\n"
            f"Host: {TARGET}\r\n"
            f"Proxy-Connection: keep-alive\r\n"
            f"\r\n"
        )
        sock.sendall(req.encode("ascii"))
        buf = b""
        while b"\r\n\r\n" not in buf and len(buf) < 8192:
            chunk = sock.recv(1024)
            if not chunk:
                return (proxy, "closed_before_resp", time.time() - t0, 0.0, 0)
            buf += chunk
        status_line = buf.split(b"\r\n", 1)[0].decode("latin1", errors="replace")
        if " 200" not in status_line:
            return (proxy, "resp:" + status_line[:40], time.time() - t0, 0.0, 0)
        connect_s = time.time() - t0
        extra = buf.split(b"\r\n\r\n", 1)[1]
        got = len(extra)
        t_hold = time.time()
        while time.time() - t_hold < hold_seconds:
            if stop_event.is_set():
                break
            remaining = hold_seconds - (time.time() - t_hold)
            sock.settimeout(max(0.5, remaining))
            try:
                chunk = sock.recv(4096)
            except socket.timeout:
                break
            except OSError:
                break
            if not chunk:
                return (proxy, "tunnel_closed", connect_s, time.time() - t_hold, got)
            got += len(chunk)
        held_s = time.time() - t_hold
        # A successful candidate must keep the tunnel up for most of the hold
        # window; overseas exits are dropped after ~8s.
        if got >= min_bytes and held_s >= hold_seconds * 0.8:
            return (proxy, "tunnel_open", connect_s, held_s, got)
        if stop_event.is_set():
            return (proxy, "skipped", connect_s, held_s, got)
        return (proxy, "short_read", connect_s, held_s, got)
    except Exception as exc:  # noqa: BLE001 - probe many untrusted endpoints
        return (proxy, "err:" + type(exc).__name__, time.time() - t0, 0.0, 0)
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


def find_working_proxies(
    proxies: list[str],
    *,
    concurrency: int,
    hold_seconds: float,
    min_bytes: int,
    want: int,
) -> list[tuple[str, float, float, int]]:
    working: list[tuple[str, float, float, int]] = []
    stop_event = threading.Event()
    tested = 0
    lock = threading.Lock()
    log(
        f"testing {len(proxies)} CN proxies against CONNECT {TARGET} "
        f"(concurrency={concurrency}, hold={hold_seconds:.0f}s, min_bytes={min_bytes})"
    )
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=concurrency)
    futures = {
        pool.submit(test_proxy, proxy, hold_seconds, min_bytes, stop_event): proxy
        for proxy in proxies
    }
    try:
        for fut in concurrent.futures.as_completed(futures):
            if fut.cancelled():
                continue
            proxy, status, connect_s, held_s, got = fut.result()
            with lock:
                tested += 1
                if status == "tunnel_open" and got >= min_bytes:
                    working.append((proxy, connect_s, held_s, got))
                    log(
                        f"working {proxy} connect={connect_s:.2f}s "
                        f"held={held_s:.2f}s bytes={got} "
                        f"({len(working)}/{want})"
                    )
                    if len(working) >= want:
                        stop_event.set()
                elif tested % 50 == 0 or status == "tunnel_open":
                    log(
                        f"progress tested={tested}/{len(proxies)} "
                        f"working={len(working)} last={proxy} {status} bytes={got}"
                    )
            if stop_event.is_set() and len(working) >= want:
                break
    finally:
        stop_event.set()
        pool.shutdown(wait=False, cancel_futures=True)
    working.sort(key=lambda item: (item[1], -item[3], item[0]))
    return working


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Find a free mainland-China HTTP proxy that can hold CONNECT "
        f"{TARGET}."
    )
    parser.add_argument("--concurrency", type=int, default=120)
    parser.add_argument("--hold-seconds", type=float, default=18.0)
    parser.add_argument("--min-bytes", type=int, default=800)
    parser.add_argument(
        "--want",
        type=int,
        default=3,
        help="stop after this many working proxies (1-3 recommended)",
    )
    parser.add_argument(
        "--max-test",
        type=int,
        default=0,
        help="optional cap on CN proxies to test (0 = no cap)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    want = max(1, min(args.want, 3))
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

    if not cn_proxies:
        log("error: no mainland China HTTP proxies found in downloaded lists")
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
    )
    if not working:
        log(
            "error: no working free mainland China HTTP proxy found for "
            f"CONNECT {TARGET}"
        )
        return 1

    fastest = working[0][0]
    log(
        "selected fastest working proxy "
        f"http://{fastest} among {len(working)} candidate(s)"
    )
    print(f"http://{fastest}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
