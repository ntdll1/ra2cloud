#!/usr/bin/env python3
"""Dual iPadOS Simulator full-AOT multiplayer E2E & screenshot harness (macos-15).

Boots two iPad Simulators (Host + Guest) side-by-side on an Apple Silicon macOS
runner, installs the full-AOT `iphonesimulator` (`arm64`) `RA2iPad.app`, injects
sanitized RA2/YR game archives + `baked` images into each simulator container's
`Documents/RA2/`, drives and asserts the real end-to-end LAN multiplayer flow,
and captures upright high-resolution PNG screenshots + a concise E2E summary.

Verified Stages:
  1. Host creates a room (`HostPad Arena`); Guest automatically discovers it in
     Level 1 `LAN Lobby` (Bonjour / UDP 16081), captures screenshot #1, and taps
     the discovered room row to join.
  2. Host opens `Map Picker` (`Select Map`), waits for `88x48 pt` preview
     thumbnails on `68pt` rows to finish async decoding, captures screenshot #2,
     and switches map to `Anytown, Amerika` (`XMP03T4.map`, 2-4P); verifies
     real-time sync + top-right decoded map preview on both Host and Guest
     `Room` screens; Guest taps `Ready`; captures screenshots #3 (Host Room) and
     #4 (Guest Room).
  3. Host taps `Start Match`; both iPad Simulators enter Red Alert 2 / Yuri's
     Revenge multiplayer battle over Host's embedded `RA2UDPTunnelRelay` (UDP
     port 50000), genuinely advancing both logic frames (`game_frame`) and Metal
     rendered frames (`aot_nonblack`, `metal_draws`, `metal_uploads`) with zero
     crash, desync, or deadlock; captures screenshots #5/#6 and #7/#8.

Strict Redline:
  Writes ONLY `.png` screenshots, `E2E_SUMMARY.md`, and `e2e_report.json` to
  `--artifact-dir` (never packages `.mix`, `.xdp`, `.bin`, `.dat`, or raw logs).
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Callable


HOST_CONTROL_PORT = 19081
GUEST_CONTROL_PORT = 19082
BUNDLE_ID = "com.ra2ipad.client"


def log(msg: str) -> None:
    print(f"[sim_e2e {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


class E2EFailure(RuntimeError):
    pass


def run_cmd(cmd: list[str], timeout: int = 180, check: bool = True, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    # Redirect stdout/stderr to temporary files instead of OS pipes and isolate in a new process group.
    # On macOS, `xcrun simctl` occasionally spawns background CoreSimulator helpers that inherit stdio descriptors;
    # pipe-based `subprocess.run(capture_output=True)` can hang after TimeoutExpired waiting for inherited pipe EOF.
    with tempfile.TemporaryFile(mode="w+b") as out_f, tempfile.TemporaryFile(mode="w+b") as err_f:
        proc = subprocess.Popen(
            cmd,
            stdout=out_f,
            stderr=err_f,
            env=env,
            start_new_session=True,
        )
        timed_out = False
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except Exception:
                proc.kill()
            try:
                proc.wait(timeout=5)
            except Exception:
                pass

        out_f.seek(0)
        err_f.seek(0)
        stdout_str = out_f.read().decode("utf-8", errors="replace")
        stderr_str = err_f.read().decode("utf-8", errors="replace")

    if timed_out:
        if not check:
            return subprocess.CompletedProcess(cmd, 124, stdout=stdout_str, stderr=stderr_str or f"Timed out after {timeout}s")
        raise E2EFailure(
            f"Command timed out after {timeout}s: {' '.join(cmd)}\n"
            f"stdout: {stdout_str[-800:]}\nstderr: {stderr_str[-800:]}"
        )

    rc = proc.returncode if proc.returncode is not None else 1
    res = subprocess.CompletedProcess(cmd, rc, stdout=stdout_str, stderr=stderr_str)
    if check and rc != 0:
        raise E2EFailure(
            f"Command failed (rc={rc}): {' '.join(cmd)}\n"
            f"stdout: {stdout_str[-1200:]}\nstderr: {stderr_str[-1200:]}"
        )
    return res


def run_cmd_retry(
    description: str,
    cmd: list[str],
    attempts: int = 3,
    timeout: int = 120,
    backoff_sec: float = 4.0,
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
        # Strongly prefer the Simulator runtime matching the active Xcode SDK (e.g. Xcode 16.4 -> iOS 18.5)
        # rather than incompatible newer major beta/Xcode-26 runtimes installed side-by-side on the runner.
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
        # Avoid 16GB high-RAM device profiles when running 2 simulators simultaneously on a CI VM.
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


def main() -> int:
    ap = argparse.ArgumentParser(description="Run dual iPadOS Simulator full-AOT multiplayer E2E & capture screenshots.")
    ap.add_argument("--app", required=True, help="Path to iphonesimulator arm64 RA2iPad.app")
    ap.add_argument("--assets-dir", required=True, help="Path to sanitized iPad game assets dir")
    ap.add_argument("--baked-dir", required=True, help="Path to baked images dir (gamemd_baked.bin, htesport_baked.bin, manifest.json)")
    ap.add_argument("--artifact-dir", required=True, help="Output directory for PNG screenshots + E2E summary")
    ap.add_argument("--target-map", default="XMP03T4.map", help="Official map ID to select in Map Picker (default: XMP03T4.map / Anytown, Amerika)")
    ap.add_argument("--min-logic-frames", type=int, default=220, help="Minimum in-game logic frames both iPads must advance through")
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

    # Pre-compile normalize_sim_screenshot.swift once before simulators boot so we never spawn 8 heavy
    # swift-frontend JIT compiler processes while two 60-FPS full-AOT games share a 3-vCPU runner.
    normalizer_bin = Path(tempfile.gettempdir()) / f"ra2_normalize_sim_screenshot_{os.getpid()}"
    log(f"Pre-compiling screenshot normalizer: {normalizer_bin}")
    run_cmd(["xcrun", "swiftc", "-O", str(normalizer_script), "-o", str(normalizer_bin)], timeout=120)

    # Ad-hoc sign Simulator app bundle (without device-only kernel entitlements) so Apple Silicon AMFI allows execution.
    log(f"Ad-hoc signing simulator app bundle: {app_path}")
    run_cmd(["codesign", "--force", "--deep", "--sign", "-", "--timestamp=none", str(app_path)], timeout=60)

    dt_id, dt_name, rt_id, rt_name = select_ipad_device_and_runtime()
    log(f"Selected Simulator Device: '{dt_name}' ({dt_id}) on Runtime: '{rt_name}' ({rt_id})")

    tag = str(int(time.time()))
    created_udids: list[str] = []
    sims: list[SimClient] = []
    started_t0 = time.monotonic()

    try:
        host_udid = run_cmd(["xcrun", "simctl", "create", f"RA2-E2E-Host-{tag}", dt_id, rt_id], timeout=60).stdout.strip()
        created_udids.append(host_udid)
        guest_udid = run_cmd(["xcrun", "simctl", "create", f"RA2-E2E-Guest-{tag}", dt_id, rt_id], timeout=60).stdout.strip()
        created_udids.append(guest_udid)
        log(f"Created Host UDID={host_udid}, Guest UDID={guest_udid}")

        # Provision each simulator completely (boot -> install -> container lookup -> asset injection)
        # BEFORE booting the second simulator so two post-boot SpringBoard/installd/containermanagerd
        # daemon waves never contend on a 3-vCPU macOS CI runner.
        for role, udid, cport in (("Host", host_udid, HOST_CONTROL_PORT), ("Guest", guest_udid, GUEST_CONTROL_PORT)):
            boot_t0 = time.monotonic()
            log(f"Booting {role} Simulator ({udid}) sequentially...")
            run_cmd(["xcrun", "simctl", "bootstatus", udid, "-b"], timeout=240)
            log(f"{role} Simulator booted in {time.monotonic() - boot_t0:.1f}s.")

            inst_t0 = time.monotonic()
            log(f"Installing RA2iPad.app onto {role} ({udid})...")
            run_cmd_retry(
                f"{role} simctl install",
                ["xcrun", "simctl", "install", udid, str(app_path)],
                attempts=3,
                timeout=180,
                backoff_sec=4.0,
            )
            log(f"Installed RA2iPad.app onto {role} in {time.monotonic() - inst_t0:.1f}s.")

            container_res = run_cmd_retry(
                f"{role} simctl get_app_container",
                ["xcrun", "simctl", "get_app_container", udid, BUNDLE_ID, "data"],
                attempts=4,
                timeout=90,
                backoff_sec=3.0,
            )
            container_path = Path(container_res.stdout.strip())
            if not container_path.is_dir():
                raise E2EFailure(f"[{role}] get_app_container returned invalid directory: '{container_path}'")

            injected_n = inject_assets_into_container(container_path, assets_dir, baked_dir)
            log(f"Injected {injected_n} game + baked files into {role} Documents/RA2/")
            sims.append(SimClient(role=role, udid=udid, port=cport, data_container=container_path))

        host_sim, guest_sim = sims[0], sims[1]

        for sim in (host_sim, guest_sim):
            launch_env = {
                **os.environ,
                "SIMCTL_CHILD_RA2_SIM_E2E_PORT": str(sim.port),
            }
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
            screenshots_meta: list[dict[str, Any]] = []

            # Wait for both apps to reach LAN Lobby & verify assets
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

            # If headless display link hasn't ticked Metal yet, attach Simulator.app in background (-g).
            if host_sim.get_state()["engine"]["metal_draws"] == 0:
                log("Opening Simulator.app in background (-g) to attach Metal display link...")
                run_cmd(["open", "-g", "-a", "Simulator"], timeout=30, check=False)
                time.sleep(2.0)

            # ---- Stage 1: Host creates room -> Guest discovers on LAN Lobby & joins ----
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
            log(
                f"Host Room active: http_port={host_room_st['udp_relay']['http_port']} "
                f"udp_relay={host_room_st['udp_relay']['bound_port']} "
                f"initial_map='{initial_map_title}' ({initial_map_id})"
            )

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
            disc_rooms = guest_lobby_st["lan_lobby"]["discovered_rooms"]
            matched_disc = next(r for r in disc_rooms if r["room_name"] == room_name)
            log(
                f"Guest discovered room '{room_name}' via {matched_disc['discovery_source']} "
                f"at {matched_disc['endpoint']} (map={matched_disc['map_name']})"
            )
            time.sleep(0.35)
            screenshots_meta.append(
                capture_verified_screenshot(
                    guest_sim,
                    normalizer_bin,
                    artifact_dir / "01_guest_lan_lobby_discovered.png",
                    shot_tmp,
                )
            )

            log("Guest tapping discovered room row to join...")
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
            log("Guest successfully seated in Slot 2 (Unready).")

            # ---- Stage 2: Host opens Map Picker (thumbnails + 68pt rows), switches map, real-time sync & Guest Ready ----
            log("Stage 2: Host opening Map Picker...")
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
            row_height = picker_st["map_picker"]["row_height"]
            total_maps = picker_st["map_picker"]["total_maps"]
            if abs(row_height - 68.0) > 0.5:
                raise E2EFailure(f"Expected Map Picker rowHeight=68.0, got {row_height}")

            target_map = args.target_map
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
                    artifact_dir / "02_host_map_picker_thumbnails.png",
                    shot_tmp,
                )
            )

            log(f"Host selecting map '{target_map}' in Map Picker...")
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

            hst_sync, gst_sync = wait_until(
                f"Both Host and Guest Room views synced to '{target_map}' and decoded top-right map preview",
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
            log(
                f"Both Host and Guest synced to '{synced_map_title}' ({target_map}), "
                f"preview={preview_dims[0]}x{preview_dims[1]} spawns={preview_dims[2]}"
            )

            log("Guest tapping 'Ready' button...")
            guest_sim.action("tap_room_primary")

            def both_rooms_ready() -> tuple[dict[str, Any], dict[str, Any]] | None:
                hst = host_sim.get_state()
                gst = guest_sim.get_state()
                hr = hst.get("room_view", {})
                gr = gst.get("room_view", {})
                if not gr.get("guest_ready"):
                    return None
                if not str(hr.get("readiness_text", "")).startswith("All Ready"):
                    return None
                return (hst, gst)

            hst_ready, gst_ready = wait_until(
                "Guest Ready state synced to Host ('All Ready')",
                timeout_sec=15.0,
                poll_sec=0.35,
                predicate=both_rooms_ready,
            )
            log(
                f"Room Ready state verified: Host readiness='{hst_ready['room_view']['readiness_text']}', "
                f"Guest nav button='{gst_ready['right_bar_buttons'][0]['title']}'"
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

            # ---- Stage 3: Host taps Start Match -> Dual Full-AOT Multiplayer Battle ----
            log("Stage 3: Host tapping 'Start Match' -> launching full AOT engine on both iPad Simulators...")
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
            log("Both Host and Guest transitioned to full-screen AOT canvas; monitoring lockstep frame progression...")

            first_shot_frame_goal = max(90, args.min_logic_frames // 2)
            final_frame_goal = max(first_shot_frame_goal + 100, args.min_logic_frames)

            def poll_match_milestone(target_gf: int, timeout_s: float) -> tuple[dict[str, Any], dict[str, Any]]:
                deadline = time.monotonic() + timeout_s
                last_print = 0.0
                while time.monotonic() < deadline:
                    hst = host_sim.get_state(timeout=8.0)
                    gst = guest_sim.get_state(timeout=8.0)
                    heng = hst["engine"]
                    geng = gst["engine"]
                    rel = hst.get("udp_relay", {})

                    now = time.monotonic()
                    if now - last_print >= 2.0:
                        last_print = now
                        log(
                            f"  [Match] Host: gf={heng['game_frame']} nb={heng['aot_nonblack']} "
                            f"draws={heng['metal_draws']} up={heng['metal_uploads']} res={heng['video_width']}x{heng['video_height']} "
                            f"mem={heng['phys_footprint_mb']}MB | "
                            f"Guest: gf={geng['game_frame']} nb={geng['aot_nonblack']} "
                            f"draws={geng['metal_draws']} up={geng['metal_uploads']} res={geng['video_width']}x{geng['video_height']} "
                            f"mem={geng['phys_footprint_mb']}MB | "
                            f"Relay: rx={rel.get('packets_received', 0)} fwd={rel.get('packets_forwarded', 0)} "
                            f"clients={rel.get('registered_clients', [])}"
                        )

                    if not hst.get("match_running") or not gst.get("match_running"):
                        raise E2EFailure(
                            f"Match exited prematurely! Host running={hst.get('match_running')} "
                            f"(alert={hst.get('presented_alert')}), Guest running={gst.get('match_running')} "
                            f"(alert={gst.get('presented_alert')})"
                        )

                    if (
                        heng["game_frame"] >= target_gf
                        and geng["game_frame"] >= target_gf
                        and heng["aot_nonblack"] >= 30
                        and geng["aot_nonblack"] >= 30
                        and heng["metal_draws"] >= 30
                        and geng["metal_draws"] >= 30
                        and heng["metal_uploads"] >= 25
                        and geng["metal_uploads"] >= 25
                        and rel.get("packets_forwarded", 0) >= 20
                    ):
                        return hst, gst

                    time.sleep(1.0)

                raise E2EFailure(f"Timed out ({timeout_s}s) waiting for both iPads to reach game_frame >= {target_gf}")

            hst_mid, gst_mid = poll_match_milestone(first_shot_frame_goal, timeout_s=180.0)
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

            hst_end, gst_end = poll_match_milestone(final_frame_goal, timeout_s=120.0)
            host_sim.action("refresh_perf_hud")
            guest_sim.action("refresh_perf_hud")
            time.sleep(0.25)
            hst_end = host_sim.get_state()
            gst_end = guest_sim.get_state()

            # Verify lockstep advancement between mid and end checkpoints
            if hst_end["engine"]["metal_uploads"] <= hst_mid["engine"]["metal_uploads"]:
                raise E2EFailure("Host Metal uploads stalled between gameplay checkpoints!")
            if gst_end["engine"]["metal_uploads"] <= gst_mid["engine"]["metal_uploads"]:
                raise E2EFailure("Guest Metal uploads stalled between gameplay checkpoints!")
            if hst_end["udp_relay"]["packets_forwarded"] <= hst_mid["udp_relay"]["packets_forwarded"]:
                raise E2EFailure("UDP tunnel relay forwarding stalled between gameplay checkpoints!")

            frame_delta = abs(hst_end["engine"]["game_frame"] - gst_end["engine"]["game_frame"])
            if frame_delta > 80:
                raise E2EFailure(
                    f"Lockstep frame drift exceeded threshold: Host={hst_end['engine']['game_frame']} "
                    f"Guest={gst_end['engine']['game_frame']} (delta={frame_delta})"
                )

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

            # Inspect runtime & host logs inside both containers for 0 OOS / 0 fatal errors
            host_log_audit = inspect_container_logs_for_fatal_errors(host_sim)
            guest_log_audit = inspect_container_logs_for_fatal_errors(guest_sim)
            if host_log_audit["oos_count"] > 0 or guest_log_audit["oos_count"] > 0:
                raise E2EFailure(f"Out-of-sync detected in runtime logs: host={host_log_audit}, guest={guest_log_audit}")
            if host_log_audit["fatal_count"] > 0 or guest_log_audit["fatal_count"] > 0:
                raise E2EFailure(f"Fatal AOT error detected in logs: host={host_log_audit}, guest={guest_log_audit}")

            # Cleanly stop match and verify post-match return to Room view + /api/done reset
            log("Requesting clean match stop on both iPad Simulators to verify post-match Room reset...")
            host_sim.action("stop_match")
            guest_sim.action("stop_match")

            post_done = wait_until(
                "Both Host and Guest cleanly exited engine, reported /api/done, and returned to Room waiting state",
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
            hst_post, gst_post = post_done
            log(
                f"Post-match reset verified: completed_jobs={hst_post['udp_relay']['completed_jobs']}, "
                f"guest_ready_reset={gst_post['room_view']['guest_ready']}"
            )

            elapsed_sec = round(time.monotonic() - started_t0, 1)
            heng_f = hst_end["engine"]
            geng_f = gst_end["engine"]
            relay_f = hst_end["udp_relay"]

            report = {
                "status": "PASS",
                "elapsed_seconds": elapsed_sec,
                "simulator_device": dt_name,
                "simulator_runtime": rt_name,
                "room_name": room_name,
                "initial_map": {"id": initial_map_id, "title": initial_map_title},
                "selected_map": {
                    "id": target_map,
                    "title": synced_map_title,
                    "preview_width": preview_dims[0],
                    "preview_height": preview_dims[1],
                    "spawn_points": preview_dims[2],
                },
                "discovery_source": matched_disc["discovery_source"],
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
                    "guest": {
                        "game_frame_mid": gst_mid["engine"]["game_frame"],
                        "game_frame_end": geng_f["game_frame"],
                        "aot_presented": geng_f["aot_presented"],
                        "aot_nonblack": geng_f["aot_nonblack"],
                        "metal_draws": geng_f["metal_draws"],
                        "metal_uploads": geng_f["metal_uploads"],
                        "video_resolution": f"{geng_f['video_width']}x{geng_f['video_height']}",
                        "phys_footprint_mb": geng_f["phys_footprint_mb"],
                        "hud_perf_text": gst_end["hud_perf_text"].strip(),
                    },
                    "lockstep_frame_delta": frame_delta,
                    "udp_tunnel_relay": relay_f,
                    "oos_count": 0,
                    "fatal_count": 0,
                },
                "post_match_return": {
                    "host_screen": hst_post["screen"],
                    "guest_screen": gst_post["screen"],
                    "completed_jobs_reported": hst_post["udp_relay"]["completed_jobs"],
                    "guest_ready_reset_to_false": not gst_post["room_view"]["guest_ready"],
                },
                "screenshots": screenshots_meta,
            }

            (artifact_dir / "e2e_report.json").write_text(
                json.dumps(report, indent=2, ensure_ascii=True) + "\n",
                encoding="utf-8",
            )

            md_lines = [
                "# RA2iPad Dual-Simulator Full-AOT Multiplayer E2E Summary",
                "",
                f"- **Result**: **PASS** (`{elapsed_sec}s` total E2E runtime, `0` OOS, `0` crashes)",
                f"- **Environment**: `{dt_name}` x 2 (`HostPad` + `GuestPad`) on `{rt_name}` (`arm64` full AOT lifted engine)",
                f"- **LAN Discovery & Join**: Guest discovered `{room_name}` automatically via `{matched_disc['discovery_source']}` (`{matched_disc['endpoint']}`) and joined Slot 2",
                f"- **Map Picker & Real-Time Preview Sync**: Verified `{total_maps}` MIX maps (`68pt` row height, `{len(vis_rows)}/{len(vis_rows)}` visible `88x48 pt` thumbnails decoded); switched `{initial_map_title}` -> `{synced_map_title}` (`{target_map}`, `{preview_dims[0]}x{preview_dims[1]}` preview, `{preview_dims[2]}` spawn points) live across Host & Guest",
                f"- **In-Game Lockstep & Metal Rendering**:",
                f"  - **Host (`HostPad`)**: `game_frame` `{hst_mid['engine']['game_frame']} -> {heng_f['game_frame']}`, `aot_nonblack={heng_f['aot_nonblack']}`, `metal_draws={heng_f['metal_draws']}`, `metal_uploads={heng_f['metal_uploads']}`, video `{heng_f['video_width']}x{heng_f['video_height']}`, HUD `{hst_end['hud_perf_text'].strip()}`",
                f"  - **Guest (`GuestPad`)**: `game_frame` `{gst_mid['engine']['game_frame']} -> {geng_f['game_frame']}`, `aot_nonblack={geng_f['aot_nonblack']}`, `metal_draws={geng_f['metal_draws']}`, `metal_uploads={geng_f['metal_uploads']}`, video `{geng_f['video_width']}x{geng_f['video_height']}`, HUD `{gst_end['hud_perf_text'].strip()}`",
                f"  - **Embedded UDP Tunnel Relay (`port {relay_f['bound_port']}`)**: `rx={relay_f['packets_received']}`, `forwarded={relay_f['packets_forwarded']}`, `clients={relay_f['registered_clients']}`, lockstep delta `{frame_delta}` frames",
                f"- **Post-Match Reset**: Clean engine teardown, `/api/done` reported (`completed_jobs={hst_post['udp_relay']['completed_jobs']}`), both simulators returned to `Room` (`guest_ready` reset to `false`)",
                "",
                "## Captured High-Resolution iPad Screenshots",
                "",
                "| File | Resolution | Non-Black Ratio | Luma StdDev | OCR Sample Labels |",
                "| --- | --- | --- | --- | --- |",
            ]
            for sm in screenshots_meta:
                samples = ", ".join(sm.get("ocrSamples", [])[:4]).replace("|", "/")
                md_lines.append(
                    f"| `{sm['file']}` | `{sm['width']}x{sm['height']}` | `{sm['nonblackRatio']:.3f}` | `{sm['stdLuma']:.1f}` | {samples} |"
                )
            md_lines.append("")

            summary_md = "\n".join(md_lines)
            (artifact_dir / "E2E_SUMMARY.md").write_text(summary_md, encoding="utf-8")
            log("Dual-Simulator E2E PASSED! Wrote 8 PNG screenshots + E2E_SUMMARY.md + e2e_report.json.")
            return 0

    except Exception:
        dump_failure_diagnostics(sims)
        raise
    finally:
        for udid in created_udids:
            for cleanup_cmd in (
                ["xcrun", "simctl", "terminate", udid, BUNDLE_ID],
                ["xcrun", "simctl", "shutdown", udid],
                ["xcrun", "simctl", "delete", udid],
            ):
                try:
                    subprocess.run(cleanup_cmd, capture_output=True, timeout=20)
                except Exception:
                    pass
        try:
            normalizer_bin.unlink(missing_ok=True)
        except Exception:
            pass
        try:
            subprocess.run(["xcrun", "simctl", "shutdown", "all"], capture_output=True, timeout=15)
        except Exception:
            pass
        try:
            subprocess.run(["killall", "-9", "Simulator"], capture_output=True, timeout=10)
        except Exception:
            pass


if __name__ == "__main__":
    try:
        sys.exit(main())
    except E2EFailure as err:
        log(f"FAIL: {err}")
        sys.exit(1)
