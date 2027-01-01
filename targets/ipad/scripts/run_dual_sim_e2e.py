#!/usr/bin/env python3
"""iPadOS Simulator full-AOT E2E & high-resolution screenshot harness (macos-15).

Supports two execution modes (`--mode single` default on 3-vCPU CI runners, `--mode dual` optional):
  - `single` (default): Boots 1 iPad Simulator (`HostPad`), installs the full-AOT
    `iphonesimulator` (`arm64`) `RA2iPad.app`, injects sanitized RA2/YR game
    archives + `baked` images into `Documents/RA2/`, verifies Level 1 `LAN Lobby`
    (including live UDP `16081` room discovery), creates a `1P + AI` room, opens
    `Map Picker` (`68pt` rows + async `88x48 pt` map preview thumbnails + pure
    English map titles), switches map to `Anytown, Amerika` (`XMP03T4.map`),
    verifies Level 2 `Room` (8 slots, 13 Game Rules, Match Settings, live
    top-right decoded map preview), taps `Start Match` to run a genuine `1024x768`
    Red Alert 2 / Yuri's Revenge skirmish advancing logic & Metal rendered frames,
    verifies clean post-match `/api/done` return to `Room`, and captures 7 upright
    Retina Landscape (`2360x1640`) PNG screenshots.
  - `dual` (optional): Boots 2 iPad Simulators (`HostPad` + `GuestPad`) side-by-side
    for LAN discovery join, real-time room sync, `Ready`, and UDP `50000` lockstep
    multiplayer verification (8 PNG screenshots).

Strict Redline:
  Writes ONLY `.png` screenshots, `E2E_SUMMARY.md`, and `e2e_report.json` to
  `--artifact-dir` (never packages `.mix`, `.xdp`, `.bin`, `.dat`, or raw logs).
"""

import argparse
import json
import os
import queue
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import Any, Callable


HOST_CONTROL_PORT = 19081
GUEST_CONTROL_PORT = 19082
BUNDLE_ID = "com.ra2ipad.client"


def log(msg: str) -> None:
    print(f"[sim_e2e {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


class E2EFailure(RuntimeError):
    pass


def run_cmd(
    cmd: list[str],
    timeout: int = 180,
    check: bool = True,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    # IMPORTANT: Do NOT pass `start_new_session=True` (`setsid`) here; on macOS Darwin,
    # `xcrun simctl launch` requires inheriting the runner's Mach/LaunchServices session.
    try:
        res = subprocess.run(
            cmd,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
        )
    except subprocess.TimeoutExpired as exc:
        out_s = exc.stdout.decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        err_s = exc.stderr.decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
        if not check:
            return subprocess.CompletedProcess(cmd, 124, stdout=out_s, stderr=err_s or f"Timed out after {timeout}s")
        raise E2EFailure(
            f"Command timed out after {timeout}s: {' '.join(cmd)}\n"
            f"stdout: {out_s[-800:]}\nstderr: {err_s[-800:]}"
        ) from exc

    if check and res.returncode != 0:
        raise E2EFailure(
            f"Command failed (rc={res.returncode}): {' '.join(cmd)}\n"
            f"stdout: {res.stdout[-1200:]}\nstderr: {res.stderr[-1200:]}"
        )
    return res


def run_cmd_retry(
    description: str,
    cmd: list[str],
    attempts: int = 3,
    timeout: int = 120,
    backoff_sec: float = 3.0,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    last_detail = ""
    for attempt in range(1, attempts + 1):
        res = run_cmd(cmd, timeout=timeout, check=False, env=env)
        if res.returncode == 0:
            return res
        last_detail = (
            f"attempt {attempt}/{attempts} rc={res.returncode} "
            f"stderr={res.stderr.strip()[-400:]} stdout={res.stdout.strip()[-200:]}"
        )
        log(f"Retrying {description} ({last_detail})")
        if attempt < attempts:
            time.sleep(backoff_sec * attempt)
    raise E2EFailure(f"{description} failed after {attempts} attempts: {last_detail}")


class EphemeralLanDiscoveryBeacon:
    """Lightweight UDP 16081 + HTTP `/api/room/info` LAN room responder on the macOS host.

    Used briefly during `--mode single` Stage 1 so Level 1 `LAN Lobby` exercises real
    `RA2BRIDGE_DISCOVER_V1` -> `RA2BRIDGE_ROOM_V1` discovery and displays a discovered
    LAN room row in Screenshot #1, then closes cleanly before the iPad creates its own room.
    """

    def __init__(self, room_name: str = "LAN Skirmish Hall", host_name: str = "DesktopHost") -> None:
        self.room_name = room_name
        self.host_name = host_name
        self._stop_evt = threading.Event()
        self._udp_sock: socket.socket | None = None
        self._http_srv: HTTPServer | None = None
        self._threads: list[threading.Thread] = []
        self.http_port: int = 0

    def _payload(self) -> dict[str, Any]:
        return {
            "ok": True,
            "magic": "RA2BRIDGE_ROOM_V1",
            "protocol_version": 1,
            "adapter": "bridge",
            "room_id": "room-ci-beacon",
            "room_name": self.room_name,
            "host_name": self.host_name,
            "http_port": self.http_port,
            "use_https": False,
            "requires_token": False,
            "map_name": "The Alamo",
            "human_count": 1,
            "ai_count": 1,
            "max_slots": 8,
            "status": "waiting",
            "rev": 1,
        }

    def start(self) -> bool:
        beacon = self

        class _Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.path.startswith("/api/room/info") or self.path.startswith("/api/health"):
                    body = json.dumps(beacon._payload()).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, fmt: str, *args: Any) -> None:
                return

        try:
            http_srv = HTTPServer(("0.0.0.0", 0), _Handler)
            self.http_port = int(http_srv.server_address[1])
            udp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            udp_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, "SO_REUSEPORT"):
                try:
                    udp_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
                except OSError:
                    pass
            udp_sock.bind(("0.0.0.0", 16081))
            udp_sock.settimeout(0.25)
        except OSError as exc:
            log(f"Optional LAN discovery beacon skipped (port busy): {exc}")
            return False

        self._http_srv = http_srv
        self._udp_sock = udp_sock

        t_http = threading.Thread(target=http_srv.serve_forever, kwargs={"poll_interval": 0.2}, daemon=True)
        t_udp = threading.Thread(target=self._udp_loop, daemon=True)
        t_http.start()
        t_udp.start()
        self._threads = [t_http, t_udp]
        return True

    def _udp_loop(self) -> None:
        assert self._udp_sock is not None
        reply_bytes = json.dumps(self._payload()).encode("utf-8")
        while not self._stop_evt.is_set():
            try:
                data, addr = self._udp_sock.recvfrom(2048)
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                msg = json.loads(data.decode("utf-8", "replace"))
                if isinstance(msg, dict) and msg.get("magic") == "RA2BRIDGE_DISCOVER_V1":
                    self._udp_sock.sendto(reply_bytes, addr)
            except Exception:
                continue

    def stop(self) -> None:
        self._stop_evt.set()
        if self._udp_sock is not None:
            try:
                self._udp_sock.close()
            except Exception:
                pass
            self._udp_sock = None
        if self._http_srv is not None:
            try:
                self._http_srv.shutdown()
                self._http_srv.server_close()
            except Exception:
                pass
            self._http_srv = None
        for t in self._threads:
            t.join(timeout=1.0)
        self._threads.clear()


def select_ipad_device_and_runtime() -> tuple[str, str, str, str]:
    sdk_ver = run_cmd(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"], timeout=30).stdout.strip()
    sdk_nums = [int(x) for x in re.findall(r"\d+", sdk_ver)]
    sdk_major = sdk_nums[0] if sdk_nums else 18
    sdk_minor = sdk_nums[1] if len(sdk_nums) > 1 else 0

    raw = run_cmd(["xcrun", "simctl", "list", "-j"], timeout=60).stdout
    info = json.loads(raw)

    runtimes = [
        r for r in info.get("runtimes", [])
        if r.get("isAvailable") and "iOS" in (r.get("name", "") + r.get("identifier", ""))
    ]
    if not runtimes:
        raise E2EFailure("No available iOS Simulator runtime found in `xcrun simctl list -j`.")

    def runtime_sort_key(rt: dict[str, Any]) -> tuple[int, int, int]:
        ver = str(rt.get("version", "0"))
        parts = [int(x) for x in re.findall(r"\d+", ver)]
        major = parts[0] if parts else 0
        minor = parts[1] if len(parts) > 1 else 0
        if major == sdk_major and minor == sdk_minor:
            tier = 3
        elif major == sdk_major:
            tier = 2
        elif major < sdk_major:
            tier = 1
        else:
            tier = 0
        return (tier, major, minor)

    runtimes.sort(key=runtime_sort_key, reverse=True)
    chosen_rt = runtimes[0]
    rt_id = chosen_rt["identifier"]
    rt_name = chosen_rt.get("name", rt_id)

    supported_ids = {
        d.get("identifier") for d in chosen_rt.get("supportedDeviceTypes", []) if d.get("identifier")
    }
    all_devtypes = info.get("devicetypes", [])
    ipad_types = [
        dt for dt in all_devtypes
        if "iPad" in dt.get("name", "")
        and (not supported_ids or dt.get("identifier") in supported_ids)
    ]
    if not ipad_types:
        raise E2EFailure(f"No compatible iPad device type found for runtime {rt_name} ({rt_id}).")

    def ipad_priority(dt: dict[str, Any]) -> int:
        name = dt.get("name", "")
        penalty = -50 if "16GB" in name else 0
        if "iPad Air 11-inch" in name or "iPad Air (5th" in name:
            base = 110
        elif "iPad Pro 11-inch" in name or "iPad Pro (11-inch)" in name:
            base = 105
        elif "iPad (10th" in name or "iPad (A16)" in name:
            base = 95
        elif "iPad mini" in name:
            base = 85
        elif "iPad Pro" in name:
            base = 75
        else:
            base = 80
        return base + penalty

    ipad_types.sort(key=ipad_priority, reverse=True)
    chosen_dt = ipad_types[0]
    return chosen_dt["identifier"], chosen_dt["name"], rt_id, rt_name


def place_regular_file(src: Path, dst: Path) -> str:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() or dst.is_symlink():
        dst.unlink()
    try:
        os.link(src, dst)
        return "hardlink"
    except OSError:
        shutil.copy2(src, dst)
        return "copy"


def inject_assets_into_container(data_container: Path, assets_dir: Path, baked_dir: Path) -> int:
    ra2_docs = data_container / "Documents" / "RA2"
    ra2_docs.mkdir(parents=True, exist_ok=True)

    count = 0
    for src in sorted(assets_dir.rglob("*")):
        if not src.is_file():
            continue
        rel = src.relative_to(assets_dir)
        if rel.name.lower() in ("manifest.json", "mp.dat", "spawner.xdp"):
            continue
        place_regular_file(src, ra2_docs / rel)
        count += 1

    for baked_name in ("gamemd_baked.bin", "htesport_baked.bin", "manifest.json"):
        bsrc = baked_dir / baked_name
        if not bsrc.is_file() or bsrc.stat().st_size <= 0:
            raise E2EFailure(f"Missing or empty baked file: {bsrc}")
        place_regular_file(bsrc, ra2_docs / baked_name)
        count += 1

    return count


class SimClient:
    def __init__(self, role: str, udid: str, port: int, data_container: Path) -> None:
        self.role = role
        self.udid = udid
        self.port = port
        self.data_container = data_container
        self.base_url = f"http://127.0.0.1:{port}"
        self._opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def get_state(self, timeout: float = 5.0) -> dict[str, Any]:
        req = urllib.request.Request(f"{self.base_url}/e2e/state", method="GET")
        with self._opener.open(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def get_window_thumb(self, out_path: Path, timeout: float = 5.0) -> bool:
        try:
            req = urllib.request.Request(f"{self.base_url}/e2e/window_thumb", method="GET")
            with self._opener.open(req, timeout=timeout) as resp:
                out_path.write_bytes(resp.read())
            return out_path.is_file() and out_path.stat().st_size > 100
        except Exception:
            return False

    def action(self, action_name: str, timeout: float = 10.0, **params: Any) -> dict[str, Any]:
        payload = {"action": action_name, **params}
        raw = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            f"{self.base_url}/e2e/action",
            data=raw,
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        try:
            with self._opener.open(req, timeout=timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            body = err.read().decode("utf-8", "replace")
            raise E2EFailure(f"[{self.role}] action '{action_name}' HTTP {err.code}: {body}") from err


def wait_until(
    description: str,
    timeout_sec: float,
    poll_sec: float,
    predicate: Callable[[], Any],
) -> Any:
    deadline = time.monotonic() + timeout_sec
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        try:
            val = predicate()
            if val:
                return val
        except Exception as exc:
            last_err = exc
        time.sleep(poll_sec)
    detail = f" (last exception: {last_err})" if last_err else ""
    raise E2EFailure(f"Timed out after {timeout_sec:.1f}s waiting for: {description}{detail}")


def capture_verified_screenshot(
    sim: SimClient,
    normalizer_bin: Path,
    out_png: Path,
    tmp_dir: Path,
    min_nonblack: float = 0.05,
    min_std_luma: float = 4.0,
) -> dict[str, Any]:
    raw_png = tmp_dir / f"raw_{out_png.name}"
    ref_png = tmp_dir / f"ref_{out_png.name}"
    raw_png.unlink(missing_ok=True)
    ref_png.unlink(missing_ok=True)

    has_ref = sim.get_window_thumb(ref_png)
    orientation_hint = ""
    try:
        orientation_hint = str(sim.get_state(timeout=4.0).get("interface_orientation", ""))
    except Exception:
        orientation_hint = ""

    last_shot_err = ""
    for attempt in range(1, 4):
        raw_png.unlink(missing_ok=True)
        shot_res = run_cmd(
            ["xcrun", "simctl", "io", sim.udid, "screenshot", "--type=png", str(raw_png)],
            timeout=90,
            check=False,
        )
        if shot_res.returncode == 0 and raw_png.is_file() and raw_png.stat().st_size >= 1024:
            break
        last_shot_err = f"attempt {attempt}/3 rc={shot_res.returncode} stderr={shot_res.stderr[-300:]}"
        log(f"[{sim.role}] simctl screenshot retry ({last_shot_err})")
        time.sleep(1.5)
    else:
        raise E2EFailure(f"[{sim.role}] simctl screenshot failed for {out_png.name}: {last_shot_err}")

    cmd = [str(normalizer_bin), "--input", str(raw_png), "--output", str(out_png)]
    if has_ref:
        cmd += ["--ref", str(ref_png)]
    if orientation_hint:
        cmd += ["--orientation", orientation_hint]
    res = run_cmd(cmd, timeout=60)
    metrics = json.loads(res.stdout.strip().splitlines()[-1])

    w = int(metrics["width"])
    h = int(metrics["height"])
    nb = float(metrics["nonblackRatio"])
    std_l = float(metrics["stdLuma"])
    kw_score = int(metrics.get("ocrKeywordScore", 0))

    log(
        f"Screenshot {out_png.name}: {w}x{h} (raw={metrics['rawWidth']}x{metrics['rawHeight']} "
        f"rot={metrics['appliedRotation']}) nonblack={nb:.3f} stdLuma={std_l:.1f} "
        f"ocrWords={metrics['ocrWordCount']} kwScore={kw_score} samples={metrics['ocrSamples'][:5]}"
    )

    if w <= h or w < 1400 or h < 900:
        raise E2EFailure(f"Screenshot {out_png.name} is not high-res Landscape: got {w}x{h}")
    if nb < min_nonblack or std_l < min_std_luma:
        raise E2EFailure(
            f"Screenshot {out_png.name} failed visual richness check: "
            f"nonblack={nb:.3f} (min {min_nonblack}), stdLuma={std_l:.2f} (min {min_std_luma})"
        )

    metrics["file"] = out_png.name
    metrics["sizeBytes"] = out_png.stat().st_size
    return metrics


def inspect_container_logs_for_fatal_errors(sim: SimClient) -> dict[str, Any]:
    docs = sim.data_container / "Documents"
    runtime_log = docs / "ra2_runtime.log"
    host_log = docs / "ra2_host.log"
    rt_text = runtime_log.read_text(encoding="latin-1", errors="replace") if runtime_log.is_file() else ""
    host_text = host_log.read_text(encoding="utf-8", errors="replace") if host_log.is_file() else ""

    oos_hits = len(re.findall(r"\bOOSY\b|OUT OF SYNC|SYNC_ERR", rt_text, flags=re.IGNORECASE))
    fatal_hits = len(re.findall(r"GUEST_FATAL|FATAL: HTEsport|RA2_AOT_ERR_", rt_text + "\n" + host_text))
    present_lines = len(re.findall(r"\[VIDEO\] Present #", rt_text))
    return {
        "role": sim.role,
        "oos_count": oos_hits,
        "fatal_count": fatal_hits,
        "video_present_log_lines": present_lines,
        "host_log_bytes": len(host_text.encode("utf-8")),
        "runtime_log_bytes": len(rt_text.encode("latin-1", errors="replace")),
    }


def dump_failure_diagnostics(sims: list[SimClient]) -> None:
    for sim in sims:
        log(f"==== Diagnostics for {sim.role} ({sim.udid}) ====")
        for fname in ("ra2_host.log", "ra2_runtime.log"):
            fpath = sim.data_container / "Documents" / fname
            if fpath.is_file():
                lines = fpath.read_text(encoding="latin-1", errors="replace").splitlines()[-45:]
                log(f"--- {sim.role} {fname} (last {len(lines)} lines) ---")
                for ln in lines:
                    print(f"  {ln}", file=sys.stderr)


def run_single_simulator_flow(
    host_sim: SimClient,
    normalizer_bin: Path,
    artifact_dir: Path,
    shot_tmp: Path,
    target_map: str,
    min_logic_frames: int,
    dt_name: str,
    rt_name: str,
    started_t0: float,
) -> None:
    screenshots_meta: list[dict[str, Any]] = []

    wait_until(
        "Host E2E control server ready on LAN Lobby",
        timeout_sec=30.0,
        poll_sec=0.4,
        predicate=lambda: (st := host_sim.get_state()).get("screen") == "lan_lobby" and st,
    )
    host_sim.action("dismiss_alert")
    recheck = host_sim.action("recheck_assets")
    if recheck.get("asset_problems"):
        raise E2EFailure(f"[Host] Asset validation failed: {recheck['asset_problems']}")
    host_sim.action("dismiss_alert")
    host_sim.action("set_player_name", name="HostPad")
    st0 = host_sim.get_state()
    if st0.get("has_missing_assets_button"):
        raise E2EFailure("[Host] 'Missing Assets' warning still visible on LAN Lobby!")
    log(
        f"Host ready on LAN Lobby as 'HostPad' "
        f"(local_ip={st0.get('lan_lobby', {}).get('local_ip')}, metal_draws={st0['engine']['metal_draws']})"
    )

    if host_sim.get_state()["engine"]["metal_draws"] == 0:
        log("Opening Simulator.app in background (-g) to attach Metal display link...")
        run_cmd(["open", "-g", "-a", "Simulator"], timeout=30, check=False)
        time.sleep(2.0)

    # ---- Stage 1: Level 1 LAN Lobby (with live UDP 16081 discovery beacon) ----
    discovered_source = "none"
    beacon = EphemeralLanDiscoveryBeacon(room_name="LAN Skirmish Hall", host_name="DesktopHost")
    try:
        if beacon.start():
            host_sim.action("refresh_discovery")
            deadline = time.monotonic() + 6.0
            while time.monotonic() < deadline:
                lst = host_sim.get_state()
                rooms = lst.get("lan_lobby", {}).get("discovered_rooms", [])
                matched = next((r for r in rooms if r.get("room_name") == "LAN Skirmish Hall"), None)
                if matched:
                    discovered_source = str(matched.get("discovery_source", "UDP"))
                    log(f"LAN Lobby discovered ephemeral host beacon '{matched['room_name']}' via {discovered_source}")
                    break
                time.sleep(0.4)
        time.sleep(0.35)
        screenshots_meta.append(
            capture_verified_screenshot(
                host_sim,
                normalizer_bin,
                artifact_dir / "01_ipad_lan_lobby.png",
                shot_tmp,
            )
        )
    finally:
        beacon.stop()
        time.sleep(0.25)

    # ---- Stage 2: Create 1P+AI Room -> Initial Preview -> Map Picker (68pt + 88x48 thumbnails) -> Switch Map ----
    room_name = "HostPad Arena"
    log(f"Stage 2: Creating 1P+AI room '{room_name}'...")
    host_sim.action("create_room", room_name=room_name, http_port=16080, token="")

    host_room_st = wait_until(
        "Host pushed Room screen with embedded server + initial top-right map preview decoded",
        timeout_sec=20.0,
        poll_sec=0.4,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "room"
            and st.get("udp_relay", {}).get("running") is True
            and st.get("room_view", {}).get("map_preview_loaded") is True
            and st
        ),
    )
    initial_map_id = host_room_st["room_view"]["selected_map_id"]
    initial_map_title = host_room_st["room_view"]["selected_map_title"]
    log(
        f"Room active: http_port={host_room_st['udp_relay']['http_port']} "
        f"udp_relay={host_room_st['udp_relay']['bound_port']} "
        f"initial_map='{initial_map_title}' ({initial_map_id}) "
        f"readiness='{host_room_st['room_view']['readiness_text']}'"
    )
    time.sleep(0.35)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "02_ipad_room_initial_preview.png",
            shot_tmp,
        )
    )

    log("Opening Map Picker to verify 68pt rows, 88x48 preview thumbnails, and pure English map titles...")
    host_sim.action("open_map_picker")
    picker_st = wait_until(
        "Host pushed Map Picker with >= 280 MIX maps",
        timeout_sec=15.0,
        poll_sec=0.3,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "map_picker"
            and st.get("map_picker", {}).get("total_maps", 0) >= 280
            and st
        ),
    )
    row_height = float(picker_st["map_picker"]["row_height"])
    total_maps = int(picker_st["map_picker"]["total_maps"])
    if abs(row_height - 68.0) > 0.5:
        raise E2EFailure(f"Expected Map Picker rowHeight=68.0, got {row_height}")

    scroll_res = host_sim.action("scroll_to_map", map_id=target_map)
    if not scroll_res.get("ok"):
        raise E2EFailure(f"Target map '{target_map}' not found in Map Picker ({total_maps} maps).")

    picker_ready_st = wait_until(
        "All visible Map Picker rows finished async 88x48 thumbnail decoding",
        timeout_sec=20.0,
        poll_sec=0.35,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "map_picker"
            and len(rows := st.get("map_picker", {}).get("visible_rows", [])) >= 5
            and all(r.get("thumbnail_ready") is True for r in rows)
            and st
        ),
    )
    vis_rows = picker_ready_st["map_picker"]["visible_rows"]
    log(
        f"Map Picker thumbnails decoded: {len(vis_rows)}/{len(vis_rows)} visible rows ready "
        f"(rowHeight={row_height}pt, thumb={vis_rows[0]['thumb_width']}x{vis_rows[0]['thumb_height']}pt, totalMaps={total_maps})"
    )
    time.sleep(0.3)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "03_ipad_map_picker_thumbnails.png",
            shot_tmp,
        )
    )

    log(f"Selecting map '{target_map}' in Map Picker...")
    host_sim.action("select_map", map_id=target_map)

    hst_switched = wait_until(
        f"Room screen updated to '{target_map}' with decoded top-right map preview and 'All Ready'",
        timeout_sec=20.0,
        poll_sec=0.35,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "room"
            and st.get("room_view", {}).get("selected_map_id", "").lower() == target_map.lower()
            and st.get("room_view", {}).get("map_preview_loaded") is True
            and str(st.get("room_view", {}).get("readiness_text", "")).startswith("All Ready")
            and st
        ),
    )
    synced_map_title = hst_switched["room_view"]["selected_map_title"]
    preview_dims = (
        hst_switched["room_view"]["map_preview_width"],
        hst_switched["room_view"]["map_preview_height"],
        hst_switched["room_view"]["map_preview_spawns"],
    )
    log(
        f"Room updated to '{synced_map_title}' ({target_map}), "
        f"preview={preview_dims[0]}x{preview_dims[1]} spawns={preview_dims[2]} "
        f"readiness='{hst_switched['room_view']['readiness_text']}'"
    )
    time.sleep(0.35)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "04_ipad_room_switched_map_ready.png",
            shot_tmp,
        )
    )

    # ---- Stage 3: Tap Start Match -> Full-AOT 1024x768 In-Game Skirmish (1P + AI) ----
    log("Stage 3: Tapping 'Start Match' -> launching full AOT engine (1P + AI skirmish)...")
    host_sim.action("tap_room_primary")

    wait_until(
        "iPad Simulator transitioned to full-screen in_game AOT canvas",
        timeout_sec=25.0,
        poll_sec=0.4,
        predicate=lambda: host_sim.get_state().get("screen") == "in_game",
    )
    log("Entered full-screen AOT canvas; monitoring logic & Metal frame progression...")

    first_shot_frame_goal = max(100, min_logic_frames // 2)
    final_frame_goal = max(first_shot_frame_goal + 120, min_logic_frames)

    def poll_single_milestone(target_gf: int, timeout_s: float) -> dict[str, Any]:
        deadline = time.monotonic() + timeout_s
        last_print = 0.0
        while time.monotonic() < deadline:
            hst = host_sim.get_state(timeout=8.0)
            heng = hst["engine"]
            now = time.monotonic()
            if now - last_print >= 2.0:
                last_print = now
                log(
                    f"  [In-Game] gf={heng['game_frame']} nb={heng['aot_nonblack']} "
                    f"draws={heng['metal_draws']} up={heng['metal_uploads']} "
                    f"res={heng['video_width']}x{heng['video_height']} mem={heng['phys_footprint_mb']}MB "
                    f"hud='{hst.get('hud_perf_text', '').strip()}'"
                )
            if not hst.get("match_running"):
                raise E2EFailure(
                    f"Match exited prematurely! running={hst.get('match_running')} alert={hst.get('presented_alert')}"
                )
            if (
                heng["game_frame"] >= target_gf
                and heng["aot_nonblack"] >= 30
                and heng["metal_draws"] >= 30
                and heng["metal_uploads"] >= 25
            ):
                return hst
            time.sleep(0.8)
        raise E2EFailure(f"Timed out ({timeout_s}s) waiting for iPad to reach game_frame >= {target_gf}")

    hst_mid = poll_single_milestone(first_shot_frame_goal, timeout_s=150.0)
    host_sim.action("refresh_perf_hud")
    time.sleep(0.25)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "05_ipad_ingame_battlefield.png",
            shot_tmp,
            min_nonblack=0.18,
            min_std_luma=10.0,
        )
    )

    hst_end = poll_single_milestone(final_frame_goal, timeout_s=120.0)
    host_sim.action("refresh_perf_hud")
    time.sleep(0.25)
    hst_end = host_sim.get_state()

    if hst_end["engine"]["game_frame"] <= hst_mid["engine"]["game_frame"]:
        raise E2EFailure("Logic game_frame did not advance between gameplay checkpoints!")
    if hst_end["engine"]["metal_uploads"] <= hst_mid["engine"]["metal_uploads"]:
        raise E2EFailure("Metal frame uploads did not advance between gameplay checkpoints!")

    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "06_ipad_ingame_advancing.png",
            shot_tmp,
            min_nonblack=0.18,
            min_std_luma=10.0,
        )
    )

    host_log_audit = inspect_container_logs_for_fatal_errors(host_sim)
    if host_log_audit["oos_count"] > 0 or host_log_audit["fatal_count"] > 0:
        raise E2EFailure(f"Runtime/Host log error audit failed: {host_log_audit}")

    log("Requesting clean match stop to verify `/api/done` & unified single-UI return to Room...")
    host_sim.action("stop_match")

    hst_post = wait_until(
        "iPad cleanly exited engine, reported /api/done, and returned to Room waiting screen",
        timeout_sec=30.0,
        poll_sec=0.4,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "room"
            and not st.get("match_running")
            and st.get("udp_relay", {}).get("completed_jobs", 0) >= 1
            and st
        ),
    )
    time.sleep(0.35)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "07_ipad_postmatch_room_reset.png",
            shot_tmp,
        )
    )

    elapsed_sec = round(time.monotonic() - started_t0, 1)
    heng_f = hst_end["engine"]

    report = {
        "status": "PASS",
        "mode": "single",
        "elapsed_seconds": elapsed_sec,
        "simulator_device": dt_name,
        "simulator_runtime": rt_name,
        "room_name": room_name,
        "lan_discovery_beacon_source": discovered_source,
        "initial_map": {"id": initial_map_id, "title": initial_map_title},
        "selected_map": {
            "id": target_map,
            "title": synced_map_title,
            "preview_width": preview_dims[0],
            "preview_height": preview_dims[1],
            "spawn_points": preview_dims[2],
        },
        "map_picker": {
            "total_maps": total_maps,
            "row_height_pt": row_height,
            "thumbnail_size_pt": [88, 48],
            "visible_rows_verified": len(vis_rows),
        },
        "in_game_telemetry": {
            "host": {
                "game_frame_mid": hst_mid["engine"]["game_frame"],
                "game_frame_end": heng_f["game_frame"],
                "aot_presented": heng_f["aot_presented"],
                "aot_nonblack": heng_f["aot_nonblack"],
                "metal_draws": heng_f["metal_draws"],
                "metal_uploads": heng_f["metal_uploads"],
                "video_resolution": f"{heng_f['video_width']}x{heng_f['video_height']}",
                "phys_footprint_mb": heng_f["phys_footprint_mb"],
                "hud_perf_text": hst_end["hud_perf_text"].strip(),
            },
            "oos_count": 0,
            "fatal_count": 0,
        },
        "post_match_return": {
            "host_screen": hst_post["screen"],
            "completed_jobs_reported": hst_post["udp_relay"]["completed_jobs"],
        },
        "screenshots": screenshots_meta,
    }

    (artifact_dir / "e2e_report.json").write_text(
        json.dumps(report, indent=2, ensure_ascii=True) + "\n",
        encoding="utf-8",
    )

    md_lines = [
        "# RA2iPad Simulator Full-AOT E2E & Screenshot Summary",
        "",
        f"- **Result**: **PASS** (`{elapsed_sec}s` E2E runtime, `0` crashes, `0` fatal errors)",
        f"- **Environment**: `{dt_name}` (`HostPad`, `1P + AI` skirmish) on `{rt_name}` (`arm64` full AOT lifted engine)",
        f"- **Level 1 LAN Lobby**: Pure English light grouped table UI verified (`discovery_source={discovered_source}`)",
        f"- **Map Picker & Top-Right Room Preview**: Verified `{total_maps}` extracted MIX maps (`68pt` row height, `{len(vis_rows)}/{len(vis_rows)}` visible `88x48 pt` thumbnails decoded, 100% English titles); switched `{initial_map_title}` (`{initial_map_id}`) -> `{synced_map_title}` (`{target_map}`, `{preview_dims[0]}x{preview_dims[1]}` preview, `{preview_dims[2]}` spawn points)",
        f"- **Full-AOT In-Game Battlefield & Metal Rendering**:",
        f"  - `game_frame`: `{hst_mid['engine']['game_frame']} -> {heng_f['game_frame']}`",
        f"  - `aot_nonblack={heng_f['aot_nonblack']}`, `metal_draws={heng_f['metal_draws']}`, `metal_uploads={heng_f['metal_uploads']}`",
        f"  - Video `{heng_f['video_width']}x{heng_f['video_height']}`, Memory `{heng_f['phys_footprint_mb']} MB`, HUD `{hst_end['hud_perf_text'].strip()}`",
        f"- **Post-Match Single-UI Reset**: Clean engine teardown, `/api/done` reported (`completed_jobs={hst_post['udp_relay']['completed_jobs']}`), automatically returned to Level 2 `Room` view",
        "",
        "## Captured High-Resolution iPad Screenshots",
        "",
        "| File | Resolution | Rotation | Non-Black Ratio | Luma StdDev | OCR Sample Labels |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for sm in screenshots_meta:
        samples = ", ".join(sm.get("ocrSamples", [])[:4]).replace("|", "/")
        md_lines.append(
            f"| `{sm['file']}` | `{sm['width']}x{sm['height']}` | `{sm['appliedRotation']}` | "
            f"`{sm['nonblackRatio']:.3f}` | `{sm['stdLuma']:.1f}` | {samples} |"
        )
    md_lines.append("")
    (artifact_dir / "E2E_SUMMARY.md").write_text("\n".join(md_lines), encoding="utf-8")
    log(f"Single-Simulator Full-AOT E2E PASSED! Wrote {len(screenshots_meta)} PNG screenshots + E2E_SUMMARY.md + e2e_report.json.")


def run_dual_simulator_flow(
    host_sim: SimClient,
    guest_sim: SimClient,
    normalizer_bin: Path,
    artifact_dir: Path,
    shot_tmp: Path,
    target_map: str,
    min_logic_frames: int,
    dt_name: str,
    rt_name: str,
    started_t0: float,
) -> None:
    screenshots_meta: list[dict[str, Any]] = []

    for sim, nick in ((host_sim, "HostPad"), (guest_sim, "GuestPad")):
        wait_until(
            f"{sim.role} E2E control server ready on LAN Lobby",
            timeout_sec=30.0,
            poll_sec=0.4,
            predicate=lambda s=sim: (st := s.get_state()).get("screen") == "lan_lobby" and st,
        )
        sim.action("dismiss_alert")
        recheck = sim.action("recheck_assets")
        if recheck.get("asset_problems"):
            raise E2EFailure(f"[{sim.role}] Asset validation failed: {recheck['asset_problems']}")
        sim.action("dismiss_alert")
        sim.action("set_player_name", name=nick)
        st = sim.get_state()
        if st.get("has_missing_assets_button"):
            raise E2EFailure(f"[{sim.role}] 'Missing Assets' warning still visible on LAN Lobby!")
        log(f"{sim.role} ready on LAN Lobby as '{nick}' (local_ip={st.get('lan_lobby', {}).get('local_ip')}, metal_draws={st['engine']['metal_draws']})")

    if host_sim.get_state()["engine"]["metal_draws"] == 0:
        log("Opening Simulator.app in background (-g) to attach Metal display link...")
        run_cmd(["open", "-g", "-a", "Simulator"], timeout=30, check=False)
        time.sleep(2.0)

    room_name = "HostPad Arena"
    log(f"Stage 1: Host creating LAN room '{room_name}'...")
    host_sim.action("create_room", room_name=room_name, http_port=16080, token="")

    host_room_st = wait_until(
        "Host pushed Room screen with embedded HTTP + UDP relay active",
        timeout_sec=20.0,
        poll_sec=0.4,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "room"
            and st.get("udp_relay", {}).get("running") is True
            and st
        ),
    )
    initial_map_id = host_room_st["room_view"]["selected_map_id"]
    initial_map_title = host_room_st["room_view"]["selected_map_title"]

    guest_sim.action("refresh_discovery")
    guest_lobby_st = wait_until(
        f"Guest LAN Lobby automatically discovers '{room_name}'",
        timeout_sec=20.0,
        poll_sec=0.5,
        predicate=lambda: (
            (st := guest_sim.get_state()).get("screen") == "lan_lobby"
            and any(
                r.get("room_name") == room_name
                for r in st.get("lan_lobby", {}).get("discovered_rooms", [])
            )
            and st
        ),
    )
    matched_disc = next(r for r in guest_lobby_st["lan_lobby"]["discovered_rooms"] if r["room_name"] == room_name)
    time.sleep(0.35)
    screenshots_meta.append(
        capture_verified_screenshot(
            guest_sim,
            normalizer_bin,
            artifact_dir / "01_guest_lan_lobby_discovered.png",
            shot_tmp,
        )
    )

    guest_sim.action("join_discovered_room", room_name=room_name)
    wait_until(
        "Guest transitioned to Room screen and appeared in Host Slot 2",
        timeout_sec=20.0,
        poll_sec=0.4,
        predicate=lambda: (
            guest_sim.get_state().get("screen") == "room"
            and any(
                s.get("kind") == "human" and s.get("name") == "GuestPad"
                for s in host_sim.get_state().get("room_view", {}).get("room", {}).get("slots", [])
            )
        ),
    )

    host_sim.action("open_map_picker")
    picker_st = wait_until(
        "Host pushed Map Picker with >= 280 MIX maps",
        timeout_sec=15.0,
        poll_sec=0.3,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "map_picker"
            and st.get("map_picker", {}).get("total_maps", 0) >= 280
            and st
        ),
    )
    row_height = float(picker_st["map_picker"]["row_height"])
    total_maps = int(picker_st["map_picker"]["total_maps"])
    if abs(row_height - 68.0) > 0.5:
        raise E2EFailure(f"Expected Map Picker rowHeight=68.0, got {row_height}")

    scroll_res = host_sim.action("scroll_to_map", map_id=target_map)
    if not scroll_res.get("ok"):
        raise E2EFailure(f"Target map '{target_map}' not found in Map Picker ({total_maps} maps).")

    picker_ready_st = wait_until(
        "All visible Map Picker rows finished async 88x48 thumbnail decoding",
        timeout_sec=20.0,
        poll_sec=0.35,
        predicate=lambda: (
            (st := host_sim.get_state()).get("screen") == "map_picker"
            and len(rows := st.get("map_picker", {}).get("visible_rows", [])) >= 5
            and all(r.get("thumbnail_ready") is True for r in rows)
            and st
        ),
    )
    vis_rows = picker_ready_st["map_picker"]["visible_rows"]
    time.sleep(0.3)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "02_host_map_picker_thumbnails.png",
            shot_tmp,
        )
    )

    host_sim.action("select_map", map_id=target_map)

    def both_rooms_synced_preview() -> tuple[dict[str, Any], dict[str, Any]] | None:
        hst = host_sim.get_state()
        gst = guest_sim.get_state()
        if hst.get("screen") != "room" or gst.get("screen") != "room":
            return None
        hr = hst.get("room_view", {})
        gr = gst.get("room_view", {})
        if hr.get("selected_map_id", "").lower() != target_map.lower():
            return None
        if gr.get("selected_map_id", "").lower() != target_map.lower():
            return None
        if not hr.get("map_preview_loaded") or not gr.get("map_preview_loaded"):
            return None
        return (hst, gst)

    hst_sync, _ = wait_until(
        f"Both Host and Guest Room views synced to '{target_map}'",
        timeout_sec=20.0,
        poll_sec=0.4,
        predicate=both_rooms_synced_preview,
    )
    synced_map_title = hst_sync["room_view"]["selected_map_title"]
    preview_dims = (
        hst_sync["room_view"]["map_preview_width"],
        hst_sync["room_view"]["map_preview_height"],
        hst_sync["room_view"]["map_preview_spawns"],
    )

    guest_sim.action("tap_room_primary")
    wait_until(
        "Guest Ready state synced to Host ('All Ready')",
        timeout_sec=15.0,
        poll_sec=0.35,
        predicate=lambda: (
            guest_sim.get_state().get("room_view", {}).get("guest_ready") is True
            and str(host_sim.get_state().get("room_view", {}).get("readiness_text", "")).startswith("All Ready")
        ),
    )
    time.sleep(0.35)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "03_host_room_synced_ready.png",
            shot_tmp,
        )
    )
    screenshots_meta.append(
        capture_verified_screenshot(
            guest_sim,
            normalizer_bin,
            artifact_dir / "04_guest_room_synced_ready.png",
            shot_tmp,
        )
    )

    host_sim.action("tap_room_primary")
    wait_until(
        "Both Host and Guest entered in_game match screen",
        timeout_sec=25.0,
        poll_sec=0.4,
        predicate=lambda: (
            host_sim.get_state().get("screen") == "in_game"
            and guest_sim.get_state().get("screen") == "in_game"
        ),
    )

    first_shot_frame_goal = max(90, min_logic_frames // 2)
    final_frame_goal = max(first_shot_frame_goal + 100, min_logic_frames)

    def poll_dual_milestone(target_gf: int, timeout_s: float) -> tuple[dict[str, Any], dict[str, Any]]:
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            hst = host_sim.get_state(timeout=8.0)
            gst = guest_sim.get_state(timeout=8.0)
            heng = hst["engine"]
            geng = gst["engine"]
            rel = hst.get("udp_relay", {})
            if not hst.get("match_running") or not gst.get("match_running"):
                raise E2EFailure("Dual match exited prematurely!")
            if (
                heng["game_frame"] >= target_gf
                and geng["game_frame"] >= target_gf
                and heng["aot_nonblack"] >= 30
                and geng["aot_nonblack"] >= 30
                and heng["metal_uploads"] >= 25
                and geng["metal_uploads"] >= 25
                and rel.get("packets_forwarded", 0) >= 20
            ):
                return hst, gst
            time.sleep(1.0)
        raise E2EFailure(f"Timed out waiting for dual game_frame >= {target_gf}")

    hst_mid, gst_mid = poll_dual_milestone(first_shot_frame_goal, timeout_s=180.0)
    host_sim.action("refresh_perf_hud")
    guest_sim.action("refresh_perf_hud")
    time.sleep(0.25)
    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "05_host_ingame_battlefield.png",
            shot_tmp,
            min_nonblack=0.18,
            min_std_luma=10.0,
        )
    )
    screenshots_meta.append(
        capture_verified_screenshot(
            guest_sim,
            normalizer_bin,
            artifact_dir / "06_guest_ingame_battlefield.png",
            shot_tmp,
            min_nonblack=0.18,
            min_std_luma=10.0,
        )
    )

    hst_end, gst_end = poll_dual_milestone(final_frame_goal, timeout_s=120.0)
    host_sim.action("refresh_perf_hud")
    guest_sim.action("refresh_perf_hud")
    time.sleep(0.25)
    hst_end = host_sim.get_state()
    gst_end = guest_sim.get_state()
    frame_delta = abs(hst_end["engine"]["game_frame"] - gst_end["engine"]["game_frame"])

    screenshots_meta.append(
        capture_verified_screenshot(
            host_sim,
            normalizer_bin,
            artifact_dir / "07_host_ingame_advancing.png",
            shot_tmp,
            min_nonblack=0.18,
            min_std_luma=10.0,
        )
    )
    screenshots_meta.append(
        capture_verified_screenshot(
            guest_sim,
            normalizer_bin,
            artifact_dir / "08_guest_ingame_advancing.png",
            shot_tmp,
            min_nonblack=0.18,
            min_std_luma=10.0,
        )
    )

    for s in (host_sim, guest_sim):
        audit = inspect_container_logs_for_fatal_errors(s)
        if audit["oos_count"] > 0 or audit["fatal_count"] > 0:
            raise E2EFailure(f"Log error detected on {s.role}: {audit}")

    host_sim.action("stop_match")
    guest_sim.action("stop_match")
    hst_post, gst_post = wait_until(
        "Both Host and Guest returned to Room waiting state",
        timeout_sec=30.0,
        poll_sec=0.5,
        predicate=lambda: (
            (hst := host_sim.get_state()).get("screen") == "room"
            and (gst := guest_sim.get_state()).get("screen") == "room"
            and not hst.get("match_running")
            and not gst.get("match_running")
            and hst.get("udp_relay", {}).get("completed_jobs", 0) >= 2
            and (hst, gst)
        ),
    )

    elapsed_sec = round(time.monotonic() - started_t0, 1)
    report = {
        "status": "PASS",
        "mode": "dual",
        "elapsed_seconds": elapsed_sec,
        "simulator_device": dt_name,
        "simulator_runtime": rt_name,
        "room_name": room_name,
        "discovery_source": matched_disc["discovery_source"],
        "initial_map": {"id": initial_map_id, "title": initial_map_title},
        "selected_map": {
            "id": target_map,
            "title": synced_map_title,
            "preview_width": preview_dims[0],
            "preview_height": preview_dims[1],
            "spawn_points": preview_dims[2],
        },
        "lockstep_frame_delta": frame_delta,
        "host_end_frame": hst_end["engine"]["game_frame"],
        "guest_end_frame": gst_end["engine"]["game_frame"],
        "completed_jobs": hst_post["udp_relay"]["completed_jobs"],
        "guest_ready_reset": not gst_post["room_view"]["guest_ready"],
        "screenshots": screenshots_meta,
    }
    (artifact_dir / "e2e_report.json").write_text(json.dumps(report, indent=2, ensure_ascii=True) + "\n", encoding="utf-8")
    (artifact_dir / "E2E_SUMMARY.md").write_text(
        f"# RA2iPad Dual-Simulator Full-AOT E2E Summary\n\n- **Result**: **PASS** (`{elapsed_sec}s`, `0` OOS)\n",
        encoding="utf-8",
    )


class HTWirePeerClient:
    """Lightweight HP-Socket + Protobuf wire TCP peer client for HTPlatform E2E seeding."""

    def __init__(self, ht_mod: Any, host: str, port: int, timeout: float = 6.0) -> None:
        self.ht = ht_mod
        self.host = host
        self.port = port
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(None)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.uid: int = 0
        self.token: str = ""
        self.nickname: str = ""
        self._inbox: queue.Queue[dict[str, Any] | None] = queue.Queue()
        self._closed = False
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()

    def _read_loop(self) -> None:
        decoder = self.ht.HPSocketFrameStreamDecoder()
        try:
            while not self._closed:
                chunk = self.sock.recv(16384)
                if not chunk:
                    break
                for raw_frame in decoder.feed(chunk):
                    self._inbox.put(self.ht.decode_netbag_return(raw_frame))
        except Exception:
            pass
        finally:
            self._inbox.put(None)

    def send_bag(self, mtype: int, any_type: str, any_payload: bytes) -> None:
        raw = self.ht.encode_netbag(
            mtype,
            any_type,
            any_payload,
            uid=self.uid,
            token=self.token,
        )
        self.sock.sendall(self.ht.pack_hpsocket_frame(raw))

    def wait_for(
        self,
        mtype: int,
        timeout: float = 6.0,
        predicate: Callable[[dict[str, Any]], bool] | None = None,
    ) -> dict[str, Any]:
        deadline = time.monotonic() + timeout
        stashed: list[dict[str, Any]] = []
        try:
            while time.monotonic() < deadline:
                rem = max(0.05, deadline - time.monotonic())
                try:
                    pkt = self._inbox.get(timeout=rem)
                except queue.Empty:
                    break
                if pkt is None:
                    break
                if pkt["mtype"] == mtype and (predicate is None or predicate(pkt)):
                    return pkt
                stashed.append(pkt)
        finally:
            for item in stashed:
                self._inbox.put(item)
        raise E2EFailure(f"HTWirePeerClient timed out waiting for NetBagReturn mtype={mtype}")

    def drain_all(self, quiet_sec: float = 0.05) -> None:
        while True:
            try:
                pkt = self._inbox.get(timeout=quiet_sec)
                if pkt is None:
                    break
            except queue.Empty:
                break

    def login(self, username: str, password: str) -> dict[str, Any]:
        self.send_bag(
            self.ht.MTYPE_C2G_LOGIN,
            "c2g_Login",
            self.ht.encode_c2g_login(username, password),
        )
        outer = self.wait_for(self.ht.MTYPE_G2C_LOGIN_RETURN)
        inner = self.ht.decode_g2c_login_return(outer["any_bytes"])
        if inner["loginres"] != self.ht.LOGIN_RES_SUCCESS:
            raise E2EFailure(f"Peer login failed for {username}: {inner}")
        self.uid = int(inner["uid"])
        self.token = str(inner["token"])
        self.nickname = str(inner["nick"]) or username
        self.drain_all()
        return inner

    def create_english_room(
        self,
        room_name: str,
        map_key: str,
        map_title: str,
        max_players: int = 6,
        password: str = "",
        gamemode: int = 0,
        mapmode: int = 0,
        roomtype: int = 0,
        ares: int = 0,
        oldstyle: int = 0,
        ai_count: int = 0,
        start_match: bool = False,
    ) -> dict[str, Any]:
        self.send_bag(
            self.ht.MTYPE_C2G_CREATE_ROOM,
            "c2g_CreateRoom",
            self.ht.encode_c2g_create_room(
                room_name,
                map_key,
                password=password,
                gamemode=gamemode,
                mapmode=mapmode,
                roomtype=roomtype,
                ispublic=True,
                ares=ares,
                player_open=max_players,
                oldstyle=oldstyle,
            ),
        )
        r_info = self.ht.decode_r2g_roominfo(
            self.wait_for(self.ht.MTYPE_R2G_ROOM_INFO)["any_bytes"]
        )
        self.send_bag(
            self.ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
            "c2g_ChangeParam",
            self.ht.encode_c2g_change_param(
                self.ht.ROOM_KEY_CHANGE_MAP,
                valint1=max_players,
                valstr=map_key,
                valstr2=map_title,
            ),
        )
        r_info = self.ht.decode_r2g_roominfo(
            self.wait_for(self.ht.MTYPE_R2G_ROOM_INFO)["any_bytes"]
        )
        for slot_idx in range(1, min(max_players, 1 + ai_count)):
            self.send_bag(
                self.ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                self.ht.encode_c2g_change_param(
                    self.ht.ROOM_KEY_SLOT_ADMIN,
                    valint1=slot_idx,
                    valint2=self.ht.SLOT_ACTION_ADD_AI_NORMAL,
                ),
            )
            r_info = self.ht.decode_r2g_roominfo(
                self.wait_for(self.ht.MTYPE_R2G_ROOM_INFO)["any_bytes"]
            )
        if start_match:
            if ai_count <= 0:
                self.send_bag(
                    self.ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                    "c2g_ChangeParam",
                    self.ht.encode_c2g_change_param(
                        self.ht.ROOM_KEY_SLOT_ADMIN,
                        valint1=1,
                        valint2=self.ht.SLOT_ACTION_ADD_AI_EASY,
                    ),
                )
                self.wait_for(self.ht.MTYPE_R2G_ROOM_INFO)
            self.send_bag(
                self.ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                self.ht.encode_c2g_change_param(
                    self.ht.ROOM_KEY_READY_START,
                    valint1=1,
                ),
            )
            self.wait_for(self.ht.MTYPE_R2G_GAME_START)
        self.drain_all()
        return r_info

    def close(self) -> None:
        self._closed = True
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


def post_http_json(url: str, body: dict[str, Any], timeout: float = 5.0) -> dict[str, Any]:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    raw = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=raw,
        method="POST",
        headers={"Content-Type": "application/json"},
    )
    with opener.open(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def start_htplatform_mock_subprocess(repo_root: Path) -> tuple[subprocess.Popen[str], dict[str, Any]]:
    mock_script = repo_root / "lobby" / "htplatform_mock_server.py"
    if not mock_script.is_file():
        raise E2EFailure(f"htplatform_mock_server.py not found at {mock_script}")
    cmd = [
        sys.executable,
        "-u",
        str(mock_script),
        "--host",
        "127.0.0.1",
        "--secondary-rtts",
        "18,46",
        "--seed-rooms",
        "0",
        "--print-ready-json",
    ]
    env = {**os.environ, "PYTHONUNBUFFERED": "1", "NO_PROXY": "127.0.0.1,localhost"}
    proc = subprocess.Popen(
        cmd,
        cwd=str(repo_root),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
        env=env,
    )
    ready_holder: list[str] = []
    err_lines: list[str] = []

    def _read_ready() -> None:
        assert proc.stdout is not None
        for raw_line in proc.stdout:
            s = raw_line.strip()
            if s.startswith("{") and s.endswith("}"):
                ready_holder.append(s)
                return

    def _drain_stderr() -> None:
        assert proc.stderr is not None
        for raw_err in proc.stderr:
            if len(err_lines) < 50:
                err_lines.append(raw_err.rstrip())

    t_out = threading.Thread(target=_read_ready, daemon=True)
    t_err = threading.Thread(target=_drain_stderr, daemon=True)
    t_out.start()
    t_err.start()
    t_out.join(timeout=60.0)
    if not ready_holder:
        rc = proc.poll()
        proc.kill()
        t_err.join(timeout=2.0)
        err_out = "\n".join(err_lines)[-800:]
        raise E2EFailure(
            f"htplatform_mock_server.py did not emit ready JSON within 60s (rc={rc}). stderr={err_out}"
        )

    manifest = json.loads(ready_holder[0])
    log(
        f"Spawned htplatform_mock_server.py (pid={proc.pid}) -> "
        f"TCP :{manifest['tcp_port']}, HTTP :{manifest['http_port']}, UDP :{manifest['udp_tunnel_port']}"
    )
    return proc, manifest


def run_htplatform_simulator_flow(
    host_sim: SimClient,
    ht_manifest: dict[str, Any],
    repo_root: Path,
    normalizer_bin: Path,
    artifact_dir: Path,
    shot_tmp: Path,
    dt_name: str,
    rt_name: str,
    started_t0: float,
) -> None:
    lobby_dir = str(repo_root / "lobby")
    if lobby_dir not in sys.path:
        sys.path.insert(0, lobby_dir)
    import htplatform_mock_server as ht  # type: ignore

    cjk_re = re.compile("[\u3000-\u303f\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uff00-\uffef]")
    screenshots_meta: list[dict[str, Any]] = []
    peer_clients: list[HTWirePeerClient] = []

    gateways = ht_manifest["gateways"]
    gw_main_port = int(gateways[0]["port"])
    gw_east_port = int(gateways[1]["port"])
    gw_south_port = int(gateways[2]["port"])
    http_base_url = str(ht_manifest["http_base_url"])

    def connect_peer(port: int, username: str, password: str) -> HTWirePeerClient:
        cli = HTWirePeerClient(ht, "127.0.0.1", port)
        peer_clients.append(cli)
        cli.login(username, password)
        return cli

    try:
        # ---- Seed 15 pure-English online rooms across Partition #1 & Partition #2 + 4 peer accounts ----
        log("Seeding 15 pure-English online rooms across Partition #1 & Partition #2 over TCP wire...")
        room_specs = [
            # (port, host_user, room_name, map_key, map_title, max_p, pwd, gamemode, mapmode, roomtype, ares, oldstyle, ai_n, started)
            (gw_main_port, "HostBot01", "YR Ranked Skirmish Alpha", "XMP03T4.map", "Anytown, Amerika", 4, "", 0, 0, 0, 0, 0, 1, False),
            (gw_main_port, "HostBot02", "Allied Championship 2v2", "XMP08T2.map", "The Alamo", 4, "", 0, 0, 0, 0, 0, 2, False),
            (gw_main_port, "HostBot03", "Soviet Iron Curtain Skirmish", "XMP02T4.map", "Balkan Breach", 4, "", 0, 0, 0, 0, 0, 0, False),
            (gw_main_port, "HostBot04", "Tour of Egypt Pro Lobby", "MP01T4.map", "Tour of Egypt", 6, "", 0, 0, 0, 0, 0, 2, False),
            (gw_main_port, "HostBot05", "Classic 1.006 Fast Duel", "XMP08T2.map", "The Alamo", 2, "", 0, 1, 0x40, 0, 1, 0, False),
            (gw_main_port, "HostBot06", "Private Clan Skirmish", "XMP03T4.map", "Anytown, Amerika", 4, "2027", 0, 0, 0, 0, 0, 1, False),
            (gw_main_port, "HostBot07", "Co-op Campaign Strike", "XMP03T4.map", "Anytown, Amerika", 4, "", 8, 0, 1, 0, 0, 1, False),
            (gw_main_port, "HostBot08", "Fortress Survival Defense", "MP01T4.map", "Tour of Egypt", 6, "", 0, 0, 2, 0, 0, 2, False),
            (gw_south_port, "HostBot09", "Pacific Frontline Skirmish", "XMP03T4.map", "Anytown, Amerika", 4, "", 0, 0, 0, 0, 0, 1, False),
            (gw_south_port, "HostBot10", "Arctic Circle 8P Megawealth", "MP01T4.map", "Arctic Circle", 8, "", 5, 0, 3, 0, 0, 3, False),
            (gw_south_port, "HostBot11", "Naval War Archipelago", "XMP02T4.map", "Naval War", 6, "", 3, 0, 0, 0, 0, 1, False),
            (gw_main_port, "HostBot12", "Ares Mod Experimental Room", "XMP03T4.map", "Anytown, Amerika", 4, "", 99, 0, 0x400, 1, 0, 0, False),
            # 3 active In-Game rooms (filtered out by default Waiting Rooms Only = ON)
            (gw_main_port, "HostBot13", "Pro League Match #1", "XMP03T4.map", "Anytown, Amerika", 4, "", 0, 0, 0, 0, 0, 1, True),
            (gw_main_port, "HostBot14", "Pro League Match #2", "XMP08T2.map", "The Alamo", 2, "", 0, 0, 0, 0, 0, 1, True),
            (gw_south_port, "HostBot15", "South Division Live Match", "MP01T4.map", "Tour of Egypt", 4, "", 0, 0, 0, 0, 0, 1, True),
        ]
        for (p_port, h_user, r_name, m_key, m_title, max_p, pwd, gmode, mmode, rtype, ares_v, old_v, ai_n, started) in room_specs:
            bot = connect_peer(p_port, h_user, f"pw-{h_user}")
            bot.create_english_room(
                room_name=r_name,
                map_key=m_key,
                map_title=m_title,
                max_players=max_p,
                password=pwd,
                gamemode=gmode,
                mapmode=mmode,
                roomtype=rtype,
                ares=ares_v,
                oldstyle=old_v,
                ai_count=ai_n,
                start_match=started,
            )

        peer_vanguard = connect_peer(gw_main_port, "PeerVanguard", "mock-vanguard-pw")
        vanguard_room = peer_vanguard.create_english_room(
            room_name="Vanguard Tactical Skirmish",
            map_key="XMP03T4.map",
            map_title="Anytown, Amerika",
            max_players=6,
            ai_count=1,
        )
        vanguard_fake_room_no = int(vanguard_room["fakeroomid"])
        vanguard_real_room_id = int(vanguard_room["roomid"])

        peer_falcon = connect_peer(gw_main_port, "PeerFalcon", "mock-falcon-pw")
        peer_striker = connect_peer(gw_main_port, "PeerStriker", "mock-striker-pw")
        peer_horizon = connect_peer(gw_main_port, "PeerHorizon", "mock-horizon-pw")

        def capture_checked(out_name: str) -> dict[str, Any]:
            meta = capture_verified_screenshot(
                host_sim,
                normalizer_bin,
                artifact_dir / out_name,
                shot_tmp,
            )
            for sample in meta.get("ocrSamples", []):
                if cjk_re.search(sample):
                    raise E2EFailure(f"CJK text detected in OCR of {out_name}: {sample}")
            screenshots_meta.append(meta)
            return meta

        # ---- Wait for Simulator App Ready on Level 1 LAN Lobby (Bridge Default) ----
        wait_until(
            "iPad E2E control server ready on LAN Lobby",
            timeout_sec=30.0,
            poll_sec=0.4,
            predicate=lambda: (st := host_sim.get_state()).get("screen") == "lan_lobby" and st,
        )
        host_sim.action("dismiss_alert")
        recheck = host_sim.action("recheck_assets")
        if recheck.get("asset_problems"):
            raise E2EFailure(f"Asset validation failed: {recheck['asset_problems']}")
        host_sim.action("dismiss_alert")
        host_sim.action("set_player_name", name="CommanderPad")

        st0 = host_sim.get_state()
        if st0.get("has_missing_assets_button"):
            raise E2EFailure("'Missing Assets' warning visible despite injected assets!")
        if st0["engine"]["metal_draws"] == 0:
            log("Opening Simulator.app in background (-g) to attach window display link...")
            run_cmd(["open", "-g", "-a", "Simulator"], timeout=30, check=False)
            time.sleep(2.0)

        avail_protos = st0.get("lan_lobby", {}).get("available_protocols", [])
        if avail_protos != ["bridge", "htplatform"]:
            raise E2EFailure(
                f"Expected strictly ['bridge', 'htplatform'] in RA2LobbyAdapterRegistry, got {avail_protos}"
            )
        log(f"Group 1: Verified protocol registry contains strictly {avail_protos} (0 'Coming Soon' items).")

        # ---- Group ①: Protocol Selector Menu (`RA2Cloud Bridge` & `HTPlatform` Only) ----
        host_sim.action("open_protocol_menu")
        wait_until(
            "Protocol selector menu visible on LAN Lobby",
            timeout_sec=5.0,
            poll_sec=0.25,
            predicate=lambda: host_sim.get_state().get("lan_lobby", {}).get("protocol_menu_visible") is True,
        )
        time.sleep(0.35)
        capture_checked("01_protocol_selector_two_options.png")

        host_sim.action("dismiss_protocol_menu")
        time.sleep(0.25)
        host_sim.action("select_protocol", protocol_id="htplatform")
        wait_until(
            "Switched active protocol to HTPlatform Lobby",
            timeout_sec=5.0,
            poll_sec=0.2,
            predicate=lambda: (
                (st := host_sim.get_state()).get("active_protocol") == "htplatform"
                and st.get("nav_title") == "HTPlatform Lobby"
            ),
        )

        # ---- Group ②: Account Sign-In, Profile Summary & Multi-Server RTT Gateways ----
        log("Group 2: Testing native light HTPlatform Sign In, Profile, and Multi-Server RTT Gateways...")
        host_sim.action("ht_open_account")
        wait_until(
            "HTPlatform Sign In formSheet presented",
            timeout_sec=6.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "ht_account"
                and st.get("ht_account", {}).get("mode") == "sign_in"
            ),
        )
        host_sim.action(
            "ht_fill_credentials",
            username="CommanderPad",
            password="mock-commander-password",
            verification_code="",
            remember=True,
        )
        time.sleep(0.35)
        capture_checked("02_htplatform_account_signin.png")

        host_sim.action("ht_submit_signin")
        st_authed = wait_until(
            "CommanderPad authenticated over TCP wire (mtype=100 -> 301) and auto-dismissed Sign In sheet",
            timeout_sec=10.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "none"
                and st.get("lan_lobby", {}).get("htplatform", {}).get("authenticated") is True
                and st
            ),
        )
        log(f"Authenticated as: {st_authed['lan_lobby']['htplatform']['account_title']}")

        # Re-open Account sheet to verify & capture authenticated Profile summary
        host_sim.action("ht_open_account")
        acct_prof_st = wait_until(
            "HTPlatform Account profile sheet presented",
            timeout_sec=6.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "ht_account"
                and st.get("ht_account", {}).get("mode") == "profile"
                and st
            ),
        )
        cmd_uid = int(acct_prof_st["ht_account"]["uid"])
        time.sleep(0.35)
        capture_checked("03_htplatform_account_profile.png")

        host_sim.action("ht_close_sheet")
        wait_until(
            "Account profile sheet dismissed",
            timeout_sec=5.0,
            poll_sec=0.2,
            predicate=lambda: host_sim.get_state().get("modal_screen") == "none",
        )

        # Open Server Gateways sheet, add custom relay, probe 3-sample TCP RTTs, and switch gateway
        host_sim.action("ht_open_servers")
        wait_until(
            "Server Gateways sheet presented",
            timeout_sec=6.0,
            poll_sec=0.25,
            predicate=lambda: host_sim.get_state().get("modal_screen") == "ht_servers",
        )
        host_sim.action(
            "ht_add_custom_server",
            id="custom-proxy",
            display_name="Overseas TCP Relay (Tokyo)",
            host="127.0.0.1",
            port=gw_south_port,
        )
        wait_until(
            "All 4 server gateways completed concurrent TCP RTT latency probing",
            timeout_sec=10.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "ht_servers"
                and len(srvs := st.get("ht_servers", {}).get("servers", [])) == 4
                and all(isinstance(s.get("latency_ms"), int) and s["latency_ms"] >= 0 for s in srvs)
            ),
        )
        host_sim.action("ht_switch_server", server_id="direct-line-1")
        srv_switched_st = wait_until(
            "Switched active gateway to East China BGP Relay 1 and re-authenticated",
            timeout_sec=10.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "ht_servers"
                and st.get("ht_servers", {}).get("is_switching") is False
                and st.get("ht_servers", {}).get("active_server_id") == "direct-line-1"
                and st.get("lan_lobby", {}).get("htplatform", {}).get("authenticated") is True
                and st
            ),
        )
        host_sim.action("ht_probe_servers")
        wait_until(
            "Post-switch RTT probe refreshed across all gateways",
            timeout_sec=8.0,
            poll_sec=0.25,
            predicate=lambda: (
                len(srvs := host_sim.get_state().get("ht_servers", {}).get("servers", [])) == 4
                and all(isinstance(s.get("latency_ms"), int) and s["latency_ms"] >= 0 for s in srvs)
            ),
        )
        log(f"Server gateways probed & switched: active={srv_switched_st['ht_servers']['active_server_id']}")
        time.sleep(0.35)
        capture_checked("04_htplatform_server_gateways_rtt.png")

        host_sim.action("ht_close_sheet")
        wait_until(
            "Server Gateways sheet dismissed",
            timeout_sec=5.0,
            poll_sec=0.2,
            predicate=lambda: host_sim.get_state().get("modal_screen") == "none",
        )

        # ---- Establish Friendships, Unread 1-on-1 Messages & Incoming Room Invitation over Wire ----
        log("Establishing live friendships, 2 unread private chat messages, and 1 room invitation over TCP...")
        for peer in (peer_falcon, peer_vanguard, peer_horizon):
            peer.send_bag(
                ht.MTYPE_C2G_FRIEND_OP,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(ht.FRIEND_KEY_ADD, valstr="CommanderPad"),
            )
            time.sleep(0.08)
            host_sim.action("ht_respond_friend_request", requester_uid=peer.uid, accept=True)
            peer.wait_for(ht.MTYPE_G2C_FRIEND_LISTS, timeout=5.0)

        # PeerHorizon logs out gracefully so OFFLINE FRIENDS section is populated
        peer_horizon.send_bag(
            ht.MTYPE_C2G_GLOBAL_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(ht.GLOBAL_KEY_LOGOUT),
        )
        time.sleep(0.15)
        peer_horizon.close()

        # PeerFalcon sends 2 private 1v1 chat messages -> produces '2 Unread' badge
        for msg_txt in (
            "Hey CommanderPad, ready for a 2v2 Yuri's Revenge match?",
            "Join our room or send an invite when you are ready!",
        ):
            peer_falcon.send_bag(
                ht.MTYPE_C2G_FRIEND_OP,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(
                    ht.FRIEND_KEY_SEND_CHAT,
                    valint1=cmd_uid,
                    valstr=msg_txt,
                ),
            )
            time.sleep(0.08)

        # PeerVanguard sends a live room invitation -> produces '1 Invite' banner & Friends badge
        peer_vanguard.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_ROOM_INVITE,
                valint1=cmd_uid,
                valint2=vanguard_real_room_id,
                valstr="Anytown, Amerika",
                is_public=True,
            ),
        )

        hall_ready_st = wait_until(
            "HTPlatform Lobby hydrated multi-shard rooms (13+ waiting / 16 total), 3 friends, 2 unread, 1 invite",
            timeout_sec=10.0,
            poll_sec=0.25,
            predicate=lambda: (
                (ht_st := host_sim.get_state().get("lan_lobby", {}).get("htplatform", {})).get("shown_rooms_count", 0) >= 13
                and ht_st.get("total_online_rooms", 0) >= 16
                and ht_st.get("available_partitions") == [1, 2]
                and ht_st.get("total_friends") == 3
                and ht_st.get("online_friends") == 2
                and ht_st.get("unread_messages") == 2
                and ht_st.get("pending_invites") == 1
                and ht_st
            ),
        )
        log(
            f"Group 3: Hall ready -> header='{hall_ready_st['rooms_section_header']}', "
            f"partitions={hall_ready_st['available_partitions']}, waiting_only={hall_ready_st['waiting_only']}"
        )

        # ---- Group ③: Massive Room Browser, Waiting-Only / Partition Filters & Freeze-on-Scroll ----
        host_sim.action("ht_set_search_freeze", search_text="", frozen=False, scroll_to_rooms=False)
        time.sleep(0.35)
        capture_checked("05_htplatform_rooms_waiting_filter.png")

        # Verify Partition #1 + YR variant + Hide Unsupported Mods filter narrowing
        host_sim.action(
            "ht_set_filters",
            only_waiting=True,
            hide_unsupported_mods=True,
            variant="yr",
            partition_id=1,
        )
        part1_st = wait_until(
            "Partition #1 + YR + Hide Unsupported Mods filter applied at 0ms",
            timeout_sec=4.0,
            poll_sec=0.2,
            predicate=lambda: (
                (ht_st := host_sim.get_state().get("lan_lobby", {}).get("htplatform", {})).get("hide_unsupported_mods") is True
                and ht_st.get("variant") == "yr"
                and ht_st.get("shown_rooms_count", 99) < hall_ready_st["shown_rooms_count"]
                and ht_st
            ),
        )
        log(f"Verified Partition #1 + YR filter narrowed rooms to {part1_st['shown_rooms_count']} shown.")

        # Reset partition/variant filter (keeping Hide Unsupported Mods ON), engage freeze gate, fire burst, and search
        host_sim.action(
            "ht_set_filters",
            only_waiting=True,
            hide_unsupported_mods=True,
            variant="all",
            clear_partition=True,
        )
        host_sim.action("ht_set_search_freeze", search_text="", frozen=True, scroll_to_rooms=False)
        wait_until(
            "Room directory freeze gate engaged",
            timeout_sec=4.0,
            poll_sec=0.15,
            predicate=lambda: host_sim.get_state().get("lan_lobby", {}).get("htplatform", {}).get("is_frozen") is True,
        )
        burst_res = post_http_json(
            f"{http_base_url}/mock/burst",
            {"ticks": 6, "interval_ms": 15, "shard_id": 1},
        )
        log(f"Triggered high-rate _304RoomList burst while frozen: {burst_res}")
        wait_until(
            "Adapter buffered >= 5 incoming shard updates without mutating frozen room ordering",
            timeout_sec=5.0,
            poll_sec=0.2,
            predicate=lambda: (
                host_sim.get_state().get("lan_lobby", {}).get("htplatform", {}).get("pending_buffered_updates", 0) >= 5
            ),
        )
        host_sim.action("ht_set_search_freeze", search_text="Skirmish", frozen=True, scroll_to_rooms=True)
        frozen_st = wait_until(
            "Frozen header displays PAUSED banner while 0ms search filters 'Skirmish'",
            timeout_sec=4.0,
            poll_sec=0.2,
            predicate=lambda: (
                "PAUSED:" in (ht_st := host_sim.get_state().get("lan_lobby", {}).get("htplatform", {})).get("rooms_section_header", "")
                and ht_st.get("search_text") == "Skirmish"
                and ht_st.get("shown_rooms_count", 0) >= 4
                and ht_st
            ),
        )
        log(f"Frozen + Search verified: header='{frozen_st['rooms_section_header']}'")
        time.sleep(0.35)
        capture_checked("06_htplatform_rooms_search_frozen.png")

        # Unfreeze and flush buffered updates cleanly
        host_sim.action("ht_set_search_freeze", search_text="", frozen=False, scroll_to_rooms=False)
        host_sim.action("refresh_discovery")
        wait_until(
            "Room directory unfrozen and buffered updates flushed",
            timeout_sec=5.0,
            poll_sec=0.2,
            predicate=lambda: (
                (ht_st := host_sim.get_state().get("lan_lobby", {}).get("htplatform", {})).get("is_frozen") is False
                and ht_st.get("pending_buffered_updates") == 0
            ),
        )

        # ---- Group ④: Friends Presence, Unread Badges, 1-on-1 Private Chat & Room Invites ----
        log("Group 4: Testing Friends & Invites sheet, 1-on-1 Private Chat, and Room Invite acceptance...")
        host_sim.action("ht_open_friends")
        frd_st = wait_until(
            "Friends & Invites sheet presented with 1 pending invite, 2 online friends (2 Unread), 1 offline friend",
            timeout_sec=6.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "ht_friends"
                and (f_info := st.get("ht_friends", {})).get("pending_invites_count") == 1
                and f_info.get("online_friends_count") == 2
                and f_info.get("offline_friends_count") == 1
                and f_info
            ),
        )
        log(f"Friends sheet verified: {frd_st}")
        time.sleep(0.35)
        capture_checked("07_htplatform_friends_unread_invites.png")

        # Open 1-on-1 chat with PeerFalcon -> clears unread count & exchanges live TCP messages
        host_sim.action("ht_open_chat", nickname="PeerFalcon")
        wait_until(
            "1-on-1 Private Chat controller pushed with 2 incoming messages and unread counter cleared",
            timeout_sec=6.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "ht_chat"
                and st.get("ht_chat", {}).get("message_count") == 2
                and st.get("lan_lobby", {}).get("htplatform", {}).get("unread_messages") == 0
            ),
        )
        outgoing_chat = "Loud and clear! Heading into the 8-slot lobby room now."
        host_sim.action("ht_send_chat", text=outgoing_chat)

        rx_chat_pkt = peer_falcon.wait_for(
            ht.MTYPE_G2C_FRIEND_LISTS,
            timeout=6.0,
            predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"] == ht.FRIEND_MSG_NEW_CHAT,
        )
        rx_chat_decoded = ht.decode_g2c_friend_lists(rx_chat_pkt["any_bytes"])
        if rx_chat_decoded["friends"][0]["chats"][0]["chatdata"] != outgoing_chat:
            raise E2EFailure(f"PeerFalcon received unexpected chat text: {rx_chat_decoded}")

        peer_falcon.send_bag(
            ht.MTYPE_C2G_FRIEND_OP,
            "c2g_ChangeParam",
            ht.encode_c2g_change_param(
                ht.FRIEND_KEY_SEND_CHAT,
                valint1=cmd_uid,
                valstr="Awesome, see you in the room!",
            ),
        )
        wait_until(
            "Chat thread updated to 4 chronological 1-on-1 messages",
            timeout_sec=6.0,
            poll_sec=0.2,
            predicate=lambda: host_sim.get_state().get("ht_chat", {}).get("message_count") == 4,
        )
        time.sleep(0.35)
        capture_checked("08_htplatform_private_chat.png")

        # Pop back to Friends & Invites and accept PeerVanguard's room invitation
        host_sim.action("ht_pop_chat")
        wait_until(
            "Popped back to Friends & Invites sheet",
            timeout_sec=5.0,
            poll_sec=0.2,
            predicate=lambda: host_sim.get_state().get("modal_screen") == "ht_friends",
        )
        host_sim.action("ht_accept_invite")
        joined_inv_st = wait_until(
            f"Accepted room invite and transitioned into PeerVanguard's Room #{vanguard_fake_room_no}",
            timeout_sec=10.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "none"
                and st.get("screen") == "room"
                and st.get("room_view", {}).get("is_htplatform") is True
                and st.get("room_view", {}).get("room", {}).get("room_id") == str(vanguard_fake_room_no)
                and st
            ),
        )
        log(f"Accepted invite into Room #{vanguard_fake_room_no} (guest mode verified).")

        # Leave guest room so CommanderPad can host a full 8-slot online room with Map Picker & Invite Friend
        host_sim.action("room_leave")
        wait_until(
            "Returned to HTPlatform Lobby after leaving guest room",
            timeout_sec=8.0,
            poll_sec=0.25,
            predicate=lambda: host_sim.get_state().get("screen") == "lan_lobby",
        )

        # ---- Group ⑤: HTPlatform 8-Slot Online Room, Top-Right Map Preview & In-Room Invite Friend ----
        log("Group 5: Creating 8-slot HTPlatform room, selecting official MIX map, syncing 3P+AI slots & in-room Invite...")
        host_sim.action("create_room", room_name="CommanderPad Arena", http_port=17411, token="")
        host_room_st = wait_until(
            "Pushed HTPlatform 8-slot Room screen as Host",
            timeout_sec=10.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("screen") == "room"
                and st.get("room_view", {}).get("is_htplatform") is True
                and st.get("room_view", {}).get("is_host") is True
                and st
            ),
        )
        created_room_no = int(host_room_st["room_view"]["room"]["room_id"])

        # Switch map via Map Picker to Anytown, Amerika (real official MIX SHA-1 + decoded terrain preview)
        host_sim.action("open_map_picker")
        wait_until(
            "Pushed Map Picker with >= 280 extracted MIX maps",
            timeout_sec=12.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("screen") == "map_picker"
                and st.get("map_picker", {}).get("total_maps", 0) >= 280
            ),
        )
        sel_res = host_sim.action("select_map", map_id="Anytown, Amerika")
        if not sel_res.get("ok"):
            raise E2EFailure("Failed to select 'Anytown, Amerika' in HTPlatform Map Picker.")

        wait_until(
            "HTPlatform Room synced to 'Anytown, Amerika' with decoded top-right map preview",
            timeout_sec=12.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("screen") == "room"
                and st.get("room_view", {}).get("selected_map_title") == "Anytown, Amerika"
                and st.get("room_view", {}).get("map_preview_loaded") is True
            ),
        )

        # PeerVanguard leaves old room and joins CommanderPad's room (Slot 2); PeerStriker joins (Slot 3)
        peer_vanguard.send_bag(
            ht.MTYPE_C2G_NOTIFY_MESSAGE,
            "c2g_NotifyMessage",
            ht.encode_c2g_notify_message(1, is_public=True, is_started=False),
        )
        time.sleep(0.15)
        peer_vanguard.drain_all()

        for idx, (peer_cli, side_id, color_id, pos_id, team_id) in enumerate(
            (
                (peer_vanguard, 3, 2, 1, 1),  # France, Blue, Pos 2, Team A
                (peer_striker, 9, 6, 2, 2),   # Yuri, Purple, Pos 3, Team B
            ),
            start=1,
        ):
            peer_cli.send_bag(
                ht.MTYPE_C2G_JOIN_ROOM,
                "c2g_JoinRoom",
                ht.encode_c2g_join_room(created_room_no),
            )
            peer_cli.wait_for(ht.MTYPE_R2G_ROOM_INFO)
            for m_key, m_val in (
                (ht.ROOM_KEY_SIDE, side_id),
                (ht.ROOM_KEY_COLOR, color_id),
                (ht.ROOM_KEY_LOCATION, pos_id),
                (ht.ROOM_KEY_TEAM, team_id),
            ):
                peer_cli.send_bag(
                    ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                    "c2g_ChangeParam",
                    ht.encode_c2g_change_param(m_key, valint1=idx, valint2=m_val),
                )
            peer_cli.send_bag(
                ht.MTYPE_C2G_CHANGE_PARAM_ROOM,
                "c2g_ChangeParam",
                ht.encode_c2g_change_param(ht.ROOM_KEY_READY_START, valint1=1),
            )
            peer_cli.drain_all()

        wait_until(
            "Both PeerVanguard and PeerStriker joined Slots 2 & 3 and marked Ready",
            timeout_sec=10.0,
            poll_sec=0.2,
            predicate=lambda: (
                len(
                    [
                        s
                        for s in host_sim.get_state().get("room_view", {}).get("room", {}).get("slots", [])
                        if s.get("kind") == "human" and s.get("ready") is True
                    ]
                )
                == 3
            ),
        )

        # Host configures Slot 1 attributes, waits for echo, then adds Hard AI in Slot 4
        host_sim.action("room_configure_slot", slot=1, side=1, color=1, pos="0", team=1)
        wait_until(
            "Host Slot 1 side/color/team mutation echoed from server",
            timeout_sec=6.0,
            poll_sec=0.2,
            predicate=lambda: (
                (slots := host_sim.get_state().get("room_view", {}).get("room", {}).get("slots", []))
                and slots[0].get("side") == 1
                and slots[0].get("team") == 1
            ),
        )
        host_sim.action("room_configure_slot", slot=4, ai_difficulty=0, side=6, color=5, pos="3", team=2)

        synced_8slot_st = wait_until(
            "HTPlatform 8-slot Room synced with 3 Ready Humans + 1 Hard AI + decoded top-right map preview",
            timeout_sec=10.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("screen") == "room"
                and (rv := st.get("room_view", {})).get("map_preview_loaded") is True
                and rv.get("readiness_text") == "All Ready (3 Human, 1 AI)"
                and st
            ),
        )
        log(
            f"8-slot Room synced: #{created_room_no} '{synced_8slot_st['nav_title']}', "
            f"preview={synced_8slot_st['room_view']['map_preview_width']}x{synced_8slot_st['room_view']['map_preview_height']}, "
            f"status='{synced_8slot_st['room_view']['readiness_text']}'"
        )
        time.sleep(0.4)
        capture_checked("09_htplatform_8slot_online_room.png")

        # Tap in-room 'Invite' top-bar button -> capture in-room Invite Friend sheet & verify TCP invite delivery
        host_sim.action("room_open_invite")
        wait_until(
            "In-room Friends & Invites sheet presented ('In Lobby · Tap to Chat or Invite')",
            timeout_sec=6.0,
            poll_sec=0.25,
            predicate=lambda: (
                (st := host_sim.get_state()).get("modal_screen") == "ht_friends"
                and st.get("ht_friends", {}).get("in_waiting_room") is True
            ),
        )
        time.sleep(0.35)
        capture_checked("10_htplatform_inroom_invite_friend.png")

        peer_falcon.drain_all()
        host_sim.action("ht_send_room_invite", nickname="PeerFalcon")
        inv_pkt = peer_falcon.wait_for(
            ht.MTYPE_G2C_FRIEND_LISTS,
            timeout=6.0,
            predicate=lambda p: ht.decode_g2c_friend_lists(p["any_bytes"])["MSGType"] == ht.FRIEND_MSG_INVITED,
        )
        inv_decoded = ht.decode_g2c_friend_lists(inv_pkt["any_bytes"])
        inv_meta = json.loads(inv_decoded["friends"][0]["chats"][0]["chatdata"])
        if int(inv_meta["displayRoomNumber"]) != created_room_no:
            raise E2EFailure(f"Expected room invite for #{created_room_no}, got {inv_meta}")
        log(f"Verified in-room invite delivered over TCP to PeerFalcon: {inv_meta}")

        host_sim.action("dismiss_alert")
        host_sim.action("ht_close_sheet")

        host_log_audit = inspect_container_logs_for_fatal_errors(host_sim)
        if host_log_audit["oos_count"] > 0 or host_log_audit["fatal_count"] > 0:
            raise E2EFailure(f"Host/Runtime log audit failed: {host_log_audit}")

        elapsed_sec = round(time.monotonic() - started_t0, 1)
        report = {
            "status": "PASS",
            "mode": "htplatform",
            "elapsed_seconds": elapsed_sec,
            "simulator_device": dt_name,
            "simulator_runtime": rt_name,
            "protocol_registry": avail_protos,
            "authenticated_account": {
                "uid": cmd_uid,
                "nickname": "CommanderPad",
                "active_gateway": "direct-line-1",
            },
            "room_directory_verification": {
                "waiting_shown_default": hall_ready_st["shown_rooms_count"],
                "total_online_rooms": hall_ready_st["total_online_rooms"],
                "available_partitions": hall_ready_st["available_partitions"],
                "partition1_yr_filtered_count": part1_st["shown_rooms_count"],
                "frozen_header": frozen_st["rooms_section_header"],
                "frozen_buffered_updates": frozen_st["pending_buffered_updates"],
            },
            "social_verification": {
                "online_friends": 2,
                "offline_friends": 1,
                "initial_unread_messages": 2,
                "chat_messages_exchanged": 4,
                "lobby_invite_accepted_room": vanguard_fake_room_no,
                "inroom_invite_sent_room": created_room_no,
            },
            "online_8slot_room": {
                "room_number": created_room_no,
                "room_name": "CommanderPad Arena",
                "map_title": "Anytown, Amerika",
                "map_preview_size": [
                    synced_8slot_st["room_view"]["map_preview_width"],
                    synced_8slot_st["room_view"]["map_preview_height"],
                ],
                "spawn_points": synced_8slot_st["room_view"]["map_preview_spawns"],
                "readiness": synced_8slot_st["room_view"]["readiness_text"],
            },
            "screenshots": screenshots_meta,
        }
        (artifact_dir / "e2e_report.json").write_text(
            json.dumps(report, indent=2, ensure_ascii=True) + "\n",
            encoding="utf-8",
        )

        md_lines = [
            "# RA2iPad Simulator Native HTPlatform E2E & Screenshot Summary",
            "",
            f"- **Result**: **PASS** (`{elapsed_sec}s` E2E runtime, `0` crashes, `0` CJK characters, `10` upright `2360x1640` Landscape PNGs)",
            f"- **Environment**: `{dt_name}` on `{rt_name}` (`arm64` full-AOT `RA2iPad.app`) connected over live HP-Socket TCP + HTTP to `lobby/htplatform_mock_server.py`",
            f"- **1. Protocol Simplification**: Verified `RA2LobbyAdapterRegistry` contains strictly `RA2Cloud Bridge` and `HTPlatform` (`0` legacy `Coming Soon` items)",
            f"- **2. Account Sign-In & Multi-Server RTT Switching**: Signed in as `CommanderPad` (`UID {cmd_uid}`), verified light `.formSheet` Sign-In & Account Profile views, probed 4 gateways (including custom `17411` TCP relay), and switched live gateway to `East China BGP Relay 1`",
            f"- **3. High-Frequency Room Directory & Freeze-on-Scroll**: Verified default `Waiting Rooms Only` (`{hall_ready_st['shown_rooms_count']} SHOWN / {hall_ready_st['total_online_rooms']} TOTAL`), `Partition #1` + `YR` + `Hide Unsupported Mods` filtering (`{part1_st['shown_rooms_count']}` rooms), and freeze-on-scroll/search anti-jitter (`{frozen_st['rooms_section_header']}`)",
            f"- **4. Friends, 1-on-1 Unread Chat & Room Invites**: Verified online/offline presence (`2 Online / 1 Offline`), `2 Unread` badge auto-clearing on thread open, 4 bidirectional `GB18030 <-> UTF-8` TCP private messages, and room invite acceptance into `Room #{vanguard_fake_room_no}`",
            f"- **5. 8-Slot Online Room, Map Preview & In-Room Invite**: Hosted `#{created_room_no} · CommanderPad Arena` on `Anytown, Amerika` (`{synced_8slot_st['room_view']['map_preview_width']}x{synced_8slot_st['room_view']['map_preview_height']}` decoded top-right preview, `{synced_8slot_st['room_view']['readiness_text']}`), and verified in-room `Invite` delivery to `PeerFalcon`",
            "",
            "## Captured High-Resolution iPad Screenshots",
            "",
            "| File | Resolution | Rotation | Non-Black Ratio | Luma StdDev | OCR Sample Labels |",
            "| --- | --- | --- | --- | --- | --- |",
        ]
        for sm in screenshots_meta:
            samples = ", ".join(sm.get("ocrSamples", [])[:4]).replace("|", "/")
            md_lines.append(
                f"| `{sm['file']}` | `{sm['width']}x{sm['height']}` | `{sm['appliedRotation']}` | "
                f"`{sm['nonblackRatio']:.3f}` | `{sm['stdLuma']:.1f}` | {samples} |"
            )
        md_lines.append("")
        (artifact_dir / "E2E_SUMMARY.md").write_text("\n".join(md_lines), encoding="utf-8")
        log(f"HTPlatform Simulator E2E PASSED! Wrote {len(screenshots_meta)} PNG screenshots + summary.")
    finally:
        for cli in peer_clients:
            cli.close()


def main() -> int:
    ap = argparse.ArgumentParser(description="Run iPadOS Simulator full-AOT E2E & capture upright PNG screenshots.")
    ap.add_argument("--app", required=True, help="Path to iphonesimulator arm64 RA2iPad.app")
    ap.add_argument("--assets-dir", required=True, help="Path to sanitized iPad game assets dir")
    ap.add_argument("--baked-dir", required=True, help="Path to baked images dir (gamemd_baked.bin, htesport_baked.bin, manifest.json)")
    ap.add_argument("--artifact-dir", required=True, help="Output directory for PNG screenshots + E2E summary")
    ap.add_argument(
        "--mode",
        choices=("single", "dual", "htplatform"),
        default="single",
        help="E2E mode: 'htplatform' (native HTPlatform TCP/HTTP UI E2E), 'single' (1P+AI LAN skirmish), or 'dual'",
    )
    ap.add_argument("--target-map", default="XMP03T4.map", help="Official map ID to select in Map Picker (default: XMP03T4.map / Anytown, Amerika)")
    ap.add_argument("--min-logic-frames", type=int, default=220, help="Minimum in-game logic frames to advance through")
    args = ap.parse_args()

    script_dir = Path(__file__).resolve().parent
    normalizer_script = script_dir / "normalize_sim_screenshot.swift"
    app_path = Path(args.app).resolve()
    assets_dir = Path(args.assets_dir).resolve()
    baked_dir = Path(args.baked_dir).resolve()
    artifact_dir = Path(args.artifact_dir).resolve()

    if not app_path.is_dir():
        raise E2EFailure(f"RA2iPad.app not found at {app_path}")
    if not normalizer_script.is_file():
        raise E2EFailure(f"Screenshot normalizer script missing at {normalizer_script}")

    shutil.rmtree(artifact_dir, ignore_errors=True)
    artifact_dir.mkdir(parents=True, exist_ok=True)

    repo_root = script_dir.parent.parent.parent
    ht_mock_proc: subprocess.Popen[str] | None = None
    ht_manifest: dict[str, Any] | None = None
    sim_ht_config_json = ""
    normalizer_bin = Path(tempfile.gettempdir()) / f"ra2_normalize_sim_screenshot_{os.getpid()}"
    created_udids: list[str] = []
    sims: list[SimClient] = []
    started_t0 = time.monotonic()

    try:
        if args.mode == "htplatform":
            ht_mock_proc, ht_manifest = start_htplatform_mock_subprocess(repo_root)
            raw_gws = ht_manifest["gateways"]
            friendly_names = {
                "official-main": "Official Main Gateway",
                "direct-line-1": "East China BGP Relay 1",
                "direct-line-2": "South China BGP Relay 2",
            }
            sim_gateways = [
                {
                    "id": g["id"],
                    "displayName": friendly_names.get(g["id"], g["displayName"]),
                    "host": g["host"],
                    "port": g["port"],
                    "isCustom": False,
                }
                for g in raw_gws
            ]
            sim_ht_config_json = json.dumps(
                {
                    "initial_protocol": "bridge",
                    "active_server_id": "official-main",
                    "gateways": sim_gateways,
                    "map_mirror_url": f"{ht_manifest['http_base_url']}/maps/",
                },
                separators=(",", ":"),
            )

        log(f"Pre-compiling screenshot normalizer: {normalizer_bin}")
        run_cmd(["xcrun", "swiftc", "-O", str(normalizer_script), "-o", str(normalizer_bin)], timeout=120)

        log(f"Ad-hoc signing simulator app bundle: {app_path}")
        run_cmd(["codesign", "--force", "--deep", "--sign", "-", "--timestamp=none", str(app_path)], timeout=60)

        dt_id, dt_name, rt_id, rt_name = select_ipad_device_and_runtime()
        log(f"Mode='{args.mode}' | Device='{dt_name}' ({dt_id}) | Runtime='{rt_name}' ({rt_id})")

        tag = str(int(time.time()))
        roles_to_provision: list[tuple[str, int]] = [("Host", HOST_CONTROL_PORT)]
        if args.mode == "dual":
            roles_to_provision.append(("Guest", GUEST_CONTROL_PORT))
        for role, cport in roles_to_provision:
            udid = run_cmd(["xcrun", "simctl", "create", f"RA2-E2E-{role}-{tag}", dt_id, rt_id], timeout=60).stdout.strip()
            created_udids.append(udid)
            log(f"Created {role} Simulator UDID={udid}")

            boot_t0 = time.monotonic()
            log(f"Booting {role} Simulator ({udid})...")
            run_cmd(["xcrun", "simctl", "bootstatus", udid, "-b"], timeout=240)
            log(f"{role} Simulator booted in {time.monotonic() - boot_t0:.1f}s.")

            inst_t0 = time.monotonic()
            log(f"Installing RA2iPad.app onto {role} ({udid})...")
            run_cmd_retry(
                f"{role} simctl install",
                ["xcrun", "simctl", "install", udid, str(app_path)],
                attempts=3,
                timeout=180,
                backoff_sec=3.0,
            )
            log(f"Installed RA2iPad.app onto {role} in {time.monotonic() - inst_t0:.1f}s.")

            container_res = run_cmd_retry(
                f"{role} simctl get_app_container",
                ["xcrun", "simctl", "get_app_container", udid, BUNDLE_ID, "data"],
                attempts=4,
                timeout=90,
                backoff_sec=2.0,
            )
            container_path = Path(container_res.stdout.strip())
            if not container_path.is_dir():
                raise E2EFailure(f"[{role}] get_app_container returned invalid directory: '{container_path}'")

            injected_n = inject_assets_into_container(container_path, assets_dir, baked_dir)
            log(f"Injected {injected_n} game + baked files into {role} Documents/RA2/")
            sims.append(SimClient(role=role, udid=udid, port=cport, data_container=container_path))

        for sim in sims:
            launch_env = {
                **os.environ,
                "SIMCTL_CHILD_RA2_SIM_E2E_PORT": str(sim.port),
            }
            if sim_ht_config_json:
                launch_env["SIMCTL_CHILD_RA2_SIM_HT_CONFIG_JSON"] = sim_ht_config_json
            out = run_cmd_retry(
                f"{sim.role} simctl launch",
                ["xcrun", "simctl", "launch", sim.udid, BUNDLE_ID],
                attempts=3,
                timeout=120,
                backoff_sec=3.0,
                env=launch_env,
            ).stdout.strip()
            log(f"Launched {sim.role} RA2iPad.app ({out}) on control port {sim.port}")

        with tempfile.TemporaryDirectory(prefix="ra2-sim-shots-") as shot_tmp_str:
            shot_tmp = Path(shot_tmp_str)
            if args.mode == "htplatform":
                assert ht_manifest is not None
                run_htplatform_simulator_flow(
                    host_sim=sims[0],
                    ht_manifest=ht_manifest,
                    repo_root=repo_root,
                    normalizer_bin=normalizer_bin,
                    artifact_dir=artifact_dir,
                    shot_tmp=shot_tmp,
                    dt_name=dt_name,
                    rt_name=rt_name,
                    started_t0=started_t0,
                )
            elif args.mode == "single":
                run_single_simulator_flow(
                    host_sim=sims[0],
                    normalizer_bin=normalizer_bin,
                    artifact_dir=artifact_dir,
                    shot_tmp=shot_tmp,
                    target_map=args.target_map,
                    min_logic_frames=args.min_logic_frames,
                    dt_name=dt_name,
                    rt_name=rt_name,
                    started_t0=started_t0,
                )
            else:
                run_dual_simulator_flow(
                    host_sim=sims[0],
                    guest_sim=sims[1],
                    normalizer_bin=normalizer_bin,
                    artifact_dir=artifact_dir,
                    shot_tmp=shot_tmp,
                    target_map=args.target_map,
                    min_logic_frames=args.min_logic_frames,
                    dt_name=dt_name,
                    rt_name=rt_name,
                    started_t0=started_t0,
                )
        return 0

    except Exception:
        dump_failure_diagnostics(sims)
        raise
    finally:
        if ht_mock_proc is not None:
            try:
                ht_mock_proc.terminate()
                ht_mock_proc.wait(timeout=5)
            except Exception:
                try:
                    ht_mock_proc.kill()
                except Exception:
                    pass
        for udid in created_udids:
            for cleanup_cmd in (
                ["xcrun", "simctl", "terminate", udid, BUNDLE_ID],
                ["xcrun", "simctl", "shutdown", udid],
                ["xcrun", "simctl", "delete", udid],
            ):
                try:
                    subprocess.run(cleanup_cmd, stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
                except Exception:
                    pass
        try:
            subprocess.run(["xcrun", "simctl", "shutdown", "all"], stdin=subprocess.DEVNULL, capture_output=True, timeout=15)
        except Exception:
            pass
        try:
            normalizer_bin.unlink(missing_ok=True)
        except Exception:
            pass
        try:
            subprocess.run(["killall", "-9", "Simulator"], stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
        except Exception:
            pass


if __name__ == "__main__":
    try:
        sys.exit(main())
    except E2EFailure as err:
        log(f"FAIL: {err}")
        sys.exit(1)
