# RA2Cloud 交接入口

## 当前稳定版本（2026-12-30 13:47 UTC+8，已合入 `main`）

本轮已封版并合入 `main`（不含旧 `wip/aot` 的 step2）。真机已跑通完整一局比赛。

### 真机验证（用户实测）

- 基于 `9fc6978`（[52672871929](https://github.com/ntdll1/ra2cloud/actions/runs/52672871929)）和 `777778e`（[52683922074](https://github.com/ntdll1/ra2cloud/actions/runs/52683922074)）两个 IPA：
  - 灰熊开火、局内菜单、退出：正常。
  - F-Atk、F-Move、Waypt、Sell、RMB：正常。
  - 对局结束语音：正常。
  - 结算页：表格有数字，点“继续”正常退出。
- **结论**：目前 iPad 真机已经可以正常完成一局比赛。

### 本版合入 `main` 的主要改动

- **结算页修复**（`05c1c33`）：`InvalidateRect` 传播到可见子控件（表格出字）、定时器单次派发避免刷爆消息队列、`ShowCursor` 维护显示计数解决光标死循环。
- **AOT lift 提速 20 倍**（`855deea`）：增量闭合 + 多进程 Pass 1。本地总耗时 1302 s → 63 s，65/65 个分片与 `functions.json` 逐字节一致，峰值内存 6.5 GB → 0.76 GB。CI `lift_imm` 从 2560 s 降到 115 s，整次 iOS 构建从 80 分钟降到 24 分 22 秒。
- **握手期间响应停止**（`9f484ed`，经 `7634c8c` 合入）：真实 runner 双架构测试通过，停止后 0.1 s 内退出。
- **回归与校准工具**（`wip/qa-regress` `82a102f`）：重建 `regress.py`/`regress.sh` 和 `calib.py` 扩展。
- **CI XcodeGen 安装加速**（`352db46`）：改为优先使用预装或固定版本预编译包加 sha256 校验（CI 上未验证）。
- **Win32 常量 stub 静态分析文档**（`0da6288`，未验证）。

### 回归与 CI 状态

- `777778e` 0-OOS 回归通过：Wine 对 x86_64（45.6 s）、x86_64 对 aarch64（qemu，290 s），双方 exit=0、OOSY=0、0 丢包。日志 `/workspace/ra2-qa-work/oos-777778e-1/`。
- `777778e` `test_handshake_stop.py` 双架构通过。
- iOS full CI [52683922074](https://github.com/ntdll1/ra2cloud/actions/runs/52683922074)（`777778e`）成功，耗时 24 分 22 秒，未命中 lift 缓存或 seed（从头 lift）。IPA sha256 `9665c21cddea…`，baked 哈希与本机一致，`extended-virtual-addressing=true`，包内 5 个文件（34.7 MiB），无游戏资产。
- **单人场景套件本版未跑完**：13:16 开跑后被并行的 lift 内存补测打断，只跑到 `ingame_menu` 一部分，本机自动化套件算未验证（核心交互已由用户真机确认）。
- p2-run1 曾出现过一次握手丢 102 包，重跑未复现，疑似与多进程抢 CPU 有关（未验证），再出现时单独立项。
- 当前本机 runner：`/workspace/ra2-build/bin-777778e/`。

### 保留分支（下个版本起点）

| 分支 | 提交 | 内容 | 状态 |
| --- | --- | --- | --- |
| `main` / `wip/integration` | 本次合入 | 当前稳定封版基线 | 已推送 |
| `wip/hal-stubs` | `9c21ccc` | `GetForegroundWindow`/`GetTopWindow`、命名 mutex、`WaitForMultipleObjects` 复现用例、文档 | 双架构 `lib-test` 16 组通过，实局未验证 |
| `wip/hal-dialog-r` | `9ff22f6` | 控件类名、滑块默认范围、`GetKeyNameTextA` | `lib-test` 通过，缺游戏内滑块实测与组合框条目 |
| `wip/aot-present` | `3b0fb4e` | `docs/aot-present-notes.md`（perf 热点、iPad Metal 路径调查、present 合并方案） | 仅文档，无代码改动，未验证 |
| `wip/aot` | `5d39d07` | 旧分支，含 step2 | 冻结，不合入，仅供参考 |

已清理的已合入/过期分支：`cursor/*`（4 个）、`wip/aot-build`、`wip/aot-fixes`、`wip/aot-lift-perf`、`wip/env`、`wip/hal-ci-xcodegen`、`wip/hal-dialog`、`wip/hal-docs`、`wip/hal-fixes`、`wip/hal-score`、`wip/hal-score-r`、`wip/ios`、`wip/lobby-fixes`、`wip/net`、`wip/qa`、`wip/qa-regress`、`wip/qa-tests`。

### 下个版本待办（按优先级）

1. **完整跑一遍单人场景套件**（在当前 `main` 基线上单独跑，不要和 lift 并行）。
2. **iPad 左侧 HUD 调整**：用户反馈 RMB 用处不大，建议把 `H`（回基地）放到左侧按钮栏。
3. **验证并合入 `wip/hal-stubs`（`9c21ccc`）**：跑 1 局单人 + 1 局 0-OOS 后合入。
4. **缩短 CI `Build RA2AOT.xcframework` 耗时**：目前这一步接近 10 分钟（541 s 左右），同时在下次 CI 验证 `352db46` 的 XcodeGen 预编译包加速。
5. **合并同帧多次 present + 优化 `frame_is_nonblack`**（续做 `wip/aot-present`）：Linux VSYNC=1 12.6 fps → 0 为 62.5 fps；iPad 走 Metal 不等 vsync，但同样会重复拷贝和全屏扫描（未验证）。
6. **设置页面下拉列表导致引擎退出**（低优先级）：与 `wip/hal-dialog-r`（`9ff22f6`）的控件修复、组合框条目存储一并处理，补游戏内滑块实测。
7. **GameSpeed/难度标定**；分析 step2 无收益原因。
8. **Tailscale 接入**（需用户批准）；**交接完成后在 GitHub 撤销或轮换临时 PAT**。

### 协作与资源规则

- 单局对战约占 2 核，可与轻任务并行；占满全部 CPU 的编译和 lift 单独执行，或限进程加 `nice` 留出至少 2 核。
- `wip/*` 分支（含 `wip/integration`）可直接推送；不强推；合入 `main` 前须先问用户，且推送到 `main` 的最新提交带 `[skip ci]`。
- 游戏资产、baked、lifted、二进制、IPA、日志、令牌不进仓库不贴聊天；未验证的结论标明“未验证”。

## 历史进展（2026-12-30 09:30–11:22 UTC+8，`wip/integration` = `e5666c8`）

本轮在 11:22（UTC+8）按用户要求停止，所有对局、回归和编译进程已结束。代码在 `wip/integration`（`e5666c8`），**未合入 main**，不含 step2。iOS full 未出包，**所有结论都没有在 iPad 真机上验证**。

### 已合入 `wip/integration`

| 提交 | 内容 | 验证 |
| --- | --- | --- |
| `a605b0a` | 整理并完成 `wip/hal-fixes` 的 `91b1097`：对话框审查修复，嵌套 guest 调用不再覆盖 USER32 返回值 | 双架构 `lib-test`；AOT 实局见下表 |
| `afa3537`（合并 `7f709de`） | 实现 `MapVirtualKeyA`、`ToAscii`（联机按键路径 `0x54f450` 会调用，原来未实现会致命退出） | 双架构完整 `lib-test` |
| `c529c01`、`a3f8078`、`cbe4df1`（合并 `b4b84a6`、`e5666c8`） | 单人场景套件 `ra2-ipad/tools/run_solo_suite.py`：ingame_menu、diplomacy_menu、score_screen、grizzly_fire、end_audio、h_key，含游戏内探针。Wine 对照结果写在 `ra2-ipad/fixtures/solo/README.md` | Wine 下六个场景全过 |

iOS stub CI：[52655053586](https://github.com/ntdll1/ra2cloud/actions/runs/52655053586)（`8b911a5`）、[52657620164](https://github.com/ntdll1/ra2cloud/actions/runs/52657620164)（`afa3537`）都成功。只验证编译。

### 已推送、未合入的分支

| 分支 | 提交 | 内容 | 状态 |
| --- | --- | --- | --- |
| `wip/hal-dialog` | `5b12a65` | 控件类名按系统注册大小写返回（`msctls_trackbar32`、`msctls_hotkey32`），补滑块默认范围 0–100（游戏滑块过程 `0x61d950` 用范围做除数），实现 `GetKeyNameTextA` | 对话框、键盘单测双架构通过；完整 `lib-test` 未跑，游戏内未验证。键盘设置界面的列表框、下拉框仍不存条目 |
| `wip/qa` | `9f484ed` | 握手期间不响应停止：每次 Win32 IAT 调用和每 256 次分发检查停止标志，SIGALRM 只设原子标志 | x86_64 `lib-test` 通过；`test_handshake_stop.py` 未用真实 runner 跑 |
| `wip/aot-build` | `744ee4d` | `grizzly_fire` 场景点击后保持 Ctrl 1 秒再松开 | 离线检查通过，未实跑 |

### 环境与 runner

- 按 `docs/env-setup.md` 重建：工具链、Wine 10.0、`/workspace/HTRA2Game`（md5 匹配）、baked（sha256 匹配）、`prefix-test2`。
- 修复版 lifter 重新 lift：discover_cfg 12 s，lift_c 89 s，lift_imm 1344 s（12 轮，新增 8108 根，分发表 40910 项），lift_missing 356 s。lift_imm 只在每轮结束时写分片、结束才打汇总，期间几分钟不写文件属正常，RSS 峰值约 6 GB。
- runner 基于 `7f709de`：`/workspace/ra2-build/bin/{x86_64,aarch64}/ra2_aot_runner`，均未链接 `lifted_stub`，各含 26764 个 lifted 函数。双架构 smoke 和 `cpu-speed-test` 通过。一键脚本 `/workspace/ra2-build/aot-jobs/build.sh`（仓库外）。

### AOT x86_64 实局结果（单人，`run_solo_suite.py --engine aot-x86_64`）

| 场景 | 结果 |
| --- | --- |
| 局内菜单 | 通过：打开、放弃确认、继续游戏、按钮再开再关 |
| 外交菜单 | 通过：打开、停留、关闭、按钮再开再关 |
| H 键回基地 | 通过：两次都回到基地坐标。原问题在 x86_64 上未复现，iPad 真机未验证 |
| 灰熊开火 | 首次 0 发（Wine 41 发）。调试复测 13 发 MTNK 炮弹，和游戏开火函数 `0x6fdd50` 的 13 次调用对应，弹道求解 `0x48a9d0` 26 次全部成功，说明 fxch 修复后能开火。首次失败推测是测试时序：点击后约 65 ms 就松开 Ctrl，游戏用 `GetAsyncKeyState` 读 Ctrl 时已松开，变成移动（未验证）。`744ee4d` 待复测 |
| 结束音效 | 按波形指标正常：结束前后 1 秒重复比例 0（Wine 也是 0），之后完全静音，无缓冲残留。没有人工试听 |
| 结算页 | 能出现，但**表格文字缺失**，只有标题和继续按钮。静态推测：入场动画后运行时 `InvalidateRect` 只标记对话框本身，没有 `WS_CLIPCHILDREN` 时应一并标记子控件（未验证）。套件等待 450 s 超时，停留与点击继续退出未验证。加长等待的复测方案在 `/workspace/ra2-hal-work/score-retest/`（仓库外，已 dry-run） |

注意：套件在 `checks` 有 false 时仍把 `ok` 记为 true，要看 `checks`，待修。

### 0-OOS 回归（`e5666c8` 套件，`7f709de` runner）：**FAIL**

| 对局 | 结果 |
| --- | --- |
| Wine 对 x86_64 | 双方 OOSY=0，0 丢包，`/api/done` 200；x86_64 端**没有退出** |
| x86_64 对 aarch64 | 双方 OOSY=0，0 丢包，`/api/done` 200；aarch64 正常退出，x86_64 端**没有退出** |

同步没问题，失败只在退出。`RA2_AUTO_DISMISS_SCORE=1` 在结算页 `ShowWindow` 时发出了 `WM_COMMAND 0x6d1`，但结算页没有销毁，进程停在消息循环 `0x5d4d50`。aarch64 端收到同样的自动“继续”后能正常 `ExitProcess(0)`。以下线索都未验证：
- x86_64 端结算页出现约 0.5 s 后，消息循环计数 `0xaa0430` 不再增长，帧数不变，主线程卡在某次消息处理内部。被杀时调用栈：`0x5d4d50` → `win32_dialog_dispatch_msg` → `0x610ca0`（游戏统一子类化过程）→ `0x4baf40` → present。
- 自动关闭在 `ShowWindow` 内同步发 `WM_COMMAND`。此时 `0x60d380` 已用 `SetWindowLongA(8)` 写好完成标志指针，DlgProc `0x5c9b10` 收到 `0x6d1` 应置标志并经 `0x622720` 销毁；销毁前 `0x608070` 播放退场动画，最多等 5 s 让 `[+0xbe]` 清零。
- 待查：`WM_COMMAND` 是否经 `0x610ca0` 转发到了 DlgProc（对话框本身也被 `0x60f9a0` 子类化）；退场动画是否因 `InvalidateRect` 不连带子控件或定时器而卡住；harness 的 settle-grace 是否短于结算页加退场动画。建议先在 `lib-test` 里模拟“`ShowWindow` 时同步发 `0x6d1`”，再用 gdb 附加卡住的 x86_64 进程看位置。
日志 `/workspace/ra2-build/logs/regress-1230-1040/`（仓库外）。成员进度记录在 `/workspace/ra2-team/{ra2-aot,ra2-hal,ra2-qa}.md`（仓库外）。

### 其他发现

- Linux 前端 AOT 约 31.5 帧/秒，同一场景 Wine 约 40 s 结束，AOT 约 340 s。推测是 SDL2 前端 `SDL_RENDERER_PRESENTVSYNC` 加上每逻辑帧多次 present 造成限帧，iPad 宿主不走这条路径。可用 `SDL_RENDER_VSYNC=0` 验证，未验证。
- 联机网络回环需要 `lo` 上有 `0.0.0.127/32`，本轮已补（机器重建后要重加）。

### 接下来（按优先级）

1. 修结算页自动关闭后不退出，重跑 0-OOS 回归（`/workspace/ra2-qa-work/regress.sh`，独占 CPU）。
2. 修结算页表格文字缺失（`InvalidateRect` 子控件），用加长等待方案复测停留与继续退出。
3. 用 `744ee4d` 复测灰熊开火。
4. 合入 `5b12a65`（跑完整 `lib-test` 并实测游戏控制界面滑块）和 `9f484ed`（真实 runner 跑 `test_handshake_stop.py`）。
5. iOS full 出包：`gh workflow run ios-build.yml --ref wip/integration -f mode=full -f runner=macos-15-intel`。lift key 已变，预计不命中缓存。核对 IPA sha256、baked sha256、`extended-virtual-addressing`、包内无游戏资产。然后真机复测上表各项和上上轮表中的未验证项。
6. 验证 Linux 前端限帧；GameSpeed/难度标定、性能、Tailscale（需用户批准）、令牌轮换。

## 上上轮（2026-12-30 09:25 停止，`8b911a5`）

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

### 当时的待办（按优先级）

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
