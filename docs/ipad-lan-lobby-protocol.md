# iPad Native LAN Lobby & Multi-Adapter Room Protocol Specification (v1)

## 1. Overview & Goals

RA2iPad provides a native two-level UIKit multiplayer lobby modeled after `lobby/lan_lobby.py` and classic RA2 / HongTu room flows, backed by a pluggable multi-adapter protocol layer (`RA2LobbyProtocolAdapter`):

1. **Level 1 — LAN Hall (`局域网大厅`)**:
   - Lists rooms discovered on the local network (Bonjour `_ra2bridge._tcp.` + UDP `16081` broadcast/subnet probe).
   - Allows editing player nickname, selecting network protocol adapter (default: **RA2Cloud Bridge**; extensible registry reserving `cncnet`, `hongtu`, `lanbowan`, `battlenet`, `ipx_udp`), switching to passive external Cloud Bridge mode, **creating a room** (iPad acts as Host), **joining a discovered room**, or **joining via manual IP:Port / URL**.
2. **Level 2 — Shared Room View (`房间页面`, Host & Guest shared layout)**:
   - Displays **8 Slots** (`1..8`: Human / Easy AI / Normal AI / Hard AI / Empty, Ready badge, Country `0..10`, Color `0..7`, Start Position `""` or `"0".."7"`, Team `0..4`) + **Match Settings** (Map, Starting Units `0..10`, Starting Credits `0..100000`, Game Speed `0..4`, Network Mode `tunnel` | `direct`) + **13 Game Rules**.
   - **Host (`主机`)**: Edits all 8 slots, map, match settings, network mode, and 13 game rules; starts the match once `>= 2` human/AI participants exist and all slotted interactive human guests are `ready == true`.
   - **Guest (`从机`)**: Shares the exact same room layout with all slot/match/rule settings read-only (`isEnabled = false`), live-synced from Host; operates only **准备 / 取消准备 (`Ready / Unready`)** and **离开房间 (`Leave Room`)**.
3. **Cross-Platform Interoperability**:
   - **iPad Host <-> iPad Guest**: Full discovery, room sync, ready check, match launch (embedded HTTP Bridge + embedded UDP `50000` Tunnel Relay or LAN Direct), `/api/done/<job_id>` report, and post-match return to Room View.
   - **iPad Host <-> Windows Guest (`game-client/ra2ol_win_client.ps1`)**: Headless `/api/launch?target=...&name=...&platform=win` pollers auto-register into an open room slot as `platform: "win"` with `auto_ready: true` and `tunnel_ip_format: "uint32"` (for Windows `Binkw64.dll`), receiving `spawn.ini` + `mp.dat` + `spawner.xdp` when the iPad Host starts the match.
   - **Python `lobby/lan_lobby.py` Host <-> iPad Guest / Windows Guest**: `lan_lobby.py` implements the same UDP `16081` discovery responder and `/api/room/*` endpoints so iPads can discover and join PC/Linux-hosted rooms natively.

---

## 2. LAN Discovery Wire Contract (UDP Port `16081` + Bonjour `_ra2bridge._tcp.`)

### 2.1 UDP Discovery Probe (Client -> Broadcast `255.255.255.255:16081`, interface broadcast, and optional `/24` unicast sweep)

UTF-8 JSON datagram (`<= 512` bytes):

```json
{
  "magic": "RA2BRIDGE_DISCOVER_V1",
  "client_id": "ipad-7f3a..."
}
```

### 2.2 UDP Discovery Response / Beacon (Host UDP `0.0.0.0:16081` -> Unicast reply to sender `(ip, port)`)

UTF-8 JSON datagram (`<= 1400` bytes):

```json
{
  "magic": "RA2BRIDGE_ROOM_V1",
  "protocol_version": 1,
  "adapter": "bridge",
  "room_id": "room-9c12ab34",
  "room_name": "Commander's Room",
  "host_name": "Player1",
  "http_port": 16080,
  "use_https": false,
  "requires_token": false,
  "map_name": "mp.dat",
  "human_count": 1,
  "ai_count": 1,
  "max_slots": 8,
  "status": "waiting",
  "rev": 3
}
```

- `status`: `"waiting"` or `"in_game"`.
- On Apple platforms, the Host iPad also advertises Bonjour service `_ra2bridge._tcp.` on `http_port`; Bonjour browsers resolve discovered services and confirm details via `GET /api/room/info`.

---

## 3. Bridge Room HTTP API Contract (Default TCP Port `16080`)

All `/api/room/*` endpoints run on the same HTTP server port as `/api/health`, `/api/launch`, and `/api/done/<job_id>`.
When a server token is configured, all endpoints except `GET /api/health` and `GET /api/room/info` require `Authorization: Bearer <token>` (or `X-Token: <token>`).

### 3.1 `GET /api/room/info` (Public summary for discovery & direct `IP:Port` probe)

Returns `200 OK` JSON with the same summary fields as `RA2BRIDGE_ROOM_V1` plus `"ok": true`.

### 3.2 `POST /api/room/join`

Request:
```json
{
  "client_id": "ipad-7f3a91c0",
  "name": "iPadPlayer2",
  "platform": "ipad"
}
```
Behavior:
- Registers or refreshes `client_id` (`platform`: `"ipad"` | `"win"` | `"linux"` | `"client"`), assigns `player_id` (`"P1"`, `"P2"`, ...).
- If `client_id` is not already seated in `slots[1..8]`:
  - Places `client_id` in the lowest-numbered `"empty"` slot.
  - If no `"empty"` slot exists because unedited default AI occupies a slot (e.g. Slot 8), replaces the highest-numbered `"ai"` slot.
  - If all 8 slots are occupied by human players, returns `409 Conflict` `{"ok": false, "error": "room_full"}`.
- Interactive guests joining via `/api/room/join` start with `"ready": false` (unless `client_id == host_client_id`, where `"ready": true`).
- Headless clients that only poll `GET /api/launch?target=<id>&name=<name>&platform=win` without calling `/api/room/join` are auto-seated into the first open slot with `"ready": true` (`"auto_ready": true`) so `ra2ol_win_client.ps1` never blocks match start.
- Increments `rev`, wakes `/api/room/state` waiters, and returns `200 OK` with `RoomStateSnapshot` (Section 3.5).

### 3.3 `POST /api/room/ready`

Request:
```json
{
  "client_id": "ipad-7f3a91c0",
  "ready": true
}
```
Updates `ready` for `client_id`, increments `rev`, wakes `/api/room/state` waiters, and returns `200 OK` with `RoomStateSnapshot`.

### 3.4 `POST /api/room/leave`

Request:
```json
{
  "client_id": "ipad-7f3a91c0"
}
```
Clears any slot occupied by `client_id` back to `"empty"`, removes/marks offline the client record, increments `rev`, wakes waiters, and returns `200 OK` `{"ok": true}`.

### 3.5 `GET /api/room/state?client_id=<id>&since_rev=<int>&timeout=<0..15>`

- Updates `last_seen` heartbeat for `client_id`.
- When `since_rev` is supplied, `timeout > 0` (clamped to `0..15` seconds), and current `rev == since_rev`, holds the request until `rev != since_rev` or `timeout` elapses, then returns `200 OK` `RoomStateSnapshot`:

```json
{
  "ok": true,
  "protocol_version": 1,
  "rev": 12,
  "room_id": "room-9c12ab34",
  "room_name": "Commander's Room",
  "host_name": "Player1",
  "host_client_id": "host-1",
  "status": "waiting",
  "network_mode": "tunnel",
  "detected_lan_ip": "192.168.1.20",
  "tunnel_ip": "192.168.1.20",
  "http_port": 16080,
  "udp_port": 50000,
  "maps": [
    {"id": "mp.dat", "label": "mp.dat"}
  ],
  "settings": {
    "map_name": "mp.dat",
    "unit_count": 10,
    "credits": 10000,
    "game_speed": 1,
    "superweapons": true,
    "crates": true,
    "rules": {
      "ShortGame": true,
      "MCVRedeploy": true,
      "BuildOffAlly": true,
      "MultiEngineer": false,
      "BridgeDestroy": true,
      "AlliesAllowed": true,
      "FogOfWar": false,
      "Ra2Mode": false,
      "Bases": true,
      "AttackNeutralUnits": true,
      "DisableChat": false
    }
  },
  "slots": [
    {
      "slot": 1,
      "kind": "human",
      "client_id": "host-1",
      "player_id": "P1",
      "name": "Player1",
      "platform": "ipad",
      "is_host": true,
      "ready": true,
      "online": true,
      "side": 1,
      "color": 1,
      "pos": "",
      "team": 0
    },
    {
      "slot": 2,
      "kind": "empty",
      "side": 8,
      "color": 2,
      "pos": "",
      "team": 0
    }
  ],
  "pending_launch_for_client": false
}
```

- `slots` ALWAYS contains 8 elements ordered `slot: 1..8`.
- For `kind == "ai"`, each slot includes `"difficulty": 0 | 1 | 2` (`2` = Easy, `1` = Normal, `0` = Hard).
- When Host starts a match, targeted launch jobs are enqueued for every seated human `client_id`, `status` becomes `"in_game"`, `pending_launch_for_client` becomes `true` for each targeted `client_id` until claimed via `GET /api/launch?client_id=<id>`, and `rev` increments so all Guests wake immediately and fetch `/api/launch?client_id=<id>&platform=ipad`.
- When results arrive at `POST /api/done/<job_id>` (or Host resets after match exit), interactive guest `ready` flags reset to `false` and `status` returns to `"waiting"`.

### 3.6 `POST /api/room/update` (Host state mutation on `lan_lobby.py` / embedded server)

Allows updating `room_name`, `network_mode` (`"tunnel"` | `"direct"`), `tunnel_ip`, `settings`, and `slots` (`1..8`), incrementing `rev` and waking all `/api/room/state` listeners.

---

## 4. `spawn.ini` Parity Requirements (Swift `RA2SpawnIniBuilder` == Python `build_room_spawn_inis`)

1. **Per-human perspective**:
   - `ordered_houses = [me] + others + norm_ais`
   - `[Settings]`: `Name=<sanitized ASCII [A-Za-z0-9_-]{1,16}>`, `Scenario=mp.dat`, `PlayerCount=<n_humans>`, `Side=<me.side>`, `Color=<me.color>`, `AIPlayers=<n_ais>`, `Seed=<shared_seed>`, `GameID=<shared_game_id>`, `Credits=<credits>`, `UnitCount=<unit_count>`, `GameSpeed=<game_speed>`, `Port=<28581 + human_idx>`, `Protocol=1`, `sss=True`, `ss=True`, plus boolean settings:
     - `True`/`False` keys: `Ra2Mode`, `ShortGame`, `Crates`, `BuildOffAlly`, `Superweapons`, `MCVRedeploy`, `MultiEngineer`, `BridgeDestroy`, `AlliesAllowed`, `DisableChat`
     - `Yes`/`No` keys: `Bases`, `FogOfWar`, `AttackNeutralUnits` (and fixed `SidebarHack=Yes`).
   - `[Other1]..[Other{n_humans-1}]`: `Ip=<peer_lan_ip>` when `network_mode == "direct"`, or `Ip=0.0.0.0` when `network_mode == "tunnel"`; `Port=<peer_port>`.
   - `[HouseHandicaps]`, `[HouseCountries]`, `[HouseColors]`: keys `Multi{n_humans + 1 + aidx}` for AI slots.
   - `[Multi{hidx + 1}_Alliances]`: for each house in `ordered_houses` with `team > 0`, `HouseAllyOne..HouseAllySeven` set to `0`-based indices in `ordered_houses` sharing that `team`.
   - `[SpawnLocations]`: `Multi1..Multi{total}` set to `""` (Random) or `"0".."7"` (`0`-based start position!).
   - `[Tunnel]` (emitted when `n_humans >= 2 && network_mode == "tunnel"`):
     - `Ip=<big-endian decimal uint32>` when target client `platform == "win"` / `"windows"` (for `Binkw64.dll`), otherwise dotted IPv4 `a.b.c.d`.
     - `Port=<udp_relay_port>`.
   - Line endings: `\r\n` (`CRLF`).
