#!/usr/bin/env python3
"""
Local Mock Lobby HTTP Bridge + CnCNet/RA2OL UDP Tunnel Relay for RA2 iPad AOT testing.

Implements the exact ra2cloud single-port HTTP bridge contract:
  - GET  /                                -> built-in zero-dependency Web UI (light classic form)
  - GET  /api/health
  - GET  /api/launch?timeout=25           -> 204 or 200 JSON (optional gzip)
                                             {"job_id", "cmd" (Base64), "files": {"spawn.ini", "mp.dat", "spawner.xdp"}}
  - GET  /api/launch?timeout=25&client_id=<id>
                                          -> directed claim: only jobs enqueued with target=<id>
  - POST /api/done/<job_id>               -> {"rc": int, "stats_dmp": "<base64>"} (legacy "stats.dmp" accepted)
  - GET  /api/results                     -> recorded /api/done results
  - POST /api/enqueue                     -> (test helper) enqueue a launch job on demand.
  - GET  /api/ui/state                    -> runtime config, detected LAN IP, presets/maps, tunnel stats, results
  - GET  /api/ui/preset?path=...          -> read a fixture .ini preset inside fixture_dir
  - GET  /api/ui/download/<job_id>/spawn.ini -> download paired Windows spawn.ini for a 2P job
  - POST /api/ui/start                    -> generate 1P or paired 2P spawn.ini and enqueue immediately
  - POST /api/ui/config                   -> update runtime config
  - POST /api/ui/clear                    -> clear queued jobs and/or recorded results

Also runs a local CnCNet/RA2OL UDP tunnel relay on UDP <udp_host>:<udp_port>.
"""
import argparse
import base64
import gzip
import json
import os
import queue
import random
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
  * { box-sizing: border-box; border-radius: 0; }
  body {
    margin: 0;
    padding: 16px;
    background: #f5f5f5;
    color: #222222;
    font: 14px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
  }
  .wrap {
    max-width: 760px;
    margin: 0 auto;
    background: #ffffff;
    border: 1px solid #cccccc;
    padding: 18px 20px;
  }
  .top {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    justify-content: space-between;
    gap: 8px;
    padding-bottom: 10px;
    margin-bottom: 14px;
    border-bottom: 1px solid #dddddd;
  }
  h1 { margin: 0; font-size: 18px; font-weight: 600; }
  .status-line { font-size: 12px; color: #555555; }
  .status-line strong { color: #111111; }
  .status-ok { color: #166534; font-weight: 600; }
  .status-err { color: #991b1b; font-weight: 600; }

  .auth-bar {
    display: none;
    margin-bottom: 12px;
    padding: 8px 10px;
    background: #fafafa;
    border: 1px solid #cccccc;
    align-items: center;
    gap: 8px;
    flex-wrap: wrap;
    font-size: 13px;
  }
  .auth-bar.show { display: flex; }
  .auth-bar input { width: 220px; }

  .mode-bar {
    display: flex;
    gap: 0;
    margin-bottom: 14px;
    border: 1px solid #bbbbbb;
    width: fit-content;
    background: #f5f5f5;
  }
  .mode-bar label {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 7px 14px;
    font-size: 13px;
    font-weight: 500;
    cursor: pointer;
    border-right: 1px solid #bbbbbb;
    background: #f5f5f5;
    color: #333333;
  }
  .mode-bar label:last-child { border-right: 0; }
  .mode-bar label.active {
    background: #222222;
    color: #ffffff;
  }
  .mode-bar input[type="radio"] { margin: 0; }

  .form-grid {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 10px 16px;
  }
  .form-grid .full { grid-column: 1 / -1; }
  .hidden { display: none !important; }
  @media (max-width: 560px) {
    .form-grid { grid-template-columns: 1fr; }
  }
  label.field {
    display: flex;
    flex-direction: column;
    gap: 4px;
    font-size: 13px;
    color: #333333;
  }
  input[type="text"], input[type="number"], input[type="password"], select, textarea {
    width: 100%;
    padding: 6px 8px;
    border: 1px solid #bbbbbb;
    background: #ffffff;
    color: #222222;
    font: inherit;
  }
  input:focus, select:focus, textarea:focus {
    outline: 1px solid #333333;
    border-color: #333333;
  }
  textarea {
    min-height: 150px;
    font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
    font-size: 12px;
    resize: vertical;
  }
  .checks {
    display: flex;
    flex-wrap: wrap;
    gap: 18px;
    padding: 6px 0 2px;
  }
  .checks label {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    font-size: 13px;
    cursor: pointer;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 10px;
    margin-top: 14px;
    padding-top: 12px;
    border-top: 1px solid #e5e5e5;
  }
  .win-box {
    display: none;
    margin-top: 12px;
    padding: 10px 12px;
    background: #fafafa;
    border: 1px solid #cccccc;
    gap: 8px;
    flex-direction: column;
  }
  .win-box.show { display: flex; }
  button {
    padding: 7px 16px;
    border: 1px solid #222222;
    background: #222222;
    color: #ffffff;
    font: inherit;
    font-weight: 500;
    cursor: pointer;
  }
  button:hover { background: #444444; border-color: #444444; }
  button.sec {
    background: #f5f5f5;
    color: #222222;
    border: 1px solid #bbbbbb;
  }
  button.sec:hover { background: #e8e8e8; }
  .msg { font-size: 13px; color: #555555; }
  .msg.ok { color: #166534; }
  .msg.err { color: #991b1b; }
  .hint { font-size: 12px; color: #666666; }

  details {
    margin-top: 16px;
    border: 1px solid #cccccc;
    background: #fafafa;
  }
  summary {
    padding: 8px 12px;
    cursor: pointer;
    font-size: 13px;
    font-weight: 600;
    color: #333333;
    background: #efefef;
    border-bottom: 1px solid transparent;
    user-select: none;
  }
  details[open] summary { border-bottom-color: #cccccc; }
  .adv-body { padding: 12px; display: flex; flex-direction: column; gap: 14px; }
  .adv-section { padding-top: 10px; border-top: 1px solid #e0e0e0; }
  .adv-section:first-child { padding-top: 0; border-top: 0; }
  .adv-title { margin: 0 0 8px; font-size: 13px; font-weight: 600; color: #222222; }
  .inline { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  table { width: 100%; border-collapse: collapse; font-size: 12px; background: #ffffff; }
  th, td { text-align: left; padding: 6px 8px; border: 1px solid #dddddd; }
  th { background: #f0f0f0; color: #333333; font-weight: 600; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12px; }
  code { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; background: #efefef; padding: 1px 4px; }
</style>
</head>
<body>
<div class="wrap">
  <div class="top">
    <h1>RA2Cloud Mock Lobby</h1>
    <div class="status-line">
      <span id="statusText" class="status-ok">连接中...</span>
      &nbsp;|&nbsp; 队列 <strong id="stQueued">0</strong>
      &nbsp;|&nbsp; 已完成 <strong id="stDone">0</strong>
      &nbsp;|&nbsp; <a href="#" id="lnkRefresh" style="color:#333333">刷新</a>
    </div>
  </div>

  <div id="authBar" class="auth-bar">
    <span>需要 API Token：</span>
    <input type="password" id="authToken" placeholder="输入 Token">
    <button type="button" class="sec" id="btnSaveToken">确认</button>
  </div>

  <div class="mode-bar" role="radiogroup" aria-label="对局模式">
    <label id="lblMode1p" class="active"><input type="radio" name="gmMode" value="1p" checked> 单人对电脑（1P vs AI）</label>
    <label id="lblMode2p"><input type="radio" name="gmMode" value="2p"> 双人联机（iPad vs Win）</label>
  </div>

  <div class="form-grid">
    <label class="field full">地图
      <select id="gmMap">
        <option value="">默认地图（游戏目录 / Fixture 中的 mp.dat）</option>
      </select>
    </label>

    <label class="field only-1p">人数（玩家 + 电脑）
      <select id="gmTotalPlayers">
        <option value="2" selected>2 人（1 玩家 + 1 电脑）</option>
        <option value="3">3 人（1 玩家 + 2 电脑）</option>
        <option value="4">4 人（1 玩家 + 3 电脑）</option>
        <option value="5">5 人（1 玩家 + 4 电脑）</option>
        <option value="6">6 人（1 玩家 + 5 电脑）</option>
        <option value="7">7 人（1 玩家 + 6 电脑）</option>
        <option value="8">8 人（1 玩家 + 7 电脑）</option>
      </select>
    </label>

    <label class="field only-2p hidden">电脑数量（可选 AI）
      <select id="gm2pAiCount">
        <option value="0" selected>0（纯 1v1：iPad vs Win）</option>
        <option value="1">1 个电脑</option>
        <option value="2">2 个电脑</option>
        <option value="3">3 个电脑</option>
        <option value="4">4 个电脑</option>
        <option value="5">5 个电脑</option>
        <option value="6">6 个电脑</option>
      </select>
    </label>

    <label class="field">电脑难度
      <select id="gmDifficulty">
        <option value="2">简单</option>
        <option value="1" selected>中等</option>
        <option value="0">冷酷（最难）</option>
      </select>
    </label>

    <label class="field"><span id="lblP1Side">国家</span>
      <select id="gmSide">
        <option value="0">美国</option>
        <option value="1" selected>韩国</option>
        <option value="2">法国</option>
        <option value="3">德国</option>
        <option value="4">英国</option>
        <option value="5">利比亚</option>
        <option value="6">伊拉克</option>
        <option value="7">古巴</option>
        <option value="8">苏俄</option>
        <option value="9">尤里</option>
      </select>
    </label>

    <label class="field"><span id="lblP1Color">颜色</span>
      <select id="gmColor">
        <option value="0">黄色</option>
        <option value="1" selected>红色</option>
        <option value="2">蓝色</option>
        <option value="3">绿色</option>
        <option value="4">橙色</option>
        <option value="5">浅蓝</option>
        <option value="6">紫色</option>
        <option value="7">粉色</option>
      </select>
    </label>

    <label class="field only-2p hidden">Player2（Win）国家
      <select id="gmP2Side">
        <option value="0">美国</option>
        <option value="1">韩国</option>
        <option value="2">法国</option>
        <option value="3">德国</option>
        <option value="4">英国</option>
        <option value="5">利比亚</option>
        <option value="6" selected>伊拉克</option>
        <option value="7">古巴</option>
        <option value="8">苏俄</option>
        <option value="9">尤里</option>
      </select>
    </label>

    <label class="field only-2p hidden">Player2（Win）颜色
      <select id="gmP2Color">
        <option value="0">黄色</option>
        <option value="1">红色</option>
        <option value="2">蓝色</option>
        <option value="3">绿色</option>
        <option value="4">橙色</option>
        <option value="5" selected>浅蓝</option>
        <option value="6">紫色</option>
        <option value="7">粉色</option>
      </select>
    </label>

    <label class="field only-2p hidden">局域网 [Tunnel] IP
      <input type="text" id="gmTunnelIp" placeholder="请填写本机局域网 IP（如 192.168.x.x）">
    </label>

    <label class="field only-2p hidden">UDP 中继端口
      <input type="number" id="gmTunnelPort" min="1" max="65535" value="50000">
    </label>

    <label class="field">初始部队
      <input type="number" id="gmUnitCount" min="0" max="50" value="10">
    </label>

    <label class="field">初始金钱
      <input type="number" id="gmCredits" min="0" max="1000000" step="1000" value="10000">
    </label>

    <label class="field">游戏速度
      <select id="gmSpeed">
        <option value="0">0 - 极速（不限帧）</option>
        <option value="1" selected>1 - 最快</option>
        <option value="2">2 - 较快</option>
        <option value="3">3 - 正常</option>
        <option value="4">4 - 较慢</option>
      </select>
    </label>

    <div class="field">
      <span style="font-size:13px;color:#333333">对局选项</span>
      <div class="checks">
        <label><input type="checkbox" id="gmSuperweapons" checked> 超级武器</label>
        <label><input type="checkbox" id="gmCrates" checked> 升级工具箱</label>
      </div>
    </div>
  </div>

  <div class="actions">
    <button type="button" id="btnStart">开始游戏（入队）</button>
    <button type="button" class="sec" id="btnClearQueue">清空队列</button>
    <span id="mainMsg" class="msg"></span>
  </div>

  <div id="winBox" class="win-box">
    <div class="inline">
      <button type="button" id="btnDownloadWin">下载 Windows 份 spawn.ini</button>
      <span id="winJobMeta" class="hint mono"></span>
    </div>
    <div class="hint">放到 Windows 的 <code>HTRA2Game</code> 目录后运行 <code>gamemd-spawn.exe -SPAWN</code>。</div>
  </div>

  <details id="advDetails">
    <summary>高级设置（服务端参数 / 原始 spawn.ini / 结算记录）</summary>
    <div class="adv-body">
      <div class="adv-section">
        <p class="adv-title">服务状态与 UDP 中继</p>
        <div id="advStatus" class="hint mono">-</div>
      </div>

      <div class="adv-section">
        <p class="adv-title">服务端底层参数（默认自动即可）</p>
        <div class="form-grid">
          <label class="field">游戏目录 (--game-dir)
            <input type="text" id="cfgGameDir">
          </label>
          <label class="field">Fixture 目录 (--fixture-dir)
            <input type="text" id="cfgFixtureDir">
          </label>
          <label class="field">默认地图路径 (--map)
            <input type="text" id="cfgMap" placeholder="留空自动使用 mp.dat">
          </label>
          <label class="field">默认 spawn.ini (--spawn-ini)
            <input type="text" id="cfgSpawnIni" placeholder="留空使用默认 fixture">
          </label>
          <label class="field">UDP 监听地址 (--udp-host)
            <input type="text" id="cfgUdpHost" placeholder="127.0.0.1 或 0.0.0.0">
          </label>
          <label class="field">UDP 端口 (--udp-port，0=关闭)
            <input type="number" id="cfgUdpPort" min="0" max="65535">
          </label>
          <label class="field">API Token (--token，留空不变)
            <input type="password" id="cfgNewToken" placeholder="留空保持当前设置">
          </label>
          <div class="field" style="justify-content:flex-end">
            <label style="display:inline-flex;align-items:center;gap:6px;padding-top:18px;font-size:13px">
              <input type="checkbox" id="cfgClearToken"> 清空 Token（免鉴权）
            </label>
          </div>
        </div>
        <div class="inline" style="margin-top:10px">
          <button type="button" class="sec" id="btnSaveCfg">保存服务端参数</button>
          <span id="cfgMsg" class="msg"></span>
        </div>
      </div>

      <div class="adv-section">
        <p class="adv-title">定向投递与原始 spawn.ini</p>
        <div class="form-grid">
          <label class="field">定向目标 target（可选）
            <input type="text" id="enqTarget" placeholder="留空进入 FIFO 队列">
          </label>
          <label class="field">启动命令 cmd
            <input type="text" id="enqCmd" value="gamemd-spawn.exe -SPAWN">
          </label>
          <label class="field full">从预设载入原始 spawn.ini
            <div class="inline">
              <select id="selPresetLoad" style="flex:1"><option value="">-- 选择预设文件 --</option></select>
              <button type="button" class="sec" id="btnLoadPreset">载入</button>
            </div>
          </label>
          <label class="field full">自定义原始 spawn.ini（仅点“按原始文本入队”时生效）
            <textarea id="enqSpawnIni" placeholder="留空使用服务端默认 spawn.ini"></textarea>
          </label>
        </div>
        <div class="inline" style="margin-top:8px">
          <button type="button" class="sec" id="btnEnqueueRaw">按原始文本入队</button>
          <span id="rawMsg" class="msg"></span>
        </div>
      </div>

      <div class="adv-section">
        <div class="inline" style="justify-content:space-between;margin-bottom:6px">
          <p class="adv-title" style="margin:0">结算记录 (/api/results)</p>
          <button type="button" class="sec" id="btnClearResults">清空记录</button>
        </div>
        <div style="overflow-x:auto">
          <table>
            <thead>
              <tr><th>job_id</th><th>状态</th><th>rc</th><th>stats_len</th><th>stats_field</th><th>reason</th></tr>
            </thead>
            <tbody id="resultsBody">
              <tr><td colspan="6" style="color:#666666">暂无记录</td></tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>
  </details>
</div>

<script>
const $ = id => document.getElementById(id);
let configDirty = false;
let tunnelEdited = false;
let lastWinIni = "";

function getToken() { return sessionStorage.getItem("ra2_mock_token") || ""; }
function setToken(v) { sessionStorage.setItem("ra2_mock_token", v); }
function currentMode() {
  const el = document.querySelector('input[name="gmMode"]:checked');
  return el ? el.value : "1p";
}

function syncModeUI() {
  const m = currentMode();
  $("lblMode1p").classList.toggle("active", m === "1p");
  $("lblMode2p").classList.toggle("active", m === "2p");
  for (const el of document.querySelectorAll(".only-1p")) el.classList.toggle("hidden", m !== "1p");
  for (const el of document.querySelectorAll(".only-2p")) el.classList.toggle("hidden", m !== "2p");
  $("lblP1Side").textContent = m === "2p" ? "Player1（iPad）国家" : "国家";
  $("lblP1Color").textContent = m === "2p" ? "Player1（iPad）颜色" : "颜色";
  if (m !== "2p") $("winBox").classList.remove("show");
}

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

function fillSelect(sel, items, placeholder, keepVal) {
  const prev = keepVal !== undefined ? keepVal : sel.value;
  sel.innerHTML = "";
  const o0 = document.createElement("option");
  o0.value = "";
  o0.textContent = placeholder;
  sel.appendChild(o0);
  for (const it of items || []) {
    const o = document.createElement("option");
    o.value = it.path;
    o.textContent = it.label;
    sel.appendChild(o);
  }
  if (prev) sel.value = prev;
}

function renderState(s) {
  const c = s.config;
  const h = s.health;
  $("statusText").textContent = c.has_token ? "运行中（已鉴权）" : "运行中";
  $("statusText").className = "status-ok";

  const tEntries = Object.entries(h.queued_targeted || {});
  const totalQ = (h.queued_jobs || 0) + tEntries.reduce((a, [, v]) => a + v, 0);
  $("stQueued").textContent = String(totalQ);
  $("stDone").textContent = String(h.completed_jobs || 0);

  const clients = h.udp_clients || [];
  $("advStatus").textContent =
    `HTTP http://${c.host}:${c.http_port} | ` +
    `UDP ${c.udp_running ? c.udp_host + ":" + c.udp_port : "关闭"} | ` +
    `包(收/转/队/丢)=${h.udp_packets_received}/${h.udp_packets_forwarded}/${h.udp_packets_queued_initially}/${h.udp_packets_dropped} | ` +
    `客户端=${clients.length}` +
    (tEntries.length ? ` | 定向=${tEntries.map(([k, v]) => k + ":" + v).join(",")}` : "");

  fillSelect($("gmMap"), s.maps, "默认地图（游戏目录 / Fixture 中的 mp.dat）", $("gmMap").value || c.map_name || "");
  fillSelect($("selPresetLoad"), s.presets, "-- 选择预设文件 --");

  if (!tunnelEdited) {
    if (!$("gmTunnelIp").value && c.detected_lan_ip) $("gmTunnelIp").value = c.detected_lan_ip;
    if (c.udp_port > 0) $("gmTunnelPort").value = String(c.udp_port);
  }

  if (!configDirty) {
    $("cfgGameDir").value = c.game_dir || "";
    $("cfgFixtureDir").value = c.fixture_dir || "";
    $("cfgMap").value = c.map_name || "";
    $("cfgSpawnIni").value = c.spawn_ini || "";
    $("cfgUdpHost").value = c.udp_host || "";
    $("cfgUdpPort").value = String(c.udp_port ?? 0);
  }

  const tbody = $("resultsBody");
  const rows = Object.entries(s.results || {});
  if (!rows.length) {
    tbody.innerHTML = '<tr><td colspan="6" style="color:#666666">暂无记录</td></tr>';
  } else {
    tbody.innerHTML = "";
    for (const [jid, r] of rows.reverse()) {
      const tr = document.createElement("tr");
      tr.innerHTML = '<td class="mono"></td><td></td><td class="mono"></td><td class="mono"></td><td class="mono"></td><td></td>';
      tr.cells[0].textContent = jid;
      tr.cells[1].textContent = r.ok ? "PASS" : "FAIL";
      tr.cells[1].className = r.ok ? "status-ok" : "status-err";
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
      $("statusText").textContent = "需要 Token";
      $("statusText").className = "status-err";
      $("authBar").classList.add("show");
      return;
    }
    if (!r.ok || !r.data) {
      $("statusText").textContent = "异常 HTTP " + r.status;
      $("statusText").className = "status-err";
      return;
    }
    renderState(r.data);
  } catch (_) {
    $("statusText").textContent = "连接断开";
    $("statusText").className = "status-err";
  }
}

for (const el of document.querySelectorAll('input[name="gmMode"]')) {
  el.addEventListener("change", syncModeUI);
}
for (const id of ["gmTunnelIp", "gmTunnelPort"]) {
  $(id).addEventListener("input", () => { tunnelEdited = true; });
}
for (const id of ["cfgGameDir", "cfgFixtureDir", "cfgMap", "cfgSpawnIni", "cfgUdpHost", "cfgUdpPort", "cfgNewToken", "cfgClearToken"]) {
  $(id).addEventListener("input", () => { configDirty = true; });
}

$("lnkRefresh").addEventListener("click", e => { e.preventDefault(); configDirty = false; refresh(); });
$("btnSaveToken").addEventListener("click", () => {
  setToken($("authToken").value.trim());
  $("authBar").classList.remove("show");
  refresh();
});

$("btnStart").addEventListener("click", async () => {
  const mode = currentMode();
  setMsg($("mainMsg"), "正在生成开局并入队...");
  const payload = {
    mode,
    map_name: $("gmMap").value,
    difficulty: Number($("gmDifficulty").value),
    side: Number($("gmSide").value),
    color: Number($("gmColor").value),
    unit_count: Number($("gmUnitCount").value || 0),
    credits: Number($("gmCredits").value || 10000),
    game_speed: Number($("gmSpeed").value),
    superweapons: $("gmSuperweapons").checked,
    crates: $("gmCrates").checked,
    target: $("enqTarget").value.trim(),
    cmd: $("enqCmd").value.trim(),
  };
  if (mode === "1p") {
    payload.total_players = Number($("gmTotalPlayers").value || 2);
  } else {
    payload.ai_players = Number($("gm2pAiCount").value || 0);
    payload.p2_side = Number($("gmP2Side").value);
    payload.p2_color = Number($("gmP2Color").value);
    payload.tunnel_ip = $("gmTunnelIp").value.trim();
    payload.tunnel_port = Number($("gmTunnelPort").value || 0);
  }
  const r = await api("/api/ui/start", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  if (r.ok && r.data) {
    if (r.data.spawn_ini) $("enqSpawnIni").value = r.data.spawn_ini;
    if (mode === "2p" && r.data.win_spawn_ini) {
      lastWinIni = r.data.win_spawn_ini;
      $("winJobMeta").textContent = `job_id=${r.data.job_id}（iPad 份已入队，Seed=${r.data.seed}）`;
      $("winBox").classList.add("show");
      setMsg($("mainMsg"), `iPad 份已入队：${r.data.job_id}，请下载 Windows 份`, "ok");
    } else {
      $("winBox").classList.remove("show");
      setMsg($("mainMsg"), `已入队：${r.data.job_id}` + (r.data.target ? `（target=${r.data.target}）` : ""), "ok");
    }
    refresh();
  } else {
    setMsg($("mainMsg"), (r.data && (r.data.detail || r.data.error)) || ("入队失败 HTTP " + r.status), "err");
  }
});

$("btnDownloadWin").addEventListener("click", () => {
  if (!lastWinIni) return;
  const blob = new Blob([lastWinIni], { type: "text/plain;charset=utf-8" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = "spawn.ini";
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
});

$("btnClearQueue").addEventListener("click", async () => {
  const r = await api("/api/ui/clear", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ queues: true }),
  });
  setMsg($("mainMsg"), r.ok ? "队列已清空" : "清空失败", r.ok ? "ok" : "err");
  refresh();
});

$("btnSaveCfg").addEventListener("click", async () => {
  setMsg($("cfgMsg"), "保存中...");
  const payload = {
    game_dir: $("cfgGameDir").value.trim(),
    fixture_dir: $("cfgFixtureDir").value.trim(),
    map_name: $("cfgMap").value.trim(),
    spawn_ini: $("cfgSpawnIni").value.trim(),
    udp_host: $("cfgUdpHost").value.trim(),
    udp_port: Number($("cfgUdpPort").value || 0),
  };
  const newTok = $("cfgNewToken").value;
  if ($("cfgClearToken").checked) payload.token = "";
  else if (newTok) payload.token = newTok;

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
    setMsg($("cfgMsg"), "服务端参数已生效", "ok");
    refresh();
  } else {
    setMsg($("cfgMsg"), (r.data && (r.data.detail || r.data.error)) || ("保存失败 HTTP " + r.status), "err");
  }
});

$("btnLoadPreset").addEventListener("click", async () => {
  const p = $("selPresetLoad").value;
  if (!p) return;
  const r = await api("/api/ui/preset?path=" + encodeURIComponent(p));
  if (r.ok && r.data) {
    $("enqSpawnIni").value = r.data.content || "";
    setMsg($("rawMsg"), "已载入预设", "ok");
  } else {
    setMsg($("rawMsg"), (r.data && r.data.error) || "载入失败", "err");
  }
});

$("btnEnqueueRaw").addEventListener("click", async () => {
  setMsg($("rawMsg"), "入队中...");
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
    setMsg($("rawMsg"), `已按原始文本入队：${r.data.job_id}`, "ok");
    refresh();
  } else {
    setMsg($("rawMsg"), (r.data && (r.data.detail || r.data.error)) || ("入队失败 HTTP " + r.status), "err");
  }
});

$("btnClearResults").addEventListener("click", async () => {
  await api("/api/ui/clear", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ results: true }),
  });
  refresh();
});

$("authToken").value = getToken();
syncModeUI();
refresh();
setInterval(refresh, 3000);
</script>
</body>
</html>
"""


def _is_usable_lan_ipv4(ip: str) -> bool:
    if not ip or ":" in ip:
        return False
    return not (ip.startswith("127.") or ip.startswith("0.") or ip.startswith("169.254."))


def detect_lan_ip() -> str:
    """Detect a non-loopback local IPv4 address using stdlib only; never returns 127.0.0.1."""
    for probe in (("192.0.2.1", 80), ("8.8.8.8", 80), ("10.255.255.255", 1)):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(probe)
            ip = s.getsockname()[0]
            if _is_usable_lan_ipv4(ip):
                return ip
        except OSError:
            pass
        finally:
            s.close()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if _is_usable_lan_ipv4(ip):
                return ip
    except OSError:
        pass
    return ""


def build_skirmish_spawn_ini(params: dict) -> str:
    """Build a valid 1P-vs-AI RA2/YR spawn.ini from Web UI match settings."""
    total_players = max(2, min(8, int(params.get("total_players", 2))))
    ai_players = total_players - 1
    difficulty = max(0, min(2, int(params.get("difficulty", 1))))
    side = max(0, min(9, int(params.get("side", 1))))
    color = max(0, min(7, int(params.get("color", 1))))
    unit_count = max(0, min(50, int(params.get("unit_count", 10))))
    credits = max(0, min(1000000, int(params.get("credits", 10000))))
    game_speed = max(0, min(6, int(params.get("game_speed", 1))))
    superweapons = bool(params.get("superweapons", True))
    crates = bool(params.get("crates", True))
    seed = int(params.get("seed") or random.randint(10000, 99999))

    def _b(v: bool) -> str:
        return "True" if v else "False"

    lines = [
        "[Settings]",
        "Name=Player1",
        "Scenario=mp.dat",
        "PlayerCount=1",
        f"Side={side}",
        "IsSpectator=False",
        f"Color={color}",
        f"AIPlayers={ai_players}",
        f"Seed={seed}",
        "Ra2Mode=False",
        "ShortGame=False",
        f"Crates={_b(crates)}",
        "BuildOffAlly=True",
        f"Superweapons={_b(superweapons)}",
        "MCVRedeploy=True",
        "MultiEngineer=False",
        "BridgeDestroy=True",
        "AlliesAllowed=True",
        f"Credits={credits}",
        f"UnitCount={unit_count}",
        f"GameSpeed={game_speed}",
        "GameMode=1",
        "Bases=Yes",
        "FogOfWar=No",
        "SidebarHack=Yes",
        "AttackNeutralUnits=Yes",
        "ConnTimeout=600",
        "ReconnectTimeout=400",
        "disable_reconn=True",
        "clicks=10",
        "quick_match=False",
        "fix_bug=False",
        "AST=False",
        "GameID=22628865",
        "UU=63443",
        "block_t=false",
        "sss=False",
        "ss=True",
        "Protocol=1",
        "DisableChat=False",
        "Port=28581",
        "game_version=0",
        "ally_repair=false",
        "",
        "[HouseHandicaps]",
    ]
    for i in range(2, total_players + 1):
        lines.append(f"Multi{i}={difficulty}")

    lines += ["", "[HouseCountries]"]
    ai_countries = [c for c in range(10) if c != side]
    for idx, i in enumerate(range(2, total_players + 1)):
        lines.append(f"Multi{i}={ai_countries[idx % len(ai_countries)]}")

    lines += ["", "[HouseColors]"]
    ai_colors = [c for c in (4, 2, 3, 5, 6, 7, 0, 1) if c != color]
    for idx, i in enumerate(range(2, total_players + 1)):
        lines.append(f"Multi{i}={ai_colors[idx % len(ai_colors)]}")

    lines += ["", "[SpawnLocations]"]
    for i in range(1, total_players + 1):
        lines.append(f"Multi{i}=")
    lines.append("")
    return "\n".join(lines)


def build_2p_spawn_inis(params: dict):
    """Build paired (ipad_p1_ini, win_p2_ini, seed, game_id) for 2P LAN (iPad vs Win)."""
    ai_players = max(0, min(6, int(params.get("ai_players", 0))))
    total_players = 2 + ai_players
    difficulty = max(0, min(2, int(params.get("difficulty", 1))))
    p1_side = max(0, min(9, int(params.get("side", 1))))
    p1_color = max(0, min(7, int(params.get("color", 1))))
    p2_side = max(0, min(9, int(params.get("p2_side", 6))))
    p2_color = max(0, min(7, int(params.get("p2_color", 5))))
    unit_count = max(0, min(50, int(params.get("unit_count", 10))))
    credits = max(0, min(1000000, int(params.get("credits", 10000))))
    game_speed = max(0, min(6, int(params.get("game_speed", 1))))
    superweapons = bool(params.get("superweapons", True))
    crates = bool(params.get("crates", True))
    tunnel_ip = str(params.get("tunnel_ip") or "").strip()
    if not tunnel_ip:
        raise ValueError("tunnel_ip is required for 2P LAN mode")
    tunnel_port = int(params.get("tunnel_port", 50000))
    if tunnel_port <= 0 or tunnel_port > 65535:
        raise ValueError("tunnel_port must be 1..65535")
    seed = int(params.get("seed") or random.randint(100000, 999999))
    game_id = int(params.get("game_id") or random.randint(10000000, 99999999))
    port1 = int(params.get("port1", 28581))
    port2 = int(params.get("port2", 28582))

    def _b(v: bool) -> str:
        return "True" if v else "False"

    ai_countries = [c for c in range(10) if c not in (p1_side, p2_side)]
    ai_colors = [c for c in (4, 2, 3, 6, 7, 0, 1, 5) if c not in (p1_color, p2_color)]

    def _render(me_name, me_side, me_color, me_port, ot_name, ot_side, ot_color, ot_port):
        lines = [
            "[Settings]",
            f"Name={me_name}",
            "Scenario=mp.dat",
            "PlayerCount=2",
            f"Side={me_side}",
            "IsSpectator=False",
            f"Color={me_color}",
            f"AIPlayers={ai_players}",
            f"Seed={seed}",
            "Ra2Mode=False",
            "ShortGame=False",
            f"Crates={_b(crates)}",
            "BuildOffAlly=True",
            f"Superweapons={_b(superweapons)}",
            "MCVRedeploy=True",
            "MultiEngineer=False",
            "BridgeDestroy=True",
            "AlliesAllowed=True",
            f"Credits={credits}",
            f"UnitCount={unit_count}",
            f"GameSpeed={game_speed}",
            "GameMode=1",
            "Bases=Yes",
            "FogOfWar=No",
            "SidebarHack=Yes",
            "AttackNeutralUnits=Yes",
            "ConnTimeout=600",
            "ReconnectTimeout=400",
            "disable_reconn=True",
            "clicks=10",
            "quick_match=False",
            "fix_bug=False",
            "AST=False",
            f"GameID={game_id}",
            "UU=63443",
            "block_t=false",
            "sss=False",
            "ss=True",
            "Protocol=1",
            "DisableChat=False",
            f"Port={me_port}",
            "game_version=0",
            "ally_repair=false",
            "",
            "[Other1]",
            f"Name={ot_name}",
            f"Side={ot_side}",
            "IsSpectator=False",
            f"Color={ot_color}",
            "Ip=0.0.0.0",
            f"Port={ot_port}",
        ]
        if ai_players > 0:
            lines += ["", "[HouseHandicaps]"]
            for i in range(3, total_players + 1):
                lines.append(f"Multi{i}={difficulty}")
            lines += ["", "[HouseCountries]"]
            for idx, i in enumerate(range(3, total_players + 1)):
                lines.append(f"Multi{i}={ai_countries[idx % len(ai_countries)]}")
            lines += ["", "[HouseColors]"]
            for idx, i in enumerate(range(3, total_players + 1)):
                lines.append(f"Multi{i}={ai_colors[idx % len(ai_colors)]}")

        lines += ["", "[SpawnLocations]"]
        for i in range(1, total_players + 1):
            lines.append(f"Multi{i}=")

        lines += [
            "",
            "[Tunnel]",
            f"Ip={tunnel_ip}",
            f"Port={tunnel_port}",
            "",
        ]
        return "\n".join(lines)

    ipad_ini = _render("Player1", p1_side, p1_color, port1, "Player2", p2_side, p2_color, port2)
    win_ini = _render("Player2", p2_side, p2_color, port2, "Player1", p1_side, p1_color, port1)
    return ipad_ini, win_ini, seed, game_id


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
        self.clients = {}
        self.packets_forwarded = 0
        self.packets_received = 0
        self.packets_dropped = 0
        self.running = True
        self.log_path = os.environ.get("RA2_TUNNEL_LOG", "")
        self.log_left = 60
        self.pending = {}
        self.pending_ttl = 15.0
        self.packets_queued = 0
        self.stale_mappings_cleared = 0

    @staticmethod
    def _bound_udp_ports():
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
            src_id, dst_id = struct.unpack("!HH", data[:4])
            if src_id != 0:
                self.clients[src_id] = addr
            action = "drop_unknown_dst"
            if dst_id == 0:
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
            if src_id in self.pending:
                now = time.time()
                for ts, pdata in self.pending.pop(src_id):
                    if now - ts <= self.pending_ttl:
                        self.sock.sendto(pdata, addr)
                        self.packets_forwarded += 1
                    else:
                        self.packets_dropped += 1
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
    """Job queues and live runtime configuration."""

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
        self.jobs = queue.Queue()
        self.targeted = {}
        self.cond = threading.Condition()
        self.results = {}
        self.done_events = {}
        self.win_downloads = {}  # job_id -> win spawn.ini text (bounded)
        self.lock = threading.Lock()
        if auto_enqueue:
            try:
                self.enqueue_fixture_job()
            except FixtureError as e:
                print(f"[mock] WARNING --auto-enqueue skipped: {e}", flush=True)

    def _spawn_bytes(self):
        with self.lock:
            spawn_ini = self.spawn_ini
            fixture_dir = self.fixture_dir
        if spawn_ini:
            if not os.path.isfile(spawn_ini):
                raise FixtureError(f"--spawn-ini file not found: {spawn_ini}")
            with open(spawn_ini, "rb") as f:
                return f.read()
        path = _find_ci(fixture_dir, ["spawn_2p_sample.ini"])
        if not path:
            raise FixtureError(f"spawn_2p_sample.ini not found in fixture dir {fixture_dir}")
        with open(path, "rb") as f:
            return f.read()

    def _map_bytes(self, map_override: str = ""):
        with self.lock:
            fixture_dir = self.fixture_dir
            game_dir = self.game_dir
            map_name = map_override or self.map_name
        path = None
        if map_name:
            if os.path.isfile(map_name):
                path = map_name
            else:
                path = _find_ci(game_dir, [map_name])
            if not path:
                raise FixtureError(f"map {map_name!r} not found (game dir {game_dir!r})")
        if not path:
            path = _find_ci(fixture_dir, ["mp.dat"])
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

    def build_fixture_files(self, spawn_override: bytes = None, file_overrides: dict = None,
                            map_override: str = ""):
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
            raw["mp.dat"] = self._map_bytes(map_override=map_override)
        if raw["spawner.xdp"] is None:
            raw["spawner.xdp"] = self._spawner_bytes()
        return {k: base64.b64encode(v).decode("ascii") for k, v in raw.items()}

    def enqueue_fixture_job(self, spawn_override: bytes = None, target: str = None,
                            file_overrides: dict = None, cmd: str = None,
                            map_override: str = ""):
        payload = {
            "job_id": f"mock-{uuid.uuid4().hex[:10]}",
            "cmd": base64.b64encode((cmd or "gamemd-spawn.exe -SPAWN").encode("utf-8")).decode("ascii"),
            "files": (self.build_fixture_files(spawn_override, file_overrides, map_override=map_override)
                      if map_override else self.build_fixture_files(spawn_override, file_overrides)),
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

    def save_win_download(self, job_id: str, ini_text: str):
        with self.lock:
            self.win_downloads[job_id] = ini_text
            while len(self.win_downloads) > 64:
                oldest = next(iter(self.win_downloads))
                del self.win_downloads[oldest]

    def claim(self, client_id: str, timeout: float):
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
                "detected_lan_ip": detect_lan_ip(),
                "game_dir": self.game_dir,
                "game_dir_exists": bool(self.game_dir and os.path.isdir(self.game_dir)),
                "map_name": self.map_name,
                "spawn_ini": self.spawn_ini,
                "fixture_dir": self.fixture_dir,
                "fixture_dir_exists": bool(self.fixture_dir and os.path.isdir(self.fixture_dir)),
                "has_token": bool(self.token),
            }


def make_handler(state: LobbyState, tunnel):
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
            if parsed.path.startswith("/api/ui/download/") and parsed.path.endswith("/spawn.ini"):
                job_id = parsed.path[len("/api/ui/download/"):-len("/spawn.ini")]
                with state.lock:
                    ini_text = state.win_downloads.get(job_id)
                if ini_text is None:
                    self._send_json(404, {"error": "download_not_found"})
                    return
                raw = ini_text.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Disposition", 'attachment; filename="spawn.ini"')
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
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
            if parsed.path == "/api/ui/start":
                try:
                    spec = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"error": f"bad_json: {e}"})
                    return
                if not isinstance(spec, dict):
                    self._send_json(400, {"error": "start body must be a JSON object"})
                    return
                mode = str(spec.get("mode") or "1p").strip().lower()
                map_override = str(spec.get("map_name") or "").strip()
                target = str(spec.get("target") or "").strip() or None
                cmd = str(spec.get("cmd") or "").strip() or None
                if mode == "2p":
                    try:
                        ipad_ini, win_ini, seed, game_id = build_2p_spawn_inis(spec)
                    except (TypeError, ValueError) as e:
                        self._send_json(400, {"error": "invalid_match_settings", "detail": str(e)})
                        return
                    try:
                        job_id = state.enqueue_fixture_job(
                            spawn_override=ipad_ini.encode("utf-8"),
                            target=target,
                            cmd=cmd,
                            map_override=map_override,
                        )
                    except FixtureError as e:
                        self._send_json(503, {"error": "fixture_unavailable", "detail": str(e)})
                        return
                    state.save_win_download(job_id, win_ini)
                    self._send_json(200, {
                        "ok": True,
                        "mode": "2p",
                        "job_id": job_id,
                        "target": target,
                        "seed": seed,
                        "game_id": game_id,
                        "spawn_ini": ipad_ini,
                        "win_spawn_ini": win_ini,
                        "win_download_url": f"/api/ui/download/{job_id}/spawn.ini",
                    })
                    return
                try:
                    ini_text = build_skirmish_spawn_ini(spec)
                except (TypeError, ValueError) as e:
                    self._send_json(400, {"error": "invalid_match_settings", "detail": str(e)})
                    return
                try:
                    job_id = state.enqueue_fixture_job(
                        spawn_override=ini_text.encode("utf-8"),
                        target=target,
                        cmd=cmd,
                        map_override=map_override,
                    )
                except FixtureError as e:
                    self._send_json(503, {"error": "fixture_unavailable", "detail": str(e)})
                    return
                self._send_json(200, {"ok": True, "mode": "1p", "job_id": job_id, "target": target, "spawn_ini": ini_text})
                return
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
