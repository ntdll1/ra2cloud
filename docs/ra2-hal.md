# RA2 平台抽象层（HAL）交接文档（`ra2-hal`）

> 维护者：`ra2-hal`（iPadOS 宿主与 HAL）  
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

**Linux：打包传输文件**

```bash
RA2_SOFTFLOAT_SRC=/path/to/softfloat-3e ra2-ipad/ipad/scripts/pack_for_mac.sh
cd /workspace/ra2-build/mac-bundle
sha256sum -c ra2-mac-bundle.tar.sha256
```

- `RA2_LIFTED_DIR` 默认 `/workspace/ra2-build/lifted`。打包和构建脚本优先使用 `aarch64/` 中的 C 源码。ra2-aot 当前的布局是两个架构共用顶层的同一套 C 源码，`aarch64/` 只放编译产物（`obj/`、`libra2_lifted.a`）；此时脚本改用顶层的共享 C 源码，并在 tar 中放入 `lifted/aarch64/`。只打包 C 源码和头文件，不打包 `.o` 或 `.a`。所选目录为空或缺少 `dispatch_table.c` 时脚本报错。
- `RA2_BAKED_DIR` 默认 `/workspace/ra2-build/baked`，打包 `gamemd_baked.bin`、`htesport_baked.bin` 和 `manifest.json`，并按 manifest 校验大小和 SHA-256。
- `RA2_SOFTFLOAT_SRC` 默认 `ra2-ipad/third_party/softfloat-3e`。只打包源码和构建模板。
- `RA2_MAC_BUNDLE_DIR` 默认 `/workspace/ra2-build/mac-bundle`。输出 `ra2-mac-bundle.tar` 和 `ra2-mac-bundle.tar.sha256`；tar 内的 `SHA256SUMS` 列出每个文件的校验值。
- 传输包包含游戏派生数据，只能放在仓库外，不能提交到 Git。脚本会拒绝写入本仓库或其他 Git 工作区。

**Mac：解包并构建**

把上述两个文件复制到 Mac 上仓库外的目录，例如 `$HOME/ra2-mac`：

```bash
cd "$HOME/ra2-mac"
shasum -a 256 -c ra2-mac-bundle.tar.sha256
tar -xf ra2-mac-bundle.tar
cd ra2-mac-bundle
shasum -a 256 -c SHA256SUMS

export RA2_LIFTED_DIR="$PWD/lifted"
export RA2_BAKED_DIR="$PWD/baked"
export RA2_SOFTFLOAT_SRC="$PWD/softfloat-3e"

cd /path/to/ra2cloud
ra2-ipad/ipad/scripts/build_xcframework.sh

cd ra2-ipad/ipad/app
xcodegen generate
```

然后用 Xcode 打开并构建。`RA2_XCFRAMEWORK_OUT` 可指定输出目录，`RA2_BUILD_JOBS` 可指定并行数（默认 2）。

构建脚本为 `ios-arm64` 和 `ios-arm64-simulator` 编译 HAL、runtime（不含 `loader.c`、`lifted_stub.c`、`ra2_ctx_ucontext.c`，含 `ra2_ctx_aarch64.S`；若存在则含 `ra2_aot.c`）、SoftFloat 和 aarch64 lifted，再用 `xcodebuild -create-xcframework` 生成 `ipad/app/build-apple/RA2AOT.xcframework`。脚本只校验 `RA2_BAKED_DIR`，不会把 baked 文件或游戏资产嵌入 App。显式设置了不存在的 SoftFloat 目录时直接报错，不会自动下载。

SoftFloat 每次都在各切片自己的 `<output>/<slice>/softfloat/` 中新建构建目录，只从 `Linux-x86_64-GCC` 复制 `Makefile` 和 `platform.h`，不复制宿主目标文件。`CC`、`AR`、`COMPILE_C`、`MAKELIB` 全部改为对应 SDK 的 xcrun 工具，并指定 iOS target 和 sysroot。`SPECIALIZE_TYPE=8086-SSE` 表示客机的浮点语义，不会启用 x86 指令。生成 XCFramework 前，用 `lipo -info` 和 `vtool -show-build` 检查每个静态库的架构和平台。Linux 上仍使用原来的 `tools/setup_softfloat.sh`。

### 资产放置

默认的 Debug 和 Release 构建不把游戏资产包和 baked `.bin` 打进 App。`Info.plist` 已设置 `UIFileSharingEnabled` 和 `LSSupportsOpeningDocumentsInPlace`。

| `ra2_aot_config_t` 字段 | 默认位置 | 用途 |
|---|---|---|
| `game_dir` | `Documents/RA2/` | 用户通过“文件”App 导入的游戏资产，运行时只读 |
| `baked_dir` | `Documents/RA2/` | 用户导入的 `gamemd_baked.bin`、`htesport_baked.bin`、baked `manifest.json`，只读 |
| `user_dir` | `Library/Application Support/RA2/` | 可写目录，保存 `RA2MD.INI`、`spawn.ini`、`mp.dat`、`spawner.xdp`、`stats.dmp` 和存档；启动时自动创建，并设置 `isExcludedFromBackup`，不备份到 iCloud |

ra2-aot 确认的运行时语义：读文件时先找 `user_dir`，找不到再找 `game_dir`；所有写入（CREATE_ALWAYS、OPEN_ALWAYS、以写权限打开）都落到 `user_dir`；`baked_dir` 只读。Swift 壳不会把 `game_dir` 的内容复制到 `user_dir`。桥接领取对局时，把 `spawn.ini` 以及同一请求中的 `mp.dat`、`spawner.xdp` 写入 `user_dir`；回传结算时从 `user_dir/stats.dmp` 读取。

开发用构建：把游戏资产和三个 baked 文件放进本机 `ra2-ipad/ipad/app/RA2Assets/`（Git 忽略），生成工程后选择 `RA2iPad-BundledAssets` scheme，或使用 `Debug-BundledAssets` 配置。该配置启用 Swift 编译开关 `RA2_ASSETS_IN_BUNDLE`，构建脚本把这些文件复制到 App 的 `RA2Assets/`，`game_dir` 和 `baked_dir` 都改为读取这里；`user_dir` 不变。也可以在其他配置中手动给 `SWIFT_ACTIVE_COMPILATION_CONDITIONS` 加上 `RA2_ASSETS_IN_BUNDLE`。不要用这个开发配置发布 App。

启动时以及每次启动对局前，壳校验 `pack_ipad_assets.py` 的 11 个必需文件：`ra2.mix`、`ra2md.mix`、`language.mix`、`langmd.mix`、`multi.mix`、`multimd.mix`、`expandSPAWN06.mix`、`ares.mix`、`game.fnt`、`spawner2.xdp`、`RA2MD.ini`。`RA2MD.ini` 等游戏文件按相同的 user_dir → game_dir 顺序查找。壳还检查 baked `manifest.json` 中两个镜像的文件名、大小和 SHA-256。缺少或损坏时，界面列出问题并提供“重新检查”，不会启动对局或轮询桥接；用户导入文件并返回 App 后会自动重新检查。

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

配置字段：`struct_size`、`game_dir`、`baked_dir`、`user_dir`、`command_line`、`video_width`、`video_height`、`flags`。`command_line == NULL` 时默认 `"gamemd-spawn.exe -SPAWN"`（`ra2-aot` 已确认）。`user_dir` 是可写目录，用于 RA2MD.INI、spawn.ini、stats.dmp 和存档；为 NULL 时回退到 `game_dir`。iPad 壳把 `Library/Application Support/RA2/` 作为 `user_dir`；`game_dir` 和 `baked_dir` 默认都指向只读的 `Documents/RA2/`。详见“资产放置”。

返回值：`>= 0` 为 guest 退出码；`-1` 配置错误，`-2` 已运行过，`-3` arena 失败，`-4` baked 加载失败，`-5` guest 致命错误。`ra2_aot_request_stop` 可从其他线程调用。库不初始化或关闭 HAL，也不碰 SDL2。

壳的 `stopAll()` 请求停止（有 `ra2_aot_request_stop` 时用它，否则 `ra2_input_post_quit`），等待游戏线程结束，再停音频并 `ra2_hal_shutdown()`。

## 6. 协作负责人

- `ra2-hal`：iPadOS 宿主与 HAL。
- `ra2-aot`：runtime 核心、lifted 产物与库入口。
- `ra2-lobby`：大厅、桥接服务及共享机器环境（包含原有的大厅和共享环境职责）。
