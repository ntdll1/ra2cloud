# RA2 平台抽象层（HAL）交接文档（`ra2-hal`）

> 维护者：`ra2-ios`（iPadOS 宿主与 HAL）  
> 更新时间：2026-12-29 (UTC+8)

---

## 1. 分工

- **C11 HAL**（`ra2-ipad/ipad/ra2_hal*.[ch]`）：视频、音频混音、输入/触控手势、单调时钟，供 `runtime/win32_shim.c` 调用。
- **Linux / ARM64 QEMU 前端**（`ra2-ipad/ipad/linux_frontend/`）：SDL2 窗口、音频、键鼠，供 `ra2_aot_runner` 使用。
- **精简资产打包**（`ra2-ipad/tools/pack_ipad_assets.py`、`ipad_assets_manifest.json`）。
- **iPadOS 壳工程**（`ra2-ipad/ipad/app/`）：Swift / Metal / CoreAudio / 触控，XcodeGen，目标 iPadOS 16。
- **Darwin 兼容与 aarch64 上下文切换**：`runtime/ra2_darwin_compat.h`、`runtime/ra2_ctx_aarch64.S`。Linux 后端仍是 `runtime/ra2_ctx_ucontext.c`（`ra2-aot`，`9ae2907`）。

runtime 核心（`loader.c`、`guest_threads.c`、`dispatch.c`、`win32_shim.c` 的逻辑）由 `ra2-aot` 维护。本侧只在 `loader.c`、`win32_shim.c` 各加了一行 `#include "ra2_darwin_compat.h"`，没有改逻辑，也没有改 `guest_threads.c`。

---

## 2. 当前状态

| 部分 | 状态 |
|---|---|
| C11 HAL | 完成。7 组单测在 `x86_64` 与 `qemu-aarch64` 全部通过（`-Wall -Wextra -Werror`）。 |
| Linux SDL2 前端 | 完成。`test` 与 `cross-test`（dummy 驱动）通过。 |
| 资产打包 | 完成。 |
| iPadOS 壳 | 已按已知问题修改：音频会话、启动错误、超长音频回调分块、单一输入来源、右键松开、`stopAll()` 等待游戏线程、桥接 host/port、Keychain token、`user_dir`。本机没有 Swift / Xcode，**未编译验证**。 |
| 库入口草案 | `runtime/ra2_aot.h`，注释为“接口草案，待 ra2-aot 确认”。实现 `ra2_aot.c` 归 `ra2-aot`，仓库里还没有。壳通过弱符号探测；库不存在时显示测试图案。 |
| Darwin 兼容 | `runtime/ra2_darwin_compat.h` 已加入。只能在 Linux 上用 `clang -target arm64-apple-ios16.0` 生成 Mach-O 目标文件，没有 Apple SDK，不能对照 SDK 头文件做完整编译。 |
| aarch64 上下文切换 | `runtime/ra2_ctx_aarch64.S` 按 `ra2_ctx.h` 的 `RA2_CTX_ASM` 布局实现 `ra2_ctx_init` / `ra2_ctx_switch`。AAPCS64：保存 x19–x29、lr、sp、d8–d15，不碰 x18。Darwin 符号带下划线前缀。 |
| 上下文切换测试 | `runtime/tests/test_ra2_ctx.c`。3 个协程与主上下文多轮切换；切换前后校验被调用者保存寄存器；覆盖入口参数和栈对齐。`make -C ra2-ipad/runtime ctx-test-aarch64` 与 `make -C ra2-ipad/runtime ctx-test` 均通过。 |
| XCFramework | `ipad/scripts/build_xcframework.sh` 构建 `ios-arm64` 与 `ios-arm64-simulator`。本机没有 `xcrun`，脚本在缺工具时退出 1，**未在 Mac 上实际构建**。`project.yml` 链接 `build-apple/RA2AOT.xcframework`，不再把 HAL / bridge 源文件编进壳，避免重复符号。 |

资产打包要点：必选 11 个文件（核心 `.mix`、`game.fnt`、`spawner2.xdp`、脱敏 `RA2MD.ini`）；可选 `Taunts/*.wav`、基线 `mp.dat`/`spawner.xdp`、战役地图包；排除 Windows `.exe`/`.dll`、`spawn.ini`、`stats.dmp` 等。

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

# 上下文切换：x86_64 ucontext 后端
make -C ra2-ipad/runtime ctx-test
# 上下文切换：aarch64 汇编后端，qemu-aarch64 -L /usr/aarch64-linux-gnu
make -C ra2-ipad/runtime ctx-test-aarch64

# 资产打包 dry-run（不写产物）
python3 ra2-ipad/tools/pack_ipad_assets.py --source /workspace/HTRA2Game --dry-run
```

本机没有 aarch64 binfmt，aarch64 可执行文件用 `qemu-aarch64 -L /usr/aarch64-linux-gnu` 运行。编译并行度用 `-j2`。

### Mac 上构建 iPad 工程

1. 准备 lifted 分片（本仓库不生成 lifted）。
2. `ra2-ipad/ipad/scripts/build_xcframework.sh`。可用 `RA2_LIFTED_DIR` 指定分片目录，`RA2_XCFRAMEWORK_OUT` 指定输出目录，`RA2_BUILD_JOBS` 指定并行数（默认 2）。
3. 脚本为两个 iOS 切片编译 HAL、runtime（不含 `loader.c`、`lifted_stub.c`、`ra2_ctx_ucontext.c`，含 `ra2_ctx_aarch64.S`；若存在则含 `ra2_aot.c`）、SoftFloat 和 lifted，再用 `xcodebuild -create-xcframework` 生成 `ipad/app/build-apple/RA2AOT.xcframework`。
4. SoftFloat 的 Apple 构建目录由该脚本从 `Linux-x86_64-GCC` 复制，并用 BSD `sed -i ''` 处理。不要改 Linux 的 `tools/setup_softfloat.sh`。产物 `softfloat.a` 位于 `third_party/softfloat-3e/build/<slice>/`。
5. `cd ra2-ipad/ipad/app && xcodegen generate`，再用 Xcode 构建。

`Info.plist` 已设置 `UIFileSharingEnabled` 和 `LSSupportsOpeningDocumentsInPlace`，便于把游戏资源放进 Documents。

### HAL 接口速查

- 时钟：`QueryPerformanceCounter` → `ra2_hal_time_ns()`；`GetTickCount`/`timeGetTime` → `ra2_hal_time_ms()`；`Sleep` → `ra2_hal_sleep_ms()`。
- 视频：`SetDisplayMode` → `ra2_video_set_mode()`；`Lock`/`Unlock` → `ra2_video_lock()`/`ra2_video_unlock()`；`Flip`/`Blt` → `ra2_video_present()`；宿主拉取帧用 `ra2_video_acquire_frame()`/`ra2_video_release_frame()`。
- 音频：`CreateSoundBuffer` → `ra2_audio_create_buffer()`；`Play`/`Stop`/`GetStatus` → `ra2_audio_*`；输出回调 `ra2_audio_render_frames()`。
- 输入：`PeekMessageA` → `ra2_input_peek_message()`；`GetAsyncKeyState` → `ra2_input_get_async_key_state()`；`GetCursorPos` → `ra2_input_get_cursor_pos()`；`PostQuitMessage` → `ra2_input_post_quit()`。

---

## 4. 已知限制

1. **iPadOS 壳未在 Xcode 编译。** 本机没有 Swift、Xcode、XcodeGen 和 Apple SDK。弱符号在 Linux 链接测试中可用；Darwin 静态链接和 dead stripping 下弱符号是否仍可用，尚未验证。
2. **XCFramework 未在 Mac 上跑过。** 脚本在 Linux 上因找不到 `xcrun` 退出 1。
3. **库入口尚未实现。** `ra2_aot_run` 由 `ra2-aot` 提供。v1 的 `-2`（已运行过）是临时限制。
4. **teardown 是必做项**，不是后续优化。在第一次 `ra2_aot_run` 落地之后、iPad 真机联调之前完成。验收：同一进程连续运行两局，第二局进入战场，内存不持续增长。返回前释放 guest arena。致命错误切回宿主上下文再 `longjmp` 由 `ra2-aot` 负责。
5. **x86_64 栈对齐。** SysV AMD64 在函数入口要求 `rsp % 16 == 8`（相当于由 `call` 进入）。测试按这个约定检查 ucontext 后端。AAPCS64 要求入口 `sp % 16 == 0`。
6. **x86_64 的 XMM。** SysV 中 XMM 是调用者保存寄存器，glibc `swapcontext` 不保存 xmm8–xmm15。同一份测试在 x86_64 上校验 rbx、rbp、r12–r15；在 aarch64 上校验 x19–x28 和 d8–d15。
7. 原生 arm64 下 runner 的性能与日志归 `ra2-aot`。

`win32_shim.c` 的 `CreateThread` 现在转到 `ra2_thread_create`，由 `guest_threads.c` 的协作式 guest 线程执行。旧文档里“`CreateThread` 从不真正运行线程”的说法已经过时。`strcasestr` 已不在 runtime 中出现。

---

## 5. 库入口约定

`runtime/ra2_aot.h` 是草案。宿主先 `ra2_hal_init()`，再在栈至少 8 MB 的专用线程上调用 `int ra2_aot_run(const ra2_aot_config_t *cfg)`。

配置字段：`struct_size`、`game_dir`、`baked_dir`、`user_dir`、`command_line`、`video_width`、`video_height`、`flags`。`command_line == NULL` 时默认 `"gamemd-spawn.exe -SPAWN"`（`ra2-aot` 已确认）。`user_dir` 是可写目录，用于 RA2MD.INI、spawn.ini、stats.dmp 和存档；为 NULL 时回退到 `game_dir`。壳把 Documents 或 Application Support 作为 `user_dir`，`game_dir` 指向只读资源。

返回值：`>= 0` 为 guest 退出码；`-1` 配置错误，`-2` 已运行过，`-3` arena 失败，`-4` baked 加载失败，`-5` guest 致命错误。`ra2_aot_request_stop` 可从其他线程调用。库不初始化或关闭 HAL，也不碰 SDL2。

壳的 `stopAll()` 请求停止（有 `ra2_aot_request_stop` 时用它，否则 `ra2_input_post_quit`），等待游戏线程结束，再停音频并 `ra2_hal_shutdown()`。
