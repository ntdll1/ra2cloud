# RA2 项目进度文档（负责人：@ra2）

最后更新：2026-12-29 07:42 (UTC+8)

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

### 联机验收工具更新（ra2-net，2026-12-29 07:42 UTC+8）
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
  - 已验证：`--dry-run`；用假 Wine 脚本代替两端跑完整流程（定向投递、Tunnel 转发、结算检测、`/api/done` 回传、JSON 摘要、退出码 0），以及无 `stats.dmp`、`OOSY=1` 两种失败路径（退出码 1）。**尚未用真实 Wine / AOT runner 跑过对局。**
- **风险记录（只记录，不改）**：`ra2-ipad/runtime/Makefile` 在找不到 `libra2_lifted.a` 时会静默改用 `lifted_stub.o`，生成的 runner 不含翻译后的游戏代码。当前 `/workspace/ra2-build/bin/ra2_aot_runner` 与 `bin/aarch64/ra2_aot_runner` 的构建目录里有 `lifted_stub.o`，使用前需确认是否为 stub 构建。该 Makefile 归 ra2-aot 维护。
- **当前阻塞**：Wine 尚未安装，`/workspace/HTRA2Game` 尚不存在，baked 镜像尚未生成；aarch64 跨架构验收还需 ra2-aot 提供包含最新提交的新 runner。
