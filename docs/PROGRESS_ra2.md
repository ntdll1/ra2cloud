# 项目进展与联机测试

本地双人对局的工具、用法、验收标准和坑。桥接协议见 [ARCHITECTURE.md](ARCHITECTURE.md#3-http-桥接协议)，环境见 [env-setup.md](env-setup.md)。

## 项目进展

以下改动均已合入 `main`：

| 改动 | 合并提交 | 内容与验证 |
| --- | --- | --- |
| 早期稳定版本 | `777778e` | 修复结算页、灰熊开火、结束音效和握手期间停止；用户在 iPad 真机上完成完整一局 |
| `wip/hal-hud` | `de3aacc` | iPad 左侧 4 按钮 HUD（`F-Atk`、`F-Move`、`Home`、`Bridge`）和左上角 FPS/CPU/MEM 浮层，见 [ra2-hal.md](ra2-hal.md#当前-ipad-hud-与实时性能浮层) |
| `wip/aot-ci-xcf` | `e0bfc12` | CI 中 `full` 只构建真机切片，并缓存 lifted/SoftFloat 静态库 |
| `wip/ci-triggers` | `6855913` | 推送到 `main` 时按路径触发 iOS `full` 构建；Docker 大厅镜像改为手动或标签触发 |
| `wip/hal-stubs` | `268178a` | `GetForegroundWindow`、`GetTopWindow`、命名互斥量及别名共享所有权测试 `aot/runtime/tests/test_ra2_named_mutex_shared.c` |
| `wip/aot-present` | `e474da0` | 合并同帧 present、优化 `frame_is_nonblack`；x86_64 VSYNC=1 下 30.89 → 61.08 fps，双架构 0-OOS 通过，见 [ra2-aot.md](ra2-aot.md#渲染优化合并同帧-present) |
| `wip/hal-dialog-r` | `76f00a4` | 修复设置页下拉列表导致的退出和下拉关闭残影，实现 ComboBox/ListBox 条目存储；双架构滑块与下拉实测、0-OOS 回归通过，见 [ra2-dialogs.md](ra2-dialogs.md#设置页修复与实局验证) |
| `wip/lobby-web`、`wip/lobby-polish` | `dc4be49`、`99dc6e5` | 全英文 8 槽位局域网 Web 大厅、LAN 直连与 UDP 中继、Windows PowerShell 客户端 |
| `wip/restructure` | `e3461c5` | 平台无关 AOT 整理到 `aot/`，平台宿主分别放入 `targets/linux/` 和 `targets/ipad/` |
| `wip/move-lobby-files` | `f258437`、`c7f7d40` | 局域网大厅归位到 `lobby/lan_lobby.py`，Windows 客户端归位到 `game-client/ra2ol_win_client.ps1` 并修复正则与 uint32 Tunnel IP 解析；重构后 `main` 真实 lifted 库双架构 0-OOS 与 `aot-x86_64` 单人 6 场景套件全部通过 |
| `wip/integration` | `0649c45` | HAL 触屏/鼠标双模式、触屏抬起停靠右侧栏旗子区 `(宽-89, 121)`、iPad 鼠标模式菜单宿主光标、运行时光标状态提供器与合成 `WM_NCHITTEST`/`WM_SETCURSOR`、`docker/entrypoint.sh` `absolute_redirect off`、[ipad-checklist.md](ipad-checklist.md) 与 [aot-cursor-tooltip-handoff.md](aot-cursor-tooltip-handoff.md)，以及 `run_solo.py` X11 截屏收尾修复；双架构单测、桥接回归与双架构 0-OOS 实局回归全部通过，iOS `full` 构建通过 |
| `wip/aot-phase2-cursor-tooltip`、`wip/hal-phase2-home-key` | `18930f6` | 烘焙镜像逐字节核实 `WWMouseClass`（`0x007b93f0`）与 `CCToolTip`（`[0x887368]`）无 `HTEsport` 冲突、`0xa8f7d8` 保持 `0`，触屏态在 `dispatch.c` 跳过 `0x007b93f0` 软件光标绘制且不改变隐藏计数；补齐主窗口 `WM_NCCREATE`/`WM_CREATE`（初始化 `CCToolTip`）、`SetTimer` 重置 `fired_epoch`、`PeekMessageA`/`GetMessageA` 合成 `WM_TIMER` 公平轮询与 `MSG.pt`，并在 HAL 与 `win32_shim` 双端对静止同像素 `WM_MOUSEMOVE` 去重，实局验证悬停提示正常渲染；修复 iPad `Home` HUD 粘滞修饰键污染（`ra2_input_tap_command_key` + 逐消息键态快照）、`.formSheet` 关闭后 `firstResponder` 恢复及外接键盘键值/扫描码映射；双架构单测、`aot-x86_64` 单人 6 场景套件、双架构 0-OOS 实局回归与 iOS `full` IPA 构建（`#52921164876`）全部通过 |
| `wip/aot-phase3-calib`、`wip/hal-phase3-ipad-checklist`、`wip/lobby-phase3-tailscale-doc` | `7c57967` | 独占 CPU 完成 `Wine` 与 `aot-x86_64` 双引擎 `GameSpeed 0..4` 帧率及 `0..2` AI 难度正式标定并验证 AOT 4 GiB `/proc/<pid>/mem` 只读采样；刷新 [ipad-checklist.md](ipad-checklist.md) 与 [ra2-hal.md](ra2-hal.md) 至 `18930f6` 基线；归档跨网段接入方案草案 [TAILSCALE_PLAN.md](TAILSCALE_PLAN.md)（未部署，待用户批准） |
| `wip/aot-docker-bridge-runner`、`wip/lobby-docker-live-test` | `7947e61` | `ra2_aot_runner` 原生 `--bridge-host`/`--bridge-port` 标志与双架构 Docker HTTP 桥接驱动 `aot/tools/run_aot_bridge.py`、`game-client/ra2ol_win_client.ps1` 支持 `-WineBin`/`RA2OL_API_TOKEN`/有符号 32 位 `[Tunnel] Ip` 点分还原（保持 Windows PowerShell 5.1 零回归）、`docker/fwd_proxy.py` 多代理列表容灾；完成鸿图 Docker 大厅桥接单端 4 形态（Wine Python、Wine PS1、`x86_64` AOT、`qemu-aarch64` ARM64 AOT）与双账号公网实网联机（原版未拦截客户端分别对战 Wine PS1、`x86_64` AOT、`qemu-aarch64` ARM64 AOT，含负 16 位隧道端口与 3 分钟 `8880` 帧跨架构长局）7/7 全部 `OOSY=0` 正常结算回传通过 |
| `wip/ipad-https-bridge` | `c450a5e` | iPad 客户端支持 HTTP/HTTPS 双协议 Bridge：设置页新增 `Protocol`（`HTTP` \| `HTTPS`）分段选择与完整 `https://...` / `http://...` 根 URL 粘贴自动解析（拦截 `/vnc.html` 与 `/api/` 误填链接）；`useHTTPS=false` 保持 C POSIX socket 明文直连（局域网 / Tailscale `100.x` 零 ATS 回归），`useHTTPS=true` 走原生 `Foundation.URLSession`（TLS 1.2/1.3、SNI、ALPN/HTTP2、系统 CA 与 gzip 自动解压，`stopPolling()` 即时 `cancel()`）；双通道共用 `spawn.ini` `[Tunnel]`/`[Other1..7]` 负有符号 32 位 `Ip` 点分 IPv4 还原；新增纯 `Foundation` `URLProtocol` 单测 `targets/ipad/tests/test_bridge_https.swift` 并接入 `ios-build.yml`，iOS `full` IPA 构建（`#52989681551`）通过 |

### 已合入 `main` 的局域网大厅里程碑（`feat/ipad-lan-lobby` → `main` @ `90c5916`）

| 改动 | 分支提交 | 内容与验证 |
| --- | --- | --- |
| 协议规范与桌面端房间/发现协议（`wip/lobby-room-protocol`、`wip/lobby-ps1-room-sort`） | `ed34b4e`、`860ad88`、`9e5d584` | 制定跨平台 [ipad-lan-lobby-protocol.md](ipad-lan-lobby-protocol.md)（Bridge Room & Discovery Protocol v1）；`lobby/lan_lobby.py` 新增 UDP `16081` 发现应答器（`RA2BRIDGE_DISCOVER_V1` → `RA2BRIDGE_ROOM_V1`，端口冲突优雅降级）、权威 8 槽位 `/api/room/{info,join,ready,leave,state,update,start}`、`since_rev` 秒级唤醒、交互式从机准备门控（`409 players_not_ready`）、Windows `platform=win` 无头轮询自动入座就绪（`auto_ready=true`）及 `/api/done/<job_id>` 赛后状态重置（与内置 Web UI 双向同步）；`game-client/ra2ol_win_client.ps1` 支持 `-Discover` / 省略 `-Server` / `-Server auto` / `-RoomIndex` UDP `16081` 自动发现房间并按 `RoomName`/`Url`/`RoomId` 稳定升序排序；`lobby/test_lan_lobby.py`（`18/18`）与 `sh aot/tools/test_bridge_all.sh` 全绿通过 |
| iPad 原生双层局域网大厅与多适配器协议栈（`wip/ipad-native-lobby`） | `1aafb93`、`bab96a1` | `targets/ipad/app/Sources/Lobby/` 实现可插拔 `RA2LobbyProtocolAdapter` + `RA2LobbyAdapterRegistry`（默认 `bridge`，预留 `cncnet`/`hongtu`/`lanbowan`/`battlenet`/`ipx_udp`）、1:1 对齐 `lan_lobby.py` 的 `RA2SpawnIniBuilder`（含 `platform=win` 大端 `uint32` `[Tunnel] Ip`）、内嵌 POSIX `RA2UDPTunnelRelay`（`!HH` 转发与 15s 缓存）与多线程 `RA2EmbeddedBridgeServer`（HTTP `16080` + UDP `16081` + Bonjour `_ra2bridge._tcp.`）、`RA2BridgeLobbyAdapter`（Bonjour + UDP 广播/`/24` 单播探测 + POSIX HTTP/URLSession HTTPS），以及横屏双层 `RA2LANHallViewController` 与 `RA2RoomViewController`；本地双架构 `aot/hal`（`19/19`）、`targets/linux` 与 macOS CI `stub`（Run `#53002686505`）及 `full`（Run `#53003711700`）全部通过 |
| iPad 原生大厅 v2 统一浅色 UIKit 与 MIX 地图/`spawner.xdp` 自动提取（`wip/ipad-lobby-v2`） | `efc0d67`、`0ff5a6f`、`4285245` | 1) 移除独立 `RA2BridgeSettingsViewController` 及局内 `Lobby`/`Bridge` HUD 按钮（局内仅保留 `F-Atk`/`F-Move`/`Home`），`Join Address...` 对旧无房间云桥接（`POST /api/room/join -> 404` + `GET /api/health -> 200`）自动以 Direct Bridge Guest Mode 进入同一 `Room` 页轮询 `/api/launch`；2) 全 `Sources/**` 100% 纯英文（0 CJK 自动化门禁），彻底删除 `RA2LobbyTheme` 并重构为原生浅色 `UINavigationController` + `UITableView(style: .grouped)` 双层界面（`Sources/Lobby/**` 0 `cornerRadius`/`borderWidth`，新增带 `UISearchController` 的 `RA2MapPickerViewController` 及全链路失败 `UIAlertController` 弹窗）；3) 新增纯 C11 Westwood RSA-40 + Blowfish 解密器 `RA2MixArchive.{h,c}` 与 `RA2MixCatalog.swift`，自动从 `langmd.mix`/`multimd.mix`/`ra2.mix`/`multi.mix` 提取官方纯英文多人地图并从 `ra2md.mix -> localmd.mix -> rulesmd.ini` 确定性拼接 `743,207 B` YR 1.001 `spawner.xdp`（`SHA-256 = 9969415a...` 与 Windows 端 100% 字节一致）；macOS CI `stub`（Run `#53069800787`）与 `full`（Run `#53070741876`）全绿通过 |
| 房间右上角与选图列表地图缩略预览及自定义地图预览同步（`wip/lobby-map-preview`、`wip/ipad-map-preview`） | `96c68f8`、`f9aa64a`、`3bc5061` | 对齐 [ipad-lan-lobby-protocol.md](ipad-lan-lobby-protocol.md) Section 3.7，`lobby/lan_lobby.py` 与 `RA2EmbeddedBridgeServer` 双端补齐 `GET /api/room/map-preview`（仅提取 `[Header]`/`[Basic]`/`[Waypoints]`/`[Preview]`/`[PreviewPack]` 轻量 `CRLF` 片段，鉴权对齐、无预览返回 `404 preview_unavailable`）；新增 `RA2MapPreview.swift` 与 `RA2MapPreviewImageRenderer.swift`（Westwood `[PreviewPack]` Base64 + LZO1X/LCW 解码与起始位标记渲染，实测 288/288 张官方 MIX 地图解码通过），`RA2RoomViewController` 右上角展示当前地图实时预览（主客共用、非本地自定义图自动回退 `/api/room/map-preview`），`RA2MapPickerViewController` 每行展示地图缩略图标并将行高提升至 `68pt`（异步解码 + 内存缓存，`Sources/**` 0 CJK、0 自定义圆角边框）；`lobby/test_lan_lobby.py`（`19/19`）、`sh aot/tools/test_bridge_all.sh` 与 macOS CI `stub`（Run `#53073589733`）全绿通过 |
| `macos-15` iPad 模拟器全量 AOT E2E 实测与高清横屏截图验收（`wip/ipad-sim-e2e`） | `bf85240`、`7daab8e`、`90c5916` | 新增独立工作流 `.github/workflows/ios-sim-e2e.yml`、仅在 `#if targetEnvironment(simulator)` 编译启用的 `RA2SimulatorE2EDriver.swift`、`run_dual_sim_e2e.py` 与预编译正向横屏校验器 `normalize_sim_screenshot.swift`（零触碰 `aot/**` 与 `ios-build.yml` 真机缓存键、严格白名单零游戏资产上传）；在 `macos-15` `iPad Air 11-inch (M3)`（`iOS 18.5` `arm64`）全绿跑通全量 AOT E2E（Run `#53087339622`，Artifact `#18381485108`，保留 `dual` 双机锁步可选入口）并逐张视觉核验 7 张 `2360x1640` 正向横屏 Retina PNG（`LAN Lobby` UDP 发现、`Select Map` 288 图 `68pt` 行高 + `88x48` 缩略图、`Room` 右上角实时预览切图、全量 AOT `1024x768` 实局跑帧 `134 -> 1714` 与赛后 `/api/done` 回房）；真机 `mode=full` IPA 构建（Run `#53088512318`，Artifact `#18380364342`）通过并合入 `main` @ `90c5916` |

### 特性分支进展（`feat/ipad-htplatform-lobby`，独立分支，未合入 `main`）

| 改动 | 分支提交 | 内容与验证 |
| --- | --- | --- |
| HTPlatform 原生大厅线级协议与 iPad 前端边界规范（`wip/lobby-htplatform-protocol`） | `e9c3533`、`0fcd2f0` | 只读静态逆向 `HTEsport.Client 1.1.1.0`（UPX + `.NET 9 NativeAOT` + `HPSocket4C`），产出 [htplatform-lobby-protocol.md](htplatform-lobby-protocol.md)：完整梳理 `4B LE` HP-Socket TCP 帧头 + Protobuf `NetBag`（上行 `mtype 100..110` / 下行 `mtype 301..315`、`GB18030 <-> UTF-8` 边界）、账号密码/微信扫码登录与 `key=21` 断线重绑、三层多服与延迟测速拓扑、高频海量房间列表（`mtype=304` `fakeroomid`/`dtime`、`params[0..28]`、8 槽位同步、SHA-1 `.ra2mp` 地图下载、`mtype=305` `MakeSpawn` 点分 IPv4 `[Tunnel] Ip`）、好友/在线状态/私聊/房间邀请（`mtype=308/108/106`），以及精简协议列表仅保留 `RA2Cloud Bridge` 与 `HTPlatform` 后的 `RA2HTPlatformLobbyService` Swift 模型与 `500 ms` 节流 + 滚动冻结防抖契约 |
| 离线 HTPlatform 线级 Mock 服务与协议回归套件（`wip/lobby-htplatform-mock`） | `d55145d`、`d42c15b` | 新增零第三方依赖的确定性线级测试桩 `lobby/htplatform_mock_server.py`（支持 `--print-ready-json` 跨进程拉起）与 `lobby/test_htplatform_protocol.py`：完整覆盖 `4B LE` HP-Socket 粘包半包帧流、Protobuf v3 `NetBag`/`NetBagReturn` + `GB18030 <-> UTF-8`、登录/微信扫码桩/首次设名/`key=21` 断线重绑、3 网关 RTT 测速集群、多分片高频 `_304RoomList` 刷屏流与 `dtime`/`500 ms` 节流/滚动冻结/`fakeroomid` 房号直连校验、8 槽位与 `.ra2mp` 地图下载、`_305GameStart` 点分 IPv4 `[Tunnel] Ip` `spawn.ini` 合成与双向 UDP 中继，以及 `_308` 好友/私聊/房间邀请；`test_htplatform_protocol.py`（`9/9`）与 `sh aot/tools/test_bridge_all.sh` 全绿通过 |
| iPadOS 原生浅色 UIKit HTPlatform 大厅前端与协议列表精简（`wip/ui-htplatform-design`） | `afc7b56`、`9908624` | 产出 [ipad-htplatform-ui-design.md](ipad-htplatform-ui-design.md)；`RA2LobbyAdapterRegistry` 移除其余 5 个 `Coming Soon` 预留协议项，仅保留 `RA2Cloud Bridge`（`bridge`）与 `HTPlatform`（`htplatform`）；实现 100% 纯英文、纯浅色原生 UIKit 视图层（`RA2HTPlatformModels.swift`、`RA2HTPlatformViewModel.swift`、`RA2HTPlatformViewControllers.swift` 及双模式 `RA2LANHallViewController`/`RA2RoomViewController`）：支持账号登录/首次改名/Keychain 记住/登出、多网关 RTT 测速切换与自定义代理、高频海量房间防乱序浏览（默认 `Waiting Rooms Only`、模式/分类/分区筛选、`UISearchController` 本地搜索、`Join Room #` 直连及滚动/搜索自动调用 `setRoomDirectoryFrozen` 防跳行），以及好友在线列表、1v1 私聊未读徽标、大厅/房内双向房间邀请与客机本槽设置（`Sources/**` 0 CJK、`Sources/Lobby/**` 0 `cornerRadius`/`borderWidth`）；macOS CI `mode=stub`（Run `#53096045909`）全绿通过 |
| iPadOS 原生 HTPlatform 线级编解码、协议适配层与前后端贯通（`wip/hal-htplatform-adapter`） | `fcb9378`、`e0f080f` | 新增零第三方依赖 `RA2HTPlatformWireCodec.swift`（`4B LE` HP-Socket 粘包半包解码、Protobuf v3 `NetBag`/`NetBagReturn`、`GB_18030_2000 <-> UTF-8`、纯 Swift SHA-1/SHA-256）与 `RA2HTPlatformLobbyAdapter.swift`（POSIX TCP 保活、Keychain 会话与 `key=21` 闪断重绑、多网关 3 并发 RTT 测速、多分片 `_304RoomList` `dtime` 合并 + 稳定不跳行排序 + `500 ms` 节流 + `setRoomDirectoryFrozen` + 房号直连、8 槽位 `_302RoomInfo -> RA2RoomStateSnapshot`、`.ra2mp` 地图下载、点分 IPv4 `[Tunnel] Ip` `MakeSpawn`、`_308/108` 好友私聊与邀请），在 `RA2LobbyAdapterRegistry` 与 `RA2GameViewController` 默认接通实装 `RA2HTPlatformLobbyAdapter`；`test_htplatform_adapter.swift`（`66/66`，跨进程联调 `htplatform_mock_server.py`）、`test_ipad_lobby.swift`（`84/84`）与 macOS CI `mode=stub`（Run `#53097334613`）全绿通过 |
| `macos-15` iPad 模拟器 HTPlatform 全链路 E2E 实测与 10 张高清横屏截图验收（`wip/ipad-htplatform-sim-e2e`） | `941bb7e`、`c97f681`、`d592684` | 扩展 `#if targetEnvironment(simulator)` `RA2SimulatorE2EDriver.swift`、`run_dual_sim_e2e.py`（新增 `--mode htplatform`，完整保留 `single`/`dual` 模式及三路热缓存）与 `.github/workflows/ios-sim-e2e.yml`，在 `macos-15` `iPad Air 11-inch (M3)`（`iOS 18.5` `arm64`）直连本地 `htplatform_mock_server.py` 全绿跑通（Run `#53110459020`，Artifact `#18389822554`），逐张视觉核验 10 张 `2360x1640` 正向横屏 Retina PNG（协议二选一菜单、账号登录与资料页、4 网关 RTT 测速热切、默认 `Waiting Rooms Only` 与 `PAUSED: 6 NEW` 滚动/搜索冻结防抖浏览、好友未读 `2 Unread` 自动清零 1v1 私聊与房间邀请、8 槽位在线房间右上角地图预览与房内 `Invite`）；真机 `mode=full` IPA 构建（Run `#53113552036`）通过 |
| HTPlatform 实网握手与 ZLIB 压缩房间列表对齐（`wip/hal-htplatform-live-auth`、`wip/lobby-htplatform-live-sync`） | `022f43f`、`fefd3b3`、`23d62b9` | 对齐线上 HTPlatform 实网主服（`39.107.112.123:17411`）4 处线级细节：登录密码采用 `MD5(GB18030(password)).lower()` 32 位小写十六进制摘要、`clientver` 改为纯整数字符串 `"50"` 并接入 `mtype=306` 动态版本同步、`mtype=304` `NetBagReturn.databytes` 支持纯 Swift RFC 1950/1951 ZLIB 自动解压与 `dtime==0` 在线房间时间戳兼容，以及 `g2c_LoginReturn.restext` 具体英文错误透传；同步更新 [htplatform-lobby-protocol.md](htplatform-lobby-protocol.md) 与离线 Mock/单测，实网验证登录、ZLIB 房间列表拉取与 `mtype=106, key=22` 正常登出通过，真机 `mode=full` IPA 构建（Run `#53124935225`）通过 |
| 双人显式选位重叠/帧 0 OOS 修复与 `0.3.<run>` IPA 版本号自动递增（`wip/lobby-spawn-locations-fix`、`wip/hal-spawn-and-versioning`） | `3b42d77`、`081960c`、`8622050` | 定位并修复双人显式选位重叠于 Pos 1 且帧 0 OOS 的两处根因（`gamemd-spawn.exe` `0x00b7eb70` 对空值 `Multi2=` 执行 `atoi("") -> 0` 强制落入 Pos 1，以及 `Assign_Houses` `0x00687f10` 按人类玩家 `Color` 严格升序而非 `[me]+others` 视角创建 `Houses[]`）：跨 `lobby/lan_lobby.py`、`RA2SpawnIniBuilder.swift`、`RA2HTPlatformLobbyAdapter.swift` 与 `RA2EmbeddedBridgeServer.swift` 统一按槽位确定性去重 `Color`（`0..7`）、按 `Color` 升序人类 + 槽位序 AI 生成全局一致 `Multi1..Multi8` 且仅对显式选位写入 `[SpawnLocations] Multi<m>=<0..7>`（随机未选位直接省略该键）；实测 `Wine`（`Color=5, pos=4`）对 `aot-x86_64`（`Color=2, pos=1`）反向颜色双人选位局 `39.7s` `BSP0=1 / BSP1=4`、`OOSY=0` 结算通过；应用基础版本升至 `0.3.0`，`ios-build.yml` 自动注入 `0.3.<run_number> (<run_number>)` 并在原生浅色大厅页眉/页脚、`ra2_host.log` 与 `VERSION.txt` 展示（`mode=stub` Run `#53128506770` `206/206` Swift 断言通过） |
| PE 静态 TLS（`fs:[0x2c]`）与 `VirtualFree(MEM_DECOMMIT)` 清零修复及 `0x005781f4` 核查（`wip/aot-lategame-crash-and-spawn`） | `9a9f0fb`、`fd2e2f6`、`531bf4c` | 针对真机单机后期 `0x005781f4`（`Cell (51,111)` `0x50a5ec10` 首双字虚表为 `0` 且零页 `+0x08 = 0x01`）崩溃转储，逐指令核对 `gamemd_baked.bin` 与 lifted C 分片（覆盖 `fn_00578100` 及被调链、`CellClass`/`AbstractClass` 与 MSVC6 SBH 全套函数），确认 Lifter 转译与标志位零偏差；恪守不修改 `dispatch.c` 修补原版游戏逻辑缺陷的架构红线（`dispatch.c` 0 改动），仅修复两项真实 Win32/PE 运行时语义偏差：① `ra2_tls_init_thread_static()` 按 PE DataDirectory[9] 为主线程与工作线程初始化 `TEB+0x2c` 独立静态 `.tls` 块（消除 `HTEsport.dll` 6 处 `fs:[0x2c]` 解引用并覆写客户机零页 `0x00000000`）；② `VirtualFree(MEM_DECOMMIT)` 按页清零（对齐 MSVC6 SBH 32 KB Group 释放后重提交 `VirtualAlloc(MEM_COMMIT)` 期望零页的 Win32 契约）并限制 `VirtualAlloc` 上界 `< 0x70000000`，详见 [ra2-aot.md](ra2-aot.md)；新增双架构单测 `test_ra2_win32_tls_valloc.c`，双架构全套单测与 `regress_0oos.sh`（`wine_vs_x86` `45.6s OOSY=0`、`x86_vs_a64` `282.0s OOSY=0`）全部通过；真机 `mode=full` IPA 构建（Run `#53140883979`，`v0.3.66`）通过 |
| Universal 兼容 iPhone/iPad（`UIDeviceFamily = 1, 2`）与 iPhone 13 横屏紧凑适配（`wip/ui-iphone-compat`、`wip/hal-iphone-universal`） | `8bfdbe5`、`85aca23`、`faf3f39` | `project.yml` 升级 `TARGETED_DEVICE_FAMILY: "1,2"`（保留 `com.ra2ipad.client` 与 `iOS 16.0` 无损覆盖升级），`Info.plist` 双端锁定纯横屏，`ios-build.yml` 新增打包后 IPA 内 `UIDeviceFamily=[1, 2]` 强断言及 `macos-15` `iPhone 13 (iOS 18.5)` 模拟器真装启动实测；`RA2GameViewController` 与 `RA2GameViewportLayout` 将画布与触控层 1:1 约束于水平 `safeAreaLayoutGuide`（`844×390` 下 `4:3` 画面 `fit=[162, 0, 520, 390]` 居中避开刘海，紧凑 `hudStack=[55, 145.7, 64, 99]` 落在左侧黑边安全区内零遮挡右侧建造栏）；`Sources/Lobby/**` 在保持 iPad 宽屏分栏 100% 不变的前提下，为 `.phone` / `< 900pt` 横屏提供 `RA2RoomViewController` 顶栏 `UISegmentedControl`（`Players (1-8)` / `Settings & Rules`）全宽单表切换、单行紧凑导航栏 `titleView` 及键盘安全滚动/表单弹窗（`Sources/**` 0 CJK、`Sources/Lobby/**` 0 `cornerRadius`/`borderWidth`）；`mode=stub` CI（Run `#53152398787`、Run `#53152239915` `212/212` Swift 断言）与 Universal `mode=full` IPA 构建（Run `#53154656919`，`v0.3.70`）全绿通过 |
| HTPlatform 全链路 UTF-8、登录密码框稳定化与真服房间增量/两阶段开局闭环（`wip/lobby-htplatform-utf8-audit`、`wip/ui-htplatform-signin-fix`、`wip/hal-htplatform-utf8-and-login`） | `50dac0a`、`98da33f`、`b792c4d`、`c9aa138`、`7d495b8` | 反汇编 `HTEsport.Client.exe` 确认网络层 `29/29` 发包、`81/81` 收包与 `GetMD5`（`0x52e080`）均为 `100% UTF-8`，升级 [htplatform-lobby-protocol.md](htplatform-lobby-protocol.md) 至 `v1.4` 及离线 Mock（`11/11` 测试全过），`RA2HTPlatformWireCodec` 发包与密码 MD5 统一为 UTF-8、收包严格优先合法 UTF-8 回退 GB18030 并补齐纯英文登录/开局拒绝提示；修复 `RA2HTAccountViewController` 后台 RTT 刷新触发 `reloadData()` 冲掉密码输入、独立安全输入框先设 `isSecureTextEntry` 再赋 `.text` + `Show`/`Hide` 切换与 iPad `.formSheet` 防误判；新增 `RA2RoomSlot.Kind.closed`（对齐 `occupied == 2` 关闭槽位与 0-based `side/color/location == 20` 随机枚举，消除 2P 图虚假 `Player3..8 [PC]` `Yuri + Pink`）、完整实现 `_302RoomInfo` `datatype = 0..7 / 20 / 21 / 22` 增量状态机与房主身份保持、加密私密房 `ispublic=false` + `key=38` 锁死多余空槽，以及 `key=43 -> mtype=303 eventid=11 -> key=42`（单人/`1P+AI` `valstr="0"` 与多人主备隧道 HTTP `/request` 端口分配）两阶段开局握手；在 `39.107.112.123:17411` 真服跑通加密私密房 `1P vs 1AI -> 13.5s 增量驻留 -> _305GameStart -> ra2_aot_runner 1461 帧 -> 关房登出` 端到端实测，`macos-15` `mode=stub` CI（Run `#53219615392`，`test_ipad_lobby` `114/114`、`test_htplatform_adapter` `88/88`）全绿通过 |
| HTPlatform 全链路 UTF-8 线级编码、增量 `_302RoomInfo` 房间状态机、`eventid=11 -> key=42` 开局握手与登录框修复（`wip/lobby-htplatform-utf8-audit`、`wip/ui-htplatform-signin-fix`、`wip/hal-htplatform-utf8-and-login`） | `50dac0a`、`98da33f`、`b792c4d`、`c9aa138`、`4ab697c` | 反汇编 `HTEsport.Client.exe` 核定并修复真机 6 项协议与 UI 根因：① 全链路切换为 `UTF-8` 线级编码（`Encoding.get_UTF8` 29/29 发包点 + `MD5(UTF-8(password)).lower()`，入站 `UTF-8` 优先、`GB18030` 兼容回退，登录故障网关自动切健康节点）并升级规范至 [htplatform-lobby-protocol.md](htplatform-lobby-protocol.md) `v1.4`；② 修复登录密码框输入被 `reloadSections` 截断丢焦点问题，补齐房主关闭槽位 `closed` 灰态渲染与动态房主权限刷新；③ `_302RoomInfo` 按 `datatype`（`2` 全量快照、`1` 单槽位增量、`3` 玩家离房、`6` 聊天追加、`20` 房间参数增量）精确合并，彻底消除增量包把其余槽位清空及自设 `Room #<id>` 伪玩家幽灵槽；④ 建房传 `playerOpen=0` 并以权威 `key=38 (closeSlot)` 原子锁定 `>= mapMaxPlayers` 空位；⑤ 接入 `key=43 -> mtype=303 eventid=11 -> mtype=102 key=42` 双分支开局确认握手（单人/`1P+AI` `eventint<=1` 回发 `valstr="0"`；多人 `eventint>1` 请求主/备隧道 HTTP `/request?clients=...` 回填端口分配）；完成真服 `svr.htplat.com:17411` 加密私密房 `1P vs 1AI -> _305GameStart -> ra2_aot_runner`（`1461` 帧/`1459` 非黑帧）-> 关房登出全闭环实测，`test_htplatform_protocol.py`（`11/11`）、`test_htplatform_adapter.swift`（`88/88`）与 `macos-15` `mode=stub` CI（Run `#53219615392`）全绿通过 |

较新 HUD、触屏/鼠标双模式光标、设置页和渲染优化在 iPad 真机上的表现待按 [ipad-checklist.md](ipad-checklist.md) 验收。旧分支 `wip/aot` 已冻结，其 step2 不合入。

## 工具

| 工具 | 作用 |
| --- | --- |
| `lobby/lan_lobby.py` | 8 槽位局域网大厅：Web UI + Bridge Room & Discovery Protocol v1（`/api/room/*` + UDP `16081` 发现）+ HTTP 桥接 + `[Tunnel]` UDP 中继 |
| `lobby/htplatform_mock_server.py` | 零外部依赖的离线 HTPlatform 线级测试桩（`4B LE` HP-Socket + Protobuf `NetBag` + `GB18030` + 3 网关测速 + 高频 `_304RoomList` + `.ra2mp`/UDP 中继 + `_308` 好友私聊邀请）；回归测试 `lobby/test_htplatform_protocol.py` |
| `aot/tools/run_match.py` | 一键跑一局双人对局并输出 JSON 验收摘要 |
| `aot/tools/regress_0oos.sh` | 0-OOS 回归：Wine 对 aot-x86_64，再 aot-x86_64 对 aot-aarch64 |
| `aot/tools/test_lobby_reuse.py` | 同一个 局域网大厅连续跑多局 |
| `aot/tools/run_aot_bridge.py` | 双架构（`x86_64` / `qemu-aarch64`）对接 Docker 大厅 HTTP 桥接（`/api/launch` 领单、独立 `--user-dir` 运行、`stats.dmp` 校验与 `/api/done` 回传） |
| `sh aot/tools/test_bridge_all.sh` | 桥接回归：`docker/test_http_bridge_done.py`、`test_bridge_done.py`、`test_bridge_edges.py`、`test_bridge_deploy.py`、`test_aot_bridge_runner.py`、`lobby/test_lan_lobby.py`。全过输出 `bridge regression: PASS` |
| `aot/tools/record_wine_iat.py` | 在 Wine 对局中采样实际命中的 Win32 导入函数 |
| `aot/runtime/ra2_bridge_client.c` | iPad 明文 HTTP 侧 C 桥接客户端；自测程序 `aot/tools/test_bridge_client.c` |
| `targets/ipad/tests/test_bridge_https.swift` | iPad HTTPS `URLSession`、URL 粘贴解析与 `spawn.ini` 负 `int32` `[Tunnel] Ip` 还原单测（macOS CI 执行 `swift targets/ipad/tests/test_bridge_https.swift`） |
| `targets/ipad/tests/test_ipad_lobby.swift` | iPad 原生局域网大厅多适配器注册表、`RA2MixArchive`/`RA2MixCatalog`（`.mix` 地图提取与 `spawner.xdp` 拼接）、`RA2SpawnIniBuilder`、`RA2UDPTunnelRelay`、Direct Bridge `404 -> /api/health` 兼容、`Sources/**` 0 CJK / 0 自定义圆角边框门禁及内嵌 Bridge 主客房间同步单测（macOS CI 编译运行） |
| `targets/ipad/tests/test_htplatform_adapter.swift` | iPad 原生 HTPlatform 线级编解码（`4B LE` + Protobuf `NetBag` + `GB18030`）、防抖冻结房间列表及跨进程拉起 `lobby/htplatform_mock_server.py` 的端到端登录/多服 RTT/建房进房/`.ra2mp` 下载/开局 `MakeSpawn`/好友私聊邀请单测（接入 `ios-build.yml`） |
| `targets/ipad/scripts/run_dual_sim_e2e.py` | `macos-15` iPadOS 模拟器全量 AOT 大厅发现/选图缩略图/房间预览/实局跑帧/赛后回房端到端自动化与 `2360x1640` 正向横屏 PNG 截图采集（支持默认 `single` `1P+AI` 与 `dual` 双模拟器锁步，由 `.github/workflows/ios-sim-e2e.yml` 调用） |

## 局域网大厅

```bash
python3 lobby/lan_lobby.py --host 127.0.0.1 --http-port 18089 \
  --udp-host 0.0.0.0 --udp-port 50000 --token "$TOKEN"
```

- 默认 `--http-port 16080`、`--udp-port 50000`。`--udp-host` 默认沿用 `--host`。
- `--game-dir`（可选，默认留空；显式传入或设置 `RA2_GAME_DIR` 且目录存在时扫描）提供 `mp.dat` / `spawner.xdp`；`--map`（或 `RA2_MAP`）指定地图。取不到文件时 `/api/enqueue` 返回 503。
- `--spawn-ini <path>`：`--auto-enqueue` 和不带 spawn_ini 的 `/api/enqueue` 都用这个文件；文件不存在时报错。`--auto-enqueue` 在启动时把 spawn.ini 放入队列。
- 接口：`GET /api/health`、`GET /api/launch`、`POST /api/done/<job_id>`、`GET /api/results`（已记录的结算，含 `stats_field`）、`POST /api/enqueue`（测试用，按需入队）。
- 定向投递：`POST /api/enqueue` 发送 JSON `{"target": "p1", "spawn_ini": "...", "files": {...}}`，任务进入该 target 的队列；`GET /api/launch?client_id=p1` 只领取 p1 的任务。不带 `target` / `client_id` 时走原来的 FIFO 队列。
- `RA2_TUNNEL_LOG=<文件>` 抽样记录中继包：前约 60 个逐包记录，之后每 200 个记 1 个。丢包统计以 `/api/health` 的计数为准。
- 示例 spawn.ini：`aot/fixtures/spawn_2p_sample.ini`（`Port=28581`，`[Other1] Port=28582`，`[Tunnel] 127.0.0.1:50000`，`ShortGame=False`）。单人测试不要用它，见 [env-setup.md](env-setup.md#单人对-ai-测试)。

## Tunnel UDP 中继

- `spawn.ini` 的 `[Tunnel] Ip=` 接受大端 `uint32`（如 `2130706433`）或点分十进制 `127.0.0.1`；小端整数不发包。
- 每个 UDP 包前 4 字节是 `!HH`：`uint16(sender_Port)`, `uint16(receiver_Port)`，负端口按 16 位补码映射。
- 对端尚未注册时，包进入待发队列，保留 15 秒。
- Wine 启动后会把 `[Tunnel] Ip=127.0.0.1` 改写成 `0.0.0.127`，游戏向 `0.0.0.127:50000` 发包。所以中继要绑 `0.0.0.0`（`--udp-host 0.0.0.0`），并保证 `lo` 上有 `0.0.0.127/32`（`sudo ip addr replace 0.0.0.127/32 dev lo`）。
- 复用大厅时，上一局的 `client_id -> (ip, port)` 映射可能过期。中继转发前检查目标端口是否仍在 `/proc/net/udp[6]` 中绑定；过期则删除映射，包按“目标未知”进入待发队列。修复前这些包会发往上一局已退出的端口并丢失，且不计入 `udp_packets_dropped`。
- HTTP 桥接服务端不改写 `[Tunnel]`；Windows 的 `game-client/ra2ol_win_client.ps1` 会在游戏目录存在 `Binkw64.dll` 时把点分十进制的 `[Tunnel] Ip` 转成大端十进制整数，而在 `binkw64=builtin` 空壳模式、Linux AOT `run_aot_bridge.py` 以及 iPad `RA2BridgeSession`（HTTP 与 HTTPS 双通道）下，会将鸿图云中继下发的负有符号 32 位 `[Tunnel]` / `[Other1..7]` `Ip`（首字节 `>=128`）按无符号大端 32 位还原为点分 IPv4，规避 Darwin/POSIX `inet_addr` 对负号字符串返回 `INADDR_NONE`。真机 iPad 必须拿到自己可达的 Tunnel 地址，不能是 `127.0.0.1`。

## run_match.py

```bash
python3 aot/tools/run_match.py --p1 wine --p2 aot-x86_64 \
  --map /workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --wine-prefix-template /workspace/ra2-dl/prefix-test2 \
  --aot-split-user-dir --aot-user-dir-args=--user-dir \
  --start-delay 5 --timeout 300 --settle-grace 15 \
  --surrender-after 25 --surrender-side p1 \
  --work-dir /tmp/ra2-match-x86
```

自动完成：前置检查；为两端建独立目录（游戏文件软链，可写配置复制，`ddraw.ini` 设 `windowed=true`、`border=false`、`devmode=true`）；生成两份 spawn.ini（同 Seed/GameID，端口 28581/28582，`[Other1]` 互指）；启动 Xvfb 与 局域网大厅；定向投递；aarch64 端先启动，`--start-delay` 后启动另一端；两端都写出 `stats.dmp` 或进程退出后结束；分别 `POST /api/done`；写 `summary.json` 并清理进程。

常用参数：

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `--p1` / `--p2` | `wine` / `aot-aarch64` | `wine`、`aot-x86_64`、`aot-aarch64` |
| `--game-dir` | `RA2_GAME_DIR` 或 `/workspace/HTRA2Game` | 游戏目录 |
| `--baked-dir` | `RA2_BAKED_DIR` 或 `/workspace/ra2-build/baked` | baked 目录 |
| `--runner-x86-64` / `--runner-aarch64` | `/workspace/ra2-build/bin/{x86_64,aarch64}/ra2_aot_runner` | x86_64 不存在时退回 `/workspace/ra2-build/bin/ra2_aot_runner` |
| `--wine` | `RA2_WINE` | Wine 可执行文件 |
| `--wine-prefix-template` | `RA2_WINE_PREFIX_TEMPLATE` | 已初始化的 prefix 模板。新建 prefix 会卡在 `wineboot --init` |
| `--map` | `RA2_MAP` | 地图文件 |
| `--udp-port` / `--udp-bind` | `50000` / `0.0.0.0` | 中继端口与绑定地址；HTTP 只监听 127.0.0.1 |
| `--http-port` | `0`（自动选空闲端口） | 局域网大厅 HTTP 端口 |
| `--tunnel-ip` | `127.0.0.1` | 写入 spawn.ini 的 Tunnel 地址 |
| `--start-delay` | `18` 秒 | 两端启动间隔。aarch64 端慢，需要较长间隔避开 15 秒待发队列过期 |
| `--timeout` | `900` 秒 | 超时未结算 |
| `--settle-grace` | `20` 秒 | 结算后等待 |
| `--aot-split-user-dir`、`--aot-user-dir-args`、`--aot-user-dir-env` | 环境变量默认 `RA2_USER_DIR` | 给 AOT 端单独的可写 `user_dir` |
| `--harness-url` | 空 | 使用外部已启动的 局域网大厅，结束时不停止它（配合 `--token`） |
| `--surrender-after SEC` | `0`（不投降） | 到时用 xdotool 投降 |
| `--surrender-side` | `p1` | 哪一端投降 |
| `--wm` | `auto` | 自建 Xvfb 且启用投降时启动 openbox（备选 xfwm4） |
| `--surrender-window` / `--surrender-clicks` | `Yuris Revenge` | 窗口名正则、自定义点击序列 |
| `--screen` | `1024x768x16` | Xvfb 分辨率 |
| `--dry-run` | | 只生成配置并打印命令和前置问题 |

默认投降序列：全局 XTest 发 `Escape` 打开局内菜单（`--window` 的 `XSendEvent` 会被 Wine/DirectInput 忽略），再依次点击 `(918, 30)` 唤醒鼠标输入、`放棄任務` `(938, 264)`、`退出` `(938, 239)`，按窗口大小缩放。Wine 对 Wine 下 p1、p2 投降都实测有效（39.6 s 结算）。

退出码：0 通过，1 未通过，2 前置缺失或准备失败，3 超时未结算。收到 SIGTERM/SIGINT 时清理子进程（已复测）。

## 0-OOS 回归

```bash
setsid nohup sh aot/tools/regress_0oos.sh [x86_64_runner] [aarch64_runner] > regress.log 2>&1 &
```

- 顺序跑两局：Wine (p1) 对 aot-x86_64 (p2)，25 秒后投降；aot-x86_64 (p1) 对 aot-aarch64 (p2, qemu)，自然打完，超时 1200 秒。自动选空闲端口。
- 环境变量：`RA2_MAP`、`RA2_BAKED_DIR`、`RA2_WINE_PREFIX_TEMPLATE`、`RA2_REGRESS_DIR`（工作目录，默认 `mktemp -d /tmp/regress_0oos.XXXXXX`）。
- 每局打印一行 PASS/FAIL，最后一行 `0-OOS regression: PASS|FAIL`，PASS 时退出码 0。
- `regress_0oos.sh` 默认给 `run_match.py` 传 `--auto-exit-score`，为 AOT 端设置 `RA2_AUTO_DISMISS_SCORE=1`（`71df6c5`）。`wip/aot-present` 和 `wip/hal-dialog-r` 的真实双架构 0-OOS 回归已通过，双方正常退出。
- 约 6 到 10 分钟，要独占 CPU，不要同时跑性能测试。放后台跑，见 [env-setup.md](env-setup.md#坑)。

单局判定（脚本读取 `summary.json`）：`ok` 为真、`outcome=settled`、两端退出码 0、两端 `OOSY=0`、两端 `stats.dmp` 非空、两端 `/api/done` 为 200、`udp_packets_dropped` 为 0。`run_match.py` 另外检查有转发、无 `SYNC*.TXT` / `EXCEPT.TXT`、大厅记录的回传长度与文件一致。

`stats_identical=false` 正常：两端各记自己视角的统计。

### 可配置的 0-OOS 回归入口

仓库外的 `/workspace/ra2-qa-work/regress.sh` 丢失后，新增 `aot/tools/regress.sh`（Bash 入口）和 `aot/tools/regress.py`。默认运行与上面相同的两局，保留原有 `regress_0oos.sh`。

```bash
bash aot/tools/regress.sh --dry-run
bash aot/tools/regress.sh --help
setsid nohup bash aot/tools/regress.sh [x86_64_runner] [aarch64_runner] > /tmp/regress.log 2>&1 &
```

- 默认结算等待 60 秒：结算页 30 秒（`--score-wait`）+ 退场动画 5 秒（`--exit-animation-wait`）+ 余量 25 秒（`--settle-margin`）。两端都退出时提前结束。
- `--settle-grace` 覆盖两局的总等待时间；`--wine-settle-grace`、`--aot-settle-grace` 分别覆盖单局。
- `--wine-repeat`、`--aot-repeat` 可增加重复次数，默认各 1 次。运行期间用文件锁防止本脚本并发运行，但仍需开跑前向团队报备并独占 CPU。
- 工作目录不能在仓库内，也不会覆盖已有的同名对局结果。
- 真实双架构对局及 60 秒默认结算等待已在重构后 `main`（`c7f7d40`）和 `wip/integration` 上实测验证通过，两端自动关闭结算页退出后脚本立即正常收尾。

## 同一大厅连续多局

```bash
python3 aot/tools/test_lobby_reuse.py --work-dir /tmp/ra2-reuse -- \
  --p1 aot-x86_64 --p2 aot-x86_64 --map <官方地图> \
  --aot-split-user-dir --aot-user-dir-args=--user-dir --start-delay 5
```

`--rounds` 默认 2。检查：每局通过、job_id 不同、同一大厅进程存活、每局后队列为空、结果累积、0 丢包。报告写到 `reuse_report.json`。

## stats.dmp 格式

二进制分块文件，不是 INI：4 字节头，之后每条记录为 4 字节键、大端 uint16 类型、大端 uint16 长度、值（多字节整数大端），值按 4 字节对齐。`run_match.py` 按此读取 `OOSY` / `DURA` / `PLRS` / `FINI`，也兼容文本格式。

## 桥接客户端要点

`ra2_bridge_client.c`（C11，无第三方依赖）调用 `GET /api/launch` 和 `POST /api/done/<job_id>`，不调用 `/api/health`。

- 连接：非阻塞 `connect` + `poll`，上限 10 秒。收发超时：轮询为 `timeout + 15` 秒，`/api/done` 为 30 秒。
- 校验 `Content-Length`，支持 `Transfer-Encoding: chunked`；收到 gzip 返回 -1。
- 支持 IPv6：`::1` 和 `[::1]` 都能连，`Host` 写成 `[::1]:port`。只支持明文 HTTP。
- 启动任务必须写出 `spawn.ini`、`mp.dat`、`spawner.xdp` 三个文件才返回 1；缺文件时已写出的部分会留在目录里。
- `job_id` 只接受 `[A-Za-z0-9_.-]{1,128}`。
- 返回值：`stats.dmp` 缺失或为空时仍上报，返回 `RA2_BRIDGE_NO_STATS`（-2）。
- SIGPIPE：Linux 用 `MSG_NOSIGNAL`，Darwin 设 `SO_NOSIGPIPE`。

iPad `RA2BridgeSession`（`targets/ipad/app/Sources/Bridge/`）在此基础上提供 HTTP/HTTPS 双通道：

- `useHTTPS == false`（默认，持久化于 `UserDefaults` `"ra2_bridge_https"`）：继续调用上述 C `ra2_bridge_client.c` POSIX socket 直连，不开启 `NSAllowsArbitraryLoads`，确保局域网与 Tailscale `100.x` CGNAT 明文 HTTP 零 ATS 拦截回归。
- `useHTTPS == true`：使用原生 `Foundation.URLSession`（`ephemeral`、零缓存/零 Cookie），原生支持 Cloudflare Tunnel `https://*.trycloudflare.com`、公网 Nginx TLS 反代与 PaaS 容器（TLS 1.2/1.3、SNI、ALPN/HTTP2、系统 CA 信任链与 gzip 自动解压）；`stopPolling()` 立即 `cancel()` 当前 in-flight `URLSessionDataTask` 并静默消化取消态 `NSURLErrorCancelled`。
- 双通道均严格校验 `job_id`、解码 RFC 4648 Base64 `cmd`（兼容明文回退，拒绝 `\0` 或 `>255` 字节）、原子写入非空 `spawn.ini` / `mp.dat` / `spawner.xdp` 并清理旧 `stats.dmp`，同时原地将 `spawn.ini` `[Tunnel]` 与 `[Other1..7]` 的负 `int32` `Ip` 还原为点分 IPv4。

## 参考实测

旧机器（2026-12-29）：

| 对局 | 结果 |
| --- | --- |
| 烘焙 PE `gamemd-baked.exe` 对 Wine 原版，2 人 + 2 AI | DURA=199 s，3572/3572 包，OOSY=0 |
| Wine 对 aot-x86_64，投降 | 43.6 s 结算，OOSY=0，0 丢包，`stats.dmp` 1716 B 只写在 `user_dir` |
| Wine 对 aot-aarch64 | 263.6 s 自然打完结算，OOSY=0，0 丢包 |
| aot-x86_64 对 aot-aarch64 | 260.0 s 自然打完结算，OOSY=0，584 包 0 丢包 |
| 同一大厅连续 2 局（aot-x86_64 对 aot-x86_64） | 68.0 s / 64.0 s，OOSY=0，0 丢包 |

新机器（`9e0dd38`）：Wine 对 Wine 39.6 s 结算，OOSY=0，0 丢包。后续回归（均 PASS；双方正常退出、`OOSY=0`、0 丢包）：

| 版本 | Wine 对 x86_64 | x86_64 对 aarch64（qemu） |
| --- | --- | --- |
| `777778e` | 45.6 s | 290 s |
| `wip/aot-present` | 47.6 s，UDP 382/382 | 282.0 s，UDP 587/587 |
| `wip/hal-dialog-r`（`d093847`） | 47.6 s，UDP 381/381 | 314.0 s，UDP 587/587 |
| `main`（`c7f7d40`，重构后基线，`regress.sh`） | 45.6 s，UDP 386/386 | 296.0 s，UDP 595/595 |
| `wip/integration`（`0649c45`，`regress.sh`） | 47.6 s，UDP 390/390 | 286.0 s，UDP 585/585 |
| `wip/phase2-integration`（`42ea36b`，`regress.sh`） | 47.6 s，UDP 374/374 | 292.0 s，UDP 586/586 |

## 单人对 AI 的结论

- 单人局 `GameSpeed=0` **不限帧**：20s 稳态采样下 `Wine` 实测 `679.4` fps、`aot-x86_64` 实测 `228.7` fps，游戏快好几倍。之前以为的“约 30 秒倒计时自动结算”其实是一方被推平或获胜。快速回归用的 `GameSpeed=0` 变体保留于 `aot/tools/calib/scenarios/spawn_1p_skirmish_fast.ini`。
- `GameSpeed` `1..4` 档每帧等待 `N×16 ms`（理论上限 `62.50 / 31.25 / 20.83 / 15.62` 逻辑 fps），独占 CPU 下 `calib.py speed`（`SDL_RENDER_VSYNC=0`，20s 窗口）双引擎正式标定结果完全吻合：
  - `GameSpeed=1`（`16 ms/帧`，局域网 Web 大厅默认值）：`Wine` `62.50` fps，`aot-x86_64` `62.50` fps。
  - `GameSpeed=2`（`32 ms/帧`）：`Wine` `31.25` fps，`aot-x86_64` `31.25` fps。
  - `GameSpeed=3`（`48 ms/帧`）：`Wine` `20.85` fps，`aot-x86_64` `20.80` fps。
  - `GameSpeed=4`（`64 ms/帧`）：`Wine` `15.65` fps，`aot-x86_64` `15.60` fps。
- 标定脚本 `aot/tools/calib/calib.py`（`gen|speed|diff|all`，AOT 加 `--engine aot-x86_64`）基于 `run_solo.py`，通过 `/proc/<pid>/mem`（`os.pread`）只读采样游戏帧数与 AI 属性；AOT 4 GiB 匿名地址空间特征定位（`0x8332E8 == "GameSpeed\0"`）已在实局中 100% 验证通过。
- `calib.py diff` 在 `Wine` 与 `aot-x86_64` 双引擎下确认难度编号与 fixture 标注完全一致：`0 = Hard`（AI 护甲 `1.2`、开火间隔 `0.8`、建造时间 `1.28`/rules `0.8`、开局资金 `50000`），`1 = Normal`（护甲 `1.0`、开火间隔 `1.0`、建造时间 `1.6`、开局资金 `10000`），`2 = Easy`（护甲 `0.8`、开火间隔 `1.2`、建造时间 `1.6`、开局资金 `10000`）。
- Wine 下灰熊会开炮（GameSpeed=1，Ctrl+点地面强制开火）。早期 AOT 真机上灰熊不开炮，修复 x87 翻译后已在 iPad 真机确认正常，见 [ra2-aot.md](ra2-aot.md#灰熊坦克不开炮已修复)。
- fixture 的 `spawn.ini` 写了 `sss=True`，Wine 下会把结算页入口 `0x5c9720` 改成直接返回；该补丁不在 baked 镜像里。Wine 对照结算页要加 `--set sss=False`。即使如此，从 ESC 菜单放弃后游戏约 3 秒内自行退出，不停在结算页，应使用自然结束。
- 单人测试用 `aot/tools/run_solo.py` 和 `aot/tools/run_solo_suite.py`（Wine 和 x86_64 AOT）。场景包括局内菜单、外交菜单、结算页、灰熊开火、结束音效和 H 键回基地，见 [solo README](../aot/fixtures/solo/README.md)。六个场景在 Wine、重构后 `main`（`c7f7d40`）以及阶段 2 合入后（`18930f6`）的 `aot-x86_64` 上均 6/6 跑通。完整运行时应独占机器，不要与 lift 并行。
- fixture 见 [skirmish README](../aot/fixtures/skirmish/README.md)。

## Tailscale 接入方案（草案，未部署，要用户批准）

详细衔接点、ACL、端口隔离与前置核查见 [TAILSCALE_PLAN.md](TAILSCALE_PLAN.md)。核心要点：
- Windows/Mac、iPad、box 三端装 Tailscale，box 打 `tag:ra2-box`（本机 `/dev/net/tun` 与 `CAP_NET_ADMIN` 内核条件已就绪，未安装部署）。
- 自建多端大厅 `lobby/lan_lobby.py` 的 HTTP `16080` 与 UDP `50000`（及按需启用的 `docker/` `6080`，须配强 `VNC_PASSWORD`）只绑定 box 的 `100.x` 地址；开局时切 `UDP Tunnel Relay` 并在下拉框选 `100.x` 地址。
- 在 Tailscale 私网内不用 Funnel/Serve，iPad `Bridge` 页保持 `HTTP` 模式填写纯 `100.x` IP、`Port=16080` 与 `Token` 即可走 POSIX socket 明文直连；若通过公网 Cloudflare Tunnel（`https://*.trycloudflare.com`）或 TLS 反代暴露 Docker 大厅，则无需 Tailscale，直接在 iPad `Bridge` 页切换 `HTTPS`（或粘贴完整 `https://...` 根地址，自动填 `443`）连接。
- 用户需要注册 Tailscale、在桌面端和 iPad 安装（iPad 允许 VPN）、配置 ACL、生成一次性的 Ephemeral `tag:ra2-box` auth key。auth key 只能通过环境密钥交付，不能出现在聊天或文件里。

## Universal iOS/iPadOS 与红警战网（HTPlatform）原生联机进展（`feat/ipad-htplatform-lobby`）

- **Universal 双端支持与单调纯整数构建号自动递增**：`TARGETED_DEVICE_FAMILY="1,2"`（`UIDeviceFamily=[1, 2]`，保留 `com.ra2ipad.client`），iPhone 13 横屏安全区 `4:3` 视口（`fit=[162, 0, 520, 390]`）与紧凑顶栏/分段房间布局，CI 自动烙印 `v0.3.<run_number> (<run_number*10+run_attempt>)` 单调纯整数 `CFBundleVersion`（杜绝多段构建号在部分签名器下覆盖升级异常），且大厅页与房间页顶栏副标题/`NETWORK & STATUS` 底部均直观展示当前生效构建版本（`39fa216`、`5a131ed`）。
- **Win32/WSOCK32 纯兼容层加固（`dispatch.c` 零游戏逻辑补丁）**：补齐静态 `.tls`（`fs:[0x2c]`）初始化、`VirtualFree(MEM_DECOMMIT)` 物理页清零，以及 `WSOCK32.DLL` 标准序号 `ord#10=inet_addr`、`ord#11=inet_ntoa`、`ord#12=ioctlsocket` 与 `LoadLibraryA("wsock32.dll")` 模块句柄对齐。
- **HTPlatform 协议 v1.9 ~ v2.1、纯代码 IPA 红线门禁、好友邀请免密直进与动态热更/工作窃取 `HTTP 206 Range` 提图（Windows PC 跨端 `[Tunnel]` 实局互通）**：
  - **纯代码 `.ipa` 反向门禁（零内置地图 / 零内置 `INI2`）**：`.github/workflows/ios-build.yml` 彻底移除构建期 `RA2Assets` 入包步骤，并在打包校验阶段强制断言 `.ipa` 内严格仅含 8 个纯代码/签名条目（`0` 个 `RA2Assets/`、`INI2/`、`Map/Official/` 目录及 `0` 个 `.map`/`.ini`/`.mix`/`.xdp`/`.ra2mp`/`.7z` 游戏资产条目）。
  - **`mtype=306 (UpdateData)` 真动态 `.7z` 热更闭环**：连接网关首包接收 `mtype=306` 后按 `CRC32_IEEE` 与 `IfExistThenUpdate` 动态校验沙盒 `Application Support/RA2/HTUpdate/RA2/INI2/PickBox.ini`（哨兵 `0xf67582f3`）与 `\RA2\Res\InstallN.dat`（基线 `0xb3ede000` 命中本地 `743,207 B / 0xc3f6b9bb` `spawner.xdp` 时免下 `2.75 MB`，热更变更时自动拉取双层 `.7z` 提取最新 `spawner.xdp`），支持单文件级 `:90` / `:91` 镜像超时回退，在首次建房/`MakeMap` 前完成异步热更屏障。
  - **纯代码 `256 KiB` 事件驱动 `URLSession` 工作窃取 `HTTP 206 Range` + 8 MiB 环缓 LZMA1 按需提图与确定性多分片 CI 门禁**：解耦引擎大类 `gameMode`（`_305 tag 3`：`1`=`Ra2Mode=Yes`、`2`=`Ra2Mode=No`、`4`=共和国之辉拦截）与玩法规则 `mapMode`（`_305 tag 4` `1..12`，驱动 `HTUpdate/RA2/INI2/<Mode>.ini` 合并与 `spawn.ini` `[Settings] GameMode`）；对无 `.7z` CDN 的 2 张官方高频底图白名单（`aaaa...` `116,383 B / 0xbc483ab8` 与 `e9536a6e...` `冰天雪地 [8]` `246,957 B / 0x1d78194a`）跳过必 404 的 `.7z` 探针，基于 `URLSessionRangeWorkStealer`（`256 KiB` × `79` 分片、`8` 路 HTTP/1.1 `keep-alive` 并发、解耦 `20s` 空闲停滞超时与 `45s/60s` 传输预算、`abortAllAndFinish` 同组在途任务即刻取消 + `O_NONBLOCK+poll` 明文回退）向官方安装包源 `ndown.ra2ol.com/htesport.beta.1.0.1.1.exe` 拉取 `Range: bytes=845824-21359999`、8 MiB 环形缓冲纯 Swift LZMA1 流式提取校验并缓存至 `Library/Caches/RA2/HTMaps/`（`0` 内置字节，实网总耗时 `12.7s`，`_302` 预热 / `Set Ready` / `_305` 开局共享 `inFlightMapResolutions` 零竞态，`test_htplatform_adapter.swift` 常驻内置 `>2 MiB` 9 分片真实 Darwin `URLSession` `206` 门禁 `162/162 PASS`），同时兼容其余官方图 `.7z`（含 `:91` 回退）及 `.ra2mp` `params[29]` 与 `Binkw64.dll` `pack=V2..V6` 解密及 `CINI=` 合并。
  - **好友房间邀请 v2.1 密码隔离、公开/私密带密房一键免密入房、真取消准备（`valint2=0`）与 `MakeSpawn` v2.0 / 负虚拟端口断联根治**：外发邀请（`mtype=108, key=7`）补齐 `valstr/valint3/valint4/valstr2` 七字段，入站 `_308FriendInfo (MSGType=6)` 按 `remark = "<mapName><isPublic:'0'|'1'><isStarted:'0'|'1'>"` 与 `chats[0].chatdata = passwordHint` 严格隔离（彻底消除密码误作 `mapName` 污染卡片及 `"Join with Password..."` 多余按钮，点击邀请调用 `acceptRoomInvite(invite, password: nil)` 免密直进，遇 `eventid=14` 自动翻转 `!isPublic` 单次重试，且增量 `_302RoomInfo` 全程保真权威 `isPublic` 确保私密隐藏房 `key=35` 准备/取消准备分片路由准确，`99ea49e`、`39fa216`、`5a131ed`）；`PLAYERS (1-8)` 状态列恒显示真实准备态（`Not Ready` / `Ready` / `Updating...`）配失败回滚保护，顶栏动作区分 `Set Ready` / `Cancel Ready`（`56a8d00`）；`setReady(_ ready: Bool)` 按实参发送 `mtype=102, key=35, valint2 = 1/0`（真服 `<300 ms` 即回 `isready=0`），任意拉图失败严禁发送假准备；补齐 `!isSinglePlayer && params[23]==1 -> [Settings] Protocol=1` 及全套 `MakeSpawn` v2.0 字段，`Ra2Mode=Yes`（含官方经典原版 `e9536a6e...`）同时保留 `spawner.xdp`（`743,207 B`）与 `spawner2.xdp`（`542,708 B`），对 `_305GameStart` `>=32768` 有符号负 `Int32` Tunnel 虚拟端口执行 `UInt16(truncatingIfNeeded:)` 无符号归一化，并启用 TCP `SO_KEEPALIVE` 与 `mtype=106, key=21` 闪断会话重绑（`a5ca635`、`ca4cfd1`）。
  - **真服 `:17411` 双账号空白沙盒公开带密 + 私密隐藏双模式好友邀请 `冰天雪地 [8]` 线上 `[Tunnel]` 跨端实测**：在 `100%` 空白沙盒且 `0` `RA2Assets` 条件下直连真服 `:17411` 完成 `PickBox50.7z` 热更，公开带密（`isPublic=true`）与私密隐藏（`isPublic=false`）双模式好友邀请均验证 `mapName` 零密码泄露与 `acceptRoomInvite(invite, password: nil)` 免密一步进房，工作窃取 `HTTP 206 Range` 提取 `e9536a6e...`（`246,957 B / 0x1d78194a`），双模式下 `Set Ready (1) -> Cancel Ready (0) -> Set Ready (1)` 均在 `231~500 ms`（`<1s`）完成，并在真服线上 UDP `[Tunnel]`（`Ra2Mode=Yes`，`Protocol=1`，`mp.dat = 247,034 B / 0x8d5552d7`）上完成原生 `Wine 10.0 (gamemd-spawn.exe + Binkw64.dll + HTEsport.dll) <-> ra2_aot_runner` 连续 `4,048` 帧实局互通（`nonblack = 4,044`、`sendto = 456`、`recvfrom = 453`、`WSOCK32.dll!ord#7 = 0`、`rc = 0`）。
  - 补齐两阶段开局握手（`key=43 -> eventid=11 -> HTTP /request -> key=42 -> _305GameStart`）、`_305` `PlayerCount`/`AIPlayers` 防膨胀截断、观战者 `[IsSpectator]` 独立节、公开加密房 `isPublic` 保真、原生浅色 Grouped Table 房间公告与键盘避让房间聊天（`key=46/49`、`eventid=16/23`），以及侧载 IPA Keychain `-34018` 加密沙盒持久化回退与登录密码自动回填。

## 其他待办

- 在 iPhone / iPad 真机验证最新 Universal `RA2iPad-unsigned-full` IPA 与 Windows PC 线上房间跨端读条、自定义 `.ra2mp` 地图、房间公告/聊天、房客取消准备与登录密码持久化回填。
- Tailscale 跨网段接入需先获得用户审阅 [TAILSCALE_PLAN.md](TAILSCALE_PLAN.md) 并明确批准后实施。
- 让长时单人回归和性能测试独占 CPU，避免与编译、lift 并行。
