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
| 库入口草案 | `runtime/ra2_aot.h`，注释为“接口草案，待 ra2-aot 确认”。实现 `ra2_aot.c` 归 `ra2-aot`，仓库里还没有。正式实现 `ra2_aot.c` 已在 `main` `028a487`。壳改为直接调用 `ra2_aot_run` 和 `ra2_aot_request_stop`，弱符号占位已去掉；`build_xcframework.sh` 同时编译 `ra2_aot.c` 和 `ra2_fs.c`。Swift 仍未在 Xcode 中编译。 |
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
- `RA2_SOFTFLOAT_SRC` 默认使用共享 Linux 构建机（box）上的 `/workspace/ra2-build/softfloat-3e`；不存在时使用 `ra2-ipad/third_party/softfloat-3e`。只打包源码和构建模板。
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

## 7. 收工交接（2026-12-29，UTC+8）

以下命令均在仓库根目录执行。标为 **共享 Linux 构建机（box）** 的路径只在那台共享机器上有效。本文不记录任何凭据。收工后继续工作只推送 `wip/ios`，不要直接推送 `main`；提交信息带 `[skip ci]`。共享 Linux 构建机（box）上编译使用 `-j2`。

### 7.1 已完成并验证

下面的回归测试验证的是 Linux 上的 HAL、前端和上下文切换；Swift 壳及 Apple 实际构建的未验证部分见 7.2。

可复跑的验证命令（在仓库根目录执行；路径涉及 `/workspace` 的是共享 Linux 构建机（box））：

```bash
# HAL
make -j2 -C ra2-ipad/ipad test
make -j2 -C ra2-ipad/ipad cross-test
# 两者均输出：ALL 7 HAL TESTS PASSED

# Linux SDL2 前端
make -j2 -C ra2-ipad/ipad/linux_frontend test
make -j2 -C ra2-ipad/ipad/linux_frontend cross-test
# 两者均输出：[PASS] test_sdl2_frontend

# 上下文切换：x86_64 ucontext 与 aarch64 汇编
make -j2 -C ra2-ipad/runtime ctx-test
make -j2 -C ra2-ipad/runtime ctx-test-aarch64
# 两者均输出：ALL CTX TESTS PASSED coroutines=3 rounds=6 checks=27

# 打包与构建脚本
bash -n ra2-ipad/ipad/scripts/pack_for_mac.sh
bash -n ra2-ipad/ipad/scripts/build_xcframework.sh
shellcheck ra2-ipad/ipad/scripts/pack_for_mac.sh ra2-ipad/ipad/scripts/build_xcframework.sh
```

| 提交 | 内容 | 验证 |
|---|---|---|
| `7c03079` | Swift 壳：音频会话、启动错误上报、音频回调分块、去除重复输入、右键松开、`stopAll()` 等待游戏线程、桥接设置、Keychain；新增 `ra2_aot.h` 草案。 | 用上面的 HAL `test` / `cross-test`、linux_frontend `test` / `cross-test` 做回归。Swift 本身未编译，见 7.2。 |
| `2493f93` | 新增 `ra2_darwin_compat.h` 和 `ra2_ctx_aarch64.S`。 | 用上面的 HAL 与 linux_frontend 四条命令回归；汇编可用 `make -j2 -C ra2-ipad/runtime ctx-test-aarch64` 复测。 |
| `b9f2701` | 新增同一份上下文切换测试及两个 make 目标。 | `make -j2 -C ra2-ipad/runtime ctx-test`；`make -j2 -C ra2-ipad/runtime ctx-test-aarch64`。 |
| `7e517c3` | 新增 XCFramework 构建脚本，接入 `project.yml`，开启 iPad 文件共享。 | `bash -n ra2-ipad/ipad/scripts/build_xcframework.sh`；用 stub `xcrun` 模拟构建通过，见 7.2。 |
| `0d4b2a7` | 更新本文，记录 Swift 壳、Darwin 上下文切换和 XCFramework。 | `git show --check 0d4b2a7`；`make -j2 -C ra2-ipad/runtime ctx-test` 和 `ctx-test-aarch64`。 |
| `4fcba5f` | 新增 `pack_for_mac.sh`；XCFramework 脚本支持三个输入目录变量；SoftFloat 各切片独立构建；用 `lipo` / `vtool` 校验架构和平台。 | `shellcheck ra2-ipad/ipad/scripts/*.sh`；用 stub `xcrun` 跑 `build_xcframework.sh`；真实打包结果见下。 |
| `c3edcfe` | 资产改为从 `Documents/RA2/` 导入，`user_dir` 改为 `Library/Application Support/RA2/` 并排除备份；新增资产校验界面和 `RA2_ASSETS_IN_BUNDLE` 开发配置。 | 解析 `ra2-ipad/ipad/app/project.yml`，核对 11 个必需文件与资产清单一致，并模拟运行开发配置的资源复制脚本；随后跑上面六条回归测试。Swift 未编译。 |
| `62bb28a` | 文档记录 Mac 打包、资产放置，并更新负责人名称。 | `git show --check 62bb28a`；上面六条回归测试。 |
| `e040df0` | 更新 `docs/PROGRESS_ra2.md` 中的负责人名称。 | `git show --check e040df0`；`git grep -n 'ra2-lobby' -- docs/PROGRESS_ra2.md`。 |
| `2108a89` | 支持两个架构共用 `lifted/` 顶层 C 源码的实际布局。 | `shellcheck ra2-ipad/ipad/scripts/*.sh`；真实分片打包与语法抽查见下。 |
| `dd542da`、`fb9b73d` | 他人后续提交：记录共享 Linux 构建机（box）上的 SoftFloat 副本，并把 `pack_for_mac.sh` 的默认 SoftFloat 路径改为该副本。 | 查看 `ra2-ipad/ipad/scripts/pack_for_mac.sh` 的默认值；下面的真实打包结果产生于这两个提交之前，当时显式设置了 `RA2_SOFTFLOAT_SRC`。 |

真实分片打包（共享 Linux 构建机（box），提交 `2108a89` 对应的脚本）：

```bash
ra2-ipad/ipad/scripts/pack_for_mac.sh
cd /workspace/ra2-build/mac-bundle   # 共享 Linux 构建机（box）
sha256sum -c ra2-mac-bundle.tar.sha256
mkdir -p /tmp/ra2-mac-check && tar -xf ra2-mac-bundle.tar -C /tmp/ra2-mac-check
(cd /tmp/ra2-mac-check/ra2-mac-bundle && sha256sum -c SHA256SUMS)
```

- 产物为共享 Linux 构建机（box）上的 `/workspace/ra2-build/mac-bundle/ra2-mac-bundle.tar`，278,947,840 字节（约 266 MiB），567 个普通文件。
- 最新打包（2026-12-29，含新生成的 80 个 `shard_*.c` + `dispatch_table.c`、`baked`、`softfloat-3e`，共 566 个普通文件，266 MiB）：SHA-256 `e8256788464420a27acc6f281987e34cbe1f8bc3b6965ad83b83c6120fbea763`，解包后 `SHA256SUMS` 全部通过。重新打包后 tar 或时间戳可能变化，校验值以当时生成的 `.sha256` 为准。
- 包含 81 个 lifted 文件：80 个 `shard_*.c` 和 `dispatch_table.c`。两个 iOS 切片的 stub 构建都处理了这 81 个文件。
- **注意：以上 mac-bundle 是基本块去重之前的旧 80 分片版本，已过时。** 当前 `lift_c.py` 产出 64 分片去重版（C 源码 76.6 MiB，见 HANDOFF.md 1.1）；去重后未重新打 mac-bundle。iPad 构建现在走 GitHub Actions `mode=full`（CI 内现场 bake + lift），见第 8 节。
- 用 Apple 切片相同的宏和 include 路径，以 2 个并行任务执行 `aarch64-linux-gnu-gcc -std=c11 -O2 -DRA2_CTX_ASM -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -I ra2-ipad/runtime -I ra2-ipad/ipad -I /tmp/ra2-mac-check/ra2-mac-bundle/softfloat-3e/source/include -Wno-unused-label -Wno-unused-variable -fsyntax-only <分片.c>`，抽查 27 个文件（含全部 8 个最大的 `shard_imm_*.c` 和 `dispatch_table.c`）全部通过。没有做全量编译。

### 7.2 已完成但未验证

- **Swift 壳的所有改动都从未在 Xcode 中编译过**，包括：音频会话、去重输入、`stopAll()` 等待游戏线程、Keychain、桥接使用 `user_dir` 的路径、资产校验界面，以及 `Debug-BundledAssets` / `RA2_ASSETS_IN_BUNDLE` 配置。
- **`build_xcframework.sh` 只用 stub `xcrun` 模拟过**，没有在 Mac 上生成过真实的 XCFramework。
- **`ra2_ctx_aarch64.S` 只在 Linux aarch64 + qemu-aarch64 上测试过**，没有在 Apple arm64 模拟器或真机上运行过。

### 7.3 未完成（按优先级）

1. **接入正式的 `ra2_aot_run`（代码已改，Swift 未编译）。** 壳的默认入口直接调用 `ra2_aot_run`，`stopAll()` 直接调用 `ra2_aot_request_stop`，弱符号探测和库缺失时的占位循环已去掉。`build_xcframework.sh` 会编译 `ra2_aot.c` 和 `ra2_fs.c`，缺文件时失败。原先的待办： 等 `ra2-aot` 的正式版（`wip/aot` 上 `a03ccc8..58a0a2d` 一带）合入 `main` 后，拉取并比对 `ra2-ipad/runtime/ra2_aot.h`。把 `RA2EngineController.swift` 中的 `AOTEntryPoint` 接到真实入口，更新停止请求的调用，去掉 `RA2AOTShim.c`、桥接头文件中不再需要的弱符号占位，确认 `build_xcframework.sh` 编译了真实的入口源码。
2. **在 Mac 上首次完整构建。** 按第 3 节校验并解包 `ra2-mac-bundle.tar`，设置 `RA2_LIFTED_DIR`、`RA2_BAKED_DIR`、`RA2_SOFTFLOAT_SRC`，运行 `ra2-ipad/ipad/scripts/build_xcframework.sh`。然后在 `ra2-ipad/ipad/app` 运行 `xcodegen generate`，用 Xcode 编译：**先 iOS 模拟器，再 iPad 真机**。修复 7.2 中可能暴露的 Swift 和链接问题。
3. **teardown（runtime 已合入 `0bd1b50`，待 iPad 真机验收）。** `ra2-aot` 的多局 teardown（`a3f1638`）已合入 `main`；Linux 侧已用 stub `xcrun` 实编验证两个 Apple 切片链接 `RA2AOTShim.c` 并连续调用两次 `ra2_shell_aot_run` 通过。待 Mac 编译后在 iPad 上验收“回大厅再开一局”：第二局能进入战场，内存不持续增长。
4. **真机联调。** 依次检查触控映射、Metal 呈现、音频延迟，以及桥接连接真实大厅（与 `ra2-lobby` 配合），确认 `spawn.ini` 写入和 `stats.dmp` 读取都使用 `user_dir`。
5. **4 GB guest arena（已加权限配置，待真机验证）。** 已新增 `ra2-ipad/ipad/app/RA2iPad.entitlements`（启用 `com.apple.developer.kernel.extended-virtual-addressing`）并在 `project.yml` 中配置 `CODE_SIGN_ENTITLEMENTS: RA2iPad.entitlements`；同时在 `Info.plist` 补齐 `NSLocalNetworkUsageDescription`、`UILaunchScreen` 和 `UIApplicationSupportsIndirectInputEvents`。在 Mac 上给真机签名时，需确保 Apple Developer 账号与对应 Provisioning Profile 勾选 **Extended Virtual Addressing** 能力（iOS 模拟器不受此签名限制；若临时用免费 Personal Team 签名无法附带该能力，可在 Xcode 的 Signing & Capabilities 中先移除该项以测试真机无权限时是否仍能 `mmap` 4 GB）。尚未在真机上验证映射是否成功。

### 7.4 已知问题和坑

- `ra2_aot_run` 运行期间，宿主不能调用 `ra2_video_set_present_callback`；`ra2_aot_run` 返回时会把回调恢复成旧值。iPad 壳用 `ra2_video_acquire_frame` 拉取帧，因此不受影响。
- ~~v1 每个进程只能成功 `run` 一次~~：已解除。`ra2-aot` 移除了单次运行锁 `g_has_run` 并补全多局 teardown，同一进程可连续多局（5 局验证，第 2–5 局 live heap 恒定，见 HANDOFF.md 1.1）。iPad 真机上的“回大厅再开一局”仍待验收。
- 共享 Linux 构建机（box）上，`/workspace/ra2-build/lifted/aarch64/` 只有 `.o` / `.a`；C 源码在 `/workspace/ra2-build/lifted/` 顶层，由两个架构共享。`pack_for_mac.sh` 和 `build_xcframework.sh` 已经处理了这个布局。
- SoftFloat 共享路径是共享 Linux 构建机（box）上的 `/workspace/ra2-build/softfloat-3e`。Mac 上要把 `RA2_SOFTFLOAT_SRC` 设为解包后的 `ra2-mac-bundle/softfloat-3e`，**路径不能带空格**。
- 共享 Linux 构建机（box）上没有 clang / Apple SDK；语法检查只能使用 `aarch64-linux-gnu-gcc -fsyntax-only`。
- 共享 Linux 构建机（box）没有 aarch64 binfmt，运行 aarch64 程序必须用 `qemu-aarch64 -L /usr/aarch64-linux-gnu <程序>`。
- 游戏派生数据（baked、lifted、mac-bundle 传输包）以及游戏资产都不能入库，只能放在仓库外。
---

## 8. 真机侧载、资产导入与大厅联调（GitHub Actions 产物）

本节面向直接从 GitHub Actions 下载未签名 `.ipa` 进行真机侧载联调的流程（不依赖本地 Mac 编译）。

### 8.1 从 GitHub Actions 获取 `RA2iPad-unsigned.ipa`

1. 在仓库 Actions 页面打开 **Build iPadOS App (RA2iPad)**（`.github/workflows/ios-build.yml`），选择一次成功的 `mode=full` 运行记录（建议 `runner=macos-15-intel`）。
2. 下载对应 Artifact：
   - `RA2iPad-unsigned-full`（`mode=full`）：链接完整 lifted AOT 产物的未签名 `RA2iPad-unsigned.ipa`，用于真机实战运行。
   - `RA2iPad-unsigned-stub`（`mode=stub`）：仅链接 `lifted_stub.c` 的未签名 `.ipa`，仅用于验证壳工程编译、签名与 UI 冒烟，不能开局。
3. 解压 Artifact 得到 `RA2iPad-unsigned.ipa`（内含 `Payload/RA2iPad.app`）。

### 8.2 重签与侧载（注意 `extended-virtual-addressing` 权限限制）

`RA2iPad-unsigned.ipa` 为未签名包（`CODE_SIGNING_ALLOWED=NO`），安装到非越狱 iPad 前需使用个人或团队证书重签：

- **常见侧载方式**：
  - **Sideloadly / AltStore / SideStore**（Windows / macOS / iPad 本地重签安装）。
  - **Xcode / `ios-app-signer` / `codesign`**（有 Mac 与 Apple Developer 证书时手动重签并安装）。
  - **TrollStore**（若设备系统版本支持永久免签安装，可直接保留原始 `entitlements`）。
- **重要：`com.apple.developer.kernel.extended-virtual-addressing` 与免费 Apple ID 限制**：
  - AOT 运行时需要为 32 位 guest 保留 **4 GB 虚拟地址空间**，因此工程在 `ra2-ipad/ipad/app/RA2iPad.entitlements` 中声明了 `com.apple.developer.kernel.extended-virtual-addressing = true`。
  - **免费 Apple ID（Personal Team / 7 天签名）的描述文件不支持该 entitlement**；AltStore / SideStore / Sideloadly 等工具在用免费账号重签时通常会剥离该权限，导致 App 虽能启动但真机开局映射 4 GB guest arena 时可能失败。
  - 真机完整运行建议优先使用 **付费 Apple Developer 账号**（在 App ID 中勾选 *Extended Virtual Addressing* 能力并生成对应 Provisioning Profile），或在支持保留自定义 entitlement 的安装环境（如 TrollStore / 企业签名）下安装。

### 8.3 游戏资产放入 iPad `Documents/RA2/` 目录

首次启动后，App 会自动创建 `Documents/RA2/`（只读资产目录）和 `Library/Application Support/RA2/`（可写用户目录，已排除 iCloud 备份）。

通过 iPadOS **“文件”App → 我的 iPad → RA2 iPad → RA2**（或连接电脑通过 Finder / iTunes 文件共享进入 `RA2 iPad` 的 `RA2/` 文件夹），将以下文件**直接平铺**放入 `Documents/RA2/`：

```text
Documents/RA2/
├── ra2.mix                  # 11 个必选游戏资产（文件名不区分大小写）
├── ra2md.mix
├── language.mix
├── langmd.mix
├── multi.mix
├── multimd.mix
├── expandSPAWN06.mix
├── ares.mix
├── game.fnt
├── spawner2.xdp
├── RA2MD.ini                # 建议先经 pack_ipad_assets.py 脱敏
├── gamemd_baked.bin         # baked 镜像（与构建所用版本一致）
├── htesport_baked.bin       # baked 镜像
├── manifest.json            # baked 清单（启动时校验大小与 SHA-256）
└── Taunts/                  # 可选：嘲讽语音等附加资产
```

- 也可先在构建机运行 `python3 ra2-ipad/tools/pack_ipad_assets.py` 生成精简游戏资产，再连同 `gamemd_baked.bin`、`htesport_baked.bin`、`manifest.json` 一起拷入 `Documents/RA2/`。
- 放入完毕后回到 App 点 **“重新检查”**（或切回前台自动触发校验）；缺失或 SHA-256 不匹配的文件会逐条列在界面上，全部通过前不会开始轮询大厅。

### 8.4 大厅 Bridge 配置与联调步骤

1. 在游戏画面左侧 HUD 点击 **`Bridge`** 打开配置表单：
   - **Host**：仅填写主机名或 IP（如 `192.168.1.10` 或 Tailscale / 隧道主机名），**不要带 `http://`/`https://`、路径、空格或 `:port`**。当前协议为**明文 HTTP**，仅建议在受信任局域网或加密隧道（Tailscale / WireGuard / SSH 端口转发）中使用。
   - **Port**：宿主机发布的大厅端口，默认部署为 **`6080`**（nginx 同时提供 noVNC 和 `/api/*`，见 `IPAD_LAN_CHECKLIST.md`）。App 初始值 `18080` 只是占位，**必须改**。范围 `1–65535`。
   - **Token**：可选 Bearer Token，保存后写入 iOS **Keychain**（不落盘到 `UserDefaults`）。
2. 点 **Save** 后，若资产校验已通过，状态栏会切换为 `Polling Bridge: Waiting for match on <host>:<port>`，持续长轮询 `GET /api/launch`。
3. 大厅下发对局后，客户端自动把 `spawn.ini`、`mp.dat`、`spawner.xdp` 写入 `Library/Application Support/RA2/` 并启动 `ra2_aot_run()`。
4. 对局结束（包括 `stopAll()` / App 终止或拒绝重入开局）时，客户端会自动调用 `POST /api/done/<job_id>` 上报 `rc` 与 `stats.dmp`：
   - 返回 `0`（含 `stats.dmp`）与 `-2`（无 `stats.dmp` 但服务端已 HTTP 200 收到）均视为上报成功。
   - 网络瞬断（`-1`）会自动按 `1s / 2s / 4s` 退避重试 3 次，避免云端大厅卡死等待 `job_id`。

## 9. 真机验收交接（2026-12-29 23:xx，UTC+8）

> 本节优先于第 7 节中已过时的状态描述。

### 9.1 真机现状（iPad 9 / A13 / 3 GB，iPadOS 16.1.1，TrollStore）

- 1P 测试图、skirmish（`ra2-ipad/fixtures/skirmish/`，见 lobby 的 `wip/net@31b86c0`）都能进局、渲染、结算；触摸能选中单位和下命令，攻击准星正常。
- GameSpeed=0 在单人局里不限帧，真机上跑得比正常还快，所以"慢一半"已经不成立；默认速度的标定由 lobby 负责。
- **灰熊坦克（105mm 炮弹类武器）敌我双方都不开炮**，光棱和大兵正常；Wine 下灰熊能开炮（lobby `/tmp/solo/ff2/`）。问题在 AOT 这一侧，由 aot 负责，进度见 `docs/ra2-aot.md`。
- 鼠标：2248 这局日志里没有任何鼠标事件进到 HAL（没有右键，MOUSEMOVE 的数量也只跟触摸拖动相当）。Donald 看到的是固定的灰色大圆圈，辅助触控没开。CI 52546614129 加了指针锁定、GCMouse 和 `[ptr]` 诊断，**等真机验证**。
- 触摸点右上角的 Options 没反应：整局日志里没有任何 y<110（游戏坐标）的输入，推测是被 iPadOS 顶边的系统手势吃掉了。52546614129 加了 `preferredScreenEdgesDeferringSystemGestures=.all`，**等真机验证**。

### 9.2 日志字段（Files App → RA2iPad → `Documents/`）

- `ra2_host.log`（宿主）和 `ra2_runtime.log`（stderr，即运行时 `RA2_LOG` 的输出），上一次会话分别保留为 `*.prev.log`。`RA2_LOG` 默认是 `stats,video,file,thread,input`。
- 心跳：前 2 分钟每 2 s 一次，之后每 10 s 一次。示例：`beat game_frame=N logic_fps=X ft[n avg p50 p99 max ms] aot_presented nonblack metal_draws uploads skips video fmt footprint resident avail`。
  - `ft[...]` 是 DDraw present 的**间隔**（Flip 或 Blt 到 primary），一个逻辑帧里会有好几次，**不是逻辑帧**。
  - `game_frame` 是用 `ra2_aot_peek_u32(0xA8ED84)` 读到的 guest `Unsorted::CurrentFrame`（YR 1.001 布局，在 exe 里被引用 1018 次）；`logic_fps` 是两次心跳之间的帧数差除以时间差。
- 对局结束时两份日志都会写：`match frame time: …`（present 间隔）、`match logic frames: last_game_frame=… avg logic_fps=…`（墙钟时间包含加载）、`ra2_aot_run returned rc [NAME] after … s`。
- `[ptr]`（host log）：`touch.<direct|indirectPointer>.<phase>`、`hover.stateN`、`scroll.stateN`、`gcmouse.move` / `gcmouse.buttonN`、`pointer lock changed: locked=`、`viewDidAppear pointer locked=`。每类前 40 条全记，之后每 200 条记一条。
- `[input]`（runtime log，aot 的 `d8907fc`）：PeekMessageA/GetMessageA 中的鼠标和键盘消息；DispatchMessageA 时打印 `wndproc=`，为 0 表示消息没送到 guest；GetCursorPos 每 120 次采样一次。
- 2248 这局的 max 1907 ms 出现在对局结束之后（写 stats.dmp → 重新打开 RA2MD/RA2.MIX，解 mix 头），局中窗口的 max ≤ 20.5 ms。

### 9.3 输入现状

- 触摸：单指轻点是左键（点下时先发 MOUSEMOVE），单指拖动是框选，长按 450 ms；双指轻点是右键。双指缩放和平移默认关（`RA2_TWO_FINGER_NONE`），1:1 按钮已删。光标初始在屏幕中心，直到第一次输入或 SetCursorPos。
- **fd63704（下一包，未出包）**：双指按住拖动 = 右键拖动（在起点中点按下，跟随两指中点移动，最后一根手指抬起时松开）；App 失去活动时松开所有按住的按键。单测 3b 已在 23:1x 通过（`make test` 和 `cross-test` 都是 ALL 8 HAL TESTS PASSED，HEAD 为 fd63704 之后）。
- 鼠标：根 VC 设了 `prefersPointerLocked`。锁定后从 GCMouse 读相对位移、左/右/中键和滚轮，叠加到限制在屏幕内的虚拟光标上；没锁定时走 UIKit 的悬停和 indirectPointer 路径，并用 `UIPointerInteraction` 隐藏系统指针。悬停和滚轮识别器都设了 `cancelsTouchesInView=false`。
- 固定横屏：Info.plist 的 `UISupportedInterfaceOrientations` 和 `~ipad` 都只留 LandscapeLeft/Right，`UIRequiresFullScreen=YES`，根 VC 和 AppDelegate 都返回 `.landscape`。

### 9.4 待真机验证

1. `[ptr] … locked=true`，GCMouse 移动的方向正确，左右键能点进游戏，系统指针不再显示，鼠标移到屏幕上下边缘不会拉出系统面板。
2. 触摸右上角 Options 时，`[ptr] touch.direct.began` 的坐标是否在右上角，游戏有没有响应。
3. `logic_fps` 的数值（GameSpeed=1 对应 45？以 lobby 的标定为准）。
4. 灰熊修复包出来以后，复测开炮（aot）。
5. fd63704 的双指右键拖动滚屏（下一包）。

### 9.5 CI（`.github/workflows/ios-build.yml`）

- 触发：`gh workflow run ios-build.yml --ref wip/ios -f mode=full -f runner=macos-15-intel`。
- runner 默认是 `macos-15-intel`，`macos-14` 这个标签会被拒（run 52528449421 直接被取消）。Intel runner 编 lifted shard 比较慢，缓存命中时整个 run 约 20–30 分钟。
- 缓存：`actions/cache` 只存 `${runner.temp}/baked` 和 `${runner.temp}/lifted`（lifted 的 **C 源码**）。key 是 `ra2-lifted-v2-<16 hex>`，由 exe/dll 的 md5、capstone 版本和 6 个工具脚本的哈希算出来。`libra2_lifted` 每次都在 `build_xcframework.sh` 里用当前仓库的头文件（包括 `cpu_state.h`）重新编译，所以只改运行时头文件不需要让缓存失效。
- 缓存没命中时用 draft release 里的 lifted 种子：asset 965069143，`ra2-lifted-08caebf.tar.zst`，sha256 `9bc2cafe…`。游戏缓存是 asset 964874391。
- lifted shard 编译时加了 `-Wno-parentheses-equality`（`build_xcframework.sh`）。
- **CI 前的本地检查**：box 上没有 Apple clang 和 swiftc。C 文件（Bridge shim、桥接头、HAL）用 `gcc -fsyntax-only -std=c11 -Wall -Wextra -Werror`，`os/proc.h` 和 `mach/mach.h` 用桩代替（见 `/tmp/applestub`，可以重建：`os_proc_available_memory`、`task_info`/`TASK_VM_INFO`/`task_vm_info_data_t`）。Swift 只能靠 CI 编译。
- Bridge 共享类型放在 `ipad/app/Sources/Bridge/RA2ShellDiag.h`，shim 和桥接头都 include 它。**不要**把 C 文件要用的类型只定义在桥接头里（run 52532365985 就是这么失败的）。
- 出包前的核对：exe md5 `4ba642ae693d31be6055ab599c9efd43`、baked sha256、entitlements、IPA sha256，然后把 IPA 放进 `donald-pack/ipa`，更新 sha256 文件。

### 9.6 本轮提交（`wip/ios`，相对 main `08caebf`）

`fd131cf` `a9b6fda` `f952638` `1a9d6ef`(SIMD) `560eea3`(CI 拆步与缓存) `0d15656`(lift key、capstone pin、种子) `19a8197` `ffa663b` `1084827`(macos-15-intel) `7e3c847` `887471f`(宿主日志) `eb9d2d4`(input 日志，即 aot 的 d8907fc) `28b4a6e`(诊断编译修复、帧时间、光标居中、双指缩放默认关) `06fe4e1`(固定横屏) `5c68115`(step1 内联，即 aot 的 61d4e82) `5ed7458`(peek，即 aot 的 27d2db7) `acd580c`(隐藏指针、[ptr]、logic_fps) `a083a7e`(边缘手势、指针锁定、GCMouse) `fd63704`(双指右键拖动，下一包)，再加本次文档提交。
