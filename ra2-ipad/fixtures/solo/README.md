# 单人对局测试场景

基于 `ra2-ipad/tools/run_solo.py` 的 1P 对 AI 遭遇战场景，Wine 和 x86_64 AOT 共用同一套脚本。

```sh
python3 ra2-ipad/tools/run_solo_suite.py list
setsid nohup python3 ra2-ipad/tools/run_solo_suite.py run --engine wine > /tmp/solo-wine.log 2>&1 &
python3 ra2-ipad/tools/run_solo_suite.py run --engine aot-x86_64 \
  --runner /workspace/ra2-build/bin/x86_64/ra2_aot_runner ingame_menu h_key
python3 ra2-ipad/tools/run_solo_suite.py analyze <work-dir>
```

AOT 引擎默认给游戏设 `SDL_RENDER_VSYNC=0`。Linux SDL2 前端开着垂直同步时，游戏只能跑到约一半帧率（灰熊场景同样时长 3323 帧，关掉后 6929 帧，Wine 6957 帧）。要保留垂直同步，给 `run_solo.py` 加 `--vsync`，或事先设好 `SDL_RENDER_VSYNC`。

输出默认在 `/workspace/ra2-build/logs/solo-suite/<engine>-<time>/`，每个场景有 `summary.json`、`timeline.jsonl`、`shots/` 和 `<场景>.result.json`。有 lift 在跑时套件不会启动，运行中遇到 lift 或可用内存低于 `--min-mem-mb` 会停掉当前场景。

| 场景 | 内容 | 观察点 |
| --- | --- | --- |
| `ingame_menu` | ESC 打开局内菜单，进放弃确认后回到游戏，再用右上角按钮打开并继续 | 各截图时刻的对话框状态 |
| `diplomacy_menu` | Tab 打开外交菜单，停留 2 秒后返回，再用右上角按钮打开 | 对话框 `diplomacy`（0x73）出现并关闭 |
| `score_screen` | 自然结束，`sss=False` | 结算页（0x108）10 秒后仍在，点继续后游戏退出 |
| `grizzly_fire` | 框选后 Ctrl 点地面强制开火，再等 AI 进攻 | `--probe-fire` 统计 MTNK 发射的 Cannon 炮弹 |
| `end_audio` | 自然结束并录音，关闭音乐 | `end_audio.wav` 片段的音量和 1 秒重复比例 |
| `h_key` | 滚离基地后按 H，再按住 H 一次 | 镜头坐标是否回到 `h_initial` |

- `scenarios.json` 定义每个场景的 `spawn.ini` 覆盖项和时长。所有场景固定出生点（0 和 4）并关闭箱子。
- `layout.json` 是 1024x768 下的按钮坐标，已在 Wine 下逐个点击确认。
- `--probe` 只读游戏内存，记录帧数、菜单状态 `[0xa8eda0]`、对话框栈 `0xb72d28` 和镜头坐标。
- 音频重复比例是启发式指标，最终以录音为准。
- AOT 端自动带 `RA2_LOG=input,diag`，不设置 `RA2_AUTO_DISMISS_SCORE`。

旧脚本 `h_center_base_held.actions` 和 `match_end_abort.actions` 曾在 Wine 下跑通，保留作参考。`h_center_base.actions`、`grizzly_ai_attack.actions`、`score_screen_sss_false.actions`、`score_screen_natural_sss_false.actions` 是旧草稿。

## Wine 对照结果（2026-12-30）

| 场景 | 结果 |
| --- | --- |
| `ingame_menu` | 通过，菜单和放弃确认按预期打开、关闭 |
| `diplomacy_menu` | 通过，Tab 和右上角按钮都能打开，继续按钮能关闭 |
| `score_screen` | 通过，约 20–40 秒自然结束，结算页停留 10 秒以上，点继续后退出 |
| `grizzly_fire` | 通过，强制开火阶段约 40 发 MTNK 炮弹；AI 阶段是否交火不固定，只作参考 |
| `end_audio` | 已录到结束音效，主要声音在 `stats.dmp` 出现前约 5 秒内，1 秒重复比例为 0 |
| `h_key` | 通过，两次按 H 后镜头都回到原坐标 |

AOT 运行**未验证**。
