#!/usr/bin/env python3
"""Local TCP forwarder for RA2OL lobby (svr.htplat.com:17411).

Supports HTTP CONNECT (http://, https://) and SOCKS5 (socks5://, socks5h://)
proxies with optional username/password authentication, or a file of proxies.

Usage:
  fwd_proxy.py --listen 127.0.0.2:17411 --target svr.htplat.com:17411 --proxy http://1.2.3.4:8080
  fwd_proxy.py --listen 127.0.0.2:17411 --target svr.htplat.com:17411 --proxy socks5://user:pass@1.2.3.4:1080
  fwd_proxy.py --listen 127.0.0.2:17411 --target svr.htplat.com:17411 --proxies proxies.txt
"""
import argparse
import asyncio
import os
import base64
import re
import ssl
import struct
import sys
import time
from urllib.parse import urlparse, unquote


def ts():
    return time.strftime("%Y-%m-%d %H:%M:%S")


def parse_proxy_url(raw: str):
    raw = raw.strip()
    if "://" not in raw:
        raw = "http://" + raw
    u = urlparse(raw)
    scheme = (u.scheme or "http").lower()
    if scheme not in ("http", "https", "socks5", "socks5h"):
        raise ValueError(f"Unsupported proxy scheme: {scheme}")
    host = u.hostname
    port = u.port or (1080 if scheme.startswith("socks5") else 8080)
    if not host:
        raise ValueError("Invalid proxy URL: missing host")
    user = unquote(u.username) if u.username is not None else None
    password = unquote(u.password) if u.password is not None else None
    display = f"{scheme}://{host}:{port}"
    return {
        "scheme": scheme,
        "host": host,
        "port": port,
        "user": user,
        "password": password,
        "display": display,
    }


class ProxyForwarder:
    def __init__(self, args):
        self.args = args
        self.logf = open(args.log, "a", buffering=1) if args.log else None
        self.preferred = None
        self.conn_seq = 0
        self.target_host, tport = args.target.rsplit(":", 1)
        self.target_port = int(tport)

    def log(self, msg: str):
        line = f"{ts()} {msg}"
        if self.logf:
            self.logf.write(line + "\n")
        else:
            print(line, flush=True)

    def get_proxies(self):
        items = []
        if self.args.proxy:
            for tok in re.split(r"[,\s]+", self.args.proxy.strip()):
                if tok:
                    items.append(tok)
        if self.args.proxies:
            with open(self.args.proxies, "r", encoding="utf-8") as f:
                for line in f:
                    s = line.strip()
                    if s and not s.startswith("#"):
                        items.append(s)
        parsed = [parse_proxy_url(x) for x in items]
        if self.preferred:
            parsed.sort(key=lambda p: 0 if p["display"] == self.preferred else 1)
        return parsed

    async def _connect_http(self, p):
        ssl_ctx = ssl.create_default_context() if p["scheme"] == "https" else None
        r, w = await asyncio.wait_for(
            asyncio.open_connection(p["host"], p["port"], ssl=ssl_ctx),
            timeout=self.args.timeout,
        )
        headers = [
            f"CONNECT {self.target_host}:{self.target_port} HTTP/1.1",
            f"Host: {self.target_host}:{self.target_port}",
            "Proxy-Connection: Keep-Alive",
        ]
        if p["user"] is not None:
            cred = f"{p['user']}:{p['password'] or ''}".encode("utf-8")
            tok = base64.b64encode(cred).decode("ascii")
            headers.append(f"Proxy-Authorization: Basic {tok}")
        req = ("\r\n".join(headers) + "\r\n\r\n").encode("ascii")
        w.write(req)
        await w.drain()

        buf = b""
        while b"\r\n\r\n" not in buf and len(buf) < 8192:
            chunk = await asyncio.wait_for(r.read(4096), timeout=self.args.timeout)
            if not chunk:
                w.close()
                raise ConnectionError("EOF waiting for HTTP CONNECT response")
            buf += chunk
        status_line = buf.split(b"\r\n", 1)[0].decode("latin1", "replace")
        parts = status_line.split()
        if len(parts) < 2 or not parts[1].startswith("2"):
            w.close()
            raise ConnectionError(f"HTTP CONNECT rejected: {status_line}")
        extra = buf.split(b"\r\n\r\n", 1)[1]
        return r, w, extra

    async def _connect_socks5(self, p):
        r, w = await asyncio.wait_for(
            asyncio.open_connection(p["host"], p["port"]),
            timeout=self.args.timeout,
        )
        has_auth = p["user"] is not None
        methods = bytes([0x00, 0x02]) if has_auth else bytes([0x00])
        w.write(bytes([0x05, len(methods)]) + methods)
        await w.drain()
        resp = await asyncio.wait_for(r.readexactly(2), timeout=self.args.timeout)
        if resp[0] != 0x05:
            w.close()
            raise ConnectionError(f"Bad SOCKS5 version: {resp[0]}")
        method = resp[1]
        if method == 0xFF:
            w.close()
            raise ConnectionError("SOCKS5 proxy rejected auth methods")
        if method == 0x02:
            if not has_auth:
                w.close()
                raise ConnectionError("SOCKS5 proxy requires username/password")
            u = (p["user"] or "").encode("utf-8")
            pw = (p["password"] or "").encode("utf-8")
            w.write(bytes([0x01, len(u)]) + u + bytes([len(pw)]) + pw)
            await w.drain()
            aresp = await asyncio.wait_for(r.readexactly(2), timeout=self.args.timeout)
            if aresp[1] != 0x00:
                w.close()
                raise ConnectionError("SOCKS5 username/password auth failed")

        host_b = self.target_host.encode("ascii")
        req = (
            bytes([0x05, 0x01, 0x00, 0x03, len(host_b)])
            + host_b
            + struct.pack("!H", self.target_port)
        )
        w.write(req)
        await w.drain()
        hdr = await asyncio.wait_for(r.readexactly(4), timeout=self.args.timeout)
        if hdr[0] != 0x05 or hdr[1] != 0x00:
            w.close()
            raise ConnectionError(f"SOCKS5 CONNECT failed: rep={hdr[1]}")
        atyp = hdr[3]
        if atyp == 0x01:
            await asyncio.wait_for(r.readexactly(4 + 2), timeout=self.args.timeout)
        elif atyp == 0x03:
            dlen = (await asyncio.wait_for(r.readexactly(1), timeout=self.args.timeout))[0]
            await asyncio.wait_for(r.readexactly(dlen + 2), timeout=self.args.timeout)
        elif atyp == 0x04:
            await asyncio.wait_for(r.readexactly(16 + 2), timeout=self.args.timeout)
        else:
            w.close()
            raise ConnectionError(f"SOCKS5 unknown ATYP: {atyp}")
        return r, w, b""

    async def connect_via_proxy(self, p):
        if p["scheme"] in ("http", "https"):
            return await self._connect_http(p)
        return await self._connect_socks5(p)

    async def handle_client(self, cr: asyncio.StreamReader, cw: asyncio.StreamWriter):
        self.conn_seq += 1
        cid = self.conn_seq
        peer = cw.get_extra_info("peername")
        ur = uw = None
        extra = b""
        used = None
        for p in self.get_proxies():
            try:
                ur, uw, extra = await self.connect_via_proxy(p)
                used = p["display"]
                self.preferred = used
                break
            except Exception as e:
                self.log(f"[#{cid}] proxy {p['display']} failed: {e}")
        if ur is None:
            self.log(f"[#{cid}] all proxies failed for {peer}")
            cw.close()
            return
        self.log(f"[#{cid}] {peer} -> {self.target_host}:{self.target_port} via {used}")
        if extra:
            cw.write(extra)
            await cw.drain()

        async def pipe(src, dst):
            try:
                while True:
                    data = await src.read(65536)
                    if not data:
                        break
                    dst.write(data)
                    await dst.drain()
            except Exception:
                pass
            finally:
                try:
                    dst.close()
                except Exception:
                    pass

        await asyncio.gather(pipe(cr, uw), pipe(ur, cw))
        self.log(f"[#{cid}] closed")


async def main():
    ap = argparse.ArgumentParser(description="TCP forwarder via HTTP CONNECT or SOCKS5 proxy")
    ap.add_argument("--listen", default="127.0.0.2:17411")
    ap.add_argument("--target", default="svr.htplat.com:17411")
    ap.add_argument("--proxy", default=os.environ.get("RA2OL_FWD_PROXY", ""),
                    help="Proxy URL: http://[u:p@]h:p or socks5://[u:p@]h:p (default: RA2OL_FWD_PROXY)")
    ap.add_argument("--proxies", default="", help="File with one proxy URL per line")
    ap.add_argument("--timeout", type=float, default=12.0)
    ap.add_argument("--log", default="")
    args = ap.parse_args()
    if not args.proxy and not args.proxies:
        ap.error("Either --proxy or --proxies is required")

    host, port_s = args.listen.rsplit(":", 1)
    fwd = ProxyForwarder(args)
    server = await asyncio.start_server(fwd.handle_client, host, int(port_s))
    fwd.log(f"listening on {host}:{port_s} -> {args.target}")
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
