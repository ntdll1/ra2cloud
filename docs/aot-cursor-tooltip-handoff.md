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

## 未完成 / 下一步
1. 在 `gamemd-spawn.exe` 上核对上述地址并对比字节；查 HTEsport.dll / EDRAW.dll 对 ToolTipManager、0xa8f7d8、WWMouse、光标的内存补丁，以及 AOT lift 用的是哪个 exe。
2. 单测验证 WM_TIMER 合成（fired_epoch、队列非空时是否饿死）。
3. lift + 全量构建 + 双架构 0-OOS（基于 b7d466a 计划中，未开始）。
4. iPad 真机按 `docs/ipad-checklist.md` 验证；H 键回基地问题未排查。
