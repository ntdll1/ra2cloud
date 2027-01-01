# iPadOS Native HTPlatform Lobby UI Design Specification

- **Target Branch**: `feat/ipad-htplatform-lobby` (UI implementation branch: `wip/ui-htplatform-design`)
- **Wire & Service Contract**: `docs/htplatform-lobby-protocol.md` Chapter 5 (`RA2HTPlatformLobbyService`)
- **UI Framework**: Pure iPadOS UIKit (`UITableViewController(style: .grouped)`, `UINavigationController`, `UISearchController`, `UISegmentedControl`, `UISwitch`, `UIMenu`, `UIAlertController`)

---

## 1. Design Principles & Guardrails

1. **100% Pure-English Presentation**:
   - Zero CJK or fullwidth characters anywhere under `targets/ipad/app/Sources/**`.
   - Any GB18030/GB2312 strings arriving from the HTPlatform wire layer are transcoded to UTF-8 inside the protocol adapter before reaching UIKit; all static labels, section headers, footers, badges, placeholders, and error alerts are concise, idiomatic English.
2. **Authentic Light-Mode Native iPadOS System Style**:
   - Every navigation controller and view controller enforces `overrideUserInterfaceStyle = .light` with standard `UINavigationBar` and `.systemGroupedBackground`.
   - All lists use standard `UITableView(style: .grouped)` with system `UIListContentConfiguration` or flat Auto Layout table cells separated strictly by native hairline dividers (`UIColor.separator`).
   - **Zero** dark custom themes, **zero** nested card containers with custom layer corner radii or border widths, and **zero** colorful solid pill buttons.
3. **Two-Protocol Simplification (`RA2Cloud Bridge` + `HTPlatform` Only)**:
   - `RA2LobbyAdapterRegistry` removes all five legacy `Coming Soon` placeholders (`cncnet`, `hongtu`, `lanbowan`, `battlenet`, `ipx_udp`).
   - Only two active, production-ready protocols appear in the Hall `Protocol` pull-down menu:
     1. `RA2Cloud Bridge` (`id: "bridge"`) — LAN discovery, embedded iPad host relay, Windows PowerShell peers, and HTTP/HTTPS Cloud Bridges.
     2. `HTPlatform` (`id: "htplatform"`) — Stateful TCP online lobby with account authentication, multi-gateway switching, massive high-frequency room directory, friends, private chat, and room invitations.
4. **Unified Level-2 Room & Engine Launch Reuse**:
   - Creating or joining an HTPlatform room pushes the same two-column `RA2RoomViewController` (62% left `PLAYERS (1-8)` + `GAME RULES`, 38% right `MATCH SETTINGS` with top-right minimap preview + `NETWORK & STATUS`) and launches `RA2AOT` via `RA2LobbyLaunchContext`.

---

## 2. Navigation Topology

```mermaid
flowchart LR
    Hall["RA2LANHallViewController<br/>(Protocol: RA2Cloud Bridge | HTPlatform)"]
    Acct["RA2HTAccountViewController<br/>(.formSheet: Sign In / Nickname / Profile)"]
    Srv["RA2HTServerListViewController<br/>(.formSheet: Gateways, Ping & Custom Relay)"]
    Frd["RA2HTFriendsViewController<br/>(.formSheet: Invites & Friends Presence)"]
    Chat["RA2HTChatViewController<br/>(Pushed in Sheet: 1-on-1 Chat & Invite/Join)"]
    Room["RA2RoomViewController<br/>(2-Column 8-Slot Room & Map Preview)"]
    Map["RA2MapPickerViewController<br/>(Searchable 68pt Thumbnail Map List)"]
    Game["RA2MetalView + Tactical HUD<br/>(Active 1024x768 AOT Match)"]

    Hall -->|"Account Row / Auth Required"| Acct
    Hall -->|"Server Gateway Row"| Srv
    Hall -->|"Friends (N) Bar Item / Row"| Frd
    Frd -->|"Select Friend"| Chat
    Hall -->|"Create / Tap Room / Join Room #"| Room
    Frd -->|"Accept Invite / Join Friend Room"| Room
    Room -->|"Invite Bar Item"| Frd
    Room -->|"Tap Preview or Map Row"| Map
    Room -->|"onMatchLaunch"| Game
    Game -->|"reportMatchDone"| Room
```

---

## 3. Screen-by-Screen UX & Interaction Contract

### 3.1 Level 1 — `RA2LANHallViewController` (`HTPlatform Lobby` Mode)

When the user selects `HTPlatform` in the `Protocol` menu:

- **Navigation Bar**:
  - **Title**: `HTPlatform Lobby`
  - **Left Items**:
    - `Refresh` — unfreezes room updates (`setRoomDirectoryFrozen(false)`), triggers `refreshDiscovery()`, and refreshes gateway latency.
    - `Friends` or `Friends (N)` — `N` equals `unreadChatCount + pendingInvites.count`; opens `RA2HTFriendsViewController`.
    - `Missing Assets` (shown in `.systemRed` only if local game assets in `Documents/RA2` are incomplete).
  - **Right Items**:
    - `Create Room` — prompts `Create HTPlatform Room` (`Room Name`, optional `Room Password`); if unauthenticated, opens `RA2HTAccountViewController` first.
    - `Join Room #...` — prompts `Join by Room Number` (`Room Number` keypad + optional `Password`) calling `joinRoomByNumber(_:password:completion:)`.
  - **Integrated Search Bar (`UISearchController`)**:
    - `navigationItem.searchController` with placeholder `"Search room #, room name, or map"`.
    - Typing updates `RA2HTRoomQuery.searchText` immediately against the current snapshot with 0 ms network wait.

- **Grouped Table Sections**:
  1. **`PLATFORM & ACCOUNT`**:
     - `Protocol`: Pull-down `UIMenu` (`RA2Cloud Bridge`, `HTPlatform`).
     - `Account`: Displays live `RA2HTConnectionPhase` (`Not Signed In`, `Connecting...`, `Signing In...`, `Nickname Setup Required`, `Reconnecting (Attempt N)...`, or `<Nickname> (UID <uid>)` with EXP/VIP summary). Tap opens `RA2HTAccountViewController`.
     - `Server Gateway`: Displays active `RA2HTServerNode.displayName` and probed RTT (`24 ms`, `Unreachable`, or `Not Probed`). Tap opens `RA2HTServerListViewController`.
     - `Friends & Invites`: Displays online/total friend summary (`3 Online / 12 Total`) and unread/invite summary (`2 Unread · 1 Invite`). Tap opens `RA2HTFriendsViewController`.
  2. **`PENDING ROOM INVITES`** *(conditionally visible whenever `pendingInvites` is non-empty)*:
     - Lists incoming 1-on-1 invitations (`Invite from <Sender> · Room #<Number>`, subtitle `Map: <Map> · <Mode>`).
     - Tapping opens an action prompt (`Join Room #<Number>`, `Join with Password...`, `Dismiss Invite`, `Cancel`); trailing swipe offers one-gesture `Dismiss`.
  3. **`ROOM FILTERS`**:
     - `Waiting Rooms Only`: `UISwitch` (**default `ON`**) — hides `isStarted == true` matches so joinable rooms remain at the top.
     - `Hide Unsupported Mods`: `UISwitch` (default `OFF`) — hides Ares / GongHui DLL mod rooms unsupported by the iPad YR 1.001 AOT engine.
     - `Game Variant`: `UISegmentedControl` (`All`, `Yuri's Revenge`, `Classic RA2`, `Mods`).
     - `Category`: Pull-down `UIMenu` (`All Categories`, `PvP`, `Co-op / Mission`, `Defense`, `Casual`).
     - `Server Partition`: Pull-down `UIMenu` (`All Partitions` plus discovered `Partition #<roomsvrid>` shards).
  4. **`ONLINE ROOMS`**:
     - Section header reflects live counts and scroll-freeze status without shifting row heights:
       - Live: `ONLINE ROOMS (42 SHOWN · 318 TOTAL)`
       - Frozen during scroll/search: `ONLINE ROOMS (42 SHOWN · PAUSED: 9 UPDATES QUEUED)`
     - Top quick-action row: `Join by Room Number...` (`.systemBlue`).
     - Room rows (`RA2HTRoomTableCell`):
       - Title: `#<displayRoomNumber>  <roomName>` + plain-text status tags (`(Locked)`, `[1.006]`, `[Unsupported Mod]`).
       - Subtitle: `Map: <mapName> · <Variant> · <Category> · Partition #<shardId>`.
       - Right detail (monospaced digits): `<currentPlayers>/<maxPlayers> · Waiting` (or `In Game`).
     - Row selection rules:
       - If `room.variant == .unsupportedMod`: presents an English `UIAlertController` explaining that Ares / GongHui DLL mods are unsupported on iPadOS.
       - If `room.isPasswordProtected`: presents a password `UIAlertController` and invokes `joinRoomByNumber`.
       - Otherwise invokes `joinRoomByNumber(room.displayRoomNumber, password: nil)`.

---

### 3.2 Anti-Jitter & Scroll-Freeze Lifecycle for Massive Room Streams

HTPlatform room shards broadcast rapid room turnover (`mtype = 304`). To prevent chaotic row jumping or missed taps on iPadOS:

1. **Adapter-Side Coalescing & Deterministic Sort**:
   - The service coalesces shard updates at `>= 500 ms` intervals and orders rooms deterministically (`!isStarted` first, then stable room sequence / `displayRoomNumber`), never reordering rows when `currentPlayers` changes from `3/8` to `4/8`.
2. **UIKit Scroll & Search Freeze Gate (`RA2HTPlatformScrollFreezeController`)**:
   - `scrollViewWillBeginDragging` and `searchBarTextDidBeginEditing` engage `setRoomDirectoryFrozen(true)`.
   - While dragging or decelerating (`isDragging || isDecelerating`), any snapshot arriving on the main queue is held in a deferred slot; row count and row positions never mutate mid-scroll.
   - While editing search text (not actively dragging), local `updateRoomQuery` results render immediately against the frozen base snapshot so search filtering stays instant (0 ms lag) without background network insertions.
   - `scrollViewDidEndDragging(_, willDecelerate: false)` and `scrollViewDidEndDecelerating` release the scroll lock; once both scroll and search locks clear, `setRoomDirectoryFrozen(false)` flushes buffered updates.
3. **In-Place Cell Reconfiguration vs Structural Reload**:
   - When the ordered list of composite room IDs (`"\(shardId):\(internalRoomId)"`) is unchanged between consecutive snapshots, `RA2LANHallViewController` updates visible `RA2HTRoomTableCell` instances in place without calling `reloadSections`, preserving exact `contentOffset` and touch tracking.

---

### 3.3 `RA2HTAccountViewController` (Authentication, Initial Nickname & Profile)

Presented in a `.formSheet` light `UINavigationController`:

- **Unauthenticated State**:
  - Grouped fields: `Username`, `Password` (secure), `Verification Code` (optional for `need_verify`), and `Remember in Keychain` (`UISwitch`).
  - `Sign In` row invokes `login(with:completion:)`. Errors surface via `UIAlertController`.
  - Passwords and tokens are never written to `UserDefaults`; `rememberInKeychain` delegates persistence strictly to the adapter's Keychain store.
- **First-Login Nickname Setup State (`.nicknameSetupRequired`)**:
  - Automatically displayed when `g2c_LoginReturn.nick` is empty (`extra == 2`).
  - Validates non-empty, whitespace-free nickname locally, then calls `submitInitialNickname(_:completion:)`.
- **Authenticated Profile State (`.authenticated`)**:
  - Displays `Nickname`, `Platform UID`, `Experience`, `Membership` (Standard / VIP / SVIP expiry), `Chat Status` (Normal / Muted), any `Conduct Notice` (`warningBanner`), and a destructive `Sign Out` row (`logout(completion:)`).

---

### 3.4 `RA2HTServerListViewController` (Multi-Server Latency & Custom Relay)

Presented in a `.formSheet` light `UINavigationController`:

- **`Probe Latency`** bar button triggers `probeServerLatencies()`.
- **`GATEWAY SERVERS`** section lists official and custom `RA2HTServerNode` items with `host:port` subtitle, latency detail (`26 ms`, `Unreachable`, `Not Probed`), and `.checkmark` on `activeServerId`.
- Selecting another server checks `!isInRoom` (prompting the user to leave their active room first if currently seated in a room), then calls `switchServer(serverId:completion:)`.
- **`CUSTOM PROXY OR RELAY`** section offers `Add or Update Custom Gateway...` (`Display Name`, `Host`, `Port`, defaulting to `17411`) via `upsertCustomServer(_:)`.

---

### 3.5 `RA2HTFriendsViewController` & `RA2HTChatViewController` (Social, Unread 1-on-1 Chat & Room Invites)

Accessible from **both** `HTPlatform Lobby` and inside `RA2RoomViewController` (`Invite` bar button):

1. **`RA2HTFriendsViewController`**:
   - `Add Friend...` top-right bar button prompts nickname -> `sendFriendRequest(nickname:completion:)`.
   - **`PENDING ROOM INVITES`** section (when non-empty): tap to `Accept & Join`, `Accept with Password...`, or `Dismiss`.
   - **`ONLINE FRIENDS`** (`In Lobby`, `In Room #<id>`, `In Game`, `Away`) sorted above **`OFFLINE FRIENDS`** (`Offline · Last online ...`).
   - Displays unread private message counter (`N Unread` in `.systemBlue`).
   - Trailing swipe actions & detail actions provide one-tap `Invite` (when local player is in a waiting room and friend is `In Lobby`), `Join Room` (when friend is `In Room #<id>`), and `Remove` (`deleteFriend`).
2. **`RA2HTChatViewController`**:
   - Top `FRIEND ACTIONS` grouped section offers quick contextual actions (`Invite <Friend> to Current Room` or `Join <Friend>'s Room (#<id>)`).
   - `MESSAGES` grouped section renders chronological 1-on-1 messages using flat system grouped cells (`Sender · HH:mm` header + multi-line message text; zero rounded chat bubbles).
   - Bottom compose bar (`UITextField` + `Send` system button separated by a `1px` `UIColor.separator` line) pins cleanly to `view.keyboardLayoutGuide.topAnchor`.
   - Automatically calls `markChatThreadRead(friendUid:)` on appear and upon incoming messages while visible, immediately decrementing the Hall/Room unread badge.

---

### 3.6 Level 2 — `RA2RoomViewController` HTPlatform Enhancements

- Retains the 62% / 38% split light grouped table layout and real-time top-right minimap preview (`RA2RoomMapPreviewTableCell`).
- When `adapter` conforms to `RA2HTPlatformLobbyService`:
  - Navigation bar right items expose `Start Match` / `Ready`, `Invite` (or `Invite (N)` when unread messages/invites exist), and `Copy Room #`.
  - Unready human guests in an HTPlatform waiting room can edit their own slot's `Country`, `Color`, `Starting Position`, and `Team` pull-down menus, while host-only controls (adding/removing AI, map picker, match rules) remain locked to the host.
  - `NETWORK & STATUS` displays `HTPlatform UDP Relay` and `Room #<roomId>`, omitting the LAN-only Windows PowerShell join command row.
