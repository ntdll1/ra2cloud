# 单人对局测试场景

基于 `ra2-ipad/tools/run_solo.py` 的 1P 对 AI 遭遇战场景，Wine 和 x86_64 AOT 共用同一套脚本。

```sh
python3 ra2-ipad/tools/run_solo_suite.py list
setsid nohup python3 ra2-ipad/tools/run_solo_suite.py run --engine wine > /tmp/solo-wine.log 2>&1 &
python3 ra2-ipad/tools/run_solo_suite.py run --engine aot-x86_64 \
  --runner /workspace/ra2-build/bin/x86_64/ra2_aot_runner ingame_menu h_key
python3 ra2-ipad/tools/run_solo_suite.py analyze <work-dir>
```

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

状态：按钮坐标和内存探针已在 Wine 标定会话中确认；六个场景的完整套件运行和 AOT 运行**未验证**。
