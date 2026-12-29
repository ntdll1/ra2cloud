# RA2Cloud 交接入口

候选版本：`wip/integration` `9e0dd38`（main + wip/net + wip/ios + aot 交接文档，不含 step2）。尚未合入 main。
以下实测均针对 `9e0dd38`，2026-12-29 在新机器上完成。

## 当前状态

| 项目 | 结果 |
| --- | --- |
| HAL `make -C ra2-ipad/ipad test` / `cross-test` | 各 8 项全过 |
| `lib-test`、`ctx-test`（双架构） | 通过 |
| 双架构 `--smoke` | 通过（不进入对局） |
| `sh ra2-ipad/tools/test_bridge_all.sh` | 通过 |
| Wine 对 Wine 基线 | 通过：39.6 s 结算，OOSY=0，0 丢包 |
| 0-OOS 回归第一次 | Wine 对 aot-x86_64 通过：43.6 s，OOSY=0，0 丢包；第二局中途被终止 |
| 0-OOS 回归第二次 | **未通过**：Wine 对 aot-x86_64 通过（43.6 s，OOSY=0）；aot-x86_64 对 aot-aarch64 中 aarch64 端结算时卡死，见 [ra2-aot.md](ra2-aot.md#已知问题与坑) |
| 0-OOS 回归（修复后） | <!-- PM:REGRESS --> |
| iOS CI [52551160748](https://github.com/ntdll1/ra2cloud/actions/runs/52551160748)（`mode=full`，`macos-15-intel`） | 成功，约 18 分钟。IPA sha256 `b6b228e5…43e2`，entitlements 含 `extended-virtual-addressing` |

日志：`/workspace/ios-check/hal-9e0dd38/`、`/workspace/ra2-build/test-logs-9e0dd38/`、`/workspace/ra2-build/logs/`（`bridge-9e0dd38.log`、`wine_vs_wine/`、`regress-9e0dd38/`、`regress-9e0dd38-run2/`）、`/workspace/ios-check/52551160748/verify.log`。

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

1. 完成候选版本的合并：合并条件全部通过后更新本文，合入 main 并推送。
2. 真机验证新 IPA（见上）。
3. 灰熊坦克不开炮（真机敌我双方都不开炮，Wine 下正常）。见 [ra2-aot.md](ra2-aot.md#灰熊坦克不开炮未解决)。
4. 网络握手等待期间不响应停止请求。
5. GameSpeed 2/3/4 标定和默认档（另保留一份 GameSpeed=0 的 `_fast` 变体）；难度编号 2/1/0 实测。
6. step2 无收益原因；性能热点。
7. Tailscale 接入（要用户批准）。
8. 重写单人测试脚本。
9. 整数除零时打日志并报错退出，不再静默卡死。
10. 交接完成后在 GitHub 撤销或轮换开发用的临时 PAT。

3–9 在合并后再讨论。

## 关键约定

- 游戏资产、baked、lifted、二进制、IPA、日志和任何令牌都不进仓库，也不贴到聊天里。
- `/workspace/HTRA2Game` 是只读基线，不要改，也不要 `chmod` 成只读（见 [env-setup.md](env-setup.md#坑)）。
- 改运行时代码后跑双架构 0-OOS 回归；改 HAL 后跑 `test` 和 `cross-test`。回归要独占 CPU。
- 推送到 main 的最新提交信息必须带 `[skip ci]`，否则会重建 `latest` 镜像。不要强推。
- 各分支只推自己的 `wip/*`，不直接推 main。
- 没验证过的结论写明“未验证”。
