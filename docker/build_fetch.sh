#!/bin/bash
# build_fetch.sh - Run during 'docker build' to install HTEsport 1.1.1.0 and
# optionally log in with a build-time test account to fetch HTRA2Game.
#
# Credentials (ONLY used during build, wiped before the RUN layer finishes):
#   Preferred: Docker BuildKit secrets /run/secrets/ra2ol_user and /run/secrets/ra2ol_pass
#   Fallback:  env RA2OL_BUILD_USER / RA2OL_BUILD_PASS (not recommended; visible in build args)
# Optional proxy:
#   RA2OL_PROXY=http://[user:pass@]host:port or socks5://[user:pass@]host:port
#     (or a comma-separated ranked list; each is tried in order, then direct)
# Optional skip game download:
#   SKIP_GAME_DOWNLOAD=1 (only installs HTEsport 1.1.1.0; user downloads HTRA2Game via noVNC)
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

BUILD_USER=""
BUILD_PASS=""
if [ -s /run/secrets/ra2ol_user ]; then
  BUILD_USER="$(tr -d '\r\n' < /run/secrets/ra2ol_user)"
elif [ -n "${RA2OL_BUILD_USER:-}" ]; then
  BUILD_USER="$RA2OL_BUILD_USER"
fi
if [ -s /run/secrets/ra2ol_pass ]; then
  BUILD_PASS="$(tr -d '\r\n' < /run/secrets/ra2ol_pass)"
elif [ -n "${RA2OL_BUILD_PASS:-}" ]; then
  BUILD_PASS="$RA2OL_BUILD_PASS"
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

# ---------- 3. Optionally fetch HTRA2Game via headless HTEsport login ----------
if [ "${SKIP_GAME_DOWNLOAD:-0}" = "1" ]; then
  log "SKIP_GAME_DOWNLOAD=1: skipping HTRA2Game fetch during build (download via noVNC on first run)"
  exit 0
fi

if [ -z "$BUILD_USER" ] || [ -z "$BUILD_PASS" ]; then
  log "No build-time test account provided (ra2ol_user / ra2ol_pass); skipping HTRA2Game fetch."
  log "You can either rebuild with BuildKit secrets, or download HTRA2Game interactively in noVNC."
  exit 0
fi

log "starting headless Xvfb + HTEsport login flow to fetch HTRA2Game..."

# Optional proxy forwarder for svr.htplat.com:17411
if [ -n "$PROXY" ]; then
  if grep -qE '^127\.0\.0\.2[[:space:]]+svr\.htplat\.com' /etc/hosts; then
    :
  elif [ -w /etc/hosts ] && echo '127.0.0.2 svr.htplat.com' >> /etc/hosts 2>/dev/null; then
    ADDED_HOSTS=1
  else
    # BuildKit mounts /etc/hosts read-only: don't abort the build. The lobby
    # forwarder is then unreachable by name, so the optional HTRA2Game fetch may
    # fall back to a direct lobby connection (it only warns on failure).
    log "WARN: cannot map svr.htplat.com to 127.0.0.2 (/etc/hosts read-only); continuing without lobby forwarder mapping"
  fi
  printf '%s\n' "${PROXY_LIST[@]}" > "$TMPDIR/proxies.txt"
  python3 /opt/ra2ol/fwd_proxy.py \
    --listen 127.0.0.2:17411 \
    --target svr.htplat.com:17411 \
    --proxies "$TMPDIR/proxies.txt" \
    --log "$LOG_DIR/fwd_proxy.log" &
  BG_PIDS+=($!)
  sleep 1
fi

export DISPLAY=:98
Xvfb :98 -screen 0 1280x800x24 -ac +extension GLX +render >"$LOG_DIR/xvfb.log" 2>&1 &
BG_PIDS+=($!)
sleep 1

fluxbox >"$LOG_DIR/fluxbox.log" 2>&1 &
BG_PIDS+=($!)
sleep 1

# Launch HTEsport.Client.exe
(
  cd "$HT_DIR"
  WINEPREFIX="$PREFIX" DISPLAY=:98 LANG=zh_CN.UTF-8 LC_ALL=zh_CN.UTF-8 WINEDEBUG=-all \
    "$WINE_PREFIX/bin/wine" HTEsport.Client.exe >"$LOG_DIR/htesport.log" 2>&1
) &
BG_PIDS+=($!)

# Wait for the HTEsport login window to appear (up to 60s)
WIN_ID=""
for _ in $(seq 1 60); do
  WIN_ID="$(DISPLAY=:98 xdotool search --onlyvisible --class "htesport" 2>/dev/null | head -n 1 || true)"
  if [ -z "$WIN_ID" ]; then
    WIN_ID="$(DISPLAY=:98 xdotool search --onlyvisible --name "鸿图" 2>/dev/null | head -n 1 || true)"
  fi
  [ -n "$WIN_ID" ] && break
  sleep 1
done

if [ -z "$WIN_ID" ]; then
  log "WARN: HTEsport login window did not appear within 60s; skipping automated game fetch."
  exit 0
fi

log "found HTEsport window id=$WIN_ID; submitting build-time test account..."
sleep 3
DISPLAY=:98 xdotool windowactivate --sync "$WIN_ID" 2>/dev/null || true

# Query window geometry so clicks are relative to the login window
eval "$(DISPLAY=:98 xdotool getwindowgeometry --shell "$WIN_ID")"
# Approximate coordinates of username input, password input, and login button in HTEsport 1.1.1.0 WPF window
UX=$((X + WIDTH * 50 / 100))
UY=$((Y + HEIGHT * 44 / 100))
PX=$((X + WIDTH * 50 / 100))
PY=$((Y + HEIGHT * 54 / 100))
LX=$((X + WIDTH * 50 / 100))
LY=$((Y + HEIGHT * 68 / 100))

DISPLAY=:98 xdotool mousemove "$UX" "$UY" click 1 sleep 0.3
DISPLAY=:98 xdotool key --clearmodifiers ctrl+a BackSpace
DISPLAY=:98 xdotool type --delay 30 -- "$BUILD_USER"
sleep 0.3

DISPLAY=:98 xdotool mousemove "$PX" "$PY" click 1 sleep 0.3
DISPLAY=:98 xdotool key --clearmodifiers ctrl+a BackSpace
DISPLAY=:98 xdotool type --delay 30 -- "$BUILD_PASS"
sleep 0.3

DISPLAY=:98 xdotool mousemove "$LX" "$LY" click 1
DISPLAY=:98 xdotool key Return

# Wait up to 30s for login confirmation in client logs
LOGIN_OK=0
for _ in $(seq 1 30); do
  if grep -qs "登录成功" "$HT_DIR/Logs/"*.log 2>/dev/null; then
    LOGIN_OK=1
    break
  fi
  sleep 1
done

if [ "$LOGIN_OK" = "1" ]; then
  log "login succeeded; attempting to trigger first-run '从网络下载' for HTRA2Game..."
  sleep 3
  # Click "从网络下载" button in the first-run dialog (center-right area)
  DL_WIN="$(DISPLAY=:98 xdotool search --onlyvisible --name ".*下载.*|.*游戏.*|.*鸿图.*" 2>/dev/null | tail -n 1 || echo "$WIN_ID")"
  eval "$(DISPLAY=:98 xdotool getwindowgeometry --shell "$DL_WIN")"
  DISPLAY=:98 xdotool windowactivate --sync "$DL_WIN" 2>/dev/null || true
  DISPLAY=:98 xdotool mousemove $((X + WIDTH * 50 / 100)) $((Y + HEIGHT * 60 / 100)) click 1

  # Wait up to 10 minutes for gamemd-spawn.exe to appear in C:\HTRA2Game
  for i in $(seq 1 300); do
    if [ -f "$GAME_DIR/gamemd-spawn.exe" ]; then
      log "HTRA2Game downloaded successfully ($GAME_DIR/gamemd-spawn.exe present)!"
      md5sum "$GAME_DIR/gamemd-spawn.exe"
      break
    fi
    if [ $((i % 15)) -eq 0 ]; then
      log "waiting for HTRA2Game download... (${i}x2s)"
    fi
    sleep 2
  done
else
  log "WARN: automated login did not confirm within 30s (UI layout or network/proxy issue)."
fi

if [ ! -f "$GAME_DIR/gamemd-spawn.exe" ]; then
  log "WARN: HTRA2Game not yet present after build-time fetch."
  log "Image still has HTEsport 1.1.1.0 + Wine 10.0 + Redis shim ready; click '从网络下载' once in noVNC after starting the container."
fi
