#!/bin/sh
# One-command 0-OOS regression for AOT changes:
#   1. Wine (p1) vs aot-x86_64 (p2), surrender after 25 s
#   2. aot-x86_64 (p1) vs aot-aarch64 (p2, qemu-aarch64), natural finish
# They run one after another (qemu-aarch64 starves and misses the handshake when
# another match runs in parallel), on free UDP/game ports picked at start.
# Do not run perf measurements at the same time.
# Usage: regress_0oos.sh [x86_64_runner] [aarch64_runner]
#   defaults: /workspace/ra2-build/bin/{x86_64,aarch64}/ra2_aot_runner
# Env: RA2_MAP, RA2_BAKED_DIR, RA2_WINE_PREFIX_TEMPLATE, RA2_REGRESS_DIR (work root).
# AOT sides run with RA2_AUTO_DISMISS_SCORE=1 so they do not wait on the score screen.
# Prints one line per match and a final "0-OOS regression: PASS|FAIL"; exit 0 on PASS.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
X86=${1:-/workspace/ra2-build/bin/x86_64/ra2_aot_runner}
A64=${2:-/workspace/ra2-build/bin/aarch64/ra2_aot_runner}
MAP=${RA2_MAP:-/workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}
PREFIX=${RA2_WINE_PREFIX_TEMPLATE:-/workspace/ra2-dl/prefix-test2}
ROOT=${RA2_REGRESS_DIR:-$(mktemp -d /tmp/regress_0oos.XXXXXX)}
mkdir -p "$ROOT"
export PATH=/opt/wine-10.0/bin:$PATH
for f in "$X86" "$A64"; do [ -x "$f" ] || { echo "runner not executable: $f"; echo "0-OOS regression: FAIL"; exit 2; }; done
# Pick 2 free UDP tunnel ports and 4 free UDP game ports (kept apart from each other).
set -- $(python3 - <<'PY'
import socket
socks, ports = [], []
while len(ports) < 6:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("0.0.0.0", 0))
    p = s.getsockname()[1]
    if 20000 <= p <= 60000: ports.append(p)
    socks.append(s)
print(*ports)
PY
)
U1=$1 G1A=$2 G1B=$3 U2=$4 G2A=$5 G2B=$6
COMMON="--map $MAP --aot-split-user-dir --aot-user-dir-args=--user-dir --auto-exit-score --runner-x86-64 $X86 --runner-aarch64 $A64"
nice -n 5 python3 "$HERE/run_match.py" --p1 wine --p2 aot-x86_64 $COMMON \
  --wine-prefix-template "$PREFIX" --udp-port "$U1" --port1 "$G1A" --port2 "$G1B" \
  --start-delay 5 --timeout 300 --settle-grace 15 --surrender-after 25 --surrender-side p1 \
  --work-dir "$ROOT/wine_vs_x86" > "$ROOT/wine_vs_x86.log" 2>&1
nice -n 5 python3 "$HERE/run_match.py" --p1 aot-x86_64 --p2 aot-aarch64 $COMMON \
  --udp-port "$U2" --port1 "$G2A" --port2 "$G2B" \
  --start-delay 18 --timeout 1200 --settle-grace 20 \
  --work-dir "$ROOT/x86_vs_a64" > "$ROOT/x86_vs_a64.log" 2>&1
python3 - "$ROOT" <<'PY'
import json, os, sys
root = sys.argv[1]; allok = True
for name in ("wine_vs_x86", "x86_vs_a64"):
    p = os.path.join(root, name, "summary.json")
    if not os.path.exists(p):
        print(f"FAIL {name}: no summary.json (see {root}/{name}.log)"); allok = False; continue
    j = json.load(open(p)); t = j.get("tunnel") or {}; why = []
    if not j.get("ok"): why.append("ok=false")
    if j.get("outcome") != "settled": why.append(f"outcome={j.get('outcome')}")
    sides = []
    for s, v in sorted(j.get("sides", {}).items()):
        st = v.get("stats") or {}
        if v.get("exit_code") != 0: why.append(f"{s} exit={v.get('exit_code')}")
        if st.get("oosy") != 0: why.append(f"{s} OOSY={st.get('oosy')}")
        if not st.get("size"): why.append(f"{s} no stats.dmp")
        if v.get("done_http_status") != 200: why.append(f"{s} /api/done={v.get('done_http_status')}")
        sides.append(f"{s}={v.get('kind')}:exit={v.get('exit_code')},OOSY={st.get('oosy')},stats={st.get('size')}B,dura={st.get('dura')},done={v.get('done_http_status')}")
    if t.get("udp_packets_dropped"): why.append(f"udp_dropped={t.get('udp_packets_dropped')}")
    ok = not why; allok &= ok
    print(f"{'PASS' if ok else 'FAIL'} {name}: {j.get('duration_sec')}s udp={t.get('udp_packets_received')}/{t.get('udp_packets_forwarded')}/drop{t.get('udp_packets_dropped')} "
          + " ".join(sides) + ("" if ok else "  <- " + "; ".join(why)))
print(f"work dir: {root}")
print("0-OOS regression: " + ("PASS" if allok else "FAIL"))
sys.exit(0 if allok else 1)
PY
