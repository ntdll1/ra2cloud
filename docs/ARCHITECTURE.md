# RA2Cloud 架构说明

`ntdll1/ra2cloud` 把红警 2 对战平台（RA2OL / HTEsport）拆成**大厅端**与**对战端**。大厅可以是独立的局域网服务 `lobby/lan_lobby.py`，也可以是运行原鸿图平台的 Wine Linux 容器；对战端只领取开局任务并启动游戏，所以游戏侧可以单独移植到其他平台（例如 iPad）。

## 目录与模块边界

| 模块 | 路径 | 职责 |
| --- | --- | --- |
| AOT 运行时 | `aot/runtime/` | 与平台无关的加载器、x86 转译代码执行、Win32/COM 兼容层和对话框；`ra2_bridge_client.{h,c}` 是纯 POSIX socket 实现的大厅 HTTP 桥接客户端 |
| HAL | `aot/hal/` | 视频、音频混音、输入和单调时钟；仅依赖 C11 + POSIX（`pthread`、`clock_gettime(CLOCK_MONOTONIC)`），不依赖 Apple/UIKit/Metal/SDL |
| AOT 工具与数据 | `aot/tools/`、`aot/fixtures/`、`aot/third_party/` | 烘焙、lift、测试工具，测试场景预设，以及本地 SoftFloat（不入库） |
| Linux 宿主 | `targets/linux/` | 基于 HAL 和 SDL2 的桌面及无头前端 |
| iPadOS 宿主 | `targets/ipad/` | UIKit / Metal / CoreAudio 宿主、全英文原生浅色 `UITableView(style: .grouped)` 双层大厅与多适配器协议层（`Sources/Lobby/`，内嵌 HTTP `16080` + UDP `16081` / Bonjour 发现 + UDP `50000` 中继 + `RA2MixArchive`/`RA2MixCatalog` `.mix` 地图与 `spawner.xdp` 自动提取，并兼容无房间云桥接 `404 -> /api/health` Direct Bridge 模式）、HTTP/HTTPS 双通道会话（`RA2BridgeSession` / `RA2BridgeCore`）、XcodeGen 工程、`build_xcframework.sh` 和 `pack_for_mac.sh` |
| 大厅 | `lobby/lan_lobby.py`、`lobby/wine_shims/` | 8 槽位局域网 Web 大厅、Bridge Room & Discovery Protocol v1（`/api/room/*` + UDP `16081` 发现）及 UDP `50000` 中继；原 Docker 大厅使用的 `htesport.dll` 空壳（容器配置在 `docker/`） |
| 桌面客户端 | `game-client/ra2ol_game_cli.py`、`game-client/ra2ol_win_client.ps1` | Linux/Wine 和 Windows 客户端（`ra2ol_win_client.ps1` 支持 `-Discover` / `-Server auto` UDP `16081` 局域网房间自动发现与直连） |

宿主先初始化 HAL，再调用 `aot/runtime/ra2_aot.h` 中的 `ra2_aot_run()`。运行时通过 HAL 输出画面和音频、读取输入；平台相关的窗口、渲染和设备代码留在 `targets/{linux,ipad}/`。构建时通过 `-I` 传入 HAL 目录，运行时直接包含 `ra2_hal.h`。

运行时合并同一逻辑帧内的多次 primary present，只向 HAL 提交一次画面，Linux 与 iPadOS 宿主共用这一层。详见 [ra2-aot.md](ra2-aot.md#渲染优化合并同帧-present)。

## 局域网大厅与 iPad 原生双层大厅

局域网联机由桌面端 `lobby/lan_lobby.py` 与 iPad 原生双层 UIKit 大厅（`targets/ipad/app/Sources/Lobby/`）共同遵循统一的 **Bridge Room & Discovery Protocol v1**（完整契约见 [ipad-lan-lobby-protocol.md](ipad-lan-lobby-protocol.md)）：

- **双主机形态互通**：
  - **桌面/服务器主机（`lobby/lan_lobby.py`）**：独立 Python 服务，提供内置英文 Web UI、8 槽位权威房间状态机（`/api/room/{info,join,ready,leave,state,update,start}`）、HTTP 桥接（默认 TCP `16080`）、UDP `16081` 局域网发现应答器（`RA2BRIDGE_DISCOVER_V1` → `RA2BRIDGE_ROOM_V1`）以及可选 UDP `50000` 隧道中继。
  - **iPad 原生主机与从机（`Sources/Lobby/`）**：基于可插拔协议接口 `RA2LobbyProtocolAdapter` + `RA2LobbyAdapterRegistry`（默认激活 `bridge`，并预留 `cncnet`、`hongtu`、`lanbowan`、`battlenet`、`ipx_udp` 扩展桩），采用全英文原生浅色 `UINavigationController` + `UITableView(style: .grouped)` 双层界面（局内 HUD 仅保留 `F-Atk`、`F-Move`、`Home`，移除旧独立桥接设置页）：
    1. **第一层：局域网大厅（`RA2LANHallViewController`）**：通过 Bonjour `_ra2bridge._tcp.` + UDP `16081` 广播与本机 `/24` 网段单播探测列出局域网内的 iPad 或 Python 房间；支持修改 `Player Name`、切换协议适配器、**`Create Room`**（启动内嵌多线程 `RA2EmbeddedBridgeServer` + `RA2UDPTunnelRelay`）、**点击房间加入**，或通过 **`Join Address...`** 输入 `IP:Port` / HTTP(S) URL 直连（若远端为旧无房间云桥接 `POST /api/room/join -> 404` 且 `GET /api/health -> 200`，自动以 Direct Bridge Guest Mode 进入同一 `Room` 页轮询 `/api/launch`）。
    2. **第二层：主客共用房间页（`RA2RoomViewController` + `RA2MapPickerViewController`）**：左右双 `UITableView(style: .grouped)` 分栏展示 8 槽位（`1..8` 真人/AI/空位、国家、颜色、位置、队伍与准备状态）、13 项游戏规则以及可搜索官方纯英文地图列表（`UISearchController`）/初始单位/资金/速度/联机状态。**仅主机可修改槽位与全部设置并点击导航栏 `Start Match`**（须 `>= 2` 参战方且全部交互式从机已准备，任何阻塞或缺资源均弹出英文 `UIAlertController`）；**从机共用同一界面实时同步只读设置**（`GET /api/room/state?since_rev=...` 长轮询秒级唤醒），仅操作导航栏 `Ready` 与返回离开。对局期间主机内嵌 HTTP 服务与 UDP 中继在后台保持存活，完赛上报 `POST /api/done/<job_id>` 后自动退回房间页并将交互式从机重置为未准备。
- **跨端对战与无头客户端兼容**：
  - Windows `game-client/ra2ol_win_client.ps1` 支持 `-Discover`（或省略 `-Server` / `-Server auto`）通过 UDP `16081` 自动发现 iPad 主机或 Python 大厅房间（多房间支持列表选择或 `-RoomIndex`），并以 `/api/launch?target=...&name=...&timeout=...&platform=win` 轮询自动入座且默认置 `ready=true`（`auto_ready`），不阻塞主机开局；Linux/Wine `game-client/ra2ol_game_cli.py` 同样兼容领取定向或 FIFO 任务。
  - 主机开始对局后，按玩家视角轮转生成独立的 `spawn.ini`（`RA2SpawnIniBuilder` 与 `lan_lobby.py` 1:1 对齐），连同 `mp.dat`（iPad 端由纯 C11 Westwood RSA-40 + Blowfish 解密器 `RA2MixArchive` 与 `RA2MixCatalog` 直接从 `Documents/RA2/` 下 `langmd.mix`/`multimd.mix`/`ra2.mix`/`multi.mix` 提取）与 `spawner.xdp`（优先读取用户 `Documents/RA2/spawner.xdp` 覆盖，否则从 `ra2md.mix -> localmd.mix -> rulesmd.ini` 应用 28 节 YR 1.001 确定性补丁生成字节级一致的 `743,207 B` `spawner.xdp`）一起下发。
  - 支持 **UDP Tunnel Relay**（默认 UDP `50000`，iPad 内嵌主机的推荐默认模式，规避跨设备防火墙与端口映射问题）与 **LAN Direct**（玩家间直接互发游戏 UDP 包）。
  - Windows HTPlatform 的 `Binkw64.dll` 将 `[Tunnel] Ip` 按大端十进制 `uint32` 解析。Python 大厅与 iPad 内嵌主机均按客户端 `platform=win` 自动下发大端十进制 `uint32` 隧道地址（向 iPad 下发点分 IPv4）；若 Windows 客户端收到点分地址且游戏目录存在 `Binkw64.dll`，也会在本地自动转换，不改动 `[OtherN]`。

局域网大厅与 iPad 内嵌主机均不需要 Docker 或 Redis。下面的第 1、2 节说明大厅与游戏的解耦及原 Docker 云大厅；第 3 节的基础 HTTP 桥接协议（`/api/{health,launch,done}`）为所有大厅形态共用。

## 1. 解耦目标

原版流程中，`HTEsport.Client.exe` 在用户点击开始后，在**同一台机器**上拉起 `gamemd-spawn.exe`。云端大厅这样做就得在服务器上渲染对局，带宽、GPU 和延迟都不合适。

| 角色 | 运行位置 | 职责 |
| --- | --- | --- |
| 大厅（Lobby） | 容器 `ghcr.io/ntdll1/ra2cloud` | 用打补丁的 Wine 10.0 运行 HTEsport，提供 noVNC 登录界面；拦截开局，把对局文件发给对战端 |
| 对战端（Game） | 玩家本机或任意能跑游戏的设备 | 等待开局，写入 `spawn.ini` / `mp.dat` / `spawner.xdp`，启动游戏，回传 `stats.dmp` |

大厅**不渲染对局**。Wine 内置空壳 `htesport.dll` 在 `gamemd-spawn.exe` 加载时接管进程，把开局材料交给传输层。

```text
  浏览器 noVNC                 大厅容器                              对战端
 ─────────────►  HTEsport.Client.exe (Wine)
                      │ 开始游戏
                      ▼
                 gamemd-spawn.exe
                      │ 加载 Wine builtin htesport.dll
                      ▼
                 打包 spawn.ini / mp.dat / spawner.xdp
                      │
          ┌───────────┴───────────┐
          │ HTTP 桥接（默认）      │ Redis 直连（可选）
          │ /api/launch           │ RPUSH ra2ol:launch
          │ /api/done/<job_id>    │ BLPOP ra2ol:done:<job_id>
          └───────────┬───────────┘
                      ▼
                 ra2ol-game 或其他平台客户端
                      │
                      ▼
                 本地 gamemd-spawn.exe -SPAWN
                      │
                      ▼
                 回传 rc + stats.dmp
```

## 2. 大厅容器内部结构

入口是 `docker/entrypoint.sh`，对外只有一个 HTTP 端口（`$PORT` 或 `$NOVNC_PORT`，默认 `6080`）：

1. **Xvfb + Fluxbox**：无头显示。
2. **x11vnc + websockify + nginx**：浏览器通过 `/vnc.html` 操作大厅。x11vnc（5900）和 websockify（6082）只监听 `127.0.0.1`。
3. **HTEsport.Client.exe**：运行在 Wine prefix `/opt/ra2ol/prefix`。
4. **Wine builtin `htesport.dll`**：由 `lobby/wine_shims/` 编译，通过 `DllOverrides` 对 `gamemd-spawn.exe` 生效，不替换游戏目录里的原版 DLL。
5. **传输层**：
   - `RA2OL_TRANSPORT=http`（默认）：容器内启动只绑定 `127.0.0.1:6379` 的 Redis，以及 `docker/http_bridge.py`（`127.0.0.1:6081`，`BRIDGE_PORT` 可改）。nginx 把 `/api/*` 反代到桥接。
   - `RA2OL_TRANSPORT=redis`：空壳直接连接外部 Redis。

可选代理：设置 `RA2OL_PROXY` 后，`docker/fwd_proxy.py` 把 `svr.htplat.com:17411` 转到 `127.0.0.2:17411`，支持 HTTP CONNECT 与 SOCKS5。

中文字体：`docker/configure_prefix_fonts.py` 把 SimSun / Microsoft YaHei 等替换为 Noto Sans CJK SC。

## 3. HTTP 桥接协议

对战端只需访问大厅的 HTTP 端口。设置了 `RA2OL_API_TOKEN` 后，所有 `/api/*` 请求必须带：

- `Authorization: Bearer <token>`，或
- `X-Token: <token>`

未设置令牌时不鉴权，公网部署应始终设置。iPad 接入见 [env-setup.md](env-setup.md#7-局域网大厅与-ipad-接入)。

### 3.1 `GET /api/health`

健康检查。成功返回 JSON，例如：

```json
{
  "ok": true,
  "transport": "http",
  "queue": "ra2ol:launch",
  "queue_len": 0,
  "auth": true
}
```

Redis 不可用时返回 `503`。

### 3.2 `GET /api/launch?timeout=25`

长轮询领取一局任务。

- `timeout` 限制在 1–55 秒，默认 25 秒。
- 队列为空返回 **204 No Content**，对战端应立即再次请求。
- 有任务返回 **200** JSON。请求头含 `Accept-Encoding: gzip` 时响应 gzip 压缩，并带 `Content-Encoding: gzip`。

```json
{
  "job_id": "20261228_153000_42",
  "cmd": "Z2FtZW1kLXNwYXduLmV4ZSAtU1BBV04=",
  "files": {
    "spawn.ini": "<Base64>",
    "mp.dat": "<Base64>",
    "spawner.xdp": "<Base64>"
  }
}
```

大厅空壳写入 Redis 队列 `ra2ol:launch`（`RA2OL_REDIS_QUEUE` 可改）的是 `key=value` 文本，不是 JSON。桥接 `BLPOP` 后转成上述 JSON，Base64 字段原样转发。

任务一旦发出，客户端在收到响应前断开，任务就丢了；协议没有确认机制，需要重新发起对局。

#### `cmd` 的编码

Redis 队列中的 `cmd=` 行和 JSON 字段 `cmd` **都是命令行原始字节的 Base64**。

- 生产端：`lobby/wine_shims/htesport_shim.c` 在 `DllMain` 中读取 `GetCommandLineA()` 的原始字节（不含结尾 NUL），编码后 `RPUSH`。
- 格式：RFC 4648 标准字母表（`A-Z a-z 0-9 + /`，`=` 补齐），单行。不用 URL-safe Base64，不转码。字节是 Wine 进程 ANSI 代码页的字节。
- 示例：`Z2FtZW1kLXNwYXduLmV4ZSAtU1BBV04=` 解码一次得到 `gamemd-spawn.exe -SPAWN`。空字符串表示没有命令行（缺字段也按空字符串转发）。
- iPad 消费端：明文 HTTP 通道（`aot/runtime/ra2_bridge_client.c`）与 HTTPS 通道（`targets/ipad/app/Sources/Bridge/RA2BridgeCore.swift`）遵循同一契约，解码后提供最多 255 字节的命令行给 Swift 与运行时；超过 255 字节或含 NUL 时，客户端在写文件前拒绝该任务且不覆盖既有对局文件。双通道在落盘 `spawn.ini` 时均会将 `[Tunnel]` 与 `[Other1..7]` 中形如 `Ip=-<digits>` 的负有符号 32 位十进制中继地址还原为点分 IPv4 `a.b.c.d`。
- Linux 消费端：`game-client/ra2ol_game_cli.py` 不执行收到的 `cmd`，固定启动本地 `gamemd-spawn.exe -SPAWN`。
- 兼容旧数据：C 客户端仍接受旧版大厅发送的明文 `cmd`。只有字段不是合法的规范 Base64 时才按明文保留。`lobby/lan_lobby.py` 现在也发送 Base64；`POST /api/enqueue` 接收明文 `cmd` 并负责编码。

### 3.3 `POST /api/done/<job_id>`

游戏进程退出后回传结算。`job_id` 只允许 `[A-Za-z0-9_.-]{1,128}`。请求体为 JSON：

```json
{
  "rc": 0,
  "stats_dmp": "<stats.dmp 的 Base64，可为空>"
}
```

- 字段名是 `stats_dmp`。桥接和局域网大厅也接受旧字段 `stats.dmp` 并打印 WARNING；两者都有时以 `stats_dmp` 为准。
- 领取完整任务后，C 客户端会删除目录里上一局留下的 `stats.dmp`（`ra2ol-game` 在开局前做同样的事），避免本局没有结算数据时上报旧结果。
- `stats.dmp` 缺失或为空时仍返回 200，但打印 WARNING。C 客户端此时返回 `RA2_BRIDGE_NO_STATS`（-2），表示已上报但没有结算数据。
- 请求体上限 16 MiB。JSON 不是对象、`rc` 不是整数、`stats_dmp` 非法时返回 400。

桥接把结果写入 Redis 列表 `ra2ol:done:<job_id>`（`rc=` / `stats.dmp=` 行），600 秒过期。大厅空壳 `BLPOP` 这个键，把 `stats.dmp` 写回游戏目录，以 `rc` 作为 `gamemd-spawn.exe` 的退出码，大厅据此结算。

同一 `job_id` 只转发第一次成功写入的结果。之后的重复上报（例如响应丢失后客户端重试）仍返回 200，响应中 `rc` 是第一次的值并带 `"duplicate": true`，日志记为 `duplicate /api/done ignored`。`RPUSH` 失败返回 503 时不记录，重试会正常转发。去重记录保存在桥接进程内存中，保留 1 小时、最多 4096 条，桥接重启后清空。

成功响应：

```json
{ "ok": true, "job_id": "20261228_153000_42", "rc": 0 }
```

`game-client/ra2ol_game_cli.py` 请求时发送 `Accept-Encoding: gzip`，自动解压 gzip 响应。iPad 明文 HTTP 通道（C `ra2_bridge_client.c`）请求 `identity`，收到 gzip 响应返回 -1；iPad HTTPS 通道（`Foundation.URLSession`）原生支持 TLS 1.2/1.3、SNI、ALPN/HTTP2、系统 CA 信任链与 gzip 自动解压。

## 4. 可选 Redis 传输

大厅空壳和对战端可直连同一 Redis，跳过 HTTP 桥接。

空壳认证顺序：

1. `RA2OL_REDIS_PASSWORD` 为空：不发 `AUTH`。
2. 只有密码：`AUTH <password>`。
3. 同时设置 `RA2OL_REDIS_USERNAME` 和密码：`AUTH <username> <password>`（Redis 6+ ACL）。

随后：开局 `RPUSH <RA2OL_REDIS_QUEUE> <payload>`；等待结算时循环 `BLPOP ra2ol:done:<job_id> 30`，超时继续等，断线后重新 `AUTH`。

对战端 Redis 模式需要 `pip install redis`，并配置相同的 host / port / username / password / queue。

## 5. Wine 10.0 补丁

在 Debian trixie 上从源码编译 Wine 10.0（先 64 位、再 32 位），应用 `docker/patches/` 的两个补丁：

| 补丁 | 作用 |
| --- | --- |
| `binutils2.44.patch` | 修复用 binutils-mingw-w64 2.44 构建 Wine 时的崩溃（Wine bug 57819 / Debian 1101977）。通过 `output_import_section()` 区分普通导入段与延迟导入段。 |
| `ntdll-delayload-signed-iat-offset.patch` | `LdrResolveDelayLoadedAPI` 的 IAT 偏移改为有符号类型，允许负偏移。HTEsport / 游戏相关模块的延迟加载依赖这一点。 |

产物安装到 `/opt/wine-10.0`，也用于编译 `htesport.dll` 空壳。Linux 对战端建议用同一版本。

镜像分两层：`Dockerfile.wine` 生成 `ghcr.io/ntdll1/ra2cloud-wine:10.0`；`Dockerfile` 以 `ARG WINE_BASE_IMAGE` 为基础生成大厅镜像。详见 [env-setup.md](env-setup.md#镜像拆分与-ci)。

## 6. `binkw64.dll` 空壳

游戏进程会加载 Bink 视频库 `binkw64.dll`。Wine 下原版 Bink DLL 常无法正常工作，导致启动失败或卡在片头。

`game-client/wine_shims_game/` 提供 Wine builtin 空壳（`binkw64_shim.c` + `binkw64.spec`）：导出原版所需的 `_Bink*Ex` 函数，全部为空实现（打开视频返回 `NULL`）。预编译产物 `i386-windows/binkw64.dll` 是 32 位 PE，带 Wine builtin 标记。

在游戏用的 Wine prefix 中执行一次 README 中的 `wine reg add ... binkw64 builtin`。之后 `gamemd-spawn.exe` 加载空壳，跳过 Bink 视频。这是 **Wine 专属**机制。该 DLL 不是游戏文件。

## 7. 构建期文件获取与 `FETCH_GAME`

`Dockerfile` 默认 `ARG FETCH_GAME=0`（Compose 的 `.env` 默认 `1`）：

- **`FETCH_GAME=0`**：跳过 `docker/build_fetch.sh`。镜像不含 HTEsport 客户端和 HTRA2Game。
- **`FETCH_GAME=1`**：安装 HTEsport 1.1.1.0，再直接下载官方 `game.7z`（`GAME_7Z_URL`，默认 `http://8.140.28.142:90/game.7z`）组装 `C:\HTRA2Game`，**不需要登录**。然后写入注册表 `HKLM\Software\HTESport` 的 `GamePath=C:\HTRA2Game`，大厅据此认为游戏已安装；`entrypoint.sh` 在游戏目录存在但该值缺失时补写。`SKIP_GAME_DOWNLOAD=1` 跳过游戏下载。脚本退出前清空 prefix 里的登录痕迹、日志和临时文件。

HTEsport 安装包由 Inno Setup 6.3.0 制作，Debian 自带的 `innoextract` 1.9 解不开，所以基础镜像从源码构建 `innoextract` 1.10-dev。

没有预装游戏时，可在容器启动后通过 noVNC 手动下载。建议挂载 `/opt/ra2ol/prefix`。

账号只通过 BuildKit secrets（`ra2ol_user` / `ra2ol_pass`）传入。

## 8. 把对战端移植到其他平台

大厅留在服务端（局域网大厅或 Docker 大厅），其他平台只实现游戏侧：

1. 访问大厅 HTTP 入口。
2. `GET /api/health` 确认连通与鉴权。
3. 循环 `GET /api/launch?timeout=25`，带 `Authorization: Bearer <token>`。
4. 收到 200 后解析 JSON（gzip 时先解压），解码 `cmd` 的 Base64，把 `files` 写成 `spawn.ini`、`mp.dat`、`spawner.xdp`。
5. 启动游戏，对局结束后读取 `stats.dmp`。
6. `POST /api/done/<job_id>`，提交 `{ "rc": ..., "stats_dmp": "..." }`。

对战端不需要运行 HTEsport 大厅、安装大厅 prefix、连接 Redis（除非选 Redis 模式）或了解 nginx / noVNC。Linux 参考实现是 `game-client/ra2ol_game_cli.py`；Windows 参考实现是 `game-client/ra2ol_win_client.ps1`；iPad 实现为 HTTP/HTTPS 双通道桥接（明文 HTTP 走 `aot/runtime/ra2_bridge_client.c` POSIX socket，HTTPS 走 `targets/ipad/app/Sources/Bridge/RA2BridgeSession.swift` + `RA2BridgeCore.swift` 原生 `URLSession`，可直接对接 Cloudflare Tunnel `https://*.trycloudflare.com`、公网 Nginx TLS 反代或 PaaS HTTPS 容器）。

游戏联机的 UDP 流量不经过 HTTP 桥接，而是按 `spawn.ini` 的 `[Tunnel]` 走，见 [PROGRESS_ra2.md](PROGRESS_ra2.md#tunnel-udp-中继)。
