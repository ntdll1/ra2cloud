#!/usr/bin/env python3
"""Fetch and sanitize RA2/YR game assets for macOS iPad Simulator E2E testing.

Produces a clean iPad asset directory verified by `aot/tools/pack_ipad_assets.py`
containing the 11 required game archives/files (`ra2.mix`, `ra2md.mix`,
`language.mix`, `langmd.mix`, `multi.mix`, `multimd.mix`, `expandSPAWN06.mix`,
`ares.mix`, `game.fnt`, `spawner2.xdp`, sanitized `RA2MD.INI`) plus optional
`Taunts/*.wav`, with zero Windows executables/DLLs and zero credentials.

Fast path on GitHub Actions:
  Streams `opt/ra2ol/prefix/drive_c/HTRA2Game/` directly from the repository's
  published `ghcr.io/<owner>/ra2cloud:<tag>` OCI image layer using `GH_TOKEN`
  (`packages: read`) over GitHub's internal network (~5-10 seconds).

Fallback path:
  Assembles `HTRA2Game` from upstream `game.7z` + HTEsport installer & update
  packs (including `tx.ra2pk -> expandSPAWN06.mix`), matching `docker/build_fetch.sh`.
"""

import argparse
import base64
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

REQUIRED_FILES_LOWER = {
    "ra2.mix",
    "ra2md.mix",
    "language.mix",
    "langmd.mix",
    "multi.mix",
    "multimd.mix",
    "expandspawn06.mix",
    "ares.mix",
    "game.fnt",
    "spawner2.xdp",
    "ra2md.ini",
}

GHCR_GAME_PREFIX = "opt/ra2ol/prefix/drive_c/HTRA2Game/"

UPSTREAM_GAME_7Z = "http://8.140.28.142:90/game.7z"
UPSTREAM_BETA_EXE = "https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe"
UPSTREAM_UPDATES = [
    "http://update.htplat.com/30/PickBox50.7z",
    "http://update.htplat.com/30/pnew39.7z",
    "http://update.htplat.com/33/ares221.7z",
    "http://update.htplat.com/36/cncddraw92.7z",
    "http://update.htplat.com/37/pother58.7z",
    "http://update.htplat.com/42/p4030.7z",
    "http://update.htplat.com/46/InstallMN62.7z",
    "http://update.htplat.com/50/HTEsport.Client17.7z",
    "http://update.htplat.com/50/InstallMN271.7z",
]


def log(msg: str) -> None:
    print(f"[fetch_ipad_assets {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


def check_required_present(directory: Path) -> list[str]:
    if not directory.is_dir():
        return sorted(REQUIRED_FILES_LOWER)
    found: dict[str, int] = {}
    for entry in directory.iterdir():
        if entry.is_file() and not entry.is_symlink():
            try:
                found[entry.name.lower()] = entry.stat().st_size
            except OSError:
                pass
    missing = [req for req in sorted(REQUIRED_FILES_LOWER) if found.get(req, 0) <= 0]
    return missing


def fetch_from_ghcr(repo: str, tag: str, token: str, actor: str, dst_raw: Path) -> bool:
    owner = repo.split("/", 1)[0].lower()
    pkg_repo = f"{owner}/ra2cloud"
    log(f"Attempting fast-path asset extraction from ghcr.io/{pkg_repo}:{tag} ...")

    token_url = f"https://ghcr.io/token?service=ghcr.io&scope=repository:{pkg_repo}:pull"
    headers = {"Accept": "application/json"}
    if token:
        user = actor or owner
        basic = base64.b64encode(f"{user}:{token}".encode("utf-8")).decode("ascii")
        headers["Authorization"] = f"Basic {basic}"

    try:
        req = urllib.request.Request(token_url, headers=headers)
        with urllib.request.urlopen(req, timeout=20) as resp:
            ghcr_token = json.loads(resp.read().decode("utf-8")).get("token", "")
    except Exception as exc:
        log(f"GHCR token exchange failed ({exc}); skipping GHCR fast-path.")
        return False

    if not ghcr_token:
        log("GHCR returned empty pull token; skipping GHCR fast-path.")
        return False

    auth_hdr = {"Authorization": f"Bearer {ghcr_token}"}
    accept_index = (
        "application/vnd.oci.image.index.v1+json, "
        "application/vnd.docker.distribution.manifest.list.v2+json, "
        "application/vnd.oci.image.manifest.v1+json, "
        "application/vnd.docker.distribution.manifest.v2+json"
    )

    try:
        mreq = urllib.request.Request(
            f"https://ghcr.io/v2/{pkg_repo}/manifests/{tag}",
            headers={**auth_hdr, "Accept": accept_index},
        )
        with urllib.request.urlopen(mreq, timeout=20) as resp:
            manifest = json.loads(resp.read().decode("utf-8"))
    except Exception as exc:
        log(f"GHCR manifest lookup failed ({exc}); skipping GHCR fast-path.")
        return False

    if "manifests" in manifest:
        candidates = [
            m for m in manifest.get("manifests", [])
            if m.get("platform", {}).get("os") != "unknown"
            and m.get("annotations", {}).get("vnd.docker.reference.type") != "attestation-manifest"
        ]
        if not candidates:
            candidates = manifest.get("manifests", [])
        if not candidates:
            log("GHCR image index contained no manifests.")
            return False
        sub_digest = candidates[0]["digest"]
        try:
            sreq = urllib.request.Request(
                f"https://ghcr.io/v2/{pkg_repo}/manifests/{sub_digest}",
                headers={
                    **auth_hdr,
                    "Accept": (
                        "application/vnd.oci.image.manifest.v1+json, "
                        "application/vnd.docker.distribution.manifest.v2+json"
                    ),
                },
            )
            with urllib.request.urlopen(sreq, timeout=20) as resp:
                manifest = json.loads(resp.read().decode("utf-8"))
        except Exception as exc:
            log(f"GHCR sub-manifest lookup failed ({exc}).")
            return False

    layers = manifest.get("layers", [])
    if not layers:
        log("GHCR manifest had no layers.")
        return False

    dst_raw.mkdir(parents=True, exist_ok=True)
    dst_resolved = dst_raw.resolve()

    # Inspect layers from newest to oldest; FETCH_GAME=1 sits in the top layer.
    for idx in range(len(layers) - 1, -1, -1):
        layer = layers[idx]
        size_bytes = int(layer.get("size", 0))
        digest = layer.get("digest", "")
        if size_bytes < 50 * 1024 * 1024 or not digest:
            continue

        log(f"Streaming GHCR layer[{idx}] ({size_bytes / 1048576.0:.1f} MiB, {digest[:20]}...)...")
        extracted_files = 0
        try:
            breq = urllib.request.Request(
                f"https://ghcr.io/v2/{pkg_repo}/blobs/{digest}",
                headers=auth_hdr,
            )
            with urllib.request.urlopen(breq, timeout=300) as resp:
                with tarfile.open(fileobj=resp, mode="r|*") as tf:
                    for member in tf:
                        name = member.name.lstrip("./")
                        if not name.startswith(GHCR_GAME_PREFIX):
                            continue
                        rel = name[len(GHCR_GAME_PREFIX):]
                        if not rel or rel.endswith("/"):
                            continue
                        # Skip whiteout markers and Windows binaries we do not need
                        base = os.path.basename(rel)
                        if base.startswith(".wh."):
                            continue
                        low_ext = os.path.splitext(base)[1].lower()
                        if low_ext in (".exe", ".dll", ".inj", ".sys", ".dmp", ".log"):
                            continue
                        if not member.isfile():
                            continue
                        target_path = (dst_raw / rel).resolve()
                        if not str(target_path).startswith(str(dst_resolved) + os.sep):
                            continue
                        target_path.parent.mkdir(parents=True, exist_ok=True)
                        src_f = tf.extractfile(member)
                        if src_f is None:
                            continue
                        with src_f, open(target_path, "wb") as out_f:
                            shutil.copyfileobj(src_f, out_f, length=1024 * 1024)
                        extracted_files += 1
        except Exception as exc:
            log(f"Layer[{idx}] stream warning: {exc}")

        if extracted_files > 0:
            log(f"Extracted {extracted_files} HTRA2Game file(s) from GHCR layer[{idx}].")
        missing = check_required_present(dst_raw)
        if not missing:
            log("All 11 required iPad game files extracted from GHCR successfully.")
            return True

    missing = check_required_present(dst_raw)
    log(f"GHCR fast-path incomplete (missing: {missing}); falling back to upstream archives.")
    return False


def download_with_proxies(url: str, out_path: Path, proxies: list[str]) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    for proxy in proxies:
        if not proxy:
            continue
        rc = subprocess.call([
            "curl", "-fSL", "-x", proxy,
            "--retry", "2", "--connect-timeout", "15", "--max-time", "360",
            url, "-o", str(out_path),
        ])
        if rc == 0 and out_path.is_file() and out_path.stat().st_size > 0:
            return
        out_path.unlink(missing_ok=True)

    subprocess.check_call([
        "curl", "-fSL", "--retry", "5", "--retry-all-errors",
        "--connect-timeout", "20", "--max-time", "900",
        url, "-o", str(out_path),
    ])


def fetch_from_upstream(repo_root: Path, proxy_arg: str, dst_raw: Path) -> None:
    log("Fetching HTRA2Game from upstream game.7z + HTEsport resource packs...")
    if shutil.which("7z") is None or shutil.which("innoextract") is None:
        env = {**os.environ, "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1"}
        subprocess.call(["brew", "install", "p7zip", "innoextract"], env=env)
        if shutil.which("7z") is None:
            subprocess.check_call(["brew", "install", "p7zip"], env=env)

    proxy_raw = proxy_arg.strip()
    if not proxy_raw:
        finder = repo_root / "docker" / "find_free_cn_proxy.py"
        if finder.is_file():
            log("Discovering free CN/Asia proxies via docker/find_free_cn_proxy.py...")
            res = subprocess.run(
                [sys.executable, str(finder), "--limit", "6"],
                capture_output=True,
                text=True,
                timeout=90,
            )
            if res.returncode == 0:
                proxy_raw = res.stdout.strip()

    proxies = [p.strip() for p in proxy_raw.replace("\n", ",").split(",") if p.strip()]
    log(f"Upstream download proxy candidates: {len(proxies)}")

    with tempfile.TemporaryDirectory(prefix="ra2-upstream-dl-") as tmp_str:
        tmp = Path(tmp_str)
        dl_updates = tmp / "updates"
        x_all = tmp / "x_all"
        dl_updates.mkdir(parents=True, exist_ok=True)
        x_all.mkdir(parents=True, exist_ok=True)
        dst_raw.mkdir(parents=True, exist_ok=True)

        game_7z = tmp / "game.7z"
        download_with_proxies(UPSTREAM_GAME_7Z, game_7z, proxies)
        subprocess.check_call(["7z", "x", "-y", f"-o{dst_raw}", str(game_7z)], stdout=subprocess.DEVNULL)
        game_7z.unlink(missing_ok=True)

        if shutil.which("innoextract"):
            beta_exe = tmp / "htesport.beta.1.0.1.1.exe"
            download_with_proxies(UPSTREAM_BETA_EXE, beta_exe, proxies)
            x_beta = tmp / "x_beta"
            x_beta.mkdir(parents=True, exist_ok=True)
            if subprocess.call(["innoextract", "-e", str(beta_exe)], cwd=str(x_beta), stdout=subprocess.DEVNULL) == 0:
                app_dir = x_beta / "app"
                if app_dir.is_dir():
                    shutil.copytree(app_dir, x_all, dirs_exist_ok=True)

        for url in UPSTREAM_UPDATES:
            fname = os.path.basename(url)
            arc = dl_updates / fname
            download_with_proxies(url, arc, proxies)
            subprocess.check_call(["7z", "x", "-y", f"-o{x_all}", str(arc)], stdout=subprocess.DEVNULL)

        res_dir = x_all / "RA2" / "Res"
        for pack in ("InstallN.dat", "InstallMN.dat", "InstallMN2.dat", "ares2.dat", "cncddraw.dat"):
            pfile = res_dir / pack
            if pfile.is_file():
                subprocess.check_call(["7z", "x", "-y", f"-o{dst_raw}", str(pfile)], stdout=subprocess.DEVNULL)

        tx_pack = x_all / "RA2" / "Map" / "Packge" / "tx.ra2pk"
        if tx_pack.is_file():
            tx_out = tmp / "tx"
            tx_out.mkdir(parents=True, exist_ok=True)
            subprocess.check_call(["7z", "x", "-y", f"-o{tx_out}", str(tx_pack)], stdout=subprocess.DEVNULL)
            exp06 = tx_out / "expandmd06.mix"
            if exp06.is_file():
                shutil.copy2(exp06, dst_raw / "expandSPAWN06.mix")


def main() -> int:
    ap = argparse.ArgumentParser(description="Fetch and sanitize iPad RA2 game assets for Simulator E2E.")
    ap.add_argument("--out-dir", required=True, help="Output directory for sanitized iPad game assets")
    ap.add_argument("--source-dir", default="", help="Optional existing local HTRA2Game directory")
    ap.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "ntdll1/ra2cloud"))
    ap.add_argument("--ghcr-tag", default="latest")
    ap.add_argument("--proxy", default=os.environ.get("INPUT_PROXY", os.environ.get("RA2OL_PROXY", "")))
    args = ap.parse_args()

    repo_root = Path(__file__).resolve().parents[3]
    packer = repo_root / "aot" / "tools" / "pack_ipad_assets.py"
    out_dir = Path(args.out_dir).resolve()

    missing_cached = check_required_present(out_dir)
    if not missing_cached:
        # Ensure per-match payloads and asset manifest do not collide with baked manifest.json
        for extra in ("manifest.json", "mp.dat", "spawner.xdp"):
            for child in list(out_dir.iterdir()):
                if child.name.lower() == extra:
                    child.unlink(missing_ok=True)
        log(f"Cache HIT: all 11 required iPad game assets already present in {out_dir}")
        return 0

    with tempfile.TemporaryDirectory(prefix="ra2-raw-assets-") as raw_tmp_str:
        if args.source_dir and Path(args.source_dir).is_dir() and not check_required_present(Path(args.source_dir)):
            raw_dir = Path(args.source_dir).resolve()
            log(f"Using provided local source directory: {raw_dir}")
        else:
            raw_dir = Path(raw_tmp_str) / "HTRA2Game"
            gh_token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
            gh_actor = os.environ.get("GITHUB_ACTOR") or ""
            if not fetch_from_ghcr(args.repo, args.ghcr_tag, gh_token, gh_actor, raw_dir):
                shutil.rmtree(raw_dir, ignore_errors=True)
                fetch_from_upstream(repo_root, args.proxy, raw_dir)

        missing_raw = check_required_present(raw_dir)
        if missing_raw:
            log(f"ERROR: missing required game files after fetch: {missing_raw}")
            return 2

        shutil.rmtree(out_dir, ignore_errors=True)
        out_dir.mkdir(parents=True, exist_ok=True)

        log("Running pack_ipad_assets.py sanitizer + credential scan...")
        subprocess.check_call([
            sys.executable,
            str(packer),
            "--source", str(raw_dir),
            "--fixtures", "",
            "--output-dir", str(out_dir),
            "--force",
        ])
        subprocess.check_call([
            sys.executable,
            str(packer),
            "--verify", str(out_dir),
        ])

    # Remove pack_ipad_assets.py's asset manifest.json (since RA2Assets.validate() expects
    # Documents/RA2/manifest.json to be the baked-image manifest) and omit loose mp.dat/spawner.xdp
    # so the E2E run exercises real MIX map extraction and rulesmd.ini -> spawner.xdp assembly.
    for remove_name in ("manifest.json", "mp.dat", "spawner.xdp"):
        for entry in list(out_dir.iterdir()):
            if entry.name.lower() == remove_name:
                entry.unlink(missing_ok=True)

    final_missing = check_required_present(out_dir)
    if final_missing:
        log(f"ERROR: sanitized output missing required files: {final_missing}")
        return 3

    total_bytes = sum(p.stat().st_size for p in out_dir.rglob("*") if p.is_file())
    log(f"Prepared clean iPad asset directory at {out_dir} ({total_bytes / 1048576.0:.1f} MiB)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
