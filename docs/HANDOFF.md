# RA2Cloud 交接入口

稳定版本：`a6d4fd1`（wip/net + wip/ios + aot 交接文档 + 结算卡死修复，不含 step2）加上本次文档整理，已合入 main。
实测于 2026-12-29 至 30 日在新机器上完成。标注 `9e0dd38` 的项目没有在 `a6d4fd1` 上重跑：两者只差 `runtime/dispatch.c`、`runtime/Makefile` 和一个新测试，不涉及这些项目的代码。

## 当前状态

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
| [ra2-hal.md](ra2-hal.md) | HAL、iPadOS 宿主、iOS CI、真机侧载与日志 |
| [IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md) | 真机 iPad 经局域网/隧道接入大厅 |
| [skirmish README](../ra2-ipad/fixtures/skirmish/README.md) | 单人 1P 对 AI 的 fixture |

## 待办（按优先级）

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
