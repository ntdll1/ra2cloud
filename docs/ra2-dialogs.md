# 局内菜单、外交菜单、结算页：静态调用细节（ra2-aot → ra2-hal，2026-12-30）

第 1–5 节和控件表来自 gamemd-spawn.exe 烘焙镜像的静态反汇编，其中未另行标注的运行时行为**未验证**。后续实现与实局验证见[设置页修复与实局验证](#设置页修复与实局验证)。当前实现位于 `aot/runtime/win32_dialog.c` 和 `aot/runtime/win32_shim.c`，回归测试位于 `aot/runtime/tests/`。
原辅助脚本 `d.py`、`res.py`、`cfg.py` 只在当时的开发机上，未入库。

## 1. 公共流程

三个界面都是非模态对话框，游戏自己跑消息循环，不用 DialogBoxParamA / EndDialog。

1. `0x622650(ecx=模板ID, edx=DlgProc, 栈参=0)` 创建：
   - `0x4a3b40` 调 `FindResourceA([0x89f974], id, RT_DIALOG=5)` → `LoadResource` → `LockResource`。`[0x89f974]` 只读不写（初值 0，即 exe 自身）。烘焙镜像里资源目录在 `0xbb4000`。
   - `CreateDialogIndirectParamA([0xb732f0], 模板, 父窗口=[0xb73550], proc, lParam)`。lParam 指向 `{WORD 模板ID; DWORD 原参数}`，只在创建期间有效。
   - 对话框栈在 `0xb72d28`（每项 hwnd, id），深度 `0xb72f50`。`0x5d4e70` 把 hwnd 登记到 `0xabfc90` 列表。
2. `SetWindowLongA(hwnd, DWL_USER=8, &result)`。
3. `0x622800`：`ShowWindow(hwnd, 1)`、`SetForegroundWindow(hwnd)`。
4. 循环等 result 非 0。`0x623120` → `0x5d4d50` 消息泵：`PeekMessageA`（经 `0x53e770`）→ 对列表里每个对话框调 `IsDialogMessageA` → `TranslateAcceleratorA` → `TranslateMessage` → `DispatchMessageA`。随后 `0x48d080`（单机）或 `0x55cbf0`/`0x55d360`（联机）。
5. 关闭：DlgProc 收到 `WM_COMMAND` 后用 `GetWindowLongA(hwnd, 8)` 取指针写入结果。
6. `0x622720`：`0x608070` 播放关闭动画，再 `DestroyWindow`。

注意：`GetWindowLongA(hwnd, 8)` 的返回值不判空就直接写，必须真正保存。

## 2. 公共 DlgProc `0x622b50`（ownrdraw.cpp）

每个 DlgProc 先调它，返回非 0 就直接返回。

| 消息 | 处理 |
|---|---|
| `WM_INITDIALOG` 0x110 | 见下。返回 0 |
| `WM_DESTROY` 0x2 | 从列表移除，`SetFocus(主窗口)` |
| `WM_PAINT` 0xf | `0x621e90` 画背景，必要时 `0x6071e0` 播动画，`ValidateRect`，返回 0 |
| `WM_ERASEBKGND` 0x14 | 返回 1 |
| `WM_DRAWITEM` 0x2b | `0x6213a0`，返回 1 |
| `WM_NCHITTEST` 0x84 | 用 `ChildWindowFromPointEx` 找控件，给 0x695 发提示文字 |
| `WM_CTLCOLOR*` 0x132–0x138 | 返回 `GetStockObject(4)` |
| 0x497 | 给自己发 0x4a9，返回 0 让外层继续处理 |
| 0x4ec | 枚举子窗口，回调 `0x60aa60` |

`WM_INITDIALOG` 里的关键步骤：
- `0x60d450` 用 `RegisterClassA` 注册 ComboDropWin、NewEdit 两个类。运行时若只支持一个窗口类，要确认不会覆盖主窗口的 WndProc。
- `EnumChildWindows` 多轮枚举子窗口。
- `0x60f9a0` 子类化每个子窗口和对话框本身：`GetClassNameA` 做**区分大小写**的比较（`Button`、`Static`、`Edit`、`ListBox`、`ComboBox`、`ScrollBar`、`msctls_trackbar32` 等）；`SetWindowLongA(hwnd, GWL_WNDPROC=-4, 0x610ca0)` 并保存返回的原过程；通过原过程发 `WM_GETTEXT` 取模板文本（CSF 键）翻译；最后给该窗口 `SendMessageA(0x497)`。三个界面的实际初始化都在 0x497 里。
- `0x775ba0`/`0x775bc0`：`CreateDialogParamA(hinst, 0xc6, 0, 0x775b40, 0)` 创建一个 200x100 DLU 的量尺对话框，取 `GetClientRect` 后销毁，再按 `300/宽`、`163/高` 用 `MoveWindow` 缩放所有窗口。**宽或高为 0 会整数除零。**
- 之后按对话框 ID 和控件 ID 重新排布（`0x60c4a0` 等），所以 `GetDlgCtrlID`、`GetParent` 要正确。

## 3. 子类化控件

`0x610ca0` 是统一入口，再分派到各控件过程，未处理的消息经 `CallWindowProcA` 交回原过程。
- `SendMessageA`/`DispatchMessageA` 必须走子类化后的 WndProc；对话框的原 WndProc 要把消息交给 DlgProc。
- 同一窗口同一消息重入会被丢弃（0x111 等除外）。非最上层对话框的鼠标、键盘、定时器消息被丢弃。
- 处理 `WM_PAINT`（用 `GetUpdateRect`、`IntersectRect`、`GetWindow(GW_HWNDPREV)`）、`WM_ERASEBKGND`、`WM_SETFOCUS`/`WM_KILLFOCUS`、`WM_SHOWWINDOW`、`WM_NCDESTROY`、`WM_WINDOWPOSCHANGING`、`WM_SETTEXT`/`WM_GETTEXT`、鼠标消息（`WindowFromPoint`）。
- 私有消息 0x4b2（lParam = wchar_t* 文本）由它处理，运行时只需转发。

| 控件 | 过程 | 要点 |
|---|---|---|
| 自绘按钮 BS_OWNERDRAW | `0x612b70` | 自己只画和放音效。`WM_LBUTTONDOWN/UP` 交回原按钮过程，**由运行时的按钮过程向父窗口发 `WM_COMMAND`（BN_CLICKED=0，lParam=按钮 hwnd）** |
| 复选框 BS_AUTOCHECKBOX | `0x6163a0` | 自己处理 `BM_GETCHECK`/`BM_SETCHECK`，按下时自己发 `WM_COMMAND` |
| 静态文本 | `0x6153e0` | 处理 0x498（lParam 颜色）等私有消息，用 `SetTimer` 做文字动画 |

控件直接画在游戏的 DirectDraw 表面上，运行时不需要画控件。`InvalidateRect` 后要产生 `WM_PAINT`，`ValidateRect` 后清掉，否则 `0x5d4d50` 的取消息循环可能出不来。关闭动画 `0x608070` 等一次 `WM_PAINT`，最多等 5 秒。

## 4. 各界面

`[0xa8eda0]` 是局内菜单状态，`0x48c8b0` 分派：1 = 局内菜单，3 = 放弃确认，5 = 游戏控制，8 = 外交。

### 局内菜单 `0x4f10e0`，DlgProc `0x4f11b0`
- 模板：GameMode `[0xa8b238]` 为 0 或 5 用 0xb5；一般联机（含 3）用 0xbba；模式 4 且 `[0xa8b538]`=0 用 0xff。
- 消息：0x497 初始化（`0x4f1720`，`EnableWindow`）；`WM_COMMAND` 且通知码 0；`WM_HSCROLL` 和 TBM 消息只在 0xff 用到。
- 按钮：0x686（0xff 里是 0x675）继续；0x522 放弃任务；0x521 游戏控制；0x51e/0x51f/0x520 读/存/删档。
- 放弃确认：模板 0xb6，入口 `0x4f1840`，DlgProc `0x4f18b0`。0x6c9 离开，0x712 观察/重开，0x686 或 IDOK 返回。

### 外交菜单 `0x6586d0`，模板 0x73，DlgProc `0x657da0`
- 0x497：`BM_SETCHECK`、0x4e5、0x4e6、0x4b2、`EnableWindow`、`ShowWindow`，`SetTimer(hwnd, 0, 250, NULL)`。
- `WM_TIMER`：刷新并 `InvalidateRect`。
- `WM_COMMAND`：**用 `GetDlgCtrlID(lParam)` 取 ID**，所以 lParam 必须是控件 hwnd。0x423 返回（先 `KillTimer`）。

### 结算页 `0x5c9720`，模板 0x108，DlgProc `0x5c9b10`
- 由 `0x68588b`、`0x685fd5` 经 `0xb7ebf4` 调用（`[0xbb342c]` 非 0 时跳过；该标志来自 spawn.ini `[Settings] SkipScoreScreen`，缺省取 `[Options] SkipScoreScreen`）。先画背景再进 `0x60d380` 的循环。
- 0x497：播放 SCORE 音乐，用 0x4b2 填文字、0x498 设颜色。
- `WM_PAINT`：按控件矩形画高亮。
- `WM_COMMAND`，ID 0x6d1（继续）关闭。自动退出可向对话框发 `WM_COMMAND`，wParam=0x6d1。

### 键盘
这三个 DlgProc 都不处理 IDOK/IDCANCEL，模板里也没有 ID 1、2 的按钮。静态没找到用 ESC 关闭它们的路径（未验证），先保证鼠标点击可用。

## 5. API 清单
- 资源与创建：FindResourceA, LoadResource, LockResource, CreateDialogIndirectParamA, CreateDialogParamA, DestroyWindow, RegisterClassA
- 窗口树：EnumChildWindows, GetDlgItem, GetDlgCtrlID, GetParent, GetWindow, GetClassNameA, GetWindowLongA, SetWindowLongA（用到 -4、-8、-0xc、-0x10、-0x15、8）
- 消息：SendMessageA, CallWindowProcA, PeekMessageA, DispatchMessageA, TranslateMessage, IsDialogMessageA, TranslateAcceleratorA, DefWindowProcA
- 状态与布局：ShowWindow, IsWindowVisible, EnableWindow, IsWindowEnabled, SetFocus, SetForegroundWindow, GetWindowRect, GetClientRect, ClientToScreen, MoveWindow, SetWindowPos, WindowFromPoint, ChildWindowFromPointEx, GetSystemMetrics
- 重绘与定时：InvalidateRect, ValidateRect, UpdateWindow, GetUpdateRect, IntersectRect, SetTimer, KillTimer（定时器都不用回调）
- GDI（次要）：GetStockObject, SelectObject, Get/SetBkColor, Get/SetBkMode, Get/SetTextColor

模板有 DLGTEMPLATE 和 DLGTEMPLATEEX 两种格式，都要支持。

## 结算页与键盘设置控件

- 结算页（`05c1c33` 等）：`InvalidateRect` 会传播到可见子控件，定时器每轮清空消息队列时最多触发一次，`ShowCursor` 维护显示计数。详见 [ra2-hal.md](ra2-hal.md#结算页不退出p1)。
- 控件类名按系统注册的大小写返回（如 `msctls_trackbar32`、`msctls_hotkey32`）；滑块默认范围为 0–100，因为游戏滑块过程 `0x61d950` 用范围做除数。运行时还实现了 `GetKeyNameTextA`。
- `777778e`：iPad 真机确认局内菜单和退出正常，结算页表格显示数字，点“继续”正常退出。

## 设置页修复与实局验证

已在 `76f00a4` 合并 `wip/hal-dialog-r`（`d093847`）到 `main`。

基于 `wip/hal-dialog-r`（`9ff22f6` → `a6375b6` → `e9c685b` → `a898c54`）在 Linux x86_64 与 `qemu-aarch64` 真实对局中定位并修复了设置页下拉列表与列表框问题：

1. **点击键盘设置「類別」下拉列表触发引擎退出**：
   - **静态缺口修复（`a6375b6`）**：`CreateWindowExA` 在 `parent == 0` 时对已注册次级类（`ComboDropWin` 含类 atom `0xC002+i`）和系统控件类分配独立托管窗口，不再回落主窗口句柄 `0x00060001`；补齐 `WS_POPUP` 屏幕坐标、`CREATESTRUCTA`（`WM_NCCREATE`/`WM_CREATE`）、弹窗命中路由，以及缺失的 USER32 对话框/绘制 API。
   - **实局直接退出根因（`e9c685b`）**：`ComboDropWin` 窗口过程 `0x0060d540` 首次调用了未实现的 `GDI32.dll!CreateSolidBrush`（`ret=0x0060d565`），触发 `0xdead0004` 致命退出；已在 `aot/runtime/win32_shim.c` 补齐 `CreateSolidBrush`、`DeleteObject`、`GetTextMetricsA`。
2. **下拉控件错位与关闭残影**：
   - `CBS_DROPDOWN`/`CBS_DROPDOWNLIST` 关闭态高度由模板总高（~230px）限制为 `sel_height + 6`（22px），保留 `drop_height` 给 `CB_GETDROPPEDCONTROLRECT`（`e9c685b`）。
   - `ComboDropWin` 实际为 `WS_CHILD` 且销毁后对话框在排队 `WM_PAINT` 前被 `ValidateRect` 导致残影；改为下拉关闭时立即重绘父对话框与被遮挡控件（`a898c54`）。
3. **ComboBox 与 ListBox 条目存储**：
   - 在 `aot/runtime/win32_dialog.c` 实现完整 `CB_*` 与 `LB_*` 动态条目存储（支持标准字符串、无 `HASSTRINGS` 的自绘项及 `*_SORT`，默认行高 16 防整除 0，空/越界返回 `-1`，在 `WM_NCDESTROY` 和 `win32_dialog_reset` 释放），并在 `aot/runtime/tests/test_ra2_dialog.c` 补齐单测。
4. **验证状态**：
   - **已验证**：双架构 `aot/hal`/`targets/linux` `test`/`cross-test` 与 `lib-test`/`lib-test-aarch64` 全过；x86_64 实局（键盘设置页下拉展开 6 项、切换「選項 → 隊伍」、右侧命令 ListBox 填充与滚动、无残影，以及游戏控制 2 条 + 音效 3 条滑块拖动）通过；`qemu-aarch64` 实局（设置页下拉、命令 ListBox、控制页滑块）无 `[HALT]`/`[DIV0]`/`0xDEAD0004` 通过。
   - **双架构 0-OOS 联机回归：PASS**（`d093847`）：`wine_vs_x86` 47.6 秒，UDP 381/381，丢包 0；`x86_vs_a64` 314.0 秒，UDP 587/587，丢包 0。两局双方均以 0 退出，`OOSY=0`，`stats.dmp` 为 1716 字节，`/api/done` 返回 200。
   - **未验证**：iPad 真机 UI 实测。

## 附：控件表

### 0xb5 局内菜单（战役/遭遇战）（DLGTEMPLATE，style 0x40000040，533x369 DLU）

| ID | 类 | style | 文本 |
|---|---|---|---|
| 0x686 | Button | 0x5000000b | GUI:ResumeMission |
| 0x521 | Button | 0x5000000b | GUI:GameControls |
| 0x51e | Button | 0x5000000b | GUI:LoadGame |
| 0x522 | Button | 0x5000000b | GUI:AbortMission |
| 0x51f | Button | 0x5000000b | GUI:SaveGame |
| 0x694 | Static | 0x50020001 | GUI:GameOptions |
| 0x695 | Static | 0x50000200 | GUI:Blank |
| 0x520 | Button | 0x5000000b | GUI:DeleteGame |

### 0xbba 局内菜单（联机）（DLGTEMPLATE，style 0x40000040，533x369 DLU）

| ID | 类 | style | 文本 |
|---|---|---|---|
| 0x686 | Button | 0x5000000b | GUI:ResumeMission |
| 0x522 | Button | 0x5000000b | GUI:AbortMission |
| 0x521 | Button | 0x5000000b | GUI:GameControls |
| 0x694 | Static | 0x50020001 | GUI:GameOptions |
| 0x695 | Static | 0x50000200 | GUI:Blank |

### 0xb6 放弃任务确认（DLGTEMPLATE，style 0x40000040，533x369 DLU）

| ID | 类 | style | 文本 |
|---|---|---|---|
| 0x686 | Button | 0x5000000b | GUI:ResumeMission |
| 0xffff | Static | 0x50000201 | GUI:AskAbortMission |
| 0x6c9 | Button | 0x5000000b | GUI:Blank |
| 0x712 | Button | 0x5000000b | GUI:Blank |
| 0x695 | Static | 0x50000200 | GUI:Blank |

### 0x73 外交菜单（DLGTEMPLATEEX，style 0x40000040，533x369 DLU）

| ID | 类 | style | 文本 |
|---|---|---|---|
| 0x423 | Button | 0x5000000b | GUI:Return |
| 0x411 | Static | 0x5002000c | GUI:Blank |
| 0x71b | Static | 0x50020000 | GUI:Blank |
| 0x413 | Static | 0x50020000 | GUI:Blank |
| 0x415 | Static | 0x50020000 | GUI:Blank |
| 0x414 | Static | 0x50020000 | GUI:Blank |
| 0x416 | Static | 0x50020000 | GUI:Blank |
| 0x417 | Static | 0x50020000 | GUI:Blank |
| 0x418 | Static | 0x50020000 | GUI:Blank |
| 0x419 | Static | 0x50020000 | GUI:Blank |
| 0x41a | Static | 0x50020000 | GUI:Blank |
| 0x41b | Static | 0x50020000 | GUI:Blank |
| 0x41c | Static | 0x50020000 | GUI:Blank |
| 0x41d | Static | 0x50020000 | GUI:Blank |
| 0x41e | Static | 0x50020000 | GUI:Blank |
| 0x41f | Static | 0x50020000 | GUI:Blank |
| 0x420 | Static | 0x50020000 | GUI:Blank |
| 0x421 | Static | 0x50020000 | GUI:Player |
| 0x422 | Static | 0x50020000 | GUI:Kills |
| 0x6cf | Button | 0x50004003 | GUI:Blank |
| 0x6d0 | Button | 0x50004003 | GUI:Blank |
| 0x6d1 | Button | 0x50004003 | GUI:Blank |
| 0x6d2 | Button | 0x50004003 | GUI:Blank |
| 0x6d3 | Button | 0x50004003 | GUI:Blank |
| 0x6d4 | Button | 0x50004003 | GUI:Blank |
| 0x6d5 | Button | 0x50004003 | GUI:Blank |
| 0x597 | Static | 0x50020000 | GUI:Allies |
| 0x425 | Static | 0x50020000 | GUI:Chat |
| 0x695 | Static | 0x50000200 | GUI:Blank |
| 0x694 | Static | 0x50020001 | GUI:DiplomacyMenu |
| 0x6da | Static | 0x50000005 |  |
| 0x6db | Static | 0x50000005 |  |
| 0x6dc | Static | 0x50000005 |  |
| 0x6dd | Static | 0x50000005 |  |
| 0x6de | Static | 0x50000005 |  |
| 0x6df | Static | 0x50000005 |  |
| 0x6e0 | Static | 0x50000005 |  |
| 0x6e1 | Static | 0x50000005 |  |
| 0x6d6 | Button | 0x50004003 | GUI:Blank |
| 0x6d7 | Button | 0x50004003 | GUI:Blank |
| 0x6d8 | Button | 0x50004003 | GUI:Blank |
| 0x6d9 | Button | 0x50004003 | GUI:Blank |
| 0x6e2 | Button | 0x50004003 | GUI:Blank |
| 0x6e3 | Button | 0x50004003 | GUI:Blank |
| 0x6e4 | Button | 0x50004003 | GUI:Blank |
| 0x412 | Static | 0x5002000c | GUI:Blank |
| 0x426 | Static | 0x5002000c | GUI:Blank |
| 0x730 | Button | 0x50010003 | GUI:TauntsOn |

### 0x108 结算页（DLGTEMPLATEEX，style 0x40000040，533x369 DLU）

| ID | 类 | style | 文本 |
|---|---|---|---|
| 0x6d1 | Button | 0x5000000b | GUI:Continue |
| 0x695 | Static | 0x50000200 | GUI:Blank |
| 0x694 | Static | 0x50020001 | GUI:MultiplayerScore |
| 0x78f | Static | 0x50000005 |  |
| 0x790 | Static | 0x50000005 |  |
| 0x791 | Static | 0x50000005 |  |
| 0x792 | Static | 0x50000005 |  |
| 0x793 | Static | 0x50000005 |  |
| 0x794 | Static | 0x50000005 |  |
| 0x795 | Static | 0x50000005 |  |
| 0x796 | Static | 0x50000005 |  |
| 0x797 | Static | 0x50000005 |  |
| 0x798 | Static | 0x50000005 |  |
| 0x71c | Static | 0x50000007 |  |
| 0x6d2 | Static | 0x50000000 | GUI:Blank |
| 0x69d | Static | 0x50000000 | GUI:Player |
| 0x69e | Static | 0x50000002 | GUI:Losses |
| 0x69f | Static | 0x50000002 | GUI:Kills |
| 0x6a0 | Static | 0x50000002 | GUI:Built |
| 0x78b | Static | 0x50000002 | GUI:Score |
| 0x411 | Static | 0x50000000 | GUI:Blank |
| 0x6a3 | Static | 0x50000002 | GUI:Blank |
| 0x419 | Static | 0x50000002 | GUI:Blank |
| 0x6a5 | Static | 0x50000002 | GUI:Blank |
| 0x6a6 | Static | 0x50000002 | GUI:Blank |
| 0x412 | Static | 0x50000000 | GUI:Blank |
| 0x6a4 | Static | 0x50000002 | GUI:Blank |
| 0x41a | Static | 0x50000002 | GUI:Blank |
| 0x6a7 | Static | 0x50000002 | GUI:Blank |
| 0x6a8 | Static | 0x50000002 | GUI:Blank |
| 0x413 | Static | 0x50000000 | GUI:Blank |
| 0x6a9 | Static | 0x50000002 | GUI:Blank |
| 0x41b | Static | 0x50000002 | GUI:Blank |
| 0x6aa | Static | 0x50000002 | GUI:Blank |
| 0x6ab | Static | 0x50000002 | GUI:Blank |
| 0x414 | Static | 0x50000000 | GUI:Blank |
| 0x6ac | Static | 0x50000002 | GUI:Blank |
| 0x41c | Static | 0x50000002 | GUI:Blank |
| 0x6ad | Static | 0x50000002 | GUI:Blank |
| 0x6ae | Static | 0x50000002 | GUI:Blank |
| 0x415 | Static | 0x50000000 | GUI:Blank |
| 0x6af | Static | 0x50000002 | GUI:Blank |
| 0x41d | Static | 0x50000002 | GUI:Blank |
| 0x6b0 | Static | 0x50000002 | GUI:Blank |
| 0x6b1 | Static | 0x50000002 | GUI:Blank |
| 0x416 | Static | 0x50000000 | GUI:Blank |
| 0x6b2 | Static | 0x50000002 | GUI:Blank |
| 0x41e | Static | 0x50000002 | GUI:Blank |
| 0x6b3 | Static | 0x50000002 | GUI:Blank |
| 0x6b4 | Static | 0x50000002 | GUI:Blank |
| 0x417 | Static | 0x50000000 | GUI:Blank |
| 0x6b5 | Static | 0x50000002 | GUI:Blank |
| 0x41f | Static | 0x50000002 | GUI:Blank |
| 0x6b6 | Static | 0x50000002 | GUI:Blank |
| 0x6b7 | Static | 0x50000002 | GUI:Blank |
| 0x418 | Static | 0x50000000 | GUI:Blank |
| 0x6b8 | Static | 0x50000002 | GUI:Blank |
| 0x420 | Static | 0x50000002 | GUI:Blank |
| 0x6b9 | Static | 0x50000002 | GUI:Blank |
| 0x6ba | Static | 0x50000002 | GUI:Blank |
| 0x3ea | Static | 0x50000002 | GUI:Blank |
