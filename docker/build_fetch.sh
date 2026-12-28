#!/bin/bash
# build_fetch.sh - Run during 'docker build' to install HTEsport 1.1.1.0 and
# pre-install HTRA2Game from the official game.7z (no login required).
#
# No account is needed: HTRA2Game is downloaded directly from the official
# game.7z URL, assembled with the HTEsport resource packs, and registered in
# HKLM\\Software\\HTESport "GamePath" so the lobby treats it as installed.
# Optional proxy:
#   RA2OL_PROXY=http://[user:pass@]host:port or socks5://[user:pass@]host:port
#     (or a comma-separated ranked list; each is tried in order, then direct)
# Optional skip game download:
#   SKIP_GAME_DOWNLOAD=1 (only installs HTEsport 1.1.1.0; user downloads HTRA2Game via noVNC)
# Game archive URL override:
#   GAME_7Z_URL (default http://8.140.28.142:90/game.7z)
set -euo pipefail

WINE_PREFIX=/opt/wine-10.0
PREFIX=/opt/ra2ol/prefix
HT_DIR="$PREFIX/drive_c/HTEsport"
GAME_DIR="$PREFIX/drive_c/HTRA2Game"
TMPDIR="/tmp/ra2ol-build-fetch"
LOG_DIR="/tmp/ra2ol-build-logs"
mkdir -p "$TMPDIR" "$TMPDIR/updates" "$LOG_DIR" "$HT_DIR"

log() { printf '[build_fetch %s] %s\n' "$(date '+%F %T')" "$*"; }

# Track background PIDs for guaranteed cleanup
BG_PIDS=()
ADDED_HOSTS=0

cleanup() {
  set +e
  log "cleaning up background processes, temp files, and any test credentials..."
  for pid in "${BG_PIDS[@]:-}"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  WINEPREFIX="$PREFIX" "$WINE_PREFIX/bin/wineserver" -k 2>/dev/null || true
  WINEPREFIX="$PREFIX" "$WINE_PREFIX/bin/wineserver" -w 2>/dev/null || true

  # Wipe any saved login credentials / tokens / logs from the Wine prefix
  if [ -d "$HT_DIR" ]; then
    cat > "$HT_DIR/config.data" <<'CFG'
[Account]
LastUser=
LastPwd=
[Settings]
MultiClick=10
OldHT=
SkipScoreScreen=1
CFG
    rm -rf "$HT_DIR/Logs"/* "$HT_DIR/Temp"/* 2>/dev/null || true
  fi
  find "$PREFIX/drive_c/users" -type f \( -name 'user.config' -o -name '*.token' -o -name '*.dat' \) -delete 2>/dev/null || true

  # Remove temporary /etc/hosts entry if we added one
  if [ "$ADDED_HOSTS" = "1" ] && [ -w /etc/hosts ]; then
    sed -i '/127\.0\.0\.2[[:space:]]\+svr\.htplat\.com/d' /etc/hosts 2>/dev/null || true
  fi

  rm -rf "$TMPDIR" "$LOG_DIR"
  log "cleanup complete (zero test credentials retained)"
}
trap cleanup EXIT

# ---------- 1. Read optional proxy & credentials ----------
# RA2OL_PROXY may be one proxy or a comma/whitespace separated ranked list
# (as printed by docker/find_free_cn_proxy.py). Downloads try each proxy in
# order, resuming partial files, and finally fall back to direct download.
PROXY="${RA2OL_PROXY:-}"
PROXY_LIST=()
if [ -n "$PROXY" ]; then
  for p in ${PROXY//,/ }; do
    [ -n "$p" ] && PROXY_LIST+=("$p")
  done
fi
if [ "${#PROXY_LIST[@]}" -gt 0 ]; then
  log "using ${#PROXY_LIST[@]} build-time proxy candidate(s), direct download as last resort"
fi

CURL_COMMON=(-fL --connect-timeout 12 --speed-limit 20480 --speed-time 30)

# Expected magic by extension: 7z archives and PE installers.
expected_magic() {
  case "$1" in
    *.7z) printf '377abcaf271c' ;;
    *.exe) printf '4d5a' ;;
    *) printf '' ;;
  esac
}

file_magic_ok() {
  local f=$1 want=$2
  [ -s "$f" ] || return 1
  [ -z "$want" ] && return 0
  local got
  got="$(head -c 8 "$f" | od -An -tx1 | tr -d ' \n')"
  [[ "$got" == "$want"* ]]
}

# Try one route (proxy URL, or empty for direct) with resume + retries.
try_route() {
  local url=$1 dest=$2 proxy=$3 magic=$4 attempt rc
  local -a pargs=()
  [ -n "$proxy" ] && pargs=(--proxy "$proxy")
  for attempt in 1 2 3; do
    rc=0
    if [ -s "$dest.part" ] && file_magic_ok "$dest.part" "$magic"; then
      curl "${CURL_COMMON[@]}" "${pargs[@]}" -C - -o "$dest.part" "$url" || rc=$?
    else
      rm -f "$dest.part"
      curl "${CURL_COMMON[@]}" "${pargs[@]}" -o "$dest.part" "$url" || rc=$?
    fi
    if [ "$rc" -eq 33 ] || [ "$rc" -eq 36 ]; then
      # Resume not supported by this route: restart from scratch.
      rm -f "$dest.part"
      rc=0
      curl "${CURL_COMMON[@]}" "${pargs[@]}" -o "$dest.part" "$url" || rc=$?
    fi
    if [ "$rc" -eq 0 ] && file_magic_ok "$dest.part" "$magic"; then
      return 0
    fi
    if [ -s "$dest.part" ] && ! file_magic_ok "$dest.part" "$magic"; then
      log "route returned non-archive content for $(basename "$dest"); discarding"
      rm -f "$dest.part"
    fi
    log "attempt ${attempt}/3 failed for $(basename "$dest") (curl rc=${rc}) via $([ -n "$proxy" ] && echo proxy || echo direct)"
    sleep 2
  done
  return 1
}

download() {
  local url=$1 dest=$2 magic p
  magic="$(expected_magic "$dest")"
  log "downloading $(basename "$dest")"
  rm -f "$dest.part"
  for p in "${PROXY_LIST[@]:-}"; do
    [ -z "$p" ] && continue
    if try_route "$url" "$dest" "$p" "$magic"; then
      mv "$dest.part" "$dest"
      log "downloaded $(basename "$dest") ($(stat -c %s "$dest") bytes) via proxy"
      return 0
    fi
    log "proxy route failed for $(basename "$dest"); trying next route (partial kept for resume)"
  done
  if try_route "$url" "$dest" "" "$magic"; then
    mv "$dest.part" "$dest"
    log "downloaded $(basename "$dest") ($(stat -c %s "$dest") bytes) direct"
    return 0
  fi
  log "ERROR: all routes failed for $(basename "$dest")"
  rm -f "$dest.part"
  return 1
}

# ---------- 2. Download & assemble official HTEsport 1.1.1.0 ----------
download "https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe" "$TMPDIR/htesport.beta.1.0.1.1.exe"

mkdir -p "$TMPDIR/x_beta"
if ! (cd "$TMPDIR/x_beta" && innoextract -e "$TMPDIR/htesport.beta.1.0.1.1.exe" >"$LOG_DIR/innoextract.log" 2>&1); then
  log "ERROR: innoextract failed to unpack HTEsport installer"
  innoextract --version || true
  cat "$LOG_DIR/innoextract.log" || true
  exit 1
fi
if [ ! -f "$TMPDIR/x_beta/app/HTEsport.Client.exe" ]; then
  log "ERROR: extracted HTEsport.Client.exe not found under $TMPDIR/x_beta/app"
  cat "$LOG_DIR/innoextract.log" || true
  exit 1
fi

while read -r url; do
  [ -z "$url" ] && continue
  download "$url" "$TMPDIR/updates/$(basename "$url")"
done << 'EOF'
http://update.htplat.com/30/PickBox50.7z
http://update.htplat.com/30/pnew39.7z
http://update.htplat.com/33/ares221.7z
http://update.htplat.com/36/cncddraw92.7z
http://update.htplat.com/37/pother58.7z
http://update.htplat.com/42/p4030.7z
http://update.htplat.com/46/InstallMN62.7z
http://update.htplat.com/50/HTEsport.Client17.7z
http://update.htplat.com/50/InstallMN271.7z
EOF

mkdir -p "$TMPDIR/x_all"
cp -a "$TMPDIR/x_beta/app/." "$TMPDIR/x_all/"
for z in "$TMPDIR"/updates/*.7z; do
  7z x -y -o"$TMPDIR/x_all" "$z" >/dev/null
done

cp -a "$TMPDIR/x_all/." "$HT_DIR/"
log "HTEsport 1.1.1.0 installed to $HT_DIR"
md5sum "$HT_DIR/HTEsport.Client.exe"

# ---------- 3. Pre-install HTRA2Game from the official game.7z (no login) ----------
# HTEsport decides whether the game is installed from the registry value
# HKLM\Software\HTESport "GamePath" (REG_SZ). When it is empty, the lobby shows
# the first-run game-not-found / download-from-network prompt even if
# C:\HTRA2Game exists. (config.data is a plain CRLF INI, but its GamePath entry
# is not what the lobby checks.)
GAME_7Z_URL="${GAME_7Z_URL:-http://8.140.28.142:90/game.7z}"

write_clean_config() {
  cat > "$HT_DIR/config.data" <<'CFG'
[Settings]
MultiClick=10
OldHT=
SkipScoreScreen=1
[Account]
LastUser=
LastPwd=
CFG
}

register_game_path() {
  WINEPREFIX="$PREFIX" WINEDEBUG=-all "$WINE_PREFIX/bin/wine" reg add \
    'HKLM\Software\HTESport' /v GamePath /t REG_SZ /d 'C:\HTRA2Game' /f >/dev/null
  WINEPREFIX="$PREFIX" "$WINE_PREFIX/bin/wineserver" -w 2>/dev/null || true
  if grep -q '"GamePath"="C:\\\\HTRA2Game"' "$PREFIX/system.reg"; then
    log "registered HKLM\\Software\\HTESport GamePath=C:\\HTRA2Game"
  else
    log "ERROR: failed to register GamePath in the Wine registry"
    return 1
  fi
}

if [ "${SKIP_GAME_DOWNLOAD:-0}" = "1" ]; then
  log "SKIP_GAME_DOWNLOAD=1: skipping HTRA2Game fetch during build (download via noVNC on first run)"
  exit 0
fi

log "downloading HTRA2Game from ${GAME_7Z_URL} (no login required)"
download "$GAME_7Z_URL" "$TMPDIR/game.7z"

mkdir -p "$GAME_DIR"
7z x -y -o"$GAME_DIR" "$TMPDIR/game.7z" >/dev/null
rm -f "$TMPDIR/game.7z"
log "game.7z extracted to $GAME_DIR"

RES="$HT_DIR/RA2/Res"
for pack in InstallN.dat InstallMN.dat InstallMN2.dat ares2.dat cncddraw.dat; do
  if [ ! -f "$RES/$pack" ]; then
    log "ERROR: missing HTEsport resource pack $RES/$pack"
    exit 1
  fi
  7z x -y -o"$GAME_DIR" "$RES/$pack" >/dev/null
  log "overlaid $pack"
done

TX="$HT_DIR/RA2/Map/Packge/tx.ra2pk"
if [ -f "$TX" ]; then
  mkdir -p "$TMPDIR/tx"
  7z x -y -o"$TMPDIR/tx" "$TX" >/dev/null
  if [ -f "$TMPDIR/tx/expandmd06.mix" ]; then
    cp -f "$TMPDIR/tx/expandmd06.mix" "$GAME_DIR/expandSPAWN06.mix"
    log "installed expandSPAWN06.mix from tx.ra2pk"
  else
    log "WARN: expandmd06.mix not found inside tx.ra2pk"
  fi
else
  log "WARN: $TX not found; expandSPAWN06.mix not installed"
fi

missing=0
for f in gamemd-spawn.exe HTEsport.dll ra2.mix ra2md.mix game.fnt spawner2.xdp RA2MD.INI; do
  if [ -s "$GAME_DIR/$f" ]; then
    log "verified $f ($(stat -c %s "$GAME_DIR/$f") bytes)"
  else
    log "ERROR: required game file missing or empty: $GAME_DIR/$f"
    missing=1
  fi
done
if [ "$missing" != "0" ]; then
  exit 1
fi
md5sum "$GAME_DIR/gamemd-spawn.exe"

register_game_path
write_clean_config
log "HTRA2Game pre-installed and registered ($(du -sh "$GAME_DIR" | cut -f1))"
