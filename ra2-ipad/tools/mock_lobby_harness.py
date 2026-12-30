#!/usr/bin/env python3
"""
Local Mock Lobby HTTP Bridge + CnCNet/RA2OL UDP Tunnel Relay for RA2 iPad AOT testing.

Implements the exact ra2cloud single-port HTTP bridge contract:
  - GET  /                        -> built-in zero-dependency Web UI
  - GET  /api/health
  - GET  /api/launch?timeout=25   -> 204 or 200 JSON (optional gzip)
                                     {"job_id", "cmd" (Base64), "files": {"spawn.ini", "mp.dat", "spawner.xdp"}}
  - GET  /api/launch?timeout=25&client_id=<id>
                                  -> directed claim: only jobs enqueued with target=<id>
  - POST /api/done/<job_id>       -> {"rc": int, "stats_dmp": "<base64>"} (legacy "stats.dmp" accepted)
  - GET  /api/results             -> recorded /api/done results
  - POST /api/enqueue             -> (test helper) enqueue a launch job on demand.
                                     Body may be raw spawn.ini (legacy) or JSON
                                     {"target", "spawn_ini" | "spawn_ini_b64", "files", "cmd"}.
                                     /api/enqueue takes cmd as a plain command line and the
                                     harness encodes it as Base64, like the real lobby shim.
                                     Missing mp.dat / spawner.xdp are taken from the game dir.
  - GET  /api/ui/state            -> runtime config, discovered presets/maps, tunnel stats, results
  - GET  /api/ui/preset?path=...  -> read a fixture .ini preset inside fixture_dir
  - POST /api/ui/config           -> update runtime config (game_dir, map_name, spawn_ini,
                                     fixture_dir, udp_host, udp_port, token)
  - POST /api/ui/clear            -> clear queued jobs and/or recorded results

Also runs a local CnCNet/RA2OL UDP tunnel relay on UDP <udp_host>:<udp_port>
(CnCNet tunnel packet format: 2-byte big-endian src_id + 2-byte big-endian dst_id + payload).
"""
import argparse
import base64
import gzip
import json
import os
import queue
import socket
import struct
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

FIXTURE_DIR = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixtures"))
OFFICIAL_MAP_DIRS = ("/workspace/ra2-dl/ht/x_all/RA2/Map/Official",)

WEB_UI_HTML = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>RA2Cloud Mock Lobby</title>
<style>
  :root {
    --bg: #0f141b; --card: #171f2b; --border: #283446; --text: #e6edf3;
    --muted: #8b9bb0; --accent: #3b82f6; --accent-h: #2563eb;
    --ok: #22c55e; --err: #ef4444; --warn: #f59e0b; --input: #0c1117;
  }
  * { box-sizing: border-box; }
  body { margin: 0; font: 14px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: var(--bg); color: var(--text); }
  header { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; padding: 14px 20px; border-bottom: 1px solid var(--border); background: var(--card); }
  header h1 { margin: 0; font-size: 17px; display: flex; align-items: center; gap: 8px; }
  .pill { font-size: 12px; padding: 2px 8px; border-radius: 999px; background: #1e293b; color: var(--muted); border: 1px solid var(--border); }
  .pill.ok { color: var(--ok); border-color: #14532d; background: #052e16; }
  .pill.err { color: var(--err); border-color: #7f1d1d; background: #450a0a; }
  .toolbar { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
  main { max-width: 1120px; margin: 18px auto; padding: 0 16px 32px; display: grid; grid-template-columns: repeat(auto-fit, minmax(340px, 1fr)); gap: 16px; }
  .card { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 16px; display: flex; flex-direction: column; gap: 12px; }
  .card.wide { grid-column: 1 / -1; }
  .card h2 { margin: 0; font-size: 15px; display: flex; align-items: center; justify-content: space-between; gap: 8px; }
  .stats { display: grid; grid-template-columns: repeat(auto-fit, minmax(120px, 1fr)); gap: 8px; }
  .stat { background: var(--input); border: 1px solid var(--border); border-radius: 8px; padding: 8px 10px; }
  .stat .k { font-size: 11px; color: var(--muted); text-transform: uppercase; letter-spacing: .03em; }
  .stat .v { font-size: 16px; font-weight: 600; margin-top: 2px; word-break: break-all; }
  label { display: flex; flex-direction: column; gap: 4px; font-size: 12px; color: var(--muted); }
  .row { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
  .inline { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  input, select, textarea { width: 100%; background: var(--input); color: var(--text); border: 1px solid var(--border); border-radius: 6px; padding: 7px 9px; font: inherit; }
  textarea { min-height: 170px; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12px; resize: vertical; }
  button { background: var(--accent); color: #fff; border: 0; border-radius: 6px; padding: 7px 13px; font: inherit; font-weight: 500; cursor: pointer; }
  button:hover { background: var(--accent-h); }
  button.sec { background: #263244; color: var(--text); }
  button.sec:hover { background: #334155; }
  button.danger { background: #7f1d1d; color: #fecaca; }
  button.danger:hover { background: #991b1b; }
  .msg { font-size: 12px; min-height: 18px; color: var(--muted); }
  .msg.ok { color: var(--ok); }
  .msg.err { color: var(--err); }
  .hint { font-size: 11px; color: var(--muted); }
  table { width: 100%; border-collapse: collapse; font-size: 12px; }
  th, td { text-align: left; padding: 7px 8px; border-bottom: 1px solid var(--border); }
  th { color: var(--muted); font-weight: 600; }
  code { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12px; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12px; }
  #authBar { display: none; padding: 10px 20px; background: #2b1d0e; border-bottom: 1px solid #78350f; align-items: center; gap: 10px; flex-wrap: wrap; }
  #authBar.show { display: flex; }
  #authBar input { max-width: 280px; }
</style>
</head>
<body>
<header>
  <h1>RA2Cloud Mock Lobby <span id="statusPill" class="pill">连接中...</span></h1>
  <div class="toolbar">
    <label class="inline" style="flex-direction:row;color:var(--text)">
      <input type="checkbox" id="autoRefresh" checked style="width:auto"> 自动刷新 (2s)
    </label>
    <button class="sec" type="button" id="btnAuthToggle">Token</button>
    <button class="sec" type="button" id="btnRefresh">刷新</button>
  </div>
</header>

<div id="authBar">
  <span style="font-size:13px">API Token（鉴权时填写，仅保存在当前标签页）：</span>
  <input type="password" id="authToken" placeholder="Bearer / X-Token">
  <button type="button" id="btnSaveToken">应用 Token</button>
</div>

<main>
  <section class="card wide">
    <h2>实时状态 <span id="endpointInfo" class="hint mono"></span></h2>
    <div class="stats">
      <div class="stat"><div class="k">FIFO 队列</div><div class="v" id="stQueued">-</div></div>
      <div class="stat"><div class="k">定向队列</div><div class="v" id="stTargeted">-</div></div>
      <div class="stat"><div class="k">已完成对局</div><div class="v" id="stDone">-</div></div>
      <div class="stat"><div class="k">UDP 中继</div><div class="v" id="stUdp">-</div></div>
      <div class="stat"><div class="k">收 / 转 / 队 / 丢</div><div class="v" id="stPkts">-</div></div>
      <div class="stat"><div class="k">已注册客户端</div><div class="v" id="stClients">-</div></div>
    </div>
    <div id="clientsList" class="hint mono"></div>
  </section>

  <section class="card">
    <h2>运行参数配置（即时生效）</h2>
    <label>游戏目录 (--game-dir)
      <input id="cfgGameDir" placeholder="/workspace/HTRA2Game">
      <span id="cfgGameDirHint" class="hint"></span>
    </label>
    <label>地图文件 (--map，留空则用 fixture/game-dir 的 mp.dat)
      <div class="inline">
        <select id="selMap" style="flex:1"><option value="">-- 选择已发现地图 --</option></select>
      </div>
      <input id="cfgMap" placeholder="地图文件名或绝对路径">
    </label>
    <label>默认 spawn.ini (--spawn-ini)
      <select id="selSpawnIni"><option value="">-- 默认 (spawn_2p_sample.ini) --</option></select>
      <input id="cfgSpawnIni" placeholder="留空使用 fixture-dir/spawn_2p_sample.ini">
    </label>
    <label>Fixture 目录 (--fixture-dir)
      <input id="cfgFixtureDir">
    </label>
    <div class="row">
      <label>UDP 监听地址 (--udp-host)
        <input id="cfgUdpHost" placeholder="127.0.0.1 或 0.0.0.0">
        <span class="hint">Wine 对局建议填 0.0.0.0</span>
      </label>
      <label>UDP 端口 (--udp-port，0=关闭)
        <input id="cfgUdpPort" type="number" min="0" max="65535">
      </label>
    </div>
    <div class="row">
      <label>更新 API Token (--token)
        <input id="cfgNewToken" type="password" placeholder="留空保持不变">
      </label>
      <label style="justify-content:flex-end">
        <span class="inline" style="color:var(--text);padding-top:16px">
          <input type="checkbox" id="cfgClearToken" style="width:auto"> 清空 Token（免鉴权）
        </span>
      </label>
    </div>
    <div class="inline">
      <button type="button" id="btnSaveCfg">保存并应用</button>
      <span id="cfgMsg" class="msg"></span>
    </div>
  </section>

  <section class="card">
    <h2>快速入队 (/api/enqueue)</h2>
    <div class="row">
      <label>定向目标 target（可选，留空进 FIFO）
        <input id="enqTarget" placeholder="如 p1 / p2 / ipad">
      </label>
      <label>启动命令 cmd
        <input id="enqCmd" value="gamemd-spawn.exe -SPAWN">
      </label>
    </div>
    <label>从预设载入 spawn.ini（可再手动微调）
      <div class="inline">
        <select id="selPresetLoad" style="flex:1"><option value="">-- 选择预设载入下方编辑框 --</option></select>
        <button class="sec" type="button" id="btnLoadPreset">载入</button>
      </div>
    </label>
    <label>spawn.ini 内容（留空则直接用当前默认配置）
      <textarea id="enqSpawnIni" placeholder="留空将使用服务端当前的 --spawn-ini / 默认 fixture"></textarea>
    </label>
    <div class="inline">
      <button type="button" id="btnEnqueue">入队对局</button>
      <button class="danger" type="button" id="btnClearQueue">清空队列</button>
      <span id="enqMsg" class="msg"></span>
    </div>
  </section>

  <section class="card wide">
    <h2>
      <span>结算记录 (/api/results)</span>
      <button class="sec" type="button" id="btnClearResults">清空记录</button>
    </h2>
    <div style="overflow-x:auto">
      <table>
        <thead>
          <tr><th>job_id</th><th>状态</th><th>rc</th><th>stats_len</th><th>stats_field</th><th>reason</th></tr>
        </thead>
        <tbody id="resultsBody">
          <tr><td colspan="6" style="color:var(--muted)">暂无记录</td></tr>
        </tbody>
      </table>
    </div>
  </section>
</main>

<script>
const $ = id => document.getElementById(id);
let configDirty = false;
let timer = null;

function getToken() { return sessionStorage.getItem("ra2_mock_token") || ""; }
function setToken(v) { sessionStorage.setItem("ra2_mock_token", v); }

async function api(path, opts = {}) {
  const headers = Object.assign({}, opts.headers || {});
  const tok = getToken();
  if (tok) headers["Authorization"] = "Bearer " + tok;
  const res = await fetch(path, Object.assign({}, opts, { headers }));
  let data = null;
  try { data = await res.json(); } catch (_) {}
  return { status: res.status, ok: res.ok, data };
}

function setMsg(el, text, cls) {
  el.textContent = text || "";
  el.className = "msg" + (cls ? " " + cls : "");
}

function fillSelect(sel, items, placeholder, currentVal) {
  const prev = currentVal !== undefined ? currentVal : sel.value;
  sel.innerHTML = "";
  const opt0 = document.createElement("option");
  opt0.value = "";
  opt0.textContent = placeholder;
  sel.appendChild(opt0);
  for (const it of items || []) {
    const o = document.createElement("option");
    o.value = it.path;
    o.textContent = it.label;
    sel.appendChild(o);
  }
  if (prev) sel.value = prev;
}

function renderState(s) {
  const pill = $("statusPill");
  pill.textContent = s.config.has_token ? "运行中 · 已鉴权" : "运行中";
  pill.className = "pill ok";

  const c = s.config;
  const h = s.health;
  $("endpointInfo").textContent = `HTTP http://${c.host}:${c.http_port} | UDP ${c.udp_running ? c.udp_host + ":" + c.udp_port : "已关闭"}`;
  $("stQueued").textContent = String(h.queued_jobs ?? 0);
  const tEntries = Object.entries(h.queued_targeted || {});
  $("stTargeted").textContent = tEntries.length ? tEntries.map(([k, v]) => `${k}:${v}`).join(", ") : "0";
  $("stDone").textContent = String(h.completed_jobs ?? 0);
  $("stUdp").textContent = c.udp_running ? `${c.udp_host}:${c.udp_port}` : "关闭";
  $("stPkts").textContent = `${h.udp_packets_received} / ${h.udp_packets_forwarded} / ${h.udp_packets_queued_initially} / ${h.udp_packets_dropped}`;
  const clients = h.udp_clients || [];
  $("stClients").textContent = String(clients.length);
  $("clientsList").textContent = clients.length
    ? "UDP 客户端: " + clients.map(x => `${x.id}(${x.hex}) -> ${x.addr}`).join(" ; ")
    : (h.stale_mappings_cleared ? `已清理过期映射: ${h.stale_mappings_cleared}` : "");

  if (!configDirty) {
    $("cfgGameDir").value = c.game_dir || "";
    $("cfgGameDirHint").textContent = c.game_dir_exists ? "目录存在" : "警告：目录不存在";
    $("cfgMap").value = c.map_name || "";
    $("cfgSpawnIni").value = c.spawn_ini || "";
    $("cfgFixtureDir").value = c.fixture_dir || "";
    $("cfgUdpHost").value = c.udp_host || "";
    $("cfgUdpPort").value = String(c.udp_port ?? 0);
  }

  fillSelect($("selMap"), s.maps, "-- 选择已发现地图 --", $("cfgMap").value);
  fillSelect($("selSpawnIni"), s.presets, "-- 默认 (spawn_2p_sample.ini) --", $("cfgSpawnIni").value);
  fillSelect($("selPresetLoad"), s.presets, "-- 选择预设载入下方编辑框 --");

  const tbody = $("resultsBody");
  const rows = Object.entries(s.results || {});
  if (!rows.length) {
    tbody.innerHTML = '<tr><td colspan="6" style="color:var(--muted)">暂无记录</td></tr>';
  } else {
    tbody.innerHTML = "";
    for (const [jid, r] of rows.reverse()) {
      const tr = document.createElement("tr");
      const badge = r.ok ? '<span class="pill ok">PASS</span>' : '<span class="pill err">FAIL</span>';
      tr.innerHTML = `<td class="mono"></td><td>${badge}</td><td class="mono"></td><td class="mono"></td><td class="mono"></td><td></td>`;
      tr.cells[0].textContent = jid;
      tr.cells[2].textContent = String(r.rc ?? "");
      tr.cells[3].textContent = String(r.stats_len ?? 0);
      tr.cells[4].textContent = r.stats_field || "-";
      tr.cells[5].textContent = r.reason || "-";
      tbody.appendChild(tr);
    }
  }
}

async function refresh() {
  try {
    const r = await api("/api/ui/state");
    if (r.status === 401) {
      $("statusPill").textContent = "需要 Token";
      $("statusPill").className = "pill err";
      $("authBar").classList.add("show");
      return;
    }
    if (!r.ok || !r.data) {
      $("statusPill").textContent = "异常 " + r.status;
      $("statusPill").className = "pill err";
      return;
    }
    renderState(r.data);
  } catch (e) {
    $("statusPill").textContent = "断开";
    $("statusPill").className = "pill err";
  }
}

for (const id of ["cfgGameDir", "cfgMap", "cfgSpawnIni", "cfgFixtureDir", "cfgUdpHost", "cfgUdpPort", "cfgNewToken", "cfgClearToken"]) {
  $(id).addEventListener("input", () => { configDirty = true; });
}
$("selMap").addEventListener("change", () => { if ($("selMap").value) { $("cfgMap").value = $("selMap").value; configDirty = true; } });
$("selSpawnIni").addEventListener("change", () => { $("cfgSpawnIni").value = $("selSpawnIni").value; configDirty = true; });

$("btnAuthToggle").addEventListener("click", () => $("authBar").classList.toggle("show"));
$("btnSaveToken").addEventListener("click", () => {
  setToken($("authToken").value.trim());
  $("authBar").classList.remove("show");
  refresh();
});
$("btnRefresh").addEventListener("click", () => { configDirty = false; refresh(); });

$("btnSaveCfg").addEventListener("click", async () => {
  setMsg($("cfgMsg"), "保存中...");
  const payload = {
    game_dir: $("cfgGameDir").value.trim(),
    map_name: $("cfgMap").value.trim(),
    spawn_ini: $("cfgSpawnIni").value.trim(),
    fixture_dir: $("cfgFixtureDir").value.trim(),
    udp_host: $("cfgUdpHost").value.trim(),
    udp_port: Number($("cfgUdpPort").value || 0),
  };
  const newTok = $("cfgNewToken").value;
  if ($("cfgClearToken").checked) {
    payload.token = "";
  } else if (newTok) {
    payload.token = newTok;
  }
  const r = await api("/api/ui/config", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  if (r.ok) {
    if ("token" in payload) {
      setToken(payload.token);
      $("authToken").value = payload.token;
      $("cfgNewToken").value = "";
      $("cfgClearToken").checked = false;
    }
    configDirty = false;
    setMsg($("cfgMsg"), "配置已更新并生效", "ok");
    refresh();
  } else {
    setMsg($("cfgMsg"), (r.data && (r.data.detail || r.data.error)) || ("失败 HTTP " + r.status), "err");
  }
});

$("btnLoadPreset").addEventListener("click", async () => {
  const p = $("selPresetLoad").value;
  if (!p) return;
  const r = await api("/api/ui/preset?path=" + encodeURIComponent(p));
  if (r.ok && r.data) {
    $("enqSpawnIni").value = r.data.content || "";
    setMsg($("enqMsg"), "已载入预设: " + p, "ok");
  } else {
    setMsg($("enqMsg"), (r.data && r.data.error) || "载入失败", "err");
  }
});

$("btnEnqueue").addEventListener("click", async () => {
  setMsg($("enqMsg"), "入队中...");
  const payload = {};
  const target = $("enqTarget").value.trim();
  const cmd = $("enqCmd").value.trim();
  const ini = $("enqSpawnIni").value;
  if (target) payload.target = target;
  if (cmd) payload.cmd = cmd;
  if (ini.trim()) payload.spawn_ini = ini;
  const r = await api("/api/enqueue", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  if (r.ok && r.data) {
    setMsg($("enqMsg"), `已入队 job_id=${r.data.job_id}` + (r.data.target ? ` (target=${r.data.target})` : ""), "ok");
    refresh();
  } else {
    setMsg($("enqMsg"), (r.data && (r.data.detail || r.data.error)) || ("入队失败 HTTP " + r.status), "err");
  }
});

$("btnClearQueue").addEventListener("click", async () => {
  const r = await api("/api/ui/clear", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ queues: true }),
  });
  setMsg($("enqMsg"), r.ok ? "队列已清空" : "清空失败", r.ok ? "ok" : "err");
  refresh();
});

$("btnClearResults").addEventListener("click", async () => {
  await api("/api/ui/clear", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ results: true }),
  });
  refresh();
});

function syncTimer() {
  if (timer) { clearInterval(timer); timer = null; }
  if ($("autoRefresh").checked) timer = setInterval(refresh, 2000);
}
$("autoRefresh").addEventListener("change", syncTimer);
$("authToken").value = getToken();
refresh();
syncTimer();
</script>
</body>
</html>
"""


class UDPTunnelRelay(threading.Thread):
    """Minimal CnCNet/RA2OL UDP tunnel relay (4-byte header: uint16 src_id, uint16 dst_id)."""
    def __init__(self, host: str, port: int):
        super().__init__(daemon=True)
        self.host = host
        self.port = port
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind((host, port))
        self.port = self.sock.getsockname()[1]
        self.clients = {}  # client_id (uint16) -> (ip, port)
        self.packets_forwarded = 0
        self.packets_received = 0
        self.packets_dropped = 0
        self.running = True
        self.log_path = os.environ.get("RA2_TUNNEL_LOG", "")
        self.log_left = 60
        # Packets whose destination client has not sent anything yet are held briefly
        # (dst_id -> [(time, data)]) and flushed as soon as that client registers,
        # so a peer that starts a few seconds earlier does not lose its handshake packets.
        self.pending = {}
        self.pending_ttl = 15.0
        self.packets_queued = 0
        # Lobby reuse: client_id -> endpoint mappings survive the end of a match.
        # A mapping whose local UDP port is no longer bound by any socket is stale
        # (that game process has exited), so packets for it are queued like packets
        # for an unknown destination instead of being sent to a dead port.
        self.stale_mappings_cleared = 0

    @staticmethod
    def _bound_udp_ports():
        """Local UDP ports currently bound on this host, or None if unknown."""
        ports = set()
        seen = False
        for path in ("/proc/net/udp", "/proc/net/udp6"):
            try:
                with open(path) as f:
                    lines = f.read().splitlines()[1:]
            except OSError:
                continue
            seen = True
            for line in lines:
                parts = line.split()
                if len(parts) > 1 and ":" in parts[1]:
                    try:
                        ports.add(int(parts[1].rsplit(":", 1)[1], 16))
                    except ValueError:
                        pass
        return ports if seen else None

    def _drop_stale_target(self, dst_id):
        target = self.clients.get(dst_id)
        if not target:
            return None
        bound = self._bound_udp_ports()
        if bound is not None and target[1] not in bound:
            del self.clients[dst_id]
            self.stale_mappings_cleared += 1
            return None
        return target

    def run(self):
        self.sock.settimeout(0.5)
        while self.running:
            try:
                data, addr = self.sock.recvfrom(65535)
            except socket.timeout:
                continue
            except OSError:
                break
            self.packets_received += 1
            if len(data) < 4:
                self.packets_dropped += 1
                continue
            # RA2OL / CnCNet5 tunnel v2: 4-byte header = uint16 BE sender_id + uint16 BE receiver_id.
            # sender_id/receiver_id are the players' spawn.ini Port values interpreted as uint16
            # (e.g. Port=-12353 -> 53183 = 0xcfbf, Port=28581 -> 0x6fa5).
            src_id, dst_id = struct.unpack("!HH", data[:4])
            if src_id != 0:
                self.clients[src_id] = addr
            action = "drop_unknown_dst"
            if dst_id == 0:
                # Registration / keepalive to the tunnel server itself: learn endpoint, no forward.
                action = "keepalive"
            else:
                target = self._drop_stale_target(dst_id)
                if target:
                    self.sock.sendto(data, target)
                    self.packets_forwarded += 1
                    action = f"forward->{target[0]}:{target[1]}"
                else:
                    q = self.pending.setdefault(dst_id, [])
                    if len(q) < 512:
                        q.append((time.time(), data))
                        self.packets_queued += 1
                        action = "queued_unknown_dst"
                    else:
                        self.packets_dropped += 1
            # Flush any packets that were waiting for this sender to register.
            if src_id in self.pending:
                now = time.time()
                for ts, pdata in self.pending.pop(src_id):
                    if now - ts <= self.pending_ttl:
                        self.sock.sendto(pdata, addr)
                        self.packets_forwarded += 1
                    else:
                        self.packets_dropped += 1
            # Expire stale queued packets.
            now = time.time()
            for did in list(self.pending):
                keep = [(ts, pd) for ts, pd in self.pending[did] if now - ts <= self.pending_ttl]
                self.packets_dropped += len(self.pending[did]) - len(keep)
                if keep:
                    self.pending[did] = keep
                else:
                    del self.pending[did]
            if self.log_path and (self.log_left > 0 or self.packets_received % 200 == 0):
                self.log_left -= 1
                with open(self.log_path, "a") as lf:
                    lf.write(f"{time.strftime('%H:%M:%S')} #{self.packets_received} from {addr[0]}:{addr[1]} len={len(data)} "
                             f"src={src_id}(0x{src_id:04x}) dst={dst_id}(0x{dst_id:04x}) {action} "
                             f"fwd_total={self.packets_forwarded} hdr={data[:8].hex()}\n")

    def stop(self):
        self.running = False
        try:
            self.sock.close()
        except OSError:
            pass


class TunnelManager:
    """Thread-safe holder that allows live reconfiguration of the UDP tunnel relay."""
    def __init__(self, host: str, port: int):
        self.lock = threading.Lock()
        self.host = host
        self.port = port
        self.relay = None
        if port > 0:
            self.relay = UDPTunnelRelay(host, port)
            self.port = self.relay.port
            self.relay.start()

    def reconfigure(self, host: str, port: int):
        with self.lock:
            if port < 0 or port > 65535:
                raise ValueError("udp_port must be 0..65535")
            if port == 0:
                if self.relay:
                    self.relay.stop()
                    self.relay = None
                self.host = host
                self.port = 0
                return
            if self.relay and self.host == host and self.port == port:
                return
            old_relay, old_host, old_port = self.relay, self.host, self.port
            if old_relay:
                old_relay.stop()
                self.relay = None
            try:
                new_relay = UDPTunnelRelay(host, port)
                new_relay.start()
                self.relay = new_relay
                self.host = host
                self.port = new_relay.port
            except OSError:
                # Best-effort rollback so a bad port/address doesn't leave the tunnel dead.
                if old_relay and old_port > 0:
                    try:
                        rb = UDPTunnelRelay(old_host, old_port)
                        rb.start()
                        self.relay = rb
                        self.host = old_host
                        self.port = rb.port
                    except OSError:
                        self.port = 0
                raise

    def stats(self):
        with self.lock:
            r = self.relay
            if not r:
                return {
                    "udp_running": False,
                    "udp_host": self.host,
                    "udp_port": 0,
                    "udp_tunnel_port": None,
                    "udp_packets_forwarded": 0,
                    "udp_packets_received": 0,
                    "udp_packets_dropped": 0,
                    "udp_packets_queued_initially": 0,
                    "stale_mappings_cleared": 0,
                    "udp_clients": [],
                }
            clients = [
                {"id": cid, "hex": f"0x{cid:04x}", "addr": f"{addr[0]}:{addr[1]}"}
                for cid, addr in sorted(r.clients.items())
            ]
            return {
                "udp_running": True,
                "udp_host": r.host,
                "udp_port": r.port,
                "udp_tunnel_port": r.port,
                "udp_packets_forwarded": r.packets_forwarded,
                "udp_packets_received": r.packets_received,
                "udp_packets_dropped": r.packets_dropped,
                "udp_packets_queued_initially": r.packets_queued,
                "stale_mappings_cleared": r.stale_mappings_cleared,
                "udp_clients": clients,
            }

    def stop(self):
        with self.lock:
            if self.relay:
                self.relay.stop()
                self.relay = None


def _find_ci(directory: str, names):
    """Case-insensitive lookup of the first existing name inside directory."""
    if not directory or not os.path.isdir(directory):
        return None
    try:
        entries = {e.lower(): e for e in os.listdir(directory)}
    except OSError:
        return None
    for n in names:
        real = entries.get(n.lower())
        if real:
            path = os.path.join(directory, real)
            if os.path.isfile(path) and os.path.getsize(path) > 0:
                return path
    return None


def _discover_presets(fixture_dir: str):
    """Discover .ini fixture presets inside fixture_dir (max depth 2)."""
    out = []
    if not fixture_dir or not os.path.isdir(fixture_dir):
        return out
    base = os.path.abspath(fixture_dir)
    for root, dirs, files in os.walk(base):
        rel_root = os.path.relpath(root, base)
        depth = 0 if rel_root == "." else rel_root.count(os.sep) + 1
        if depth >= 2:
            dirs[:] = []
        dirs.sort()
        for fn in sorted(files):
            if fn.lower().endswith(".ini"):
                full = os.path.join(root, fn)
                label = fn if rel_root == "." else os.path.join(rel_root, fn)
                out.append({"label": label, "path": full})
    return out


def _discover_maps(fixture_dir: str, game_dir: str):
    """Discover candidate map files (.map, .yrm, mp.dat) without recursing deeply."""
    out = []
    seen = set()
    candidates = [
        ("fixture", fixture_dir),
        ("game", game_dir),
        *[("official", d) for d in OFFICIAL_MAP_DIRS],
    ]
    for tag, d in candidates:
        if not d or not os.path.isdir(d):
            continue
        try:
            names = sorted(os.listdir(d))
        except OSError:
            continue
        for fn in names:
            low = fn.lower()
            if low == "mp.dat" or low.endswith((".map", ".yrm")):
                full = os.path.join(d, fn)
                if os.path.isfile(full) and full not in seen:
                    seen.add(full)
                    out.append({"label": f"[{tag}] {fn}", "path": full})
    return out[:200]


class FixtureError(Exception):
    pass


class LobbyState:
    """Job queues and live runtime configuration.

    Jobs without a target go to the legacy FIFO queue (old clients keep the old
    behaviour).  Jobs with a target go to a per-client queue and are only handed
    to GET /api/launch?...&client_id=<target>.
    """

    def __init__(self, token: str, fixture_dir: str, auto_enqueue: bool,
                 game_dir: str = "", map_name: str = "", spawn_ini: str = "",
                 http_host: str = "127.0.0.1", http_port: int = 16080):
        self.token = token
        self.spawn_ini = spawn_ini
        self.fixture_dir = fixture_dir
        self.game_dir = game_dir
        self.map_name = map_name
        self.http_host = http_host
        self.http_port = http_port
        self.jobs = queue.Queue()          # legacy untargeted FIFO
        self.targeted = {}                 # target -> [payload, ...]
        self.cond = threading.Condition()
        self.results = {}
        self.done_events = {}
        self.lock = threading.Lock()
        if auto_enqueue:
            try:
                self.enqueue_fixture_job()
            except FixtureError as e:
                print(f"[mock] WARNING --auto-enqueue skipped: {e}", flush=True)

    # ---- fixtures -------------------------------------------------------
    def _spawn_bytes(self):
        with self.lock:
            spawn_ini = self.spawn_ini
            fixture_dir = self.fixture_dir
        if spawn_ini:
            # --spawn-ini: explicit default spawn.ini (e.g. a 1P-vs-AI fixture).
            if not os.path.isfile(spawn_ini):
                raise FixtureError(f"--spawn-ini file not found: {spawn_ini}")
            with open(spawn_ini, "rb") as f:
                return f.read()
        path = _find_ci(fixture_dir, ["spawn_2p_sample.ini"])
        if not path:
            raise FixtureError(f"spawn_2p_sample.ini not found in fixture dir {fixture_dir}")
        with open(path, "rb") as f:
            return f.read()

    def _map_bytes(self):
        with self.lock:
            fixture_dir = self.fixture_dir
            game_dir = self.game_dir
            map_name = self.map_name
        path = _find_ci(fixture_dir, ["mp.dat"])
        if not path and map_name:
            if os.path.isfile(map_name):
                path = map_name
            else:
                path = _find_ci(game_dir, [map_name])
            if not path:
                raise FixtureError(f"map {map_name!r} not found (game dir {game_dir!r})")
        if not path:
            path = _find_ci(game_dir, ["mp.dat"])
        if not path:
            raise FixtureError(
                "no map for mp.dat: put mp.dat in the fixture dir, or pass --map <name.map> "
                f"with the game assets available (game dir {game_dir!r}"
                f"{'' if os.path.isdir(game_dir) else ' does not exist'}; override with --game-dir or RA2_GAME_DIR)")
        with open(path, "rb") as f:
            return f.read()

    def _spawner_bytes(self):
        with self.lock:
            fixture_dir = self.fixture_dir
            game_dir = self.game_dir
        path = _find_ci(fixture_dir, ["spawner.xdp"]) or \
            _find_ci(game_dir, ["spawner.xdp", "spawner2.xdp"])
        if not path:
            raise FixtureError(
                "no spawner.xdp: put it in the fixture dir, or make the game assets available "
                f"(looked for spawner.xdp / spawner2.xdp in game dir {game_dir!r}"
                f"{'' if os.path.isdir(game_dir) else ', which does not exist'}; override with --game-dir or RA2_GAME_DIR)")
        with open(path, "rb") as f:
            return f.read()

    def build_fixture_files(self, spawn_override: bytes = None, file_overrides: dict = None):
        file_overrides = file_overrides or {}
        raw = {
            "spawn.ini": spawn_override if spawn_override is not None else None,
            "mp.dat": None,
            "spawner.xdp": None,
        }
        for name, b64 in file_overrides.items():
            if name in raw:
                raw[name] = base64.b64decode(b64)
        if raw["spawn.ini"] is None:
            raw["spawn.ini"] = self._spawn_bytes()
        if raw["mp.dat"] is None:
            raw["mp.dat"] = self._map_bytes()
        if raw["spawner.xdp"] is None:
            raw["spawner.xdp"] = self._spawner_bytes()
        return {k: base64.b64encode(v).decode("ascii") for k, v in raw.items()}

    # ---- queue ----------------------------------------------------------
    def enqueue_fixture_job(self, spawn_override: bytes = None, target: str = None,
                            file_overrides: dict = None, cmd: str = None):
        payload = {
            "job_id": f"mock-{uuid.uuid4().hex[:10]}",
            "cmd": base64.b64encode((cmd or "gamemd-spawn.exe -SPAWN").encode("utf-8")).decode("ascii"),
            "files": self.build_fixture_files(spawn_override, file_overrides),
        }
        if target:
            payload["target"] = target
        with self.cond:
            self.done_events[payload["job_id"]] = threading.Event()
            if target:
                self.targeted.setdefault(target, []).append(payload)
            else:
                self.jobs.put(payload)
            self.cond.notify_all()
        return payload["job_id"]

    def claim(self, client_id: str, timeout: float):
        """Return a job for client_id (or an untargeted job when client_id is empty)."""
        deadline = time.time() + timeout
        with self.cond:
            while True:
                if client_id:
                    q = self.targeted.get(client_id)
                    if q:
                        return q.pop(0)
                else:
                    try:
                        return self.jobs.get_nowait()
                    except queue.Empty:
                        pass
                remaining = deadline - time.time()
                if remaining <= 0:
                    return None
                self.cond.wait(remaining)

    def clear_queues(self):
        with self.cond:
            while True:
                try:
                    self.jobs.get_nowait()
                except queue.Empty:
                    break
            self.targeted.clear()

    def clear_results(self):
        with self.lock:
            self.results.clear()

    def queue_summary(self):
        with self.cond:
            return {
                "queued_jobs": self.jobs.qsize(),
                "queued_targeted": {k: len(v) for k, v in self.targeted.items() if v},
            }

    def config_snapshot(self, tunnel_mgr: TunnelManager = None):
        with self.lock:
            tstats = tunnel_mgr.stats() if tunnel_mgr else {
                "udp_running": False, "udp_host": "", "udp_port": 0
            }
            return {
                "host": self.http_host,
                "http_port": self.http_port,
                "udp_host": tstats["udp_host"],
                "udp_port": tstats["udp_port"],
                "udp_running": tstats["udp_running"],
                "game_dir": self.game_dir,
                "game_dir_exists": bool(self.game_dir and os.path.isdir(self.game_dir)),
                "map_name": self.map_name,
                "spawn_ini": self.spawn_ini,
                "fixture_dir": self.fixture_dir,
                "fixture_dir_exists": bool(self.fixture_dir and os.path.isdir(self.fixture_dir)),
                "has_token": bool(self.token),
            }


def make_handler(state: LobbyState, tunnel):
    # Accept either a TunnelManager or a raw UDPTunnelRelay (or None) for compatibility.
    def _tunnel_stats():
        if isinstance(tunnel, TunnelManager):
            return tunnel.stats()
        if tunnel is None:
            return {
                "udp_running": False,
                "udp_host": "",
                "udp_port": 0,
                "udp_tunnel_port": None,
                "udp_packets_forwarded": 0,
                "udp_packets_received": 0,
                "udp_packets_dropped": 0,
                "udp_packets_queued_initially": 0,
                "stale_mappings_cleared": 0,
                "udp_clients": [],
            }
        return {
            "udp_running": True,
            "udp_host": tunnel.host,
            "udp_port": tunnel.port,
            "udp_tunnel_port": tunnel.port,
            "udp_packets_forwarded": tunnel.packets_forwarded,
            "udp_packets_received": tunnel.packets_received,
            "udp_packets_dropped": tunnel.packets_dropped,
            "udp_packets_queued_initially": tunnel.packets_queued,
            "stale_mappings_cleared": tunnel.stale_mappings_cleared,
            "udp_clients": [
                {"id": cid, "hex": f"0x{cid:04x}", "addr": f"{addr[0]}:{addr[1]}"}
                for cid, addr in sorted(tunnel.clients.items())
            ],
        }

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            sys_ts = time.strftime("%H:%M:%S")
            print(f"[{sys_ts}] {self.address_string()} {fmt % args}", flush=True)

        def _auth_ok(self):
            with state.lock:
                tok = state.token
            if not tok:
                return True
            auth = self.headers.get("Authorization", "")
            xtok = self.headers.get("X-Token", "")
            return auth == f"Bearer {tok}" or xtok == tok

        def _send_json(self, code: int, obj: dict, allow_gzip: bool = False):
            raw = json.dumps(obj).encode("utf-8")
            use_gz = allow_gzip and "gzip" in self.headers.get("Accept-Encoding", "").lower()
            if use_gz:
                raw = gzip.compress(raw)
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            if use_gz:
                self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _send_html(self, code: int, html: str):
            raw = html.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _health_obj(self):
            ts = _tunnel_stats()
            return {
                "ok": True,
                **state.queue_summary(),
                "completed_jobs": len(state.results),
                "udp_tunnel_port": ts["udp_tunnel_port"],
                "udp_packets_forwarded": ts["udp_packets_forwarded"],
                "udp_packets_received": ts["udp_packets_received"],
                "udp_packets_dropped": ts["udp_packets_dropped"],
                "udp_packets_queued_initially": ts["udp_packets_queued_initially"],
            }

        def do_GET(self):
            parsed = urlparse(self.path)
            if parsed.path in ("/", "/ui"):
                self._send_html(200, WEB_UI_HTML)
                return
            if parsed.path == "/api/health":
                self._send_json(200, self._health_obj())
                return
            if not self._auth_ok():
                self._send_json(401, {"error": "unauthorized"})
                return
            if parsed.path == "/api/results":
                with state.lock:
                    res_copy = dict(state.results)
                self._send_json(200, {"results": res_copy})
                return
            if parsed.path == "/api/ui/state":
                ts = _tunnel_stats()
                cfg = state.config_snapshot(tunnel if isinstance(tunnel, TunnelManager) else None)
                if not isinstance(tunnel, TunnelManager):
                    cfg["udp_host"] = ts["udp_host"]
                    cfg["udp_port"] = ts["udp_port"]
                    cfg["udp_running"] = ts["udp_running"]
                health = self._health_obj()
                health["udp_clients"] = ts["udp_clients"]
                health["stale_mappings_cleared"] = ts["stale_mappings_cleared"]
                with state.lock:
                    res_copy = dict(state.results)
                    fdir = state.fixture_dir
                    gdir = state.game_dir
                self._send_json(200, {
                    "config": cfg,
                    "presets": _discover_presets(fdir),
                    "maps": _discover_maps(fdir, gdir),
                    "health": health,
                    "results": res_copy,
                })
                return
            if parsed.path == "/api/ui/preset":
                qs = parse_qs(parsed.query)
                req_path = (qs.get("path", [""])[0] or "").strip()
                with state.lock:
                    fdir = os.path.realpath(state.fixture_dir)
                if not req_path or not fdir:
                    self._send_json(400, {"error": "missing_path"})
                    return
                real = os.path.realpath(req_path)
                try:
                    common = os.path.commonpath([fdir, real])
                except ValueError:
                    common = ""
                if common != fdir or not os.path.isfile(real) or not real.lower().endswith(".ini"):
                    self._send_json(403, {"error": "preset_not_allowed"})
                    return
                try:
                    with open(real, "r", encoding="utf-8", errors="replace") as f:
                        content = f.read(256 * 1024)
                except OSError as e:
                    self._send_json(500, {"error": str(e)})
                    return
                self._send_json(200, {"path": real, "content": content})
                return
            if parsed.path == "/api/launch":
                qs = parse_qs(parsed.query)
                timeout = min(max(float(qs.get("timeout", ["25"])[0]), 0.1), 60.0)
                # Optional directed claim: only jobs enqueued with target == client_id.
                # Without client_id the legacy untargeted FIFO queue is used.
                client_id = (qs.get("client_id", [""])[0] or "").strip()
                job = state.claim(client_id, timeout)
                if job is None:
                    self.send_response(204)
                    self.end_headers()
                    return
                self._send_json(200, job, allow_gzip=True)
                return
            self._send_json(404, {"error": "not_found"})

        def do_POST(self):
            parsed = urlparse(self.path)
            if not self._auth_ok():
                self._send_json(401, {"error": "unauthorized"})
                return
            clen = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(clen) if clen > 0 else b"{}"
            if parsed.path == "/api/ui/config":
                try:
                    spec = json.loads(body.decode("utf-8"))
                except Exception as e:
                    self._send_json(400, {"error": f"bad_json: {e}"})
                    return
                if not isinstance(spec, dict):
                    self._send_json(400, {"error": "config body must be a JSON object"})
                    return
                if "spawn_ini" in spec:
                    si = str(spec["spawn_ini"] or "").strip()
                    if si and not os.path.isfile(si):
                        self._send_json(400, {"error": "invalid_spawn_ini",
                                              "detail": f"spawn_ini file not found: {si}"})
                        return
                if ("udp_host" in spec or "udp_port" in spec) and isinstance(tunnel, TunnelManager):
                    cur = tunnel.stats()
                    new_host = str(spec.get("udp_host", cur["udp_host"]) or state.http_host).strip()
                    try:
                        new_port = int(spec.get("udp_port", cur["udp_port"]))
                    except (TypeError, ValueError):
                        self._send_json(400, {"error": "invalid_udp_port"})
                        return
                    try:
                        tunnel.reconfigure(new_host, new_port)
                    except (ValueError, OSError) as e:
                        self._send_json(400, {"error": "udp_reconfigure_failed", "detail": str(e)})
                        return
                with state.lock:
                    if "game_dir" in spec:
                        state.game_dir = str(spec["game_dir"] or "").strip()
                    if "map_name" in spec:
                        state.map_name = str(spec["map_name"] or "").strip()
                    if "spawn_ini" in spec:
                        state.spawn_ini = str(spec["spawn_ini"] or "").strip()
                    if "fixture_dir" in spec:
                        fdir = str(spec["fixture_dir"] or "").strip()
                        if fdir:
                            state.fixture_dir = fdir
                    if "token" in spec:
                        state.token = str(spec["token"] or "")
                self._send_json(200, {
                    "ok": True,
                    "config": state.config_snapshot(tunnel if isinstance(tunnel, TunnelManager) else None),
                })
                return
            if parsed.path == "/api/ui/clear":
                try:
                    spec = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"error": f"bad_json: {e}"})
                    return
                if not isinstance(spec, dict):
                    self._send_json(400, {"error": "clear body must be a JSON object"})
                    return
                if spec.get("queues"):
                    state.clear_queues()
                if spec.get("results"):
                    state.clear_results()
                self._send_json(200, {"ok": True, **state.queue_summary(), "completed_jobs": len(state.results)})
                return
            if parsed.path == "/api/enqueue":
                target = None
                spawn_override = None
                file_overrides = None
                cmd = None
                stripped = body.strip()
                if stripped.startswith(b"{"):
                    # JSON form: {"target": "...", "spawn_ini": "<text>" | "spawn_ini_b64": "...",
                    #             "files": {"spawn.ini"|"mp.dat"|"spawner.xdp": "<base64>"}, "cmd": "..."}
                    try:
                        spec = json.loads(stripped.decode("utf-8")) if stripped != b"{}" else {}
                    except Exception as e:
                        self._send_json(400, {"error": f"bad_json: {e}"})
                        return
                    if not isinstance(spec, dict):
                        self._send_json(400, {"error": "enqueue body must be a JSON object"})
                        return
                    target = spec.get("target") or None
                    if spec.get("spawn_ini_b64"):
                        spawn_override = base64.b64decode(spec["spawn_ini_b64"])
                    elif spec.get("spawn_ini") is not None:
                        spawn_override = str(spec["spawn_ini"]).encode("utf-8")
                    file_overrides = spec.get("files") or None
                    cmd = spec.get("cmd") or None
                elif body and body != b"{}":
                    # Legacy form: raw spawn.ini bytes.
                    spawn_override = body
                if target is not None and not isinstance(target, str):
                    self._send_json(400, {"error": "target must be a string"})
                    return
                try:
                    job_id = state.enqueue_fixture_job(spawn_override, target, file_overrides, cmd)
                except FixtureError as e:
                    self._send_json(503, {"error": "fixture_unavailable", "detail": str(e)})
                    return
                except Exception as e:
                    self._send_json(400, {"error": f"enqueue_failed: {e}"})
                    return
                self._send_json(200, {"ok": True, "job_id": job_id, "target": target})
                return
            if parsed.path.startswith("/api/done/"):
                job_id = parsed.path[len("/api/done/"):]
                try:
                    data = json.loads(body.decode("utf-8"))
                except Exception as e:
                    self._send_json(400, {"error": f"bad_json: {e}"})
                    return
                # Canonical field is "stats_dmp" (docs/ARCHITECTURE.md, docker/http_bridge.py).
                # The legacy "stats.dmp" key is still accepted, with a warning.
                stats_field = None
                if "stats_dmp" in data:
                    stats_b64 = data.get("stats_dmp") or ""
                    stats_field = "stats_dmp"
                elif "stats.dmp" in data:
                    stats_field = "stats.dmp"
                    stats_b64 = data.get("stats.dmp") or ""
                    print(f"[{time.strftime('%H:%M:%S')}] WARNING job_id={job_id}: legacy field "
                          f"'stats.dmp' used in /api/done; send 'stats_dmp' instead", flush=True)
                else:
                    stats_b64 = ""
                try:
                    stats_bytes = base64.b64decode(stats_b64) if stats_b64 else b""
                except Exception:
                    stats_bytes = b""
                rc = data.get("rc")
                ok = bool(stats_bytes) and rc in (0, "0", None)
                reason = None
                if not stats_bytes:
                    reason = "missing_or_empty_stats"
                elif not ok:
                    reason = f"nonzero_rc:{rc}"
                with state.lock:
                    state.results[job_id] = {
                        "rc": rc,
                        "stats_len": len(stats_bytes),
                        "stats_field": stats_field,
                        "ok": ok,
                        "reason": reason,
                    }
                if not ok:
                    print(f"[{time.strftime('%H:%M:%S')}] RESULT FAIL job_id={job_id} rc={rc} "
                          f"stats_len={len(stats_bytes)} reason={reason}", flush=True)
                if job_id in state.done_events:
                    state.done_events[job_id].set()
                # Transport succeeded (HTTP 200, same as the real bridge); the match
                # outcome is recorded in state.results and exposed via /api/results.
                self._send_json(200, {"ok": True, "job_id": job_id, "stats_len": len(stats_bytes),
                                      "result_ok": ok})
                return
            self._send_json(404, {"error": "not_found"})

    return Handler


def main():
    ap = argparse.ArgumentParser(
        description="RA2Cloud local mock lobby (HTTP bridge + UDP tunnel + built-in Web UI). "
                    "Runs with zero arguments using sensible local defaults.",
        epilog="Mock lobby for local testing only; do not run on a publicly reachable machine.")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--http-port", type=int, default=16080)
    ap.add_argument("--udp-port", type=int, default=50000)
    ap.add_argument("--udp-host", default=None,
                    help="bind address for the UDP tunnel (default: --host). Wine rewrites "
                         "[Tunnel] Ip=127.0.0.1 to 0.0.0.127 in spawn.ini, so use 0.0.0.0 to receive those packets. "
                         "LOCAL TESTING ONLY: do not run on a publicly reachable machine.")
    ap.add_argument("--token", default="")
    ap.add_argument("--fixture-dir", default=FIXTURE_DIR)
    ap.add_argument("--auto-enqueue", action="store_true")
    ap.add_argument("--spawn-ini", default="",
                    help="spawn.ini used for --auto-enqueue and for /api/enqueue requests without a "
                         "spawn_ini (default: spawn_2p_sample.ini in --fixture-dir)")
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", "/workspace/HTRA2Game"),
                    help="game assets used to supply mp.dat / spawner.xdp when the fixture dir lacks them")
    ap.add_argument("--map", default=os.environ.get("RA2_MAP", ""),
                    help="map file name inside --game-dir (or a path) delivered as mp.dat")
    args = ap.parse_args()
    if args.spawn_ini and not os.path.isfile(args.spawn_ini):
        ap.error(f"--spawn-ini file not found: {args.spawn_ini}")

    udp_host = args.udp_host or args.host
    tunnel = TunnelManager(udp_host, args.udp_port)
    state = LobbyState(args.token, args.fixture_dir, args.auto_enqueue, args.game_dir, args.map,
                       args.spawn_ini, http_host=args.host, http_port=args.http_port)
    srv = ThreadingHTTPServer((args.host, args.http_port), make_handler(state, tunnel))
    actual_port = srv.server_address[1]
    state.http_port = actual_port
    print(f"Mock lobby listening on http://{args.host}:{actual_port} "
          f"(Web UI: http://{args.host}:{actual_port}/ ; "
          f"UDP tunnel: {udp_host}:{tunnel.port if tunnel.port else 'disabled'}; "
          f"default spawn.ini: {args.spawn_ini or os.path.join(args.fixture_dir, 'spawn_2p_sample.ini')})",
          flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        tunnel.stop()
        srv.server_close()


if __name__ == "__main__":
    main()
