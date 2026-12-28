# RA2 平台抽象层（HAL）交接文档（`ra2-hal`）

> 维护者：`@ra2-hal`（原 `@ra2-ipad`）  
> 更新时间：2026-12-29 (UTC+8)

---

## 1. 分工

- **C11 HAL**（`ra2-ipad/ipad/ra2_hal*.[ch]`）：视频、音频混音、输入/触控手势、单调时钟，供 `runtime/win32_shim.c` 调用。
- **Linux / ARM64 QEMU 前端**（`ra2-ipad/ipad/linux_frontend/`）：SDL2 窗口、音频、键鼠，供 `ra2_aot_runner` 使用。
- **精简资产打包**（`ra2-ipad/tools/pack_ipad_assets.py`、`ipad_assets_manifest.json`）。
- **Apple 壳工程**（`ra2-ipad/ipad/app/`）：目前仍是 iPadOS 骨架。Apple 通用 App（macOS / iPadOS / iOS）已由用户暂停，见第 5 节。

---

## 2. 当前状态

| 部分 | 状态 |
|---|---|
| C11 HAL | 完成。7 组单测在 `x86_64` 与 `qemu-aarch64` 全部通过（`-Wall -Wextra -Werror`）。`c8cea62` 新增一次性音频与播放状态（transport）测试，确认 HAL 对非循环播放会在缓冲末尾停止并清除 `DSBSTATUS_PLAYING`。 |
| Linux SDL2 前端 | 完成。`test` 与 `cross-test`（dummy 驱动）通过。已接入 aarch64 `ra2_aot_runner`，在 qemu 和 M5 Mac 的 Ubuntu arm64 虚拟机中跑到战场。 |
| 资产打包 | 完成。dry-run 通过，凭据扫描 0 命中；收录/排除规则见下文历史说明。 |
| iPadOS 壳骨架 | `ipad/app/` 为 iPadOS 16 单平台工程（XcodeGen），Swift/Metal/CoreAudio/触控代码未在 Xcode 编译过。已知问题见第 4 节。 |
| Apple 通用 App | 暂停。本地起草过的改动未编译验证，已全部撤回，仓库中没有相关文件。 |

资产打包要点：必选 11 个文件（核心 `.mix`、`game.fnt`、`spawner2.xdp`、脱敏 `RA2MD.ini`）；可选 `Taunts/*.wav`、基线 `mp.dat`/`spawner.xdp`、战役地图包；排除 Windows `.exe`/`.dll`、`spawn.ini`、`stats.dmp` 等。`RA2MD.ini` 移除昵称、`[Network]`、`[SerialDefaults]`，关闭注册表写入。

---

## 3. 构建与测试

```bash
# HAL 单测（宿主）
make -C ra2-ipad/ipad clean test
# HAL 单测（aarch64 交叉编译 + qemu-aarch64）
make -C ra2-ipad/ipad cross-test

# Linux SDL2 前端
make -C ra2-ipad/ipad/linux_frontend test
make -C ra2-ipad/ipad/linux_frontend cross-test

# 资产打包 dry-run（不写产物）
python3 ra2-ipad/tools/pack_ipad_assets.py --source /workspace/HTRA2Game --dry-run
python3 ra2-ipad/tools/pack_ipad_assets.py --output-dir <bundle_dir> --link hardlink
python3 ra2-ipad/tools/pack_ipad_assets.py --verify <bundle_dir>
```

runner 的构建与运行见 `docs/ra2-aot.md`。

### HAL 接口速查

- 时钟：`QueryPerformanceCounter` → `ra2_hal_time_ns()`；`GetTickCount`/`timeGetTime` → `ra2_hal_time_ms()`；`Sleep` → `ra2_hal_sleep_ms()`。
- 视频：`SetDisplayMode` → `ra2_video_set_mode()`；`Lock`/`Unlock` → `ra2_video_lock()`/`ra2_video_unlock()`；`Flip`/`Blt` → `ra2_video_present()`；宿主拉取帧用 `ra2_video_acquire_frame()`/`ra2_video_release_frame()`。
- 音频：`CreateSoundBuffer` → `ra2_audio_create_buffer()`；`Play`/`Stop`/`GetStatus` → `ra2_audio_*`；输出回调 `ra2_audio_render_frames()`。
- 输入：`PeekMessageA` → `ra2_input_peek_message()`；`GetAsyncKeyState` → `ra2_input_get_async_key_state()`；`GetCursorPos` → `ra2_input_get_cursor_pos()`；`PostQuitMessage` → `ra2_input_post_quit()`。

---

## 4. 已知问题

1. **声音无限循环**（选中基地车反复播 "What's the word?"，按 D 反复播 "New construction options"）：游戏以 `DSBPLAY_LOOPING` 播放流式二级缓冲，由游戏线程（`CreateThread` 入口 `0x004095b0`，优先级 15）持续填充。`win32_shim.c` 的 `CreateThread` 从不真正运行线程，缓冲区得不到新数据，旧数据被循环播放。HAL 与 `com_hle.c` 的映射正确，修复归 `ra2-aot`（协作式 guest 线程）。
2. **iPadOS 壳 Swift 侧**（未编译验证）：
   - `RA2AudioEngine` 使用 `.playback` + `.gameChat` 模式，应改为 `.playback` 默认模式；`startHAL` 用 `try?` 吞掉启动错误；回调帧数超过内部缓冲时直接返回，应输出静音或分块渲染。
   - 输入重复：UIKit `pressesBegan` 与 `GCKeyboard` 同时上报按键；`GCMouse` 与 UIKit 指针事件同时上报鼠标；指针右键松开时 `buttonMask` 已清空，被当成左键松开。
   - `stopAll()` 没有等待游戏线程结束就调用 `ra2_hal_shutdown()`。
   - 桥接默认 `127.0.0.1:18080` 在真机上不对，且 token 存在 `UserDefaults`。
3. **生命周期**：AOT 入口目前是 `runtime/loader.c` 的 `main()`，它会自己调用 `ra2_hal_init()`/`ra2_hal_shutdown()` 并启动 SDL2，不能直接作为库入口给 Apple 壳调用。
4. 原生 arm64 下 runner 偏卡、日志较多，release 构建与性能分析归 `ra2-aot`。

---

## 5. 下一步 / Next steps

### (a) Apple 通用 App（已暂停，恢复时按此推进）

- 一个 XcodeGen 多平台 target（`supportedDestinations: [iOS, macOS]`），macOS 14 / iOS 17；先验证 macOS arm64（用户有 M5 Mac），再做 iPadOS / iOS。
- AOT 静态库打成 XCFramework，切片 `ios-arm64`、`ios-arm64-simulator`、`macos-arm64`（`macos-x86_64` 可选）。内容：HAL、`runtime/*.c`（不含 `loader.c` 的 `main` 与 `lifted_stub.c`）、`ra2_bridge_client.c`、`lifted/shard_*.c` + `dispatch_table.c`、SoftFloat 3e。产物放 gitignore 目录（如 `ipad/app/build-apple/`）。
- 移植注意：`win32_shim.c` 用到 glibc 的 `strcasestr`、`FNM_CASEFOLD`、`MSG_DONTWAIT`，Darwin 没有，需要兼容层；`loader.c` 的 4 GB 映射用了 `MAP_ANONYMOUS | MAP_NORESERVE`，Apple 上需改为 `MAP_ANON`。
- Metal 与 CoreAudio 三平台共用，只在 `NSView`/`UIView`、`AVAudioSession`（仅 iOS/iPadOS）处分支。
- 自适应内部分辨率：按设备屏幕比例选 `RA2MD.INI` 的 `ScreenWidth`/`ScreenHeight`（高度约 768–1080，宽度取偶数），Metal 等比缩放到设备像素；Mac 窗口可自由缩放。
- iPhone 只做显示，配外接键盘鼠标（`GCKeyboard`/`GCMouse`），不做触控 UI；iPad 和 Mac 用原生键鼠，iPad 另加基础触控（HAL 现有手势状态机）。每个平台只选一个输入来源，避免重复事件。
- Swift 壳修复：音频会话类别与错误处理、重复输入事件、`stopAll` 中 join 游戏线程。
- 资源：iOS/iPadOS 放 app 容器 `Documents/HTRA2Game`（`UIFileSharingEnabled`、`LSSupportsOpeningDocumentsInPlace`）；macOS 用 Application Support 或 `NSOpenPanel` 选择目录并保存 security-scoped bookmark。
- 桥接 host/port 可配置；token 存 Keychain，不存 `UserDefaults`。
- Mac 上的构建顺序：`tools/setup_softfloat.sh` → 生成 lifted 分片 → 构建 XCFramework → `xcodegen generate` → 打开工程构建 macOS target。

### (b) 建议的库入口（需 `ra2-aot` 确认）

```c
typedef struct ra2_aot_config {
    uint32_t    struct_size;    /* sizeof(ra2_aot_config_t) */
    const char *game_dir;       /* HTRA2Game 绝对路径 */
    const char *baked_dir;      /* gamemd_baked.bin / htesport_baked.bin 所在目录 */
    const char *command_line;   /* 例如 "gamemd-spawn.exe -SPAWN"，NULL 用默认 */
    uint32_t    video_width;    /* 宿主选定的内部分辨率，0 表示保持 HAL 当前模式 */
    uint32_t    video_height;
    int         trace_iat;
} ra2_aot_config_t;

int ra2_aot_run(const ra2_aot_config_t *cfg);
```

约定：宿主已调用 `ra2_hal_init()`，`ra2_aot_run` 不再初始化或关闭 HAL，也不启动 SDL2；在调用线程（栈 ≥ 8 MB）上运行一局，游戏退出或宿主调用 `ra2_input_post_quit()` 后返回；返回前释放 guest arena，便于下一局再次调用。

### (c) 声音循环

见第 4 节第 1 条。HAL 侧无需修改；由 `ra2-aot` 实现协作式 guest 线程，让流式缓冲的填充线程真正运行。
