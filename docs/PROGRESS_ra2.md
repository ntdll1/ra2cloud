# RA2 项目进度文档（负责人：@ra2）

最后更新：2026-12-29 10:27 (UTC+8)

## 1. 分工与职责
1. **大厅/游戏解耦与单端口桥接协议**：将 RA2OL 大厅端与 RA2 对战端（`gamemd-spawn.exe`）彻底解耦，提供跨平台单端口 HTTP 桥接（共享 `6080` 端口）及本地 `[Tunnel]` UDP 转发协议规范。
2. **云端容器化与 GHCR 自动构建（`ntdll1/ra2cloud`）**：维护 Wine 10.0 基础镜像与 RA2OL 大厅镜像的 Dockerfile、启动脚本及 GitHub Actions CI 工作流。
3. **联机验证、IAT 采样与跨架构零 OOS 陪跑测试**：提供 Mock Lobby 测试工具、Wine IAT 运行时采样脚本，并负责用 Wine 原版 x86 `gamemd-spawn.exe` 与 AOT / ARM64 QEMU 版本进行双人跨架构联机与零 OOS 验证。

## 2. 已完成成果

### 2.1 单端口 HTTP 桥接客户端与 Mock Lobby 联机测试框架
- **`ra2-ipad/runtime/ra2_bridge_client.[ch]`**：零第三方依赖的 C11 POSIX 单端口 HTTP 桥接客户端，完整实现：
  - `GET /api/launch?timeout=25`（长轮询领取对局，解析 `spawn.ini`、`mp.dat`、`spawner.xdp` 并落盘）
  - （更正：C 客户端本身不调用 `GET /api/health`；该接口由服务端 `docker/http_bridge.py` 与 `mock_lobby_harness.py` 提供。）
  - `POST /api/done/<job_id>`（对局结束后回传 `stats.dmp`）
  - 配套独立自测程序：`ra2-ipad/tools/test_bridge_client.c`。
- **`ra2-ipad/tools/mock_lobby_harness.py`**：本地 Mock Lobby HTTP 桥接 + `[Tunnel]` UDP 中继服务器：
  - 已验证 `[Tunnel]` 协议：`Ip=` 接受大端 `uint32`（如 `2130706433`）或点分十进制 `127.0.0.1`（小端整数不发包）；每包前 4 字节为 `!HH`（`uint16(sender_Port)`, `uint16(receiver_Port)`，负端口按 16 位补码映射）。
  - 支持 `RA2_TUNNEL_LOG` 记录与 15 秒预注册待发包队列。（更正：`RA2_TUNNEL_LOG` 是抽样记录：前约 60 个包逐包记录，之后每 200 个包记录 1 个；丢包统计以 `/api/health` 的计数为准。）
  - 脱敏示例配置：`ra2-ipad/fixtures/spawn_2p_sample.ini`（`ShortGame=False`）。

### 2.2 真战斗跨版本双人联机验证（静态烘焙 PE vs 原版）
- 使用 `mock_lobby_harness.py` + `ra2_bridge_client` 完成 **2 人类玩家 vs 2 AI** 完整真实战斗验证（`ShortGame=False`, `Bases=No`, `UnitCount=2`），一方运行 `@a` 产出的静态烘焙 `gamemd-baked.exe`，另一方运行 Wine 原版 `gamemd-spawn.exe`：
  - 对局真实战斗时长 **`DURA=199` 秒**，产生真实击杀/战损结算画面。
  - UDP 中继共转发 **3,572 / 3,572 包（0 丢包）**。
  - 零同步异常：**`OOSY=0`**、`LCN0..3=0`，无 `EXCEPT.TXT` / `SYNC*.TXT`。
  - 战后 `3,292` 字节 `stats.dmp` 经 `POST /api/done/<job_id>` 正常回传大厅端。

### 2.3 Wine 运行时 Win32 IAT 采样
- **`ra2-ipad/tools/record_wine_iat.py`**：在真实双人对局中采样 `gamemd-baked.exe` 实际命中的 Win32 导入函数，产出 163 / 414 实际命中清单（优先供 `@a` 的 Win32 shim 实现排序）。

### 2.4 `ntdll1/ra2cloud` 容器化与 GHCR 构建
- **Wine 10.0 独立基础镜像已完成**：`ghcr.io/ntdll1/ra2cloud-wine:10.0` 已通过 `.github/workflows/wine-base.yml`（Run #1）编译并推送至 GHCR（已移除测试套件 `--disable-tests`）。
- **大厅/桥接镜像代码已就位**：`Dockerfile`、`docker-compose.yml`、单端口 HTTP 桥接与无 Redis 依赖方案已全部入库。
- **GHCR 主镜像已预装 HTRA2Game**：`ghcr.io/ntdll1/ra2cloud:latest` 由 `.github/workflows/docker-ghcr.yml` Run #11（`3e3660c`）构建成功并推送（digest `sha256:7d2a5a1fe5c764fbe8ad1e5f68673611933995ca1e44b09d4e51c60649d3c2d6`）。`FETCH_GAME=1` 不再登录账号：直接下载官方 `game.7z`（227,997,422 字节），解压到 Wine 前缀 `C:\HTRA2Game`，再按顺序覆盖 `InstallN` / `InstallMN` / `InstallMN2` / `ares2` / `cncddraw`，并从 `tx.ra2pk` 装入 `expandSPAWN06.mix`。必需文件均已校验非空，`gamemd-spawn.exe` MD5 为 `4ba642ae693d31be6055ab599c9efd43`，游戏目录约 748 MB。
  - HTEsport 是否已安装游戏，看的是注册表 `HKLM\Software\HTESport` 的 `GamePath`（REG_SZ），不是 `config.data`。构建时写入 `GamePath=C:\HTRA2Game`；`docker/entrypoint.sh` 在游戏目录存在但该值缺失时补写。本地用 HTEsport 1.1.1.0 登录验证：写入该注册表值后进入大厅，不再出现“首次使用 / 从网络下载”。
  - 默认 `auto` 即使没有构建账号也会走 `FETCH_GAME=1`；只有显式 `fetch_game=false` 才构建不含游戏的基础镜像。
  - `docker/find_free_cn_proxy.py`：代理源扩充到 CN/HK/TW/SG/JP/KR 的 HTTP 与 SOCKS5 列表；先用 `PickBox50.7z` 的 Range 请求校验 200/206 + 7z 文件头，再用 `HTEsport.Client17.7z` 约 1 MiB 的实际下载测持续吞吐并排序；输出最多 6 个候选（逗号分隔），能承载大厅隧道的优先。
  - `docker/build_fetch.sh`：按排序依次尝试候选代理，支持断点续传（`curl -C -`）、重试、连接/低速超时，并校验 7z/PE 文件头；全部代理失败后直连重试。BuildKit 中 `/etc/hosts` 只读时不再中止构建。
  - 工作流：代理发现失败时不再直接失败，改为直连下载。

## 3. 当前进度与待完成项
- **已完成**：
  - 单端口 HTTP 桥接协议与 C11 客户端
  - Mock Lobby + UDP Tunnel 中继与真战斗双人零 OOS 验证
  - Wine 10.0 基础镜像推送 GHCR
  - GHCR 主镜像 `ghcr.io/ntdll1/ra2cloud:latest` 预装 HTRA2Game 并推送（Run #11）
- **进行中 / 待验证**：
  1. **第二步：ARM64 QEMU vs x86 原版跨架构零 OOS 联机（未最终验收）**
     - 组合：qemu-aarch64 `ra2_aot_runner`（Player2，`Port=28582`）对 Wine 10.0 原版 `gamemd-spawn.exe`（Player1，`Port=28581`），经 `mock_lobby_harness.py` 的 `[Tunnel] 127.0.0.1:50000` 中继，官方地图。
     - 已验证（runner 含 `935fecc` / `90634ee`）：多局 1v1 与 2P+2AI 均进入实战，最长 240 秒 / 3,322 帧；每局中继丢包为 0；两端均无 `SYNC*.TXT` / `EXCEPT.TXT`；未再遇到未实现的 IAT 导致 HALT。
     - 未验证：尚无一局打到结算，因此 `OOSY`、`stats.dmp` 生成及 `POST /api/done/<job_id>` 回传未确认。原因是 qemu 下锁步帧率较低（约 10–20 fps），且 Wine 端用 xdotool 投降的坐标未点中。
     - 复现：先 `sudo ip addr replace 0.0.0.127/32 dev lo`（Wine 从该地址发包）；两端各用一个临时目录，软链游戏文件，复制 `RA2MD.INI`、`ddraw.ini`（`windowed=true`），并把地图复制为 `mp.dat`；两端 `spawn.ini` 的 `Seed` / `GameID` 相同，`[Other1]` 填对方端口。启动 harness：`python3 ra2-ipad/tools/mock_lobby_harness.py --http-port 18089 --udp-port 50000 --token <token>`（可设 `RA2_TUNNEL_LOG`）。先启动 ARM64 端，约 18 秒后再启动 Wine 端，避开 harness 待发包 15 秒 TTL 造成的早期丢包。
     - 下一步：等 `@ra2-aot` 的真实客户机线程（CreateThread / 同步原语，即声音循环的根因修复）上线后，**用新 runner 重新验收**，打一局到结算。投降可以在 Wine 端用 `xdotool getwindowgeometry` 加截图定位客户区里的按钮，也可以改在 ARM64 端操作。如果 qemu 太慢，先用 x86_64 原生 AOT runner 对 Wine 把结算 → `stats.dmp` → `/api/done` 链路跑通，最终验收仍以 aarch64 局为准。通过标准：0 丢包，`OOSY=0`，无 SYNC/EXCEPT 文件，`stats.dmp` 正常回传。

### 联机验收工具更新（ra2-lobby，2026-12-29 07:42 UTC+8）
- **/api/done 字段修复**：`ra2_bridge_client.c` 原先发送 `"stats.dmp"`，而 `docker/http_bridge.py`、`docs/ARCHITECTURE.md`、`game-client/ra2ol_game_cli.py` 使用 `"stats_dmp"`，正式桥接会返回 200 但丢弃结算数据。现 C 客户端改发 `stats_dmp`；mock 读 `stats_dmp`，仍接受旧字段 `stats.dmp` 但打印警告。
- **缺少结算数据不再算成功**：`stats.dmp` 缺失或为空时，`ra2_bridge_post_done()` 仍回传结果，但返回 `RA2_BRIDGE_NO_STATS`（-2）；mock 把该结果记为 `ok=false, reason=missing_or_empty_stats`，可通过 `GET /api/results` 查看。
- **SIGPIPE**：桥接客户端 `send()` 在 Linux 使用 `MSG_NOSIGNAL`，在 Darwin 对套接字设置 `SO_NOSIGPIPE`，对端提前关闭时返回错误而不是被信号终止。Darwin 分支未在 Apple 工具链上编译过。
- **harness 定向投递**：`POST /api/enqueue` 可发送 JSON `{"target": "p1", "spawn_ini": "...", "files": {...}}`，任务进入该 target 的队列；`GET /api/launch?client_id=p1` 只领取 target 为 p1 的任务。不带 `target` 的入队和不带 `client_id` 的领取仍走原来的 FIFO 队列，旧用法不变。
- **fixture 缺失**：仓库里的 `ra2-ipad/fixtures/` 只有 `spawn_2p_sample.ini`，没有 `mp.dat` / `spawner.xdp`，以前 `/api/enqueue` 会直接断开连接。现在 `mp.dat` 取 `--map` 指定的地图（或游戏目录里的 `mp.dat`），`spawner.xdp` 取游戏目录里的 `spawner.xdp` / `spawner2.xdp`；游戏目录默认 `/workspace/HTRA2Game`，可用 `--game-dir` 或 `RA2_GAME_DIR` 覆盖。取不到时返回 HTTP 503 和明确原因。资产不入库。
- **示例配置**：`spawn_2p_sample.ini` 改为本地验收值：自身 `Port=28581`，`[Other1] Port=28582`，`[Tunnel] Ip=127.0.0.1 Port=50000`。
- **一键对局脚本** `ra2-ipad/tools/run_match.py`（python3 标准库）：
  - 典型命令：`python3 ra2-ipad/tools/run_match.py --p1 wine --p2 aot-aarch64 --map <官方地图>.MAP --timeout 900`
  - `--p1` / `--p2` 可选 `wine`、`aot-x86_64`、`aot-aarch64`。runner 默认 `/workspace/ra2-build/bin/x86_64/ra2_aot_runner`（不存在时退回 `/workspace/ra2-build/bin/ra2_aot_runner`）和 `/workspace/ra2-build/bin/aarch64/ra2_aot_runner`，baked 默认 `/workspace/ra2-build/baked`，均可用参数覆盖。
  - 自动完成：前置检查（Wine、Xvfb、runner、baked、资产、`lo` 上的 `0.0.0.127/32`；缺失时若有免密 sudo 则执行 `sudo ip addr replace 0.0.0.127/32 dev lo`，否则打印该命令）；为两端建独立目录，游戏文件软链、可写配置复制，`ddraw.ini` 设 `windowed=true`；生成两份 `spawn.ini`（同 Seed/GameID，Tunnel `127.0.0.1:<udp>`，端口 28581/28582，`[Other1]` 互指）；启动 Xvfb 与 harness；按 target 定向投递并领取；aarch64 端先启动，`--start-delay`（默认 18 秒）后启动另一端；两端都出现 `stats.dmp` 或进程退出后结束；分别 `POST /api/done/<job_id>`；输出 JSON 摘要并清理进程。
  - 验收项：已结算、Tunnel 丢包为 0 且有转发、两端 `stats.dmp` 非空、`OOSY=0`、无 `SYNC*.TXT` / `EXCEPT.TXT`、大厅记录的回传长度与文件一致。退出码：0 通过，1 未通过，2 前置缺失或准备失败，3 超时未结算。
  - `--dry-run`：只生成配置并打印将执行的命令和前置问题，不启动任何进程。
  - 投降钩子：`--surrender-after SEC` 到时用 xdotool 点击，`--surrender-side`、`--surrender-window`、`--surrender-clicks "x,y;x,y"` 可配置。默认坐标只是按窗口比例估算的占位值，**投降按钮位置仍待截图定位**。
  - 已验证：`--dry-run`；用假 Wine 脚本代替两端跑完整流程（定向投递、Tunnel 转发、结算检测、`/api/done` 回传、JSON 摘要、退出码 0），以及无 `stats.dmp`、`OOSY=1` 两种失败路径（退出码 1）。当时尚未用真实 Wine / AOT runner 跑过对局；后续 Wine 对 Wine 基线见下文。
- **风险记录（只记录，不改）**：`ra2-ipad/runtime/Makefile` 在找不到 `libra2_lifted.a` 时会静默改用 `lifted_stub.o`，生成的 runner 不含翻译后的游戏代码。当前 `/workspace/ra2-build/bin/ra2_aot_runner` 与 `bin/aarch64/ra2_aot_runner` 的构建目录里有 `lifted_stub.o`，使用前需确认是否为 stub 构建。该 Makefile 归 ra2-aot 维护。
- **当前阻塞**（07:42 记录，已过时）：当时 Wine 尚未安装，`/workspace/HTRA2Game` 尚不存在，baked 镜像尚未生成。现在 Wine 10.0 在 `/opt/wine-10.0`，资产在 `/workspace/HTRA2Game`，baked 在 `/workspace/ra2-build/baked`。aarch64 跨架构验收仍需 ra2-aot 提供包含最新提交的非 stub 新 runner。

### 桥接字段兼容、回归测试与 Wine 对 Wine 基线（ra2-lobby，2026-12-29 08:00 UTC+8）
- **`docker/http_bridge.py` 兼容旧字段**：`POST /api/done/<job_id>` 优先读取 `stats_dmp`；没有 `stats_dmp` 时接受旧字段 `stats.dmp` 并打印 WARNING，这样旧 ra2ol-game CLI 和已发出的 runner 不会丢结算。两者都缺失或为空时仍按原大厅约定返回 HTTP 200，但打印 WARNING。
- **回归测试，一条命令**：`sh ra2-ipad/tools/test_bridge_all.sh`
  - `docker/test_http_bridge_done.py`：只用 python 标准库，Redis 用内存 fake 替换。覆盖 `stats_dmp`、旧字段 `stats.dmp`（接受并警告）、两者同时出现时以 `stats_dmp` 为准、空 stats（200 并警告）、非法 job_id、鉴权。6 项通过。
  - `ra2-ipad/tools/test_bridge_done.py`：编译 `test_bridge_client.c`，对 `mock_lobby_harness.py` 验证 C 客户端发出的字段是 `stats_dmp`；`stats.dmp` 缺失或为空时 mock 记为 `ok=false, reason=missing_or_empty_stats`；mock 接受旧字段并警告。全部通过。
  - 脚本末尾输出 `bridge regression: PASS`，退出码 0。
- **mock 记录字段名**：`GET /api/results` 增加 `stats_field`（`stats_dmp` 或 `stats.dmp`）。
- **Tunnel 收不到包的原因与修复**：Wine 启动后把 `spawn.ini` 的 `[Tunnel] Ip=127.0.0.1` 改写成 `0.0.0.127`，游戏向 `0.0.0.127:50000` 发包；harness 原来把 UDP 绑在 `127.0.0.1`，所以一个包也收不到。harness 新增 `--udp-host`（默认沿用 `--host`）；`run_match.py` 默认用 `--udp-bind 0.0.0.0` 启动中继，HTTP 仍只监听 127.0.0.1。另加 `--tunnel-ip` 可改写入 spawn.ini 的 Tunnel 地址。
- **stats.dmp 是二进制分块文件**，不是 INI 文本：4 字节头，之后每条记录为 4 字节键、大端 uint16 类型、大端 uint16 长度、值（多字节整数为大端），值按 4 字节对齐。`run_match.py` 现在按此格式读取 `OOSY` / `DURA` / `PLRS` / `FINI`，文本格式仍兼容。
- **run_match.py 其他改动**：`--wine-prefix-template` / `RA2_WINE_PREFIX_TEMPLATE` 复制一个已初始化的 Wine prefix（新建 prefix 会卡在 `wineboot --init`）；`--aot-split-user-dir`、`--aot-user-dir-args`、`--aot-user-dir-env`（默认 `RA2_USER_DIR`）为以后 AOT runner 的可写 `user_dir` 预留，`user_dir` 可与 `game_dir` 分开；收到 SIGTERM/SIGINT 时清理子进程；Xvfb 默认 `1024x768x16`。
- **Wine 对 Wine 基线**（`/tmp/ra2net-w2w-c`，官方地图，prefix 模板 `/workspace/ra2-dl/prefix-test2`）：
  `python3 ra2-ipad/tools/run_match.py --p1 wine --p2 wine --map /workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --wine-prefix-template /workspace/ra2-dl/prefix-test2 --start-delay 5 --timeout 420 --settle-grace 15 --work-dir /tmp/ra2net-w2w-c`
  - 结果：`outcome=settled`，耗时 86 秒，退出码 0，全部验收项通过。Tunnel 收到 591 包、转发 589 包、丢包 0（另有 46 包在对端登记前暂存）；两端 `stats.dmp` 各 1716 字节，`OOSY=0`、`DURA=74`、`PLRS=2`；无 `SYNC*.TXT` / `EXCEPT.TXT`；两端 `/api/done` 均 HTTP 200，字段 `stats_dmp`，mock `result_ok=true`。
  - 两端 stats 大小相同但不逐字节相同（差异在玩家各自的统计字段），这不作为失败条件。
  - 修复前的一次基线（`/tmp/ra2net-w2w-b`）Tunnel 转发为 0，p2 在 7 秒后结束，不能算有效对局。
- **仍未验证**：Wine 对 AOT（x86_64 / aarch64 qemu）的跨实现、跨架构对局；当前 runner 可能是 stub 构建，需等 ra2-aot 的新 runner。投降按钮坐标仍未定位。Darwin 的 `SO_NOSIGPIPE` 分支未编译。SIGTERM 清理逻辑未单独复测。

### 投降钩子稳定化与 SIGTERM 清理复测（ra2-lobby，2026-12-29 10:27 UTC+8）
- **`run_match.py` 投降钩子与轻量 WM**：
  - 新增 `--wm {auto,openbox,xfwm4,none}`（默认 `auto`）：自建 Xvfb 且启用 `--surrender-after` 时自动启动 `openbox`（备选 `xfwm4 --compositor=off`），保证 `xdotool windowactivate --sync` 能真正置顶并激活目标窗口；退出时随子进程一起清理。
  - `prepare_game_dir()` 在副本 `ddraw.ini` 中同时设置 `windowed=true`、`border=false`、`devmode=true`，避免 WM 标题栏挤出 1024x768 视野或 cnc-ddraw 锁鼠标。
  - `--surrender-window` 默认值从 `Alert` 改为 `Yuris Revenge`；多窗口时按 `xdotool getwindowpid` 沿 `/proc` 进程树匹配对应 side 的 PID。
  - 默认投降序列改为全局 XTest `Escape`（避免 `--window` 的 `XSendEvent` 被 Wine/DirectInput 忽略）打开局内菜单，再以窗口根坐标依次点击侧栏上方空白旗子区 `(918, 30)` 唤醒 Wine 鼠标输入、`放棄任務` `(938, 264)`、`退出` `(938, 239)`（按实际窗口宽高缩放）。
  - 实测验证（Wine 对 Wine，官方地图，`--surrender-after 25`）：
    - `--surrender-side p2`：39.6s 结算，退出码 0，`ok=true`，两端 `stats.dmp` 1716 字节，`FINI=1`、`DURA=27/26`、`OOSY=0`，`/api/done` 均 200。
    - `--surrender-side p1`：39.6s 结算，退出码 0，`ok=true`，两端 `stats.dmp` 1716 字节，`FINI=1`、`DURA=27/27`、`OOSY=0`，`/api/done` 均 200。
    - 结束后无残留 `openbox` / Wine / Xvfb / harness 进程。
- **SIGTERM 清理复测通过**：运行 Wine 对 Wine 期间向 `run_match.py` 发送 `SIGTERM`，15 秒内 `run_match.py`、Xvfb、mock harness 及两端 Wine / wineserver / winedevice / explorer 进程全部退出，摘要记录 `KeyboardInterrupt: signal 15`。
- **仍未验证**：Darwin `SO_NOSIGPIPE` 分支（本机无 Apple/Darwin 工具链）。

### 跨架构结算验收：Wine 对 aot-x86_64 / aot-aarch64（ra2-lobby，2026-12-29 11:11 UTC+8）

基线：`wip/net` 同步到 `origin/main` `ea0575c`。验收使用 ra2-aot 更新后的非 stub runner（mtime 2026-12-29 10:54 UTC+8）：
- `/workspace/ra2-build/bin/x86_64/ra2_aot_runner` md5 `db684942dae915e21815e7fccd0f3a7e`
- `/workspace/ra2-build/bin/aarch64/ra2_aot_runner` md5 `8dcec74109a9857fea119c4d0ef5f56a`

`run_match.py` 修复：`--aot-split-user-dir` 下发 `spawner.xdp` 时，side 目录里的同名文件是指向 `/workspace/HTRA2Game/spawner.xdp` 的符号链接，`write_bytes` 会顺着链接改写游戏目录的 mtime。新增 `write_side_file()`，写入前若目标是符号链接则先 unlink，再写成 side 目录内的普通文件。修复前的两局结算本身通过，但 `/workspace/HTRA2Game/spawner.xdp` 的 mtime 从 10:54:18 被改到 10:58:53，随后又被 11:04:31 的复跑改写；内容 MD5 仍为 `829795c1ed521c12440c638a131f98a2`，大小仍为 743207。下面记录的是修复后的复跑。

**Wine (p1) vs aot-x86_64 (p2)**，工作目录 `/tmp/ra2net-accept-x86c`，2026-12-29 11:05:36–11:06:29 UTC+8，进程退出码 0：

```bash
python3 /workspace/wt/net/ra2-ipad/tools/run_match.py \
  --p1 wine --p2 aot-x86_64 \
  --map /workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --wine-prefix-template /workspace/ra2-dl/prefix-test2 \
  --aot-split-user-dir --aot-user-dir-args=--user-dir \
  --start-delay 5 --timeout 240 --settle-grace 15 \
  --surrender-after 25 --surrender-side p1 \
  --work-dir /tmp/ra2net-accept-x86c
```

- `ok=true`，`outcome=settled`，`duration_sec=43.6`。双方 `exit_code=0`。
- Tunnel：`udp_packets_forwarded=398`，`udp_packets_received=399`，`udp_packets_dropped=0`，`udp_packets_queued_initially=47`。
- p1 Wine `stats.dmp` 1716 B：`OOSY=0` `DURA=25` `PLRS=2` `FINI=1` `LCN0=0` `LCN1=0`。
- p2 aot-x86_64 `stats.dmp` 1716 B：`OOSY=0` `DURA=27` `PLRS=2` `FINI=1` `LCN0=0` `LCN1=0`。
- `stats.dmp` 在 `/tmp/ra2net-accept-x86c/user_p2/stats.dmp`，`/tmp/ra2net-accept-x86c/p2/stats.dmp` 不存在。
- 无 `SYNC*.TXT` / `EXCEPT.TXT`。
- 双方 `/api/done` HTTP 200，`result_ok=true`，`stats_field="stats_dmp"`，`stats_len=1716`。

**Wine (p1) vs aot-aarch64 (p2, qemu-aarch64)**，工作目录 `/tmp/ra2net-accept-aarch64b`，2026-12-29 11:06:31–11:11:17 UTC+8，进程退出码 0：

```bash
python3 /workspace/wt/net/ra2-ipad/tools/run_match.py \
  --p1 wine --p2 aot-aarch64 \
  --map /workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --wine-prefix-template /workspace/ra2-dl/prefix-test2 \
  --aot-split-user-dir --aot-user-dir-args=--user-dir \
  --start-delay 18 --timeout 600 --settle-grace 20 \
  --surrender-after 60 --surrender-side p1 \
  --work-dir /tmp/ra2net-accept-aarch64b
```

- `ok=true`，`outcome=settled`，`duration_sec=263.6`。双方 `exit_code=0`。
- Tunnel：`udp_packets_forwarded=582`，`udp_packets_received=583`，`udp_packets_dropped=0`，`udp_packets_queued_initially=20`。采样日志里 `#400` 出现在 11:09:21，晚于 11:07:57 的投降点击，说明点击之后仍在 lockstep。
- p1 Wine `stats.dmp` 1716 B：`OOSY=0` `DURA=183` `PLRS=2` `FINI=0` `LCN0=0` `LCN1=0`。
- p2 aot-aarch64 `stats.dmp` 1716 B：`OOSY=0` `DURA=223` `PLRS=2` `FINI=0` `LCN0=0` `LCN1=0`。
- `stats.dmp` 在 `/tmp/ra2net-accept-aarch64b/user_p2/stats.dmp`，`/tmp/ra2net-accept-aarch64b/p2/stats.dmp` 不存在。
- 无 `SYNC*.TXT` / `EXCEPT.TXT`。
- 双方 `/api/done` HTTP 200，`result_ok=true`，`stats_field="stats_dmp"`，`stats_len=1716`。
- `DURA` 为 183/223，转发包 582，不是投降前就结束。`FINI=0`，且结算发生在投降点击约 3 分钟之后，因此这局是自然打完结算，不是投降提前结束。清单要求的结算、0 丢包、`OOSY=0`、`user_dir` 落盘均满足，没有因为投降未生效而重跑。

**game_dir**：修复后两局开始前与全部结束后，`find /workspace/HTRA2Game -maxdepth 2 -printf '%P %s %T@\n' | sort` 完全一致。`gamemd-spawn.exe` MD5 `4ba642ae693d31be6055ab599c9efd43`。

`sh ra2-ipad/tools/test_bridge_all.sh`：`bridge regression: PASS`。

### 纯 AOT 跨架构联机 + 同一大厅连续 2 局复用（wip/net，基于 origin/main `80a7f40`）

**纯 AOT：aot-x86_64 (p1) vs aot-aarch64 (p2, qemu-aarch64)**，工作目录 `/tmp/ra2net-aot2aot`，2026-12-29 11:13:45–11:18:24 UTC+8，自然打完结算，`run_match.py` 无需改动：

```bash
python3 ra2-ipad/tools/run_match.py \
  --p1 aot-x86_64 --p2 aot-aarch64 \
  --map /workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --aot-split-user-dir --aot-user-dir-args=--user-dir \
  --start-delay 18 --timeout 600 --settle-grace 20 \
  --work-dir /tmp/ra2net-aot2aot
```

- `ok=true`，`outcome=settled`，`duration_sec=260.0`，双方 `exit_code=0`（日志均为 `ExitProcess(0)`）。
- Tunnel：`udp_packets_forwarded=584`，`udp_packets_received=584`，`udp_packets_dropped=0`，`udp_packets_queued_initially=20`。
- p1 aot-x86_64 `stats.dmp` 1716 B：`OOSY=0` `DURA=184` `PLRS=2` `FINI=0` `LCN0=0` `LCN1=0`。
- p2 aot-aarch64 `stats.dmp` 1716 B：`OOSY=0` `DURA=214` `PLRS=2` `FINI=0` `LCN0=0` `LCN1=0`。
- `stats.dmp` 只在 `user_p1/` 和 `user_p2/`，`p1/`、`p2/` 游戏目录里没有。
- 无 `SYNC*.TXT` / `EXCEPT.TXT`。
- 双方 `/api/done` HTTP 200，`result_ok=true`，`stats_field="stats_dmp"`，`stats_len=1716`，job `mock-2baec0e88e` / `mock-1b4a94ed5f`。

**同一 `mock_lobby_harness.py` 连续 2 局（aot-x86_64 vs aot-x86_64）**，工作目录 `/tmp/ra2net-reuse`，2026-12-29 11:21:03–11:23:32 UTC+8。

为了复用大厅，做了三处改动：
- `run_match.py` 新增 `--harness-url`：使用外部已启动的 mock 大厅，不自己启动，结束时也不停止它（配合 `--token`）。
- 新增 `ra2-ipad/tools/test_lobby_reuse.py`：启动一个 `mock_lobby_harness.py`（HTTP 随机端口 + UDP 50000），依次用 `--harness-url` 跑 N 局 `run_match.py`，每局结束后记录 `/api/health` 和 `/api/results`，写出 `reuse_report.json`。
- `mock_lobby_harness.py` 修复复用隐患：UDP 中继的 `client_id -> (ip, port)` 映射在一局结束后不会清除。下一局如果先启动的一方在对方注册前就向对方发包，这些包会被转发到上一局已经退出的端口而丢失，而且 `sendto` 成功，不会计入 `udp_packets_dropped`。现在转发前检查目标端口是否仍在 `/proc/net/udp[6]` 中绑定；未绑定时视为过期映射并删除，该包按“目标未知”进入 pending 队列，等对方注册后再投递。

```bash
python3 ra2-ipad/tools/test_lobby_reuse.py --work-dir /tmp/ra2net-reuse -- \
  --p1 aot-x86_64 --p2 aot-x86_64 \
  --map /workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --aot-split-user-dir --aot-user-dir-args=--user-dir \
  --start-delay 5 --timeout 600 --settle-grace 20
```

- 复用脚本退出码 0，`ok=true`；所有检查通过：两局均通过、job_id 互不相同、同一个 harness 进程（pid 233421）全程存活、每局后队列为空、结果累积、`completed_jobs` 依次为 2 和 4、累计 0 丢包。
- 第 1 局：`rc=0`，`ok=true`，`settled`，`duration_sec=68.0`，双方 `exit_code=0`。job `mock-74b1fe5aff` / `mock-c024a87139`。双方 `stats.dmp` 1716 B，`OOSY=0`，`DURA=56/56`，`PLRS=2`，`FINI=0`，`LCN0=0`，`LCN1=0`，位于 `round1/user_p1`、`round1/user_p2`。双方 `/api/done` 200，`result_ok=true`，`stats_field="stats_dmp"`。无 SYNC/EXCEPT。局后 health：`queued_jobs=0`，`queued_targeted={}`，`completed_jobs=2`，tunnel 累计 forwarded 588 / received 588 / dropped 0，queued_initially 47。
- 第 2 局：`rc=0`，`ok=true`，`settled`，`duration_sec=64.0`，双方 `exit_code=0`。job `mock-c17b3d1185` / `mock-c8c1dd161d`，与第 1 局不同。双方 `stats.dmp` 1716 B，`OOSY=0`，`DURA=52/53`，`PLRS=2`，`FINI=0`，`LCN0=0`，`LCN1=0`，位于 `round2/user_p1`、`round2/user_p2`。双方 `/api/done` 200，`result_ok=true`，`stats_field="stats_dmp"`。无 SYNC/EXCEPT。局后 health：`queued_jobs=0`，`queued_targeted={}`，`completed_jobs=4`，`/api/results` 含全部 4 个 job。
- Tunnel 复用：第 2 局开始时 `tunnel.log` 记录 `#600 ... src=28581 dst=28582 queued_unknown_dst fwd_total=588`，说明上一局的过期映射已被识别，握手包进入队列而不是发往旧端口；之后正常转发。两局合计 forwarded 1179 / received 1179 / dropped 0，queued_initially 94。
- 两局 aot-x86_64 对局都在约 1 分钟内自然结束（`DURA` 52–56），双方都写出了完整的 1716 B `stats.dmp` 并正常 `ExitProcess(0)`。

**game_dir**：全部对局开始前与结束后，`/workspace/HTRA2Game` 的元数据（路径、类型、大小、mtime、权限）、所有文件的 SHA-256 以及符号链接目标三份清单逐字节一致，零修改。

`sh ra2-ipad/tools/test_bridge_all.sh`：`bridge regression: PASS`。

### iPad 大厅协议审计与边界回归（wip/net，基于 `63e7635`）

审计范围：`docker/http_bridge.py`、`ra2-ipad/runtime/ra2_bridge_client.[ch]`、`ra2-ipad/tools/mock_lobby_harness.py`，以及 `ra2-ipad/ipad/app` 的 Swift 调用端（只读，未修改）。

**已修复的问题**

- `ra2_bridge_client.c` 原来没有任何 socket 超时：服务端接受连接后不回复时，`recv` 会一直阻塞，Swift 轮询线程卡死。现在连接改为非阻塞 `connect` + `poll`，上限 10 秒；收发超时为：轮询 `timeout + 15` 秒（`timeout` 先按服务端规则限制在 1–55），`/api/done` 为 30 秒。
- 原来不校验 `Content-Length`：响应在 body 中途断开时，客户端会拿截断的 JSON 继续解析，可能写出残缺的 `spawn.ini` / `mp.dat`。现在长度不符直接返回 -1。
- 原来不支持 `Transfer-Encoding: chunked`（反向代理可能使用）：现在会解码，格式错误或被截断时返回 -1。收到 `Content-Encoding: gzip` 时返回 -1（客户端请求的是 identity）。
- IPv6：原来 `::1` 会被写成非法的 `Host: ::1:port`，`[::1]` 形式 `getaddrinfo` 解析失败。现在两种写法都能连接，`Host` 统一写成 `[::1]:port`。
- 启动任务缺少 `spawn.ini` / `mp.dat` / `spawner.xdp` 中任何一个时，原来只要写出 1 个文件就返回 1，可能带着上一局残留的文件开局。现在必须 3 个文件都写出才返回 1。缺少的那几个文件之前已经写出的部分仍会留在目录里。
- `ra2_bridge_post_done` 原来不检查 `job_id` 字符集，现在只接受 `[A-Za-z0-9_.-]{1,128}`，与桥接端一致。
- `docker/http_bridge.py`：`/api/done` 的 JSON 不是对象（如数组）时原来抛异常返回 500；`rc` 不是整数时 `int()` 抛异常返回 500。现在都返回 400。
- SIGPIPE：Linux 上发送使用 `MSG_NOSIGNAL`，Apple 上设置 `SO_NOSIGPIPE`，原有逻辑保留。用 4 MiB 的 `stats.dmp` 向提前关闭的对端 POST，连续 5 次都没有崩溃。

**审计结论（无需修改）**

- 204：客户端返回 0，Swift 立即再次轮询。401（token 缺失或错误）：轮询和上报都返回 -1，Swift 显示错误并在 3 秒后重试。
- 连接被拒绝、服务端在响应前或响应中途关闭：都返回 -1。大厅在同一端口重启后，下一次轮询可以正常领取任务。
- 非 `127.0.0.1` 地址：`getaddrinfo` 使用 `AF_UNSPEC`，`localhost`、`127.0.0.2`、IPv6 都能解析；`Host` 头带端口。客户端只支持明文 HTTP，没有 TLS。
- 异常退出上报：客户端总是发送 `{"rc": <exit_code>, "stats_dmp": ...}`。有非空 `stats.dmp` 时返回 0；`stats.dmp` 缺失或为空时仍会上报，返回 `RA2_BRIDGE_NO_STATS`（-2）。`http_bridge.py` 对非零 `rc` 照样写入 `ra2ol:done:<job_id>` 并返回 200；mock 记录 `ok=false`，原因为 `nonzero_rc:<rc>` 或 `missing_or_empty_stats`，HTTP 仍为 200。
- `[Tunnel]`：`http_bridge.py` 和客户端都不改写 `spawn.ini` 的 `[Tunnel]`，内容由大厅写入的 payload 决定。局域网 iPad 必须拿到大厅可达的 Tunnel 地址；本仓库里没有按客户端来源地址改写 Tunnel 的逻辑。
- `http_bridge.py` 用 `BLPOP` 取任务：任务一旦发出，如果客户端在收到响应前断开，这个任务就丢了，协议里没有确认机制。

**给 ra2-hal 的 iPad Swift 壳问题（`ra2-ipad/ipad/app` 未改动）**

1. `RA2BridgeSession.reportDone` 用 `rc == 0` 判断成功。游戏崩溃或异常退出且没有 `stats.dmp` 时，C 客户端返回 `RA2_BRIDGE_NO_STATS`（-2），但上报其实已经送达（HTTP 200）。Swift 会把它显示成 “POST /api/done failed”。建议把 -2 当作“已上报，但缺少 stats”单独显示。
2. `reportDone` 失败后不重试，结算结果会丢失。建议做有限次数的重试。
3. `RA2EngineController.launchMatch`：如果资产校验失败，会上报 `exitCode: -1`，这一点没问题。但如果此时 `engineRunning || stopRequested`，函数直接返回，既不启动游戏也不上报 `/api/done`，大厅会一直等这个 job。另外 `stopAll()` 期间结束的对局也不会上报。
4. `docs/ARCHITECTURE.md` 写的是 `cmd` 为命令行的 Base64，但 mock 下发的是明文 `gamemd-spawn.exe -SPAWN`。C 客户端和 Swift 都把 `cmd` 原样当作命令行使用。如果真实大厅下发的是 Base64，iPad 会拿到错误的命令行。需要和大厅确认实际格式。 **已解决，见下一节。**
5. 设置页允许输入任意 host 字符串。如果填入 `http://...`、`https://...` 或带路径的地址，C 客户端无法解析；它也不支持 HTTPS，经 TLS 反向代理访问时需要额外的 TLS 层或明文入口。

**新增回归**：`ra2-ipad/tools/test_bridge_edges.py` 和驱动 `ra2-ipad/tools/test_bridge_edge_client.c`，已接入 `test_bridge_all.sh`。覆盖内容：
- 204 长轮询返回 0；
- 401：token 错误或缺失时轮询返回 -1，token 错误时 `post_done` 返回 -1，`/api/done` 返回 401；
- 启动任务缺少 `spawner.xdp` 时返回 -1；
- 在同一个 `http_bridge.py` 上连续完成 2 个 job，之后队列为空，返回 204；
- `rc=139` 分别在有、无 `stats.dmp` 时上报到 `http_bridge.py` 和 mock；
- 非法 JSON、JSON 数组、非数字 `rc`、对象类型 `rc`、超过 16 MiB 的 body 都返回 400；
- 连接被拒绝时轮询和上报都返回 -1；
- 服务端在响应前关闭、在响应头中途关闭、body 被截断；
- 服务端不回复时约 16 秒后 socket 超时；
- 对端提前关闭时发送大 POST，不会因 SIGPIPE 崩溃；
- chunked 响应能正确解码；
- 大厅停掉后在同一端口重启，下一次轮询成功；
- `localhost`、`127.0.0.2`、`::1`、`[::1]` 以及对应的 `Host` 头；
- mock 上 token 错误返回 401。

`sh ra2-ipad/tools/test_bridge_all.sh`：三部分全部通过，最后输出 `bridge regression: PASS`。

### cmd 编码统一与真机 iPad 部署审计（wip/net，基于 origin/main `073aead`）

- **`cmd`**：真实生产端 `lobby/wine_shims/htesport_shim.c` 把 `GetCommandLineA()` 的原始字节编码为标准 Base64，写入 Redis 队列 `ra2ol:launch`（仓库中没有 `ra2ol:jobs` 队列）。`docker/http_bridge.py` 和 `game-client/ra2ol_game_cli.py` 原样读取；`ra2ol-game` 固定启动 `gamemd-spawn.exe -SPAWN`。传输格式保持 Base64 不变。原来的 C 客户端把收到的值直接交给游戏，现改为解码一次；仍兼容旧 mock 的明文。`mock_lobby_harness.py` 现在也发送 Base64。`docs/ARCHITECTURE.md` 补充了完整格式说明。`ra2-ipad/ipad/app` 未修改，Swift 通过 C 客户端自动获得解码后的命令行。
- **监听**：容器内桥接默认 `127.0.0.1:6081`，nginx 对外提供 6080，Compose 通过 `NOVNC_BIND` / `NOVNC_PORT` 发布；这些默认值保持不变。桥接新增 `--bind` 的 IPv6 支持，非回环地址且未设置令牌时记录警告。
- **认证与 CORS**：使用 `Authorization: Bearer` 或 `X-Token`。非 ASCII 认证头原来会触发异常断开，现在按字节比较；错误令牌返回 401。nginx 显式转发这两个头。未开启跨域 CORS：原生客户端不需要，保持浏览器跨域请求被拒绝。
- **连接**：客户端 socket 原来没有超时，现在为 30 秒。未读完请求体的错误请求会关闭连接，避免剩余内容被当成下一个请求。截断的请求体、非 ASCII 或含换行的 `stats_dmp`、不支持的 `Transfer-Encoding` 返回 400。Redis 增加连接超时 5 秒、读写超时 65 秒、keepalive 和健康检查。退出时等待进行中的请求最多 2 秒，再关闭客户端连接和 Redis 连接池。
- **日志**：桥接原来会记录完整查询参数和错误请求行；现在不记录查询参数，并隐去已知令牌和密码。entrypoint 改为通过已导出的环境变量传递 API 令牌和代理地址，不再放进进程参数。nginx 的 `/api/` 访问日志不记录查询参数。`fwd_proxy.py` 的无效代理地址错误不再回显原 URL。
- **文档与测试**：新增 [IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md)。新增 `ra2-ipad/tools/test_bridge_deploy.py`（11 项），已接入 `test_bridge_all.sh`。`sh ra2-ipad/tools/test_bridge_all.sh`：`bridge regression: PASS`。本轮未在真机 iPad 或 Docker 容器中复测。

### 收工交接：0-OOS 一键回归、单人 fixture、GameSpeed 结论、P3 方案（ra2-lobby，2026-12-29 23:10 UTC+8）

基于 main `08caebf`，wip/net 新增 3 个提交：`a85cf7b`（regress_0oos.sh）、`4df7c79`（harness `--spawn-ini`）、`31b86c0`（skirmish fixture）。只改工具与 fixture，不动 docker/、Dockerfile、workflow、桥接接口。

**新机器环境回归（08caebf 烘焙，baked `29c0e339…`）**

| 对局 | 结果 | stats | 包（发/收/丢） |
|---|---|---|---|
| Wine 对 Wine | OOSY 0 | 两端 1716 B | 589/587/0 |
| Wine 对 aot-x86_64 | 75.6 s，OOSY 0，done 200 | 两端 1716 B | 585/584/0 |
| aot-x86_64 对 aot-aarch64 | 304 s 结算，OOSY 0 | 两端 1716 B | 587/581/0 |

- `stats_identical=false` 属正常：两端各记自己视角，run_match 只做逐字节比较。
- aarch64（qemu）和另一局并行时会饿死不发包；跨架构局请独占 CPU。
- aot 的 step2 第二轮也用本脚本 PASS（`/workspace/ra2-build/perf/regress_step2_r2.log`）；第一轮 wine_vs_x86 的 `udp_dropped=157` 判为偶发。

**`ra2-ipad/tools/regress_0oos.sh [x86_runner] [aarch64_runner]`**：自动选空闲端口，顺序跑 Wine 对 x86_64、x86_64 对 aarch64（跨架构超时 1200 s），逐局打印 PASS/FAIL 和关键数字，全部 PASS 时退出码 0。

**harness `--spawn-ini <path>`**：`--auto-enqueue` 和不带 spawn_ini 的 `/api/enqueue` 都用这个文件；文件不存在时 argparse 直接报错；启动时打印默认 spawn.ini 路径。桥接测试全过。

**单人 1P 对 AI 的关键结论（GameSpeed）**
- 单人局 `GameSpeed=0` **不限帧**：Wine 下 stats 的 AFPS 为 424 到 777，DURA 的单位是分钟，所以墙钟 30 秒已经过了 20 多分钟游戏时间。之前以为的"约 30 秒倒计时自动结算"其实是 AI 把我方推平（遊戲結束）或我方获胜，跟地图无关。
- `GameSpeed=1`：Wine 下 AFPS 47（SPED=1），对局节奏正常，90 秒内 AI 还没打过来。
- 2、3、4 档对应的 AFPS 没测完（收工中断）。按 YR 惯例应约为 30、20、15 fps，**未实测**。PC 遭遇战的默认档请下一位用 `solo-tools/run_sk.sh` 标定（单核约 1 分钟一档，结束对局可按 ESC，再点"放棄任務"，位置约 938,339）。
- Wine 下灰熊**会开炮**：GameSpeed=1，框选后按住 Ctrl 点地面强制开火，能看到炮口闪光和 105mm 弹坑，还把自己的 MCV 打爆了（脚本 `solo-tools/ff2.sh`）。所以真机上"敌我灰熊都不开炮"是我们这边的问题，由 aot 跟进。

**skirmish fixture（`ra2-ipad/fixtures/skirmish/`）**：easy、normal、hard 三档（HouseHandicaps 分别为 2、1、0，按 CnCNet 约定，未实测验证），Bases=Yes，10000 资金，UnitCount=10，1 个 AI，GameSpeed=1。地图用官方 8 人图 Yuri Submarine Pen（mp.dat sha256 `dece423f5ae0ed2df0e1e4702c3750bb5f37f970e89e3083ee3ad9d3c038fa4a`），只有风声触发器。mp.dat 和 spawner.xdp 属于游戏资产，不进仓库，见该目录的 README。

**P3 加密接入方案（草案，未部署）**：`/workspace/ra2docs/P3_TUNNEL_PLAN.md`。
- Mac、iPad、box 三端都装 Tailscale，box 打上 `tag:ra2-box`。
- HTTP 18080/6080 和 UDP 50000 只绑定 box 的 100.x 地址，`[Tunnel] Ip` 也填 box 的 100.x。
- 不用 Funnel/Serve，因为 iPad 客户端只支持 HTTP。
- Donald 要做 5 步：注册 Tailscale、Mac 安装、iPad 安装并允许 VPN、在 admin 里粘贴 ACL、生成一次性 1 天有效的 tag auth key。auth key 只能通过 Vault 的环境密钥交给我们，不能出现在聊天或文件里。
- 部署要等批准后再做。

**遗留**
1. GameSpeed 2、3、4 的标定，以及确定默认档；保留一份 GameSpeed=0 的 `_fast` 变体。
2. 难度编号 2、1、0 还没实测验证。
3. 真机上灰熊不开炮（aot）。
4. P3 Tailscale 部署（要 Donald 批准并交付 auth key）。
