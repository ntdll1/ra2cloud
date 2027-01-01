#!/usr/bin/env python3
"""
RA2 LAN Lobby HTTP Bridge + CnCNet/RA2OL UDP Tunnel Relay.

Usage (from the repository root):
  python3 lobby/lan_lobby.py --host 0.0.0.0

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
  - POST /api/ui/start                    -> generate 1P or paired 2P spawn.ini and enqueue immediately
  - POST /api/ui/config                   -> update runtime config
  - POST /api/ui/clear                    -> clear queued jobs and/or recorded results
  - GET  /api/room/info                   -> public room summary (discovery & direct probe)
  - POST /api/room/join                   -> interactive guest join (auto-seat, ready=false)
  - POST /api/room/ready                  -> guest ready toggle
  - POST /api/room/leave                  -> guest leave room and clear slot
  - GET  /api/room/state                  -> long-poll room state snapshot (since_rev & heartbeat)
  - GET  /api/room/map-preview            -> lightweight map preview INI sections for non-local maps
  - POST /api/room/update                 -> host mutation of room settings and 8 slots
  - POST /api/room/start                  -> start match from current authoritative room state

Also runs a local CnCNet/RA2OL UDP tunnel relay on UDP <udp_host>:<udp_port>
and a UDP LAN room discovery responder on UDP <discovery_port> (default 16081).
"""
import argparse
import base64
import gzip
import ipaddress
import json
import os
import queue
import random
import re
import socket
import struct
import subprocess
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

def _detect_fixture_dir():
    # Resolve relative to this file so the lobby works from any working directory.
    here = os.path.dirname(os.path.realpath(__file__))
    root = os.path.dirname(here)
    for c in (
        os.path.join(root, "aot", "fixtures"),
        os.path.join(root, "ra2-ipad", "fixtures"),
        os.path.join(root, "fixtures"),
    ):
        c = os.path.normpath(c)
        if os.path.isdir(c):
            # The parent directory includes skirmish presets and spawn_2p_sample.ini.
            return c
    return ""


FIXTURE_DIR = _detect_fixture_dir()
OFFICIAL_MAP_DIRS = ("/workspace/ra2-dl/ht/x_all/RA2/Map/Official",)

WEB_UI_HTML = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>RA2 LAN Lobby</title>
<style>
  * { box-sizing: border-box; border-radius: 0 !important; }
  body {
    margin: 0;
    background: #f5f5f5;
    color: #111111;
    font: 13px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Microsoft YaHei", sans-serif;
  }
  .wrap { max-width: 1080px; margin: 16px auto; padding: 0 12px; }
  .bar {
    background: #ffffff;
    border: 1px solid #cccccc;
    padding: 8px 12px;
    display: flex;
    justify-content: space-between;
    align-items: center;
    flex-wrap: wrap;
    gap: 8px;
    margin-bottom: 10px;
  }
  .bar h1 { margin: 0; font-size: 15px; font-weight: 600; }
  .status-line { font-size: 12px; color: #333333; display: flex; gap: 12px; flex-wrap: wrap; align-items: center; }
  .layout { display: grid; grid-template-columns: 1fr 290px; gap: 10px; align-items: start; }
  @media (max-width: 820px) { .layout { grid-template-columns: 1fr; } }
  .panel { background: #ffffff; border: 1px solid #cccccc; padding: 12px; margin-bottom: 10px; }
  .panel-title { font-size: 13px; font-weight: 600; margin: 0 0 8px 0; padding-bottom: 5px; border-bottom: 1px solid #e0e0e0; }
  table.slots { width: 100%; border-collapse: collapse; font-size: 12px; }
  table.slots th, table.slots td { border: 1px solid #d8d8d8; padding: 4px 5px; text-align: left; }
  table.slots th { background: #f0f0f0; font-weight: 600; color: #222222; }
  table.slots tr.empty-row { background: #fafafa; color: #777777; }
  table.slots select { width: 100%; padding: 3px 4px; border: 1px solid #bbbbbb; background: #ffffff; color: #111111; font: inherit; }
  table.slots tr.empty-row select { color: #777777; background: #f8f8f8; }
  .field { margin-bottom: 8px; }
  .field label { display: block; font-size: 12px; font-weight: 600; color: #222222; margin-bottom: 3px; }
  .field input[type="text"], .field input[type="number"], .field input[type="password"], .field select, textarea {
    width: 100%;
    padding: 4px 6px;
    border: 1px solid #bbbbbb;
    background: #ffffff;
    color: #111111;
    font: inherit;
  }
  .row2 { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; }
  .checks { display: flex; gap: 14px; flex-wrap: wrap; margin: 8px 0; }
  .checks label { display: inline-flex; align-items: center; gap: 5px; font-size: 12px; cursor: pointer; }
  .rule-grid { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 6px 12px; margin: 0; }
  @media (max-width: 1000px) { .rule-grid { grid-template-columns: repeat(3, minmax(0, 1fr)); } }
  @media (max-width: 560px) { .rule-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
  .net-box { border: 1px solid #d0d0d0; background: #f9f9f9; padding: 8px; margin: 8px 0; }
  .net-box .sub, #networkSettings .sub { font-size: 11px; color: #555555; margin-bottom: 6px; }
  .actions { display: flex; gap: 8px; align-items: center; flex-wrap: wrap; margin-top: 10px; }
  button, a.btn {
    display: inline-block;
    padding: 6px 12px;
    border: 1px solid #888888;
    background: #efefef;
    color: #111111;
    font: inherit;
    font-weight: 600;
    cursor: pointer;
    text-decoration: none;
  }
  button:hover, a.btn:hover { background: #e2e2e2; }
  button.primary { background: #222222; color: #ffffff; border-color: #222222; }
  button.primary:hover { background: #000000; }
  .msg { font-size: 12px; margin-top: 8px; min-height: 16px; }
  .msg.ok { color: #1b5e20; }
  .msg.err { color: #b71c1c; }
  .hint-box { border: 1px solid #d8d8d8; background: #fafafa; padding: 8px 10px; font-size: 12px; color: #333333; margin-top: 10px; }
  .hint-box code { background: #eeeeee; padding: 1px 4px; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 11px; }
  details { background: #ffffff; border: 1px solid #cccccc; padding: 8px 12px; margin-bottom: 10px; }
  .relay-save-actions { margin: 4px 0 12px; gap: 8px; }
  #networkSettings #relayPanel { margin-top: 12px; margin-bottom: 0; }
  details summary { cursor: pointer; font-weight: 600; font-size: 13px; }
  .adv-body { margin-top: 10px; border-top: 1px solid #e0e0e0; padding-top: 10px; }
  table.mini { width: 100%; border-collapse: collapse; font-size: 12px; margin-top: 6px; }
  table.mini th, table.mini td { border: 1px solid #dddddd; padding: 4px 6px; text-align: left; }
  table.mini th { background: #f0f0f0; }
  textarea { min-height: 130px; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12px; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 12px; }
  .tag-on { color: #1b5e20; font-weight: 600; }
  .tag-off { color: #777777; }
</style>
</head>
<body>
<div class="wrap">
  <div class="bar">
    <h1>RA2 LAN Lobby</h1>
    <div class="status-line">
      <span>Online players: <strong id="stOnline">0</strong></span>
      <span>Waiting to start: <strong id="stQueue">0</strong></span>
      <span>Completed: <strong id="stDone">0</strong></span>
      <button type="button" onclick="refreshState()">Refresh</button>
    </div>
  </div>

  <div class="layout">
    <div>
      <div class="panel">
        <div class="panel-title">Room Slots (1-8)</div>
        <table class="slots">
          <thead>
            <tr>
              <th style="width:28px">#</th>
              <th>Player / AI</th>
              <th style="width:86px">Country</th>
              <th style="width:76px">Color</th>
              <th style="width:68px">Position</th>
              <th style="width:68px">Team</th>
            </tr>
          </thead>
          <tbody id="slotBody"></tbody>
        </table>
        <div class="hint-box">
          <div><strong>How to Join</strong></div>
          <div>Connect all devices to the same local network. iPad: enter the lobby address in the game <code id="hintUrl">http://&lt;LAN_IP&gt;:16080</code>.</div>
          <div>Windows: copy <code>game-client/ra2ol_win_client.ps1</code> to the game directory and run: <code id="hintPs1">powershell -ExecutionPolicy Bypass -File ra2ol_win_client.ps1 -Server http://&lt;LAN_IP&gt;:16080</code></div>
          <div>Host: start the lobby from the repository root with <code>python3 lobby/lan_lobby.py --host 0.0.0.0</code>.</div>
          <div>Players join the room automatically when they connect. The host then clicks "Start Match".</div>
        </div>
      </div>
      <div class="panel" id="matchRulesPanel">
        <div class="panel-title">Game Rules</div>
        <div class="checks rule-grid">
          <label><input id="fSw" type="checkbox" checked> Superweapons</label>
          <label><input id="fCrates" type="checkbox" checked> Crates</label>
          <label><input id="fShortGame" type="checkbox" checked> Short Game</label>
          <label><input id="fMCVRedeploy" type="checkbox" checked> MCV Redeployment</label>
          <label><input id="fBuildOffAlly" type="checkbox" checked> Build Off Ally</label>
          <label><input id="fMultiEngineer" type="checkbox"> Multiplayer Engineers</label>
          <label><input id="fBridgeDestroy" type="checkbox" checked> Bridge Destruction</label>
          <label><input id="fAlliesAllowed" type="checkbox" checked> Allies Allowed</label>
          <label><input id="fFogOfWar" type="checkbox"> Fog of War</label>
          <label><input id="fRa2Mode" type="checkbox"> Original Red Alert 2 Mode</label>
          <label><input id="fBases" type="checkbox" checked> Starting Bases</label>
          <label><input id="fAttackNeutralUnits" type="checkbox" checked> Attack Neutral Units</label>
          <label><input id="fDisableChat" type="checkbox"> Disable Chat</label>
        </div>
      </div>
    </div>

    <div>
      <div class="panel">
        <div class="panel-title">Game Settings</div>
        <div class="field">
          <label for="fMap">Map</label>
          <select id="fMap"></select>
        </div>
        <div class="row2">
          <div class="field">
            <label for="fUnits">Starting Units</label>
            <input id="fUnits" type="number" min="0" max="10" value="10">
          </div>
          <div class="field">
            <label for="fCredits">Starting Credits</label>
            <input id="fCredits" type="number" min="0" max="100000" step="1000" value="10000">
          </div>
        </div>
        <div class="field">
          <label for="fSpeed">Game Speed</label>
          <select id="fSpeed"></select>
        </div>
        <div class="actions">
          <button type="button" class="primary" onclick="startMatch()">Start Match</button>
          <button type="button" onclick="clearQueues()">Clear Queue</button>
        </div>
        <div id="startMsg" class="msg"></div>
      </div>
    </div>
  </div>

  <details id="relayDetails">
    <summary>UDP Tunnel Relay</summary>
    <div class="adv-body">
      <div id="networkSettings">
        <div class="field">
          <label for="fNetMode">Network Mode</label>
          <select id="fNetMode" onchange="onNetModeChange()">
            <option value="direct" selected>LAN Direct (Default)</option>
            <option value="tunnel">UDP Tunnel Relay</option>
          </select>
        </div>
        <div id="directBox">
          <div class="sub">The lobby automatically uses the IP address each player connects from; you can enter a different address if needed. Make sure game UDP ports (starting at 28581) are reachable between players.</div>
          <div id="directIpRows"></div>
        </div>
        <div id="tunnelBox" style="display:none">
          <div class="row2">
            <div class="field">
              <label for="fTunnelIpSelect">Detected LAN IP</label>
              <select id="fTunnelIpSelect" onchange="onTunnelIpSelect()"></select>
            </div>
            <div class="field">
              <label for="fTunnelIp">LAN IP (manual entry optional)</label>
              <input id="fTunnelIp" type="text" placeholder="e.g. 192.168.1.10">
            </div>
          </div>
        </div>
        <div class="row2" style="margin-top:8px">
          <div class="field"><label for="cfgUdpHost">UDP Relay Listening Address</label><input id="cfgUdpHost" type="text"></div>
          <div class="field"><label for="cfgUdpPort">UDP Relay Port (0 to disable)</label><input id="cfgUdpPort" type="number" min="0" max="65535"></div>
        </div>
        <div id="relaySaveActions" class="actions relay-save-actions">
          <button type="button" onclick="saveRelayConfig()">Save UDP Relay Settings</button>
          <span id="relayCfgMsg" class="msg" style="margin:0"></span>
        </div>
      <div id="relayPanel">
        <div class="panel-title" style="margin-top:12px">Live UDP Relay Statistics (refreshes every 2 seconds)</div>
        <div class="status-line" id="relaySummary">
          <span>Listening: <strong id="rlBind">-</strong></span>
          <span>Received: <strong id="rlRx">0</strong></span>
          <span>Forwarded: <strong id="rlFwd">0</strong></span>
          <span>Queued: <strong id="rlQueued">0</strong></span>
          <span>Dropped: <strong id="rlDrop">0</strong></span>
          <span>Pending: <strong id="rlPending">0</strong></span>
        </div>
        <div class="row2" style="margin-top:8px">
          <div>
            <div class="sub" style="font-size:12px;color:#333">Registered Relay Clients</div>
            <table class="mini">
              <thead><tr><th>Client ID</th><th>Hex ID</th><th>Source Address</th><th>Packets</th><th>Last Seen</th></tr></thead>
              <tbody id="relayClients"><tr><td colspan="5">No clients have sent packets to the relay yet</td></tr></tbody>
            </table>
          </div>
          <div>
            <div class="sub" style="font-size:12px;color:#333">All UDP Sources (including unregistered)</div>
            <table class="mini">
              <thead><tr><th>Source Address</th><th>Packets</th><th>Last Client ID</th><th>Last Seen</th></tr></thead>
              <tbody id="relaySources"><tr><td colspan="4">No UDP packets yet</td></tr></tbody>
            </table>
          </div>
        </div>
        <div class="hint-box" id="relayDiag">Waiting for a match to start.</div>
        <div class="panel-title" style="margin-top:10px">Last Match Network Details</div>
        <table class="mini">
          <thead><tr><th>Player</th><th>Recipient</th><th>Mode</th><th>Port</th><th>Other Players</th><th>Relay Address</th><th>Client Source IP</th></tr></thead>
          <tbody id="lastMatchTable"><tr><td colspan="7">No match started yet</td></tr></tbody>
        </table>
      </div>

      </div>

    </div>
  </details>

  <details id="advDetails">
    <summary>Advanced Settings</summary>
    <div class="adv-body">
      <div class="panel-title">Connected Clients</div>
      <table class="mini">
        <thead><tr><th>ID</th><th>Name</th><th>Client Identifier</th><th>Type</th><th>Source IP</th><th>Status</th></tr></thead>
        <tbody id="clientTable"><tr><td colspan="6">No players connected</td></tr></tbody>
      </table>

      <div class="panel-title" style="margin-top:12px">Server Settings</div>
      <div class="row2">
        <div class="field"><label for="cfgGameDir">Additional Map Directory (optional)</label><input id="cfgGameDir" type="text" placeholder="Leave blank to skip; enter the directory containing maps and spawner.xdp"></div>
        <div class="field"><label for="cfgFixtureDir">Preset Directory (optional)</label><input id="cfgFixtureDir" type="text" placeholder="Use bundled presets automatically"></div>
      </div>
      <div class="row2">
        <div class="field"><label>Server Token (leave blank to keep current)</label><input id="cfgToken" type="password" placeholder="Set a new token"></div>
        <div class="field"><label>Access Token for This Page</label><input id="uiBearer" type="password" placeholder="Required if the server has a token"></div>
      </div>
      <div class="actions" style="margin-top:4px">
        <button type="button" onclick="saveConfig()">Save Server Settings</button>
        <button type="button" onclick="clearToken()">Clear Token</button>
        <span id="cfgMsg" class="msg" style="margin:0"></span>
      </div>

      <div class="panel-title" style="margin-top:12px">Recent Matches</div>
      <table class="mini">
        <thead><tr><th>Match ID</th><th>Exit Code</th><th>Stats Size</th><th>Result</th></tr></thead>
        <tbody id="doneTable"><tr><td colspan="4">No matches recorded</td></tr></tbody>
      </table>
    </div>
  </details>
</div>

<script>
const $ = (id) => document.getElementById(id);
let initialized = false;
let latestClients = [];
let relayPort = 50000;
let lastSyncedRoomRev = 1;
let applyingRoomSync = false;
const manuallyEditedSlots = Array(8).fill(false);
const slotRoles = Array(8).fill("empty");
const DISMISSED_STORAGE_KEY = "ra2cloud.lobby.dismissedClients";
const dismissedClients = loadDismissedClients();

function loadDismissedClients() {
  try {
    const saved = JSON.parse(sessionStorage.getItem(DISMISSED_STORAGE_KEY) || "[]");
    return new Set(Array.isArray(saved) ? saved.map(String) : []);
  } catch (_) {
    return new Set();
  }
}

function saveDismissedClients() {
  try {
    sessionStorage.setItem(DISMISSED_STORAGE_KEY, JSON.stringify(Array.from(dismissedClients)));
  } catch (_) {
    // Storage may be unavailable; the in-memory set still lasts for this page.
  }
}

const SIDES = [
  [0,"Random"],[1,"America"],[2,"Korea"],[3,"France"],[4,"Germany"],[5,"Great Britain"],
  [6,"Libya"],[7,"Iraq"],[8,"Russia"],[9,"Cuba"],[10,"Yuri"]
];
const COLORS = [
  [0,"Yellow"],[1,"Red"],[2,"Blue"],[3,"Green"],[4,"Orange"],[5,"Light Blue"],[6,"Purple"],[7,"Pink"]
];
const DIFFS = [[2,"Easy AI"],[1,"Normal AI"],[0,"Hard AI"]];
const SPEEDS = [
  [1,"1 - Default (62.5 fps)"],[2,"2 - Slower (31 fps)"],[3,"3 - Slow (21 fps)"],[4,"4 - Slowest (16 fps)"],[0,"0 - Unlimited frame rate"]
];
const SLOT_DEFAULTS = [
  { role: "empty",              side: 1, color: 1, pos: "", team: 0 },
  { role: "empty",              side: 8, color: 2, pos: "", team: 0 },
  { role: "empty",              side: 2, color: 0, pos: "", team: 0 },
  { role: "empty",              side: 3, color: 3, pos: "", team: 0 },
  { role: "empty",              side: 4, color: 4, pos: "", team: 0 },
  { role: "empty",              side: 5, color: 5, pos: "", team: 0 },
  { role: "empty",              side: 6, color: 6, pos: "", team: 0 },
  { role: "ai:2",               side: 7, color: 7, pos: "", team: 0 },
];

function authHeaders(extra) {
  const h = Object.assign({}, extra || {});
  const tok = $("uiBearer").value.trim();
  if (tok) h["Authorization"] = "Bearer " + tok;
  return h;
}

function displayMapLabel(label) {
  const names = { fixture: "Bundled", game: "Additional", official: "Official" };
  return String(label == null ? "" : label).replace(/^\[(fixture|game|official)\] /,
    (_, tag) => "[" + names[tag] + "] ");
}

function displayLanLabel(item) {
  return String(item.label || item.ip || "")
    .replace("docker?", "possible Docker network")
    .replace("proxy/fake-ip", "proxy")
    .replace("cgnat/vpn", "shared network or VPN");
}

function displayResult(r) {
  if (r.ok) return "Success";
  if (r.reason === "missing_or_empty_stats") return "Failed: missing or empty stats";
  if (String(r.reason || "").startsWith("nonzero_rc:")) return "Failed: game exited with an error";
  return r.reason || "Failed";
}

async function api(path, method, body) {
  const opts = { method: method || "GET", headers: authHeaders() };
  if (body !== undefined) {
    opts.headers["Content-Type"] = "application/json";
    opts.body = JSON.stringify(body);
  }
  const resp = await fetch(path, opts);
  const text = await resp.text();
  let data = null;
  try { data = JSON.parse(text); } catch (_) { data = { raw: text }; }
  if (!resp.ok) throw new Error((data && (data.detail || data.error)) || ("HTTP " + resp.status));
  return data;
}

function setMsg(id, text, isErr) {
  const el = $(id);
  el.textContent = text;
  el.className = "msg " + (isErr ? "err" : "ok");
}

function fillSelect(sel, items, keepValue) {
  const prev = keepValue ? sel.value : null;
  sel.innerHTML = "";
  for (const [val, label] of items) {
    const o = document.createElement("option");
    o.value = String(val);
    o.textContent = label;
    sel.appendChild(o);
  }
  if (prev !== null && Array.from(sel.options).some(o => o.value === prev)) {
    sel.value = prev;
  }
}

function buildRoleOptions(sel, clients, keepValue) {
  const prev = keepValue ? sel.value : null;
  sel.innerHTML = "";
  const oEmpty = document.createElement("option");
  oEmpty.value = "empty";
  oEmpty.textContent = "Empty";
  sel.appendChild(oEmpty);

  const gClients = document.createElement("optgroup");
  gClients.label = "Online Players";
  for (const c of clients) {
    if (!c.online && prev !== "client:" + c.client_id) continue;
    const o = document.createElement("option");
    o.value = "client:" + c.client_id;
    const readySuffix = c.interactive ? (c.ready ? " [Ready]" : " [Not Ready]") : "";
    o.textContent = `${c.player_id} - ${c.name}${readySuffix}${c.online ? "" : " (offline)"}`;
    gClients.appendChild(o);
  }
  const oDef = document.createElement("option");
  oDef.value = "client:__default__";
  oDef.textContent = "Default Player (shared queue)";
  gClients.appendChild(oDef);
  sel.appendChild(gClients);

  const gAi = document.createElement("optgroup");
  gAi.label = "Computer Players";
  for (const [dval, dlabel] of DIFFS) {
    const o = document.createElement("option");
    o.value = "ai:" + dval;
    o.textContent = dlabel;
    gAi.appendChild(o);
  }
  sel.appendChild(gAi);

  if (prev !== null && Array.from(sel.options).some(o => o.value === prev)) {
    sel.value = prev;
  }
}

function initSlots(clients) {
  const tbody = $("slotBody");
  tbody.innerHTML = "";
  const posOpts = [["", "Random"], ...Array.from({length: 8}, (_, i) => [String(i), "Position " + (i + 1)])];
  const teamOpts = [[0, "None"], [1, "Team A"], [2, "Team B"], [3, "Team C"], [4, "Team D"]];

  for (let i = 0; i < 8; i++) {
    const def = SLOT_DEFAULTS[i];
    const tr = document.createElement("tr");
    tr.id = "slotRow_" + i;

    const tdIdx = document.createElement("td");
    tdIdx.textContent = String(i + 1);
    tr.appendChild(tdIdx);

    const tdRole = document.createElement("td");
    const sRole = document.createElement("select");
    sRole.id = "slotRole_" + i;
    buildRoleOptions(sRole, clients, false);
    sRole.value = def.role;
    slotRoles[i] = def.role;
    sRole.onchange = () => onSlotRoleChange(i);
    tdRole.appendChild(sRole);
    tr.appendChild(tdRole);

    const tdSide = document.createElement("td");
    const sSide = document.createElement("select");
    sSide.id = "slotSide_" + i;
    fillSelect(sSide, SIDES, false);
    sSide.value = String(def.side);
    tdSide.appendChild(sSide);
    tr.appendChild(tdSide);

    const tdColor = document.createElement("td");
    const sColor = document.createElement("select");
    sColor.id = "slotColor_" + i;
    fillSelect(sColor, COLORS, false);
    sColor.value = String(def.color);
    tdColor.appendChild(sColor);
    tr.appendChild(tdColor);

    const tdPos = document.createElement("td");
    const sPos = document.createElement("select");
    sPos.id = "slotPos_" + i;
    fillSelect(sPos, posOpts, false);
    sPos.value = def.pos;
    tdPos.appendChild(sPos);
    tr.appendChild(tdPos);

    const tdTeam = document.createElement("td");
    const sTeam = document.createElement("select");
    sTeam.id = "slotTeam_" + i;
    fillSelect(sTeam, teamOpts, false);
    sTeam.value = String(def.team);
    tdTeam.appendChild(sTeam);
    tr.appendChild(tdTeam);

    for (const control of [sSide, sColor, sPos, sTeam]) {
      control.onchange = () => {
        manuallyEditedSlots[i] = true;
        pushRoomUpdate();
      };
    }
    tbody.appendChild(tr);
    updateRowStyle(i);
  }
  initDefaultSlot8();
}

function initDefaultSlot8() {
  const role = $("slotRole_7");
  if (role && role.value === "empty" && !manuallyEditedSlots[7]) {
    role.value = "ai:2";
    slotRoles[7] = "ai:2";
    updateRowStyle(7);
  }
}

function placedClientIds() {
  const placed = new Set();
  for (let i = 0; i < 8; i++) {
    const role = $("slotRole_" + i).value;
    if (role.startsWith("client:")) placed.add(role.slice(7));
  }
  return placed;
}

function onSlotRoleChange(i) {
  const previous = slotRoles[i];
  const current = $("slotRole_" + i).value;
  manuallyEditedSlots[i] = true;
  slotRoles[i] = current;
  if (previous !== current && previous.startsWith("client:")) {
    const cid = previous.slice(7);
    if (cid && cid !== "__default__") {
      dismissedClients.add(cid);
      saveDismissedClients();
    }
  }
  updateRowStyle(i);
  if ($("fNetMode").value === "direct") renderDirectRows();
  pushRoomUpdate();
}

function autoFillOnlinePlayers(clients) {
  const placed = placedClientIds();
  let changed = false;
  for (const c of clients) {
    if (!c || !c.online || c.client_id == null) continue;
    const cid = String(c.client_id);
    if (!cid || cid === "__default__" || placed.has(cid) || dismissedClients.has(cid)) continue;

    let target = -1;
    for (let i = 0; i < 8; i++) {
      if (manuallyEditedSlots[i]) continue;
      const role = $("slotRole_" + i).value;
      if (role === "empty") {
        target = i;
        break;
      }
    }
    if (target < 0) break;
    $("slotRole_" + target).value = "client:" + cid;
    slotRoles[target] = "client:" + cid;
    placed.add(cid);
    updateRowStyle(target);
    changed = true;
  }
  if (changed && $("fNetMode").value === "direct") renderDirectRows();
}

function updateRowStyle(i) {
  const tr = $("slotRow_" + i);
  const role = $("slotRole_" + i).value;
  const isEmpty = role === "empty";
  tr.className = isEmpty ? "empty-row" : "";
  for (const k of ["slotSide_", "slotColor_", "slotPos_", "slotTeam_"]) {
    $(k + i).disabled = isEmpty;
  }
}

const MATCH_RULES = [
  ["ShortGame", "fShortGame"],
  ["MCVRedeploy", "fMCVRedeploy"],
  ["BuildOffAlly", "fBuildOffAlly"],
  ["MultiEngineer", "fMultiEngineer"],
  ["BridgeDestroy", "fBridgeDestroy"],
  ["AlliesAllowed", "fAlliesAllowed"],
  ["FogOfWar", "fFogOfWar"],
  ["Ra2Mode", "fRa2Mode"],
  ["Bases", "fBases"],
  ["AttackNeutralUnits", "fAttackNeutralUnits"],
  ["DisableChat", "fDisableChat"],
];

function collectAllSlots() {
  const out = [];
  for (let i = 0; i < 8; i++) {
    const roleEl = $("slotRole_" + i);
    const role = roleEl ? roleEl.value : "empty";
    const base = {
      slot: i + 1,
      side: parseInt($("slotSide_" + i).value, 10),
      color: parseInt($("slotColor_" + i).value, 10),
      pos: $("slotPos_" + i).value,
      team: parseInt($("slotTeam_" + i).value, 10),
    };
    if (role === "empty") {
      out.push(Object.assign(base, { kind: "empty" }));
    } else if (role.startsWith("client:")) {
      const cid = role.slice(7);
      const found = latestClients.find(c => c.client_id === cid);
      out.push(Object.assign(base, {
        kind: "human",
        client_id: cid,
        name: found ? found.name : `Player${i + 1}`,
      }));
    } else if (role.startsWith("ai:")) {
      out.push(Object.assign(base, {
        kind: "ai",
        difficulty: parseInt(role.slice(3), 10),
        locked: Boolean(manuallyEditedSlots[i]),
      }));
    }
  }
  return out;
}

function pushRoomUpdate() {
  if (!initialized || applyingRoomSync) return;
  const payload = {
    network_mode: $("fNetMode").value || "direct",
    tunnel_ip: $("fTunnelIp").value.trim(),
    settings: {
      map_name: $("fMap").value,
      unit_count: parseInt($("fUnits").value || "10", 10),
      credits: parseInt($("fCredits").value || "10000", 10),
      game_speed: parseInt($("fSpeed").value || "1", 10),
      superweapons: Boolean($("fSw").checked),
      crates: Boolean($("fCrates").checked),
      rules: Object.fromEntries(MATCH_RULES.map(([key, id]) => [key, Boolean($(id).checked)])),
    },
    slots: collectAllSlots(),
  };
  api("/api/room/update", "POST", payload).then(res => {
    if (res && typeof res.rev === "number") {
      lastSyncedRoomRev = res.rev;
    }
  }).catch(() => {});
}

function applyRoomSnapshot(room, clients) {
  if (!room || typeof room.rev !== "number" || room.rev === lastSyncedRoomRev) return false;
  applyingRoomSync = true;
  try {
    lastSyncedRoomRev = room.rev;
    if (room.network_mode && $("fNetMode") && ($("fNetMode").value !== room.network_mode)) {
      $("fNetMode").value = room.network_mode;
      const direct = room.network_mode === "direct";
      $("directBox").style.display = direct ? "block" : "none";
      $("tunnelBox").style.display = direct ? "none" : "block";
    }
    if (typeof room.tunnel_ip === "string" && room.tunnel_ip && $("fTunnelIp")) {
      $("fTunnelIp").value = room.tunnel_ip;
    }
    const rs = room.settings || {};
    if (rs.map_name && $("fMap") && Array.from($("fMap").options).some(o => o.value === rs.map_name)) {
      $("fMap").value = rs.map_name;
    }
    if (typeof rs.unit_count === "number" && $("fUnits")) $("fUnits").value = String(rs.unit_count);
    if (typeof rs.credits === "number" && $("fCredits")) $("fCredits").value = String(rs.credits);
    if (typeof rs.game_speed === "number" && $("fSpeed")) $("fSpeed").value = String(rs.game_speed);
    if (typeof rs.superweapons === "boolean" && $("fSw")) $("fSw").checked = rs.superweapons;
    if (typeof rs.crates === "boolean" && $("fCrates")) $("fCrates").checked = rs.crates;
    const rules = rs.rules || {};
    for (const [rkey, rid] of MATCH_RULES) {
      if (typeof rules[rkey] === "boolean" && $(rid)) $(rid).checked = rules[rkey];
    }
    if (Array.isArray(room.slots) && room.slots.length === 8) {
      for (let i = 0; i < 8; i++) {
        const sl = room.slots[i];
        const sRole = $("slotRole_" + i);
        if (!sl || !sRole) continue;
        buildRoleOptions(sRole, clients, false);
        let targetRole = "empty";
        if (sl.kind === "human" && sl.client_id) {
          targetRole = "client:" + sl.client_id;
          if (!Array.from(sRole.options).some(o => o.value === targetRole)) {
            const o = document.createElement("option");
            o.value = targetRole;
            o.textContent = `${sl.player_id || "P?"} - ${sl.name || sl.client_id}`;
            sRole.appendChild(o);
          }
          dismissedClients.delete(String(sl.client_id));
        } else if (sl.kind === "ai") {
          targetRole = "ai:" + (sl.difficulty == null ? 2 : sl.difficulty);
        }
        sRole.value = targetRole;
        slotRoles[i] = targetRole;
        if (sl.side != null) $("slotSide_" + i).value = String(sl.side);
        if (sl.color != null) $("slotColor_" + i).value = String(sl.color);
        if (sl.pos != null) $("slotPos_" + i).value = String(sl.pos);
        if (sl.team != null) $("slotTeam_" + i).value = String(sl.team);
        updateRowStyle(i);
      }
      if ($("fNetMode").value === "direct") renderDirectRows();
    }
    return true;
  } finally {
    applyingRoomSync = false;
  }
}

function collectSlots() {
  const out = [];
  for (let i = 0; i < 8; i++) {
    const role = $("slotRole_" + i).value;
    if (role === "empty") continue;
    const base = {
      slot: i + 1,
      side: parseInt($("slotSide_" + i).value, 10),
      color: parseInt($("slotColor_" + i).value, 10),
      pos: $("slotPos_" + i).value,
      team: parseInt($("slotTeam_" + i).value, 10),
    };
    if (role.startsWith("client:")) {
      const cid = role.slice(7);
      const found = latestClients.find(c => c.client_id === cid);
      out.push(Object.assign(base, {
        kind: "human",
        client_id: cid,
        name: found ? found.name : `Player${i + 1}`,
      }));
    } else if (role.startsWith("ai:")) {
      out.push(Object.assign(base, {
        kind: "ai",
        difficulty: parseInt(role.slice(3), 10),
      }));
    }
  }
  return out;
}

function renderState(st) {
  latestClients = st.clients || [];
  relayPort = Number(st.config.udp_port || 0) || 50000;
  const onlineCount = latestClients.filter(c => c.online).length;
  const qTotal = st.health.queued_jobs + Object.values(st.health.queued_targeted || {}).reduce((a, b) => a + b, 0);
  $("stOnline").textContent = String(onlineCount);
  $("stQueue").textContent = String(qTotal);
  $("stDone").textContent = String(st.health.completed_jobs || 0);
  renderRelay(st);
  if ($("fNetMode").value === "direct") renderDirectRows();

  const lanIp = st.config.detected_lan_ip || "<LAN_IP>";
  const srvUrl = `http://${lanIp}:${st.config.http_port}`;
  $("hintUrl").textContent = srvUrl;
  $("hintPs1").textContent = `powershell -ExecutionPolicy Bypass -File ra2ol_win_client.ps1 -Server ${srvUrl}`;

  if (!initialized) {
    fillSelect($("fSpeed"), SPEEDS, false);
    $("fSpeed").value = "1";
    initSlots(latestClients);
    const lanList = st.config.detected_lan_ips || [];
    const ipItems = lanList.length
      ? lanList.map(x => [x.ip, displayLanLabel(x)])
      : [["", "No LAN IP detected; enter one manually"]];
    fillSelect($("fTunnelIpSelect"), ipItems, false);
    if (st.config.detected_lan_ip && !$("fTunnelIp").value.trim()) {
      $("fTunnelIp").value = st.config.detected_lan_ip;
      $("fTunnelIpSelect").value = st.config.detected_lan_ip;
    }
    $("cfgGameDir").value = st.config.game_dir || "";
    const fixtureDir = st.config.fixture_dir || "";
    $("cfgFixtureDir").value = (fixtureDir && fixtureDir !== st.config.bundled_fixture_dir) ? fixtureDir : "";
    $("cfgFixtureDir").placeholder = st.config.bundled_fixture_dir
      ? "Use bundled presets automatically"
      : "No bundled preset directory found; enter one manually";
    $("cfgUdpHost").value = st.config.udp_host || "";
    $("cfgUdpPort").value = String(st.config.udp_port || 0);
    for (const id of ["fMap", "fUnits", "fCredits", "fSpeed", "fSw", "fCrates", "fTunnelIp"]) {
      if ($(id)) $(id).onchange = () => pushRoomUpdate();
    }
    for (const [, id] of MATCH_RULES) {
      if ($(id)) $(id).onchange = () => pushRoomUpdate();
    }
    initialized = true;
  } else {
    for (let i = 0; i < 8; i++) {
      buildRoleOptions($("slotRole_" + i), latestClients, true);
    }
  }
  const maps = st.maps || [];
  const mapItems = maps.length ? maps.map(m => [m.path || m.name || m, displayMapLabel(m.label || m.name || m)]) : [["", "mp.dat (default)"]];
  fillSelect($("fMap"), mapItems, true);

  if (!applyRoomSnapshot(st.room, latestClients)) {
    autoFillOnlinePlayers(latestClients);
  }

  const ct = $("clientTable");
  if (!latestClients.length) {
    ct.innerHTML = '<tr><td colspan="6">No players connected</td></tr>';
  } else {
    ct.innerHTML = "";
    for (const c of latestClients) {
      const tr = document.createElement("tr");
      const kinds = { ipad: "iPad", windows: "Windows", linux: "Linux", client: "Client" };
      const onlineText = c.online
        ? (c.interactive ? (c.ready ? "Online (Ready)" : "Online (Not Ready)") : "Online")
        : ("Offline for " + c.last_seen_ago + " s");
      tr.innerHTML =
        '<td class="mono">' + esc(c.player_id) + '</td>' +
        '<td>' + esc(c.name) + '</td>' +
        '<td class="mono">' + esc(c.client_id) + '</td>' +
        '<td>' + esc(Object.prototype.hasOwnProperty.call(kinds, c.kind) ? kinds[c.kind] : (c.kind || "Client")) + '</td>' +
        '<td class="mono">' + esc(c.ip) + '</td>' +
        '<td class="' + (c.online ? 'tag-on' : 'tag-off') + '">' +
        esc(onlineText) + '</td>';
      ct.appendChild(tr);
    }
  }

  const dt = $("doneTable");
  const resEntries = Object.entries(st.results || {});
  if (!resEntries.length) {
    dt.innerHTML = '<tr><td colspan="4">No matches recorded</td></tr>';
  } else {
    dt.innerHTML = "";
    for (const [jid, r] of resEntries.slice(-20).reverse()) {
      const tr = document.createElement("tr");
        tr.innerHTML = '<td class="mono">' + esc(jid) + '</td><td>' + esc(r.rc) + '</td><td>' + esc(r.stats_len) + ' B</td><td>' + esc(displayResult(r)) + '</td>';
      dt.appendChild(tr);
    }
  }
}

async function refreshState() {
  try {
    const st = await api("/api/ui/state");
    renderState(st);
  } catch (e) {
    setMsg("startMsg", "Failed to load lobby status: " + e.message, true);
  }
}

function esc(s) {
  return String(s == null ? "" : s).replace(/[&<>"']/g, ch => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[ch]));
}

function onNetModeChange() {
  const direct = $("fNetMode").value === "direct";
  $("directBox").style.display = direct ? "block" : "none";
  $("tunnelBox").style.display = direct ? "none" : "block";
  if (direct) renderDirectRows();
  pushRoomUpdate();
}

function renderDirectRows() {
  const box = $("directIpRows");
  const prev = {};
  for (const inp of box.querySelectorAll("input[data-cid]")) prev[inp.getAttribute("data-cid")] = inp.value;
  box.innerHTML = "";
  const humans = [];
  for (let i = 0; i < 8; i++) {
    const role = $("slotRole_" + i) ? $("slotRole_" + i).value : "empty";
    if (role.startsWith("client:")) humans.push(role.slice(7));
  }
  if (!humans.length) {
    box.innerHTML = '<div class="sub">No human players in the room</div>';
    return;
  }
  for (const cid of humans) {
    const c = latestClients.find(x => x.client_id === cid);
    const row = document.createElement("div");
    row.className = "field";
    const label = document.createElement("label");
    label.textContent = `${c ? c.name : cid} (${cid}) direct IP; detected source: ${c ? c.ip : "unknown"}`;
    const inp = document.createElement("input");
    inp.type = "text";
    inp.setAttribute("data-cid", cid);
    inp.placeholder = c ? c.ip : "e.g. 192.168.1.37";
    if (prev[cid]) inp.value = prev[cid];
    row.appendChild(label);
    row.appendChild(inp);
    box.appendChild(row);
  }
}

function renderRelay(st) {
  const h = st.health || {};
  const cfg = st.config || {};
  $("rlBind").textContent = cfg.udp_running ? `${cfg.udp_host || "0.0.0.0"}:${h.udp_tunnel_port || cfg.udp_port}` : "Disabled";
  $("rlRx").textContent = String(h.udp_packets_received || 0);
  $("rlFwd").textContent = String(h.udp_packets_forwarded || 0);
  $("rlQueued").textContent = String(h.udp_packets_queued_initially || 0);
  $("rlDrop").textContent = String(h.udp_packets_dropped || 0);
  $("rlPending").textContent = String(h.udp_pending_packets || 0);
  const clients = h.udp_clients || [];
  const ct = $("relayClients");
  ct.innerHTML = clients.length ? "" : '<tr><td colspan="5">No clients have sent packets to the relay yet</td></tr>';
  for (const c of clients) {
    const tr = document.createElement("tr");
    tr.innerHTML = `<td class="mono">${esc(c.id)}</td><td class="mono">${esc(c.hex)}</td><td class="mono">${esc(c.addr)}</td><td>${esc(c.packets == null ? "-" : c.packets)}</td><td>${c.last_seen_ago == null ? "-" : esc(c.last_seen_ago) + " s ago"}</td>`;
    ct.appendChild(tr);
  }
  const sources = h.udp_sources || [];
  const so = $("relaySources");
  so.innerHTML = sources.length ? "" : '<tr><td colspan="4">No UDP packets yet</td></tr>';
  for (const s of sources) {
    const tr = document.createElement("tr");
    tr.innerHTML = `<td class="mono">${esc(s.addr)}</td><td>${esc(s.packets)}</td><td class="mono">${esc(s.last_src_id)}</td><td>${esc(s.last_seen_ago)} s ago</td>`;
    so.appendChild(tr);
  }
  const lm = st.last_match;
  const diag = $("relayDiag");
  const rx = h.udp_packets_received || 0, fwd = h.udp_packets_forwarded || 0;
  if (lm && lm.network_mode === "direct") {
    diag.textContent = "The last match used LAN direct mode. Game traffic did not pass through the relay, so relay statistics do not indicate whether the direct connection works.";
  } else if (lm && lm.network_mode === "tunnel" && (lm.players || []).length >= 2) {
    const seenIds = new Set(clients.map(c => Number(c.id)));
    const missing = (lm.players || []).filter(p => !seenIds.has(Number(p.port)));
    if (missing.length) {
      diag.textContent = "The relay has not received UDP packets from these players: " + missing.map(p => `${p.name} (port ${p.port}, recipient ${p.target || "shared queue"})`).join("; ") +
        `. Received ${rx}, forwarded ${fwd}. On those players' computers, check that spawn.ini contains [Tunnel] with Ip pointing to this lobby, and that Windows Firewall or other security software is not blocking outbound UDP traffic from gamemd-spawn.exe.`;
    } else if (rx > 0 && fwd === 0) {
      diag.textContent = `All players have sent packets to the relay, but none were forwarded (received ${rx}). Check that the relay client IDs match the Port values in spawn.ini.`;
    } else {
      diag.textContent = `All players are registered with the relay. Received ${rx} packets; forwarded ${fwd}.`;
    }
  } else if (rx > 0 && fwd === 0) {
    diag.textContent = `The relay received ${rx} packets but forwarded none. Only one player may be sending packets, or the other player has not registered yet.`;
  } else {
    diag.textContent = "Waiting for a match to start.";
  }
  const tb = $("lastMatchTable");
  if (!lm || !(lm.players || []).length) {
    tb.innerHTML = '<tr><td colspan="7">No match started yet</td></tr>';
  } else {
    tb.innerHTML = "";
    for (const p of lm.players) {
      const tr = document.createElement("tr");
      const others = (p.others || []).map(o => `${o.name} (${o.ip}:${o.port})`).join("; ");
      tr.innerHTML = `<td>${esc(p.name)}</td><td class="mono">${esc(p.target || "shared queue")}</td><td>${esc(lm.network_mode === "direct" ? "LAN Direct" : "UDP Tunnel Relay")}</td><td class="mono">${esc(p.port)}</td><td class="mono">${esc(others)}</td><td class="mono">${esc(p.tunnel || "(none)")}${p.tunnel_ip_format === "uint32" ? " (encoded for Windows client)" : ""}</td><td class="mono">${esc(p.client_ip || "-")}</td>`;
      tb.appendChild(tr);
    }
  }
}

function onTunnelIpSelect() {
  const v = $("fTunnelIpSelect").value.trim();
  if (v) {
    $("fTunnelIp").value = v;
    pushRoomUpdate();
  }
}

async function startMatch() {
  try {
    const slots = collectSlots();
    if (slots.length < 2) {
      setMsg("startMsg", "At least 2 players (human or AI) are required. For a single-player game, keep at least 1 AI.", true);
      return;
    }
    const payload = {
      slots: slots,
      map_name: $("fMap").value,
      unit_count: parseInt($("fUnits").value, 10),
      credits: parseInt($("fCredits").value, 10),
      game_speed: parseInt($("fSpeed").value, 10),
      superweapons: $("fSw").checked,
      crates: $("fCrates").checked,
      settings: Object.fromEntries(MATCH_RULES.map(([key, id]) => [key, $(id).checked])),
      tunnel_ip: $("fTunnelIp").value.trim(),
      tunnel_port: relayPort,
      network_mode: $("fNetMode").value || "direct",
    };
    if (payload.network_mode === "direct") {
      const overrides = {};
      for (const inp of $("directIpRows").querySelectorAll("input[data-cid]")) {
        const v = inp.value.trim();
        if (v) overrides[inp.getAttribute("data-cid")] = v;
      }
      payload.direct_ips = overrides;
    }
    const res = await api("/api/ui/start", "POST", payload);
    const summary = res.jobs.map(j => `${j.name} -> ${j.target || "shared queue"} (${j.job_id})`).join("; ");
    setMsg("startMsg", `Sent launch data to ${res.jobs.length} player(s) (seed ${res.seed}): ${summary}`, false);
    await refreshState();
  } catch (e) {
    setMsg("startMsg", "Failed to start match: " + e.message, true);
  }
}

async function clearQueues() {
  try {
    await api("/api/ui/clear", "POST", { queues: true });
    setMsg("startMsg", "Queue cleared", false);
    await refreshState();
  } catch (e) {
    setMsg("startMsg", "Failed to clear queue: " + e.message, true);
  }
}

async function saveConfig() {
  try {
    const body = {
      game_dir: $("cfgGameDir").value.trim(),
      fixture_dir: $("cfgFixtureDir").value.trim(),
    };
    const nt = $("cfgToken").value;
    if (nt) body.token = nt;
    const st = await api("/api/ui/config", "POST", body);
    if (nt) { $("uiBearer").value = nt; $("cfgToken").value = ""; }
    renderState(st);
    setMsg("cfgMsg", "Settings saved", false);
  } catch (e) {
    setMsg("cfgMsg", "Failed to save settings: " + e.message, true);
  }
}

async function saveRelayConfig() {
  try {
    const body = {
      udp_host: $("cfgUdpHost").value.trim(),
      udp_port: parseInt($("cfgUdpPort").value || "0", 10),
    };
    const st = await api("/api/ui/config", "POST", body);
    renderState(st);
    setMsg("relayCfgMsg", "Relay settings saved", false);
  } catch (e) {
    setMsg("relayCfgMsg", "Failed to save relay settings: " + e.message, true);
  }
}

async function clearToken() {
  try {
    const st = await api("/api/ui/config", "POST", { token: "" });
    $("uiBearer").value = "";
    $("cfgToken").value = "";
    renderState(st);
    setMsg("cfgMsg", "Token cleared", false);
  } catch (e) {
    setMsg("cfgMsg", "Failed to clear token: " + e.message, true);
  }
}

refreshState();
setInterval(refreshState, 2000);
</script>
</body>
</html>
"""


def _is_usable_lan_ipv4(ip: str) -> bool:
    if not ip or ":" in ip:
        return False
    return not (ip.startswith("127.") or ip.startswith("0.") or ip.startswith("169.254."))


def _score_lan_candidate(ip_str: str, iface: str = "", host_ip: str = ""):
    """Return (valid, score, note) for a local IPv4 candidate. Higher score = preferred."""
    try:
        addr = ipaddress.IPv4Address(ip_str)
    except ValueError:
        return False, -999, ""
    if addr.is_loopback or addr.is_unspecified or addr.is_link_local or addr.is_multicast:
        return False, -999, ""

    score = 10
    note = ""
    if addr in ipaddress.IPv4Network("192.168.0.0/16"):
        score += 50
    elif addr in ipaddress.IPv4Network("10.0.0.0/8"):
        score += 45
    elif addr in ipaddress.IPv4Network("172.16.0.0/12"):
        score += 20
        if ip_str.startswith(("172.17.", "172.18.", "172.19.")):
            score -= 35
            note = "docker?"

    if addr in ipaddress.IPv4Network("198.18.0.0/15"):
        score -= 80
        note = "proxy/fake-ip"
    elif addr in ipaddress.IPv4Network("100.64.0.0/10"):
        score -= 40
        note = "cgnat/vpn"

    low_if = (iface or "").lower()
    if any(k in low_if for k in ("utun", "tun", "tap", "wg", "tailscale", "docker", "br-", "veth",
                                 "vmnet", "vbox", "virbr", "vethernet", "wsl", "zerotier", "clash",
                                 "mihomo", "bridge", "awdl", "llw")):
        score -= 50
        if not note:
            note = "virtual"
    elif any(k in low_if for k in ("en0", "en1", "wlan", "wlp", "wi-fi", "wifi", "eth", "enp", "eno", "ethernet", "\u4ee5\u592a\u7f51")):
        score += 20

    if host_ip and ip_str == host_ip:
        score += 25
    return True, score, note


def list_lan_ips(host_header: str = ""):
    """Enumerate local non-loopback IPv4 addresses across macOS/Linux/Windows using stdlib only."""
    host_ip = ""
    if host_header:
        h = host_header.strip()
        if h.startswith("["):
            h = ""
        elif ":" in h:
            h = h.split(":", 1)[0]
        try:
            a = ipaddress.IPv4Address(h)
            if not (a.is_loopback or a.is_unspecified or a.is_link_local):
                host_ip = h
        except ValueError:
            pass

    found = {}

    def _add(ip_str, iface=""):
        ip_str = ip_str.strip()
        ok, _, _ = _score_lan_candidate(ip_str, iface, host_ip)
        if not ok:
            return
        if ip_str not in found or (iface and not found[ip_str]):
            found[ip_str] = iface

    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show"],
            stderr=subprocess.DEVNULL, timeout=2.0, text=True,
        )
        for line in out.splitlines():
            m = re.match(r"^\d+:\s+(\S+)\s+inet\s+(\d+\.\d+\.\d+\.\d+)/", line.strip())
            if m:
                _add(m.group(2), m.group(1))
    except Exception:
        pass

    if not found:
        try:
            out = subprocess.check_output(
                ["ifconfig"],
                stderr=subprocess.DEVNULL, timeout=2.0, text=True,
            )
            cur_if = ""
            for line in out.splitlines():
                if line and not line[0].isspace() and ":" in line:
                    cur_if = line.split(":", 1)[0].strip()
                m = re.search(r"\binet\s+(?:addr:)?(\d+\.\d+\.\d+\.\d+)\b", line)
                if m:
                    _add(m.group(1), cur_if)
        except Exception:
            pass

    if not found and os.name == "nt":
        try:
            out = subprocess.check_output(
                ["ipconfig"],
                stderr=subprocess.DEVNULL, timeout=2.0, text=True, errors="replace",
            )
            cur_if = ""
            for line in out.splitlines():
                if line and not line[0].isspace() and line.rstrip().endswith(":"):
                    cur_if = line.rstrip(": \r\n")
                m = re.search(r"(?:IPv4[^:]*|IP Address[^:]*):\s*(\d+\.\d+\.\d+\.\d+)", line)
                if m:
                    _add(m.group(1), cur_if)
        except Exception:
            pass

    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            _add(info[4][0], "")
    except OSError:
        pass

    if host_ip:
        _add(host_ip, found.get(host_ip, "HTTP Host"))

    ranked = []
    for ip_str, iface in found.items():
        ok, score, note = _score_lan_candidate(ip_str, iface, host_ip)
        if not ok:
            continue
        tags = [t for t in (iface, note) if t]
        label = f"{ip_str} ({', '.join(tags)})" if tags else ip_str
        ranked.append((score, ip_str, label, iface))
    ranked.sort(key=lambda x: (-x[0], x[1]))
    return [{"ip": ip_s, "label": lbl, "iface": ifc} for _, ip_s, lbl, ifc in ranked]


def detect_lan_ip(host_header: str = "") -> str:
    """Return the highest-priority non-loopback local IPv4 address (never 127.0.0.1)."""
    ips = list_lan_ips(host_header=host_header)
    return ips[0]["ip"] if ips else ""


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

    pos_val = _normalize_spawn_pos(params.get("pos", ""))
    if pos_val != "":
        lines += ["", "[SpawnLocations]", f"Multi1={pos_val}"]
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
    raw_p2_color = max(0, min(7, int(params.get("p2_color", 5))))
    p2_color = raw_p2_color if raw_p2_color != p1_color else next(c for c in range(8) if c != p1_color)
    p1_pos = _normalize_spawn_pos(params.get("pos", params.get("p1_pos", "")))
    p2_pos = _normalize_spawn_pos(params.get("p2_pos", ""))
    if p1_pos != "" and p1_pos == p2_pos:
        raise ValueError(f"Duplicate start position {int(p1_pos) + 1} (waypoint {p1_pos})")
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
    ordered_human_pos = [
        pos for _, pos in sorted(((p1_color, p1_pos), (p2_color, p2_pos)), key=lambda item: item[0])
    ]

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

        spawn_loc_lines = [
            f"Multi{idx + 1}={pos}"
            for idx, pos in enumerate(ordered_human_pos)
            if pos != ""
        ]
        if spawn_loc_lines:
            lines += ["", "[SpawnLocations]", *spawn_loc_lines]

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
        # Diagnostics: per registered id and per source address packet counters.
        self.client_packets = {}
        self.client_last_seen = {}
        self.sources = {}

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

    @staticmethod
    def _is_loopback_ip(ip: str) -> bool:
        return ip.startswith("127.") or ip in ("::1", "0.0.0.127", "localhost")

    def clear_sessions(self):
        self.clients.clear()
        self.pending.clear()
        self.client_packets.clear()
        self.client_last_seen.clear()
        self.sources.clear()

    def _drop_stale_target(self, dst_id):
        target = self.clients.get(dst_id)
        if not target:
            return None
        if self._is_loopback_ip(target[0]):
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
            now_rx = time.time()
            skey = f"{addr[0]}:{addr[1]}"
            srec = self.sources.setdefault(skey, {"packets": 0, "last_src_id": None, "last_seen": now_rx})
            srec["packets"] += 1
            srec["last_seen"] = now_rx
            if len(data) < 4:
                self.packets_dropped += 1
                srec["last_src_id"] = "short"
                continue
            src_id, dst_id = struct.unpack("!HH", data[:4])
            srec["last_src_id"] = src_id
            if src_id != 0:
                self.clients[src_id] = addr
                self.client_packets[src_id] = self.client_packets.get(src_id, 0) + 1
                self.client_last_seen[src_id] = now_rx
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

    def clear_sessions(self):
        with self.lock:
            if self.relay is not None:
                self.relay.clear_sessions()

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
                    "udp_sources": [],
                    "udp_pending_packets": 0,
                }
            now = time.time()
            clients = [
                {"id": cid, "hex": f"0x{cid:04x}", "addr": f"{addr[0]}:{addr[1]}",
                 "packets": r.client_packets.get(cid, 0),
                 "last_seen_ago": round(max(0.0, now - r.client_last_seen.get(cid, now)), 1)}
                for cid, addr in sorted(r.clients.items())
            ]
            sources = [
                {"addr": k, "packets": v["packets"], "last_src_id": v["last_src_id"],
                 "last_seen_ago": round(max(0.0, now - v["last_seen"]), 1)}
                for k, v in sorted(r.sources.items(), key=lambda kv: -kv[1]["packets"])
            ]
            pending_now = sum(len(q) for q in r.pending.values())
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
                "udp_sources": sources,
                "udp_pending_packets": pending_now,
            }

    def stop(self):
        with self.lock:
            if self.relay:
                self.relay.stop()
                self.relay = None


class UDPDiscoveryResponder(threading.Thread):
    """UDP LAN discovery responder on port 16081 (RA2BRIDGE_DISCOVER_V1 -> RA2BRIDGE_ROOM_V1)."""

    def __init__(self, state, host: str = "0.0.0.0", port: int = 16081):
        super().__init__(daemon=True)
        self.state = state
        self.host = host
        self.requested_port = port
        self.port = 0
        self.sock = None
        self.running = False
        self.queries_received = 0
        self.replies_sent = 0
        if port <= 0:
            return
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        except OSError:
            pass
        try:
            sock.bind((host, port))
        except OSError as e:
            try:
                sock.close()
            except OSError:
                pass
            print(f"[discovery] WARNING: UDP discovery port {host}:{port} unavailable ({e}); "
                  "discovery responder disabled.", flush=True)
            return
        self.sock = sock
        self.port = sock.getsockname()[1]
        self.running = True
        self.start()

    def run(self):
        self.sock.settimeout(0.5)
        while self.running:
            try:
                data, addr = self.sock.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                break
            if not data or len(data) > 2048:
                continue
            try:
                msg = json.loads(data.decode("utf-8"))
            except Exception:
                continue
            if not isinstance(msg, dict) or msg.get("magic") != "RA2BRIDGE_DISCOVER_V1":
                continue
            self.queries_received += 1
            try:
                reply = self.state.room_info_summary(include_ok=False)
                payload = json.dumps(reply, separators=(",", ":")).encode("utf-8")
                if len(payload) > 1400:
                    reply["room_name"] = str(reply.get("room_name") or "Room")[:48]
                    reply["host_name"] = str(reply.get("host_name") or "Host")[:32]
                    reply["map_name"] = str(reply.get("map_name") or "mp.dat")[:48]
                    payload = json.dumps(reply, separators=(",", ":")).encode("utf-8")
                self.sock.sendto(payload, addr)
                self.replies_sent += 1
            except OSError:
                pass

    def stop(self):
        self.running = False
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None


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


PREVIEW_INI_SECTION_ORDER = ("Header", "Basic", "Waypoints", "Preview", "PreviewPack")
PREVIEW_INI_SECTIONS = {name.lower(): name for name in PREVIEW_INI_SECTION_ORDER}


def _decode_ini_line(raw: bytes) -> str:
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("latin1")


def extract_map_preview_ini(raw_bytes: bytes):
    """Extract lightweight INI sections ([Header], [Basic], [Waypoints], [Preview], [PreviewPack])
    needed to decode a Westwood RA2/YR map preview. Returns CRLF string or None if unavailable."""
    if not raw_bytes:
        return None
    if raw_bytes.startswith(b"\xef\xbb\xbf"):
        raw_bytes = raw_bytes[3:]
    collected = {name: [] for name in PREVIEW_INI_SECTION_ORDER}
    current_section = None
    for raw_line in raw_bytes.splitlines():
        trimmed = raw_line.strip()
        if not trimmed or trimmed.startswith((b";", b"#")):
            continue
        if trimmed.startswith(b"["):
            header_line = _decode_ini_line(trimmed)
            m = re.match(r"^\[([^\[\]]+)\]\s*(?:[;#].*)?$", header_line)
            if m:
                current_section = PREVIEW_INI_SECTIONS.get(m.group(1).strip().lower())
                continue
        if current_section is None:
            continue
        line_text = _decode_ini_line(trimmed)
        if "=" in line_text:
            collected[current_section].append(line_text)

    preview_lines = collected["Preview"]
    pack_lines = collected["PreviewPack"]
    if not preview_lines or not pack_lines:
        return None

    has_valid_size = False
    for pline in preview_lines:
        k, v = pline.split("=", 1)
        if k.strip().lower() == "size":
            parts = [p.strip() for p in v.split(";", 1)[0].split(",")]
            if len(parts) >= 4:
                try:
                    w = int(parts[2])
                    h = int(parts[3])
                    if w > 0 and h > 0:
                        has_valid_size = True
                        break
                except ValueError:
                    pass
    if not has_valid_size:
        return None

    has_pack_data = any(
        pline.split("=", 1)[1].split(";", 1)[0].strip() != ""
        for pline in pack_lines
        if "=" in pline
    )
    if not has_pack_data:
        return None

    out_lines = []
    for sec_name in PREVIEW_INI_SECTION_ORDER:
        sec_lines = collected[sec_name]
        if not sec_lines:
            continue
        out_lines.append(f"[{sec_name}]")
        out_lines.extend(sec_lines)
    return "\r\n".join(out_lines) + "\r\n"



ALLY_KEYS = (
    "HouseAllyOne",
    "HouseAllyTwo",
    "HouseAllyThree",
    "HouseAllyFour",
    "HouseAllyFive",
    "HouseAllySix",
    "HouseAllySeven",
)
BASE_PORT = 28581
CLIENT_ONLINE_TTL = 35.0


def _sanitize_player_name(name, fallback):
    s = re.sub(r"[^A-Za-z0-9_-]+", "", str(name or ""))
    return (s or fallback)[:16]


def _tunnel_ip_to_uint32(ip: str):
    """Dotted IPv4 -> big-endian decimal uint32 string (192.168.1.190 -> 3232235966).

    The Windows HTPlatform Binkw64.dll parses [Tunnel] Ip= as a big-endian decimal
    uint32 and rewrites spawn.ini in place, so a dotted value such as
    192.168.1.190 becomes 0.0.0.192. Giving it the decimal uint32 makes it rewrite
    the value back to the dotted address. Returns None if ip is not dotted IPv4.
    """
    try:
        return str(int(ipaddress.IPv4Address(str(ip).strip())))
    except ValueError:
        return None


ROOM_BOOLEAN_SETTINGS = {
    "ShortGame": (True, "True", "False"),
    "MCVRedeploy": (True, "True", "False"),
    "BuildOffAlly": (True, "True", "False"),
    "MultiEngineer": (False, "True", "False"),
    "BridgeDestroy": (True, "True", "False"),
    "AlliesAllowed": (True, "True", "False"),
    "FogOfWar": (False, "Yes", "No"),
    "Ra2Mode": (False, "True", "False"),
    "Bases": (True, "Yes", "No"),
    "AttackNeutralUnits": (True, "Yes", "No"),
    "DisableChat": (False, "True", "False"),
}


def _room_boolean_settings(spec: dict):
    requested = spec.get("settings", {})
    if requested is None:
        requested = {}
    if not isinstance(requested, dict):
        raise ValueError("settings must be an object")
    unknown = set(requested) - set(ROOM_BOOLEAN_SETTINGS)
    if unknown:
        raise ValueError("Unknown game settings: " + ", ".join(sorted(str(k) for k in unknown)))
    result = {}
    for key, (default, yes, no) in ROOM_BOOLEAN_SETTINGS.items():
        value = requested.get(key, default)
        if not isinstance(value, bool):
            raise ValueError(f"settings.{key} must be a boolean")
        result[key] = yes if value else no
    return result


def _normalize_spawn_pos(pos_raw) -> str:
    """Normalize a start position into '' (random/unassigned) or '0'..'7' (0-based waypoint)."""
    if pos_raw is None or isinstance(pos_raw, bool):
        if pos_raw is None:
            return ""
        raise ValueError(f"Invalid start position: {pos_raw!r}")
    text = str(pos_raw).strip()
    if text == "" or text.lower() == "random":
        return ""
    val = int(text)
    if val in (-1, -2):
        return ""
    if val < 0 or val > 7:
        raise ValueError(f"Start position must be between 0 and 7 (got {pos_raw!r})")
    return str(val)


def _parse_optional_color(color_raw):
    """Parse an optional color into None (unset/random) or validated int 0..7."""
    if color_raw is None:
        return None
    if isinstance(color_raw, bool):
        raise ValueError(f"Invalid player color: {color_raw!r}")
    text = str(color_raw).strip()
    if text == "" or text.lower() == "random":
        return None
    val = int(text)
    if val == -1:
        return None
    if val < 0 or val > 7:
        raise ValueError(f"Player color must be between 0 and 7 (got {color_raw!r})")
    return val


def build_room_spawn_inis(spec: dict):
    """Build CnCNet / HTPlatform spawn.ini text for every human player in the 8-slot room."""
    slots = spec.get("slots")
    if not isinstance(slots, list) or not slots:
        raise ValueError("slots must be a non-empty list")

    humans, ais = [], []
    seen_clients = set()
    for s in slots:
        if not isinstance(s, dict):
            continue
        kind = str(s.get("kind") or "").strip().lower()
        if kind == "human":
            cid = str(s.get("client_id") or "__default__").strip()
            if cid and cid != "__default__":
                if cid in seen_clients:
                    raise ValueError(f"Client {cid} cannot occupy multiple slots")
                seen_clients.add(cid)
            humans.append(s)
        elif kind == "ai":
            ais.append(s)

    n_humans = len(humans)
    n_ais = len(ais)
    if n_humans < 1:
        raise ValueError("At least 1 human player is required")
    if n_humans + n_ais < 2:
        raise ValueError("At least 2 players (human or AI) are required. For a single-player game, add at least 1 AI.")
    if n_humans + n_ais > 8:
        raise ValueError("A room cannot have more than 8 players (human and AI combined)")

    tunnel_ip = str(spec.get("tunnel_ip") or "").strip()
    tunnel_port = int(spec.get("tunnel_port", 50000))
    network_mode = str(spec.get("network_mode") or "direct").strip().lower()
    if network_mode not in ("tunnel", "direct"):
        raise ValueError("network_mode must be tunnel or direct")
    if n_humans >= 2 and network_mode == "tunnel":
        if not tunnel_ip:
            raise ValueError("Multiplayer games using the relay require a LAN relay IP")
        if tunnel_port < 1 or tunnel_port > 65535:
            raise ValueError("UDP relay port must be between 1 and 65535")

    seed = int(spec["seed"]) if spec.get("seed") is not None else random.randint(10000, 999999)
    game_id = int(spec["game_id"]) if spec.get("game_id") is not None else random.randint(10000000, 99999999)
    unit_count = max(0, min(10, int(spec.get("unit_count", 10))))
    credits = max(0, min(100000, int(spec.get("credits", 10000))))
    game_speed = max(0, min(6, int(spec.get("game_speed", 1))))
    sw = "True" if bool(spec.get("superweapons", True)) else "False"
    cr = "True" if bool(spec.get("crates", True)) else "False"
    rules = _room_boolean_settings(spec)

    raw_ai_colors = [_parse_optional_color(a.get("color")) for a in ais]
    reserved_ai_colors = {c for c in raw_ai_colors if c is not None}

    # gamemd-spawn.exe Assign_Houses (0x00687f10) orders human houses strictly by Color ascending (<),
    # keeping [Settings] first on ties (which causes immediate OOS across peers). Ensure all humans
    # receive deterministically unique colors in 0..7 following room slot order.
    used_human_colors = set()
    norm_humans = []
    for idx, h in enumerate(humans):
        is_spectator = bool(h.get("is_spectator", False))
        pos_val = "" if is_spectator else _normalize_spawn_pos(h.get("pos", ""))
        req_color = _parse_optional_color(h.get("color"))
        if req_color is not None and req_color not in used_human_colors:
            resolved_color = req_color
        else:
            preferred = [c for c in range(8) if c not in used_human_colors and c not in reserved_ai_colors]
            fallback = [c for c in range(8) if c not in used_human_colors]
            resolved_color = preferred[0] if preferred else fallback[0]
        used_human_colors.add(resolved_color)
        norm_humans.append({
            "client_id": str(h.get("client_id") or "__default__").strip(),
            "name": _sanitize_player_name(h.get("name"), f"Player{idx + 1}"),
            "side": int(h.get("side", 1)),
            "color": resolved_color,
            "pos": pos_val,
            "team": 0 if is_spectator else int(h.get("team", 0) or 0),
            "is_spectator": is_spectator,
            "port": BASE_PORT + idx,
            "lan_ip": str(h.get("lan_ip") or "").strip(),
            "tunnel_ip_format": str(h.get("tunnel_ip_format") or "dotted").strip().lower(),
        })

    used_all_colors = set(used_human_colors)
    norm_ais = []
    for idx, a in enumerate(ais):
        pos_val = _normalize_spawn_pos(a.get("pos", ""))
        req_ai_color = raw_ai_colors[idx]
        if req_ai_color is not None:
            resolved_ai_color = req_ai_color
        else:
            avail = [c for c in range(8) if c not in used_all_colors]
            resolved_ai_color = avail[0] if avail else ((n_humans + idx) % 8)
        used_all_colors.add(resolved_ai_color)
        norm_ais.append({
            "difficulty": max(0, min(2, int(a.get("difficulty", 1)))),
            "side": int(a.get("side", 0)),
            "color": resolved_ai_color,
            "pos": pos_val,
            "team": int(a.get("team", 0) or 0),
            "is_spectator": False,
        })

    seen_positions = set()
    for participant in [*norm_humans, *norm_ais]:
        if participant["is_spectator"] or participant["pos"] == "":
            continue
        if participant["pos"] in seen_positions:
            raise ValueError(
                f"Duplicate start position {int(participant['pos']) + 1} (waypoint {participant['pos']}): "
                "each fixed spawn location can only be selected by one player"
            )
        seen_positions.add(participant["pos"])

    direct = network_mode == "direct" and n_humans >= 2
    if direct:
        for h in norm_humans:
            ip = h["lan_ip"]
            try:
                ok = ipaddress.IPv4Address(ip) is not None
            except ValueError:
                ok = False
            if not ok or ip in ("0.0.0.0",):
                raise ValueError(
                    f"Direct mode requires a valid LAN IPv4 address for player {h['name']} ({h['client_id']}). "
                    "Make sure the client is connected to the lobby, or enter its LAN IP manually.")

    # Global perspective-independent house table matching gamemd-spawn.exe Assign_Houses:
    # Multi1..Multi{n_humans} = all human players sorted strictly by Color ascending (0 < 1 < ... < 7);
    # Multi{n_humans+1}..Multi{n_humans+n_ais} = all AI players in room slot order.
    ordered_humans = sorted(norm_humans, key=lambda h: h["color"])
    ordered_ais = list(norm_ais)
    ordered_houses = ordered_humans + ordered_ais

    shared_house_lines = []
    if n_ais > 0:
        shared_house_lines += ["", "[HouseHandicaps]"]
        for aidx, ai in enumerate(ordered_ais):
            shared_house_lines.append(f"Multi{n_humans + 1 + aidx}={ai['difficulty']}")
        shared_house_lines += ["", "[HouseCountries]"]
        for aidx, ai in enumerate(ordered_ais):
            shared_house_lines.append(f"Multi{n_humans + 1 + aidx}={ai['side']}")
        shared_house_lines += ["", "[HouseColors]"]
        for aidx, ai in enumerate(ordered_ais):
            shared_house_lines.append(f"Multi{n_humans + 1 + aidx}={ai['color']}")

    for hidx, house in enumerate(ordered_houses):
        team = house["team"]
        if team <= 0 or house.get("is_spectator", False):
            continue
        ally_indices = [
            oidx for oidx, other in enumerate(ordered_houses)
            if oidx != hidx and other["team"] == team and not other.get("is_spectator", False)
        ]
        if ally_indices:
            shared_house_lines += ["", f"[Multi{hidx + 1}_Alliances]"]
            for k, aindex in enumerate(ally_indices[:len(ALLY_KEYS)]):
                shared_house_lines.append(f"{ALLY_KEYS[k]}={aindex}")

    # CCINIClass::GetInt("SpawnLocations", "Multi%d", default=-2) parses empty "MultiX=" via atoi("") -> 0!
    # Omit unassigned/random/spectator MultiX keys completely (and omit [SpawnLocations] if all are random).
    spawn_loc_lines = [
        f"Multi{hidx + 1}={house['pos']}"
        for hidx, house in enumerate(ordered_houses)
        if house["pos"] != "" and not house.get("is_spectator", False)
    ]
    if spawn_loc_lines:
        shared_house_lines += ["", "[SpawnLocations]", *spawn_loc_lines]

    entries = []
    for my_idx, me in enumerate(norm_humans):
        others = [h for j, h in enumerate(norm_humans) if j != my_idx]

        lines = [
            "[Settings]",
            f"Name={me['name']}",
            "Scenario=mp.dat",
            f"PlayerCount={n_humans}",
            f"Side={me['side']}",
            f"IsSpectator={'True' if me['is_spectator'] else 'False'}",
            f"Color={me['color']}",
            f"AIPlayers={n_ais}",
            f"Seed={seed}",
            f"Ra2Mode={rules['Ra2Mode']}",
            f"ShortGame={rules['ShortGame']}",
            f"Crates={cr}",
            f"BuildOffAlly={rules['BuildOffAlly']}",
            f"Superweapons={sw}",
            f"MCVRedeploy={rules['MCVRedeploy']}",
            f"MultiEngineer={rules['MultiEngineer']}",
            f"BridgeDestroy={rules['BridgeDestroy']}",
            f"AlliesAllowed={rules['AlliesAllowed']}",
            f"Credits={credits}",
            f"UnitCount={unit_count}",
            f"GameSpeed={game_speed}",
            "GameMode=1",
            f"Bases={rules['Bases']}",
            f"FogOfWar={rules['FogOfWar']}",
            "SidebarHack=Yes",
            f"AttackNeutralUnits={rules['AttackNeutralUnits']}",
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
            "sss=True",
            "ss=True",
            "Protocol=1",
            f"DisableChat={rules['DisableChat']}",
            f"Port={me['port']}",
            "game_version=0",
            "ally_repair=false",
        ]

        for oidx, oh in enumerate(others, start=1):
            lines += [
                "",
                f"[Other{oidx}]",
                f"Name={oh['name']}",
                f"Side={oh['side']}",
                f"IsSpectator={'True' if oh['is_spectator'] else 'False'}",
                f"Color={oh['color']}",
                f"Ip={oh['lan_ip'] if direct else '0.0.0.0'}",
                f"Port={oh['port']}",
            ]

        lines += shared_house_lines

        tunnel_ip_written = tunnel_ip
        tunnel_fmt = "dotted"
        if n_humans >= 2 and not direct:
            if me["tunnel_ip_format"] == "uint32":
                converted = _tunnel_ip_to_uint32(tunnel_ip)
                if converted is not None:
                    tunnel_ip_written = converted
                    tunnel_fmt = "uint32"
            lines += [
                "",
                "[Tunnel]",
                f"Ip={tunnel_ip_written}",
                f"Port={tunnel_port}",
            ]

        entries.append({
            "client_id": me["client_id"],
            "name": me["name"],
            "port": me["port"],
            "spawn_ini": "\r\n".join(lines) + "\r\n",
            "lan_ip": me["lan_ip"],
            "others": [
                {"name": oh["name"], "ip": oh["lan_ip"] if direct else "0.0.0.0", "port": oh["port"]}
                for oh in others
            ],
            "tunnel": "" if (direct or n_humans < 2) else f"{tunnel_ip_written}:{tunnel_port}",
            "tunnel_ip_format": "" if (direct or n_humans < 2) else tunnel_fmt,
        })

    return entries, seed, game_id, n_humans, n_ais


DEFAULT_SLOT_SPECS = (
    {"slot": 1, "kind": "empty", "side": 1, "color": 1, "pos": "", "team": 0},
    {"slot": 2, "kind": "empty", "side": 8, "color": 2, "pos": "", "team": 0},
    {"slot": 3, "kind": "empty", "side": 2, "color": 0, "pos": "", "team": 0},
    {"slot": 4, "kind": "empty", "side": 3, "color": 3, "pos": "", "team": 0},
    {"slot": 5, "kind": "empty", "side": 4, "color": 4, "pos": "", "team": 0},
    {"slot": 6, "kind": "empty", "side": 5, "color": 5, "pos": "", "team": 0},
    {"slot": 7, "kind": "empty", "side": 6, "color": 6, "pos": "", "team": 0},
    {"slot": 8, "kind": "ai", "difficulty": 2, "side": 7, "color": 7, "pos": "", "team": 0, "ai_locked": False},
)


def _normalize_client_platform(raw_platform: str, cid: str, ua: str = "", bink: str = ""):
    plat = (raw_platform or "").strip().lower()
    ua_low = (ua or "").lower()
    bink_low = (bink or "").strip().lower()
    cid_low = (cid or "").strip().lower()
    if plat in ("win", "windows") or "powershell" in ua_low or bink_low in ("1", "true", "yes") or (
        not plat and cid_low.startswith("win")
    ):
        return "win", "windows", "uint32"
    if plat in ("ipad", "ios") or (not plat and cid_low.startswith("ipad")):
        return "ipad", "ipad", "dotted"
    if plat == "linux":
        return "linux", "linux", "dotted"
    return "client", "client", "dotted"


class FixtureError(Exception):
    pass


class LobbyState:
    """Job queues, authoritative 8-slot room state, and live runtime configuration."""

    def __init__(self, token: str, fixture_dir: str, auto_enqueue: bool,
                 game_dir: str = "", map_name: str = "", spawn_ini: str = "",
                 http_host: str = "127.0.0.1", http_port: int = 16080,
                 room_name: str = "RA2 LAN Room", host_name: str = "LAN Host"):
        self.token = token
        self.spawn_ini = spawn_ini
        self.fixture_dir = fixture_dir or FIXTURE_DIR
        self.game_dir = game_dir or ""
        self.map_name = map_name
        self.http_host = http_host
        self.http_port = http_port
        self.jobs = queue.Queue()
        self.targeted = {}
        self.cond = threading.Condition()
        self.results = {}
        self.done_events = {}
        self.last_match = None  # network summary of the latest room start (diagnostics)
        self.clients = {}
        self._next_player_num = 1
        self.lock = threading.Lock()
        self.room_cond = threading.Condition(self.lock)
        self.room_id = f"room-{uuid.uuid4().hex[:8]}"
        self.room_name = room_name or "RA2 LAN Room"
        self.host_name = host_name or "LAN Host"
        self.host_client_id = "lan-host"
        self.room_rev = 1
        self.room_status = "waiting"
        self.room_network_mode = "direct"
        self.room_tunnel_ip = ""
        self.room_slots = [dict(s) for s in DEFAULT_SLOT_SPECS]
        self.room_settings = {
            "map_name": map_name or "",
            "unit_count": 10,
            "credits": 10000,
            "game_speed": 1,
            "superweapons": True,
            "crates": True,
            "rules": {k: default for k, (default, _, _) in ROOM_BOOLEAN_SETTINGS.items()},
        }
        self.dismissed_clients = set()
        self.active_match_jobs = set()
        self.match_settled = True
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
                path = (_find_ci(game_dir, [map_name])
                        or _find_ci(fixture_dir, [map_name]))
                if not path:
                    for off_dir in OFFICIAL_MAP_DIRS:
                        path = _find_ci(off_dir, [map_name])
                        if path:
                            break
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
            data = f.read()
        if len(data) == 0:
            raise FixtureError(f"map file too small/corrupt ({len(data)} bytes): {path}")
        return data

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
            data = f.read()
        if len(data) == 0:
            raise FixtureError(f"spawner.xdp too small/corrupt ({len(data)} bytes): {path}")
        return data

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
            "job_id": f"match-{uuid.uuid4().hex[:10]}",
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

    def _seat_client_locked(self, cid: str):
        for sl in self.room_slots:
            if sl.get("kind") == "human" and sl.get("client_id") == cid:
                return sl, False
        target = None
        for sl in self.room_slots:
            if sl.get("kind") == "empty":
                target = sl
                break
        if target is None:
            for sl in reversed(self.room_slots):
                if sl.get("kind") == "ai" and not sl.get("ai_locked", False):
                    target = sl
                    break
        if target is None:
            return None, False
        target.pop("difficulty", None)
        target.pop("ai_locked", None)
        target["kind"] = "human"
        target["client_id"] = cid
        return target, True

    def register_poll_start(self, raw_target: str, raw_name: str, client_ip: str,
                            tunnel_ip_format: str = "", raw_platform: str = "",
                            ua: str = "", bink: str = ""):
        now = time.time()
        with self.room_cond:
            if raw_target:
                cid = raw_target
                is_default = False
                default_name = raw_name or cid
            else:
                cid = f"ipad@{client_ip}"
                is_default = True
                default_name = raw_name or f"iPad ({client_ip})"
            platform, kind, inferred_fmt = _normalize_client_platform(raw_platform, cid, ua=ua, bink=bink)
            fmt = tunnel_ip_format or inferred_fmt
            rec = self.clients.get(cid)
            changed = False
            if rec is None:
                pid = f"P{self._next_player_num}"
                self._next_player_num += 1
                rec = {
                    "client_id": cid,
                    "player_id": pid,
                    "name": default_name,
                    "ip": client_ip,
                    "kind": kind,
                    "platform": platform,
                    "is_default_queue": is_default,
                    "active_polls": 0,
                    "last_seen": now,
                    "interactive": False,
                    "auto_ready": True,
                    "ready": True,
                    "tunnel_ip_format": fmt,
                }
                self.clients[cid] = rec
                changed = True
            else:
                if raw_name and rec["name"] != raw_name:
                    rec["name"] = raw_name
                    changed = True
                rec["ip"] = client_ip
                rec["last_seen"] = now
                if raw_platform or tunnel_ip_format:
                    rec["platform"] = platform
                    rec["kind"] = kind
                    rec["tunnel_ip_format"] = fmt
                elif "tunnel_ip_format" not in rec:
                    rec["tunnel_ip_format"] = fmt
                if not rec.get("interactive", False):
                    rec["auto_ready"] = True
                    rec["ready"] = True
            rec["active_polls"] += 1
            if not rec.get("interactive", False) and cid not in self.dismissed_clients:
                _, seated_now = self._seat_client_locked(cid)
                if seated_now:
                    changed = True
            if changed:
                self.room_rev += 1
                self.room_cond.notify_all()
            return cid

    def register_poll_end(self, client_id: str):
        now = time.time()
        with self.lock:
            rec = self.clients.get(client_id)
            if rec is not None:
                rec["active_polls"] = max(0, rec["active_polls"] - 1)
                rec["last_seen"] = now

    def has_pending_launch(self, client_id: str) -> bool:
        if not client_id:
            return False
        with self.cond:
            if client_id == "__default__":
                return not self.jobs.empty()
            return bool(self.targeted.get(client_id))

    def room_info_summary(self, include_ok: bool = False) -> dict:
        with self.lock:
            human_count = sum(1 for sl in self.room_slots if sl.get("kind") == "human")
            ai_count = sum(1 for sl in self.room_slots if sl.get("kind") == "ai")
            raw_map = self.room_settings.get("map_name") or self.map_name or "mp.dat"
            short_map = os.path.basename(raw_map) or "mp.dat"
            summary = {
                "magic": "RA2BRIDGE_ROOM_V1",
                "protocol_version": 1,
                "adapter": "bridge",
                "room_id": self.room_id,
                "room_name": self.room_name,
                "host_name": self.host_name,
                "http_port": int(self.http_port),
                "use_https": False,
                "requires_token": bool(self.token),
                "map_name": short_map,
                "human_count": human_count,
                "ai_count": ai_count,
                "max_slots": 8,
                "status": self.room_status,
                "rev": int(self.room_rev),
            }
        if include_ok:
            return {"ok": True, **summary}
        return summary

    def room_snapshot(self, client_id: str = "", host_header: str = "", udp_port: int = 50000) -> dict:
        now = time.time()
        lan_ip = detect_lan_ip(host_header=host_header)
        with self.lock:
            fdir = self.fixture_dir
            gdir = self.game_dir
        discovered = _discover_maps(fdir, gdir)
        if discovered:
            maps_out = [{"id": m["path"], "label": m["label"], "path": m["path"]} for m in discovered]
        else:
            maps_out = [{"id": "mp.dat", "label": "mp.dat", "path": "mp.dat"}]
        pending = self.has_pending_launch(client_id) if client_id else False
        with self.lock:
            eff_map = self.room_settings.get("map_name") or self.map_name or maps_out[0]["id"]
            settings_out = {
                "map_name": eff_map,
                "unit_count": int(self.room_settings.get("unit_count", 10)),
                "credits": int(self.room_settings.get("credits", 10000)),
                "game_speed": int(self.room_settings.get("game_speed", 1)),
                "superweapons": bool(self.room_settings.get("superweapons", True)),
                "crates": bool(self.room_settings.get("crates", True)),
                "rules": dict(self.room_settings.get("rules") or {}),
            }
            slots_out = []
            for idx, sl in enumerate(self.room_slots):
                s_num = idx + 1
                kind = sl.get("kind") or "empty"
                base = {
                    "side": int(sl.get("side", DEFAULT_SLOT_SPECS[idx]["side"])),
                    "color": int(sl.get("color", DEFAULT_SLOT_SPECS[idx]["color"])),
                    "pos": str(sl.get("pos", "")),
                    "team": int(sl.get("team", 0)),
                }
                if kind == "human":
                    cid = str(sl.get("client_id") or "__default__")
                    rec = self.clients.get(cid)
                    is_host = (cid == self.host_client_id)
                    if rec is not None:
                        online = rec["active_polls"] > 0 or (now - rec["last_seen"]) < CLIENT_ONLINE_TTL
                        ready = True if is_host else bool(rec.get("ready", not rec.get("interactive", False)))
                        name = rec["name"]
                        pid = rec["player_id"]
                        plat = rec.get("platform") or ("win" if rec.get("kind") == "windows" else rec.get("kind") or "client")
                    else:
                        online = False
                        ready = True if is_host else True
                        name = str(sl.get("name") or f"Player{s_num}")
                        pid = f"P{s_num}"
                        plat = "win" if cid.lower().startswith("win") else "client"
                    slots_out.append({
                        "slot": s_num,
                        "kind": "human",
                        "client_id": cid,
                        "player_id": pid,
                        "name": name,
                        "platform": plat,
                        "is_host": is_host,
                        "ready": ready,
                        "online": online,
                        **base,
                    })
                elif kind == "ai":
                    slots_out.append({
                        "slot": s_num,
                        "kind": "ai",
                        "difficulty": max(0, min(2, int(sl.get("difficulty", 2)))),
                        **base,
                    })
                else:
                    slots_out.append({
                        "slot": s_num,
                        "kind": "empty",
                        **base,
                    })
            return {
                "ok": True,
                "protocol_version": 1,
                "rev": int(self.room_rev),
                "room_id": self.room_id,
                "room_name": self.room_name,
                "host_name": self.host_name,
                "host_client_id": self.host_client_id,
                "status": self.room_status,
                "network_mode": self.room_network_mode,
                "detected_lan_ip": lan_ip,
                "tunnel_ip": self.room_tunnel_ip or lan_ip,
                "http_port": int(self.http_port),
                "udp_port": int(udp_port),
                "maps": maps_out,
                "settings": settings_out,
                "slots": slots_out,
                "pending_launch_for_client": bool(pending),
            }

    def _resolve_room_map_path(self, map_query: str = ""):
        with self.lock:
            fixture_dir = self.fixture_dir
            game_dir = self.game_dir
            room_map = (self.room_settings.get("map_name") or "").strip()
            cli_map = (self.map_name or "").strip()
        active_configured = room_map or cli_map

        search_dirs = [
            d for d in (
                game_dir,
                os.path.join(game_dir, "Maps") if game_dir else "",
                fixture_dir,
                *OFFICIAL_MAP_DIRS,
            )
            if d and os.path.isdir(d)
        ]
        allowed_dirs = []
        for d in search_dirs:
            real_d = os.path.realpath(d)
            if real_d not in allowed_dirs:
                allowed_dirs.append(real_d)

        allowed_files = set()
        for cfg_path in (room_map, cli_map):
            if cfg_path and os.path.isfile(cfg_path):
                allowed_files.add(os.path.realpath(cfg_path))

        def _is_allowed_file(candidate_path: str) -> bool:
            if not candidate_path or not os.path.isfile(candidate_path):
                return False
            real_p = os.path.realpath(candidate_path)
            if real_p in allowed_files:
                return True
            for real_d in allowed_dirs:
                try:
                    if os.path.commonpath([real_d, real_p]) == real_d:
                        return True
                except ValueError:
                    continue
            return False

        query = (map_query or "").strip()
        if query:
            target = query
        elif active_configured:
            target = active_configured
        else:
            discovered = _discover_maps(fixture_dir, game_dir)
            target = discovered[0]["path"] if discovered else "mp.dat"

        if _is_allowed_file(target):
            short_name = os.path.basename(target.replace("\\", "/")) or "mp.dat"
            return target, short_name

        norm_target = target.replace("\\", "/")
        if ".." in norm_target.split("/"):
            return None, ""
        base_name = os.path.basename(norm_target)
        if not base_name:
            return None, ""

        for cfg_path in (room_map, cli_map):
            if cfg_path and os.path.isfile(cfg_path):
                cfg_base = os.path.basename(cfg_path.replace("\\", "/"))
                if cfg_base.lower() == base_name.lower():
                    return cfg_path, cfg_base

        if not os.path.isabs(target) and "/" in norm_target:
            for d in search_dirs:
                rel_cand = os.path.join(d, norm_target)
                if _is_allowed_file(rel_cand):
                    return rel_cand, os.path.basename(rel_cand)
            return None, ""

        if "/" in norm_target:
            return None, ""

        for d in search_dirs:
            found = _find_ci(d, [base_name])
            if found and _is_allowed_file(found):
                return found, os.path.basename(found)
        return None, ""

    def room_map_preview(self, map_query: str = ""):
        map_path, short_name = self._resolve_room_map_path(map_query=map_query)
        if not map_path:
            return None
        try:
            if os.path.getsize(map_path) > 16 * 1024 * 1024:
                return None
            with open(map_path, "rb") as f:
                raw = f.read()
        except OSError:
            return None
        preview_ini = extract_map_preview_ini(raw)
        if not preview_ini:
            return None
        return {
            "ok": True,
            "map_name": short_name,
            "preview_ini": preview_ini,
        }

    def room_join(self, client_id: str, name: str, raw_platform: str, client_ip: str):
        cid = (client_id or "").strip()
        if not cid or cid == "__default__":
            raise ValueError("client_id is required")
        platform, kind, fmt = _normalize_client_platform(raw_platform or "ipad", cid)
        now = time.time()
        with self.room_cond:
            is_seated = any(sl.get("kind") == "human" and sl.get("client_id") == cid for sl in self.room_slots)
            if not is_seated:
                has_empty = any(sl.get("kind") == "empty" for sl in self.room_slots)
                has_unlocked_ai = any(sl.get("kind") == "ai" and not sl.get("ai_locked", False)
                                      for sl in self.room_slots)
                if not has_empty and not has_unlocked_ai:
                    return False
            self.dismissed_clients.discard(cid)
            rec = self.clients.get(cid)
            is_host = (cid == self.host_client_id)
            if rec is None:
                pid = f"P{self._next_player_num}"
                self._next_player_num += 1
                rec = {
                    "client_id": cid,
                    "player_id": pid,
                    "name": (name or "").strip() or cid,
                    "ip": client_ip,
                    "kind": kind,
                    "platform": platform,
                    "is_default_queue": False,
                    "active_polls": 0,
                    "last_seen": now,
                    "interactive": True,
                    "auto_ready": False,
                    "ready": True if is_host else False,
                    "tunnel_ip_format": fmt,
                }
                self.clients[cid] = rec
            else:
                if (name or "").strip():
                    rec["name"] = name.strip()
                rec["ip"] = client_ip
                rec["last_seen"] = now
                rec["kind"] = kind
                rec["platform"] = platform
                rec["tunnel_ip_format"] = fmt
                if not rec.get("interactive", False) or not is_seated:
                    rec["interactive"] = True
                    rec["auto_ready"] = False
                    rec["ready"] = True if is_host else False
            sl, _ = self._seat_client_locked(cid)
            if sl is None:
                return False
            self.room_rev += 1
            self.room_cond.notify_all()
            return True

    def room_set_ready(self, client_id: str, ready: bool):
        cid = (client_id or "").strip()
        if not cid:
            raise ValueError("client_id is required")
        with self.room_cond:
            rec = self.clients.get(cid)
            is_seated = any(sl.get("kind") == "human" and sl.get("client_id") == cid for sl in self.room_slots)
            if rec is None and not is_seated:
                return False
            if rec is not None:
                rec["last_seen"] = time.time()
                rec["ready"] = True if cid == self.host_client_id else bool(ready)
            self.room_rev += 1
            self.room_cond.notify_all()
            return True

    def room_leave(self, client_id: str):
        cid = (client_id or "").strip()
        if not cid:
            raise ValueError("client_id is required")
        with self.cond:
            self.targeted.pop(cid, None)
        with self.room_cond:
            for idx, sl in enumerate(self.room_slots):
                if sl.get("kind") == "human" and sl.get("client_id") == cid:
                    def_sl = DEFAULT_SLOT_SPECS[idx]
                    self.room_slots[idx] = {
                        "slot": idx + 1,
                        "kind": "empty",
                        "side": def_sl["side"],
                        "color": def_sl["color"],
                        "pos": "",
                        "team": 0,
                    }
            self.clients.pop(cid, None)
            self.dismissed_clients.discard(cid)
            self.room_rev += 1
            self.room_cond.notify_all()

    def room_wait_state(self, client_id: str, since_rev, timeout: float, client_ip: str,
                        host_header: str = "", udp_port: int = 50000) -> dict:
        cid = (client_id or "").strip()
        wait_sec = min(max(float(timeout or 0.0), 0.0), 15.0)
        deadline = time.time() + wait_sec
        with self.room_cond:
            if cid and cid in self.clients:
                self.clients[cid]["last_seen"] = time.time()
                if client_ip:
                    self.clients[cid]["ip"] = client_ip
            if since_rev is not None and wait_sec > 0.0:
                while self.room_rev == since_rev:
                    rem = deadline - time.time()
                    if rem <= 0:
                        break
                    self.room_cond.wait(rem)
                if cid and cid in self.clients:
                    self.clients[cid]["last_seen"] = time.time()
        return self.room_snapshot(client_id=cid, host_header=host_header, udp_port=udp_port)

    def room_update(self, spec: dict, replace_unlisted_slots: bool = False):
        if not isinstance(spec, dict):
            raise ValueError("update body must be a JSON object")
        with self.room_cond:
            if "room_name" in spec:
                rn = str(spec.get("room_name") or "").strip()
                if rn:
                    self.room_name = rn[:64]
            if "host_name" in spec:
                hn = str(spec.get("host_name") or "").strip()
                if hn:
                    self.host_name = hn[:32]
            if "host_client_id" in spec:
                hcid = str(spec.get("host_client_id") or "").strip()
                if hcid:
                    self.host_client_id = hcid
            if "network_mode" in spec:
                nm = str(spec.get("network_mode") or "").strip().lower()
                if nm not in ("tunnel", "direct"):
                    raise ValueError("network_mode must be tunnel or direct")
                self.room_network_mode = nm
            if "tunnel_ip" in spec:
                self.room_tunnel_ip = str(spec.get("tunnel_ip") or "").strip()

            s_in = spec.get("settings")
            if s_in is not None and not isinstance(s_in, dict):
                raise ValueError("settings must be an object")
            merged_settings = dict(self.room_settings)
            merged_rules = dict(merged_settings.get("rules") or {})

            for src in (spec, s_in or {}):
                if "map_name" in src:
                    merged_settings["map_name"] = str(src.get("map_name") or "").strip()
                if "unit_count" in src:
                    merged_settings["unit_count"] = max(0, min(10, int(src["unit_count"])))
                if "credits" in src:
                    merged_settings["credits"] = max(0, min(100000, int(src["credits"])))
                if "game_speed" in src:
                    merged_settings["game_speed"] = max(0, min(6, int(src["game_speed"])))
                if "superweapons" in src:
                    if not isinstance(src["superweapons"], bool):
                        raise ValueError("superweapons must be a boolean")
                    merged_settings["superweapons"] = src["superweapons"]
                if "crates" in src:
                    if not isinstance(src["crates"], bool):
                        raise ValueError("crates must be a boolean")
                    merged_settings["crates"] = src["crates"]

            rules_patch = {}
            if isinstance(s_in, dict):
                if "rules" in s_in:
                    if not isinstance(s_in["rules"], dict):
                        raise ValueError("settings.rules must be an object")
                    rules_patch.update(s_in["rules"])
                else:
                    known_meta = {"map_name", "unit_count", "credits", "game_speed", "superweapons", "crates", "rules"}
                    for k, v in s_in.items():
                        if k not in known_meta:
                            rules_patch[k] = v
            if "rules" in spec:
                if not isinstance(spec["rules"], dict):
                    raise ValueError("rules must be an object")
                rules_patch.update(spec["rules"])
            if rules_patch:
                unknown = set(rules_patch) - set(ROOM_BOOLEAN_SETTINGS)
                if unknown:
                    raise ValueError("Unknown game settings: " + ", ".join(sorted(str(k) for k in unknown)))
                for k, v in rules_patch.items():
                    if not isinstance(v, bool):
                        raise ValueError(f"settings.{k} must be a boolean")
                    merged_rules[k] = v
            merged_settings["rules"] = merged_rules

            if "slots" in spec:
                raw_slots = spec["slots"]
                if not isinstance(raw_slots, list) or len(raw_slots) > 8:
                    raise ValueError("slots must be a list of at most 8 entries")
                prev_humans = {
                    sl.get("client_id") for sl in self.room_slots
                    if sl.get("kind") == "human" and sl.get("client_id")
                }
                if replace_unlisted_slots:
                    next_slots = [
                        {"slot": idx + 1, "kind": "empty", "side": DEFAULT_SLOT_SPECS[idx]["side"],
                         "color": DEFAULT_SLOT_SPECS[idx]["color"], "pos": "", "team": 0}
                        for idx in range(8)
                    ]
                else:
                    next_slots = [dict(sl) for sl in self.room_slots]
                for idx, item in enumerate(raw_slots):
                    if not isinstance(item, dict):
                        raise ValueError("each slot must be an object")
                    s_num = int(item.get("slot", idx + 1))
                    if s_num < 1 or s_num > 8:
                        raise ValueError("slot number must be between 1 and 8")
                    cur = next_slots[s_num - 1]
                    def_sl = DEFAULT_SLOT_SPECS[s_num - 1]
                    kind = str(item.get("kind", cur.get("kind", "empty")) or "empty").strip().lower()
                    if kind not in ("human", "ai", "empty"):
                        raise ValueError(f"invalid slot kind: {kind}")
                    pos_raw = item.get("pos", cur.get("pos", ""))
                    pos_val = "" if pos_raw in (None, "", -1, "random") else str(max(0, min(7, int(pos_raw))))
                    side_val = max(0, min(10, int(item.get("side", cur.get("side", def_sl["side"])))))
                    color_val = max(0, min(7, int(item.get("color", cur.get("color", def_sl["color"])))))
                    team_val = max(0, min(4, int(item.get("team", cur.get("team", 0)) or 0)))
                    new_sl = {
                        "slot": s_num,
                        "kind": kind,
                        "side": side_val,
                        "color": color_val,
                        "pos": pos_val,
                        "team": team_val,
                    }
                    if kind == "human":
                        cid = str(item.get("client_id", cur.get("client_id", "__default__")) or "__default__").strip()
                        new_sl["client_id"] = cid
                        nm = str(item.get("name") or "").strip()
                        if nm:
                            new_sl["name"] = nm
                            if cid in self.clients:
                                self.clients[cid]["name"] = nm
                        self.dismissed_clients.discard(cid)
                    elif kind == "ai":
                        diff_val = max(0, min(2, int(item.get("difficulty", cur.get("difficulty", 2)))))
                        new_sl["difficulty"] = diff_val
                        is_unedited_slot8 = (
                            s_num == 8 and diff_val == 2 and side_val == 7 and color_val == 7
                            and pos_val == "" and team_val == 0 and not item.get("locked", False)
                            and not cur.get("ai_locked", False)
                        )
                        new_sl["ai_locked"] = not is_unedited_slot8
                    next_slots[s_num - 1] = new_sl

                seen_cids = set()
                for sl in next_slots:
                    if sl.get("kind") == "human":
                        cid = sl.get("client_id") or "__default__"
                        if cid != "__default__":
                            if cid in seen_cids:
                                raise ValueError(f"Client {cid} cannot occupy multiple slots")
                            seen_cids.add(cid)
                for old_cid in prev_humans - seen_cids:
                    if old_cid and old_cid != "__default__":
                        self.dismissed_clients.add(old_cid)
                self.room_slots = next_slots

            self.room_settings = merged_settings
            self.room_rev += 1
            self.room_cond.notify_all()

    def check_unready_interactive_guests(self, slots) -> list:
        unready = []
        with self.lock:
            for sl in slots or []:
                if not isinstance(sl, dict) or str(sl.get("kind") or "").strip().lower() != "human":
                    continue
                cid = str(sl.get("client_id") or "").strip()
                if not cid or cid == "__default__" or cid == self.host_client_id:
                    continue
                rec = self.clients.get(cid)
                if rec is not None and rec.get("interactive", False) and not rec.get("ready", False):
                    unready.append({"client_id": cid, "name": rec.get("name") or cid})
        return unready

    def mark_match_started(self, job_ids):
        with self.room_cond:
            self.room_status = "in_game"
            self.active_match_jobs = set(job_ids or ())
            self.match_settled = False
            self.room_rev += 1
            self.room_cond.notify_all()

    def on_job_done(self, job_id: str):
        with self.room_cond:
            should_reset = (
                (self.room_status == "in_game" and not self.match_settled)
                and (not self.active_match_jobs or job_id in self.active_match_jobs)
            )
            if should_reset:
                self.match_settled = True
                self.room_status = "waiting"
                for cid, rec in self.clients.items():
                    if rec.get("interactive", False) and cid != self.host_client_id:
                        rec["ready"] = False
                self.room_rev += 1
                self.room_cond.notify_all()

    def resolve_direct_ips(self, slots, overrides):
        """Fill each human slot's lan_ip for direct mode: explicit slot lan_ip, then
        direct_ips override keyed by client_id, then the source IP recorded from
        that client's /api/launch polling."""
        if not isinstance(slots, list):
            return slots
        overrides = overrides if isinstance(overrides, dict) else {}
        with self.lock:
            known = {cid: rec.get("ip", "") for cid, rec in self.clients.items()}
            default_ids = [cid for cid, rec in self.clients.items() if rec.get("is_default_queue")]
        out = []
        for sl in slots:
            if not isinstance(sl, dict) or str(sl.get("kind") or "").strip().lower() != "human":
                out.append(sl)
                continue
            sl = dict(sl)
            cid = str(sl.get("client_id") or "__default__").strip()
            ip = str(sl.get("lan_ip") or "").strip() or str(overrides.get(cid) or "").strip()
            if not ip:
                if cid == "__default__":
                    ip = known.get(default_ids[0], "") if len(default_ids) == 1 else ""
                else:
                    ip = known.get(cid, "")
            if ip.startswith("::ffff:"):
                ip = ip[7:]
            sl["lan_ip"] = ip
            out.append(sl)
        return out

    def annotate_tunnel_formats(self, slots):
        """Mark Windows clients (kind windows, PowerShell UA, platform=win) so their
        [Tunnel] Ip= is written as a big-endian decimal uint32."""
        if not isinstance(slots, list):
            return slots
        with self.lock:
            fmts = {cid: rec.get("tunnel_ip_format") or ("uint32" if rec.get("kind") == "windows" else "dotted")
                    for cid, rec in self.clients.items()}
            kinds = {cid: rec.get("kind") for cid, rec in self.clients.items()}
            default_ids = [cid for cid, rec in self.clients.items() if rec.get("is_default_queue")]
        out = []
        for sl in slots:
            if not isinstance(sl, dict) or str(sl.get("kind") or "").strip().lower() != "human":
                out.append(sl)
                continue
            sl = dict(sl)
            cid = str(sl.get("client_id") or "__default__").strip()
            if cid == "__default__":
                key = default_ids[0] if len(default_ids) == 1 else ""
            else:
                key = cid
            fmt = fmts.get(key, "")
            if kinds.get(key) == "windows" or cid.lower().startswith("win"):
                fmt = "uint32"
            sl["tunnel_ip_format"] = fmt or "dotted"
            out.append(sl)
        return out

    def last_match_snapshot(self):
        with self.lock:
            return dict(self.last_match) if self.last_match else None

    def list_clients(self):
        now = time.time()
        with self.lock:
            out = []
            for cid, rec in self.clients.items():
                online = rec["active_polls"] > 0 or (now - rec["last_seen"]) < CLIENT_ONLINE_TTL
                out.append({
                    "client_id": cid,
                    "player_id": rec["player_id"],
                    "name": rec["name"],
                    "ip": rec["ip"],
                    "kind": rec["kind"],
                    "platform": rec.get("platform") or ("win" if rec["kind"] == "windows" else rec["kind"]),
                    "is_default_queue": rec["is_default_queue"],
                    "interactive": bool(rec.get("interactive", False)),
                    "auto_ready": bool(rec.get("auto_ready", not rec.get("interactive", False))),
                    "ready": bool(rec.get("ready", True)),
                    "online": online,
                    "active_polls": rec["active_polls"],
                    "last_seen_ago": round(max(0.0, now - rec["last_seen"]), 1),
                })
            out.sort(key=lambda r: (not r["online"], r["player_id"]))
            return out

    def claim(self, raw_target: str, timeout: float, auto_client_id: str = ""):
        deadline = time.time() + timeout
        claimed = None
        with self.cond:
            while True:
                if raw_target:
                    q = self.targeted.get(raw_target)
                    if q:
                        claimed = q.pop(0)
                        break
                else:
                    if auto_client_id:
                        q = self.targeted.get(auto_client_id)
                        if q:
                            claimed = q.pop(0)
                            break
                    try:
                        claimed = self.jobs.get_nowait()
                        break
                    except queue.Empty:
                        pass
                remaining = deadline - time.time()
                if remaining <= 0:
                    break
                self.cond.wait(remaining)
        if claimed is not None and hasattr(self, "room_cond"):
            with self.room_cond:
                self.room_rev += 1
                self.room_cond.notify_all()
        return claimed

    def clear_queues(self):
        with self.cond:
            while True:
                try:
                    self.jobs.get_nowait()
                except queue.Empty:
                    break
            self.targeted.clear()
        if hasattr(self, "room_cond"):
            with self.room_cond:
                if self.room_status == "in_game":
                    self.room_status = "waiting"
                self.room_rev += 1
                self.room_cond.notify_all()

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
                "bundled_fixture_dir": FIXTURE_DIR,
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
                "udp_sources": [],
                "udp_pending_packets": 0,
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

        def _start_room_match(self, spec: dict):
            map_override = str(spec.get("map_name") or "").strip()
            cmd = str(spec.get("cmd") or "").strip() or None
            network_mode = str(spec.get("network_mode") or "direct").strip().lower()
            spec = dict(spec)
            if not spec.get("force"):
                unready = state.check_unready_interactive_guests(spec.get("slots"))
                if unready:
                    names = ", ".join(u["name"] for u in unready)
                    self._send_json(409, {
                        "ok": False,
                        "error": "players_not_ready",
                        "not_ready": unready,
                        "detail": f"Waiting for players to be ready: {names}",
                    })
                    return
            raw_spec_for_room = dict(spec)
            if network_mode == "direct":
                spec["slots"] = state.resolve_direct_ips(spec.get("slots"), spec.get("direct_ips"))
            else:
                spec["slots"] = state.annotate_tunnel_formats(spec.get("slots"))
            try:
                entries, seed, game_id, n_humans, n_ais = build_room_spawn_inis(spec)
            except (TypeError, ValueError) as e:
                self._send_json(400, {"error": "invalid_room_settings", "detail": str(e)})
                return
            try:
                state.room_update(raw_spec_for_room, replace_unlisted_slots=True)
            except (TypeError, ValueError) as e:
                self._send_json(400, {"error": "invalid_room_settings", "detail": str(e)})
                return
            if n_humans >= 2 and hasattr(tunnel, "clear_sessions"):
                tunnel.clear_sessions()
            jobs_out = []
            for ent in entries:
                cid = ent["client_id"]
                tgt = None if (not cid or cid == "__default__") else cid
                try:
                    job_id = state.enqueue_fixture_job(
                        spawn_override=ent["spawn_ini"].encode("utf-8"),
                        target=tgt,
                        cmd=cmd,
                        map_override=map_override,
                    )
                except FixtureError as e:
                    self._send_json(503, {"error": "fixture_unavailable", "detail": str(e)})
                    return
                jobs_out.append({
                    "job_id": job_id,
                    "name": ent["name"],
                    "target": tgt,
                    "port": ent["port"],
                    "spawn_ini": ent["spawn_ini"],
                    "others": ent.get("others", []),
                    "tunnel": ent.get("tunnel", ""),
                    "tunnel_ip_format": ent.get("tunnel_ip_format", ""),
                    "client_ip": ent.get("lan_ip", ""),
                })
            with state.lock:
                state.last_match = {
                    "network_mode": network_mode if network_mode in ("tunnel", "direct") else "direct",
                    "started_at": time.time(),
                    "players": [
                        {k: j[k] for k in ("name", "target", "port", "others", "tunnel", "client_ip",
                                           "tunnel_ip_format")}
                        for j in jobs_out
                    ],
                }
            state.mark_match_started([j["job_id"] for j in jobs_out])
            print(f"[{time.strftime('%H:%M:%S')}] room start mode={network_mode} humans={n_humans}: " + "; ".join(
                f"{j['name']} port={j['port']} tunnel={j['tunnel'] or '-'} others="
                + ",".join(f"{o['ip']}:{o['port']}" for o in j["others"]) for j in jobs_out), flush=True)
            self._send_json(200, {
                "ok": True,
                "player_count": n_humans,
                "ai_count": n_ais,
                "seed": seed,
                "game_id": game_id,
                "jobs": jobs_out,
            })

        def do_GET(self):
            parsed = urlparse(self.path)
            if parsed.path in ("/", "/ui"):
                self._send_html(200, WEB_UI_HTML)
                return
            if parsed.path == "/api/health":
                self._send_json(200, self._health_obj())
                return
            if parsed.path == "/api/room/info":
                self._send_json(200, state.room_info_summary(include_ok=True))
                return
            if not self._auth_ok():
                self._send_json(401, {"error": "unauthorized"})
                return
            if parsed.path == "/api/room/map-preview":
                qs = parse_qs(parsed.query)
                req_map = (qs.get("map", [""])[0] or "").strip()
                preview = state.room_map_preview(map_query=req_map)
                if preview is None:
                    self._send_json(404, {"ok": False, "error": "preview_unavailable"})
                    return
                self._send_json(200, preview)
                return
            if parsed.path == "/api/room/state":
                qs = parse_qs(parsed.query)
                cid = (qs.get("client_id", [""])[0] or "").strip()
                raw_since = (qs.get("since_rev", [""])[0] or "").strip()
                since_rev = None
                if raw_since != "":
                    try:
                        since_rev = int(raw_since)
                    except ValueError:
                        self._send_json(400, {"ok": False, "error": "invalid_since_rev"})
                        return
                try:
                    wait_timeout = float(qs.get("timeout", ["0"])[0] or "0")
                except ValueError:
                    self._send_json(400, {"ok": False, "error": "invalid_timeout"})
                    return
                ts = _tunnel_stats()
                uport = ts["udp_port"] or 50000
                snap = state.room_wait_state(
                    client_id=cid,
                    since_rev=since_rev,
                    timeout=wait_timeout,
                    client_ip=self.client_address[0],
                    host_header=self.headers.get("Host", ""),
                    udp_port=uport,
                )
                self._send_json(200, snap)
                return
            if parsed.path == "/api/results":
                with state.lock:
                    res_copy = dict(state.results)
                self._send_json(200, {"results": res_copy})
                return
            if parsed.path == "/api/ui/state":
                ts = _tunnel_stats()
                cfg = state.config_snapshot(tunnel if isinstance(tunnel, TunnelManager) else None)
                host_hdr = self.headers.get("Host", "")
                lan_ips = list_lan_ips(host_header=host_hdr)
                cfg["detected_lan_ips"] = lan_ips
                cfg["detected_lan_ip"] = lan_ips[0]["ip"] if lan_ips else ""
                if not isinstance(tunnel, TunnelManager):
                    cfg["udp_host"] = ts["udp_host"]
                    cfg["udp_port"] = ts["udp_port"]
                    cfg["udp_running"] = ts["udp_running"]
                health = self._health_obj()
                health["udp_clients"] = ts["udp_clients"]
                health["udp_sources"] = ts.get("udp_sources", [])
                health["udp_pending_packets"] = ts.get("udp_pending_packets", 0)
                health["stale_mappings_cleared"] = ts["stale_mappings_cleared"]
                with state.lock:
                    res_copy = dict(state.results)
                    fdir = state.fixture_dir
                    gdir = state.game_dir
                self._send_json(200, {
                    "config": cfg,
                    "clients": state.list_clients(),
                    "presets": _discover_presets(fdir),
                    "maps": _discover_maps(fdir, gdir),
                    "health": health,
                    "results": res_copy,
                    "last_match": state.last_match_snapshot(),
                    "room": state.room_snapshot(host_header=host_hdr, udp_port=ts["udp_port"] or 50000),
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
                raw_target = (qs.get("target", [""])[0] or qs.get("client_id", [""])[0] or "").strip()
                raw_name = (qs.get("name", [""])[0] or "").strip()
                ua = (self.headers.get("User-Agent", "") or "").lower()
                plat = (qs.get("platform", [""])[0] or "").strip().lower()
                bink = (qs.get("binkw64", [""])[0] or "").strip().lower()
                fmt = ""
                if "powershell" in ua or plat in ("win", "windows") or bink in ("1", "true", "yes"):
                    fmt = "uint32"
                elif plat in ("ipad", "ios"):
                    fmt = "dotted"
                auto_cid = state.register_poll_start(
                    raw_target, raw_name, self.client_address[0], fmt,
                    raw_platform=plat, ua=ua, bink=bink,
                )
                try:
                    job = state.claim(raw_target, timeout, auto_client_id=auto_cid)
                finally:
                    state.register_poll_end(auto_cid)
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
            if parsed.path == "/api/room/join":
                try:
                    spec = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"ok": False, "error": f"bad_json: {e}"})
                    return
                if not isinstance(spec, dict):
                    self._send_json(400, {"ok": False, "error": "join body must be a JSON object"})
                    return
                cid = str(spec.get("client_id") or "").strip()
                name = str(spec.get("name") or "").strip()
                plat = str(spec.get("platform") or "ipad").strip()
                try:
                    seated = state.room_join(cid, name, plat, self.client_address[0])
                except ValueError as e:
                    self._send_json(400, {"ok": False, "error": "invalid_join", "detail": str(e)})
                    return
                if not seated:
                    self._send_json(409, {"ok": False, "error": "room_full"})
                    return
                ts = _tunnel_stats()
                self._send_json(200, state.room_snapshot(
                    client_id=cid,
                    host_header=self.headers.get("Host", ""),
                    udp_port=ts["udp_port"] or 50000,
                ))
                return
            if parsed.path == "/api/room/ready":
                try:
                    spec = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"ok": False, "error": f"bad_json: {e}"})
                    return
                if not isinstance(spec, dict) or not isinstance(spec.get("ready"), bool):
                    self._send_json(400, {"ok": False, "error": "ready must be a boolean"})
                    return
                cid = str(spec.get("client_id") or "").strip()
                try:
                    ok = state.room_set_ready(cid, spec["ready"])
                except ValueError as e:
                    self._send_json(400, {"ok": False, "error": "invalid_ready", "detail": str(e)})
                    return
                if not ok:
                    self._send_json(404, {"ok": False, "error": "client_not_in_room"})
                    return
                ts = _tunnel_stats()
                self._send_json(200, state.room_snapshot(
                    client_id=cid,
                    host_header=self.headers.get("Host", ""),
                    udp_port=ts["udp_port"] or 50000,
                ))
                return
            if parsed.path == "/api/room/leave":
                try:
                    spec = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"ok": False, "error": f"bad_json: {e}"})
                    return
                if not isinstance(spec, dict):
                    self._send_json(400, {"ok": False, "error": "leave body must be a JSON object"})
                    return
                cid = str(spec.get("client_id") or "").strip()
                try:
                    state.room_leave(cid)
                except ValueError as e:
                    self._send_json(400, {"ok": False, "error": "invalid_leave", "detail": str(e)})
                    return
                self._send_json(200, {"ok": True})
                return
            if parsed.path == "/api/room/update":
                try:
                    spec = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"ok": False, "error": f"bad_json: {e}"})
                    return
                try:
                    state.room_update(spec, replace_unlisted_slots=False)
                except (TypeError, ValueError) as e:
                    self._send_json(400, {"ok": False, "error": "invalid_room_update", "detail": str(e)})
                    return
                ts = _tunnel_stats()
                self._send_json(200, state.room_snapshot(
                    host_header=self.headers.get("Host", ""),
                    udp_port=ts["udp_port"] or 50000,
                ))
                return
            if parsed.path == "/api/room/start":
                try:
                    overrides = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"ok": False, "error": f"bad_json: {e}"})
                    return
                if not isinstance(overrides, dict):
                    self._send_json(400, {"ok": False, "error": "start body must be a JSON object"})
                    return
                ts = _tunnel_stats()
                snap = state.room_snapshot(
                    host_header=self.headers.get("Host", ""),
                    udp_port=ts["udp_port"] or 50000,
                )
                rs = snap["settings"]
                start_spec = {
                    "slots": [sl for sl in snap["slots"] if sl["kind"] in ("human", "ai")],
                    "map_name": rs["map_name"],
                    "unit_count": rs["unit_count"],
                    "credits": rs["credits"],
                    "game_speed": rs["game_speed"],
                    "superweapons": rs["superweapons"],
                    "crates": rs["crates"],
                    "settings": rs["rules"],
                    "network_mode": snap["network_mode"],
                    "tunnel_ip": snap["tunnel_ip"],
                    "tunnel_port": ts["udp_port"] or 50000,
                }
                start_spec.update(overrides)
                self._start_room_match(start_spec)
                return
            if parsed.path == "/api/ui/start":
                try:
                    spec = json.loads(body.decode("utf-8")) if body.strip() else {}
                except Exception as e:
                    self._send_json(400, {"error": f"bad_json: {e}"})
                    return
                if not isinstance(spec, dict):
                    self._send_json(400, {"error": "start body must be a JSON object"})
                    return
                map_override = str(spec.get("map_name") or "").strip()
                cmd = str(spec.get("cmd") or "").strip() or None
                if "slots" in spec:
                    self._start_room_match(spec)
                    return
                mode = str(spec.get("mode") or "1p").strip().lower()
                target = str(spec.get("target") or "").strip() or None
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
                    self._send_json(200, {
                        "ok": True,
                        "mode": "2p",
                        "job_id": job_id,
                        "target": target,
                        "seed": seed,
                        "game_id": game_id,
                        "spawn_ini": ipad_ini,
                        "win_spawn_ini": win_ini,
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
                        state.fixture_dir = fdir or FIXTURE_DIR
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
                state.on_job_done(job_id)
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
        description="RA2 LAN Lobby (HTTP bridge + UDP tunnel + built-in Web UI). "
                    "Runs with zero arguments using sensible local defaults.",
        epilog="Example: python3 lobby/lan_lobby.py --host 0.0.0.0. For local networks only; do not run on a publicly reachable machine.")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--http-port", type=int, default=16080)
    ap.add_argument("--udp-port", type=int, default=50000)
    ap.add_argument("--udp-host", default=None,
                    help="bind address for the UDP tunnel (default: --host). Wine rewrites "
                         "[Tunnel] Ip=127.0.0.1 to 0.0.0.127 in spawn.ini, so use 0.0.0.0 to receive those packets. "
                         "LOCAL TESTING ONLY: do not run on a publicly reachable machine.")
    ap.add_argument("--discovery-port", type=int, default=16081,
                    help="UDP LAN discovery responder port (default: 16081; 0 to disable)")
    ap.add_argument("--room-name", default="RA2 LAN Room",
                    help="display name advertised in LAN room discovery (default: RA2 LAN Room)")
    ap.add_argument("--host-name", default="LAN Host",
                    help="host player/server display name advertised in LAN room discovery")
    ap.add_argument("--token", default="")
    ap.add_argument("--fixture-dir", default=FIXTURE_DIR,
                    help="optional preset directory (default: bundled aot/fixtures, including aot/fixtures/skirmish)")
    ap.add_argument("--auto-enqueue", action="store_true")
    ap.add_argument("--spawn-ini", default="",
                    help="spawn.ini used for --auto-enqueue and for /api/enqueue requests without a "
                         "spawn_ini (default: spawn_2p_sample.ini in --fixture-dir)")
    ap.add_argument("--game-dir", default=os.environ.get("RA2_GAME_DIR", ""),
                    help="optional extra map directory, or RA2_GAME_DIR; supplies mp.dat / spawner.xdp "
                         "when the fixture dir lacks them (default: none)")
    ap.add_argument("--map", default=os.environ.get("RA2_MAP", ""),
                    help="map file name inside --game-dir (or a path) delivered as mp.dat")
    args = ap.parse_args()
    args.fixture_dir = args.fixture_dir or FIXTURE_DIR
    args.game_dir = (args.game_dir or "").strip()
    if args.spawn_ini and not os.path.isfile(args.spawn_ini):
        ap.error(f"--spawn-ini file not found: {args.spawn_ini}")

    udp_host = args.udp_host or args.host
    tunnel = TunnelManager(udp_host, args.udp_port)
    state = LobbyState(args.token, args.fixture_dir, args.auto_enqueue, args.game_dir, args.map,
                       args.spawn_ini, http_host=args.host, http_port=args.http_port,
                       room_name=args.room_name, host_name=args.host_name)
    srv = ThreadingHTTPServer((args.host, args.http_port), make_handler(state, tunnel))
    actual_port = srv.server_address[1]
    state.http_port = actual_port
    disc_host = args.host if UDPTunnelRelay._is_loopback_ip(args.host) else "0.0.0.0"
    discovery = UDPDiscoveryResponder(state, host=disc_host, port=args.discovery_port)
    print(f"RA2 LAN Lobby listening on http://{args.host}:{actual_port} "
          f"(Web UI: http://{args.host}:{actual_port}/ ; "
          f"UDP tunnel: {udp_host}:{tunnel.port if tunnel.port else 'disabled'}; "
          f"UDP discovery: {disc_host}:{discovery.port if discovery.running else 'disabled'}; "
          f"default spawn.ini: {args.spawn_ini or os.path.join(args.fixture_dir, 'spawn_2p_sample.ini')})",
          flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        discovery.stop()
        tunnel.stop()
        srv.server_close()


if __name__ == "__main__":
    main()
