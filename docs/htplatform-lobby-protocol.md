# HTPlatform Native Lobby Protocol & iPad Frontend Boundary Specification

- **Status**: v2.1 (Live-verified against `HTEsport.Client` `1.1.1.0` (`clientver = "50"`) NativeAOT disassembly (`SendFriendRoomInvite` `mtype = 108, key = 7` @ `0x50cfc8..0x50d0a5`, `_308FriendInfo` `MSGType = 6` @ `0x52c9cc -> 0x52ca77 -> 0x52f3e4`, `FriendControl.AddInvite` `<mapName><isPublic><isStarted>` parser @ `0x50d918..0x50da50`, `OnInviteItemClick` passwordless `SendJoinRoom` @ `0x50dcbc..0x50dd66 -> 0x521c5c`, `SendCreateRoom` public vs private password room flags @ `0x50e860..0x50ea38`, `Button_StartOrReady` @ `0x51b7e0..0x51b913`, all 15 `SendRoomChangeParam` call sites @ `0x517ac1..0x562f86`, `UpdateSinglePlayerSlot` @ `0x51facc..0x520450`, `_302RoomInfo` @ `0x52a940 -> 0x51d008..0x51d2a4`, complete `_303RoomEvent` jump table @ `0x52aa50` / `0x0230abe8` `eventid = 1..29`, `HPSocket` TCP wrapper @ `0x4fdb80..0x4fe800`, `OnClose` 3-attempt jittered `key = 21` session re-bind @ `0x513598..0x5137e3` & `0x5618cc`, `_306UpdateDataRecv` @ `0x52c26c`, `AutoUpdater.UpdateFunc` @ `0x563d80..0x5644d0`, `RA2MapDownloader` @ `0x5622ac..0x562930`, `MakeMap` @ `0x526f4c..0x528f03`, `CopySpawner` @ `0x5283d0..0x528410`, `MakeSpawn` @ `0x528f04..0x529ee4`, `IniFile` @ `0x5ed740..0x5eecc0`), `gamemd-spawn.exe` (`[Settings]` parser @ `0x00b7cf5e..0x00b7d547`, `Protocol` `[0x00bb3340]` frame-sync mode switch @ `0x00b7d353..0x00b7e695`, `SPAWNER.XDP` Tunnel XOR key @ `0x00b7bb56` vs `Ra2Mode=Yes` `SPAWNER2.XDP` rules loader @ `0x00b7b250`) + native `Binkw64.dll` / `HTEsport.dll` Wine 10.0 live memory & `[Tunnel]` verification, and live HTPlatform gateway `svr.htplat.com:17411` / `39.107.112.123:17411` & CDNs, enforcing a **100% pure-code `.ipa` boundary (`0` bundled `RA2Assets/`)** alongside v2.1 passwordless friend room invites (`MSGType = 6` `remark` + plaintext `chatdata`), public vs private password-protected room `isPublic` routing, Guest Cancel Ready (`key = 35, valint2 = 0`), signed-`Int16` virtual tunnel port normalization, TCP `SO_KEEPALIVE` + `key = 21` auto-reconnect, and full `MakeSpawn` `[Settings]` crossplay parity)
- **Target Integration Branch**: `feat/ipad-htplatform-lobby`
- **Module Ownership**:
  - **Protocol & Transport Layer (`ra2-lobby`)**: `HPSocket` TCP framing, Protobuf `NetBag` codec, UTF-8 wire codec (with GB18030 decode fallback), auth/reconnect state machine, multi-server probing, background massive-room coalescing store, SHA-1/`.ra2mp` map sync, `spawn.ini` synthesis, and CnCNet/RA2OL UDP tunnel relay adaptation.
  - **Native iPadOS UIKit Layer (`ra2-ui`)**: Pure-English, light-mode system UIKit views (`RA2Cloud Bridge` + `HTPlatform` protocol selector, account login/QR sheet, server switcher, anti-jitter room directory browser with freeze-on-scroll & room-number direct join, friend drawer, private chat, and room invite interaction).
  - **Host Runtime & Engine (`ra2-hal` / `ra2-aot`)**: `RA2AOT` engine launch (`spawn.ini`, `mp.dat`, `spawner.xdp` / `spawner2.xdp`) and post-match `stats.dmp` lifecycle.
- **Security & Sanitization Notice**: Zero real user credentials, passwords, session tokens, or private keys appear in this specification. All examples use sanitized placeholders (`<USERNAME>`, `<PASSWORD>`, `<REDACTED_TOKEN>`, `<WECHAT_QR_TICKET>`).

---

## 0. Transport Architecture & `NetBag` Wire Envelope

### 0.1 TCP Framing (`HPSocket` `TcpPackClient`)

Unlike `RA2Cloud Bridge` (which uses stateless HTTP/HTTPS REST + long-polling), native HTPlatform (`HTEsport.Client` `1.1.1.0`) maintains a single stateful duplex TCP connection to the lobby gateway using **HP-Socket `CTcpPackClient`** (`HPSocket4C.dll`):

- **Primary Lobby Gateway**: `svr.htplat.com:17411` (`0x4403`)
- **Packet Header Format**: **4-byte Little-Endian `uint32` Pack Header** immediately followed by the raw serialized `NetBag` (client-to-server) or `NetBagReturn` (server-to-client) Protobuf payload.
  - `HTEsport.Client` invokes `Create_HP_TcpPackClient` without overriding `PackHeaderFlag` or `MaxPackSize`, retaining HP-Socket's compiled-in defaults verified in `CTcpPackClientT::CTcpPackClientT`:
    - `PackHeaderFlag = 0x0000` (top 10 bits `[31:22]` are `0`)
    - `PACK_LENGTH_MASK = 0x003FFFFF` (low 22 bits `[21:0]` carry exact payload byte length)
    - `MaxPackSize = 0x00040000` (**262,144 bytes / 256 KiB** maximum single frame)
  - Consequently, on the raw TCP stream, every frame is simply:
    ```text
    +-------------------------------+------------------------------------------+
    | uint32_le payload_byte_length | protobuf_bytes[payload_byte_length]      |
    | (0 < len <= 262144, top10=0)  | (NetBag for C->S, NetBagReturn for S->C) |
    +-------------------------------+------------------------------------------+
    ```
- **Transport Encryption / Compression**: None on the outer TCP stream (raw Protobuf binary wire format over TCP `17411`, which is also why `docker/fwd_proxy.py` forwards `svr.htplat.com:17411` as a transparent TCP stream).

### 0.2 Character Encoding Convention (`NetBag` Wire UTF-8 vs Local Disk INI GB2312)

Although HTPlatform's `.proto` schema declares most human-readable text fields (`username`, `roomname`, `nick`, `mapname`, `restext`, `returntext`, `chatdata`, `remark`, `valstr`, `valstr2`, `announce`, `eventtext`) as Protobuf **`bytes`** rather than `string`, exhaustive NativeAOT disassembly of `HTEsport.Client.exe` (`0x500000..0x570000`) and live server captures confirm that **100% of network `NetBag` / `NetBagReturn` text fields use UTF-8**:

- **Static `Encoding.UTF8` Singleton (`ds:0x28de1fc` -> `0xeb4dfb` / `0x89604c`, `UTF8EncodingSealed`)**:
  - Shared with `Google.Protobuf`'s own `ComputeStringSize` (`0x4d7790`), `WriteRawString` (`0x4dbd57`), and `ReadString` (`0x4dbde7`).
  - **Outgoing `ByteString.CopyFrom(string, Encoding)` (`0x4d7128`)**: **29 / 29 (`100%`)** call sites across `HTEsport.Client.exe` pass `ds:0x28de1fc` (`Encoding.UTF8`, i.e. `ByteString.CopyFromUtf8`), including `DoLogin` (`0x521625` `username`, `0x52164c` `password`, `0x52168e` `machinecode`, `0x50ee0e` `verifycode`), `CreateRoom` (`0x50e997` / `0x50e9c7`) & room-name check (`0x50e760` `mtype=106, key=17`), `SetNick` (`0x50efac` `mtype=106, key=1`) & nickname check (`0x50ed7a` `mtype=110, key=1`), `JoinRoom` (`0x521ce6`), `Reconnect` (`0x513778` `key=21`), in-room map/chat/announce (`0x52fd1e` / `0x52fdc6` / `0x54c487` / `0x55bcc7`), hall chat/invite (`0x53faf3`), and friend add/chat/remark/invite (`0x52f5f9` / `0x52f731` / `0x52f906` / `0x52f9b6`). **`0 / 29`** pass `GB2312`.
  - **Incoming `ByteString.ToString(Encoding)` (`0x4d7168`)**: **81 / 81 (`100%`)** call sites across `HTEsport.Client.exe` pass `ds:0x28de1fc` (`Encoding.UTF8`, i.e. `ByteString.ToStringUtf8`), including `_301LoginReturn` (`0x52a854..0x52a85f` `restext`, `nick`, `token`, `inRoomWarningReason` — matching live `svr.htplat.com:17411` emitting 12-byte UTF-8 `"密码错误"` `E5 AF 86 E7 A0 81 E9 94 99 E8 AF AF`), `_304RoomList` (`0x521042..0x521128`), `_302RoomInfo` (`0x517f91` / `0x51d560`), `_303RoomEvent` (`0x51f339`), `_305GameStart` (`0x528fff..0x52901f`), `_307GenericReturn` (`0x52b2eb`), and `_308FriendInfo` (`0x50e177..0x50e195`, `0x52f587..0x52f592`). **`0 / 81`** pass `GB2312`.
  - **Encoding of `string` fields** (`g2c_DynamicData` fields `1, 4, 5, 9` and `google.protobuf.Any.type_url`): **UTF-8**.
- **Where `GB2312` (`0x298b3e0`) Is Actually Used in `HTEsport.Client.exe` (Local Disk / Registry Only)**:
  - All 14 inline `Encoding.GetEncoding("GB2312")` sites (28 fast/slow string references) are strictly local Windows I/O — `0x515348..0x5153c3` (`HKLM\SOFTWARE\HTESport\SKU` `REG_BINARY`), `0x520d2e` / `0x524aee` / `0x524d0a` (local `nmap.ini` reader), `0x52744e..0x528f38` (`RA2SpawnLoader` reading/writing local `\spawn.ini`, `\mp.dat`, `\2.txt`, `\4.txt`, `\6.txt` for the Win32 `gamemd-spawn.exe` engine), and `0x52cf5a` (local `StreamWriter`). None touch `NetBag` packets or password MD5.
- **iPad Adapter Requirement**:
  - **Outgoing**: Encode all `NetBag` and inner Protobuf `bytes` text fields using **`UTF-8`**.
  - **Incoming**: Decode `bytes` text fields by **strictly validating `.utf8` first** (`String(bytes: data, encoding: .utf8)`), falling back to `CFStringEncodings.GB_18030_2000` **only** when `data` is not valid UTF-8. (Decoding `GB18030` first is forbidden because multi-byte UTF-8 CJK sequences such as 12-byte `"密码错误"` happen to form valid 2-byte GB18030 pairs and get corrupted into mojibake `"瀵嗙爜閿欒"`!)

### 0.3 Reconstructed Wire Envelope (`NetBag.proto` & `Update.proto`)

Extracted verbatim from the embedded `Google.Protobuf` `FileDescriptorProto` metadata inside `HTEsport.Client`:

```protobuf
syntax = "proto3";
import "google/protobuf/any.proto";

// Client -> Server outer envelope
message NetBag {
  int32 mtype = 1;                // Client opcode (100..110)
  int32 uid = 2;                  // Authenticated user ID (0 before login)
  bytes token = 3;                // Session token bytes (empty before login)
  int64 timestamp = 4;            // Client Unix timestamp in seconds (UTC)
  google.protobuf.Any data = 5;   // Packed inner message ("type.googleapis.com/<MessageName>")
  int32 crc = 6;                  // Always 0 in MyClient.Send (omitted on wire in proto3)
  bytes clientver = 7;            // Integer protocol version string in UTF-8/ASCII: "50" (NOT "1.1.1.0"!)
}

// Server -> Client outer envelope
message NetBagReturn {
  int32 mtype = 1;                // Server push/response opcode (301..315)
  google.protobuf.Any data = 2;   // Packed inner g2c_* / r2g_* / UpdateData message (used by mtype != 304)
  bytes databytes = 3;            // Exclusively for mtype = 304: RFC 1950 zlib-compressed r2g_roomlist bytes!
  int32 extra = 4;                // Auxiliary status / sub-code (-1, 0, 2, etc.)
}

// Server -> Client unsolicited connect greeting & mtype = 306 payload (Update.proto)
message UpdateData {
  message FileInfo {
    bytes Path = 1;               // Relative asset path under AppDir (e.g. "\\RA2\\INI2\\PickBox.ini")
    uint32 CRC = 2;               // Standard IEEE CRC-32 (poly 0xedb88320, init 0xffffffff @ 0x52d2b8)
    bytes Down = 3;               // Relative .7z archive path under DownloadURL (e.g. "30/PickBox50.7z")
    bool IfExistThenUpdate = 4;   // false = mandatory file; true = update only if already present locally
  }
  int32 Version = 1;              // Authoritative integer protocol version (live = 50 -> NetBag.clientver = "50")
  bytes VerText = 2;              // Update channel / flag bytes (live = "1")
  bytes DownloadURL = 3;          // Client patch CDN base URL (live = "http://update.htplat.com/")
  bytes MapURL = 4;               // Custom/official map CDN base URL (live = "https://mapdown.htplat.com/")
  repeated UpdateData.FileInfo Files = 5; // Incremental patch manifest entries
  bytes MainexeDown = 6;          // Full client executable archive path (live = "50/HTEsport.Client17.7z")
}
```

- **CRITICAL LIVE WIRE RULE — `NetBag.clientver` Is an Integer String (`"50"`), Never `"1.1.1.0"`**:
  - Verified in `.cctor` (`0x5154e2`) and `MyClient.Send` (`0x52a268..0x52a2c2`): `[0x2a69118]` holds `int32` `0x32` (`50`), which `MyClient.Send` formats via `Int32.ToString()` into `NetBag.clientver = "50"` (while `"1.1.1.0"` at `[edi+0x34]` is strictly a UI display label). Sending dotted `"1.1.1.0"` causes the live server to reject login (`loginres = 0`). If an incoming `mtype = 306` `UpdateData` frame carries `Version > 0`, update the active protocol version integer dynamically.
- **CRITICAL LIVE WIRE RULE — `mtype = 304` (`_304RoomList`) Uses RFC 1950 Zlib in `NetBagReturn.databytes` (Field 3)**:
  - Verified in `NetClient_OnReceive` (`0x56194d..0x561a20`) and `DecompressHelper` (`0x522c98..0x522d4f`) and confirmed against the live gateway (`0x78 0x9C` header, e.g. `621 B -> 856 B`):
    - When `NetBagReturn.mtype == 304`, `NetBagReturn.data` (field 2 `Any`) is **empty** (`0` bytes) and `NetBagReturn.databytes` (field 3) holds the serialized `r2g_roomlist` message compressed with **RFC 1950 zlib** (`0x78 0x9C` / `0x78 0xDA` / `0x78 0x01` / `0x78 0x5E` 2-byte zlib header + raw RFC 1951 DEFLATE stream + 4-byte Adler-32 trailer).
    - If `databytes` does not begin with a valid zlib header, parse `databytes` directly as uncompressed `r2g_roomlist` (and fall back to `NetBagReturn.data` `Any` only when `databytes` is empty).
    - **iPadOS / Apple Compression Note**: Apple's `NSData.decompressed(using: .zlib)` / `COMPRESSION_ZLIB` expects **raw RFC 1951 DEFLATE** without the 2-byte RFC 1950 zlib header (or 6-byte header if `FDICT` bit `0x20` is set in byte 1) and without the trailing 4-byte Adler-32 checksum. The Swift codec MUST strip those wrapper bytes before inflating.

### 0.4 Master Opcode Directory (`mtype`)

#### Client-to-Server (`NetBag.mtype`: `100..110`)

| `mtype` (Dec / Hex) | Inner `Any` Message Type | Primary Domain & Purpose |
| --- | --- | --- |
| `100` (`0x64`) | `c2g_Login` | Account login (username/password or QR-derived credentials) |
| `101` (`0x65`) | `c2g_CreateRoom` | Create a new 8-slot public or password-protected room |
| `102` (`0x66`) | `c2g_ChangeParam` | **In-Room Mutations** (side, color, start pos, team, AI, kick, close slot, rules, map, ready, start, room chat) |
| `103` (`0x67`) | `c2g_JoinRoom` | Join an existing room by `roomID` (with optional password & ping `delay`) |
| `104` (`0x68`) | `c2g_NotifyMessage` | **Room Exit Notification** (`datatype = 1` quit/disband current room @ `0x52fe34`; do NOT send `datatype = 1` in hall) |
| `105` (`0x69`) | `c2g_StatusChanged` | **Presence Sync** (`0=InLobby`, `1=InRoom`, `2=InGame`, `3=Away`, `4=Offline`) |
| `106` (`0x6A`) | `c2g_ChangeParam` | **Global Lobby & Session Ops** (set nickname `key=1`, hall chat `key=15`, hall room-invite broadcast `key=16`, room-name compliance check `key=17`, **reconnect re-bind `key=21`**, **graceful logout `key=22`**, Ares test flag `key=23`) |
| `107` (`0x6B`) | `c2g_ChangeParam` | **Map Center & Match Records** (star/unstar map, query custom map metadata, match record queries) |
| `108` (`0x6C`) | `c2g_ChangeParam` | **Friends, Private Chat & 1-on-1 Invites** (friend room invite, add friend `key=2`, private chat `key=3`, delete friend `key=4`, set remark `key=5`, accept friend `key=6`, blacklist `key=8/9`) |
| `109` (`0x6D`) | `c2g_ChangeParam` | **Profile, Mail & VIP** (fetch profile/backpack/mail, equip avatar/badge) |
| `110` (`0x6E`) | `c2g_ChangeParam` | **Pre-Login / Bootstrap** (check nickname availability `key=1`, check client update `UpdateData`) |

#### Server-to-Client (`NetBagReturn.mtype`: `301..315`)

| `mtype` (Dec / Hex) | Handler in Client | Inner `Any` Message Type | Description |
| --- | --- | --- | --- |
| `301` (`0x12D`) | `_301LoginReturn` | `g2c_LoginReturn` | Login result, `uid`, session `token`, profile summary, mute/ban status, `DynamicData` |
| `302` (`0x12E`) | `_302RoomInfo` | `r2g_roominfo` | Authoritative 8-slot room snapshot (full init or incremental slot/setting sync) |
| `303` (`0x12F`) | `_303RoomEvent` | `r2g_roomevent` | Asynchronous room events (chat, join/leave/kick notices, disband countdown, start errors) |
| `304` (`0x130`) | `_304RoomList` | `r2g_roomlist` | Massive lobby room list snapshot/shard push (`rooms`, `roomsvrid`, `dtime`) |
| `305` (`0x131`) | `_305GameStart` | `r2g_gameStart` | Match launch command carrying RNG `Seed`, `Tunnel` IP/port, `params`, and final `Players` |
| `306` (`0x132`) | `_306UpdateDataRecv` | `UpdateData` | Client/resource auto-updater manifest (`Version`, `DownloadURL`, `MapURL`, `Files`) |
| `307` (`0x133`) | `_307GenericReturn` | `g2c_genericreturn_class` | Generic RPC response (create-room result, nickname check, compliance check, idle/kick errors) |
| `308` (`0x134`) | `_308FriendInfo` | `g2c_FriendLists` | Friend list snapshot, online presence deltas, 1-on-1 private chat pushes, and room invites |
| `309` (`0x135`) | `_309MailInfo` | `g2c_MailLists` | System notifications & user mail list |
| `310` (`0x136`) | `_310BlackListReturn` | `g2c_BlackLists` | Blocked user list (`BlackUsers`, `MSGType`) |
| `311` (`0x137`) | `_311MapReturn` | `g2c_MapData` | Map catalog / custom starred map list (`MapLists`: `mapName`, `mapFile`, `rid`) |
| `312` (`0x138`) | `_312GameRecord` | `g2c_GameRecord` | Recent match history records (`Records`, `counts`) |
| `313` (`0x139`) | `_313MyInfoReturn` | `g2c_MyInfo` | User profile details, VIP expiry, EXP, unlocked avatars (`HeadImgLists`) & titles |
| `314` (`0x13A`) | `_314BagsReturn` | *(backpack payload)* | User inventory / items response |
| `315` (`0x13B`) | `_315DynamicInfo` | `g2c_DynamicData` | Live dynamic config update (CDN URLs, voice config, feature flags, `JSON` payload) |

---

## 1. Account Login, Authentication & Session Keepalive

### 1.1 Pre-Login Bootstrap, Unsolicited `mtype = 306` Connect Greeting & Dynamic Auto-Updater (`_306UpdateDataRecv`)

1. Client establishes TCP connection to `svr.htplat.com:17411` (or direct gateway `39.107.112.123:17411`).
2. **Unsolicited Server Greeting (`mtype = 306` `UpdateData`)**: Immediately upon TCP `accept()`, before any login frame is sent, the live server pushes `NetBagReturn(mtype = 306)` carrying `Any("type.googleapis.com/UpdateData", ...)` (`Version = 50`, `VerText = "1"`, `DownloadURL = "http://update.htplat.com/"`, `MapURL = "https://mapdown.htplat.com/"`, `Files[0..15]`, `MainexeDown = "50/HTEsport.Client17.7z"`).
3. No pre-login HTTP request or `mtype = 110` packet is required before sending `mtype = 100` (`c2g_Login`). If `UpdateData.Version > 0` arrives before login, the client updates its active protocol version integer to `String(UpdateData.Version)` (default `"50"`) for `NetBag.clientver`, `c2g_CreateRoom.HostVer`, and `c2g_JoinRoom.myVer`.

#### 1.1.1 Native `_306UpdateDataRecv` (`0x52c26c`) & `AutoUpdater.UpdateFunc` (`0x563d80..0x5644d0`) Specification & Pure-Code `.ipa` Dynamic Sync Contract

Verified instruction-by-instruction in `_306UpdateDataRecv` (`0x52c26c..0x52c342`), `AutoUpdater` (`0x530128`, `0x5301b4`, `0x563d80..0x5644d0`), `CheckUpdateUrl` (`0x5142ac..0x514313`), `CheckMapUrl` (`0x514314..0x5143a6`), `ProbeURL` (`0x514e20..0x515061`), `GetFileCRC32` (`0x52d2b8..0x52d3a2`), and `CopySpawner` (`0x5283d0..0x528410` -> `SevenZipExtractSingleFile` @ `0x52e66c`), and validated live against `39.107.112.123:17411`, `http://update.htplat.com/`, and `http://8.140.28.142:90/`:

1. **Pure-Code `.ipa` Hard Boundary**:
   - The iPadOS `.ipa` (`Payload/RA2iPad.app`) MUST remain **100% pure executable code** — containing **`0` `RA2Assets/` entries** and **`0` `.ini` / `.map` / `.yrm` / `.ra2mp` / `.mix` / `.xdp` / `.7z` game or ruleset files**.
   - Static bundling of `INI2` inside `.ipa` is strictly forbidden: Windows `HTEsport.Client.exe` synchronizes `RA2\INI2\*` dynamically on every startup against `mtype = 306` `UpdateData.Files`, so any server hotfix (e.g. `PickBox50.7z` -> `PickBox51.7z`) would immediately break static `.ipa` `CRC32_IEEE(mp.dat)` parity with Windows PCs.
2. **Post-Login Duplicate Guard (`0x52c2bc..0x52c2d3`)**:
   - `_306UpdateDataRecv` checks `MyClient.UserInfo.Token` (`[0x28dd8ec]->[+0x30]->[+0x8]->[+0x14]`). When `Token != null && Token.Length > 0` (already logged in), it returns early (`jne 0x52c33d`). On unauthenticated pre-login receipt, it spawns `AutoUpdater.UpdateFunc` (`0x563d80`).
3. **Primary / Backup Server Health Probe (`1.txt == "1"`) & Mandatory Per-File Download Failover**:
   - **`ProbeURL(baseUrl, out resolvedUrl, tryToggleScheme = 1)` (`0x514e20..0x515061`)**:
     - Sends `HTTP GET <baseUrl>1.txt` (`0x514eac`) with a `3.0s` (`0x1c9c380` ticks @ `0x514e6c`) timeout.
     - Passes **if and only if** `StatusCode == 200` (`0xc8`) AND response body text is **exact 1-byte `"1"`** (`length == 1 && char[0] == '1'` / `0x31` @ `0x514fd1..0x514fdc`).
     - If `tryToggleScheme == 1` and the initial probe fails, swaps `http://` <-> `https://` (`0x514fef..0x51503e`) and retries once.
   - **Authoritative Primary & Backup Mirrors (`0x512543..0x5125e8`, `0x5142ac`, `0x514314`)**:
     - **Update CDN (`CheckUpdateUrl` @ `0x5142ac`)**: Primary = `UpdateData.DownloadURL` (live `"http://update.htplat.com/"`); Backup = **`"http://8.140.28.142:90/"`** (`Proxy90`).
     - **Map CDN (`CheckMapUrl` @ `0x514314`)**: Primary = `UpdateData.MapURL` (live `"https://mapdown.htplat.com/"`); Backup = **`"http://8.140.28.142:91/"`** (`Proxy91`, plus legacy static mirror `"http://nmap.ra2ol.com/"`).
   - **CRITICAL Per-File Failover Requirement (Empirically Verified Live)**:
     - From non-mainland networks, `GET http://update.htplat.com/1.txt` can succeed (`HTTP 200`, body `"1"`) while actual archive transfers `GET http://update.htplat.com/30/PickBox50.7z` time out — whereas **`http://8.140.28.142:90/30/PickBox50.7z` (`21,959 B`) and `http://8.140.28.142:90/22/InstallN89.7z` (`2,755,187 B`) immediately return `HTTP 200/206`**! Likewise, `https://mapdown.htplat.com/1.txt` can fail TLS handshake while `http://8.140.28.142:91/1.txt` returns `HTTP 200 "1"`.
     - Therefore, iPadOS MUST NOT rely solely on a one-time `1.txt` probe: **every individual `<Down>` archive download MUST automatically retry on `http://8.140.28.142:90/<Down>` on timeout/HTTP error**, and **every individual map download MUST automatically retry on `http://8.140.28.142:91/<mapPath>` on timeout/HTTP error**.
4. **`CRC32_IEEE` & `IfExistThenUpdate` Evaluation (`GetFileCRC32` @ `0x52d2b8`, `UpdateFunc` @ `0x563e50..0x563fd0`)**:
   - `GetFileCRC32` (`0x52d2b8..0x52d3a2`) computes standard **IEEE 802.3 `CRC-32`** (polynomial `0xedb88320`, initial `0xffffffff`, final `^ 0xffffffff`). Missing files throw `FileNotFoundException` (`0x52d311`), caught at `0x5643d6` (setting computed CRC = `0`).
   - For each `FileInfo` in `UpdateData.Files`:
     - **`IfExistThenUpdate == true` (`[fileInfo + 0x14] != 0` @ `0x563e9d`)**: Checks `File.Exists(targetPath)` (`0x563eb3`); if absent, **skips** the entry (`je 0x563fc1`); if present and `CRC32_IEEE(targetPath) != fileInfo.CRC`, queues `fileInfo.Down`.
     - **`IfExistThenUpdate == false` (`== 0`)**: Mandatory file — if absent or `CRC32_IEEE(targetPath) != fileInfo.CRC` (`0x563eee`), queues `fileInfo.Down`.
   - Windows extracts each downloaded `<Down>` `.7z` archive (`0x52e748` -> `SharpCompress`) into `AppDir\update\` (`0x56414a..0x5641e6`) and overlays it onto `AppDir\`.
5. **Live `UpdateData.Files` Inventory (`Version = 50`, `16` Entries) & iPadOS 2-Entry Whitelist**:
   - Live `39.107.112.123:17411` `mtype = 306` sends 16 `FileInfo` entries (`IfExistThenUpdate = false` on all 16):
     - **Entry #9 (MANDATORY ON IPADOS)**: `Path = "\RA2\INI2\PickBox.ini"`, `CRC = 0xf67582f3` (`4134896371`), `Down = "30/PickBox50.7z"` (`21,959 B`).
       - `PickBox.ini` (`1,854 B`, `CRC32_IEEE = 0xf67582f3`) is the **sentinel file** for the entire **19-file `RA2/INI2/*.ini` ruleset bundle** inside `30/PickBox50.7z` (`Allies Allowed.ini`, `Brutal AI.ini`, `Cooperative.ini`, `Land Rush.ini`, `Meat Grinder.ini`, `Megawealth.ini`, `Naval War.ini`, `No Dog Engi Eat.ini`, `No Spawn Previews.ini`, `No_France.ini`, `No_Spy.ini`, `No_Yuri.ini`, `PickBox.ini`, `RepairGameBUG.ini`, `Standard.ini` `0 B`, `Team Alliance.ini`, `Unholy Alliance.ini`, `Weeder.ini`, and `nmap.ini` `173`-map catalog).
       - **iPadOS Sync Action**: Normalize `FileInfo.Path` (`\` -> `/`, case-insensitive). For `/ra2/ini2/pickbox.ini` (or any `/ra2/ini2/*` entry), check `<Application Support>/RA2/HTUpdate/RA2/INI2/<filename>`. When missing or `CRC32_IEEE != FileInfo.CRC`, download `<DownloadURL><Down>` (falling back to `http://8.140.28.142:90/<Down>`), extract all `.7z` entries via pure-Swift `RA2HTSevenZipExtractor` into `<Application Support>/RA2/HTUpdate/` (producing `<Application Support>/RA2/HTUpdate/RA2/INI2/*.ini`), verify the sentinel's extracted `CRC32_IEEE == FileInfo.CRC`, and enforce an async completion barrier before the first `MakeMap` / `nmap.ini` lookup!
     - **Entry #7 (CONDITIONAL SPAWNER FALLBACK ON IPADOS)**: `Path = "\RA2\Res\InstallN.dat"`, `CRC = 0xb3ede000` (`3018711040`), `Down = "22/InstallN89.7z"` (`2,755,187 B`).
       - Inside `22/InstallN89.7z` is `RA2/Res/InstallN.dat` (`2,754,869 B`, `CRC32_IEEE = 0xb3ede000`), which is **itself a nested `.7z` archive**! In `CopySpawner` (`0x5283d0..0x528410`), Windows runs `SevenZipExtractSingleFile(AppDir + "\RA2\Res\InstallN.dat", "spawner.xdp", GameDir + "\spawner.xdp")` (`0x528406 -> 0x52e66c`), extracting **`spawner.xdp` (`743,207 B`, `CRC32_IEEE = 0xc3f6b9bb`)**.
       - **iPadOS Sync Action**: When `FileInfo.CRC == 0xb3ede000` and local user-MIX synthesis (`RA2SpawnerXDPAssembler` from `Documents/RA2/ra2md.mix` + `expandSPAWN06.mix`) already yields `spawner.xdp` with `CRC32_IEEE == 0xc3f6b9bb` (or `<Application Support>/RA2/HTUpdate/spawner.xdp` is already cached for `InstallN.dat` `CRC == FileInfo.CRC`), **skip the `2.75 MB` download**. If the live server ever updates `\RA2\Res\InstallN.dat` to a new `CRC != 0xb3ede000` (or local MIX synthesis fails/mismatches), download `<DownloadURL><Down>` (with `:90` failover), unpack outer `.7z` -> inner `.7z` `RA2/Res/InstallN.dat` -> extract `"spawner.xdp"` into `<Application Support>/RA2/HTUpdate/spawner.xdp` alongside the recorded `InstallN.dat` `CRC`, ensuring future-proof `SPAWNER.XDP` Tunnel XOR key parity!
     - **Remaining 14 Windows-Only Entries & `MainexeDown` (IGNORE ON IPADOS)**: `Import.dat`, `ares.dat`, `ares2.dat`, `p31.dat`, `ddraw.dat`, `pnew.dat`, `cncddraw.dat`, `pother.dat`, `p40.dat`, `InstallMN.dat` (`Binkw64.dll`), `InstallMN2.dat` (`HTEsport.dll`), `\Res\Imgdata\*`, `\Res\Headata\*`, and `MainexeDown` (`50/HTEsport.Client17.7z`) contain Windows x86 binaries/DLLs/skins and MUST NOT be downloaded on iPadOS.

### 1.2 Standard Credential Login (`mtype = 100`, `c2g_Login`)

Verified in `c2g_Login.WriteTo` (`0x501980..0x501ad1`) and `Login` (`0x521400..0x5216cb`):

```protobuf
message c2g_Login {
  bytes username = 1;           // Account login name (UTF-8 bytes, non-CJK per regex, e.g. "<USERNAME>")
  bytes password = 2;           // 32-char LOWERCASE ASCII MD5 hex of UTF-8 password bytes!
  bytes verifycode = 3;         // Optional secondary verification code when loginres == need_verify (3)
  bytes machinecode = 4;        // Stable client device fingerprint hash (32-char lowercase hex MD5)
  bytes systemname = 5;         // Left empty (omitted on wire) by HTEsport.Client.Login
  int32 systemtype = 6;         // Left 0 (omitted on wire) by HTEsport.Client.Login
  bytes systemversion = 7;      // Left empty (omitted on wire) by HTEsport.Client.Login
  int32 systemarchitecture = 8; // Left 0 (omitted on wire) by HTEsport.Client.Login
  bytes sku = 9;                // Left empty (omitted on wire) by HTEsport.Client.Login
}
```

- **CRITICAL PASSWORD HASHING & WIRE FIELD RULES (`0x52148d -> 0x52e080`)**:
  1. **32-Character Lowercase `MD5(UTF-8(password))` Hex Digest**: If the user's input `password` length is not already 32 characters (`0x52148d: cmp dword ptr [ebx+4], 0x20`), `HTEsport.Client` invokes `GetMD5` (`0x52e080`), which loads `ds:0x28de1fc` (`Encoding.UTF8`) at `0x52e0ad..0x52e0ba`, encodes `password` to UTF-8 bytes (`0x8ec22c`), computes its 16-byte MD5 digest (`0xa4e054`), formats it as a **32-character lowercase hexadecimal ASCII string** (`[0-9a-f]{32}` via `ToString("X").PadLeft(2, '0')` followed by `ToLower()` @ `0x52e180`), and writes those 32 ASCII bytes into `c2g_Login.password` (field 2). Sending raw plaintext or uppercase hex causes the live server to reject authentication with `loginres = 0`!
  2. **Minimal Populated Fields**: `HTEsport.Client.Login` (`0x5215f6..0x5216b8`) ONLY populates **field 1 (`username`)**, **field 2 (`password` 32-char lowercase MD5 hex)**, optional **field 3 (`verifycode`)**, and **field 4 (`machinecode`)**, leaving fields `5..9` empty/`0` and `NetBag.clientver = "50"`, `NetBag.crc = 0`, `Any.type_url = "type.googleapis.com/c2g_Login"`. (Note: an unused `JObject` constructed at `0x5214cd..0x5215f1` in `HTEsport.Client` is dead legacy C# code immediately overwritten by `new c2g_Login()`; there is zero pre-login HTTP call.)
  3. **iPadOS Keychain Persistence & Auto-Fill on Relaunch**: **Never store plaintext passwords in `UserDefaults` or unencrypted world-readable files**; store credentials (`username` + `password` / 32-char lowercase MD5 hex) in the **iOS Keychain** (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, with a device-bound encrypted app-sandbox fallback only when sideloaded entitlements return `errSecMissingEntitlement = -34018`). Expose `RA2HTPlatformLobbyService.readSavedCredentials() -> RA2HTCredentials?` so `RA2HTAccountViewController` automatically pre-fills both `username` and `password` on cold launch and after explicit logout when `rememberInKeychain` was enabled.

### 1.3 WeChat QR Code Scan Login (`wx.htplat.com`)

HTPlatform also supports passwordless WeChat QR scan login (`buttonScanLogin_Click` / `QRCodeReceivedAsync`):

1. Client sends an HTTP `POST` (content-type `application/json`) to `https://wx.htplat.com/api/QR` requesting a login ticket/stream session.
2. Backend returns a WeChat QR `ticket`; the QR image URL is `https://mp.weixin.qq.com/cgi-bin/showqrcode?ticket=<WECHAT_QR_TICKET>`.
3. Once the user scans and authorizes on WeChat, the QR callback channel yields the bound account login payload, which completes login over the TCP `mtype = 100` (`c2g_Login`) flow.
4. **iPad UI Note**: Password login (`Username` + `Password`) is the mandatory primary path for iPadOS v1; QR scan login can be exposed as an optional secondary tab if desired.

### 1.4 Login Response (`mtype = 301`, `g2c_LoginReturn`) & First-Time Nickname Setup

```protobuf
message g2c_LoginReturn {
  enum r_loginres {
    password_error = 0;
    success = 1;
    banned = 2;
    need_verify = 3;
  }
  int32 loginres = 1;                 // Maps to r_loginres (0..3)
  bytes restext = 2;                  // Human-readable error/ban reason (UTF-8, e.g. 12-byte "密码错误")
  bytes token = 3;                    // Session bearer token ("<REDACTED_TOKEN>")
  int32 uid = 4;                      // Numeric platform user ID (> 0)
  int64 vipexpire = 5;                // VIP expiration Unix timestamp (seconds)
  int64 svipexpire = 6;               // SVIP expiration Unix timestamp (seconds)
  int32 experience = 7;               // Player EXP score
  bytes nick = 8;                     // Display nickname (UTF-8; empty if new account needs nickname setup!)
  int32 olduid = 9;                   // Legacy platform UID (0 if none)
  int32 headimg = 10;                 // Avatar ID (maps to Res/Headata/<id>.png)
  int32 extratitle = 11;              // Equipped badge/title ID
  g2c_DynamicData DynamicData = 12;   // Dynamic endpoints & feature flags
  int32 muteRemainMatch = 13;         // Remaining muted matches count
  int64 muteRemainTime = 14;          // Mute expiration Unix timestamp
  bytes inRoomWarningReason = 15;     // Anti-cheat / conduct warning banner shown in rooms
}

message g2c_DynamicData {
  string VoiceIP = 1;
  int32 VoicePort = 2;
  int32 VoiceVer = 3;
  string VoiceDownFile = 4;
  string DownHead = 5;
  int32 DisableAutoSS = 6;
  int32 EnableFreeVIP = 7;
  int32 EnableADVIP = 8;
  string GHDownFile = 9;
  bytes JSON = 10;                    // Extensible dynamic JSON config blob
}
```

- **Post-Login Token Injection**: Upon `loginres == 1 (success)`, the client caches `uid` and `token` (32 ASCII bytes on live server). **Every subsequent `NetBag`** MUST populate `uid`, `token`, `timestamp` (UTC Unix seconds), and `clientver = "50"` (or latest `String(UpdateData.Version)`).
- **Mandatory `restext` Error Propagation (`loginres != 1`)**:
  - Verified at `_301LoginReturn` (`0x52a820..0x52a875`): Whenever `loginres == 0` (or `2` / `3`), the server provides the exact failure reason in **UTF-8** `restext` (e.g., 12-byte UTF-8 `"密码错误"` `E5 AF 86 E7 A0 81 E9 94 99 E8 AF AF`, account not found, client version outdated, server maintenance, account suspended, or verification code required), which `HTEsport.Client` decodes via `ByteString.ToString(Encoding.UTF8)` (`0x52a854..0x52a85f`).
  - The iPad adapter MUST decode `restext` using strict UTF-8 first (with GB18030 fallback only for non-UTF-8 bytes) and translate/propagate the concrete reason in clean pure-English (e.g., via `.invalidConfiguration(englishReason)` or `.notReady(englishReason)` when `restext` indicates version/ban/maintenance/verification, or specific credential error details), **never** masking non-empty server `restext` behind a generic `"valid credentials or a session token are required"` message or misdecoding UTF-8 bytes as GB18030.
- **First-Login Nickname Setup (`WindowEnterNick`)**:
  - If `loginres == 1` and `nick` is empty (or server signals nickname required via `NetBagReturn.extra == 2`), the user must set a display nickname before entering the hall:
    - Local validation regex: `^[\u4e00-\u9fa5a-zA-Z0-9_=!+\-*/！—]+$` (no spaces, no reserved admin/platform keywords).
    - Availability check: `NetBag(mtype = 110)` -> `c2g_ChangeParam(key = 1, valstr = <candidate_nick>)`.
    - Commit nickname: `NetBag(mtype = 106)` -> `c2g_ChangeParam(key = 1, valstr = <candidate_nick>)`.
- **Auxiliary Web SSO Endpoints** (used only when opening external web views such as profile/VIP center, not needed for native iPad gameplay):
  - `https://www.htplat.com/LoginAPI?uid=<UID>&token=<REDACTED_TOKEN>&timestamp=<TS>&hash=<MD5>&gopage=<PAGE>`
  - `https://www.htplat.com/Client/ClientHello?uid=<UID>&token=<REDACTED_TOKEN>&timestamp=<TS>`

### 1.5 Session Keepalive, Zero Application-Layer Heartbeat, Idle/Away, Auto-Reconnect Re-Bind & Kick Handling

1. **Zero Application-Layer Heartbeat & TCP-Layer `SO_KEEPALIVE` (`0x4fdb80..0x4fe800`, `HPSocket4C.dll` @ `0x1000b512`)**:
   - Exhaustive disassembly of `HTEsport.Client.exe`'s `HPSocket` wrapper (`0x4fdb80..0x4fe800`) and `NetClient` (`0x512680..0x5142b0`) confirms there is **zero periodic application-layer `NetBag` heartbeat/ping timer** (`0x4fe6b4` is strictly a single-shot `AutoReset = false` connect-timeout `System.Timers.Timer` armed only when optional connect timeout `[esi + 0x6c] != 0`, and `HTEsport.Client.exe` does not import `HP_TcpClient_SetKeepAliveTime`).
   - Instead, `HPSocket4C.dll` (`CTcpClient`) relies on OS-level TCP `SO_KEEPALIVE` defaults: `KeepAliveTime = 60,000 ms` (`60s` idle), `KeepAliveInterval = 20,000 ms` (`20s` probe). On iPadOS `NWParameters.tcp` / BSD sockets, enable TCP keepalive (`options.enableKeepalive = true`, `idle = 60`, `interval = 20`, `count = 3`).
2. **Application Presence & Idle/Away Timer**:
   - Immediately after successful login, client sends `NetBag(mtype = 105)` with `c2g_StatusChanged(status = 0, inGaming = false, roomid = 0)` (`InLobby`).
   - When the user is inactive beyond the away threshold (`StartAwayTimer`), client sends `c2g_StatusChanged(status = 3, inGaming = false, roomid = <cur>)` (`Away`), and restores `status = 0` or `1` upon interaction.
   - Note: Prolonged server-side inactivity triggers a server disconnect with generic notice `"您长时间处于闲置状态，请重新登录平台！"`.
3. **Automatic 3-Attempt Jittered Reconnect & Session Re-Bind (`OnClose` @ `0x513598..0x5137e3`, `0x5618cc..0x561903`, `mtype = 106, key = 21`)**:
   - When an unexpected TCP close occurs (`OnClose` @ `0x513598`) while authenticated (`[ecx + 0x24] == 1` with valid `uid` and `token`), `HTEsport.Client.exe` increments `[0x2a69114 + 0x10]` up to **3 attempts** (`cmp ecx, 3; jle 0x51362b`), sleeps a random jitter of **`2,000..4,000 ms`** (`Random.Next(0x7d0, 0xfa0)` @ `0x5618e6`), reconnects TCP `:17411` (`0x4fe0d4`), and immediately sends:
     - `NetBag(mtype = 106)` -> `c2g_ChangeParam(key = 21 [0x15], valint1 = <uid>, valstr = <token>)` (`0x513797..0x5137b8`)
   - If accepted, the server seamlessly re-binds the existing session **and active room membership** in place (`"重新连接成功！"`), resetting the retry counter to `0` without ejecting the player from their room. Only after 3 consecutive failed attempts (or explicit server auth rejection) does the client transition to `.disconnected(reason)` and prompt re-login.
4. **Graceful Logout (`mtype = 106, key = 22`)**:
   - Verified at `0x5137f8` (`SendClosePacket`): Before closing the app, logging out, or switching accounts/servers, send `NetBag(mtype = 106)` -> `c2g_ChangeParam(key = 22)` and close the TCP socket cleanly.

---

## 2. Multi-Server / Region / Partition Discovery & Switching

HTPlatform separates its network infrastructure into **three distinct layers** that the iPad protocol adapter models cleanly for `ra2-ui`:

### 2.1 Layer 1 — Lobby TCP Gateways & Fallback Proxy Nodes

From binary endpoint inspection (`0x5133a5`, `0x513c00..0x514490`):

1. **Primary Official Gateway**: `svr.htplat.com:17411` (DNS-routed main CN cluster; note overseas networks may experience TCP SYN drops on the main DNS IP).
2. **Direct / Proxy Fallback Nodes**:
   - `39.107.112.123:17411` (**Live-verified Aliyun Beijing official direct gateway** sharing the same account & room cluster, directly reachable even from overseas test hosts).
   - `8.140.28.142` (hosts HTTP fallback mirrors `http://8.140.28.142:90/` for `update.htplat.com` and `http://8.140.28.142:91/` for `nmap.ra2ol.com`; port `17411` may be closed when inactive).
   - Custom / overseas SOCKS5 or HTTP CONNECT tunnel or user-configured TCP relay endpoint (matching `docker/fwd_proxy.py` `host:17411` forwarding).

### 2.2 Layer 2 — Logical Room Partitions (`roomsvrid`) & Gateway Shards (`gatesid`)

- Inside `r2g_roomlist` (`mtype = 304`), field `int32 roomsvrid = 2` identifies the **Room Sub-Server / Partition ID** that emitted the room batch, and `FriendsInfo.gatesid` (`bytes gatesid = 10`) identifies the friend's gateway shard.
- Multiple room sub-servers can push `r2g_roomlist` batches over the same authenticated gateway connection:
  - **CRITICAL MERGE RULE**: When `r2g_roomlist` arrives for `roomsvrid = S`, it replaces/updates rooms belonging to shard `S` (or global snapshot when `S == 0`), rather than wiping rooms from another active shard unless switching gateways.
- The UI can expose both **Gateway / Line Selection** (e.g., `Official Main (svr.htplat.com)`, `Direct Line 1`, `Custom Proxy / Relay...`) and **Region / Partition Filter** (`All Partitions` or specific `roomsvrid` when multiple shards are active).

### 2.3 Layer 3 — Latency Probing & Per-Match UDP Tunnel Relays

1. **Client Latency Probe (`GetPing` / `InternalPing` @ `0x5143b0`)**:
   - Native client probes `test_bj.ra2ol.com` (200 ms timeout; `-1` on timeout).
   - On iPadOS (where raw ICMP requires special privileges), the adapter measures **TCP connect / application RTT** to the active gateway (`svr.htplat.com:17411`) plus **UDP echo/handshake RTT** when probing relay nodes, reporting the millisecond RTT in `c2g_CreateRoom.delay` and `c2g_JoinRoom.delay`.
2. **Per-Match UDP Tunnel Relay (`r2g_gameStart.Tunnel` & `TunnelPort`)**:
   - Unlike LAN Bridge where the room host runs the UDP relay on `:50000`, HTPlatform's server dynamically allocates a regional **UDP Tunnel Relay IPv4 address and port** (`r2g_gameStart.Tunnel`, e.g. `<RELAY_IPV4>`, and `r2g_gameStart.TunnelPort`, plus each player's virtual slot port `Players[i].Port`) at the moment the match starts (`mtype = 305`).

### 2.4 Server / Line Switching Lifecycle

When the user switches from Server/Line `A` to Server/Line `B` in `ra2-ui`:

1. **Guard**: Cannot switch servers while inside an active room (`isInRoom == true`); adapter leaves the room first (`mtype = 104`) if confirmed by user.
2. **Teardown `A`**: Send graceful close `NetBag(mtype = 106, c2g_ChangeParam(key = 22))` with a 500 ms drain timeout, then close TCP socket `A` and clear the in-memory room directory buffer.
3. **Connect `B`**: Establish TCP connection to Server/Line `B` (`host:port`), measure handshake RTT, and authenticate using cached session/credentials (`mtype = 100` `c2g_Login`).
4. **Hydrate `B`**: Emit `.authenticated` + new active `RA2HTServerNode`, send `c2g_StatusChanged(status = 0)`, and request initial room directory snapshot (`mtype = 104` `c2g_NotifyMessage`).

---

## 3. High-Frequency Massive Room List & Full Room Lifecycle

### 3.1 Massive Room List Synchronization (`mtype = 304` `r2g_roomlist` & `mtype = 104` `c2g_NotifyMessage`)

#### Wire Schema

```protobuf
message c2g_NotifyMessage {
  int32 datatype = 1;   // 0 = request/refresh room list; 1 = quit/disband current room (see 3.4)
  bool isPublic = 2;    // Context flag: current room public state (false when in hall)
  bool isStarted = 3;   // Context flag: current room started state (false when in hall)
}

message r2g_roomlist {
  message r2g_room_info {
    int32 roomid = 1;         // Authoritative internal room ID used in c2g_JoinRoom.roomID
    bytes roomname = 2;       // Room title (UTF-8)
    bytes mapname = 3;        // Display map title (UTF-8, e.g. "冰天雪地 [8]")
    int32 maptype = 4;        // Scenario ruleset mode (1..12, e.g. 1 = Standard, 9 = Team Alliance)
    int32 gamemode = 5;       // Engine variant: 1 = Classic RA2, 2 = Yuri's Revenge (default), 4 = GongHui Mod (unsupported on iPadOS)
    int32 roomtype = 6;       // Room category & state bitmask/enum (PvP, Mission/Co-op, Defense, Entertainment; Waiting vs Started)
    int32 playersNum = 7;     // Current occupied human/AI count (1..8)
    int32 maxPlayersNum = 8;  // Map / host max player cap (1..8)
    int32 oldstyle = 9;       // Classic 1.006 balance/style flag (0 = default, 1 = classic 1006)
    int32 fakeroomid = 10;    // User-facing short room number displayed in UI & searched by players!
  }
  repeated r2g_roomlist.r2g_room_info rooms = 1;
  int32 roomsvrid = 2;        // Source room shard / sub-server ID
  int64 dtime = 3;            // Server snapshot timestamp (monotonic ordering guard)
}
```

#### Critical Protocol & UI Behaviors for Massive High-Frequency Lists

1. **Dual Room Identifiers (`roomid` vs `fakeroomid`)**:
   - `fakeroomid` (when `> 0`, fallback to `roomid`) is the **visible Room Number** shown in the hall table and typed by users into "Join by Room Number".
   - `roomid` is the **wire primary key** passed to `c2g_JoinRoom.roomID`.
   - The adapter maintains a bidirectional index `fakeRoomIdToRealRoomId: [Int32: Int32]`. When a user enters a room number `N`, the adapter resolves `realId = fakeRoomIdToRealRoomId[N] ?? N` and sends `c2g_JoinRoom(roomID: realId)`.
2. **Automatic Server Push Cadence, `databytes` Zlib Framing & `dtime == 0` Ordering Guard**:
   - Upon `loginres == 1`, the live server automatically pushes `mtype = 308` (`g2c_FriendLists`) and `mtype = 304` (`r2g_roomlist` inside `NetBagReturn.databytes` compressed with RFC 1950 `0x78 0x9C` zlib), and continues streaming `mtype = 304` batches whenever shard room states change. The client sends `NetBag(mtype = 105, c2g_StatusChanged(status = 0))` upon entering the hall (and MUST NOT send `mtype = 104, datatype = 1`, which is strictly Quit Room @ `0x52fe34`).
   - **CRITICAL `dtime == 0` LIVE BEHAVIOR**: Live server shards frequently emit `dtime == 0` on every `r2g_roomlist` push! The coalescer MUST only discard a packet as stale when **`dtime > 0 && lastAcceptedDtime > 0 && dtime < lastAcceptedDtime`** (never `dtime <= lastAcceptedDtime`, which would drop all subsequent `dtime == 0` updates).
3. **Filtering Dimensions Supported in Native Client (`PageLobby`)**:
   - **Waiting vs In-Game**: Default view filters to **Waiting & Joinable (`!isStarted`)** rooms so hundreds of in-progress matches do not push joinable rooms off-screen.
   - **Game Variant (`filter_YR`, `filter_RA`, `filter_GH`)**: Yuri's Revenge (`YR`), Classic Red Alert 2 (`RA2`), GongHui Mod (`GH`, Note: iPad engine runs standard YR + Classic RA2; GongHui rooms should be badged and guarded if local `MODGH` assets are absent).
   - **Room Category**: All, PvP (`仅对战`), Co-op/Mission (`仅任务`), Defense (`仅防守`), Casual/Entertainment (`仅娱乐`).
   - **Search / Direct Lookup**: Instant local substring match across `displayRoomNumber` (`fakeroomid`), `roomName`, and `mapName`, plus direct **"Join Room #..."** action (even for private/unlisted password rooms not broadcast in public `r2g_roomlist`!).

### 3.2 Creating a Room (`mtype = 101` `c2g_CreateRoom`)

1. **Optional Room Name Compliance Pre-Check**:
   - `NetBag(mtype = 106)` -> `c2g_ChangeParam(key = 17, valstr = <roomname_utf8>)` -> replies via `mtype = 307` (`g2c_genericreturn_class`).
2. **Create Room Request (`mtype = 101`)**:

```protobuf
message c2g_CreateRoom {
  bytes roomname = 1;         // Room title (UTF-8; non-empty)
  bytes password = 2;         // Optional UTF-8 room password (allowed on BOTH ispublic == true and ispublic == false!)
  bytes map = 3;              // 40-char SHA-1 map ID or custom map filename
  repeated int32 params = 4;  // 30-slot (params[0..29]) match rule & numeric parameter vector (see Table 3.2.1)
  int32 gamemode = 5;         // Engine variant (@ 0x54380b..0x543855): 1 = Classic RA2, 2 = Yuri's Revenge (YR), 4 = GongHui (GH, unsupported on iPadOS)
  int32 mapmode = 6;          // Scenario ruleset mode (1..12, default 1 = Standard; see Table 3.2.2)
  int32 roomtype = 7;         // Room category tag (0 = PvP, 1 = Mission/Co-op, 2 = Defense, 3 = Casual)
  bool ispublic = 8;          // true = public hall room (listed in _304RoomList, even with password!), false = private/hidden unlisted room
  int32 ares = 9;             // 0 = standard gamemd-spawn.exe, 1 = Ares required
  int32 sideonly = 10;        // Map faction restriction mask
  int32 HostVer = 11;         // Client protocol/build integer ("50" -> 50; must match joiners' myVer)
  int32 expLimit = 12;        // Minimum player EXP requirement (0 = none)
  int32 playerOpen = 13;      // Initial open slot cap (2..8, capped to map max players, e.g. 2 on a 2P map)
  int32 delay = 14;           // Host probe latency in ms
  int32 oldstyle = 15;        // 1 = classic 1.006 rule style, 0 = standard
}
```

- **Public Password-Protected vs Private/Hidden Password-Protected Room Creation (`SendCreateRoom` @ `0x50e860..0x50ea38`)**:
  - **Public Password-Protected Room**: `ispublic = true` (`tag 8`), `password = "<ROOM_PWD>"` (`tag 2`). Broadcast in `_304RoomList` (`roomtype & 0x200 != 0` lock icon) and returns `_302RoomInfo.isPublic == true` (`tag 14`), `_302RoomInfo.password == "<ROOM_PWD>"` (`tag 2`).
  - **Private / Hidden Room**: `ispublic = false` (`tag 8`), optional `password = "<ROOM_PWD>"` (`tag 2`). Omitted from `_304RoomList` (reachable only via 6-digit room-number lookup, Follow Friend, or 1-on-1 Friend Room Invite) and returns `_302RoomInfo.isPublic == false` (`tag 14`), `_302RoomInfo.password == "<ROOM_PWD>"` (`tag 2`).
  - **Mandatory Password Caching for Outgoing Invites**: Clients MUST retain `_302RoomInfo.password` (`tag 2`, falling back to the password used during `createRoom`/`joinRoom` across `datatype != 20` delta packets) so outgoing `mtype = 108, key = 7` friend room invites always populate `valstr2 = currentRoom.password`!

3. **Create Room Response & Post-Entry Map Limit Sync**:
   - Failure: `mtype = 307` (`g2c_genericreturn_class` with `flag = createroomresult (0)`, `returncode != 0`, `returntext` = UTF-8 error message).
   - Success (`0x50e90e -> 0x51d2a4`):
     1. Client records `isHost = true` locally (`MyClient.isHost` @ `+0x36c`) before receiving `302`.
     2. Server pushes `mtype = 302` (`r2g_roominfo` with **`datatype = 20`, `isInit = true`**), transitioning the client into the Room view.
     3. Client reports `NetBag(mtype = 105, c2g_StatusChanged(status = 1, inGaming = false, roomid = <new_roomid>))` (`0x51d4a4`).
     4. Once the host finishes parsing the selected `.map` header (`OnMapLoaded` @ `0x51f25f`), the host sends `NetBag(mtype = 102, c2g_ChangeParam(key = 44, valstr = <mapDisplayName>, valint1 = <mapMaxPlayers>, valint2 = <hasCustomINI>, valint3 = <isAres>, isPublic = room.isPublic, isStarted = false))`, allowing the server to lock excess slots `>= mapMaxPlayers` to `occupied = 2` (`Closed`).

#### Table 3.2.1 — `params` Integer Vector Mapping (`RA2SpawnLoader.LoadParams` & `ParamsGetINI`)

| Index | `spawn.ini` / INI Rule Effect | Values |
| --- | --- | --- |
| `params[0]` | `[Settings] ShortGame` | `1` = `Yes`, `0` = `No` |
| `params[1]` | `[Settings] Crates` | `1` = `Yes`, `0` = `No` |
| `params[2]` | `[Settings] BuildOffAlly` | `1` = `Yes`, `0` = `No` |
| `params[3]` | `[Settings] Superweapons` | `1` = `Yes`, `0` = `No` |
| `params[4]` | Brutal AI patch (`RA2/INI2/Brutal AI.ini`) | `1` = Enabled, `0` = Standard AI |
| `params[5]` | `[Settings] MCVRedeploy` | `1` = `Yes`, `0` = `No` |
| `params[6]` | `[Settings] MultiEngineer` | `1` = `Yes` (3 engineers), `0` = `No` (1 engineer) |
| `params[7]` | `[Settings] BridgeDestroy` | `1` = `Yes`, `0` = `No` |
| `params[8]` | `[Settings] AlliesAllowed` + `Allies Allowed.ini` | `1` = `Yes`, `0` = `No` |
| `params[9]` | Hide spawn previews (`No Spawn Previews.ini`) | `1` = Enabled, `0` = Disabled |
| `params[10]` | Dog/engi rule (`No Dog Engi Eat.ini`) | `1` = Enabled, `0` = Disabled |
| `params[12]` | `[Settings] disable_reconn` (@ `0x529236`) | `1` = `True`, `0` = `False` |
| `params[14]` | `[Settings] DisableChat` (@ `0x5294a4..0x5294f0`, read by `gamemd-spawn.exe` @ `0x00b7cfe7`) | `1` (or user muted) = `True`, `0` = `False` |
| `params[15, 16, 20]` | Reserved no-op rule slots (`Standard.ini` `0 B` in `BuildIniList` @ `0x52874c..0x52888c`) | `1` / `0` (`0 B` no-op) |
| `params[17]` | Ban France (`RA2/INI2/No_France.ini` `452 B` @ `0x5289e0`) + `[Settings] fix_bug` & `AST` (@ `0x529301` / `0x529349`) | `1` = Enabled (`True`), `0` = Disabled (`False`) |
| `params[18]` | Map-embedded `.ra2mp` custom checkbox 1 (`ck1i.txt` for `V4`/`V5`/`V6` `CINI` @ `0x528a55`) | `1` = Enabled (`% 2 == 1`), `0` = Off |
| `params[19]` | Map-embedded `.ra2mp` custom checkbox 2 (`ck2i.txt` for `V4`/`V5`/`V6` `CINI` @ `0x528abe`) | `1` = Enabled (`% 2 == 1`), `0` = Off |
| `params[21]` | `[Settings] quick_match` (@ `0x5292b9`) | `1` = `True`, `0` = `False` |
| **`params[23]`** | **`[Settings] Protocol=1` classic frame-sync selector (@ `0x52944a..0x529490`, read by `gamemd-spawn.exe` @ `0x00b7d353`)** | **`1` (multiplayer) = emit `Protocol=1` (`[0x00bb3340]=0`, `FrameSendRate=4`, `MaxAhead=24`); `0` = omit `Protocol` (`[0x00bb3340]=1`, `FrameSendRate=2`, `MaxAhead=12`)!** |
| `params[24]` | `[Settings] game_version` (@ `0x529570`) | `1` = `1`, `0` = `0` |
| `params[25]` | `[Settings] ally_repair` (repair at allied service depot @ `0x5295f8`) | `1` = `true`, `0` = `false` |
| `params[26]` | `[Settings] UnitCount` (starting units) | Integer (`0..10`) |
| `params[27]` | `[Settings] Credits` (starting credits) | Integer (e.g. `10000`) |
| `params[28]` | `[Settings] GameSpeed` | Integer (`0..6`, YR frame speed index) |
| `params[29]` | Map-embedded `.ra2mp` custom dropdown (`i<params[29]+1>.ini` when `i1.ini` exists, `[ecx+0x7c]` @ `0x5271f4` & `0x528b36`) | `0`-based combo index (`0` -> `i1.ini`, `1` -> `i2.ini`, ...) |

#### Table 3.2.2 — Scenario Ruleset Mode (`mapmode` / `r2g_roominfo.maptype` / `r2g_gameStart.MapMode`) Mapping (`MapModeGetFileName` @ `0x528e28` & `PageRoom` @ `0x51df7e..0x51e040`)

Maps the `1..12` scenario ruleset mode integer to BOTH `RA2/INI2/<Mode>.ini` merged into `mp.dat` AND `spawn.ini` `[Settings] GameMode = <mode>`:
- `1`, `2`, `10` (or `<= 0` / out-of-range) -> `Standard.ini` (`0 B`)
- `3` -> `Cooperative.ini`
- `4` -> `Unholy Alliance.ini`
- `5` -> `Megawealth.ini`
- `6` -> `Land Rush.ini`
- `7` -> `Meat Grinder.ini`
- `8` -> `Naval War.ini`
- `9` -> `Team Alliance.ini`
- `11` -> `PickBox.ini`
- `12` -> `Weeder.ini`

#### Unified Engine Variant vs Scenario Ruleset Mode Contract Across All Wire Messages

| Wire Message | Engine Variant (`1`=Classic RA2, `2`=YR, `4`=GongHui Mod) | Scenario Ruleset Mode (`1..12`: `1`=Standard .. `9`=Team Alliance .. `12`=Weeder) |
| --- | --- | --- |
| `r2g_roomlist.r2g_room_info` (`mtype = 304`) | `int32 gamemode = 5` (`tag 5`) | `int32 maptype = 4` (`tag 4`) |
| `c2g_CreateRoom` (`mtype = 101`, `0x543804`) | `int32 gamemode = 5` (`tag 5`) | `int32 mapmode = 6` (`tag 6`) |
| `r2g_roominfo` (`mtype = 302`, `0x51f554` / `0x51f5b4`) | `int32 gamemode = 4` (`tag 4`, `[+0x28]`) | **`int32 maptype = 8` (`tag 8`, `[+0x30]`)** *(named `maptype` in `.proto`, holds `1..12` ruleset mode!)* |
| `c2g_ChangeParam` `key = 36` (`mtype = 102`, `0x51bbf8` / `0x51c038` / `0x51c094`) | `int32 valint2 = 3` (`tag 3`) | `int32 valint1 = 2` (`tag 2`; `valint3` = `mapMaxPlayers`) |
| `r2g_gameStart` (`mtype = 305`, `0x50836a` / `0x5243fe` / `0x529128`) | **`int32 GameMode = 3` (`tag 3`, `[+0x1c]`)** -> `Ra2Mode` & `GameMode == 4` mod guard | **`int32 MapMode = 4` (`tag 4`, `[+0x20]`)** -> `MakeMap` `INI2` & `[Settings] GameMode` |

- **Unified Pre-Launch & Launch Mod Interception**: Across `_304RoomList`, `_302RoomInfo`, and `_305GameStart`, unsupported GongHui rooms ALWAYS carry **`gamemode == 4` (`GameMode == 4`)**, while Ares rooms carry **`ares != 0` (`Ares != 0`)**. Never treat `MapMode == 2` or `gamemode == 2` as GongHui (`2` in `gamemode`/`GameMode` is standard Yuri's Revenge, and `2` in `mapmode`/`MapMode` maps to `Standard.ini`)!

### 3.3 Joining a Room (`mtype = 103` `c2g_JoinRoom`)

```protobuf
message c2g_JoinRoom {
  int32 roomID = 1;       // Target internal roomid (or direct room number)
  bytes password = 2;     // Password bytes (empty if public/no password)
  bool isStarted = 3;     // Current room started hint (false for waiting rooms)
  bool isPublic = 4;      // true for public rooms, false for private/number-direct join
  int32 myVer = 5;        // Client version integer (must equal room HostVer)
  int32 delay = 6;        // Client probe latency in ms
  int32 mystyle = 7;      // Client style preference flag
}
```

- **All 6 Native `SendJoinRoom` (`0x521c5c`) Call-Site `isPublic` / `isStarted` Semantics**:
  1. **Public Room List Click (`0x54726e`)** & **Hall Broadcast Invite Click**: `isPublic = true`, `isStarted = false` (prompts for password only when room summary indicates password lock).
  2. **6-Digit Room-Number Direct Lookup (`0x547e37` / `0x547e6d`)** & **Follow Friend (`0x50d2e3`)**: `isPublic = false`, `isStarted = false`.
  3. **Accept 1-on-1 Friend Room Invite (`0x50dd66`, Section 4.3.1)**: Passes `roomID = invite.roomid` (6-digit authoritative internal `roomid`), `password = invite.password` (from `_308FriendInfo` `MSGType = 6` `Friends[0].chats[0].chatdata`, with **zero** password dialog!), `isPublic = invite.isPublic` (`true` for public password-protected rooms, `false` for private/hidden password-protected rooms, decoded from `remark[len - 2] == '1'`), and `isStarted = invite.isStarted` (`remark[len - 1] == '1'`). *(Defensive fallback: if `eventid = 14` `NOT_FOUND` occurs because the host converted a private room via `key = 52` `PrivateToPublic` after sending the invite, retry once with `!isPublic`.)*
- **Join Outcomes**:
  - Success: `mtype = 302` (`r2g_roominfo` with `isInit = true`, carrying authoritative `isPublic` in `tag 14` and `password` in `tag 2`), followed by `c2g_StatusChanged(status = 1, inGaming = false, roomid = roomID)`. Once `_302RoomInfo (isInit = true)` arrives, **every** subsequent in-room `mtype = 102` (`c2g_ChangeParam.isPublic`, `tag 5` — including `key = 35, valint2 = 1/0` Set/Cancel Ready) and room-exit `mtype = 104` (`c2g_NotifyMessage.isPublic`, `tag 2`) MUST echo `_302RoomInfo.isPublic` (`tag 14`) verbatim!
  - Errors (delivered via `mtype = 303` `r2g_roomevent` or `mtype = 307` `g2c_genericreturn_class`): room does not exist (`eventid = 14`, `"房间不存在！"`), room full or already started (`eventid = 13`, `"房间已满，或已经开始！"`), wrong password (`eventid = 21`, `"房间密码有误！"`), kicked/blacklisted (`eventid = 19`), EXP below `expLimit` (`eventid = 26`), or client version mismatch (`HostVer != myVer`).

### 3.4 In-Room State (`mtype = 302`), Incremental `datatype` Merger, Events (`mtype = 303`) & 8-Slot Mutations (`mtype = 102`)

#### Authoritative 8-Slot Room Snapshot & Incremental Delta Envelope (`r2g_roominfo`)

Verified instruction-by-instruction in `_302RoomInfo` (`0x52a940`), `PageRoom` incremental handlers (`0x51d008`, `0x51d0d8`, `0x51d220`, `0x51d2a4`), and `UpdateSinglePlayerSlot` (`0x51facc..0x52038c`):

```protobuf
message r2g_roominfo {
  message playerinfo {
    int32 uid = 1;                  // Player UID (>0 for occupied human; 0 for Open, Closed, or AI slot)
    bytes nick = 2;                 // Player nickname (UTF-8; empty on AI/Open/Closed slots on live server)
    int32 delay = 3;                // Latency in ms
    bytes card = 4;                 // Player card / title tag (UTF-8)
    int32 side = 5;                 // 0-based faction ID: 0=America..9=Yuri, 10=Spectator, 20=Random, 21=RandomAllies, 22=RandomSoviet
    int32 color = 6;                // Color ID: 0=Yellow..7=Pink, 20=Random
    int32 location = 7;             // Spawn waypoint: 0..7 (0-based -> UI "1".."8"), 20=Random ("???")
    int32 team = 8;                 // Alliance team: 0=Free/No Team, 1=A, 2=B, 3=C, 4=D
    int32 isready = 9;              // 0 = Not Ready, 1 = Ready (including Host's own slot!), 2 = Still In-Game
    int32 isai = 10;                // -1 = Human / Non-AI, 0 = Hard AI, 1 = Normal AI, 2 = Easy AI
    int32 occupied = 11;            // 0 = Open/Empty ("开放"), 1 = Occupied (Human or AI), 2 = Closed ("关闭")
    int32 head = 12;                // Avatar ID
    int32 extratitle = 13;          // Title ID
    int32 extraint = 14;            // Extra flags
    int32 headbadge = 15;           // Badge icon ID
    bytes warning = 16;             // Conduct warning tag on this player (UTF-8)
    repeated int32 recentGameID = 17; // Recent match IDs (used locally by CheckAlly anti-collusion detector)
    int32 ip = 18;                  // Peer IP metadata (0 when relayed via Tunnel)
    int32 ouid = 19;                // Legacy UID
    bytes acco = 20;                // Account identifier tag (UTF-8)
  }
  int32 roomid = 1;
  bytes password = 2;               // UTF-8
  bytes roomname = 3;               // UTF-8
  int32 gamemode = 4;               // Engine variant (@ 0x51f5b4 -> [PageRoom+0x98]): 1 = Classic RA2, 2 = Yuri's Revenge, 4 = GongHui Mod
  int32 roomtype = 5;
  bytes map = 6;                    // Map SHA-1 or filename key (UTF-8)
  bytes mapname = 7;                // Human-readable map title (UTF-8)
  int32 maptype = 8;                // Scenario ruleset mode 1..12 (@ 0x51f554 -> [PageRoom+0x90], e.g. 1 = Standard, 9 = Team Alliance)!
  repeated int32 params = 9;        // 29/30-element rule vector (only populated when datatype == 20 or 21!)
  repeated r2g_roominfo.playerinfo players = 10; // 8 elements when datatype == 20; 1 element when datatype in 0..7; empty when 21/22!
  int32 datatype = 11;              // 0..7 = single-slot delta, 20 = full snapshot, 21 = params-only delta, 22 = map-only delta
  bool isInit = 12;                 // true ONLY on initial room entry (CreateRoom / JoinRoom / Reconnect)
  int32 mapmaxplayers = 13;         // Map max slots (2..8)
  bool isPublic = 14;
  bool isStarted = 15;
  bytes announce = 16;              // Host room announcement banner (UTF-8)
  int32 oldstyle = 17;
  int32 fakeroomid = 18;            // Display room number
}
```

#### CRITICAL `_302RoomInfo` Incremental Merge State Machine & Host Ownership Rules

1. **`datatype` (`tag 11`) Four-Way Incremental Reducer (`0x52a940 -> 0x51d008..0x51d2a4`)**:
   - The live HTPlatform server **does NOT send full 8-slot `r2g_roominfo` snapshots on routine updates**! Every few seconds (e.g. latency refresh) and on every slot/rule/map mutation, it pushes compact `isInit = false` delta frames:
     - **`datatype` in `0..7`** (`0x51d008(slotIndex = datatype)`): **Single-slot incremental update!** `incoming.players` contains **exactly 1 element (`incoming.players[0]`)**, which replaces **`cachedRoom.players[datatype]`** in place (and updates `cachedRoom.fakeroomid` if `incoming.fakeroomid != 0`). All other 7 slots, `roomid`, `roomname`, `map`, `mapname`, `params`, `isPublic`, and `isStarted` in `cachedRoom` MUST remain untouched!
     - **`datatype == 20` (`0x14`, `0x51d2a4`)**: **Full 8-slot room snapshot** (`cachedRoom = incoming`). `isInit == true` on initial room entry (which also triggers `mtype = 105` `c2g_StatusChanged(status = 1, inGaming = false, roomid = roomid)` @ `0x51d4a4`), and `isInit == false` on full refreshes.
     - **`datatype == 21` (`0x15`, `0x51d220`)**: **`params`-only incremental update!** Replaces `cachedRoom.params` with `incoming.params`. `incoming.players` and `incoming.map` are empty and MUST NOT overwrite `cachedRoom`.
     - **`datatype == 22` (`0x16`, `0x51d0d8`)**: **Map / mode incremental update!** Updates `cachedRoom.map`, `cachedRoom.mapname` (when non-empty), `cachedRoom.maptype`, and `cachedRoom.gamemode`. `incoming.players` and `incoming.params` are empty and MUST NOT overwrite `cachedRoom`.
2. **Host Ownership Preservation (`MyClient.isHost` @ `+0x36c` -> `PageRoom.isHost` @ `+0x1d`)**:
   - `CreateRoom` (`0x50e90e`) sets `isHost = true`; `JoinRoom` (`0x521c81`) sets `isHost = false`.
   - Subsequent `isInit == false` `_302RoomInfo` delta packets MUST NEVER clear or recompute `isHosting` from `incoming.players[0]` (for example, when `datatype == 1` arrives carrying only slot 1's `playerinfo`, `incoming.players[0].uid` is slot 1's guest or `0`, NOT the host!). If the host leaves, the server disbands the room via `mtype = 303, eventid = 1` (`"即将解散房间"`).
3. **Exact `playerinfo` Integer Tables & Precedence (`UpdateSinglePlayerSlot` @ `0x51facc..0x52038c`)**:
   - **`occupied` (`field 11`)**: `0` = Open / Empty (`"开放"`), `1` = Occupied (Human or AI), **`2` = Closed (`"关闭"`, `ban.png`)** *(Note: accept `< 0` as legacy closed alias, so `occupied == 2 || occupied < 0` -> `.closed`, `occupied == 0` -> `.empty`, `occupied == 1` -> active human/AI)*.
   - **`isai` (`field 10`)**: **`-1` (`0xFFFFFFFF`) = Human / Non-AI** (sent on human, open, and closed slots on live server!), **`0` = Hard / Brutal AI (`"困难电脑"`)**, **`1` = Normal / Medium AI (`"中等电脑"`)**, **`2` = Easy AI (`"简单电脑"`)**.
   - **Disassembled Precedence (`0x51faf8..0x51fb28`)**: `UpdateSinglePlayerSlot` checks `occupied == 2` (Closed) -> `occupied == 0` (Open) -> `isai in 0..2` (AI, even without checking `uid == 0`!) -> else (`isai == -1`) Human.
   - **`side` (`field 5`, 0-based!)**: `0` = America, `1` = Korea, `2` = France, `3` = Germany, `4` = Great Britain, `5` = Libya, `6` = Iraq, `7` = Cuba, `8` = Russia, `9` = Yuri, **`10` (`0x0A`) = Spectator (`"观战"`)**, **`20` (`0x14`) = Random (`"随机"`)**, **`21` (`0x15`) = Random Allies (`0..4`)**, **`22` (`0x16`) = Random Soviet (`5..8`)**. *(Never clamp `20` to `0..10`!)*
   - **`color` (`field 6`)**: `0` = Yellow, `1` = Red, `2` = Blue, `2`..`7` (`3`=Green, `4`=Orange, `5`=Sky Blue, `6`=Purple, `7`=Pink), **`20` (`0x14`) = Random (`"随机"`)**. *(Never clamp `20` to `0..7`!)*
   - **`location` (`field 7`)**: `0..7` = 0-based map waypoint (displayed `"1".."8"` in UI), **`20` (`0x14`) = Random (`"???"`)** (treat `20` or `< 0` as Random).
   - **`team` (`field 8`)**: `0` = Free / No Team (`"-"`, unallied), `1` = Team A, `2` = Team B, `3` = Team C, `4` = Team D.
4. **CRITICAL `isPublic` (`tag 14`) & `announce` (`tag 16`) Preservation Across Deltas and Password-Protected Public Rooms**:
   - On live HTPlatform, **public hall rooms can have a password** (`roomtype & 0x200 != 0` while `r2g_roominfo.isPublic == true`); only unlisted private rooms have `r2g_roominfo.isPublic == false`.
   - The live gateway routes every `NetBag(mtype = 102)` (`c2g_ChangeParam`) to either the Public Room Manager or the Private Room Manager according to **`c2g_ChangeParam.isPublic` (`tag 5`)** (`SendRoomChangeParam` @ `0x52fca9`).
   - **Mandatory Adapter Rules**:
     1. On `isInit == true` (`datatype == 20`), ALWAYS trust `incoming.isPublic` from the server (`tag 14`); NEVER force `isPublic = false` merely because `!password.isEmpty` or because the user joined via direct room-number lookup!
     2. On all `isInit == false` frames (`datatype` in `0..7`, `21`, `22`, or `datatype == 20` refreshes that omit `tag 14` / `tag 16`), ALWAYS preserve `cachedRoom.isPublic` and `cachedRoom.announce` (updating `announce` when `mtype = 303, eventid = 23` arrives or when `datatype == 20` carries an explicit non-empty `announce`). Mismatched `c2g_ChangeParam.isPublic` causes the live server to silently drop `key = 35` (`Ready`/`Unready`) and `key = 46` (Room Chat)!

#### In-Room Mutation Commands (`NetBag.mtype = 102`, `c2g_ChangeParam`)

Every in-room action sends `c2g_ChangeParam` (`0x52fc80 / 0x52fce8 / 0x52fd90`) with `isPublic = room.isPublic` and `isStarted = room.isStarted`, using the exact disassembled `key` opcodes (`0x517aba..0x51f350`, `0x54c394..0x54cc8c`):

| `key` (Dec / Hex) | Disassembled Call Site | Arguments (`valint1`, `valint2`, `valint3`, `valstr`) | Action Description |
| --- | --- | --- | --- |
| `31` (`0x1F`) | `SideMenuSelect` (`0x51daa4`) | `valint1 = slotIndex (0..7)`, `valint2 = sideId (0..10, 20..22)` | Change own or AI slot faction / random / spectator |
| `32` (`0x20`) | `ColorMenuSelect` (`0x51dcf2`) | `valint1 = slotIndex (0..7)`, `valint2 = colorId (0..7, 20)` | Change own or AI slot color (`20` = Random) |
| `33` (`0x21`) | `LocationMenuSelect` (`0x5188b8`) | `valint1 = slotIndex (0..7)`, `valint2 = locationId (0..7, 20)` | Change own or AI starting waypoint (`20` = Random) |
| `34` (`0x22`) | `TeamMenuSelect` (`0x51a52c`) | `valint1 = slotIndex (0..7)`, `valint2 = teamId (0..4)` | Change own or AI alliance team (`0=Free`, `1..4=A..D`; resets human guest `isready = 0`) |
| `35` (`0x23`) | `Button_StartOrReady` (`0x51b90e`) | `valint1 = mySlotIndex (0..7)`, **`valint2 = 1` (Set Ready) / `valint2 = 0` (Cancel Ready / Unready)** | **Guest** sets **Ready (`valint2 = 1`) / Cancel Ready (`valint2 = 0`)** (`valint2` is target boolean `0/1`, NOT a `valint2 = 1` flip-flop!) |
| `36` (`0x24`) | `ChangeMap` / `ModeSelect` (`0x51bbf8` / `0x51c038` / `0x51c094` / `0x51f350`) | `valstr = mapKey`, **`valint1 = mapMode (1..12 ruleset mode -> tag 8 maptype)`**, **`valint2 = gameMode (1=RA2, 2=YR, 4=GH -> tag 4 gamemode)`**, **`valint3 = mapMaxPlayers (2..8 or 0)`** | **Host** changes selected room map, scenario ruleset mode (`1..12`), or engine variant (`1/2/4`) |
| `38` (`0x26`) | `NickMenuSelect` (`0x51a636`) | `valint1 = slotIndex (0..7)`, `valint2 = actionCode (1..5)`: **`1` = Open slot** (also removes AI or kicks human -> `occupied=0`), **`2` = Close slot** (also removes AI or kicks human -> `occupied=2`), **`3` = Add Easy AI (`isai=2`)**, **`4` = Add Normal AI (`isai=1`)**, **`5` = Add Hard AI (`isai=0`)** | **Host** slot management (open/close/AI/kick) |
| `39` (`0x27`) | `OnParamsCheckEvent` (`0x5195dd`) | `valint1 = paramIndex (0..25)`, `valint2 = 0 or 1` | **Host** toggles boolean/checkbox rule `params[paramIndex]` |
| `40` (`0x28`) | `OnParamsComboSelect` (`0x51b7c3`) | `valint1 = paramIndex (26..28)`, `valint2 = newValue` | **Host** changes numeric dropdown rule (`UnitCount` / `Credits` / `GameSpeed`) — **NOT Start Match!** |
| `42` (`0x2A`) | `_303RoomEvent` `eventid=11` (`0x562f7c` / `0x52b754`) | `1P vs AI` (`eventint<=1`): `valstr = "0"`, `valint1 = isAres (0)`, `valint2 = 0`; `2P..8P` (`eventint>1`): `valstr = UTF8(trimmedTunnelHttpBody)`, `valint1 = isAres (0)`, `valint2 = tunnelIndex (0=primary, 1=backup)` | **Host** completes **Step 2 of Start Match Handshake** after `mtype = 303, eventid = 11` -> server broadcasts `mtype = 305` (`r2g_gameStart`)! |
| `43` (`0x2B`) | `Button_StartOrReady` (`0x51bb34`) | `valint1 = isAres (0 on iPad)`, `valint2 = 0` | **Host** initiates **Step 1 of Start Match** -> server replies with `mtype = 303, eventid = 11` pre-launch challenge (or `eventid = 7..10/15/29` rejection)! |
| `44` (`0x2C`) | `OnMapLoaded` (`0x51f25f`) | `valstr = mapDisplayName`, `valint1 = mapMaxPlayers (2..8)`, `valint2 = hasCustomINI (0/1)`, `valint3 = isAres (0/1)` | **Host** syncs parsed map player limit & flags (server closes slots `>= mapMaxPlayers` to `occupied=2`) |
| `45` (`0x2D`) | `GameEnd` / `ReturnRoom` (`0x517aba`) | `valint1 = 0`, `valint2 = 0` | Notify server that match process exited and player returned to room |
| `46` (`0x2E`) | `TextBox_ChatInput_OnEnter` (`0x518277`) | `valstr = chatBytes (UTF-8, <= 30 chars)` | Send in-room text chat message (`2.0s` cooldown -> `303 eventid = 16`) |
| `49` (`0x31`) | `SetRoomAnnounce` (`0x54c4a9`) | `valstr = announceBytes (UTF-8, <= 20 chars)` | **Host** (VIP) updates room announcement banner (`-> 303 eventid = 23`) |
| `50` (`0x32`) | `CloseOtherSlot` (`0x54c818`) | *(no extra args)* | **Host** closes all currently empty slots (`occupied: 0 -> 2`) in one click |
| `52` (`0x34`) | `PrivateToPublic` (`0x54cc8c`) | *(no extra args)* | **Host** converts a private room into a public hall room |

#### Guest Ready / Cancel Ready (`Unready`) Contract (`key = 35` & `key = 31..34`), Complete `_303RoomEvent` (`1..29`) Table, Room Announcement (`key = 49` / `eventid = 23`) & Room Chat (`key = 46` / `eventid = 16`)

1. **Guest `Ready` & `Cancel Ready` (`Unready`) Wire Contract (`Button_StartOrReady` @ `0x51b7e0..0x51b913`, `InitButtons` @ `0x51faac..0x51fac9`, `UpdateSinglePlayerSlot` @ `0x51ffde..0x520090`, and all 15 `SendRoomChangeParam` sites @ `0x517ac1..0x562f86`)**:
   - **Instruction-Level Disassembly Proof**:
     - Across the entire `HTEsport.Client.exe` binary, the strings `"取消准备"` and `"已准备"` **do not exist** (`0` UTF-16 / UTF-8 occurrences). In `InitButtons` (`0x51faac..0x51fac9`), a guest's primary button `[esi + 0x68]` is permanently labeled `'准备'` (`0x2a2c318`), and `UpdateSinglePlayerSlot` (`0x51ffde..0x520090`) renders `player.isready` (`[ebx + 0x34]`) strictly as a 3-state slot icon (`0` -> `ImageList[12]` blank, `1` -> `ImageList[10]` checkmark, `2` -> `ImageList[11]` in-game/crown) without disabling `[esi + 0x68]`.
     - Exhaustive scan of all 15 `SendRoomChangeParam` (`0x52fc80 / 0x52fce8 / 0x52fd90`, `mtype = 102`) call sites (`keys 31..36, 38..40, 42..46, 49, 50, 52`; `key = 37` is unused) confirms `0x51b90e` is the **sole** `key = 35` (`0x23`) call site in the Windows client. After checking `!mapDownloading` (`[esi + 0x22] == 0` @ `0x51b856`) and ARES eligibility (`0x51b860`), `0x51b8f5..0x51b90e` unconditionally sends `c2g_ChangeParam(key = 35, valint1 = mySlotIndex, valint2 = 1, isPublic = room.isPublic, isStarted = room.isStarted)`.
   - **Live Server Semantics & Why `v0.3.80` `Unready` Timed Out**:
     - **CRITICAL CORRECTION TO v1.6**: On the live HTPlatform server (`svr.htplat.com:17411` / `39.107.112.123:17411`), **`key = 35, valint2 = 1` is an IDEMPOTENT `Set Ready` (`isready = 1`), NOT a server-side boolean flip-flop!** Sending `key = 35, valint1 = mySlotIndex, valint2 = 1` when `player.isready` is already `1` leaves `isready == 1` unchanged and emits **no** `_302RoomInfo` delta, causing any `setReady(false)` waiter expecting `isready == 0` to fail with `Timed out`!
   - **Authoritative Live-Verified iPadOS `setReady(_ ready: Bool)` Wire Contract (Verified Live on `39.107.112.123:17411` `rid=534713`)**:
     - **Set Ready (`ready == true`)**: Send `NetBag(mtype = 102)` -> `c2g_ChangeParam(key = 35, valint1 = mySlotIndex [0..7], valint2 = 1, isPublic = room.isPublic, isStarted = room.isStarted)`. Server broadcasts `mtype = 302, datatype = mySlotIndex, isInit = false, players = [updatedSlot (isready = 1)]`.
     - **Cancel Ready (`ready == false`)**: Send `NetBag(mtype = 102)` -> `c2g_ChangeParam(key = 35, valint1 = mySlotIndex [0..7], valint2 = 0, isPublic = room.isPublic, isStarted = room.isStarted)` (including on retry timers!). Live server immediately sets `player.isready = 0` and broadcasts `mtype = 302, datatype = mySlotIndex, isInit = false, players = [updatedSlot (isready = 0)]`. *(Note: modifying any own-slot attribute via `key = 31..34` also resets `player.isready = 0` on the server.)*

2. **Complete `_303RoomEvent` (`mtype = 303`, `r2g_roomevent`) Jump Table Reference (`0x52aa50`, Table `0x0230abe8`, Base `0x52aa66`, `eventid = 1..29`)**:
   - `eventid = 1` (`0x52bba7`): Host disbanded room (`"房主已经解散房间！"`) -> `c2g_StatusChanged(0)` + exit room.
   - `eventid = 2` (`0x52ba0e` / `0x52bb2b`): Removed from room — `eventint == 0`: kicked by host (`"您被房主请出了房间！"`); `eventint != 0`: squeezed out by lower map slot cap (`"房间位置超限，您被挤出房间！"`).
   - `eventid = 3` (`0x52b999`): Room idle disband timer extended (`"房间解散时间已延长！"`).
   - `eventid = 4, 5, 6` (`0x52bcb2`): Explicit no-op (`ret`).
   - `eventid = 7` (`0x52b90d`): Start rejected — duplicate spawn location (`"无法开始，位置重复！"`).
   - `eventid = 8` (`0x52b881`): Start rejected — duplicate color (`"无法开始，颜色重复！"`).
   - `eventid = 9` (`0x52b7f5`): Start rejected — duplicate faction (`"无法开始，国家重复！"`).
   - `eventid = 10` (`0x52b763`): Start rejected — unready human guest (`"无法开始，有用户未准备！"`).
   - `eventid = 11` (`0x52b48c`): Two-step match launch pre-handshake (`eventint <= 1` -> `key = 42, valstr = "0"`; `eventint > 1` -> HTTP `/request` tunnel allocation -> `key = 42`).
   - `eventid = 12` (`0x52b47d`): Match starting toast (`"游戏即将开始"`).
   - `eventid = 13` (`0x52b408`): Join rejected — room full or already in game (`"房间已满，或已经开始！"`).
   - `eventid = 14` (`0x52b393`): Join rejected — room not found (`"房间不存在！"`).
   - `eventid = 15` (`0x52b301`): Start rejected — active players exceed map capacity (`"玩家过多，地图位置不足！"`).
   - `eventid = 16` (`0x52b1e0`): In-room chat / system notice (`eventtext` = UTF-8 body, `eventtext2` = UTF-8 sender nick; or hall broadcast invite when `!isInRoom && eventint > 0 && eventint3 > 0`).
   - `eventid = 17` (`0x52b136 -> 0x51c59c`): Room anti-idle image CAPTCHA challenge (`eventtext` carries raw image bytes).
   - `eventid = 18` (`0x52b01a`): Room disband extension result (`eventint == 1` -> `"房间解散延期成功！"`, else `"房间解散延期失败！"`).
   - `eventid = 19` (`0x52afa5`): Join rejected — previously kicked or blacklisted by host (`"您曾被踢出，或处于房主的黑名单中！"`).
   - `eventid = 20` (`0x52af75 -> 0x517874`): Live EXP score refresh (`eventint` = updated `experience`).
   - `eventid = 21` (`0x52af00`): Join rejected — wrong room password (`"房间密码有误！"`).
   - `eventid = 22` (`0x52aea9`): Auxiliary room UI delegate callback (`[0x28dd97c] + 0x14`).
   - `eventid = 23` (`0x52ad7b -> 0x51c750`): Room announcement banner broadcast (`eventtext` = UTF-8 announcement).
   - `eventid = 24` (`0x52ac88`): Map faction-ban conflict alert (`eventint == 1` -> `"无法为这个地图同时禁用法国、尤里、韩国！"`, else `"无法为这个地图同时禁用法国、韩国！"`).
   - `eventid = 25` (`0x52ac71 -> 0x5434f0`): Create-room compliance callback (`eventint == 1`).
   - `eventid = 26` (`0x52abfc`): Join rejected — below host's `expLimit` (`"由于房主的等级限制，您无法加入该房间！"`).
   - `eventid = 27` (`0x52aba5`): Auxiliary room UI delegate callback (`[0x28dd97c] + 0x18`).
   - `eventid = 28` (`0x52ab30`): Room about to disband warning (`"房间即将解散，点击输入验证码延期。"`).
   - `eventid = 29` (`0x52aabb`): Selected map is disabled on platform (`"地图被禁用！"`).

3. **Room Announcement (`_302` `tag 16`, `key = 49`, `_303` `eventid = 23`)**:
   - **Initial Load**: `r2g_roominfo.announce` (`tag 16`, UTF-8 `bytes`) arrives in `mtype = 302, datatype = 20` (`0x51d4ae..0x51d582`) and MUST be preserved across all subsequent `datatype != 20` (`0..7`, `21`, `22`) delta frames.
   - **Host Set Announcement (`0x54c3d0..0x54c505`)**: Host (with active VIP) sends `NetBag(mtype = 102)` -> `c2g_ChangeParam(key = 49 [0x31], valstr = UTF-8 text <= 20 characters, isPublic = room.isPublic, isStarted = room.isStarted)`.
   - **Live Broadcast (`0x52ad7b..0x52aea4` -> `PageRoom.SetAnnounceText` @ `0x51c750`)**: Server pushes `NetBagReturn(mtype = 303)` -> `r2g_roomevent(eventid = 23 [0x17], eventtext = UTF-8 newAnnouncement [tag 2])` to all room members.

4. **In-Room Chat (`key = 46` <-> `_303` `eventid = 16`)**:
   - **Outgoing Send (`0x518134..0x518307`)**:
     - Reject empty strings or muted accounts (`muteRemainMatch > 0 || muteRemainTime > now`).
     - Truncate message text to **`<= 30` Unicode characters** (`0x518200: cmp dword ptr [eax+4], 0x1e` -> `Substring(0, 30)`).
     - Enforce a **`2.0s` (`20,000,000` DateTime ticks @ `0x51823e`)** anti-spam cooldown between consecutive sends.
     - Transmit `NetBag(mtype = 102)` -> `c2g_ChangeParam(key = 46 [0x2E], valstr = UTF-8 messageText, isPublic = room.isPublic, isStarted = room.isStarted)`.
   - **Incoming Push (`0x52b289..0x52b2fc` -> `PageRoom.AddChatMessage` @ `0x51c6c0..0x51c74d`)**:
     - Arrives via `NetBagReturn(mtype = 303)` unpacking to `r2g_roomevent` with **`eventid = 16` (`0x10`)**:
       - **`eventtext` (`tag 2`, UTF-8 `bytes`)**: **Raw chat message body** (NOT prefixed with `"nick:"` on the live server! For backward compatibility with older mocks, if `eventtext2` is non-empty and `eventtext` begins with `"\(eventtext2):"`, strip that duplicate prefix once; otherwise display `eventtext` verbatim).
       - **`eventtext2` (`tag 4`, UTF-8 `bytes`)**: **Sender's display nickname**. When non-empty, `AddChatMessage` (`0x51c703`) formats `<senderNickname>: <messageText>`; when `eventtext2` is empty, the event is a **system room notice** (`isSystem = true`).
       - **`eventint` (`tag 3`, `int32`)**: Optional sender UID (`0` when omitted on live server). When `isInRoom == true`, every `eventid = 16` frame is an in-room chat/notice item (distinct from hall broadcast invites received only when `!isInRoom && eventint > 0 && eventint3 > 0`).

#### Leaving or Disbanding a Room (`mtype = 104`, `c2g_NotifyMessage`)

- Verified at `0x52fe34` (`SendQuitRoomMsg`): Sends `NetBag(mtype = 104)` with `c2g_NotifyMessage(datatype = 1, isPublic = room.isPublic, isStarted = room.isStarted)`, followed immediately by `NetBag(mtype = 105, c2g_StatusChanged(status = 0, inGaming = false, roomid = 0))`.
- If the sender is the room host and no successor remains (or host confirms disband), the server disbands the room and notifies peers via `mtype = 303` (`r2g_roomevent`).

### 3.5 Map Download URL Rules (`RA2MapDownloader`), `.ra2mp` DES-ECB / Zlib Container & Scenario INI Validation

Verified instruction-by-instruction in `RA2MapDownloader` (`0x5622e0..0x562768`, `0x5265b4..0x526963`), `RA2SpawnLoader.CheckRa2mpFileLeagle` (`0x526b40..0x526f43`), `RA2SpawnLoader.MakeMap` (`0x526f50..0x5275f5`), `SharpCompress` archive wrappers (`0x52e56c..0x52ea20`, `0x6397e8`), and the DES-ECB / Zlib codec (`0x522810..0x522db7`):

1. **Exact Three-Way Map Download URL Construction (`0x5622e0..0x562768`, `0x5267b0..0x526963`)**:
   - **Authoritative Base URL**: `UpdateData.MapURL` (`field 4` from `mtype = 306`, live value `https://mapdown.htplat.com/`; static fallbacks `http://nmap.ra2ol.com/` and `http://8.140.28.142:91/` @ `0x514380`, `0x5267a4`). Ensure trailing `/`.
   - **Case 1 — Official 40-char Hex Map Key (`mapKey.Length == 0x28` @ `0x562307`, `0x562516..0x562557`)**:
     - Official maps are indexed by a 40-hex-character key (`173` entries in `RA2/INI2/nmap.ini` + `aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa` = **`174` official keys total**).
     - **Complete Disassembly & Empirical Proof of Missing `RA2\Map\Official\` Behavior on Windows**:
       - Windows separates two directories (`0x512604`):
         1. `GamePath` (`HTRA2Game`, user's Westwood RA2/YR directory containing `ra2.mix`, `ra2md.mix`, `gamemd-spawn.exe`, etc.) — contains **zero** `RA2\Map\Official\` files.
         2. `AppDir` (`HTEsport.Client` directory unpacked from `https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe`) — `app/RA2/Map/Official/` contains `173` `thumb_<40hex>.jpg` thumbnails (`7.7 MB`) plus **only `2` extensionless base map INIs (`363 KB` total)**:
            - `e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde` (`冰天雪地 [8]`, **`246,957 B`**, `CRC32_IEEE = 0x1d78194a`, actual `SHA-1 = dbbb4d71b11a33202d19be8448cc8d7e8f08bc00`)
            - `aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa` (**`116,383 B`**, `CRC32_IEEE = 0xbc483ab8`, actual `SHA-1 = ef8ae0dc3dd08e26a558323faf21b28910419081`)
       - Neither `mtype = 306` `UpdateData` (`16` `.7z` packages audited, `0` map files) nor `_311MapDataRecv` (`0x52cbbc`, `mtype = 107 -> 311` `g2c_MapData`, which carries only map-picker catalog metadata `mapName`, `mapFile`, `rid` and zero map bytes) transfers official map files, and there is zero P2P map transfer in `HTEsport.Client.exe` or `gamemd-spawn.exe`.
       - `RA2MapDownloader.MoveNext` (`0x5622ac..0x562930`) has **only 3 branches**: `len == 40` -> checks `AppDir\RA2\Map\Official\<key>`, else downloads `<MapURL><key>.7z`; `.ra2mp` -> `<MapURL><key>`; `.yrm` -> `<MapURL><key>`.
       - Across all `174` official 40-char keys on `https://mapdown.htplat.com/<key>.7z` and `http://8.140.28.142:91/<key>.7z`, **`172 / 174` return `HTTP 200` `.7z` archives** (including `bbf27e9f274138420a67925c771aa6aad5792306` `北极圈 [8]`, raw `271,376 B`), while `e9536a6e...` and `aaaaaaaa...` return **`HTTP 404` across all 7 HTPlatform/RA2OL hosts x 5 suffixes (`70` URLs tested)**.
       - Consequently, on Windows PC, if a user deletes `AppDir\RA2\Map\Official\e9536a6e...` or `aaaaaaaa...`, `RA2MapDownloader` catches the `404` `HttpRequestException` (`0x5627f4..0x562857`), logs it (`0x52df68`), and leaves the file absent; at match start, `MakeMap` (`0x527580 -> File.Copy` @ `0x5275ba`) throws `FileNotFoundException`, caught at `0x52bfa5..0x52bfde` (`"无法开始游戏，请检查网络连接或稍后再试！"`), aborting launch on Windows as well.
     - **Pure-Code `.ipa` Zero-Bundled Official Map Resolution Order on iPadOS**:
       - **NEVER bundle any `RA2Assets/Map/Official/` files inside the `.ipa`!** Instead, resolve 40-char official keys in strict order:
         1. **User-supplied external game asset directory** (`<gameDir>/Map/Official/<40-char-key>` and `<gameDir>/RA2/Map/Official/<40-char-key>`, inside the user's imported `Documents/RA2/` directory alongside `ra2.mix` / `ra2md.mix`, completely outside `.ipa`)
         2. **Validated sandbox disk cache** `Library/Caches/RA2/HTMaps/<40-char-key>.map` (evicting any corrupt HTML/archive or polluted Westwood `.mix` digest)
         3. **Online Map CDN** `<MapURL><40-char-key>.7z` with mandatory per-file failover to **`http://8.140.28.142:91/<40-char-key>.7z`** (plus `<MapURL><40-char-key>.map` secondary fallback strictly for offline mock servers)
         4. **On-Demand Official Installer `HTTP 206 Range` Extraction (`https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe`, Pure-Code Zero-Bundled Out-of-the-Box Support)**:
            - Exclusively for the `2` CDN-unhosted 40-char official keys (`aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa` and `e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde` `冰天雪地 [8]`), when Steps 1..3 miss/404, issue an `HTTP GET` to **`https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe`** with header **`Range: bytes=845824-21359999`** (`HTTP 206 Partial Content`, `20,514,176 B` compressed slice):
              - Verify bytes `0..3` (`845824..845827`) equal the 4-byte Inno Setup stream magic **`"zlb\x1a"`** (`7A 6C 62 1A`).
              - Bytes `4..8` (`845828..845832`) are the standard 5-byte raw **LZMA1** properties + dictionary header **`5d 00 00 80 00`** (`props = 0x5d` -> `lc = 3, lp = 0, pb = 2`; `dictSize = 0x00800000` = `8 MiB`), followed immediately at byte `9` (`845833`) by the contiguous raw LZMA1 stream (zero Inno block-CRC interleaving).
              - Stream-decompress up to uncompressed offset **`48,266,812` bytes** (discarding/sliding prefix bytes `< 47,903,472` to keep peak RAM minimal) and extract both official maps in one pass:
                - `out[47903472 ..< 48019855]` -> `aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa` (**`116,383 B`**, `CRC32_IEEE == 0xbc483ab8`)
                - `out[48019855 ..< 48266812]` -> `e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde` (**`246,957 B`**, `CRC32_IEEE == 0x1d78194a`)
              - Enforce `CRC32_IEEE` and `is_valid_ra2_map_ini` verification on both slices and atomically persist both to `Library/Caches/RA2/HTMaps/<40-char-key>.map` so subsequent rooms hit Step 2 instantly in `0 ms` while keeping `.ipa` 100% pure code (`0` bundled assets).
         5. **Explicit Missing-Map Diagnostic & `setReady(true)` Hard Block (Zero `.mix` Fallback)**: If map resolution still fails (including `.assetsUnavailable` or `.networkError`), `setReady(true)` MUST fail and block sending `key = 35` so a map-missing guest never marks themselves Ready and causes a host-side loading timeout disconnect!
       - **TWO CRITICAL CACHING & MIX ISOLATION INVARIANTS**:
         1. **NEVER Fall Back to Westwood `RA2MixCatalog` (`multimd.mix` / `multi.mix`) for HTPlatform Rooms**: `0 / 173` official `nmap.ini` maps match original Westwood `.mix` map SHA-1s (`HTPlatform` ships re-saved/fixed official scenarios). Using a `.mix` map produces a guaranteed `CRC32_IEEE(mp.dat)` mismatch against Windows PCs.
         2. **NEVER Enforce `SHA1(rawBaseMap) == 40-char mapKey`**: Over `90%` of live CDN `.7z` official maps (`14 / 15` 8-player official maps, plus `e9536a6e...` and `aaaaaaaa...`) were modified by HTPlatform after their permanent 40-char ID was assigned, so `SHA1(rawBaseMap) != mapKey` is normal! Only evict a cached map when it fails `is_valid_ra2_map_ini` or matches a polluted original Westwood `.mix` map digest.
   - **Case 2 — Custom `.ra2mp` Package (`mapKey.EndsWith(".ra2mp")` @ `0x56238d`, `0x562604..0x562642`)**:
     - On live HTPlatform, `r2g_roominfo.map` and `r2g_gameStart.map` for custom maps **already carry the `.ra2mp` extension** (e.g. `"foo.ra2mp"`).
     - The official client requests **`<MapURL><mapKey>` verbatim** (e.g. `https://mapdown.htplat.com/foo.ra2mp`) — **NEVER** append `.map` (`foo.ra2mp.map`) or a second `.ra2mp` (`foo.ra2mp.ra2mp`) when `mapKey` already ends in `.ra2mp`! *(Only append `.ra2mp` when resolving a bare non-SHA-1 stem that has no `.ra2mp`/`.yrm`/`.map` extension.)*
   - **Case 3 — Custom `.yrm` Map (`mapKey.EndsWith(".yrm")` @ `0x562412`, `0x5626e7..0x562725`)**:
     - `mapKey` already ends in `.yrm`; request **`<MapURL><mapKey>` verbatim** (extracting if PKZIP/7z-wrapped, otherwise plain scenario INI).
   - **Forbidden Legacy `Map.aspx` Fallback**:
     - `HTEsport.Client.exe` `1.1.1.0` contains **zero** `Map.aspx` URLs. Querying `https://map.ra2ol.com/Map.aspx?fn=<mapKey>` returns HTTP `200` with a `3,647 B` non-INI HTML/error body, which corrupts `mp.dat` and triggers `IsoMapPack5::Read` failure -> `caller_ret=0x0063ff50` (`PlayerPtr == NULL`) crash in `gamemd-spawn.exe`. Clients MUST NOT query `Map.aspx`.

2. **Outer `.ra2mp` Archive & Inner `3.txt` / `1.txt` Format (`0x526b40..0x527575`)**:
   - **Outer Container**: Standard **unencrypted** PKZIP (`50 4B 03 04`, Store method `0` or DEFLATE method `8`; or 7z via `SharpCompress.Archives.ArchiveFactory.Open(path, ReaderOptions = null)` @ `0x52e56c` -> `0x6397e8`, **no archive password**).
   - **Inner Entries**:
     - **`3.txt`** (optional metadata INI):
       - `[basic] Ra2mpVer` (`0x527310`): Format version string; **defaults to `"V2"`** whenever `3.txt` or `Ra2mpVer` is absent!
       - `[basic] Ares` (`0x527b3a`): Non-zero integer means the map requires Ares DLL (`gamemd-ares`) and MUST be rejected cleanly with an English error on iPadOS.
     - **`1.txt`** (mandatory map scenario payload):
       - When `Ra2mpVer` is `"V2"` or `"V3"` (`0x527330..0x5273f1`): encrypted with static password **`"Ra2mpMAP!"`** (`GetRa2mpPassword` @ `0x522810` -> UTF-16 string literal @ `0x29b3c74`, 8-byte DES key `CE 86 4C B6 0E B2 82 0A`).
       - When `Ra2mpVer` is **`"V4"`, `"V5"`, or `"V6"`** (`HTEsport.Client.exe` `0x5273fc..0x52756f` + unpacked `Binkw64.dll` `0x1001f7b0..0x1001fc50`, `.rdata` `0x10044441..0x100444fe`): `HTEsport.Client.exe` copies `1.txt` verbatim to `\mp.dat` and writes `[Settings] pack=V4` (or `V5`/`V6`) + `CINI=<csv>` into `spawn.ini`, delegating decryption and `CINI=` merging 100% to `Binkw64.dll` `CreateFileA`/`ReadFile` hooks (`gamemd-spawn.exe` itself has zero `pack=` or `CINI=` logic!). `1.txt` uses the **exact same outer DES-ECB framing** (`[uint32_le(len(stage1))] + stage1 + zero_pad_8B` with XOR-fold + bit-reversed 8-byte DES key) and inner EasyLanguage zlib container (`[uint32_le magic = 0x033e0f0d][uint32_le uncomp_len][RFC 1950 zlib]` @ `0x1001f86c`):
         - **`Ra2mpVer == "V4"`**: password **`"!qP6)93z"`** -> 8-byte DES key **`84 8E 0A 6C 94 9C CC 5E`**
         - **`Ra2mpVer == "V5"`**: password **`"9-Pm6!pQ"`** -> 8-byte DES key **`9C B4 0A B6 6C 84 0E 8A`**
         - **`Ra2mpVer == "V6"`**: password **`"!W5]j0Um"`** -> 8-byte DES key **`84 EA AC BA 56 0C AA B6`**
       - Otherwise (`"V1"`, etc.): `1.txt` is **plaintext**.
       - **CRITICAL `FF FE` Fake BOM Rule (`0x5273b6..0x5273de` + `0x527620`)**: When a decrypted `V2`/`V3` `1.txt` starts with `0xFF 0xFE` (and contains no UTF-16LE `0x00` bytes), it is an **anti-editor fake BOM over `GB2312` bytes**, NOT UTF-16LE! `HTEsport.Client.exe` runs byte-level comment stripper `0x527620` (on byte `0x3B` `';'`, skips bytes up to `0x0A` `'\n'` while preserving `0x0A`), skips the 2-byte `0xFF 0xFE` prefix (`MemoryStream.Write(arr, 2, len - 2)`), and parses the stream as **`GB2312` (`CP936`)**!
     - **Optional `.ra2mp` Entries (`ck1i.txt` / `ck2i.txt` / `i<N>.ini` @ `0x5271a0..0x52754e`, `0x528a34..0x528c0f`) & `Binkw64.dll` `CINI=` Serializer (`V4`/`V5`/`V6`)**:
       - **CRITICAL FOR `V2` / `V3` `mp.dat` CRC32 PARITY**: At `0x527443`, `MakeMap` calls `BuildIniList(this, workDir = null)` (`xor edx, edx`). Because `workDir == null` (`0x528a55`, `0x528abe`, `0x528b06`), **`HTEsport.Client.exe` NEVER merges `ck1i.txt`, `ck2i.txt`, or `i<N>.ini` into `mp.dat` for `Ra2mpVer = V2 / V3` maps!** Merging them into a `V2`/`V3` `mp.dat` would mismatch Windows PC `CRC32_IEEE(mp.dat)`.
       - **`V4` / `V5` / `V6` `CINI=` List & 4-Point `Binkw64.dll` Merger (`0x5274aa`, `0x1001f8a0..0x1001fc50`)**: When `Ra2mpVer` is `"V4"` / `"V5"` / `"V6"`, `BuildIniList(this, ra2Dir)` collects `ck1i.txt` (`params[18] % 2 == 1`), `ck2i.txt` (`params[19] % 2 == 1`), **`i<params[29] + 1>.ini`** (`0x528b29..0x528b39`: **0-based index `29`**, NOT `params[24]`!) followed by the active `RA2\INI2\*.ini` overlays into `[Settings] CINI=`. On Windows, `Binkw64.dll` decrypts `mp.dat` (`magic == 0x033e0f0d`) and merges every `CINI=` file in order before `gamemd-spawn.exe` (`0x00b7ba6c`) hashes `mp.dat`, using `Binkw64.dll`'s serializer which differs from `V2`/`V3` C# `IniFile` (`0x5edf00`) in **4 exact byte rules** (verified bit-for-bit against Wine `/proc/<pid>/mem` `[0x00bb3440]`):
         1. **No blank line between sections & single `\r\n` at EOF**: Sections are joined with a single `\r\n` (no extra blank line after each section) and the file ends with a single `\r\n` (instead of C# `IniFile`'s `\r\n\r\n\r\n`).
         2. **Skip empty sections**: Any `[Section]` with `0` valid key-value lines emits no section header.
         3. **Trim `key` only, preserve `val` whitespace**: After stripping `';'` comments, only the left-hand `key` before `'='` is trimmed; the right-hand `val` preserves leading/trailing spaces verbatim.
         4. **Distinct `+=` keys, case-sensitive section order, in-place regular key overwrite, `GB2312`/`CP936` encoding**: Multiple `+=` lines in a section remain distinct; existing case-sensitive sections and regular keys are updated in-place. On iPadOS (no `Binkw64.dll`), NEVER write `pack=` or `CINI=` to `spawn.ini`; pre-merge the `V4`/`V5`/`V6` plaintext `mp.dat` directly using these 4 rules!
     - **Role of `"159-*3PL"` (`0x527483`, Wine-Verified with Native `Binkw64.dll`)**:
       - `"159-*3PL"` is **NOT** the `.ra2mp` archive/download password! On Windows, after `HTEsport.Client.exe` decrypts `1.txt` using `"Ra2mpMAP!"` and merges `RA2\INI2\*.ini` via `0x528d40` into plaintext `mpDatBytes`, it calls `EEncrypt(mpDatBytes, "159-*3PL")` (`0x527483` -> `0x522c58`, DES key `8C AC 9C B4 54 CC 0A 32`) and writes `pack=V2`/`V3` into `spawn.ini`; live Wine 10.0 memory & packet inspection of native `Binkw64.dll` (`5,128,552 B`) + `HTEsport.dll` (`632,680 B`) confirms `Binkw64.dll` hooks `CreateFileA`/`ReadFile` to transparently decrypt `mp.dat` back to exact-length plaintext `mpDatBytes` in memory before `gamemd-spawn.exe` (`0x00b7ba6c`) computes `CRC32_IEEE(0, plaintext_mp_dat)` (`987` frames `Wine <-> ra2_aot_runner` with `WSOCK32.dll!ord#7 = 0`). **On iPadOS (no `Binkw64.dll`), NEVER re-encrypt `mp.dat` with `"159-*3PL"` and NEVER emit `pack=` in `spawn.ini`; write the exact `IniFile` (`0x5edf00`) `GB2312` plaintext output directly to `mp.dat`.**

3. **Exact `"Ra2mpMAP!"` 64-Bit DES-ECB Key Derivation & `V2` / `V3` Decryption (`0x522810..0x522db7`)**:
   - **8-Byte Key Derivation (`0x522a20` + `0x522860`)**:
     1. Zero-initialize `uint8_t acc[8] = {0}`; for each character byte `pw[i]` of the ASCII password (`i = 0..len-1`), compute `acc[i % 8] ^= pw[i]`.
     2. Bit-reverse each byte (`b7..b0 -> b0..b7`): `key[j] = bit_reverse_8(acc[j])` for `j = 0..7`.
     3. For **`"Ra2mpMAP!"`** (`52 61 32 6D 70 4D 41 50 21`, `acc[0] = 0x52 ^ 0x21 = 0x73`, `acc = 73 61 32 6D 70 4D 41 50`):
        **Exact 8-byte DES key = `CE 86 4C B6 0E B2 82 0A`**.
        *(For reference, Windows-only `"159-*3PL"` derives `8C AC 9C B4 54 CC 0A 32`.)*
   - **DES-ECB Framing (`EDecrypt` @ `0x522a7c`, `decrypt` @ `0x522bf4`, `encrypt` @ `0x522c58`)**:
     - Cipher: Standard FIPS 46-3 **64-bit DES in ECB mode** (`CipherMode.ECB = 2`, `PaddingMode.Zeros = 3`, 8-byte block size, no IV).
     - Encryption prepends `uint32_le(len(stage1))` to `stage1`, zero-pads to an 8-byte multiple, and runs DES-ECB encrypt.
     - Decryption runs DES-ECB decrypt on `1.txt` -> `dec`, reads `L1 = uint32_le(dec[0..4])` (`0 <= L1 <= len(dec) - 4`), and slices `stage1 = dec[4 : 4 + L1]`.
   - **`V2` vs `V3` vs `V4`/`V5`/`V6` Inner Payload (`0x527358..0x5273f1`, `0x522d70` -> `0x522c98`, `Binkw64.dll` @ `0x1001f86c`)**:
     - **`Ra2mpVer == "V2"`**: `stage1` is directly the uncompressed scenario INI byte stream (`mapBytes = stage1`).
     - **`Ra2mpVer == "V3"`**: `stage1` has an 8-byte header followed by an RFC 1950 `zlib` stream (`0x78 0x9C` / `0x78 0xDA`):
       - `stage1[0..4]`: 4-byte tag/header (`uint32_le`).
       - `stage1[4..8]`: `uncompressedLen` (`uint32_le`).
       - `stage1[8..]`: RFC 1950 zlib-compressed scenario INI bytes (`zlib.decompress(stage1[8:])` MUST yield `uncompressedLen` bytes).
     - **`Ra2mpVer == "V4"` / `"V5"` / `"V6"`**: Identical 8-byte header + RFC 1950 `zlib` stream as `"V3"`, except **`stage1[0..4]` MUST equal `uint32_le` magic `0x033e0f0d`** (`0D 0F 3E 03`; otherwise `Binkw64.dll` rejects the payload and truncates `mp.dat` to `0` bytes).

4. **Mandatory Scenario INI Validation & Corrupt-Cache Self-Healing**:
   - Before writing any downloaded map to `Library/Caches/RA2/HTMaps/` or `mp.dat` — **and whenever reading an existing cached file from `Library/Caches/RA2/HTMaps/`** — the adapter MUST verify that the decoded text is a valid RA2/YR scenario INI containing **`[Map]`** and **`[IsoMapPack5]`** (or **`[Map]`**, **`[Basic]`**, and **`[Waypoints]`**), and MUST reject PKZIP/7z headers or HTML/XML responses.
   - If a cached file fails validation (e.g. a historical `3,647 B` corrupt cache entry from an older build), the adapter MUST automatically delete the corrupt cache file and re-download/unpack cleanly.

### 3.6 Two-Step Match Launch Handshake (`key = 43` -> `303 eventid = 11` -> `key = 42` -> `305 r2g_gameStart`), `spawn.ini` & UDP Tunnel Relay

Verified instruction-by-instruction in `_303RoomEvent` (`0x52aa50` -> jump table `0x0230abe8` -> `eventid = 11` @ `0x52b48c..0x52b75e`, single-player UI callback @ `0x562f24..0x562f86`, and multiplayer async tunnel allocator @ `0x5124a0 -> 0x561380..0x5618b0`):

1. **Step 1 — Host Requests Start (`mtype = 102, key = 43`)**:
   - Host sends `NetBag(mtype = 102, c2g_ChangeParam(key = 43, valint1 = 0, valint2 = 0, isPublic = room.isPublic, isStarted = false))`.
   - If room validation fails, the server replies with `NetBagReturn(mtype = 303)` (`r2g_roomevent`):
     - `eventid = 7` (`0x52b908`): Duplicate spawn waypoint (`"无法开始，位置重复！"`).
     - `eventid = 8` (`0x52b87c`): Duplicate player color (`"无法开始，颜色重复！"`).
     - `eventid = 9` (`0x52b7f0`): Duplicate faction (`"无法开始，国家重复！"`).
     - `eventid = 10` (`0x52b75e`): At least one human guest has `isready != 1` (`"无法开始，有用户未准备！"`).
     - `eventid = 15` (`0x52b2fc`): Too many active players for map (`"玩家过多，地图位置不足！"`).
     - `eventid = 29` (`0x52aab6`): Map is disabled (`"地图被禁用！"`).
2. **Step 2 — Server Pre-Launch Challenge (`mtype = 303, eventid = 11`) & Host `key = 42` Confirmation**:
   - When preconditions pass, **the live server does NOT immediately emit `mtype = 305`!** Instead, it sends `NetBagReturn(mtype = 303)` (`r2g_roomevent`) with **`eventid = 11`** and **`eventint` (`tag 3`) = active human player count (`PlayerCount`)**:
     - **Case A — Single-Player / `1P vs AI` (`eventint <= 1`, `@ 0x52b48f -> 0x562f24`)**:
       - Windows `HTEsport.Client.exe` shows `MessageBox("是否开始单人游戏？", "游戏开始", YesNo)` and, on confirm, sends **`NetBag(mtype = 102)` (`c2g_ChangeParam`)** with **`key = 42` (`0x2A`)**, **`valint1 = 0` (`isAres`)**, **`valint2 = 0`**, **`valstr = "0"`** (`0x30`, 1-byte UTF-8 `"0"` — mandatory non-empty!), `isPublic = room.isPublic`, `isStarted = false`.
       - On iPadOS, the adapter MUST automatically send this `key = 42, valstr = "0"` confirmation without blocking on a modal prompt.
     - **Case B — Multiplayer `2..8` Humans (`eventint > 1`, `@ 0x52b4fe..0x52b75e -> 0x5124a0 -> 0x561380`)**:
       - The Host allocates UDP relay ports from the CnCNet/HTPlatform tunnel HTTP endpoint before confirming `key = 42`:
         - Primary tunnel (`tunnelIndex = 0`): `r2g_roomevent.eventtext` (`tag 2`, UTF-8 `"<host>:<httpPort>"`).
         - Backup tunnel (`tunnelIndex = 1`, tried only if primary fails or returns empty body): `r2g_roomevent.eventint2` (**`tag 5` is `bytes` in `NetBag.proto`!**, UTF-8 `"<host2>:<httpPort2>"`).
         - HTTP GET URL:
           `http://<host>:<httpPort>/request?clients=<eventint_tag3>&token=<UTF8(eventtext2_tag4)>&timestamp=<eventlong1_tag8>&uid=<eventint3_tag6>&r=<eventint4_tag7>&u=<UTF8(eventtext3_tag10)>`
         - Trim whitespace from the HTTP response body; when non-empty, send **`NetBag(mtype = 102)` (`c2g_ChangeParam`)** with **`key = 42` (`0x2A`)**, **`valint1 = 0` (`isAres`)**, **`valint2 = tunnelIndex` (`0` or `1`)**, **`valstr = UTF8(trimmedResponseBody)`**, `isPublic = room.isPublic`, `isStarted = false`.
3. **Step 3 — Server Broadcasts `mtype = 305` (`r2g_gameStart`)**:
   - Immediately upon receiving the Host's valid `mtype = 102, key = 42` packet, the server broadcasts `NetBagReturn(mtype = 305)` unpacking to `r2g_gameStart`:

```protobuf
message r2g_gameStart {
  message playerinfo {
    bytes Nick = 1;       // UTF-8 (non-empty for humans; empty for AI)
    int32 Side = 2;       // Server-resolved 0-based faction: 0=America..9=Yuri, or 10=Spectator (20..22 already resolved!)
    int32 Color = 3;      // Server-resolved unique color: 0..7 (20 already resolved!)
    int32 Location = 4;   // 0..7 explicit 0-based waypoint, OR 20 (0x14) when Random Location is selected!
    int32 Team = 5;       // 0 = Free/No Team, 1..4 = Team A..D
    int32 isai = 6;       // -1 = Human, 0 = Hard AI, 1 = Normal AI, 2 = Easy AI
    int32 Port = 7;       // Virtual tunnel slot identifier / port assigned to this player!
    int32 UID = 8;        // Player UID (>0 for Human, 0 for AI)
    int32 ouid = 9;
    bytes acco = 10;      // UTF-8
  }
  bytes map = 1;                    // UTF-8 map SHA-1 or filename key
  int32 Seed = 2;                   // Shared deterministic RNG seed across all peers!
  int32 GameMode = 3;               // Engine variant ([+0x1c] @ 0x50836a): 1 = Classic RA2 (Ra2Mode=Yes), 2 = YR (Ra2Mode=No), 4 = GongHui (MODGH, unsupported on iPadOS)
  int32 MapMode = 4;                // Scenario ruleset mode 1..12 ([+0x20] @ 0x50838c): drives BOTH MakeMap MapModeGetFileName(MapMode) AND spawn.ini [Settings] GameMode!
  bytes Tunnel = 5;                 // Allocated UDP Tunnel Relay IPv4 string, e.g. "a.b.c.d" (UTF-8)
  repeated int32 params = 6;        // Authoritative 29/30-element rule array (params[0..29])
  repeated r2g_gameStart.playerinfo Players = 7;
  int32 PlayerCount = 8;            // Total occupied human players (1 for 1P+AI, 2..8 for multiplayer)
  int32 AIPlayers = 9;              // Total AI slots (0..7)
  int32 TunnelPort = 10;            // Allocated UDP Tunnel Relay destination UDP port!
  int32 Ares = 11;                  // 0 = standard YR engine (supported on iPad), 1 = Ares mod
  bool isSinglePlayer = 12;         // true when PlayerCount == 1 (1P vs AI skirmish — omit [Tunnel]!)
  int32 gameID = 13;                // Unique match ID for stats/anti-cheat correlation
  int32 oldstyle = 14;
}
```

#### `RA2SpawnLoader.MakeSpawn` (`0x528fa0..0x529ee4`) & `gamemd-spawn.exe` (`0x00b7d080..0x00b7d22b`) Synthesis Contract for iPadOS

1. **Zero Pre-Launch UDP Packets & Ephemeral Virtual Tunnel Ports**:
   - **No Lobby-Side UDP Pre-Registration**: `HTEsport.Client.exe` opens **zero** UDP sockets (`HPSocket` TCP `:17411` + Host HTTP `GET /request` only). Neither the Host nor any Guest sends any pre-launch UDP punch/keepalive packet to `[Tunnel] Ip:Port` before `gamemd-spawn.exe` starts.
   - **Ephemeral Virtual Port Assignment & Signed `Int16 -> Int32` Sign-Extension Rule**: Live CnCNet/HTPlatform tunnel servers allocate **non-sequential ephemeral 16-bit virtual ports** (`1..65535`) per human player during the Host's `GET /request?clients=<N>&...` call (for example `18580`, `12009`, `8361` in live 3P captures — never assume sequential `28581 + i`!) and deliver them in `r2g_gameStart.Players[i].Port` (`tag 7`).
     - **CRITICAL LIVE WIRE QUIRK (`Port >= 32768` Sign-Extended as Negative `int32`)**: Because the live HTPlatform gateway casts 16-bit virtual ports through signed `int16` before placing them in `int32 Port = 7`, any allocated virtual port in `32768..65535` (`0x8000..0xFFFF`) arrives on the wire as a **negative signed `int32` in `-32768..-1`** (for example `-190 -> 65346`, `-7592 -> 57944`)! Adapters MUST normalize every non-zero `Players[i].Port` to unsigned 16-bit via **`rawPort & 0xFFFF` (`UInt16(truncatingIfNeeded: rawPort)`)** when writing `[Settings] Port=` and `[OtherN] Port=` — NEVER treat `Port < 0` as invalid/missing or fall back to `28581`!
   - **Engine-Side `[Tunnel]` & `Port` Reader (`gamemd-spawn.exe` @ `0x00b7d080..0x00b7d22b`)**:
     - `CCINIClass::GetString("Tunnel", "Ip", "0.0.0.0")` -> `wsock32.dll!inet_addr` (`0x00b7d0a3..0x00b7d0b8`): expects standard dotted-quad IPv4 (`Ip=101.200.231.187`) on iPadOS/Linux (where Windows-only `Binkw64.dll` is not used).
     - `CCINIClass::GetInt("Tunnel", "Port", 0)` -> `htons` (`0x00b7d0d9..0x00b7d0f7`) and `CCINIClass::GetInt("Settings", "Port", 0)` -> `htons` (`0x00b7d119..0x00b7d13a`). When `TunnelPort != 0`, local UDP `bind` port is `0` (`0x00b7d14b`) and all peer frames carry the 4-byte CnCNet tunnel header `[src_vport_u16, dst_vport_u16, payload...]`.
2. **Mod Compatibility Guard (`0x5283d9` & `0x525804`)**:
   - If **`Ares != 0` or `GameMode == 4`** (`tag 3` GongHui `MODGH.dat` / `spawner_GH2.xdp`), the iPad adapter MUST abort launch cleanly with an English `RA2LobbyError.invalidConfiguration` alert explaining that Ares / GongHui DLL mods are not supported on the native iPadOS YR 1.001 AOT engine. (**NEVER** reject `MapMode == 2` or `GameMode == 2` — `GameMode == 2` is standard Yuri's Revenge, and `MapMode == 2` maps to `Standard.ini`!)
3. **Byte-Exact `SPAWNER.XDP` & `mp.dat` Synthesis for Cross-Platform CnCNet UDP Tunnel Key Parity (`gamemd-spawn.exe` @ `0x00b7ba6c..0x00b7bbbd`, `HTEsport.Client.exe` @ `0x524334..0x528f03` & `0x5ed740..0x5eecc0`)**:
   - **Why Byte-for-Byte `mp.dat` + `SPAWNER.XDP` Parity Is Mandatory**:
     - Every CnCNet `[Tunnel]` UDP packet carries an 8-byte header `[u16_be src_vport][u16_be dst_vport][u32_le plaintext_crc32][xor_encrypted_payload]`, where the 32-bit payload XOR key `[0x00bb3440]` is computed at `Read_Scenario_INI` entry (`0x006867aa -> 0x00b7bb26`) as:
       ```text
       crc1          = CRC32_IEEE(0, raw_bytes("mp.dat"))
       crc2          = CRC32_IEEE(crc1, raw_bytes("SPAWNER.XDP"))
       tunnel_xor_key = (crc2 + ((GameID >> 16) & 0xFFFF)) & 0xFFFFFFFF
       ```
     - Even a **1-byte** discrepancy in `mp.dat` or `SPAWNER.XDP` between iPadOS and Windows PC `HTEsport.Client.exe` produces a different `tunnel_xor_key`, causing `fn_00b7be0e` to fail inner `CRC32` verification and silently drop `100%` of cross-platform UDP packets!
   - **`spawner.xdp` vs `spawner2.xdp` Dual-Role Coexistence Rule (`CopySpawner` @ `0x5283d0`, `gamemd-spawn.exe` @ `0x00b7bb56` & `0x00b7b250`)**:
     - For **all** standard HTPlatform matches where `r2g_gameStart.GameMode` (`tag 3`) `!= 4` — **covering BOTH `GameMode == 2` (`Ra2Mode=No` Yuri's Revenge) AND `GameMode == 1` (`Ra2Mode=Yes` Classic RA2, the default mode on live Windows `冰天雪地 [8]` rooms!)** — `CopySpawner` (`0x5283d0..0x528406`) extracts **`spawner.xdp`** (**`743,207` bytes, `CRC32_IEEE = 0xc3f6b9bb`, `SHA-256 = 9969415aa8c3a08c75ab1bd175069f9492e81e184f6d06d42b6d5c12e8f05705`**) to `<gameDir>\spawner.xdp`, and `gamemd-spawn.exe` (`0x00b7bb56`) **unconditionally** hashes `"SPAWNER.XDP"` (`743,207 B`) for `[0x00bb3440]` (`tunnel_xor_key`). (**NEVER** overwrite `spawner.xdp` with `542,708 B` `spawner2.xdp`, or `100%` of Tunnel packets will be rejected!)
     - Simultaneously, when `Ra2Mode=Yes` (`[0x00bb3336] != 0`, i.e. `GameMode == 1`), `gamemd-spawn.exe` (`0x00b7b250`) opens **`"SPAWNER2.XDP"`** (`542,708 B`, located inside `expandSPAWN06.mix` or `<gameDir>/spawner2.xdp`) via `CCFileClass` (`0x004739f0`) to load Classic RA2 gameplay rules (while `0x00b7c410` loads `"SPAWNER.XDP"` when `Ra2Mode=No`). Therefore, under `Ra2Mode=Yes`, `<launchDir>/spawner.xdp` MUST stay `743,207 B` (`0xc3f6b9bb`) while `SPAWNER2.XDP` (`542,708 B`) remains accessible via mounted `expandSPAWN06.mix` or separate `<launchDir>/spawner2.xdp`.
   - **`RA2\INI2\` Directory Selection (`0x528658`, `0x528ce0`, `0x528d9c`)**:
     - In `HTEsport.Client.exe` (`clientver = "50"`), `RA2\INI\` has **0 references**; the client **unconditionally reads `RA2\INI2\`** (`PickBox50.7z`) regardless of `oldstyle` (`0`/`1`) or `Ra2Mode` (`Yes`/`No`).
     - `IniFile.Parse` (`0x5ed9bc -> 0x89a818`) guards every file load with `FileInfo.Exists` (silently skipping missing files).
   - **Exact Ordered Overlay INI List (`BuildIniList(this, null)` @ `0x52871c`, `ParamsGetIniFileName` @ `0x528e8c`, `MapModeGetFileName` @ `0x528e28`)**:
     - Evaluated in strict order using C# signed remainder `(params[idx] % 2) == 1`:
       1. `params[15] % 2 == 1` -> `Standard.ini` (`0 B` no-op)
       2. `params[20] % 2 == 1` -> `Standard.ini` (`0 B` no-op)
       3. `params[16] % 2 == 1` -> `Standard.ini` (`0 B` no-op)
       4. `params[9] % 2 == 1` (`NoSpawnPreviews`) -> `No Spawn Previews.ini` (`191 B`)
       5. `params[4] % 2 == 1` (`BrutalAI`) -> `Brutal AI.ini` (`170,136 B`)
       6. `params[8] % 2 == 1` (`AlliesAllowed`) -> `Allies Allowed.ini` (`71 B`)
       7. `params[10] % 2 == 1` (`NoDogEngiEat`) -> `No Dog Engi Eat.ini` (`81 B`)
       8. `params[17] % 2 == 1` (`NoFrance`) -> `No_France.ini` (`452 B`)
       9. Unconditionally append **`MapModeGetFileName(r2g_gameStart.MapMode /* tag 4, [+0x20] @ 0x5243fe -> 0x528c0f */)`** (`1, 2, 10` or `<= 0` / out-of-range -> `Standard.ini`; `3` -> `Cooperative.ini`; `4` -> `Unholy Alliance.ini`; `5` -> `Megawealth.ini`; `6` -> `Land Rush.ini`; `7` -> `Meat Grinder.ini`; `8` -> `Naval War.ini`; `9` -> `Team Alliance.ini`; `11` -> `PickBox.ini`; `12` -> `Weeder.ini`). (**NEVER** pass `r2g_gameStart.GameMode` `tag 3` to `MapModeGetFileName` — passing `GameMode = 2` discards `MapMode = 9` `Team Alliance.ini` and falls back to `Standard.ini` `0 B`!)
       *(Note: `params[18]` `No_Spy.ini`, `params[19]` `RepairGameBUG.ini`, and `params[22]` `No_Yuri.ini` exist in `0x528e8c` jump table `0x230abcc` as dead branches never called by `0x52871c`.)*
   - **Exact `IniFile` (`0x5ed740..0x5eecc0`) Parse, Merge & `GB2312` Serialization Algorithm**:
     - Even when all selected rule INIs are `0 B` (`Standard.ini`), `MakeMap` **always** parses the base map into `IniFile` (`GB2312` / `CP936`, `detectBOM = true`) and re-serializes it via `IniFile.WriteToStream` (`0x5edf00`, `GB2312` / `CP936` without BOM):
       1. **Line Split & `;` Comment Strip (`0x5edab4..0x5edaf4`)**: Split lines on `\r\n`, `\n`, or `\r` (`.NET StreamReader.ReadLine()`). Slice before first `';'` (`0x3B`) without trimming; skip line if `String.IsNullOrWhiteSpace(line)` (`0x7f3d60`).
       2. **Section Header (`0x5edaf5..0x5edd0e`)**: Checked on untrimmed `line[0] == '['`; find first `']'` (skip line if `-1`), take `secName = line.Substring(1, closeIdx - 1)` (**no `.Trim()`**). Match existing section by **exact case-sensitive ordinal `String.Equals`** (`0x5eebc0 -> 0x7f2ba8`): reuse existing section index in-place if found, else append at end of `Sections`.
       3. **Key-Value & `+=` `$BA$` Rule (`0x5edb00..0x5edc25`)**: Ignore lines before the first `[Section]`. Find first `'='`:
          - If `'='` present: `key = line.Substring(0, eq).Trim()`, `val = line.Substring(eq + 1).Trim()`. If `key == "+"`, rename to a unique 12-char `"$BA$" + 8-digit` token (`0x5edb57..0x5edb9c`) so multiple `+=` lines in a section never overwrite one another, restoring `outKey = "+"` on output (`0x5ee049..0x5ee066`). If `val == "$$$TextBlockBegin$$$"`, join subsequent `.Trim()`ed lines with `\r\n` until `"$$$TextBlockEnd$$$"`.
          - If `'='` absent: `key = line.Trim()`, `val = ""` (serialized as `<key>=\r\n`).
          - Match `key` in current section by **exact case-sensitive ordinal `String.Equals`** (`0x5eecc0 -> 0x7f2ba8`): **replace `(key, val)` in-place at its existing index** if present, else append at end of section.
       4. **`MergeWith(overlay)` (`0x5ed740`)**: Iterate `overlay.Sections` and each `(key, val)` in order, calling `base.SetValue(secName, key, val)` (sections in `overlay` with `0` keys perform `0` iterations and do not create empty sections in `base`).
       5. **Double-`\r\n` EOF Serialization (`0x5edf7c..0x5edfae`)**: For each section, write `"[" + sec.Name + "]\r\n"`, then every `outKey + "=" + val + "\r\n"`, then **`"\r\n"` after each section (`0x5edf7e`)**; after the section loop terminates, write **one additional final `"\r\n"` (`0x5edfa2`)**! Thus consecutive sections are separated by one blank line (`\r\n`), and every non-empty `mp.dat` ends with `\r\n\r\n\r\n` (`0D 0A 0D 0A 0D 0A`).
   - **Authoritative Golden `CRC32_IEEE(mp.dat)` & `tunnel_xor_key` Reference Vectors**:
     - `S1_Synthetic` (asset-free unit vector — base `"; header comment\r\n[Basic]\r\nName = Test Map ; inline\r\nPlayer = 1\r\n\r\n[Animations]\r\n+ = ANIM1\r\n+=ANIM2\r\n\r\n[Basic]\r\nPlayer = 2\r\nFlagOnly\r\n"` merged with `"[MultiplayerDialogSettings]\r\nAlliesAllowed=yes\r\n[Basic]\r\nNewKey = 99\r\n"`): `144 B`, **`CRC32_IEEE(mp.dat) = 0xa17570d9`**.
     - `V1` (`aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa` raw `116,383 B` + `params=[0]*29`, `mapmode=1`): `mp.dat = 115,335 B`, **`CRC32(mp.dat) = 0xb8b74329`**, `CRC32(mp+spawner) = 0x4f03b639`, `xor_key(GameID=23171827) = 0x4f03b79a`.
     - `V2` (same map + `params[8]=1` `Allies Allowed.ini`, `mapmode=1`): `mp.dat = 115,408 B`, **`CRC32(mp.dat) = 0x100ea82f`**, `CRC32(mp+spawner) = 0x33bba233`, `xor_key(GameID=23171827) = 0x33bba394`.
     - `V3` (same map + `params[4,8,9,10,17]=1`, `mapmode=7` `Meat Grinder.ini`): `mp.dat = 282,755 B`, **`CRC32(mp.dat) = 0x74a71897`**, `CRC32(mp+spawner) = 0x528625ce`, `xor_key(GameID=23171827) = 0x5286272f`.
     - `V4` (same map + `params[8]=1`, `mapmode=11` `PickBox.ini`): `mp.dat = 116,882 B`, **`CRC32(mp.dat) = 0x8db70d5e`**, `CRC32(mp+spawner) = 0x8a66c11f`, `xor_key(GameID=23156659) = 0x8a66c280`.
     - `E1..E3` (`e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde` raw `246,957 B`, `MapMode=1`): `Standard` -> `246,961 B` (**`0xe87caac5`**); `params[8]=1` -> `247,034 B` (**`0x8d5552d7`**); `params[4,8]=1` -> `413,210 B` (**`0x260ca323`**).
     - `A1..A4` (`bbf27e9f274138420a67925c771aa6aad5792306` `北极圈 [8]` CDN `.7z` raw `271,376 B`, `params=[0]*30`, live `0102-c` `GameID=23197000` Windows PC crossplay regression):
       - `A1` (`GameMode=2`, `MapMode=1` `Standard.ini`): `mp.dat = 271,380 B`, **`CRC32(mp.dat) = 0x79f34f38`**, `CRC32(mp+spawner) = 0xe0100833`, `xor_key(GameID=23197000) = 0xe0100994`.
       - `A2` (`GameMode=2`, `MapMode=4` `Unholy Alliance.ini`): `mp.dat = 271,670 B`, **`CRC32(mp.dat) = 0xe1d7a87f`**.
       - `A3` (`GameMode=2`, `MapMode=8` `Naval War.ini`): `mp.dat = 272,136 B`, **`CRC32(mp.dat) = 0xdf27277d`**.
       - **`A4_0102c_PC_Truth`** (`GameMode=2` YR, **`MapMode=9` `Team Alliance.ini`** `1,554 B`): **`mp.dat = 272,877 B`**, **`CRC32(mp.dat) = 0x3633355e`**, `CRC32(mp+spawner) = 0x9bfe1f87`, **`xor_key(GameID=23197000) = 0x9bfe20e8`**, `spawn.ini`: `Ra2Mode=No`, `GameMode=9`.
4. **Proto3 `PlayerCount` / `AIPlayers` Guard Against Phantom 5th AI (`0x529051..0x5290fc`, `0x529948..0x5299ed`)**:
   - Unlike `r2g_roominfo.playerinfo` (which has `int32 occupied = 11`), **`r2g_gameStart.playerinfo` has NO `occupied` field**, and in Protobuf v3 **`isai = 0` (Hard AI) is wire-identical to an omitted `isai` default (`0`)**!
   - `MakeSpawn` writes `[Settings] PlayerCount = r2g_gameStart.PlayerCount` (`tag 8`) and `[Settings] AIPlayers = r2g_gameStart.AIPlayers` (`tag 9`).
   - When partitioning `r2g_gameStart.Players`:
     - Classify Human entries by `p.isai < 0 || p.uid > 0` (capped to `PlayerCount` when `PlayerCount > 0`).
     - Classify AI entries by `p.uid == 0 && (0...2).contains(p.isai)`, **and whenever `PlayerCount + AIPlayers < Players.count` (e.g. a `3P + 4AI + 1 closed/open` room where an 8th unused slot decoded with proto3 defaults `UID = 0, isai = 0`), cap the AI list strictly to `AIPlayers` (`tag 9`)** so trailing unoccupied slots NEVER inflate `AIPlayers` from `4` to `5`!
5. **Perspective-Rotated `spawn.ini` Generation & Complete `MakeSpawn` (`0x528fa0..0x529ee4`) `[Settings]` Key-Value Parity**:
   - Locate local human player entry in `r2g_gameStart.Players` where `UID == currentUser.uid` (and `UID > 0` / `isai < 0`):
     - `[Settings]`: `Name=<Nick>`, `Scenario=mp.dat`, `Side=<0 if Side==10 else Side>`, `IsSpectator=<True if Side==10 else False>`, `Color=<Color>`, `CustomLoadScreen=`, `PlayerCount=<humanCount>`, `AIPlayers=<aiCount>`, `Seed=<Seed>`, **`Ra2Mode=<Yes if GameMode == 1 else No>`** (`0x529128`: `tag 3 GameMode == 1` Classic RA2 -> `Yes`, `GameMode == 2` YR -> `No`), **`GameMode=<MapMode if MapMode > 0 else 1>`** (`0x529152`: reads `tag 4 MapMode` `[edx+0x20]`, NEVER `tag 3 GameMode`!), `Bases=Yes`, `FogOfWar=No`, `SidebarHack=Yes`, **`AttackNeutralUnits=Yes`** (`0x5291b5`), **`ConnTimeout=600`** (`0x5291d0`, read by `gamemd-spawn.exe` @ `0x00b7cf87`, overriding default `0xe10 = 3600`), **`ReconnectTimeout=400`** (`0x5291eb`, read by `gamemd-spawn.exe` @ `0x00b7cfb0`, overriding default `0x960 = 2400`), **`disable_reconn=<True if params[12] == 1 else False>`** (`0x529236`), **`clicks=10`** (`0x529285`), **`quick_match=<True if params[21] == 1 else False>`** (`0x5292b9`), **`fix_bug=<True if params[17] == 1 else False>`** (`0x529301`), **`AST=<True if params[17] == 1 else False>`** (`0x529349`), **`UU=<localPlayer.UID>`** (`0x52937c`), **`block_t=false`** (`0x529414`), **`Protocol=1` emitted IFF `!isSinglePlayer && params[23] == 1` (and OMITTED otherwise!)** (`0x52944a..0x529490`), **`DisableChat=<True if params[14] == 1 else False>`** (`0x5294a4..0x5294f0`, read by `gamemd-spawn.exe` @ `0x00b7cfe7`), `GameSpeed=<params[28]>`, `Credits=<params[27]>`, `UnitCount=<params[26]>`, **`ShortGame..AlliesAllowed` from `params[0..8]` enabled iff `params[i] in (1, 3)` (`(params[i] & 1) == 1` @ `0x52972c..0x52974a` — `2` means map-locked OFF and MUST emit `No`!)**, `Port=<localPlayer.Port>`, `GameID=<gameID>`, **`game_version=<1 if params[24] == 1 else 0>`** (`0x529570`), **`ally_repair=<true if params[25] == 1 else false>`** (`0x5295f8`).
     - **CRITICAL `Protocol=1` (`params[23]`) Frame-Sync Compatibility Rule (`gamemd-spawn.exe` @ `0x00b7d353..0x00b7d473` & `0x00b7e350..0x00b7e695`)**:
       - `gamemd-spawn.exe` evaluates `eax = CCINIClass::GetInt("Settings", "Protocol", 0)` and sets `[0x00bb3340] = (eax == 0) ? 1 : 0` (`test eax, eax; sete al`).
       - When `Protocol` is **omitted** (`params[23] != 1` or single-player -> `eax == 0` -> `[0x00bb3340] = 1`), the engine runs CnCNet v2 dynamic-latency framing (`FrameSendRate = 2`, `MaxAhead = 12`, transmitting and accepting `0x2f PACKETTIMING` & `0x21 MEGAFRAMEINFO`).
       - When **`Protocol=1`** is written (`!isSinglePlayer && params[23] == 1` -> `eax == 1` -> `[0x00bb3340] = 0`), the engine switches to classic framing (`FrameSendRate = 4`, `MaxAhead = 24`, rejecting `0x2f` / `0x21` at `0x00b7e5f0`). Omitting `Protocol=1` when `params[23] == 1` causes an **immediate frame-0 connection drop** against Windows PC peers!
     - `[Tunnel]`:
       - Written **only** when `!isSinglePlayer && humanCount > 1` (omitted for `1P vs AI` single-player matches!).
       - **CRITICAL IP FORMAT DIFFERENCE (`ConvertIpToInt` @ `0x5298c4`)**: Windows `HTEsport.Client` converts `Tunnel` (`"a.b.c.d"`) via `Array.Reverse(GetAddressBytes()) -> BitConverter.ToInt32` into a **big-endian signed 32-bit decimal integer** for Windows `Binkw64.dll` (which rewrites `spawn.ini` back to dotted IPv4 on Windows before `gamemd-spawn.exe` calls `inet_addr`). **On iPadOS** (no `Binkw64.dll`), `gamemd-spawn.exe` (`0x00b7d0a3`) reads `[Tunnel] Ip` directly via `inet_addr`, so the iPad native HTPlatform adapter writes `Tunnel` directly as dotted IPv4 (`Ip=a.b.c.d`, `Port=<TunnelPort>`).
     - `[Other1]..[OtherN]`: All other active human entries in `Players` (`Name`, `Side=<0 if Side==10 else Side>`, `IsSpectator`, `Color=<peer.resolvedColor>`, `Ip=0.0.0.0`, `Port=<peer.Port>`).
     - **Global Deterministic `Multi1..Multi8` Mapping (`Assign_Houses` @ `0x00687f10`, `GetInt` @ `0x00b7eb70` & `MakeSpawn` @ `0x529ad6..0x529cf5`)**:
       - Ensure every human entry in `Players` has a unique `Color` in `0..7` (deterministically deduplicating any unset/duplicate human colors in `Players` slot order across `0..7`).
       - Build perspective-independent `orderedHouses = orderedHumans + orderedAIs`, where `orderedHumans` contains all human entries (`UID > 0` / `isai < 0`) sorted strictly by **`Color` ascending (`0 < 1 < ... < 7`)** and `orderedAIs` contains all AI entries (`UID == 0 && (0...2).contains(isai)`) in `Players` array order.
       - **`[IsSpectator]` (`0x529c75..0x529cce`)**: For every `1`-based `m` (`1..orderedHouses.count`) whose entry is a human Spectator (`Side == 10`), write `Multi<m>=Yes` under `[IsSpectator]` (omitting `[IsSpectator]` if no spectators are present). Required across all peers so `Assign_Houses` marks the identical `Multi<m>` house as Spectator without OOS!
       - `[HouseHandicaps]`, `[HouseCountries]`, `[HouseColors]` (`0x529ad6..0x529b50`): Written for `orderedAIs` using keys `Multi<nHumans + 1> .. Multi<nHumans + nAIs>`, writing **`isai` (`0=Hard, 1=Normal, 2=Easy`) directly as the `[HouseHandicaps]` value**, 0-based `Side` (`0..9`) to `[HouseCountries]`, and `Color` (`0..7`) to `[HouseColors]`.
       - `[SpawnLocations]` (`0x529cf5: cmp dword ptr [ecx+0x18], 0x14`): For `1`-based `m` (`1..orderedHouses.count`), write `Multi<m>=<0..7>` **only** when `Location` is an explicit `0..7` waypoint (and player is not Spectator, with no duplicate explicit `Location` across participants). **CRITICAL**: When `Location == 20` (`0x14`, live server's Random Location value in `r2g_gameStart`!) or `Location < 0` or Spectator, **omit** `Multi<m>` (and omit `[SpawnLocations]` altogether if empty) so `CCINIClass::GetInt(..., default=-2)` returns `-2` (`0xfffffffe`); **never** reject `Location == 20` as out-of-range and **never** emit empty `Multi<m>=` or `Multi<m>=-1`.
       - `[Multi1_Alliances]..[Multi8_Alliances]`: Computed over `orderedHouses`, where `HouseAllyOne..HouseAllySeven` store the `0`-based indices (`0..total-1`) in `orderedHouses` sharing the same `Team > 0` (100% byte-identical across all peers, 0 OOS).
6. **Presence & Post-Match Reset**:
   - On game start: send `NetBag(mtype = 105, c2g_StatusChanged(status = 1, inGaming = true, roomid = currentRoomId))`.
   - On game exit: parse/archive `stats.dmp` if needed, send `NetBag(mtype = 102, c2g_ChangeParam(key = 45 / 0x2D, valint1 = 0))` and `NetBag(mtype = 105, c2g_StatusChanged(status = 1, inGaming = false, roomid = currentRoomId))` to reset room ready state.

---

## 4. Friends, Presence, Private Chat & Room Invites

### 4.1 Incoming Social & Invite Stream (`mtype = 308`, `g2c_FriendLists`)

All friend list snapshots, real-time presence changes, 1-on-1 private chat messages, friend requests, and targeted room invitations arrive through `NetBagReturn(mtype = 308)` unpacking to `g2c_FriendLists`:

```protobuf
message g2c_FriendLists {
  message FriendsInfo {
    int32 uid = 1;                        // Friend user ID
    bytes nick = 2;                       // Friend nickname (UTF-8)
    bytes remark = 3;                     // MSGType != 6: user alias (<= 6 chars, UTF-8); MSGType == 6: "<mapName><isPublic:'0'|'1'><isStarted:'0'|'1'>" (@ 0x52f46b -> 0x50d918)!
    int32 headimg = 4;                    // Avatar ID
    int32 status = 5;                     // Presence enum (see Table 4.1.1)
    int64 lastlogin = 6;                  // Last login Unix timestamp (seconds)
    repeated g2c_FriendLists.FriendChat chats = 7; // Chat history/push, OR MSGType == 6: chats[0].chatdata = plaintext room password (@ 0x52f47b)!
    int32 roomid = 8;                     // Current roomID when status == 1 (InRoom) or invite target internal roomID!
    int32 ExtraTitle = 9;                 // Badge/title ID
    bytes gatesid = 10;                   // Friend's gateway shard ID
  }
  message FriendChat {
    int64 senddate = 1;                   // Message Unix timestamp (seconds)
    bytes chatdata = 2;                   // MSGType != 6: UTF-8 chat text; MSGType == 6: UTF-8 plaintext room password (empty "" if unlocked; NEVER mapName or JSON)!
  }
  repeated g2c_FriendLists.FriendsInfo Friends = 1;
  int32 MSGType = 2;                      // Event discriminator (see Table 4.1.2)
}
```

#### Table 4.1.1 — Friend Presence State (`GetFriendStatusText` @ `0x52fa70`)

| `FriendsInfo.status` | Native Label | English iPad UI Label | Semantics |
| --- | --- | --- | --- |
| `0` | `大厅中` | `In Lobby` | Online in hall; eligible to receive room invites |
| `1` | `房间` | `In Room` | Inside room `FriendsInfo.roomid`; supports **"Join / Follow"** |
| `2` | `游戏中` | `In Game` | Currently playing a match |
| `3` | `离开` | `Away` | Online but idle |
| `4` (or `<0` / `>3`) | `离线` | `Offline` | Disconnected (display `lastlogin` relative time) |

#### Table 4.1.2 — `g2c_FriendLists.MSGType` Dispatch (`FriendsFunc` @ `0x50c400..0x50df00`)

| `MSGType`Handler | Event Semantics | Adapter State Mutation & Event Emitted |
| --- | --- | --- |
| `Message_SetFriendLists` (Initial snapshot) | Full friend roster + offline/recent `chats` pushed after login | Replaces friend dictionary, sorts online (`0..3`) before offline (`4`), computes unread count |
| `Message_NewMessageReceived` | Incoming 1-on-1 private chat message (`Friends[0].uid`, `Friends[0].chats`) | Appends message to conversation thread `[uid]`, increments unread badge, emits `.friendMessageReceived` |
| `Message_AddFriend` | Incoming friend request (`"申请添加您为好友"` / confirmed new friend) | Appends to `pendingFriendRequests` or `friends` roster, emits `.friendRequestReceived` |
| `Message_RemoveFriend` | Friend removed relationship (`Friends[0].uid`) | Removes `uid` from `friends`, emits `.friendsSnapshotChanged` |
| `Message_UpdateFriend` | Incremental presence/room/remark update for `Friends[0]` | Updates `status`, `roomid`, `nick`, `remark` in-place, emits `.friendsSnapshotChanged` |
| `6` (`Message_Invited` @ `0x52ca77 -> 0x52f3e4`) | **Incoming 1-on-1 Room Invitation** (`Friends[0].uid`, `nick`, `roomid`, `remark = "<mapName><0|1><0|1>"`, `chats[0].chatdata = <plaintext_password>`) | Parses `mapName`, `isPublic`, `isStarted` from `remark` and room `password` from `chats[0].chatdata`; emits `.roomInviteReceived(RA2HTRoomInvite)` |

### 4.2 Outgoing Friend & Private Chat Commands (`mtype = 108`, `c2g_ChangeParam`)

Verified in `FriendsFunc` (`0x50ca00..0x50d490`, `0x52f5c0..0x52fa00`, `0x55f7e0..0x55f870`):

| Action | `mtype` | `c2g_ChangeParam` Fields | Notes & Client Validation |
| --- | --- | --- | --- |
| **Send Friend Request** (`Request_SendAddFriend`) | `108` (`0x6C`) | `key = 2`, `valstr = <target_nick_utf8>` | Reject if `target_nick == currentUser.nick` or already in `friends` |
| **Accept Friend Request** (`Request_AgreeAddFriend`) | `108` (`0x6C`) | `key = 6`, `valint1 = <requester_uid>` | Adds user to bidirectional friend list |
| **Send 1-on-1 Private Message** (`Request_SendMessage`) | `108` (`0x6C`) | `key = 3`, `valint1 = <friend_uid>`, `valstr = <message_utf8>` | Appends optimistically to local thread with local timestamp |
| **Delete Friend** (`Request_DeleteFriend`) | `108` (`0x6C`) | `key = 4`, `valint1 = <friend_uid>` | Removes `friend_uid` locally upon send |
| **Set Friend Remark** (`Request_SetRemark`) | `108` (`0x6C`) | `key = 5`, `valint1 = <friend_uid>`, `valstr = <remark_utf8>` | Remark must be `1..6` characters |
| **Send 1-on-1 Room Invite** (`SendFriendRoomInvite` @ `0x50cfc8..0x50d0a5`) | `108` (`0x6C`) | `key = 7`, `valint1 = <friend_uid>`, `valint2 = <room.roomid>`, `valstr = <room.mapname_utf8>`, `valint3 = <room.isPublic ? 1 : 0>`, `valint4 = <room.isStarted ? 1 : 0>`, `valstr2 = <room.password_utf8>` | Local user must be in a waiting room (`!room.isStarted`) and target friend `status == 0` (`InLobby`); server uses `valstr`/`valint3`/`valint4`/`valstr2` directly to synthesize recipient's `MSGType = 6`! |
| **Query Blacklist** (`InitBlackLists`) | `108` (`0x6C`) | `key = 8` | Replies via `mtype = 310` (`g2c_BlackLists`) |
| **Add / Remove Blacklist** (`Request_AddBlack`) | `108` (`0x6C`) | `key = 9`, `valint1 = <target_uid>`, `valint2 = <1_or_0>` | Blocks chat/invites from `target_uid` |

### 4.3 Room Invitations (Send, Receive & Accept-to-Join)

HTPlatform provides **two distinct room invitation mechanisms**, both of which should be cleanly exposed to `ra2-ui`:

1. **1-on-1 Friend Room Invite (`mtype = 108, key = 7` @ `0x50cfc8..0x50d0a5` <-> `mtype = 308, MSGType = 6` @ `0x52c9cc -> 0x52ca77 -> 0x52f3e4 -> 0x50d918` -> `mtype = 103` @ `0x50dcbc..0x50dd66 -> 0x521c5c`)**:
   - **Preconditions (`0x50cfa4..0x50cfc8`)**: Local player is inside a waiting room (`isInRoom && !room.isStarted`; else `"您不在房间内，无法邀请好友！"`); target friend has `FriendsInfo.status == 0` (`InLobby`; else `"好友不在大厅中！"`).
   - **Outgoing Send Wire Packet (`mtype = 108`, `c2g_ChangeParam` @ `0x50cfc8..0x50d0a5`)**:
     - `key` (`tag 1`) = `7`
     - `valint1` (`tag 2`) = `targetFriendUid`
     - `valint2` (`tag 3`) = `currentRoom.roomid` (6-digit authoritative internal `roomid`)
     - `valstr` (`tag 4`) = UTF-8 `currentRoom.mapname` (e.g. `"冰天雪地 [8]"`)
     - `valint3` (`tag 6`) = `currentRoom.isPublic ? 1 : 0` (`1` for public rooms including public password-protected rooms; `0` for private/hidden unlisted rooms)
     - `valint4` (`tag 7`) = `currentRoom.isStarted ? 1 : 0` (`0` while waiting)
     - `valstr2` (`tag 8`) = UTF-8 `currentRoom.password` (from `r2g_roominfo.password` `tag 2` or cached create/join password, e.g. `"<ROOM_PWD>"`, or `""` when unlocked)
     - **CRITICAL**: All 7 fields above MUST be populated when sending `mtype = 108, key = 7` because the live HTPlatform gateway directly packs `valstr + str(valint3) + str(valint4)` into `Friends[0].remark` and forwards `valstr2` verbatim into `Friends[0].chats[0].chatdata`!
   - **Incoming Receive Wire Packet (`mtype = 308`, `g2c_FriendLists` with `MSGType = 6` @ `0x52f3e4 -> 0x50d918`, Live-Verified on `:17411`)**:
     - `Friends[0].uid` (`tag 1`, `[+0x20]`): Inviter's numeric `uid`.
     - `Friends[0].nick` (`tag 2`, `[+0x10]`): UTF-8 inviter display nickname.
     - **`Friends[0].remark` (`tag 3`, `[+0x14]`)**: UTF-8 composite string **`"<mapName><isPublic:'0'|'1'><isStarted:'0'|'1'>"`** (for example `"冰天雪地 [8]10"` for a public password-protected waiting room, or `"冰天雪地 [8]00"` for a private/hidden password-protected waiting room). Verified in `FriendControl.AddInvite` (`0x50d925..0x50d975`):
       - When `remark.count >= 2` and the trailing 2 ASCII characters are in `{'0', '1'}`:
         - `invite.isPublic = (remark[remark.count - 2] == "1")` (`0x50d944`)
         - `invite.isStarted = (remark[remark.count - 1] == "1")` (`0x50d953`)
         - `invite.mapName = String(remark.dropLast(2))` (`0x50d965`)
     - **`Friends[0].chats[0].chatdata` (`tag 7` -> `FriendChat.chatdata` `tag 2`, `[+0x18]->[0]->[+0x10]`)**: **100% plaintext UTF-8 room `password`** (forwarded verbatim from sender's `valstr2`; `""` if unlocked). **NEVER JSON and NEVER `mapName`!** Adapters MUST NEVER assign `chatdata` to `RA2HTRoomInvite.mapName` or display `chatdata` in any UI label.
     - `Friends[0].roomid` (`tag 8`, `[+0x2c]`): Target room's 6-digit internal `roomid`. (`ExtraTitle` `tag 9` and `gatesid` `tag 10` are not consumed by `OnFriendInvited`; if the recipient is already inside a room, `0x52f4ae..0x52f4e4` posts an in-room system tip `"您收到了来自好友的邀请。"`.)
   - **Passwordless One-Tap Accept & Join (`OnInviteItemClick` @ `0x50dcbc..0x50dd66 -> SendJoinRoom` @ `0x521c5c`)**:
     - Because the invitation itself carries the room credential (`chats[0].chatdata`), `ra2-ui` MUST NOT show a `"Join with Password..."` option or password prompt on invite tap — it calls `acceptRoomInvite(invite, password: nil)` directly (prompting for a password **only** as a retry fallback if `acceptRoomInvite` fails with `.unauthorized` / `eventid = 21` because the room password changed after the invite was sent).
     - Using `effectivePassword = (password?.isEmpty == false) ? password! : invite.password`, the adapter sends `NetBag(mtype = 103)` -> `c2g_JoinRoom(roomID: invite.internalRoomId, password: effectivePassword, isStarted: invite.isStarted, isPublic: invite.isPublic, myVer: activeProtocolVer, delay: currentPingMs)` — covering **both** public password-protected rooms (`isPublic == true`) and private/hidden password-protected rooms (`isPublic == false`) seamlessly!
2. **Public Hall Broadcast Invite (`mtype = 106, key = 16` @ `0x54c64b`)**:
   - **Preconditions**: Host of a public waiting room clicks **Broadcast Invite to Hall** (subject to server cooldown; `"大厅邀请过于频繁！"` if spammed).
   - **Send Wire Packet**: `NetBag(mtype = 106)` -> `c2g_ChangeParam(key = 16, valstr = ...)` -> broadcasts an interactive `[Invite] Join Room #...` item in the Hall global feed (`[邀请]一起来玩`), allowing any hall player to tap and invoke `JoinRoomByRoomID`.
3. **Follow Friend into Room (`OnFriendListMenuSelect` @ `0x50d29c..0x50d3b0`)**:
   - When a friend has `status == 1` (`InRoom`) and `roomid > 0`, `ra2-ui` can offer **"Join Friend's Room"**, which directly invokes `joinRoomByNumber(friend.roomId)`.

---

## 5. Frontend Data Models & Event Interface Boundary for `ra2-ui`

To keep `targets/ipad/app/Sources/Lobby/` clean, testable, 100% pure-English in UI presentation, and decoupled from HP-Socket/Protobuf wire details, `ra2-lobby` and `ra2-ui` align on the following boundary contracts.

### 5.1 Adapter Registry Simplification (`RA2Cloud Bridge` + `HTPlatform` Only)

In `RA2LobbyAdapterRegistry`:
- Remove the 5 `Coming Soon` placeholder entries (`cncnet`, `hongtu`, `lanbowan`, `battlenet`, `ipx_udp`).
- Register **exactly two** selectable protocol descriptors:
  1. `id: "bridge"` — **`RA2Cloud Bridge`** (`LAN / HTTP(S) Cloud Bridge`)
  2. `id: "htplatform"` — **`HTPlatform`** (`HTPlatform Native Online Lobby`)

### 5.2 Reuse of Second-Level Room & Match Launch Pipeline

When inside a room or launching a match, **`HTPlatform` reuses the exact existing `RA2LobbyProtocolAdapter` room/launch callbacks** (`onRoomStateChanged: ((RA2RoomStateSnapshot?) -> Void)?`, `onMatchLaunch: ((RA2LobbyLaunchContext) -> Void)?`, `updateRoom`, `setReady`, `startMatch`, `sendRoomChatMessage`, `reportMatchDone`, `loadMapPreview`, `leaveOrCloseRoom`):

- `r2g_roominfo` (`mtype = 302`) and `r2g_roomevent` (`mtype = 303, eventid = 16 / 23`) map 1:1 into `RA2RoomStateSnapshot` (`slots[0..7]` -> `RA2RoomSlot`, `params[0..28]` -> `RA2RoomMatchSettings` & `RA2RoomRules`, `fakeroomid` -> `roomId` badge, `announce` -> `roomAnnouncement: String?`, and accumulated room chat pushes -> `roomChatMessages: [RA2RoomChatMessage]`).
- `r2g_gameStart` (`mtype = 305`) synthesizes `spawn.ini` + `mp.dat` + `spawner.xdp` and emits `RA2LobbyLaunchContext`, reusing the exact AOT launch and post-match return flow as `RA2Cloud Bridge`!

### 5.3 Swift-Ready HTPlatform Domain Models (Pure Foundation, Zero Wire Coupling)

```swift
import Foundation

// MARK: - 1. Authentication & Session State

enum RA2HTConnectionPhase: Equatable {
    case disconnected(reason: String?)
    case connecting(serverId: String)
    case connectedUnauthenticated(serverId: String, pingMs: Int?)
    case authenticating(serverId: String)
    case nicknameSetupRequired(uid: Int32)
    case authenticated(RA2HTUserProfile)
    case reconnecting(attempt: Int)
}

struct RA2HTCredentials: Equatable {
    var username: String
    var password: String
    var verificationCode: String?
    var rememberInKeychain: Bool
}

struct RA2HTUserProfile: Equatable {
    let uid: Int32
    var nickname: String
    var experience: Int32
    var vipExpiresAt: Date?
    var svipExpiresAt: Date?
    var avatarId: Int32
    var titleId: Int32
    var isMuted: Bool
    var warningBanner: String?
}

// MARK: - 2. Multi-Server / Gateway Line Selection

struct RA2HTServerNode: Equatable, Identifiable {
    let id: String                  // e.g. "official-main", "direct-cn-1", "custom-proxy"
    var displayName: String         // English UI title, e.g. "Official Main Gateway"
    var host: String                // e.g. "svr.htplat.com"
    var port: UInt16                // default 17411
    var latencyMs: Int?             // nil = not probed, <0 = unreachable
    var isCustom: Bool
}

// MARK: - 3. Massive Room Directory, Filtering & Anti-Jitter Snapshot

enum RA2HTGameVariant: String, CaseIterable, Equatable {
    case all = "all"
    case yurisRevenge = "yr"        // Default supported on iPad
    case classicRA2 = "ra2"         // Supported on iPad (Ra2Mode=Yes)
    case unsupportedMod = "mod"     // Ares / GongHui (badged as unsupported on iPad)
}

enum RA2HTRoomCategory: String, CaseIterable, Equatable {
    case all = "all"
    case pvp = "pvp"
    case coop = "coop"
    case defense = "defense"
    case casual = "casual"
}

struct RA2HTRoomQuery: Equatable {
    var onlyWaiting: Bool = true            // Default true: hides in-game rooms
    var hideUnsupportedMods: Bool = false   // Optional toggle to hide Ares/GH rooms
    var variant: RA2HTGameVariant = .all
    var category: RA2HTRoomCategory = .all
    var partitionId: Int32? = nil           // nil = all roomsvrid shards
    var searchText: String = ""             // Matches roomNumber, roomName, or mapName
}

struct RA2HTRoomSummary: Equatable, Identifiable {
    /// Stable composite key "\(shardId):\(internalRoomId)" for UITableViewDiffableDataSource.
    var id: String { "\(shardId):\(internalRoomId)" }
    let internalRoomId: Int32               // Wire roomid for c2g_JoinRoom
    let displayRoomNumber: Int32            // User-facing fakeroomid (>0 ? fakeroomid : internalRoomId)
    let shardId: Int32                      // roomsvrid
    var roomName: String
    var mapName: String
    var variant: RA2HTGameVariant
    var category: RA2HTRoomCategory
    var currentPlayers: Int
    var maxPlayers: Int
    var isPasswordProtected: Bool
    var isStarted: Bool
    var isClassic1006Style: Bool
}

struct RA2HTRoomDirectorySnapshot: Equatable {
    let revision: UInt64
    let rooms: [RA2HTRoomSummary]           // Filtered & deterministically ordered slice
    let totalOnlineRoomsCount: Int          // Unfiltered count across active shards
    let availablePartitions: [Int32]        // Discovered roomsvrid values
    let isFrozen: Bool                      // True while UI holds scroll/search freeze
    let pendingBufferedUpdatesCount: Int    // Queued updates while frozen ("12 updates paused")
    let updatedAt: Date
}

// MARK: - 4. Friends, Presence, Private Chat & Room Invites

enum RA2HTPresenceState: Int32, Equatable {
    case inLobby = 0
    case inRoom = 1
    case inGame = 2
    case away = 3
    case offline = 4
}

struct RA2HTFriend: Equatable, Identifiable {
    var id: Int32 { uid }
    let uid: Int32
    var nickname: String
    var remark: String
    var avatarId: Int32
    var presence: RA2HTPresenceState
    var currentRoomId: Int32?               // Non-nil when presence == .inRoom && roomid > 0
    var lastLoginAt: Date?
    var unreadMessageCount: Int
}

struct RA2HTChatMessage: Equatable, Identifiable {
    let id: String
    let peerUid: Int32
    let isOutgoing: Bool
    let text: String
    let sentAt: Date
}

struct RA2HTRoomInvite: Equatable, Identifiable {
    let id: String
    let senderUid: Int32
    let senderNickname: String
    let internalRoomId: Int32
    let displayRoomNumber: Int32
    let mapName: String
    let modeSummary: String
    let receivedAt: Date
}
```

### 5.4 Anti-Jitter & Scroll-Stability Contract for High-Frequency Room Updates

Because HTPlatform can broadcast hundreds of room creations, player-count changes, and match-starts every second, **`ra2-lobby` implements the coalescing buffer inside the adapter** so `ra2-ui` never receives chaotic per-packet table reloads:

1. **Background Shard Store & Monotonic Merge**:
   - `_304RoomList` packets merge into a background dictionary keyed by `(roomsvrid, roomid)` guarded by `dtime`.
2. **Deterministic Anti-Jumping Sort Order**:
   - Changing `currentPlayers` from `3/8` to `4/8` MUST NOT reorder rows!
   - Default sort order uses **(`!isStarted` descending, `firstSeenSequence` or `displayRoomNumber` ascending)** — never sorting by volatile fields (`currentPlayers` or `lastModifiedTimestamp`) unless explicitly requested by the user.
3. **500 ms Throttled Coalescing + Explicit UI Freeze Gate**:
   - Background mutations are coalesced into at most **1 UI snapshot emission per `500 ms`** on the main queue.
   - When the user is actively dragging/decelerating the room `UITableView` or editing the search bar, `ra2-ui` calls **`setRoomDirectoryFrozen(true)`**:
     - While frozen, the adapter **never mutates `snapshot.rooms`** (except when `updateRoomQuery(_:)` is called locally by typing in the search bar, which filters the frozen base snapshot immediately with 0 ms lag!).
     - Live network arrivals continue updating the background store and increment `pendingBufferedUpdatesCount` so `ra2-ui` can optionally display a subtle non-jumping `"Live updates paused while scrolling · Tap Refresh"` status header.
   - When scrolling settles (or user pulls-to-refresh / taps unfreeze), `ra2-ui` calls **`setRoomDirectoryFrozen(false)`** (or `refreshDiscovery()`), atomically applying the latest diff snapshot via `id`-stable `UITableView` diffing.

### 5.5 Clean Service Protocol Extension for `ra2-ui` (`RA2HTPlatformLobbyService`)

`RA2HTPlatformLobbyAdapter` conforms to `RA2LobbyProtocolAdapter` **and** `RA2HTPlatformLobbyService`, allowing `ra2-ui` to build and test the entire UIKit frontend against a deterministic mock or live adapter with zero wire dependencies:

```swift
protocol RA2HTPlatformLobbyService: RA2LobbyProtocolAdapter {
    // Live observable state
    var connectionPhase: RA2HTConnectionPhase { get }
    var serverNodes: [RA2HTServerNode] { get }
    var activeServerId: String { get }
    var roomQuery: RA2HTRoomQuery { get }
    var roomDirectorySnapshot: RA2HTRoomDirectorySnapshot { get }
    var friends: [RA2HTFriend] { get }
    var pendingInvites: [RA2HTRoomInvite] { get }

    // Event callbacks (always delivered on DispatchQueue.main)
    var onConnectionPhaseChanged: ((RA2HTConnectionPhase) -> Void)? { get set }
    var onServerNodesChanged: (([RA2HTServerNode], String) -> Void)? { get set }
    var onRoomDirectoryChanged: ((RA2HTRoomDirectorySnapshot) -> Void)? { get set }
    var onFriendsChanged: (([RA2HTFriend]) -> Void)? { get set }
    var onChatThreadUpdated: ((Int32, [RA2HTChatMessage]) -> Void)? { get set }
    var onRoomInviteReceived: ((RA2HTRoomInvite) -> Void)? { get set }

    // 1. Account & Session
    func readSavedCredentials() -> RA2HTCredentials?
    func login(
        with credentials: RA2HTCredentials,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    )
    func submitInitialNickname(
        _ nickname: String,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    )
    func logout(completion: (() -> Void)?)

    // 2. Multi-Server Discovery & Switching
    func probeServerLatencies()
    func switchServer(
        serverId: String,
        completion: @escaping (Result<RA2HTServerNode, RA2LobbyError>) -> Void
    )
    func upsertCustomServer(_ node: RA2HTServerNode)

    // 3. Massive Room Directory & Direct Room-Number Join
    func updateRoomQuery(_ query: RA2HTRoomQuery)
    func setRoomDirectoryFrozen(_ frozen: Bool)
    func joinRoomByNumber(
        _ roomNumber: Int32,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )

    // 4. Friends, Private Chat & Room Invites
    func chatMessages(forFriendUid uid: Int32) -> [RA2HTChatMessage]
    func markChatThreadRead(friendUid: Int32)
    func sendPrivateMessage(
        toFriendUid uid: Int32,
        text: String,
        completion: @escaping (Result<RA2HTChatMessage, RA2LobbyError>) -> Void
    )
    func sendFriendRequest(
        nickname: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )
    func respondToFriendRequest(
        requesterUid: Int32,
        accept: Bool,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )
    func deleteFriend(uid: Int32, completion: @escaping (Result<Void, RA2LobbyError>) -> Void)
    func sendRoomInvite(
        toFriendUid uid: Int32,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )
    func acceptRoomInvite(
        _ invite: RA2HTRoomInvite,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )
    func dismissRoomInvite(id: String)
}
```

### 5.6 Cross-Module Responsibility Matrix (`ra2-lobby` vs `ra2-ui`)

| Capability | `ra2-lobby` (Protocol & Adapter Layer) | `ra2-ui` (UIKit Presentation Layer) |
| --- | --- | --- |
| **Wire Framing & Encoding** | HP-Socket 4-byte LE TCP framing, Protobuf `NetBag` pack/unpack, UTF-8 wire encoding + strict UTF-8-first / GB18030-fallback decoding | Consumes pure UTF-8 Swift structs; zero Protobuf/encoding imports |
| **Credentials & Security** | Keychain token/credential storage, auto-reconnect `key=21` re-bind, `key=22` logout | Native light-mode Login / Account sheet, Keychain remember toggle, `UIAlertController` errors |
| **Multi-Server Switching** | TCP RTT probing, graceful teardown -> reconnect -> re-auth state machine | Server selector section/sheet showing latency badges (`ms`) and custom proxy entry |
| **Massive Room Browser** | Background shard dictionary, `dtime` ordering, stable sort, `500 ms` coalescer, `fakeroomid -> roomid` index, freeze buffer | Segmented/filter controls (`Waiting Only` default), `UISearchController`, `Join Room #...` alert, `setRoomDirectoryFrozen(true/false)` on `UIScrollViewDelegate` |
| **8-Slot Room & Launch** | `r2g_roominfo` -> `RA2RoomStateSnapshot`, `c2g_ChangeParam` (`0x1F..0x34`), SHA-1/`.ra2mp` map download, `MakeSpawn` + dotted-IPv4 `[Tunnel]` | Reuses unified 2-column `RA2RoomViewController` + map download progress / invite button |
| **Friends, Chat & Invites** | `g2c_FriendLists` (`mtype=308`) state reducer, unread counters, `mtype=108` chat/invite dispatch | Friend drawer/split sheet with online badges, 1-on-1 message list, non-intrusive invite banner with `Join` / `Dismiss` |
