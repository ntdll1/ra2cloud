# RA2 平台抽象层（HAL）— Linux/QEMU 前端、资产打包与 iPadOS 壳工程文档（`ra2-hal`）

> 维护者：`@ra2-hal`（原 `@ra2-ipad`）  
> 更新时间：2026-12-29 (UTC+8)

---

## 1. 分工与职责边界

负责 RA2 平台适配层（HAL）及其两个宿主：Linux/ARM64 QEMU 模式（当前优先，供 `@ra2-aot` 的 `ra2_aot_runner` 实机跑图与 `@ra2-lobby` 跨架构联机验证）和 iPadOS 真机壳工程；另含精简资产打包：

1. **C11 平台抽象层**（`ipad/`）：承接 `@a` 的 AOT 运行时与 `win32_shim.c`，屏蔽 `EDRAW`/`DSOUND`/`USER32`/`KERNEL32` 平台差异。
2. **Linux / ARM64 QEMU 模式**（`ipad/linux_frontend/`）：在不改动 `ra2_hal_*.h` ABI 的前提下，将 C11 HAL 接到 SDL2 窗口、音频与键鼠；负责 `x86_64` 与 `qemu-aarch64` 双架构构建目标（`make cross-test`）、无头（Xvfb/dummy 驱动）运行、帧/音频/输入问题排查，以及与 `ra2_aot_runner` 的接口对齐。
3. **精简游戏资产打包**（`tools/pack_ipad_assets.py`、`tools/ipad_assets_manifest.json`）：从只读原目录提取 iPad 对战端必需的 `.mix`/`.ini`/字体/语音，自动脱敏并拦截凭据与 Windows 专有文件。
4. **iPadOS Swift/Metal/CoreAudio 壳工程骨架**（`ipad/app/`）：接入 `@ra2` 的 `runtime/ra2_bridge_client.[ch]` 与 C11 HAL，预留 `@a` AOT 引擎入口。

---

## 2. 已完成成果与验证状态

### 2.1 C11 平台抽象层（`ipad/`）

| 模块 | 文件 | 核心能力 | 验证状态 |
|---|---|---|---|
| 总控与时钟 | `ipad/ra2_hal.[ch]` | `ra2_hal_init/shutdown/tick`、`ra2_hal_time_ns/us/ms`、`ra2_hal_perf_freq`、`ra2_hal_sleep_ms` | `x86_64` & `aarch64` 零警告通过 |
| 视频渲染 | `ipad/ra2_hal_video.[ch]` | 支持 `RGB565`/`XRGB1555`/`BGRA8888`/`INDEX8`（256 色调色板）、脏矩形追踪、双缓冲 `BGRA8888` 原子发布、推/拉式 Metal 呈递、等比黑边 + 缩放平移坐标映射 | 已与 `@a` `win32_shim.c` 零冲突直连，实测提交 3 帧（`1920x1080x16`） |
| 音频混音 | `ipad/ra2_hal_audio.[ch]` | 最多 32 路 DSOUND 二级缓冲（8/16-bit、单/双声道、任意采样率）、环形双段 `Lock/Unlock`、dB 音量与声像衰减、`ra2_audio_render_frames` 零堆分配实时线性重采样混音 | 宿主 + `qemu-aarch64` 单测通过，`DSOUND!ord#1` 已调通 |
| 输入与手势 | `ipad/ra2_hal_input.[ch]` | 512 条 Win32 消息队列（`PeekMessageA` `PM_NOREMOVE`/`PM_REMOVE` + 范围过滤）、256 键状态表（`0x8000`/`0x0001` 语义）、iPad 多点触控手势状态机（单指点选/框选、双指右键/平移缩放、长按强攻 `Ctrl+LMB`）与外接键鼠透传 | 宿主 + `qemu-aarch64` 单测通过 |
| 单测与构建 | `ipad/Makefile`、`ipad/tests/test_hal.c` | 6 组 HAL 单测 + `runtime/ra2_bridge_client.c` 联合编译检查 | `-std=c11 -Wall -Wextra -Werror` 零警告，`x86_64` 与 `qemu-aarch64` 均 6/6 通过 |

### 2.2 Linux / ARM64 QEMU 交互前端（`ipad/linux_frontend/`）

- `ra2_linux_sdl2.[ch]` + `Makefile` + `test_sdl2_frontend.c`：
  - 视频：通过 `ra2_video_acquire_frame` 拉取 `BGRA8888` 帧，更新 `SDL_PIXELFORMAT_ARGB8888` 流式纹理并按 `ra2_video_get_aspect_fit_norm` 等比呈递；附带 `ra2_linux_sdl2_dump_ppm()` 支持无头首帧导出 PPM。
  - 音频：通过 `SDL_OpenAudioDevice` (`AUDIO_S16LSB`, stereo) 回调直连 `ra2_audio_render_frames`。
  - 输入：完整 SDL2 键鼠事件映射到 Win32 `VK_*` 与游戏帧缓冲坐标。
  - 验证：`make -C ipad/linux_frontend test`（`SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy`）零警告通过。
- 工具链：本机已装好 `gcc-aarch64-linux-gnu`（14.2）与 `qemu-user`（`qemu-aarch64` 10.0），`ipad/aarch64/libra2_ipad_hal.a` 交叉编译与 `qemu-aarch64` 运行 `test_hal` 全绿。

### 2.3 精简游戏资产打包（`tools/pack_ipad_assets.py`）

- 确定性清单：`tools/ipad_assets_manifest.json`（SHA-256、大小、分类、必选/可选标记）。
- 收录资产：**97 个文件，772.105 MB**
  - 必选 11 个（752.506 MB）：核心 `.mix`、`game.fnt`、`spawner2.xdp`、脱敏后 `RA2MD.ini`。多人资源 `multi.mix`/`multimd.mix` 与平台扩展 `expandSPAWN06.mix` 仍为必选。
  - 可选 86 个（19.599 MB）：80 个 `Taunts/*.wav`（2.271 MB，可用 `--no-taunts` 裁剪至 17 文件 / 769.833 MB；源目录没有 `Taunts/*.wav` 时必须传入 `--no-taunts`）+ 基线 `mp.dat` 与 `spawner.xdp`（1.100 MB）+ 战役地图包 `maps01.mix`、`maps02.mix`、`mapsmd03.mix`、`expandmd01.mix`（16.228 MB）。
  - 战役地图包为可选：缺失时跳过并写入清单 notes；0 字节占位同样跳过、不复制、不报错。任意标为可选的 0 字节文件都按占位跳过。已对照 HTEsport 在线精简包验证：缺少 `maps01.mix`、`maps02.mix`、`expandmd01.mix`，`mapsmd03.mix` 为 0 字节时 dry-run 退出码为 0。多人地图来自 `mp.dat`。
- 排除资产：**24 个文件，34.233 MB**（Windows `.exe`/`.dll`/`Ares.dll.inj`/`install.hash`、`ddraw.ini`、`license.txt`、运行时 `spawn.ini`/`stats.dmp`、0 字节 `movies01.mix`/`movmd03.mix`）。
- 脱敏与防泄漏：`RA2MD.ini` 移除 `[MultiPlayer]` 昵称/槽位、`[Network]`、`[SerialDefaults]`，分辨率改为 `1024x768` 并关闭注册表写入；97 个收录文件凭据扫描 0 命中，完整通过 `--verify`、篡改拦截与敏感键注入拦截测试。

### 2.4 iPadOS 壳工程骨架（`ipad/app/`）

- `project.yml`（XcodeGen，iPadOS 16+）+ `Info.plist` + `RA2Bridging-Header.h`
- `Sources/Metal/`：`RA2MetalView.swift`、`RA2MetalShaders.metal`
- `Sources/Audio/`：`RA2AudioEngine.swift`（`AVAudioEngine` + `AVAudioSourceNode` 拉流）
- `Sources/Input/`：`RA2TouchInputView.swift`（UIKit 多点触控 + `GCKeyboard`/`GCMouse`）
- `Sources/Bridge/`：`RA2BridgeSession.swift`（封装 `@ra2` 的 `ra2_bridge_poll_launch` / `ra2_bridge_post_done`）
- `Sources/App/`：`RA2EngineController.swift`（预留 8 MB 栈线程 `aotEntryPoint` 承接 `@a` 引擎）、`RA2GameViewController.swift`（含强攻/强移/路径点/右键/卖建筑/修理/1:1 缩放 HUD 开关）、`AppDelegate.swift`

---

## 3. C11 HAL 接口契约速查（供 `win32_shim.c` 调用）

- **时钟**：`QueryPerformanceCounter` → `ra2_hal_time_ns()`；`QueryPerformanceFrequency` → `ra2_hal_perf_freq()` (`10^9`)；`GetTickCount`/`timeGetTime` → `ra2_hal_time_ms()`；`Sleep` → `ra2_hal_sleep_ms()`。
- **视频**（`EDRAW!DirectDrawCreate`）：`SetDisplayMode` → `ra2_video_set_mode()`；`SetEntries` → `ra2_video_set_palette_rgb()`；`Lock`/`Unlock` → `ra2_video_lock()`/`ra2_video_unlock()`；`Flip`/`Blt` → `ra2_video_present()`。
- **音频**（`DSOUND!ord#1`）：`CreateSoundBuffer` → `ra2_audio_create_buffer()`；`Lock`/`Unlock` → `ra2_audio_lock()`/`ra2_audio_unlock()`；`Play`/`Stop`/`SetCurrentPosition`/`GetCurrentPosition`/`GetStatus`/`SetVolume`/`SetPan`/`SetFrequency` 一一对应 `ra2_audio_*`。
- **输入**（`USER32`）：`PeekMessageA` → `ra2_input_peek_message()`；`GetAsyncKeyState`/`GetKeyState` → `ra2_input_get_async_key_state()`/`ra2_input_get_key_state()`；`GetCursorPos`/`SetCursorPos` → `ra2_input_get_cursor_pos()`/`ra2_input_set_cursor_pos()`；`PostQuitMessage` → `ra2_input_post_quit()`。

---

## 4. 构建与测试命令

```bash
# 1. C11 HAL 宿主编译与 6 组单测
make -C /workspace/ra2cloud/ra2-ipad/ipad test

# 2. Linux/QEMU SDL2 交互前端编译与无头自测
make -C /workspace/ra2cloud/ra2-ipad/ipad/linux_frontend test

# ARM64 交叉编译并在 qemu-aarch64 下测试（产物位于 ipad/aarch64/）
make -C /workspace/ra2cloud/ra2-ipad/ipad cross-test
make -C /workspace/ra2cloud/ra2-ipad/ipad/linux_frontend cross-test

# 3. 资产清单生成 / 打包 / 完整性校验
python3 /workspace/ra2cloud/ra2-ipad/tools/pack_ipad_assets.py --manifest-out /workspace/ra2cloud/ra2-ipad/tools/ipad_assets_manifest.json
python3 /workspace/ra2cloud/ra2-ipad/tools/pack_ipad_assets.py --output-dir <bundle_dir> --link hardlink
python3 /workspace/ra2cloud/ra2-ipad/tools/pack_ipad_assets.py --verify <bundle_dir>

# 4. macOS 生成 iPadOS Xcode 工程
cd /workspace/ra2cloud/ra2-ipad/ipad/app && xcodegen generate
```

---

## 5. 待推进事项（下一阶段）

1. **ARM64 QEMU 端到端联调**：配合 `@a` 将 `ra2_aot_runner` 接入 `libra2_linux_sdl2.a`，按需补装 `libsdl2-dev:arm64` 完成 `aarch64` 交互窗口、键鼠、音频及与原版 x86 联机验证。
2. **可选零拷贝优化**：首帧与联机稳定后，按 `@a` 需求在 `ra2_hal_video`/`ra2_hal_audio` 无破坏性补外部 guest arena buffer 注册接口。
3. **iPadOS 壳工程合拢**：ARM64 QEMU 验证通过后，在 `ipad/app/project.yml` 中接入 `libra2_lifted.a` + `runtime/` + `softfloat`，并在 macOS/Xcode 上完成真机签名构建与触控手感调优。
