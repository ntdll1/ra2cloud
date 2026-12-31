#!/bin/sh
# One-command regression for /api/done on both sides of the bridge.
#   1. docker/http_bridge.py: stats_dmp / legacy stats.dmp / empty stats (fake Redis)
#   2. runtime/ra2_bridge_client.c against lobby/lan_lobby.py
#   3. protocol edge cases: 204 long poll, 401, refused/dropped/truncated/silent
#      servers, SIGPIPE safety, chunked bodies, partial jobs, non-loopback and
#      IPv6 hosts + Host header, non-zero rc reporting, two consecutive jobs
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
rc=0
echo "== http_bridge.py /api/done =="
PYTHONDONTWRITEBYTECODE=1 python3 "$ROOT/docker/test_http_bridge_done.py" || rc=1
echo "== ra2_bridge_client.c vs lobby/lan_lobby.py =="
PYTHONDONTWRITEBYTECODE=1 python3 "$HERE/test_bridge_done.py" || rc=1
echo "== bridge protocol edge cases =="
PYTHONDONTWRITEBYTECODE=1 python3 "$HERE/test_bridge_edges.py" || rc=1
echo "== bridge deployment and cmd encoding =="
PYTHONDONTWRITEBYTECODE=1 python3 "$HERE/test_bridge_deploy.py" || rc=1
echo "== dual-arch AOT bridge runner =="
PYTHONDONTWRITEBYTECODE=1 python3 "$HERE/test_aot_bridge_runner.py" || rc=1
echo "== LAN lobby Web UI =="
PYTHONDONTWRITEBYTECODE=1 python3 "$ROOT/lobby/test_lan_lobby.py" || rc=1
if [ "$rc" -eq 0 ]; then echo "bridge regression: PASS"; else echo "bridge regression: FAIL"; fi
exit "$rc"
