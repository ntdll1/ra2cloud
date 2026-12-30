# 联机测试

本地双人对局的工具、用法、验收标准和坑。桥接协议见 [ARCHITECTURE.md](ARCHITECTURE.md#3-http-桥接协议)，环境见 [env-setup.md](env-setup.md)。

## 工具

| 工具 | 作用 |
| --- | --- |
| `ra2-ipad/tools/mock_lobby_harness.py` | 本地 mock 大厅：HTTP 桥接 + `[Tunnel]` UDP 中继 |
| `ra2-ipad/tools/run_match.py` | 一键跑一局双人对局并输出 JSON 验收摘要 |
| `ra2-ipad/tools/regress_0oos.sh` | 0-OOS 回归：Wine 对 aot-x86_64，再 aot-x86_64 对 aot-aarch64 |
| `ra2-ipad/tools/test_lobby_reuse.py` | 同一个 mock 大厅连续跑多局 |
| `sh ra2-ipad/tools/test_bridge_all.sh` | 桥接回归：`docker/test_http_bridge_done.py`、`test_bridge_done.py`、`test_bridge_edges.py`、`test_bridge_deploy.py`。全过输出 `bridge regression: PASS` |
| `ra2-ipad/tools/record_wine_iat.py` | 在 Wine 对局中采样实际命中的 Win32 导入函数 |
| `ra2-ipad/runtime/ra2_bridge_client.c` | iPad 侧 C 桥接客户端；自测程序 `tools/test_bridge_client.c` |

## mock 大厅

```bash
python3 ra2-ipad/tools/mock_lobby_harness.py --host 127.0.0.1 --http-port 18089 \
  --udp-host 0.0.0.0 --udp-port 50000 --token "$TOKEN"
```

- 默认 `--http-port 16080`、`--udp-port 50000`。`--udp-host` 默认沿用 `--host`。
- `--game-dir`（默认 `RA2_GAME_DIR` 或 `/workspace/HTRA2Game`）提供 `mp.dat` / `spawner.xdp`；`--map`（或 `RA2_MAP`）指定地图。取不到文件时 `/api/enqueue` 返回 503。
- `--spawn-ini <path>`：`--auto-enqueue` 和不带 spawn_ini 的 `/api/enqueue` 都用这个文件；文件不存在时报错。`--auto-enqueue` 在启动时把 spawn.ini 放入队列。
- 接口：`GET /api/health`、`GET /api/launch`、`POST /api/done/<job_id>`、`GET /api/results`（已记录的结算，含 `stats_field`）、`POST /api/enqueue`（测试用，按需入队）。
- 定向投递：`POST /api/enqueue` 发送 JSON `{"target": "p1", "spawn_ini": "...", "files": {...}}`，任务进入该 target 的队列；`GET /api/launch?client_id=p1` 只领取 p1 的任务。不带 `target` / `client_id` 时走原来的 FIFO 队列。
- `RA2_TUNNEL_LOG=<文件>` 抽样记录中继包：前约 60 个逐包记录，之后每 200 个记 1 个。丢包统计以 `/api/health` 的计数为准。
- 示例 spawn.ini：`ra2-ipad/fixtures/spawn_2p_sample.ini`（`Port=28581`，`[Other1] Port=28582`，`[Tunnel] 127.0.0.1:50000`，`ShortGame=False`）。单人测试不要用它，见 [IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md#5-单人对-ai-测试mock-大厅)。

## Tunnel UDP 中继

- `spawn.ini` 的 `[Tunnel] Ip=` 接受大端 `uint32`（如 `2130706433`）或点分十进制 `127.0.0.1`；小端整数不发包。
- 每个 UDP 包前 4 字节是 `!HH`：`uint16(sender_Port)`, `uint16(receiver_Port)`，负端口按 16 位补码映射。
- 对端尚未注册时，包进入待发队列，保留 15 秒。
- Wine 启动后会把 `[Tunnel] Ip=127.0.0.1` 改写成 `0.0.0.127`，游戏向 `0.0.0.127:50000` 发包。所以中继要绑 `0.0.0.0`（`--udp-host 0.0.0.0`），并保证 `lo` 上有 `0.0.0.127/32`（`sudo ip addr replace 0.0.0.127/32 dev lo`）。
- 复用大厅时，上一局的 `client_id -> (ip, port)` 映射可能过期。中继转发前检查目标端口是否仍在 `/proc/net/udp[6]` 中绑定；过期则删除映射，包按“目标未知”进入待发队列。修复前这些包会发往上一局已退出的端口并丢失，且不计入 `udp_packets_dropped`。
- HTTP 桥接和客户端都不改写 `[Tunnel]`。真机 iPad 必须拿到自己可达的 Tunnel 地址，不能是 `127.0.0.1`。

## run_match.py

```bash
python3 ra2-ipad/tools/run_match.py --p1 wine --p2 aot-x86_64 \
  --map /workspace/ra2-dl/ht/x_all/RA2/Map/Official/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --wine-prefix-template /workspace/ra2-dl/prefix-test2 \
  --aot-split-user-dir --aot-user-dir-args=--user-dir \
  --start-delay 5 --timeout 300 --settle-grace 15 \
  --surrender-after 25 --surrender-side p1 \
  --work-dir /tmp/ra2-match-x86
```

自动完成：前置检查；为两端建独立目录（游戏文件软链，可写配置复制，`ddraw.ini` 设 `windowed=true`、`border=false`、`devmode=true`）；生成两份 spawn.ini（同 Seed/GameID，端口 28581/28582，`[Other1]` 互指）；启动 Xvfb 与 mock 大厅；定向投递；aarch64 端先启动，`--start-delay` 后启动另一端；两端都写出 `stats.dmp` 或进程退出后结束；分别 `POST /api/done`；写 `summary.json` 并清理进程。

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
| `--http-port` | `0`（自动选空闲端口） | mock 大厅 HTTP 端口 |
| `--tunnel-ip` | `127.0.0.1` | 写入 spawn.ini 的 Tunnel 地址 |
| `--start-delay` | `18` 秒 | 两端启动间隔。aarch64 端慢，需要较长间隔避开 15 秒待发队列过期 |
| `--timeout` | `900` 秒 | 超时未结算 |
| `--settle-grace` | `20` 秒 | 结算后等待 |
| `--aot-split-user-dir`、`--aot-user-dir-args`、`--aot-user-dir-env` | 环境变量默认 `RA2_USER_DIR` | 给 AOT 端单独的可写 `user_dir` |
| `--harness-url` | 空 | 使用外部已启动的 mock 大厅，结束时不停止它（配合 `--token`） |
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
setsid nohup sh ra2-ipad/tools/regress_0oos.sh [x86_64_runner] [aarch64_runner] > regress.log 2>&1 &
```

- 顺序跑两局：Wine (p1) 对 aot-x86_64 (p2)，25 秒后投降；aot-x86_64 (p1) 对 aot-aarch64 (p2, qemu)，自然打完，超时 1200 秒。自动选空闲端口。
- 环境变量：`RA2_MAP`、`RA2_BAKED_DIR`、`RA2_WINE_PREFIX_TEMPLATE`、`RA2_REGRESS_DIR`（工作目录，默认 `mktemp -d /tmp/regress_0oos.XXXXXX`）。
- 每局打印一行 PASS/FAIL，最后一行 `0-OOS regression: PASS|FAIL`，PASS 时退出码 0。
- `regress_0oos.sh` 默认给 `run_match.py` 传 `--auto-exit-score`，为 AOT 端设置 `RA2_AUTO_DISMISS_SCORE=1`（`71df6c5`，真实对局**未验证**）。
- 约 6 到 10 分钟，要独占 CPU，不要同时跑性能测试。放后台跑，见 [env-setup.md](env-setup.md#坑)。

单局判定（脚本读取 `summary.json`）：`ok` 为真、`outcome=settled`、两端退出码 0、两端 `OOSY=0`、两端 `stats.dmp` 非空、两端 `/api/done` 为 200、`udp_packets_dropped` 为 0。`run_match.py` 另外检查有转发、无 `SYNC*.TXT` / `EXCEPT.TXT`、大厅记录的回传长度与文件一致。

`stats_identical=false` 正常：两端各记自己视角的统计。

### 可配置的 0-OOS 回归入口

仓库外的 `/workspace/ra2-qa-work/regress.sh` 丢失后，新增 `ra2-ipad/tools/regress.sh`（Bash 入口）和 `ra2-ipad/tools/regress.py`。默认运行与上面相同的两局，保留原有 `regress_0oos.sh`。

```bash
bash ra2-ipad/tools/regress.sh --dry-run
bash ra2-ipad/tools/regress.sh --help
setsid nohup bash ra2-ipad/tools/regress.sh [x86_64_runner] [aarch64_runner] > /tmp/regress.log 2>&1 &
```

- 默认结算等待 60 秒：结算页 30 秒（`--score-wait`）+ 退场动画 5 秒（`--exit-animation-wait`）+ 余量 25 秒（`--settle-margin`）。两端都退出时提前结束。
- `--settle-grace` 覆盖两局的总等待时间；`--wine-settle-grace`、`--aot-settle-grace` 分别覆盖单局。
- `--wine-repeat`、`--aot-repeat` 可增加重复次数，默认各 1 次。运行期间用文件锁防止本脚本并发运行，但仍需开跑前向团队报备并独占 CPU。
- 工作目录不能在仓库内，也不会覆盖已有的同名对局结果。
- 仅做了语法检查、`--help` 和 dry-run；真实对局及 60 秒默认值**未验证**。结算页自动关闭后运行时卡住，单靠延长等待不一定能解决。

## 同一大厅连续多局

```bash
python3 ra2-ipad/tools/test_lobby_reuse.py --work-dir /tmp/ra2-reuse -- \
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
- SIGPIPE：Linux 用 `MSG_NOSIGNAL`，Darwin 设 `SO_NOSIGPIPE`。Darwin 分支未在 Apple 工具链上编译，**未验证**。

## 参考实测

旧机器（2026-12-29）：

| 对局 | 结果 |
| --- | --- |
| 烘焙 PE `gamemd-baked.exe` 对 Wine 原版，2 人 + 2 AI | DURA=199 s，3572/3572 包，OOSY=0 |
| Wine 对 aot-x86_64，投降 | 43.6 s 结算，OOSY=0，0 丢包，`stats.dmp` 1716 B 只写在 `user_dir` |
| Wine 对 aot-aarch64 | 263.6 s 自然打完结算，OOSY=0，0 丢包 |
| aot-x86_64 对 aot-aarch64 | 260.0 s 自然打完结算，OOSY=0，584 包 0 丢包 |
| 同一大厅连续 2 局（aot-x86_64 对 aot-x86_64） | 68.0 s / 64.0 s，OOSY=0，0 丢包 |

新机器（`9e0dd38`）：Wine 对 Wine 39.6 s 结算，OOSY=0，0 丢包。修复后版本的回归结果见 [HANDOFF.md](HANDOFF.md#当前状态)。

## 单人对 AI 的结论

- 单人局 `GameSpeed=0` **不限帧**：Wine 下 AFPS 424–777，游戏快好几倍。之前以为的“约 30 秒倒计时自动结算”其实是一方被推平或获胜。
- `GameSpeed=1`：Wine 下 AFPS 47，节奏正常。
- GameSpeed 2、3、4 对应的 AFPS **未实测**（按 YR 惯例约 30、20、15 fps）。
- 标定脚本 `ra2-ipad/tools/calib/calib.py`（`gen|speed|diff|all`，AOT 加 `--engine aot-x86_64 --runner <路径>`）基于 `run_solo.py`，只读游戏内存取帧数和 AI 属性。`scenarios/` 含 GameSpeed=0 的 `_fast` 变体。AOT 下读取内存**未验证**。
  - 按代码 GameSpeed N 每帧 N×16 ms，1 到 4 档上限约 62.5、31.3、20.8、15.6 帧。Wine 试跑 1 档 62.5、2 档 28.3（当时机器有负载），正式测速和默认档待定。
  - Wine 试跑确认难度编号与 fixture 标注一致：0 最难（AI 护甲 1.2、开火间隔 0.8、开局资金约 5 万），2 最简单（护甲 0.8、开火间隔 1.2）。
- Wine 下灰熊会开炮（GameSpeed=1，Ctrl+点地面强制开火）。真机上敌我灰熊都不开炮，是 AOT 侧的问题，见 [ra2-aot.md](ra2-aot.md#灰熊坦克不开炮未解决)。
- fixture 的 `spawn.ini` 写了 `sss=True`，Wine 下会把结算页入口 `0x5c9720` 改成直接返回；该补丁不在 baked 镜像里。Wine 对照结算页要加 `--set sss=False`。即使如此，从 ESC 菜单放弃后游戏约 3 秒内自行退出，不停在结算页，应使用自然结束。
- 单人测试用 `ra2-ipad/tools/run_solo.py`（Wine 和 x86_64 AOT）。`ra2-ipad/fixtures/solo/` 中 `h_center_base_held.actions` 和 `match_end_abort.actions` 在 Wine 下跑通（AOT **未验证**），其余是停工前的草稿，**未验证**。
- fixture 见 [skirmish README](../ra2-ipad/fixtures/skirmish/README.md)。

## Tailscale 接入方案（草案，未部署，要用户批准）

旧机器上的 `/workspace/ra2docs/P3_TUNNEL_PLAN.md` 已丢失。已知要点：
- Mac、iPad、box 三端装 Tailscale，box 打 `tag:ra2-box`。
- HTTP 18080/6080 和 UDP 50000 只绑定 box 的 100.x 地址，`[Tunnel] Ip` 也填 box 的 100.x。
- 不用 Funnel/Serve，因为 iPad 客户端只支持 HTTP。
- 用户需要注册 Tailscale、在 Mac 和 iPad 安装（iPad 允许 VPN）、配置 ACL、生成一次性的 tag auth key。auth key 只能通过环境密钥交付，不能出现在聊天或文件里。
