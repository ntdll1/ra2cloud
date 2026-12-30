# HAL 与 iPadOS 宿主参考（ra2-hal）

范围：C11 HAL（`ra2-ipad/ipad/ra2_hal*.[ch]`：视频、音频混音、输入、单调时钟）、Linux SDL2 前端（`ipad/linux_frontend/`）、iPadOS 壳（`ipad/app/`，Swift / Metal / CoreAudio，XcodeGen，iPadOS 16+）、资产打包（`tools/pack_ipad_assets.py`）、iOS CI（`.github/workflows/ios-build.yml`）。runtime 核心见 [ra2-aot.md](ra2-aot.md)。

## 测试

```bash
make -C ra2-ipad/ipad clean test        # HAL 单测，x86_64
make -C ra2-ipad/ipad cross-test        # HAL 单测，aarch64 + qemu-aarch64
make -C ra2-ipad/ipad/linux_frontend test
make -C ra2-ipad/ipad/linux_frontend cross-test
make -C ra2-ipad/runtime ctx-test
make -C ra2-ipad/runtime ctx-test-aarch64
python3 ra2-ipad/tools/pack_ipad_assets.py --source /workspace/HTRA2Game --dry-run
```

- HAL 单测共 10 项，通过时输出 `ALL 10 HAL TESTS PASSED`。`ipad` 的 `test` 还包含 `bridge-check`（编译 `ra2_bridge_client.c`）。`wip/hal-fixes` 的 `43b14d6` 上 `ipad` 与 `linux_frontend` 的 `test` / `cross-test` 均全过。
- `ctx-test` 通过时输出 `ALL CTX TESTS PASSED coroutines=3 rounds=6 checks=27`。
- 上下文切换约定：SysV AMD64 入口 `rsp % 16 == 8`；AAPCS64 入口 `sp % 16 == 0`。x86_64 测试校验 rbx、rbp、r12–r15（XMM 是调用者保存，不校验）；aarch64 校验 x19–x28 和 d8–d15。
- `ra2_ctx_aarch64.S` 保存 x19–x29、lr、sp、d8–d15，不碰 x18；Darwin 符号带下划线前缀。只在 Linux aarch64 + qemu 上测过，Apple 模拟器或真机上**未验证**。

## HAL 接口速查

- 时钟：`QueryPerformanceCounter` → `ra2_hal_time_ns()`；`GetTickCount`/`timeGetTime` → `ra2_hal_time_ms()`；`Sleep` → `ra2_hal_sleep_ms()`。
- 视频：`SetDisplayMode` → `ra2_video_set_mode()`；`Lock`/`Unlock` → `ra2_video_lock()`/`ra2_video_unlock()`；`Flip`/`Blt` → `ra2_video_present()`；宿主取帧 `ra2_video_acquire_frame()`/`ra2_video_release_frame()`。
- 音频：`CreateSoundBuffer` → `ra2_audio_create_buffer()`；`Play`/`Stop`/`GetStatus` → `ra2_audio_*`；输出回调 `ra2_audio_render_frames()`。
- 输入：`PeekMessageA` → `ra2_input_peek_message()`；`GetAsyncKeyState` → `ra2_input_get_async_key_state()`；`GetCursorPos` → `ra2_input_get_cursor_pos()`；`PostQuitMessage` → `ra2_input_post_quit()`。

## 库入口与宿主

接口见 [ra2-aot.md](ra2-aot.md#库入口-runtimera2_aoth)。壳直接调用 `ra2_aot_run` 和 `ra2_aot_request_stop`。`stopAll()` 请求停止，等游戏线程结束，再停音频并 `ra2_hal_shutdown()`。

`ra2_aot_run()` 运行期间不能调用 `ra2_video_set_present_callback`。iPad 壳用 `ra2_video_acquire_frame` 取帧，不受影响。

结算上报：`reportDone` 把返回 0 和 -2（无 `stats.dmp` 但已 HTTP 200 上报）都视为成功；网络失败（-1）按 1s / 2s / 4s 重试 3 次。

## 结算页不退出（P1）

### 根因一：定时器导致消息队列无法清空

- 结算页 `0x108` 的静态控件 `0x695` 有一个定时器。该定时器触发的重绘耗时超过定时器间隔，消息队列始终清不空，游戏卡在 `0x5d4d50` → `0x610ca0` 的消息循环。
- 修复（`ff116d8`）：每次清空消息队列时，每个定时器最多触发一次。
- 单测：`test_ra2_score_dismiss`。旧代码在嵌套消息泵里会达到循环上限。

### 根因二：ShowCursor 常量桩导致死循环

- 结算页关闭后，退出路径 `fn_007b9930`（`0x7b9a33`）执行 `while (ShowCursor(FALSE) >= 0)`。原来的桩恒返回 0，导致死循环（`eip=0x7b9a37`）。
- 修复（`05c1c33`）：在 `ra2-ipad/runtime/win32_shim.c` 维护显示计数，初值为 0，`win32_init` 时清零。非零参数加一，零参数减一，返回新计数。
- `ShowCursor` 不由 `win32_dialog.c` 处理，会回落到 `win32_shim.c`。
- 单测：`test_ra2_showcursor`。

### 实测（2026-12-30，UTC+8）

| 提交 | 运行 | 结果 |
| --- | --- | --- |
| `9fc6978`（基线） | `base-run2` | 卡在结算页消息循环 |
| `3b12fc0` | `p1-run2` | 通过结算页，卡在 `ShowCursor`（gdb 确认） |
| `05c1c33` | `p1-run3` | Wine 对 x86_64，双方 exit=0，0-OOS，判 PASS；`ShowCursor` 共调用 7 次 |

`05c1c33` 只实测了一局；aarch64 **未实测**。

### P2：结算页表格缺字

- `3b12fc0`：父窗口没有 `WS_CLIPCHILDREN` 时，`InvalidateRect` 会把失效区域传到与之相交的可见子控件。
- 基线截图中，表格 4 行和右侧按钮都没有文字。修复后的截图尚未拿到，**未验证**。

### 其他可疑常量桩

以下只做了静态检查，是否会引起问题**未验证**：

- `GlobalUnlock` 恒返回 1（`win32_shim.c:1498`）。
- `GetActiveWindow` 恒返回 `0x00060001`。
- `IsWindowVisible` / `IsWindowEnabled` 对未登记窗口返回 1。
- `SelectObject` 恒返回同一个对象。

## 资产

默认构建不把游戏资产和 baked 打进 App。`Info.plist` 开启了 `UIFileSharingEnabled` 和 `LSSupportsOpeningDocumentsInPlace`。

| 字段 | 默认位置 | 用途 |
| --- | --- | --- |
| `game_dir` | `Documents/RA2/` | 用户导入的游戏资产，只读 |
| `baked_dir` | `Documents/RA2/` | `gamemd_baked.bin`、`htesport_baked.bin`、`manifest.json`，只读 |
| `user_dir` | `Library/Application Support/RA2/` | 可写：`RA2MD.INI`、`spawn.ini`、`mp.dat`、`spawner.xdp`、`stats.dmp`、存档。自动创建，排除 iCloud 备份 |

桥接领到对局后把三个文件写入 `user_dir`；上报结算时读 `user_dir/stats.dmp`。

启动时和每次开局前，壳校验 11 个必需文件：`ra2.mix`、`ra2md.mix`、`language.mix`、`langmd.mix`、`multi.mix`、`multimd.mix`、`expandSPAWN06.mix`、`ares.mix`、`game.fnt`、`spawner2.xdp`、`RA2MD.ini`（文件名不区分大小写），并按 baked `manifest.json` 校验两个镜像的大小和 SHA-256。缺失或损坏时列出问题，不启动对局，也不轮询桥接。

打包要点：必选上述 11 个文件（`RA2MD.ini` 会脱敏）；可选 `Taunts/*.wav`、`mp.dat`/`spawner.xdp`、战役地图包；排除 `.exe`/`.dll`、`spawn.ini`、`stats.dmp`。

开发用构建：把资产和 baked 放进 `ra2-ipad/ipad/app/RA2Assets/`（已 gitignore），用 `RA2iPad-BundledAssets` scheme 或 `Debug-BundledAssets` 配置（Swift 开关 `RA2_ASSETS_IN_BUNDLE`）。不要用它发布。

## 构建 iPad 工程

iPad 包现在由 GitHub Actions 构建（见下文 CI）。本地 Mac 构建：

Linux 打包（传输包含游戏派生数据，只能放仓库外）：

```bash
RA2_SOFTFLOAT_SRC=/workspace/ra2-build/softfloat-3e ra2-ipad/ipad/scripts/pack_for_mac.sh
cd /workspace/ra2-build/mac-bundle && sha256sum -c ra2-mac-bundle.tar.sha256
```

- `RA2_LIFTED_DIR` 默认 `/workspace/ra2-build/lifted`；`RA2_BAKED_DIR` 默认 `/workspace/ra2-build/baked`；`RA2_MAC_BUNDLE_DIR` 默认 `/workspace/ra2-build/mac-bundle`。

Mac 上：

```bash
shasum -a 256 -c ra2-mac-bundle.tar.sha256 && tar -xf ra2-mac-bundle.tar
cd ra2-mac-bundle && shasum -a 256 -c SHA256SUMS
export RA2_LIFTED_DIR="$PWD/lifted" RA2_BAKED_DIR="$PWD/baked" RA2_SOFTFLOAT_SRC="$PWD/softfloat-3e"
cd /path/to/ra2cloud && ra2-ipad/ipad/scripts/build_xcframework.sh
cd ra2-ipad/ipad/app && xcodegen generate
```

- `build_xcframework.sh` 为 `ios-arm64` 和 `ios-arm64-simulator` 编译 HAL、runtime（不含 `loader.c`、`lifted_stub.c`、`ra2_ctx_ucontext.c`）、SoftFloat 和 lifted，生成 `ipad/app/build-apple/RA2AOT.xcframework`。只校验 baked，不嵌入。
- 变量：`RA2_XCFRAMEWORK_OUT`、`RA2_BUILD_JOBS`（默认 2）、`RA2_IOS_DEPLOYMENT_TARGET`（默认 16.0）、`RA2_USE_LIFTED_STUB=1`（链接 stub，只验证编译）。
- `RA2_SOFTFLOAT_SRC` 路径不能带空格。
- lifted 分片编译加 `-Wno-parentheses-equality`。
- `project.yml` 链接 XCFramework，不再把 HAL / bridge 源文件编进壳。

## iOS CI（`.github/workflows/ios-build.yml`）

```bash
gh workflow run ios-build.yml --ref <分支> -f mode=full -f runner=macos-15-intel
```

输入：
- `mode`：`stub`（默认，只验证 XCFramework、Swift、Metal 编译，不能开局）或 `full`（取游戏文件、bake、lift，链接完整 lifted）。
- `runner`：默认 `macos-15-intel`。可选 `macos-14`、`macos-15`、`macos-latest`；`macos-14` 标签曾被拒（run 52528449421 被取消）。
- `game_cache_url`：可选，含 `gamemd-spawn.exe` + `HTEsport.dll` 的缓存包 URL。依次取 `inputs.game_cache_url` → `vars.RA2_GAME_CACHE_URL` → `secrets.RA2_GAME_CACHE_URL`。
- `proxy`：回退到原始下载时使用的代理。

流程（full）：
1. 计算 lift key `ra2-lifted-v2-<16 hex>`：exe/dll 的 md5、capstone 5.0.7、6 个工具脚本的 git blob 哈希。
2. `actions/cache` 恢复 `baked` 和 lifted C 源码。`libra2_lifted` 每次用当前头文件重新编译，只改运行时头文件不会使缓存失效。
3. 缓存未命中：依次尝试 `game_cache_url`、draft release 游戏缓存（asset 964874391，可由 `vars.RA2_GAME_CACHE_ASSET_ID` 覆盖）、原始下载（`game.7z` + HTEsport 安装包 + 9 个更新包）。校验 `gamemd-spawn.exe` md5 `4ba642ae693d31be6055ab599c9efd43`。
4. 尝试 lifted 种子（asset 965069143，可由 `vars.RA2_LIFTED_SEED_ASSET_ID` 覆盖），`SEED_KEY.txt` 一致才使用；否则依次运行 `discover_cfg.py`、`lift_c.py`、`lift_imm.py`、`lift_missing.py`。
5. 构建，打包前用 `codesign --force --sign - --entitlements ra2-ipad/ipad/app/RA2iPad.entitlements` 做 ad-hoc 签名，让 TrollStore 保留 `extended-virtual-addressing`。
6. 上传 artifact `RA2iPad-unsigned-full` 或 `RA2iPad-unsigned-stub`，保留 14 天。full 附带 `baked-manifest.json` 和 `baked.sha256`；baked 二进制不上传。

job 超时 180 分钟。

出包核对：exe md5、baked sha256、entitlements 含 `com.apple.developer.kernel.extended-virtual-addressing`、IPA sha256 与包内 `RA2iPad-unsigned.ipa.sha256` 一致、包内没有游戏资产或 baked。

`a6d4fd1` 的 full 构建 [52558502744](https://github.com/ntdll1/ra2cloud/actions/runs/52558502744) 成功，IPA sha256 `c633653db4f82f83703d2a5eeb230e8c09d59b15c6ee172b62caa1c79090c505`。命中 lifted/baked 缓存时 CI 不下载 exe，用 baked sha256 间接核对。

## 真机侧载

1. 下载成功的 `mode=full` artifact，解压得到 `RA2iPad-unsigned.ipa`。
2. 重签安装：Sideloadly / AltStore / SideStore，或 Xcode / `codesign`，或 TrollStore。
3. **`extended-virtual-addressing`**：运行时要为 32 位 guest 保留 4 GB 虚拟地址空间。免费 Apple ID 的描述文件不支持该 entitlement，重签时通常会被剥离，开局映射 4 GB 时可能失败。建议用付费开发者账号（App ID 勾选 Extended Virtual Addressing），或 TrollStore。经 TrollStore 安装的包在真机上已能进局；其他重签方式**未验证**。
4. 通过“文件”App → 我的 iPad → RA2 iPad → RA2，把 11 个必需文件、三个 baked 文件平铺放入 `Documents/RA2/`；`Taunts/` 可选。baked 要与构建所用版本一致。也可先用 `pack_ipad_assets.py` 生成精简资产。
5. 回到 App 点“重新检查”。
6. 点游戏画面左侧 HUD 的 `Bridge`：Host 只填 IP 或主机名，Port 填大厅端口（默认 `6080`，App 初始值 `18080` 要改），Token 存 Keychain。详见 [IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md)。

## 真机现状与待验证

设备：iPad 9 / A13 / 3 GB，iPadOS 16.1.1，TrollStore。

- 1P 测试图和 skirmish 都能进局、渲染、结算；触摸能选中单位和下命令。
- 单人局 `GameSpeed=0` 不限帧，真机上比正常快，“慢一半”不成立。
- 灰熊不开炮，见 [ra2-aot.md](ra2-aot.md#灰熊坦克不开炮未解决)。

输入：
- 触摸：单指轻点是左键（先发 MOUSEMOVE），单指拖动是框选，长按 450 ms；双指轻点是右键。双指按住拖动是右键拖动（`fd63704`）；App 失去活动时松开所有按住的键。双指缩放和平移默认关闭。
- 鼠标：根 VC 设置 `prefersPointerLocked`。锁定后从 GCMouse 读相对位移、按键和滚轮，叠加到虚拟光标；未锁定时走 UIKit 悬停路径并隐藏系统指针。
- 固定横屏，`UIRequiresFullScreen=YES`。
- 右上角 Options 触摸无反应：日志中没有 y<110 的输入，推测被 iPadOS 顶边系统手势拦截。已加 `preferredScreenEdgesDeferringSystemGestures=.all`。
- 早先一局日志中没有任何鼠标事件进入 HAL。

2026-12-30 真机反馈与 `wip/hal-fixes` 修复状态：
- 已在真机确认正常：鼠标方向、左右键点击、按住拖动框选、不触发顶/底系统手势与通知栏、Repair（`K`）按钮、键盘 `QWERKLXZFPTD` 与 `Ctrl`。
- `Sell` 按钮：原发 `X`（散开），已改为发 `L`（出售）；Swift 真机编译与手测**未验证**。
- 左侧模式按钮（`F-Atk` / `F-Move` / `RMB` / `Waypt`）：原实现仅对触摸生效，且在单次加锁调用内立即按下又松开修饰键（`Ctrl`/`Alt`/`Z`），游戏轮询按键或排空消息队列后已看不到按住状态，且 `Waypt` 无法跨多次点击保持 `Z`。现已改为 `ra2_input_set_mode` 激活期间持续按住对应修饰键、切出或 App 失活时释放；`RMB` 与修饰键模式同时作用于触摸点击/拖动和鼠标左键（锁定/未锁定）；iPad HUD 改为开关式高亮按钮。HAL 单测（x86_64/aarch64）已通过，Swift 真机**未验证**。
- `TAB` 键宿主侧焦点遍历：iPadOS 15+ `UIFocusSystem` 可能在按 `Tab` 时遍历左侧 HUD `UIButton`。已将 HUD 按钮改为不可聚焦（`RA2HUDButton.canBecomeFocused = false`）并在游戏画面拦截 `shouldUpdateFocus(in:)`；真机是否消除卡顿**未验证**（若游戏内 `TAB` 触发弹窗重试也可能导致瞬时卡顿，需 runtime 侧确认）。
- 右上角菜单按钮与 `ESC` / `TAB` / `H`：宿主与 HAL 路径均完整投递 `WM_LBUTTONDOWN`/`WM_LBUTTONUP` 及对应 `WM_KEYDOWN`/`WM_CHAR`/`WM_KEYUP`（已补 HAL 单测）。右上角菜单已有按下动画与音效说明点击已到达游戏；菜单不弹出的原因是运行时缺少 Win32 对话框，现已补上，见 [ra2-aot.md](ra2-aot.md)（游戏内**未验证**）。`H`（`0x48`）与已正常工作的字母键路径完全一致，原资产清单里本来就没有 `keyboardmd.ini`，`CenterBase` 只找己方建筑和基地车，原因仍未知。
- `RMB` 在触摸下原本就会发右键，若用户当时用触摸测试，原因未找到。
- 从领到任务到上报结束不轮询桥接，期间保存的 Bridge 配置延后生效（`3918d20`，**未验证**）。
- 宿主默认 `RA2_LOG` 设置在 `ra2-ipad/ipad/app/Sources/App/RA2HostLog.swift:42`（`stats,video,file,thread,input,diag`）。`diag` 记录对话框桩、DirectSound 生命周期和调度间隔，需要运行时提交 `344000f`；旧运行时会忽略该类别。

待真机验证（新包均未上真机）：
1. `Sell`（`L`）与 `F-Atk` / `F-Move` / `RMB` / `Waypt`（含多点路径）开关高亮与触屏/鼠标操作。
2. `TAB` 按下后宿主侧是否不再卡顿；复测右上角菜单、`ESC`、`TAB`、`H` 和结算页。
3. `logic_fps` 数值。
4. 双指按住拖动滚屏（`fd63704`）。
5. 回大厅再开一局：第二局进入战场，内存不持续增长。

## 真机日志

位置：文件 App → RA2iPad → `Documents/`。`ra2_host.log`（宿主）和 `ra2_runtime.log`（运行时 stderr，即 `RA2_LOG` 输出）；上一次会话保留为 `*.prev.log`。

- 心跳：前 2 分钟每 2 s 一次，之后每 10 s 一次。字段：`beat game_frame=N logic_fps=X ft[n avg p50 p99 max ms] aot_presented nonblack metal_draws uploads skips video fmt footprint resident avail`。
  - `ft[...]` 是 DDraw present 的间隔，一个逻辑帧内可能有多次，**不是逻辑帧**。
  - `game_frame` 来自 `ra2_aot_peek_u32(0xA8ED84)`；`logic_fps` 是两次心跳间的帧数差除以时间差。
- 对局结束时写 `match frame time: …`、`match logic frames: …`、`ra2_aot_run returned rc [NAME] after … s`。
- `[ptr]`（host log）：触摸、悬停、滚轮、`gcmouse.*`、`pointer lock changed: locked=`。每类前 40 条全记，之后每 200 条记一条。
- `[input]`（runtime log）：鼠标和键盘消息；`DispatchMessageA` 时的 `wndproc=` 为 0 表示消息没送到 guest。
- 对局结束后的长帧（写 `stats.dmp`、重新打开 mix）不代表局中卡顿。

## 坑

- Bridge 共享类型放在 `ipad/app/Sources/Bridge/RA2ShellDiag.h`，shim 和桥接头都 include 它。不要把 C 文件要用的类型只定义在桥接头里（run 52532365985 因此失败）。
- box 上没有 Apple clang 和 swiftc。C 文件可用 `gcc -fsyntax-only -std=c11 -Wall -Wextra -Werror` 检查，`os/proc.h`、`mach/mach.h` 需要桩（`os_proc_available_memory`、`task_info`/`TASK_VM_INFO`/`task_vm_info_data_t`）。Swift 只能靠 CI 编译。
- `lifted/aarch64/` 只有编译产物，C 源码在 `lifted/` 顶层；打包和构建脚本已处理。
- 游戏派生数据（baked、lifted、mac-bundle）和游戏资产不能入库。
