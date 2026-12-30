#!/bin/bash
# entrypoint.sh - Runtime entrypoint for the RA2OL lobby Docker container (prefix2).
# Supports two transport modes:
#   RA2OL_TRANSPORT=http  (default) - Single HTTP port ($PORT / $NOVNC_PORT, default 6080)
#       serves BOTH noVNC (/) and the game-side HTTP API (/api/launch, /api/done/<id>),
#       backed by a built-in local redis-server inside the container. Zero external Redis needed!
#   RA2OL_TRANSPORT=redis - Wine builtin shim connects directly to external RA2OL_REDIS_HOST:PORT.
set -euo pipefail

WINE_PREFIX=/opt/wine-10.0
PREFIX=/opt/ra2ol/prefix
HT_DIR="$PREFIX/drive_c/HTEsport"
LOG_DIR=/var/log/ra2ol
mkdir -p "$LOG_DIR"

export DISPLAY="${DISPLAY:-:99}"
export LANG=zh_CN.UTF-8
export LC_ALL=zh_CN.UTF-8
export WINEPREFIX="$PREFIX"
export WINEDLLPATH=/opt/ra2ol/wine_shims
export WINEDEBUG="${WINEDEBUG:--all}"

TRANSPORT="${RA2OL_TRANSPORT:-http}"
# Support PaaS standard PORT env var (e.g. Render, Railway, Fly, Zeabur, Sealos)
HTTP_PORT="${PORT:-${NOVNC_PORT:-6080}}"
VNC_PORT="${VNC_PORT:-5900}"
WS_PORT="${WS_PORT:-6082}"
BRIDGE_PORT="${BRIDGE_PORT:-6081}"

export RA2OL_REDIS_QUEUE="${RA2OL_REDIS_QUEUE:-ra2ol:launch}"
export RA2OL_SHIM_LOG="${RA2OL_SHIM_LOG:-Z:\\var\\log\\ra2ol\\shim_wrapper.log}"
export RA2OL_API_TOKEN="${RA2OL_API_TOKEN:-}"

if [ "$TRANSPORT" = "http" ]; then
  # In built-in HTTP bridge mode, the shim talks to container-local Redis on 127.0.0.1:6379
  export RA2OL_REDIS_HOST="127.0.0.1"
  export RA2OL_REDIS_PORT="6379"
  export RA2OL_REDIS_USERNAME=""
  export RA2OL_REDIS_PASSWORD=""
else
  export RA2OL_REDIS_HOST="${RA2OL_REDIS_HOST:-127.0.0.1}"
  export RA2OL_REDIS_PORT="${RA2OL_REDIS_PORT:-6379}"
  export RA2OL_REDIS_USERNAME="${RA2OL_REDIS_USERNAME:-}"
  export RA2OL_REDIS_PASSWORD="${RA2OL_REDIS_PASSWORD:-}"
fi

SCREEN_WIDTH="${SCREEN_WIDTH:-1280}"
SCREEN_HEIGHT="${SCREEN_HEIGHT:-800}"
SCREEN_DEPTH="${SCREEN_DEPTH:-24}"
VNC_PASSWORD="${VNC_PASSWORD:-}"
PROXY="${RA2OL_PROXY:-${HTTP_PROXY:-}}"
AUTO_RESTART_LOBBY="${AUTO_RESTART_LOBBY:-1}"

log() { printf '[ra2ol-lobby %s] %s\n' "$(date '+%F %T')" "$*"; }

STOPPING=0
PIDS=()
cleanup() {
  STOPPING=1
  log "shutting down..."
  "$WINE_PREFIX/bin/wineserver" -k 2>/dev/null || true
  nginx -s stop 2>/dev/null || true
  for p in "${PIDS[@]:-}"; do
    kill "$p" 2>/dev/null || true
  done
  exit 0
}
trap cleanup SIGTERM SIGINT

# 1. Start Xvfb
log "starting Xvfb on $DISPLAY (${SCREEN_WIDTH}x${SCREEN_HEIGHT}x${SCREEN_DEPTH})"
Xvfb "$DISPLAY" -screen 0 "${SCREEN_WIDTH}x${SCREEN_HEIGHT}x${SCREEN_DEPTH}" -ac +extension GLX +render >"$LOG_DIR/xvfb.log" 2>&1 &
PIDS+=($!)
sleep 1

# 2. Start Fluxbox window manager
log "starting fluxbox"
fluxbox >"$LOG_DIR/fluxbox.log" 2>&1 &
PIDS+=($!)
sleep 0.5

# 3. Start x11vnc (bound to localhost; exposed via websockify + nginx)
VNC_AUTH_ARGS=(-nopw)
if [ -n "$VNC_PASSWORD" ]; then
  mkdir -p /root/.vnc
  x11vnc -storepasswd "$VNC_PASSWORD" /root/.vnc/passwd >/dev/null 2>&1
  chmod 600 /root/.vnc/passwd
  VNC_AUTH_ARGS=(-rfbauth /root/.vnc/passwd)
  log "starting x11vnc on 127.0.0.1:$VNC_PORT (password protected)"
else
  log "starting x11vnc on 127.0.0.1:$VNC_PORT (no password; set VNC_PASSWORD to protect)"
fi
x11vnc -listen 127.0.0.1 -display "$DISPLAY" -rfbport "$VNC_PORT" -forever -shared -noxdamage "${VNC_AUTH_ARGS[@]}" >"$LOG_DIR/x11vnc.log" 2>&1 &
PIDS+=($!)
sleep 0.5

# 4. Start websockify on 127.0.0.1:$WS_PORT -> 127.0.0.1:$VNC_PORT
log "starting websockify on 127.0.0.1:$WS_PORT -> 127.0.0.1:$VNC_PORT"
websockify "127.0.0.1:$WS_PORT" "127.0.0.1:$VNC_PORT" >"$LOG_DIR/websockify.log" 2>&1 &
PIDS+=($!)

# 5. Transport setup
if [ "$TRANSPORT" = "http" ]; then
  log "RA2OL_TRANSPORT=http -> starting container-local redis-server + http_bridge.py"
  redis-server --bind 127.0.0.1 --port 6379 --save "" --appendonly no --dir /tmp >"$LOG_DIR/redis-local.log" 2>&1 &
  PIDS+=($!)
  sleep 0.5
  python3 /opt/ra2ol/http_bridge.py \
    --bind 127.0.0.1 \
    --port "$BRIDGE_PORT" \
    --redis-host 127.0.0.1 \
    --redis-port 6379 \
    --queue "$RA2OL_REDIS_QUEUE" >"$LOG_DIR/http_bridge.log" 2>&1 &
  # The bridge reads RA2OL_API_TOKEN from its environment (not visible in ps).
  PIDS+=($!)
  sleep 0.5
else
  log "RA2OL_TRANSPORT=redis -> external Redis ${RA2OL_REDIS_HOST}:${RA2OL_REDIS_PORT} (queue=${RA2OL_REDIS_QUEUE})"
fi

# 6. Configure and start nginx on single HTTP port ($HTTP_PORT)
cat > /etc/nginx/sites-available/default <<EOF
# API access logs omit query strings, which must never be used to carry credentials.
log_format ra2ol_api '\$remote_addr [\$time_local] "\$request_method \$uri \$server_protocol" '
                    '\$status \$body_bytes_sent';

server {
    listen ${HTTP_PORT} default_server;
    listen [::]:${HTTP_PORT} default_server;
    server_name _;

    client_max_body_size 16m;

    # Game-side HTTP bridge API
    location /api/ {
        proxy_pass http://127.0.0.1:${BRIDGE_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header Authorization \$http_authorization;
        proxy_set_header X-Token \$http_x_token;
        proxy_connect_timeout 10s;
        proxy_read_timeout 120s;
        proxy_send_timeout 120s;
        proxy_buffering off;
        access_log /var/log/nginx/access.log ra2ol_api;
        error_log /var/log/nginx/error.log crit;
    }

    # noVNC WebSocket endpoint
    location /websockify {
        proxy_pass http://127.0.0.1:${WS_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }

    # noVNC static web UI
    location = / {
        absolute_redirect off;
        return 302 /vnc.html?autoconnect=1&resize=scale;
    }

    location / {
        root /usr/share/novnc;
        index vnc.html;
        try_files \$uri \$uri/ =404;
    }
}
EOF

log "starting nginx reverse proxy on port $HTTP_PORT (noVNC + /api/*)"
nginx -g 'daemon off;' >"$LOG_DIR/nginx.log" 2>&1 &
PIDS+=($!)

# 7. Optional proxy forwarder for svr.htplat.com:17411
if [ -n "$PROXY" ]; then
  log "RA2OL_PROXY is set -> mapping svr.htplat.com to 127.0.0.2 and starting fwd_proxy.py"
  if ! grep -qE '^127\.0\.0\.2[[:space:]]+svr\.htplat\.com' /etc/hosts; then
    echo '127.0.0.2 svr.htplat.com' >> /etc/hosts
  fi
  RA2OL_FWD_PROXY="$PROXY" python3 /opt/ra2ol/fwd_proxy.py \
    --listen 127.0.0.2:17411 \
    --target svr.htplat.com:17411 \
    --log "$LOG_DIR/fwd_proxy.log" &
  PIDS+=($!)
  sleep 1
  if ! ss -ltn | grep -q '127\.0\.0\.2:17411'; then
    log "ERROR: fwd_proxy.py failed to listen on 127.0.0.2:17411"
    cat "$LOG_DIR/fwd_proxy.log" || true
    exit 1
  fi
else
  log "RA2OL_PROXY not set -> direct connection to svr.htplat.com:17411"
fi

# 7b. If HTRA2Game is baked in (or was downloaded earlier) but the lobby has no
# registered game path, register C:\HTRA2Game so HTEsport skips the first-run
# "download game" prompt. HTEsport reads HKLM\Software\HTESport "GamePath".
GAME_DIR="$PREFIX/drive_c/HTRA2Game"
if [ -s "$GAME_DIR/gamemd-spawn.exe" ]; then
  if grep -q '"GamePath"="C:\\\\HTRA2Game"' "$PREFIX/system.reg" 2>/dev/null; then
    log "HTEsport GamePath already registered (C:\HTRA2Game)"
  else
    "$WINE_PREFIX/bin/wine" reg add 'HKLM\Software\HTESport' /v GamePath /t REG_SZ /d 'C:\HTRA2Game' /f >/dev/null 2>&1 || true
    "$WINE_PREFIX/bin/wineserver" -w 2>/dev/null || true
    log "registered HTEsport GamePath=C:\HTRA2Game"
  fi
fi

# 8. Ensure gamemd-spawn.exe DllOverrides is present (safe if prefix is mounted as a volume)
"$WINE_PREFIX/bin/wine" reg add \
  'HKCU\Software\Wine\AppDefaults\gamemd-spawn.exe\DllOverrides' \
  /v htesport /t REG_SZ /d builtin /f >/dev/null 2>&1 || true

log "============================================================"
log "RA2OL 大厅容器已就绪！"
log "  noVNC 地址 : http://<你的域名或IP>:${HTTP_PORT}/vnc.html"
if [ "$TRANSPORT" = "http" ]; then
  log "  传输模式   : HTTP 内置桥接（单端口，无需外部 Redis）"
  log "  API 地址   : http://<你的域名或IP>:${HTTP_PORT}/api/launch"
  log "  API Token  : $([ -n "$RA2OL_API_TOKEN" ] && echo '已开启' || echo '未设置（公网部署强烈建议设置 RA2OL_API_TOKEN）')"
else
  log "  传输模式   : 外部 Redis (${RA2OL_REDIS_HOST}:${RA2OL_REDIS_PORT}, 队列: ${RA2OL_REDIS_QUEUE}, 认证: $([ -n "$RA2OL_REDIS_PASSWORD" ] && echo '已开启' || echo '无'))"
fi
log "  代理模式   : $([ -n "$PROXY" ] && echo '已启用 (127.0.0.2:17411 转发)' || echo '直连')"
log "  空壳日志   : /var/log/ra2ol/shim_wrapper.log"
log "============================================================"

# 9. Launch HTEsport.Client.exe
if [ ! -f "$HT_DIR/HTEsport.Client.exe" ]; then
  log "WARN: $HT_DIR/HTEsport.Client.exe not found."
  log "This image was likely built with FETCH_GAME=0 (base image without lobby/game files)."
  log "noVNC (/vnc.html) and HTTP bridge (/api/health) remain available."
  log "Rebuild with --build-arg FETCH_GAME=1, or install HTEsport into the Wine prefix, to start the lobby."
  while [ "$STOPPING" = "0" ]; do
    sleep 30
  done
  exit 0
fi

while [ "$STOPPING" = "0" ]; do
  log "launching HTEsport.Client.exe..."
  (
    cd "$HT_DIR"
    "$WINE_PREFIX/bin/wine" HTEsport.Client.exe >>"$LOG_DIR/htesport.log" 2>&1
  ) || true
  if [ "$STOPPING" != "0" ] || [ "$AUTO_RESTART_LOBBY" != "1" ]; then
    break
  fi
  log "HTEsport.Client.exe exited; restarting in 3s..."
  sleep 3
done
