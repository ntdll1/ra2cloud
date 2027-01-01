# iPad Native LAN Lobby & Multi-Adapter Room Protocol Specification (v2)

## 1. Overview & Goals

RA2iPad provides a single unified, 100% English, pure native iPadOS Light Grouped Table (`UINavigationController` + `UITableView(style: .grouped)`) multiplayer interface modeled after `lobby/lan_lobby.py` and classic RA2 / HongTu room flows, backed by a pluggable multi-adapter protocol layer (`RA2LobbyProtocolAdapter`):

1. **Level 1 — LAN Lobby (`RA2LANHallViewController`)**:
   - Lists rooms discovered on the local network (Bonjour `_ra2bridge._tcp.` + UDP `16081` broadcast/subnet probe).
   - Allows editing player nickname, selecting network protocol adapter (default: **RA2Cloud Bridge**; extensible registry reserving `cncnet`, `hongtu`, `lanbowan`, `battlenet`, `ipx_udp`), **creating a room** (iPad acts as Host), **joining a discovered room**, or **joining via manual IP:Port or root `http(s)://` URL** (handling both room-capable LAN hosts and launch-only Cloud Bridges inside the same unified UI without any separate Bridge settings screen).
2. **Level 2 — Shared Room View (`RA2RoomViewController`, Host, Room Guest & Direct Bridge Guest)**:
   - Renders two side-by-side standard `UITableView(style: .grouped)` columns divided by a 1px hairline separator: **8 Slots** (`1..8`: Human / Easy AI / Normal AI / Hard AI / Open, status text, Country `0..10`, Color `0..7`, Start Position `""` or `"0".."7"`, Team `0..4`) + **13 Game Rules** (`UISwitch`) on the left, and **Match Settings** (searchable `RA2MapPickerViewController` with `UISearchController`, Starting Units `0..10`, Starting Credits `0..100000`, Game Speed `0..4`) + **Network & Status** on the right.
   - **Host**: Edits all 8 slots, map, match settings, network mode (`tunnel` | `direct`), and 13 game rules; taps `Start Match` in the native `UINavigationBar` (any validation or asset failure surfaces an explicit native English `UIAlertController`).
   - **Room Guest**: Shares the exact same room layout with all slot/match/rule settings read-only, live-synced from Host; operates only **`Ready / Unready`** and **`Leave`**.
   - **Direct Bridge Guest Mode (`POST /api/room/join -> 404` -> `GET /api/health -> 200`)**: Connecting to a launch-only HTTP or HTTPS Cloud Bridge (`docker/http_bridge.py`, Cloudflare Tunnel, etc.) enters the same Level 2 `Room` screen in read-only Direct Bridge Guest Mode; tapping `Ready` long-polls `GET /api/launch` over POSIX HTTP or `URLSession` HTTPS, launches the match, posts `POST /api/done/<job_id>`, and returns automatically to Level 2.
3. **Automatic Game MIX Map Extraction & Deterministic `spawner.xdp` Construction**:
   - Official multiplayer maps and pure-English titles are extracted automatically from `Documents/RA2/` Westwood MIX archives (`RA2MixArchive.c/.h` RSA-40 + Blowfish ECB + Westwood CRC32: `langmd.mix -> missionsmd.pkt` -> 161 YR maps in `multimd.mix`; `ra2.mix -> local.mix -> missions.pkt` -> 127 Classic RA2 maps in `multi.mix`), alongside any custom `.map`/`.yrm` files in `Documents/RA2/`.
   - YR 1.001 `spawner.xdp` (`743,207 B`, `SHA-256 = 9969415aa8c3a08c75ab1bd175069f9492e81e184f6d06d42b6d5c12e8f05705`) is deterministically assembled at launch from `ra2md.mix -> localmd.mix -> rulesmd.ini` (`742,958 B`) via the 28-section YR 1.001 patch table (with optional user override via `Documents/RA2/spawner.xdp`; `Ra2Mode=True` uses `Documents/RA2/spawner2.xdp` directly in the engine).
4. **Cross-Platform Interoperability**:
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

### 3.7 `GET /api/room/map-preview` (Optional Guest fallback preview for custom / non-local maps)

When a Guest cannot resolve `settings.map_name` from its own local MIX catalog (e.g., Host selected a custom `.map` / `.yrm` or `mp.dat`), the Guest may call `GET /api/room/map-preview` (optional query `?map=<map_name>`).
Returns `200 OK` JSON (respecting Bearer token auth when configured):
```json
{
  "ok": true,
  "map_name": "custom_2p.yrm",
  "preview_ini": "[Header]\r\n...\r\n[Waypoints]\r\n...\r\n[Preview]\r\nSize=0,0,116,59\r\n[PreviewPack]\r\n1=...\r\n"
}
```
 containing only the lightweight INI sections needed to decode the map preview (`[Header]`, `[Basic]`, `[Waypoints]`, `[Preview]`, `[PreviewPack]`), or `404` `{"ok": false, "error": "preview_unavailable"}` if the active map has no embedded preview.

---

## 4. `spawn.ini` Parity Requirements (Swift `RA2SpawnIniBuilder` == Python `build_room_spawn_inis`)

1. **Unique Human `Color` (`0..7`) & Global Deterministic `Multi1..Multi{total}` Ordering**:
   - In `gamemd-spawn.exe`, `Assign_Houses` (`0x00687f10`) does **not** create human `Houses[]` in `[Settings], [Other1..]` order; instead it iterates `Session.Players` and picks human players strictly by **ascending `Color` (`0 < 1 < ... < 7`)**, keeping `[Settings]` first on ties (which would invert `Multi1/Multi2` across peers and cause immediate frame-0 OOS), and then appends AI `Houses[]` from `[HouseCountries] Multi1..Multi8`.
   - **Unique Human Colors**: All human players MUST have distinct `Color` values in `0..7`. If a room contains unset or duplicate human colors, deduplicate deterministically in room slot order (`0..7` lowest unused color, preferring colors not used by AIs, falling back to any color unused by earlier humans) and emit the resolved `Color=` identically in `[Settings]` and `[Other1..{n_humans-1}]`.
   - **Global `ordered_houses` (`Multi1..Multi{n_humans + n_ais}`, `0`-based house index `0..total-1`)**:
     - `ordered_humans` = all human players sorted strictly by resolved **`Color` ascending (`0 < 1 < ... < 7`)**;
     - `ordered_ais` = all AI players in exact room slot order;
     - `ordered_houses = ordered_humans + ordered_ais` (perspective-independent: every human client in the match MUST produce 100% byte-identical `[HouseHandicaps]`, `[HouseCountries]`, `[HouseColors]`, `[MultiX_Alliances]`, and `[SpawnLocations]` sections).
2. **Per-human perspective (`[Settings]`, `[Other1..N]`, `[Tunnel]`) & shared house sections**:
   - `[Settings]`: `Name=<sanitized ASCII [A-Za-z0-9_-]{1,16}>`, `Scenario=mp.dat`, `PlayerCount=<n_humans>`, `Side=<me.side>`, `IsSpectator=<True|False>`, `Color=<me.resolved_color>`, `AIPlayers=<n_ais>`, `Seed=<shared_seed>`, `GameID=<shared_game_id>`, `Credits=<credits>`, `UnitCount=<unit_count>`, `GameSpeed=<game_speed>`, `Port=<28581 + human_slot_order>`, `Protocol=1`, `sss=True`, `ss=True`, plus boolean settings:
     - `True`/`False` keys: `Ra2Mode`, `ShortGame`, `Crates`, `BuildOffAlly`, `Superweapons`, `MCVRedeploy`, `MultiEngineer`, `BridgeDestroy`, `AlliesAllowed`, `DisableChat`
     - `Yes`/`No` keys: `Bases`, `FogOfWar`, `AttackNeutralUnits` (and fixed `SidebarHack=Yes`).
   - `[Other1]..[Other{n_humans-1}]`: all other human players (`Name`, `Side`, `IsSpectator`, `Color=<peer.resolved_color>`, `Ip=<peer_lan_ip>` when `network_mode == "direct"` or `Ip=0.0.0.0` when `network_mode == "tunnel"`, `Port=<peer_port>`).
   - `[HouseHandicaps]`, `[HouseCountries]`, `[HouseColors]`: keys `Multi{n_humans + 1 + aidx}` for AI slots in `ordered_ais`.
   - `[Multi{hidx + 1}_Alliances]`: for each non-spectator house in `ordered_houses` with `team > 0`, `HouseAllyOne..HouseAllySeven` set to `0`-based indices (`0..total-1`) in `ordered_houses` sharing that `team`.
   - `[SpawnLocations]`:
     - Explicit fixed spawn position (`0`-based waypoint `"0".."7"` for UI Position `1..8`, validated so no two active non-spectator slots share the same explicit start position): emit `Multi{hidx + 1}=<0..7>` using `ordered_houses` index `hidx`.
     - Random / unassigned spawn position (`""`, `None`, `-1`, `-2`, `"random"`) or spectator: **omit** the `Multi{hidx + 1}` key completely (and omit the entire `[SpawnLocations]` section if all houses are random) so `CCINIClass::GetInt("SpawnLocations", "Multi%d", default=-2)` (`0x00b7eb70 -> 0x005276d0`) returns `-2` (`0xfffffffe`) and assigns waypoints deterministically from `Seed`. **NEVER** emit an empty value `MultiX=` (`atoi("") -> 0`, forcing waypoint `0` / Position 1 overlap!) and **NEVER** emit `MultiX=-1` (out-of-bounds `waypoints[-1]` in `0x005d6c12`).
   - `[Tunnel]` (emitted when `n_humans >= 2 && network_mode == "tunnel"`):
     - `Ip=<big-endian decimal uint32>` when target client `platform == "win"` / `"windows"` (for `Binkw64.dll`), otherwise dotted IPv4 `a.b.c.d`.
     - `Port=<udp_relay_port>`.
   - Line endings: `\r\n` (`CRLF`).
