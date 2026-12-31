# HAL 与 iPadOS 宿主参考（ra2-hal）

范围：C11 HAL（`aot/hal/ra2_hal*.[ch]`：视频、音频混音、输入、单调时钟）、Linux SDL2 前端（`targets/linux/`）、iPadOS 壳（`targets/ipad/app/`，Swift / Metal / CoreAudio，XcodeGen，iPadOS 16+）、资产打包（`aot/tools/pack_ipad_assets.py`）、iOS CI（`.github/workflows/ios-build.yml`）。runtime 核心见 [ra2-aot.md](ra2-aot.md)。

## 测试

```bash
make -C aot/hal clean test        # HAL 单测，x86_64
make -C aot/hal cross-test        # HAL 单测，aarch64 + qemu-aarch64
make -C targets/linux clean test
make -C targets/linux cross-test
make -C aot/runtime ctx-test ctx-test-aarch64
make -C aot/runtime lib-test lib-test-aarch64
python3 aot/tools/pack_ipad_assets.py --source /workspace/HTRA2Game --dry-run
```

- HAL 单测（截至 `main` `18930f6`）共 **19 项**，双架构通过时输出 `ALL 19 HAL TESTS PASSED`（覆盖视频转换与并发、音频混音与传输、多点触控与指针锁定单一指针源、设备模式原子代数切换、菜单宿主光标反向注册、HUD 锁定点击命中、触屏抬起停靠、`ra2_input_tap_command_key` 与逐消息 `GetKeyState` 快照同步、US AT Set-1 扫描码 `lParam` 及静止/亚像素 `WM_MOUSEMOVE` 去重）；`aot/hal` 的 `test` 还包含 `bridge-check`（编译检查 `aot/runtime/ra2_bridge_client.c`）。
- `ctx-test` / `ctx-test-aarch64` 通过时输出 `ALL CTX TESTS PASSED coroutines=3 rounds=6 checks=27`；`lib-test` / `lib-test-aarch64` 共 **21 项**无游戏资产运行时与 HAL 边界单测。
- 上下文切换约定：SysV AMD64 入口 `rsp % 16 == 8`；AAPCS64 入口 `sp % 16 == 0`。x86_64 测试校验 rbx、rbp、r12–r15（XMM 是调用者保存，不校验）；aarch64 校验 x19–x28 和 d8–d15。
- `ra2_ctx_aarch64.S` 保存 x19–x29、lr、sp、d8–d15，不碰 x18；Darwin 符号带下划线前缀。只在 Linux aarch64 + qemu 上测过，Apple 模拟器或真机上**未验证**。

## HAL 与平台宿主的边界

| 目录 | 文件 | 依赖与职责 |
| --- | --- | --- |
| `aot/hal/` | `ra2_hal.{h,c}`、`ra2_hal_{video,audio,input}.{h,c}`、`tests/test_hal.c`、`Makefile` | 平台无关 HAL，仅依赖 C11 + POSIX（`pthread`、`clock_gettime(CLOCK_MONOTONIC)`），不依赖 Apple/UIKit/Metal/SDL |
| `aot/runtime/` | `ra2_bridge_client.{h,c}` 及运行时 | 大厅 HTTP 桥接客户端只使用 POSIX socket，与 Linux、iPad 宿主解耦 |
| `targets/linux/` | `ra2_linux_sdl2.{h,c}`、`test_sdl2_frontend.c`、`Makefile` | Linux 桌面/无头 SDL2 前端，依赖 `ra2_hal.h` 和 SDL2 |
| `targets/ipad/` | `app/`、`scripts/` | iPadOS 宿主，使用 UIKit / Metal / CoreAudio / `<os/proc.h>` / `<mach/mach.h>`；XcodeGen 生成工程，`build_xcframework.sh` 与 `pack_for_mac.sh` 负责构建和打包 |

构建通过 `-I` 传入包含目录，公共代码直接包含 `ra2_hal.h`，不依赖平台宿主。修改 HAL 后运行 `aot/hal` 的 `test` 和 `cross-test`；涉及宿主接口时同时运行 `targets/linux` 和 `aot/runtime` 的双架构测试。iPad 宿主编译由 iOS CI 的 `stub` / `full` 构建验证，真机行为需单独标注。

## HAL 接口速查

- 时钟：`QueryPerformanceCounter` → `ra2_hal_time_ns()`；`GetTickCount`/`timeGetTime` → `ra2_hal_time_ms()`；`Sleep` → `ra2_hal_sleep_ms()`。
- 视频：`SetDisplayMode` → `ra2_video_set_mode()`；`Lock`/`Unlock` → `ra2_video_lock()`/`ra2_video_unlock()`；`Flip`/`Blt` → `ra2_video_present()`；宿主取帧 `ra2_video_acquire_frame()`/`ra2_video_release_frame()`。
- 音频：`CreateSoundBuffer` → `ra2_audio_create_buffer()`；`Play`/`Stop`/`GetStatus` → `ra2_audio_*`；输出回调 `ra2_audio_render_frames()`。
- 输入：`PeekMessageA` → `ra2_input_peek_message()`；`GetAsyncKeyState` → `ra2_input_get_async_key_state()`；`GetKeyState` → `ra2_input_get_key_state()`（出队期间读取对应消息的 256 键位同步快照）；`GetCursorPos`/`SetCursorPos` → `ra2_input_get_cursor_pos()`/`ra2_input_set_cursor_pos()`；`PostQuitMessage` → `ra2_input_post_quit()`；HUD 独立命令热键 `ra2_input_tap_command_key()`；输入设备模式 `ra2_input_get_last_device()`；菜单宿主光标反向注册 `ra2_input_set_cursor_state_provider()` / `ra2_input_get_host_cursor_overlay()`；触屏抬起停靠 `ra2_input_set_touch_park()` / `ra2_input_touch_park_default_for()`。

## 库入口与宿主

接口见 [ra2-aot.md](ra2-aot.md#库入口-aotruntimera2_aoth)。壳直接调用 `ra2_aot_run` 和 `ra2_aot_request_stop`。`stopAll()` 请求停止，等游戏线程结束，再停音频并 `ra2_hal_shutdown()`。

`ra2_aot_run()` 运行期间不能调用 `ra2_video_set_present_callback`。iPad 壳用 `ra2_video_acquire_frame` 取帧，不受影响。

结算上报：`reportDone` 把返回 0 和 -2（无 `stats.dmp` 但已 HTTP 200 上报）都视为成功；网络失败（-1）按 1s / 2s / 4s 重试 3 次。

## 结算页不退出（P1）

### 根因一：定时器导致消息队列无法清空

- 结算页 `0x108` 的静态控件 `0x695` 有一个定时器。该定时器触发的重绘耗时超过定时器间隔，消息队列始终清不空，游戏卡在 `0x5d4d50` → `0x610ca0` 的消息循环。
- 修复（`ff116d8`）：每次清空消息队列时，每个定时器最多触发一次。
- 单测：`test_ra2_score_dismiss`。旧代码在嵌套消息泵里会达到循环上限。

### 根因二：ShowCursor 常量桩导致死循环

- 结算页关闭后，退出路径 `fn_007b9930`（`0x7b9a33`）执行 `while (ShowCursor(FALSE) >= 0)`。原来的桩恒返回 0，导致死循环（`eip=0x7b9a37`）。
- 修复（`05c1c33`）：在 `aot/runtime/win32_shim.c` 维护显示计数，初值为 0，`win32_init` 时清零。非零参数加一，零参数减一，返回新计数。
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
- 2026-12-30 用 `05c1c33` 的 x86_64 runner 跑 p2-run2（Wine 对 x86_64，不开 `RA2_AUTO_DISMISS_SCORE`），截图里标题、表头、两行玩家数字和“繼續”按钮都显示出来了；基线 `9fc6978` 的截图里表格是空的。只跑了这一局，aarch64 和 iPad 真机还没验证。右侧 8 个槽原版本来有没有字，未验证。

右侧 8 个槽：

- `0x108` 模板里 x≥400 的控件只有 `0x694`、`0x71c` 和 `0x6d1` 三个。
- 右侧那排槽由公共侧栏背景函数 `0x72e450` 绘制（`SDBTNBKGD.SHP` / `SDBTNANM.SHP`），槽数 `[0xb0fa20]` 按布局高度算出来，跟玩家数无关。
- 结算 DlgProc `0x5c9b10` 只按玩家数 `[0xa8d580]` 填行，没人的行保留 `GUI:Blank`。
- 以上都是静态分析得出的，没有对照原版画面核对。
- 基线和修复后右侧外观不一样（深色滑轨对灰色面板），可能是入场动画 `0x6071e0` 的不同阶段，未验证。

### Win32 常量桩与状态跟踪清单

基于 `05c1c33`，路径相对于 `aot/runtime/`。guest 调用点来自 `/workspace/ra2-build/lifted/*.c`，包括直接 IAT 调用和寄存器缓存的间接调用。USER32 调用先进入 `win32_dialog.c`，未处理时才回落到 `win32_shim.c`。

**本节按 `05c1c33` 起的静态分析记录，表中未另行标注的结论均为静态推断，未验证。** 后续对话框和条目存储修复见 [ra2-dialogs.md](ra2-dialogs.md)。 “未发现”仅指本次扫描的顶层 lifted 文件，不包括跨函数包装调用或通过 GetProcAddress 的动态调用。未实现的导入会在 `win32_shim.c:3125` 停止运行，与死循环不同。

| API | 桩位置（文件:行） | 当前行为 | 正确行为 | guest 循环调用点 | 风险 | 建议改法 |
| --- | --- | --- | --- | --- | --- | --- |
| GetForegroundWindow | `win32_dialog.c`（`handle_user32_impl`） | 已实现：恒返回主窗口 `0x00060001`，与 shim 中的 `GetActiveWindow` 一致；USER32 调用先进入 dialog，在那里处理 | 返回当前前台窗口 | `fn_0077dc90`，`0x77de25`：比较前台窗口与 `[0xb73550]`（主窗口句柄）；相等时结束循环 | 已实现，单测 `test_ra2_foreground` 通过；真实对局未验证 | 保留现状 |
| GetTopWindow | `win32_dialog.c`（`handle_user32_impl`） | 已实现：`GetTopWindow(NULL)` 返回 Z 序最高的可见顶层对话框，没有对话框时返回主窗口 `0x00060001`；指定父窗口时返回其 Z 序最上面的子窗口，没有子窗口或句柄无效时返回 NULL | `GetTopWindow(NULL)` 返回 Z 序最上面的顶层窗口 | 同一循环 `fn_0077dc90`，`0x77de15`；相等时结束循环，否则继续调用 GetForegroundWindow | 已实现，单测 `test_ra2_foreground` 通过；真实对局未验证 | 保留现状 |
| WaitForMultipleObjects | `win32_shim.c:1697` | 已知内核对象会等待；任一未知句柄立即返回成功。最多检查前 64 个句柄 | 等待对象触发或超时；无效句柄返回失败 | `fn_00787770，0x787d4c`、`fn_00788b00，0x788bfd / 0x788c13`，返回 `WAIT_TIMEOUT (0x102)` 时继续等待 | 高（循环依赖该返回值；已知对象实际会等待）；静态推断，未验证 | 暂不改实现。`test_ra2_wfmo_unknown` 复现现状（未知句柄立即返回 `WAIT_OBJECT_0`），注释写明正确语义应为 `WAIT_FAILED` + `ERROR_INVALID_HANDLE` |
| OpenMutexA / CreateMutexA | `win32_shim.c`（KERNEL32 分支） | 已实现：按名称跟踪命名互斥量（`ra2_kobj_*`，别名句柄 + 引用计数）。OpenMutex 找到同名对象返回新句柄，否则返回 NULL 并设 `ERROR_FILE_NOT_FOUND`；CreateMutex 遇到同名对象返回新句柄并设 `ERROR_ALREADY_EXISTS`，否则新建并清零错误码。最后一个句柄关闭后名称消失；`win32_init` → `ra2_threads_init` 清空对象表 | 按名称查找已有互斥量；创建同名对象时报告已存在 | `fn_006bb9a0`，`0x6bbeef`：打开失败后创建；在 `0x6bbfa0`，若句柄为空跳回 `0x6bbeef` | 已实现，单测 `test_ra2_named_mutex` 通过，另有 `test_ra2_named_mutex_shared`；真实对局未验证 | 保留现状 |
| WaitForSingleObject / WaitForSingleObjectEx | `win32_shim.c:1692`<br>`win32_shim.c:982` | 并非恒立即返回：已知对象等待或超时；未知句柄立即返回成功 | 对象触发、超时或无效句柄分别返回对应结果 | `fn_007b8610，0x7b863e` 检查超时；`fn_006bb9a0，0x6bbf10` 检查失败；均在外层流程中，不是直接重试循环 | 中；静态推断，未验证 | 记录未知句柄，确认没有依赖后改为 `WAIT_FAILED` |
| GetMessageA | `win32_shim.c:2410` | 没有消息时立即返回 0，相当于 `WM_QUIT` | 没有消息时阻塞等待；`WM_QUIT` 返回 0，其他消息返回正值 | 未发现 IAT 调用点 | 中（潜在）；静态推断，未验证 | 无消息时让出线程并轮询，直到有消息或停止 |
| SendMessageA / SendDlgItemMessageA | `win32_dialog.c:1292`<br>`win32_dialog.c:1307`<br>`win32_shim.c:2334` | dialog 转发给控件；`wip/hal-dialog-r` 已为列表框和组合框实现动态条目存储；默认控件过程对仍未支持的消息返回 0 | 列表、组合框等默认控件应保存条目并返回正确数量 | SendMessageA：`fn_00596e50，0x596e86` 等 5 处删除组合框第 0 项（`0x144`），默认过程计数恒为 0，故会退出；SendDlgItemMessageA：`fn_004e5480，0x4e556e` 位于计数循环 | 中；静态推断，未验证 | 为游戏使用的默认控件实现常用消息，或继续依赖游戏自身的子类过程 |
| GetParent / GetWindow | `win32_dialog.c:999`<br>`win32_dialog.c:1004`<br>`win32_shim.c:2516`<br>`win32_shim.c:2517` | dialog 优先，按已登记窗口遍历；GetWindow 只支持部分命令；shim 常量回落不会生效（dialog 总会处理） | 返回实际父窗口或相邻窗口，遍历结束返回 0 | GetParent：`fn_00610ca0，0x610f4e`，非 0 且未到达目标时继续；GetWindow：`fn_00617250，0x6188c4`，向后找到 0 为止 | 中；静态推断，未验证 | 维护主窗口关系，补齐需要的 GetWindow 命令；清理无用回落 |
| CoRegisterClassObject | `win32_shim.c:2700` | 登记表满或参数无效时仍返回成功 | 注册失败时返回错误 HRESULT | 78 处调用；未发现由此返回值控制的循环 | 中；静态推断，未验证 | 注册失败时返回错误码，必要时复用已撤销的槽位 |
| SRW 锁 / 条件变量 | `win32_shim.c:923`<br>`win32_shim.c:930`<br>`win32_shim.c:943`<br>`win32_shim.c:947` | 获取 SRW 锁不等待；唤醒条件变量无操作；等待条件变量立即超时 | 获取锁时处理争用；条件变量等待通知或超时 | 未发现 IAT 调用点 | 中（潜在）；静态推断，未验证 | 若接入使用这些 API 的模块，基于 guest 线程调度实现 |
| GlobalLock / GlobalUnlock | `win32_shim.c:1497`<br>`win32_shim.c:1498` | GlobalLock 返回原句柄；GlobalUnlock 恒返回 1；不维护锁定计数 | 可移动内存加锁、解锁时增减计数；解锁到 0 时 GlobalUnlock 返回 0 并设置无错误 | 未发现 IAT 调用点；动态调用未分析 | 低（当前无调用；若循环解锁则为高）；静态推断，未验证 | 按句柄记录锁定计数，解锁到 0 返回 0；初始化时清零 |
| GetActiveWindow | `win32_shim.c:2307` | 恒返回主窗口 `0x00060001`；dialog 已维护 `g_active_hwnd`，但这里未使用 | 返回当前线程的活动窗口 | `fn_004ba770，0x4ba97d`，返回值作为参数传入；不在循环中 | 低；静态推断，未验证 | 在 dialog 中处理并返回 `g_active_hwnd` |
| IsWindowVisible / IsWindowEnabled | `win32_dialog.c:1196`<br>`win32_dialog.c:1201`<br>`win32_shim.c:2527` | dialog 对已登记窗口返回实际状态，对未登记窗口返回 1 | 根据窗口及父窗口状态返回；无效窗口返回 0 | 各 4 处调用，如 `fn_00608070，0x6080f8 / 0x60810c`；未发现由此控制的循环 | 低；静态推断，未验证 | 单独记录主窗口的显示和启用状态；无效句柄返回 0 |
| ShowWindow / EnableWindow | `win32_dialog.c:918`<br>`win32_dialog.c:1206`<br>`win32_shim.c:2295`<br>`win32_shim.c:2528` | ShowWindow：dialog 更新已登记窗口；主窗口回落到 shim 恒返回 1，不记录显隐。EnableWindow 对未登记窗口不保存状态 | 保存窗口状态；ShowWindow 返回先前是否可见 | ShowWindow 273 处、EnableWindow 339 处调用；部分位于计数遍历循环，未发现其返回值控制循环的情况 | 低；静态推断，未验证 | 为主窗口保存显示和启用状态 |
| GetFocus / SetFocus | `win32_dialog.c:1227`<br>`win32_dialog.c:1217`<br>`win32_shim.c:2305` | dialog 维护 `g_focus_hwnd`；SetFocus 由 dialog 处理，shim 回落不生效 | 返回并更新当前焦点窗口 | GetFocus：`fn_00614190，0x614288 / 0x6142fd`，单次比较焦点 | 低；静态推断，未验证 | 保持 dialog 实现 |
| SelectObject / GetStockObject | `win32_shim.c:2779`<br>`win32_shim.c:2778` | 两者恒返回 `0x00080001`，不区分 DC 或对象类型 | SelectObject 返回该 DC 原先选中的同类对象；GetStockObject 按类型返回对象 | SelectObject 9 处，如 `fn_005bc530，0x5bc5c9`；GetStockObject 5 处；均未发现循环 | 低；静态推断，未验证 | 为每个 DC 按对象类型保存当前对象，并为不同库存对象分配不同句柄 |
| SetCursor | `win32_shim.c:2308` | 返回传入的新光标 | 保存新光标并返回之前的光标 | `fn_00777c30，0x777dcf`，返回值直接作为函数返回值；不在循环中 | 低；静态推断，未验证 | 保存当前光标句柄 |
| GetAsyncKeyState / GetKeyState | `win32_shim.c:2534`<br>`win32_shim.c:2538` | `GetAsyncKeyState` 读取 HAL 实时按键状态并清除按下边沿标记；`GetKeyState`（`4762025` 起）在 `PeekMessageA(..., PM_REMOVE)` 出队期间读取与刚弹出消息对应的 256 键按下/切换状态快照，队列排空后回落实时键态 | GetAsyncKeyState 返回当前状态；GetKeyState 反映消息队列对应的按键及切换状态 | `fn_00614b30，0x614c48`；另有 `fn_0053ec90`、`fn_0053ec70` 包装函数；未发现直接循环 | 低；双架构 `test_hal` 已覆盖同帧突发按键与修饰键快照同步 | 保持现状 |
| GetTickCount / timeGetTime / QueryPerformanceCounter | `win32_shim.c:1926`<br>`win32_shim.c:2627`<br>`win32_shim.c:1920` | 读取 `CLOCK_MONOTONIC`，时间会推进 | 返回不断推进的时间 | `fn_005355d0，0x535948`：timeGetTime 与起始值之差 ≤ 1000 时继续 | 低；静态推断，未验证 | 保持现状 |
| InterlockedIncrement / InterlockedDecrement / InterlockedExchange | `win32_shim.c:1629`<br>`win32_shim.c:1636`<br>`win32_shim.c:1643` | 更新 guest 内存并返回相应结果，但使用普通读写 | 原子地更新并返回结果 | 前两者共 219 处调用；未发现其函数内由返回值控制的循环；InterlockedExchange 未发现 IAT 调用点 | 低；静态推断，未验证 | 若引入并行宿主线程访问这些内存，改用原子操作 |
| ReleaseMutex / ReleaseSemaphore / IUnknown::Release | `win32_shim.c:1673`<br>`win32_shim.c:1685`<br>`com_hle.c:433` | ReleaseMutex、ReleaseSemaphore 操作内核对象；COM AddRef / Release（范围外的补充参考）维护对象引用计数 | 释放锁或增加信号量；COM 引用计数递减 | ReleaseMutex 29 处，ReleaseSemaphore 未发现 IAT 调用点；未发现这些 Win32 API 的返回值控制循环 | 低；静态推断，未验证 | 保持现状 |
| LoadLibraryA / LoadLibraryExW / FreeLibrary / GetModuleHandleA | `win32_shim.c:1418`<br>`win32_shim.c:1429`<br>`win32_shim.c:1430`<br>`win32_shim.c:1371` | 多数模块返回固定句柄；FreeLibrary 恒成功，不维护模块引用计数；未知模块名也可能返回主模块 | 区分模块并维护加载引用计数 | FreeLibrary：`fn_1004be58，0x1004be69`，按数组遍历；LoadLibraryExW：`fn_10037b42`，当前固定成功不会触发失败重试 | 低；静态推断，未验证 | 按模块记录句柄和引用计数 |
| HeapFree / VirtualFree / GlobalFree / LocalFree / HeapCreate / HeapDestroy | `win32_shim.c:1485`<br>`win32_shim.c:1521`<br>`win32_shim.c:1496`<br>`win32_shim.c:1504`<br>`win32_shim.c:1452`<br>`win32_shim.c:1453` | 这些调用返回固定成功值，未在调用处释放内存；HeapCreate 与进程堆共用同一句柄 | 释放对应内存；独立堆应有独立生命周期 | HeapDestroy：`fn_007ac500，0x7ac5a2`，按数量遍历；其余上述 API 未发现循环 | 低；静态推断，未验证 | 长期运行前补上内存回收和独立堆管理 |
| VirtualProtect / VirtualQuery | `win32_shim.c:1522`<br>`win32_shim.c:1528` | VirtualProtect 恒返回旧保护属性 `PAGE_EXECUTE_READWRITE`；VirtualQuery 返回固定大小的区域信息 | 返回并保存各内存页的实际保护属性 | VirtualProtect：`fn_1001dcd0，0x1001dd48`，按内存区域遍历；VirtualQuery 未发现 IAT 调用点 | 低；静态推断，未验证 | 记录内存区域和保护属性 |
| RegOpenKeyExA / RegCreateKeyExA / RegQueryValueExA / RegSetValueExA | `win32_shim.c:2638`<br>`win32_shim.c:2639`<br>`win32_shim.c:2645`<br>`win32_shim.c:2646` | 打开和查询恒返回未找到；创建和写入报告成功但不保存 | 保存并读取注册表键值 | `fn_007741c0，0x774246`，RegOpenKeyExA 失败后递增索引继续，索引达到上限结束 | 低；静态推断，未验证 | 增加简单的注册表存储 |
| SetCurrentDirectoryA / GetCurrentDirectoryA | `win32_shim.c:2177`<br>`win32_shim.c:2169` | 设置目录恒成功但不改变；读取恒返回 `C:\HTRA2Game` | 读取最近设置的当前目录 | 共 4 处调用；未发现循环 | 低；静态推断，未验证 | 保存当前目录，并用于解析相对路径 |
| GetDriveTypeA / GetFileTime / GetDiskFreeSpaceExA | `win32_shim.c:2178`<br>`win32_shim.c:2090`<br>`win32_shim.c:2179` | 始终报告固定磁盘；文件时间或磁盘空间为固定值 | 返回实际驱动器类型、文件时间和磁盘空间 | GetDriveTypeA：`fn_004e6070，0x4e60f1`，按驱动器字母遍历；其余未发现循环 | 低；静态推断，未验证 | 改为读取实际文件系统信息 |
| PeekMessageA | `win32_shim.c:2349` | 读取输入、投递消息和 dialog 合成消息；无消息返回 0 | 有匹配消息返回真，否则返回假 | `fn_0053e770，0x53e8a7`，有消息时跳回 `0x53e88b` 继续处理 | 低；静态推断，未验证 | 保持现状；定时器限制见上文 `ff116d8` |
| TranslateMessage / TranslateAcceleratorA | `win32_shim.c:2469`<br>`win32_dialog.c:1465` | 恒返回 0；TranslateMessage 不生成字符消息，TranslateAcceleratorA 不处理快捷键 | 根据键盘消息生成字符消息或执行快捷键 | TranslateAcceleratorA：`fn_005d4d50，0x5d4e05`，按加速键表数量遍历；TranslateMessage 位于消息循环但未用返回值控制 | 低；静态推断，未验证 | 需要完整键盘输入时生成 `WM_CHAR` 并实现加速键表 |
| OleInitialize / CoInitialize / OleUninitialize / CoUninitialize / WSAStartup / WSACleanup | `win32_shim.c:2652`<br>`win32_shim.c:2653`<br>`win32_shim.c:2788`<br>`win32_shim.c:2803` | 初始化恒返回 S_OK，清理不计数 | 维护每线程或每进程的初始化计数；重复初始化 COM 返回 S_FALSE | 未发现由返回值控制的循环 | 低；静态推断，未验证 | 添加初始化计数 |
| SetUnhandledExceptionFilter / SetStdHandle | `win32_shim.c:1659`<br>`win32_shim.c:1016` | 前者恒返回 0；后者恒成功；均不保存新值 | 前者保存过滤器并返回旧过滤器；后者更新标准句柄 | 共 10 处调用；未发现循环 | 低；静态推断，未验证 | 保存相应过滤器或句柄 |
| ReadConsoleW | `win32_shim.c:1010` | 返回成功，读取数量写为 0 | 等待控制台输入并返回读取的字符 | `fn_1004df73，0x1004e1ec`，单处调用 | 低；静态推断，未验证 | 若重复读取依赖输入，返回 EOF 或实际输入 |
| DialogBoxParamA / MessageBoxA / GetMenu / ImmGetContext | `win32_shim.c:2322`<br>`win32_shim.c:2560`<br>`win32_shim.c:2490`<br>`win32_shim.c:2772` | 分别返回 0、IDOK、0、0；不运行模态对话框、不等待用户选择 | 模态对话框运行到关闭；消息框返回用户选择；其余返回实际句柄 | DialogBoxParamA 2 处；MessageBoxA 19 处；GetMenu 3 处；ImmGetContext 1 处；未发现循环 | 低；静态推断，未验证 | 如需使用，补齐模态循环；其余暂可保留 |
| EnumProtocolsA / GetPrivateProfileStringA / GetPrivateProfileIntA | `win32_shim.c:2812`<br>`win32_shim.c:2253`<br>`win32_shim.c:2266` | EnumProtocolsA 返回 0 个协议；配置读取始终返回调用者提供的默认值 | 返回实际网络协议列表和配置文件内容 | EnumProtocolsA 1 处；两个配置读取 API 未发现 IAT 调用点 | 低；静态推断，未验证 | 需要时读取真实配置并返回协议列表 |
| IsIconic / GetQueueStatus | 无处理 | 两个文件均未处理，IAT 中也没有这两个导入 | IsIconic 返回是否最小化；GetQueueStatus 返回消息队列状态 | 未发现 IAT 调用点 | 低；静态推断，未验证 | 暂不实现；以后需要时再接入 |
| ShowCursor | `win32_shim.c:2309` | 已修复：维护显示计数，初值 0，`win32_init` 清零；dialog 不处理，回落到 shim | 显示加一、隐藏减一，返回新计数 | `fn_007b9930`，`0x7b9a33`：`ShowCursor(FALSE) >= 0`；`fn_007b9750`，`0x7b98fc` 和 `fn_007b9c30`，`0x7b9d4d`：`ShowCursor(TRUE) < 0` | 低（原来是高风险循环；已修复）；静态推断，未验证 | 保留 `05c1c33` 的实现 |

`wip/hal-stubs` 补充说明（静态分析，真实对局未验证）：

- `fn_0077dc90` 是启动外部程序的流程：先 `FindExecutableA`，再 `CreateProcessA`，成功后进入 `0x77dde9` 循环。循环每轮 `Sleep(500)`，然后 `GetExitCodeProcess`；子进程不再是 `STILL_ACTIVE (0x103)` 时置退出标志。若 `[0xa8ed80]` 非零（主窗口处于激活状态），或 `GetTopWindow(NULL) == [0xb73550]`，或 `GetForegroundWindow() == [0xb73550]`，也置退出标志。`[0xb73550]` 由 `CreateWindowExA` 的返回值写入（`0x777cd6`、`0x777d7e`），即主窗口 `0x00060001`。
- 因此在我们的环境里，只要 `GetForegroundWindow` 返回主窗口，循环第一轮就会结束。`GetTopWindow(NULL)` 在有可见对话框时返回该对话框，不等于主窗口，但随后的前台窗口比较仍会让循环结束。
- 不过 `FindExecutableA`、`CreateProcessA`、`GetExitCodeProcess` 目前都没有实现。如果 guest 真的走到 `fn_0077dc90`，会在 `FindExecutableA`（`0x77dd10`）处因未实现导入而停止，根本到不了这个循环。补上这两个窗口 API 只是消除了循环内部的停止点，外部程序启动这条路径本身仍未验证。

以上仅为静态推断，未验证。另有 RegEnumKeyExA、GetExitCodeProcess 等未实现导入出现在 guest 循环中；按当前代码，调用它们会使运行时停止，而不会返回固定值。

### 命名互斥量共享所有权测试

`wip/hal-stubs`（已在 `268178a` 合入）新增 `aot/runtime/tests/test_ra2_named_mutex_shared.c`，由 `make -C aot/runtime lib-test` 和 `make -C aot/runtime lib-test-aarch64` 运行。该测试检查：

- 同一命名互斥量的多个别名句柄共享所有权，支持同一线程递归获取；其他线程不能通过别名获取已被持有的互斥量，也不能释放它。
- 重复创建已存在的命名互斥量不会再次获取；不同名称的互斥量相互独立。
- 关闭最初的句柄后，其余别名仍保持对象有效；不能重复关闭同一句柄。
- 释放持有的互斥量后等待线程才能取得它；关闭最后一个句柄后名称消失，同名新建的互斥量初始为无人持有。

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

开发用构建：把资产和 baked 放进 `targets/ipad/app/RA2Assets/`（已 gitignore），用 `RA2iPad-BundledAssets` scheme 或 `Debug-BundledAssets` 配置（Swift 开关 `RA2_ASSETS_IN_BUNDLE`）。不要用它发布。

## 构建 iPad 工程

iPad 包现在由 GitHub Actions 构建（见下文 CI）。本地 Mac 构建：

Linux 打包（传输包含游戏派生数据，只能放仓库外）：

```bash
RA2_SOFTFLOAT_SRC=/workspace/ra2-build/softfloat-3e targets/ipad/scripts/pack_for_mac.sh
cd /workspace/ra2-build/mac-bundle && sha256sum -c ra2-mac-bundle.tar.sha256
```

- `RA2_LIFTED_DIR` 默认 `/workspace/ra2-build/lifted`；`RA2_BAKED_DIR` 默认 `/workspace/ra2-build/baked`；`RA2_MAC_BUNDLE_DIR` 默认 `/workspace/ra2-build/mac-bundle`。

Mac 上：

```bash
shasum -a 256 -c ra2-mac-bundle.tar.sha256 && tar -xf ra2-mac-bundle.tar
cd ra2-mac-bundle && shasum -a 256 -c SHA256SUMS
export RA2_LIFTED_DIR="$PWD/lifted" RA2_BAKED_DIR="$PWD/baked" RA2_SOFTFLOAT_SRC="$PWD/softfloat-3e"
cd /path/to/ra2cloud && targets/ipad/scripts/build_xcframework.sh
cd targets/ipad/app && xcodegen generate
```

- `build_xcframework.sh` 为 `ios-arm64` 和 `ios-arm64-simulator` 编译 HAL、runtime（不含 `loader.c`、`lifted_stub.c`、`ra2_ctx_ucontext.c`）、SoftFloat 和 lifted，生成 `targets/ipad/app/build-apple/RA2AOT.xcframework`。只校验 baked，不嵌入。
- 变量：`RA2_XCFRAMEWORK_OUT`、`RA2_BUILD_JOBS`（默认 2）、`RA2_IOS_DEPLOYMENT_TARGET`（默认 16.0）、`RA2_USE_LIFTED_STUB=1`（链接 stub，只验证编译）。
- `RA2_SOFTFLOAT_SRC` 路径不能带空格。
- lifted 分片编译加 `-Wno-parentheses-equality`。
- `project.yml` 链接 XCFramework，不再把 HAL / bridge 源文件编进壳。

## iOS CI

工作流文件：`.github/workflows/ios-build.yml`。

```bash
gh workflow run ios-build.yml --ref <分支> -f mode=full -f runner=macos-15-intel
```

推送到 `main` 且改动涉及 `aot/**`、`targets/ipad/**` 或该工作流本身时，自动运行 `full` 构建。手动运行没有指定 `mode` 时默认 `stub`。

输入：
- `mode`：`stub`（默认，只验证 XCFramework、Swift、Metal 编译，不能开局）或 `full`（取游戏文件、bake、lift，链接完整 lifted）。
- `runner`：默认 `macos-15-intel`。可选 `macos-14`、`macos-15`、`macos-latest`；`macos-14` 标签曾被拒（run 52528449421 被取消）。
- `game_cache_url`：可选，含 `gamemd-spawn.exe` + `HTEsport.dll` 的缓存包 URL。依次取 `inputs.game_cache_url` → `vars.RA2_GAME_CACHE_URL` → `secrets.RA2_GAME_CACHE_URL`。
- `proxy`：回退到原始下载时使用的代理。

流程（full）：
1. 运行纯 `Foundation` 桥接与原生局域网大厅双单测套件：
   - `swift targets/ipad/tests/test_bridge_https.swift`（覆盖 URL 粘贴解析、`/vnc.html` 拦截、`URLProtocol` Mock 下 HTTPS `204`/`200` 长轮询、Base64 `cmd`、缺文件原子保护、旧 `stats.dmp` 清理、`spawn.ini` 负 `int32` `[Tunnel] Ip` 点分还原、`/api/done` 重试、Bearer Header 与 `stopPolling()` 即时取消）；
   - `swift targets/ipad/tests/test_ipad_lobby.swift`（覆盖多适配器注册表、`RA2SpawnIniBuilder` 13 项规则/联盟/位置与 Windows `uint32` `[Tunnel] Ip`、`RA2UDPTunnelRelay` `!HH` 转发与 15s 未注册缓存队列，以及 `RA2EmbeddedBridgeServer` <-> `RA2BridgeLobbyAdapter` UDP `16081` 发现、准备门控、`since_rev` 实时同步、三端混编开局与 `/api/done` 赛后重置）。
2. 计算 lift key `ra2-lifted-v2-<16 hex>`：exe/dll 的 md5、capstone 5.0.7、6 个工具脚本的 git blob 哈希。
3. `actions/cache` 恢复 `baked` 和 lifted C 源码。`full` 还通过 `RA2_XCFRAMEWORK_CACHE_DIR` 缓存 XCFramework 的 lifted/SoftFloat 静态库（`ra2-xcf-v1-<16 hex>`）；缓存键包含 lift key、部署目标、SDK、clang、SoftFloat 提交、`cpu_state.h`、`mem.h`、`x87_fpu.h` 和 `targets/ipad/scripts/build_xcframework.sh`。`full` 只构建 `ios-arm64` 真机切片；`stub` 构建真机和模拟器切片。
4. 缓存未命中：依次尝试 `game_cache_url`、draft release 游戏缓存（asset 964874391，可由 `vars.RA2_GAME_CACHE_ASSET_ID` 覆盖）、原始下载（`game.7z` + HTEsport 安装包 + 9 个更新包）。校验 `gamemd-spawn.exe` md5 `4ba642ae693d31be6055ab599c9efd43`。
5. 尝试 lifted 种子（asset 965069143，可由 `vars.RA2_LIFTED_SEED_ASSET_ID` 覆盖），`SEED_KEY.txt` 一致才使用；否则依次运行 `discover_cfg.py`、`lift_c.py`、`lift_imm.py`、`lift_missing.py`。
6. 构建，打包前用 `codesign --force --sign - --entitlements targets/ipad/app/RA2iPad.entitlements` 做 ad-hoc 签名，让 TrollStore 保留 `extended-virtual-addressing`。
7. 上传 artifact `RA2iPad-unsigned-full` 或 `RA2iPad-unsigned-stub`，保留 14 天。full 附带 `baked-manifest.json` 和 `baked.sha256`；baked 二进制不上传。

job 超时 180 分钟。XcodeGen 优先使用预装版本，否则安装固定版本 `2.49.1` 的预编译包并校验 SHA-256。

出包核对：exe md5、baked sha256、entitlements 含 `com.apple.developer.kernel.extended-virtual-addressing`、IPA sha256 与包内 `RA2iPad-unsigned.ipa.sha256` 一致、包内没有游戏资产或 baked。

`a6d4fd1` 的 full 构建 [52558502744](https://github.com/ntdll1/ra2cloud/actions/runs/52558502744) 成功，IPA sha256 `c633653db4f82f83703d2a5eeb230e8c09d59b15c6ee172b62caa1c79090c505`。命中 lifted/baked 缓存时 CI 不下载 exe，用 baked sha256 间接核对。

## 真机侧载

1. 下载成功的 `mode=full` artifact，解压得到 `RA2iPad-unsigned.ipa`。
2. 重签安装：Sideloadly / AltStore / SideStore，或 Xcode / `codesign`，或 TrollStore。
3. **`extended-virtual-addressing`**：运行时要为 32 位 guest 保留 4 GB 虚拟地址空间。免费 Apple ID 的描述文件不支持该 entitlement，重签时通常会被剥离，开局映射 4 GB 时可能失败。建议用付费开发者账号（App ID 勾选 Extended Virtual Addressing），或 TrollStore。经 TrollStore 安装的包在真机上已能进局；其他重签方式**未验证**。
4. 通过“文件”App → 我的 iPad → RA2 iPad → RA2，把 11 个必需文件、三个 baked 文件平铺放入 `Documents/RA2/`；`Taunts/` 可选。baked 要与构建所用版本一致。也可先用 `pack_ipad_assets.py` 生成精简资产。
5. 回到 App 点“重新检查”。
6. 启动后默认进入**原生双层局域网大厅**（`RA2LANHallViewController` → `RA2RoomViewController`，见 [ipad-lan-lobby-protocol.md](ipad-lan-lobby-protocol.md)）：
   - **局域网主客联机**：主机点“创建房间”（内嵌开启 HTTP `16080`、UDP `16081` 发现、Bonjour `_ra2bridge._tcp.` 与 UDP `50000` 隧道中继），其他 iPad 自动发现或输 `IP:16080` 加入，Windows 真机可通过 `ra2ol_win_client.ps1 -Discover`（或 `-Server http://<IP>:16080`）自动入槽；
   - **外部云桥接模式**：点大厅右上角“外部云桥接”切至待机画布（随时可点左侧 HUD 的 `Lobby` 返回局域网大厅），再点左侧 HUD 的 `Bridge`：可选 `HTTP`（局域网大厅默认 `16080`、Docker 大厅默认 `6080`、Tailscale `100.x`）或 `HTTPS`（Cloudflare Tunnel `https://*.trycloudflare.com`、公网 TLS 反代，默认 `443`），支持在 `Host` 直接粘贴完整 `https://...` 根 URL 自动识别协议与端口（切勿带 `/vnc.html` 或 `/api/` 路径），Token 存 Keychain。详见 [env-setup.md](env-setup.md#7-局域网大厅与-ipad-接入)。

## 真机现状与待验证

设备：iPad 9 / A13 / 3 GB，iPadOS 16.1.1，TrollStore。

- 1P 测试图和 skirmish 都能进局、渲染、结算；触摸能选中单位和下命令。
- 单人局 `GameSpeed=0` 不限帧，真机上比正常快，“慢一半”不成立。
- 早期版本灰熊不开炮，已修复，见 [ra2-aot.md](ra2-aot.md#灰熊坦克不开炮已修复)。
- 后续真机测试（`9fc6978`、`777778e`）：灰熊开火、局内菜单、退出、F-Atk、F-Move、Waypt、Sell、旧版 RMB 按钮、对局结束语音均正常；结算页表格显示数字，点“继续”正常退出。已能完成完整一局。较新的 4 按钮 HUD 和性能浮层见下文，其真机效果**未验证**。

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
- 右上角菜单按钮与 `ESC` / `TAB` / `H`：宿主与 HAL 路径均完整投递 `WM_LBUTTONDOWN`/`WM_LBUTTONUP` 及对应 `WM_KEYDOWN`/`WM_CHAR`/`WM_KEYUP`（已补 HAL 单测）。右上角菜单不弹出的原因是早期运行时缺少 Win32 对话框，现已补上并验证通过，见 [ra2-aot.md](ra2-aot.md)。`H` 键与 `Home` HUD 回基地（`langmd.mix` / `ra2.mix` 内 `KEYBOARDMD.INI` 定义 `CenterBase=72` 即无修饰 `'H'` `0x48`，而 `VK_HOME=36` 为 `LeftSidebarUp=36`）此前在真机失效的三项根因已在 `afa3537` 与 `4762025`（`main` `18930f6`）全部修复：补齐联机热键路径依赖的 `MapVirtualKeyA`/`ToAscii`、`Home` 改调 `ra2_input_tap_command_key('H', 'h')` 原子退出 `F-Atk`/`F-Move` 粘滞修饰键并按消息快照同步 `GetKeyState`、修复 `Bridge` `.formSheet` 关闭后 `RA2TouchInputView` 丢失 `firstResponder` 及补齐外接键盘扩展键值、Apple 功能键私有区 `WM_CHAR` 过滤与 US AT Set-1 扫描码 `lParam`（Linux `aot-x86_64` `h_key` 实局与双架构 HAL 单测通过，iPad 真机待按 [ipad-checklist.md](ipad-checklist.md) 复测）。
- `RMB` 在触摸下原本就会发右键，若用户当时用触摸测试，原因未找到。
- 从领到任务到上报结束不轮询桥接，期间保存的 Bridge 配置延后生效（`3918d20`，**未验证**）。
- 宿主默认 `RA2_LOG` 设置在 `targets/ipad/app/Sources/App/RA2HostLog.swift:42`（`stats,video,file,thread,input,diag`）。`diag` 记录对话框桩、DirectSound 生命周期和调度间隔，需要运行时提交 `344000f`；旧运行时会忽略该类别。

以上段落记录的是较早版本的真机反馈与修复，其中部分按钮已在当前 4 按钮 HUD 中移除。

### 当前 iPad HUD 与实时性能浮层

基础 HUD 与性能浮层来自 `wip/hal-hud`（`b5d4527`，在 `de3aacc` 合入 `main`），后续触屏/鼠标双模式光标、触屏抬起停靠、`Home` 热键与 `.formSheet` 焦点修复已在 `0649c45` 与 `18930f6` 合入 `main`（阶段 1 iOS `full` CI [#52907673287](https://github.com/ntdll1/ra2cloud/actions/runs/52907673287) 已通过，阶段 2 `18930f6` iOS `full` CI 为 [#52921164876](https://github.com/ntdll1/ra2cloud/actions/runs/52921164876)）。

- **左侧按钮栏**：保留 5 个按钮：`F-Atk`、`F-Move`、`Home`、`Lobby`、`Bridge`（`targets/ipad/app/Sources/App/RA2GameViewController.swift`）。其中 `Lobby` 在待机状态下从外部云桥接画布切回原生局域网大厅（对局运行期间自动禁用防误触）；`Home` 调用 `ra2_input_tap_command_key('H', 'h')`，原子退出 `F-Atk`/`F-Move` 粘滞模式、刷新按钮高亮并恢复 `touchView` 的 `firstResponder`；`Bridge` `.formSheet` 关闭（Save / Cancel / 下拉手势）后同样自动恢复 `touchView` 焦点，且 `RA2GameViewController` 兜底转发非弹窗态的外接键盘按键。
- **触屏/鼠标双模式与停靠/去重**：iPad 宿主默认 `RA2_INPUT_DEVICE_TOUCH`，全部手指抬起后将光标停靠至右侧栏旗子区 `(宽-89, 121)`（1024×768 下为 `(935, 121)`）；鼠标模式下当运行时 `win32_visible` 为真时由 `RA2HostCursorOverlayView` 绘制菜单宿主光标；HAL 对同整数游戏像素与同按键掩码的静止/亚像素 `WM_MOUSEMOVE` 源头去重，避免重置 `CCToolTip` 的 `0x54544950` 悬停计时器。
- **实时性能浮层（FPS / CPU / MEM）**：
  - `targets/ipad/app/Sources/Bridge/RA2ShellDiag.h` + `targets/ipad/app/Sources/Bridge/RA2AOTShim.c`：`ra2_shell_diag_t` 新增 `double cpu_percent`，通过 Mach `task_threads` + `thread_info(THREAD_BASIC_INFO)` 汇总非空闲线程 CPU 占用（逐项 `mach_port_deallocate` 并 `vm_deallocate` 防止端口/内存泄漏），内存复用已有的 `task_info(TASK_VM_INFO)` `phys_footprint`（回退 `resident`）。
  - `targets/ipad/app/Sources/App/RA2GameViewController.swift`：在左上角安全区 `statusLabel` 下方 4pt 处新增等宽字体 `perfLabel`（`isUserInteractionEnabled = false`，不遮挡左下原 UI 也不与居中左侧按钮栏重叠），1 秒定时器低开销采样（退后台暂停、回前台恢复），显示渲染上传 FPS（对局中附逻辑帧率 `Lxx`）、CPU% 和 MEM（MB）。
- **验证状态**：双架构 HAL 单测（19×2）、Linux 前端单测、runtime 单测（21×2）、`aot-x86_64` 单人 6 场景套件与双架构 0-OOS 实局回归全部通过；iPad 真机显示与交互效果待按 [ipad-checklist.md](ipad-checklist.md) 逐项复测。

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

- Bridge 共享类型放在 `targets/ipad/app/Sources/Bridge/RA2ShellDiag.h`，shim 和桥接头都 include 它。不要把 C 文件要用的类型只定义在桥接头里（run 52532365985 因此失败）。
- box 上没有 Apple clang 和 swiftc。C 文件可用 `gcc -fsyntax-only -std=c11 -Wall -Wextra -Werror` 检查，`os/proc.h`、`mach/mach.h` 需要桩（`os_proc_available_memory`、`task_info`/`TASK_VM_INFO`/`task_vm_info_data_t`）。Swift 只能靠 CI 编译。
- `lifted/aarch64/` 只有编译产物，C 源码在 `lifted/` 顶层；打包和构建脚本已处理。
- 游戏派生数据（baked、lifted、mac-bundle）和游戏资产不能入库。
