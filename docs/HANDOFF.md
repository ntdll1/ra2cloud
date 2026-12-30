# RA2Cloud 交接入口

## 本轮进展（2026-12-30，`wip/integration`）

本轮工作在 09:25（UTC+8）按用户要求停止。代码在 `wip/integration`，**未合入 main**。基线是 `3e3d4bc`（锁定指针光标闪烁修复）加 `1dad97f`（`run_solo.py`），不含 step2。
**本轮所有修复都没有在 AOT 真实对局、0-OOS 回归、iOS CI 或真机上验证**，Swift 也未编译。

用户真机反馈（具体提交号未确认）：鼠标方向、左右键、框选拖动、防误触系统手势和 Repair 正常；键盘 QWER、K、L、X、Z、F、Ctrl、P/T、D 可用。

| 问题 | 原因与处理 | 提交 | 已验证 |
| --- | --- | --- | --- |
| 灰熊不开火 | `lift_c.py` 把 `fxch st(i)` 都翻成 `st(1)`，弹道求解用到 `fxch st(2)`；同时修了 `ficom`。需重新 lift | `1db6801` | 单测 |
| 结束时语音、音效重复 | 单机结束时主线程忙等音频，音频线程得不到运行；改为每 5 ms 让出。另修 DirectSound 缓冲泄漏 | `7fae539`、`8b33b26` | 双架构单测 |
| 右上角菜单、ESC、TAB 无效，结算页一闪而过 | 运行时缺少 Win32 对话框。新增 `runtime/win32_dialog.c` | `26cac40`、`651753e` | 双架构 `lib-test`（`2dd4c9a`） |
| Sell 变成散开 | 原发 X，改为 L | `44485e1` | 未验证 |
| F-Atk、F-Move、RMB、Waypt 无效 | 修饰键按下即松开且鼠标不看模式；改为开关式持续按住。Waypt 再点一次才执行 | `e3e62af` | HAL 单测 |
| TAB 卡顿 | 关闭 HUD 按钮的 UIKit 焦点，是否有效未知 | `2abf376` | 未验证 |
| H 回基地无效 | 原因未找到。输入路径与其他字母键相同 | 无 | 无 |
| 整数除零静默卡死 | 记录 `[DIV0]` 日志并以致命错误结束 | `103b32a` | 单测 |
| 结算重复上报、旧 `stats.dmp` | 桥接按 `job_id` 去重；领新任务时删旧文件；对局期间不轮询 | `767ca70`、`3d8fc9f`、`3918d20` | 桥接测试 |
| 桥接退出偶发崩溃 | 退出前停止处理线程写日志 | `1ed479e` | 连跑 100 次通过 |
| GameSpeed 与难度标定 | 标定脚本 `tools/calib/calib.py`；难度编号与标注一致，正式测速未做 | 见本文档提交 | Wine 试跑 |
| 握手期间不响应停止 | 只加了复现脚本 `tools/test_handshake_stop.py`，未修复 | `ec5182c` | 仅模拟 runner |

另有诊断日志 `RA2_LOG=diag`（`344000f`），iPad 宿主默认开启（`e4f30fe`）；回归自动退出结算页（`e51ed49`、`71df6c5`）。
`wip/hal-fixes` 上的 `91b1097` 是停工时未完成、未测试的对话框审查修复，**没有并入** `wip/integration`。静态审查指出的风险：按钮只凭松开就触发、复选框多发一次通知、叠加对话框时输入落到下层、无界面回归可能卡在联机报错框上、销毁窗口时漏发 `WM_NCDESTROY`（游戏靠它释放控件资源）（均未验证）。

当时的开发机只恢复了工具链、Wine 10.0、`/workspace/HTRA2Game`、baked 和 SoftFloat；修复版 lift 在 `lift_missing.py` 阶段中止，`/workspace/ra2-build/lifted` 是半成品，不能直接编译，没有可用的 runner。

### 接下来（按优先级）

1. 用修复版 lifter 重新生成并编译 lifted，出 x86_64 和 aarch64 runner。
2. 整理并合入 `91b1097`，在真实对局中验证对话框（局内菜单、外交菜单、结算页）。
3. 实测灰熊开火和结束音效；继续查 H 键。
4. 跑 0-OOS 回归，确认 `RA2_AUTO_DISMISS_SCORE=1` 生效。
5. iOS CI 出包并真机复测上表各项。
6. 用 `test_handshake_stop.py` 定位握手停止问题。
7. 原待办中的 GameSpeed/难度标定、性能、Tailscale 和令牌轮换。

## 上一轮（`a6d4fd1`，main）

稳定版本：`a6d4fd1`（wip/net + wip/ios + aot 交接文档 + 结算卡死修复，不含 step2）加上本次文档整理，已合入 main。
实测于 2026-12-29 至 30 日在新机器上完成。标注 `9e0dd38` 的项目没有在 `a6d4fd1` 上重跑：两者只差 `runtime/dispatch.c`、`runtime/Makefile` 和一个新测试，不涉及这些项目的代码。

### 当时状态

| 项目 | 提交 | 结果 |
| --- | --- | --- |
| HAL `make -C ra2-ipad/ipad test` / `cross-test` | `9e0dd38` | 各 8 项全过 |
| `sh ra2-ipad/tools/test_bridge_all.sh` | `9e0dd38` | 通过 |
| Wine 对 Wine 基线 | `9e0dd38` | 通过：39.6 s 结算，OOSY=0，0 丢包 |
| `lib-test`、`ctx-test`、`--smoke`（双架构） | `a6d4fd1` | 通过（smoke 不进入对局） |
| `cpu-speed-test`（双架构） | `a6d4fd1` | 修复前必现除零，修复后通过 |
| 0-OOS 回归 | `a6d4fd1` | 4 局全过：Wine 对 x86_64 一局，x86_64 对 aarch64 三局，均正常结算，双方 OOSY=0，0 丢包 |
| iOS CI [52558502744](https://github.com/ntdll1/ra2cloud/actions/runs/52558502744)（`mode=full`，`macos-15-intel`） | `a6d4fd1` | 成功，约 22 分钟。IPA sha256 `c633653db4f82f83703d2a5eeb230e8c09d59b15c6ee172b62caa1c79090c505`，entitlements 含 `extended-virtual-addressing` |

日志：`/workspace/ios-check/hal-9e0dd38/`、`/workspace/ra2-build/logs/{bridge-9e0dd38.log,wine_vs_wine.log}`、`/workspace/ra2-build/test-logs-cpuspeed/`、`/workspace/ra2-build/logs/regress4-a6d4fd1/`、`/workspace/ios-check/52558502744/verify.log`。

`a6d4fd1` 的 runner 在 `/workspace/ra2-build/bin-cpuspeed/{x86_64,aarch64}/`。**`/workspace/ra2-build/bin` 里仍是修复前的 runner**，跑回归时要显式传新路径。

新 IPA 未上真机。指针锁定、GCMouse、右上角 Options 触摸、双指按住拖动滚屏（`fd63704`）都未验证。

新机器已恢复：工具链、`/opt/wine-10.0`、`/workspace/HTRA2Game`、`/workspace/ra2-build/{baked,lifted,bin,softfloat-3e}`、`/workspace/ra2-dl`（含 `prefix-test2`）。
旧机器的 `/workspace/ra2docs`（含 `solo-tools` 单人测试脚本、性能基线）和 `/workspace/aot-nofire` 已丢失，脚本需重写。

## 文档索引

| 文档 | 内容 |
| --- | --- |
| [README.md](../README.md) | 大厅镜像的构建、部署，对战端 CLI `ra2ol-game` |
| [ARCHITECTURE.md](ARCHITECTURE.md) | 大厅/对战端架构，HTTP 桥接与 Redis 协议，Wine 补丁 |
| [env-setup.md](env-setup.md) | 共享 Linux 机器：工具链、Wine、游戏资产、baked/lifted、runner 构建 |
| [PROGRESS_ra2.md](PROGRESS_ra2.md) | 联机测试：mock 大厅、`run_match.py`、0-OOS 回归、验收标准、坑 |
| [ra2-aot.md](ra2-aot.md) | 烘焙、lift、AOT 运行时、库入口、已知问题 |
| [ra2-dialogs.md](ra2-dialogs.md) | 局内菜单、外交菜单、结算页对话框的静态调用分析 |
| [ra2-hal.md](ra2-hal.md) | HAL、iPadOS 宿主、iOS CI、真机侧载与日志 |
| [IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md) | 真机 iPad 经局域网/隧道接入大厅 |
| [skirmish README](../ra2-ipad/fixtures/skirmish/README.md) | 单人 1P 对 AI 的 fixture |

## 上一轮待办（按优先级）

1. 真机验证新 IPA（见上）。
2. 灰熊坦克不开炮（真机敌我双方都不开炮，Wine 下正常）。见 [ra2-aot.md](ra2-aot.md#灰熊坦克不开炮未解决)。
3. 网络握手等待期间不响应停止请求。
4. GameSpeed 2/3/4 标定和默认档（另保留一份 GameSpeed=0 的 `_fast` 变体）；难度编号 2/1/0 实测。
5. step2 无收益原因；性能热点。
6. Tailscale 接入（要用户批准）。
7. 重写单人测试脚本。
8. 整数除零时打日志并报错退出，不再静默卡死。
9. 交接完成后在 GitHub 撤销或轮换开发用的临时 PAT。

## 关键约定

- 游戏资产、baked、lifted、二进制、IPA、日志和任何令牌都不进仓库，也不贴到聊天里。
- `/workspace/HTRA2Game` 是只读基线，不要改，也不要 `chmod` 成只读（见 [env-setup.md](env-setup.md#坑)）。
- 改运行时代码后跑双架构 0-OOS 回归；改 HAL 后跑 `test` 和 `cross-test`。回归要独占 CPU。
- 推送到 main 的最新提交信息必须带 `[skip ci]`，否则会重建 `latest` 镜像。不要强推。
- 各分支只推自己的 `wip/*`，不直接推 main。
- 没验证过的结论写明“未验证”。
