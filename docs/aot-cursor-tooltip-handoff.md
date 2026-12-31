# AOT 光标与悬停提示交接（2026-12-30）

基于 `origin/wip/integration`。地址来自本地 `gamemd.exe`（2005 原版）静态分析，与 YRpp 记录的 YR 1.001 一致；**鸿图实际运行的是 `gamemd-spawn.exe`（静态导入 HTEsport.dll / EDRAW.dll），以下地址在 spawn 版上尚未核对（未验证）。**

## 已合入 wip/integration
- `wip/aot-cursor-hover-int` 5499ee0（含 menu-cursor 4c662cf、hover-tooltips c5f8e6c）：
  - `SetCursor` 记录句柄、`LoadCursorA` 按 IDC 区分句柄、鼠标消息前补发 `WM_NCHITTEST`/`WM_SETCURSOR`（`RA2_SYNTH_SETCURSOR=0` 关闭）。
  - `ra2_cursor_get_state()`（布局冻结）；`win32_init()` 向 HAL 注册 `ra2_input_set_cursor_state_provider()`；强引用 `ra2_input_get_last_device()`。
  - `GetSystemMetrics(SM_MOUSEPRESENT)` 返回 1；输入消息 `MSG.time` 写 `ra2_hal_time_ms()`。经分析与提示计时无直接关系。
- `wip/aot-touch-hide-cursor` 8948db7（+09a32eb：lib-test-aarch64 自动构建 SoftFloat）：
  - 在 dispatch 表包装 0x7b93f0（WWMouseClass 实际画光标，ret 0xc），触屏时跳过绘制。
  - **风险**：0x7b93f0 是否为 spawn 版的同一函数、是否为 dispatch 入口均未验证。

## 静态分析结论（gamemd.exe）
- WWMouseClass：虚表 0x7f7b2c，实例 [0x887640]；Draw 0x7b8a00，ShowCursor 0x7b9750，HideCursor 0x7b9930，+0x3c 0x7b90c0（存背景+画），+0x40 0x7b92d0（恢复背景）。
- ToolTipManager：虚表 0x7f57ac，消息处理 0x724200，消息泵 0x5d4dcb 对每条消息调用，实例 [0x887368]。
  - WM_MOUSEMOVE：Kill+SetTimer(id 0x54544950, [esi+0x228]=1000ms)；WM_TIMER 到期后 GetCursorPos/ScreenToClient 找区域显示，再设 10000ms 自动隐藏；按键消息隐藏。
  - 标志 0xa8f7d8 为 1 时 WM_MOUSEMOVE 立即显示；默认 0，仅 0x537ef0 取反写入（调用方未查）。
  - 推断（未验证）：原生鸿图“立即显示”来自 spawn 版 exe 或 HTEsport.dll 的改动。
- 运行时 `SetTimer`/`KillTimer` 由 `win32_dialog.c` 的定时器表实现（`win32_shim.c` 中的同名桩不可达），WM_TIMER 由 `win32_dialog_poll_synthetic_msg` 合成。iPad 上提示完全不出的候选原因（均未验证）：合成 WM_TIMER 的 `fired_epoch` 限制或主循环始终有消息；WM_MOUSEMOVE 未达 ToolTipManager 或被持续重发导致计时器不断重置；GetCursorPos/ScreenToClient 坐标不符。

## Wine 基线（wine-10.0，spawn 进 1024×768 遭遇战）
- 建造栏提示约 2–3 s 出现（原生为立即，Wine 不能作参照）；己方单位名称会出现。
- 局内 Esc 菜单与“游戏控制”页看不到任何光标；游戏 ShowCursor 1→0 后 SetCursor 为自有光标资源 #0x68。
- 启动需启动器互斥体和 `explorer /desktop=...,1024x768` 虚拟桌面。
- 触屏停靠点：侧栏旗子区游戏坐标 (935,121)，已由 HAL 采用（宽−89, 121）。

## 阶段 2 烘焙镜像核对与根因修复结论（2026-12-31）

1. **`gamemd-spawn.exe` + `HTEsport.dll` 烘焙镜像逐字节核对（2a 已验证落地）**
   - 对比 `/workspace/HTRA2Game/gamemd-spawn.exe` 平面镜像与 `/workspace/ra2-build/baked/gamemd_baked.bin`（含 `HTEsport.dll` 68 处 `.ttopoo` 钩子 + 1 处 `DllMain` 补丁）：
     - `WWMouseClass`（虚表 `0x007f7b2c`、实例 `[0x00887640]`、`GetHideCount` `+0x28` `0x007b89f0`、`Draw` `0x007b8a00`、`HideCursor` `0x007b9930`、`ShowCursor` `0x007b9750`、`+0x3c` `0x007b90c0`、`+0x40` `0x007b92d0`、实际 SHP 绘制 `0x007b93f0` `thiscall, ret 0xc`）全部与原版字节完全一致（`spawn_eq_baked=True`）。
     - `HTEsport.dll` 唯一引用 `[0x00887640]` 的钩子为 `0x004f4583 -> 0x10013a80`，仅在执行 `pushal; call 0x10014660; popal` 后原样重放被覆盖的 `mov ecx, ds:[0x887640]` 并跳回 `0x004f4589`（`call [edx+0x3c]` -> `0x007b90c0` -> `0x007b93f0`）。
     - `lifted/` 中全部 7 处光标绘制点均通过 `ra2_dispatch_call(c, 0x007b93f0u)` 进入分发器；在 `dispatch.c` 包装 `0x007b93f0` 触屏跳过绘制，既保证背景保存/恢复对称，也保持 `[this+0xc]` 隐藏计数 `>= 0`（`CCToolTip` 在 `0x00478ba0`/`0x00479050` 会检查 `+0x28` 返回值 `< 0` 时不显示提示）。
     - `0x00a8f7d8` 在烘焙镜像中初值为 `0` 且无 `HTEsport.dll` 补丁；反汇编 `0x004ae576..0x004ae5b4` 确认该标志实为战术地图调试格子坐标 `"(%d,%d)"` 提示开关（由 `0x00537ef0` 切换），必须保持 `0`。
2. **悬停提示（ToolTip）不显示根因与 `WM_TIMER` 修复（2b 已验证落地）**
   - **根因 1（主因）**：`gamemd-spawn.exe` 主窗口 `WndProc`（`0x007775c0`）仅在 `WM_CREATE`（`0x0077778d`）中分配并构造 `CCToolTip`（写入 `[0x00887368]`，绑定 `hwnd = 0x00060001`）。此前 `win32_shim.c` 的主窗口 `CreateWindowExA` 未派发 `WM_NCCREATE`/`WM_CREATE`，导致 `[0x00887368]` 始终为 `NULL`，`0x005d4dbc` 从未调用 `0x00724200`。现已在主窗口 `CreateWindowExA` 补齐栈上 `CREATESTRUCTA` 及 `WM_NCCREATE`/`WM_CREATE` 派发，并修正非托管主窗口 `DefWindowProcA(WM_NCCREATE)` 返回 `1`。
   - **根因 2（计时器与原地移动重置保护）**：
     - `win32_dialog.c`：`SetTimer` 更新既有 `(hwnd, id)` 定时器时清零 `fired_epoch`（确保 `WM_TIMER` 回调内重设 `10000ms` 自动隐藏计时器正常生效），`win32_dialog_reset()` 重置 `g_poll_epoch = 1` 并防止自增回绕至 `0`；
     - `win32_shim.c`：`PeekMessageA` / `GetMessageA` 增加连续非合成消息移除公平轮询窗口（避免高频输入或 `PostMessageA` 持续非空饿死 `WM_TIMER`），补齐 `GetMessageA` 合成 `WM_TIMER`/`WM_PAINT` 轮询与真实光标 `MSG.pt` 坐标，并对同整数游戏像素与同按键态的连续静止 `WM_MOUSEMOVE` 去重合并，防止亚像素 hover/触控板抖动反复重置 `0x54544950` 计时器。
