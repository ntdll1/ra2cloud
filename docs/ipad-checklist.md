# iPad 真机核对清单：输入、HUD、设置页与性能浮层

基准：`main`（`18930f6`，已合入阶段 1 `0649c45` 与阶段 2 `dc87f07` / `4762025`；对应 iOS `full` 构建 [#52921164876](https://github.com/ntdll1/ra2cloud/actions/runs/52921164876)）。
`18930f6` 已完整合入运行时菜单光标状态反向注册（`ra2_cursor_get_state` → `ra2_input_set_cursor_state_provider`）、触屏跳过 `WWMouseClass` 软件光标绘制（`0x007b93f0`）、主窗口 `WM_NCCREATE`/`WM_CREATE` 初始化 `CCToolTip`（`[0x00887368]`）与 `WM_TIMER` 公平轮询、HAL + `win32_shim` 双端静止同像素 `WM_MOUSEMOVE` 去重，以及 iPad `Home` HUD 粘滞修饰键清理（`ra2_input_tap_command_key` + 逐消息 `GetKeyState` 快照）、`Bridge` `.formSheet` 关闭后 `firstResponder` 恢复和外接键盘扩展键值/扫描码映射。以下标注“未验证（真机待复测）”的条目均待使用 `18930f6`（或后续 `main`）`full` IPA 在 iPad 真机逐项复核。

## 使用说明

- 状态含义：
  - **未验证**：还没有在当前代码的 iPad 真机上核对。括号里注明的 HAL 单测或 Linux 实测不能代替真机结果。
  - **已验证**：现有文档记录过 iPad 真机结果。早期版本的结果只代表当时的版本，仍建议在当前包上复测。
  - **已知问题**：代码上或历史记录中存在异常或缺口，见第 8 节。
- 使用 `mode=full` 构建的包装到 iPad，准备鼠标、触控板和外接键盘。日志在“文件”App → RA2iPad → `Documents/` 下：`ra2_host.log`（`[ptr]`、`[cursor]`）和 `ra2_runtime.log`（`[input]`）。不要把日志或资产提交进仓库，也不要在记录里贴 Token。
- 指针锁定状态看宿主日志里的 `pointer lock changed: locked=`。根视图的 `prefersPointerLocked` 恒为 true，未锁定路径只在系统没有实际锁定时出现。记录实际观察到的状态；如果整个测试过程都是锁定的，未锁定条目记为未能测试。
- 路径缩写：`VC` = `targets/ipad/app/Sources/App/RA2GameViewController.swift`；`Touch` = `targets/ipad/app/Sources/Input/RA2TouchInputView.swift`；`Cursor` = `targets/ipad/app/Sources/Metal/RA2HostCursorOverlayView.swift`；`Engine` = `targets/ipad/app/Sources/App/RA2EngineController.swift`；`Hall` = `targets/ipad/app/Sources/Lobby/RA2LANHallViewController.swift`；`Room` = `targets/ipad/app/Sources/Lobby/RA2RoomViewController.swift`；`IN` = `aot/hal/ra2_hal_input.c`。其余未写完整路径的 Swift 文件和 `RA2AOTShim.c` 位于 `targets/ipad/app/Sources/` 的对应子目录。

## 1. 触屏模式

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| T1 | 重启 App，不碰鼠标，只用手指操作，包括建造栏和单位；再在鼠标模式下用鼠标悬停显示出提示后，用手指按下 | 启动即为触屏模式；既不显示宿主光标，也不残留游戏内 `WWMouseClass` 软件光标和悬停提示；鼠标模式下按下手指后，光标立即隐藏且抬起后停靠至侧栏旗子区，提示消失 | `Engine:startHAL`；`IN:ra2_input_touch_event`、`IN:ra2_input_get_host_cursor_overlay`；`Cursor:refresh`；`aot/runtime/dispatch.c`（包装 `0x007b93f0`） | 未验证（真机待复测；`18930f6` 已合入触屏跳过 `0x007b93f0` 绘制与 `CCToolTip`/`WM_TIMER` 修复，双架构 `test_hal` / `test_ra2_touch_hide_cursor` / `test_ra2_tooltip_timer` 已通过） |
| T2 | 只连接鼠标，不移动、不点击 | 保持触屏模式，不显示指针 | `Touch:attachMouse`、`Touch:pointerLockChanged` | 未验证 |
| T3 | 单指轻点一个单位，再轻点空地；分别试画面中央和游戏画面靠近左右边缘的位置 | 第一次选中单位，第二次下达移动命令；抬起时触发，位置与手指一致 | `Touch:touchesBegan`、`Touch:touchesEnded`、`Touch:dispatchTouches`；`IN:ra2_input_touch_event`；`aot/hal/ra2_hal_video.c:ra2_video_screen_to_game` | 已验证（较早版本，iPad 9）。当前版本建议复测 |
| T4 | 单指从空地拖过一组单位后抬起 | 出现框选，框内己方单位被选中；移动不到 10 pt 仍按轻点处理 | `IN:ra2_input_touch_event` | 未验证（当前版本） |
| T5 | 双指同时快速轻点后抬起；再双指按住并拖动 | 双指轻点相当于右键（取消选择）；双指拖动相当于右键拖动；默认不缩放或平移宿主画面 | `IN:ra2_input_touch_event`；`Touch:split` | 未验证 |
| T6 | 选中攻击单位，单指按住地面不动约 0.5 秒以上，再抬起 | 保持约 450 ms 时发出一次 Ctrl + 左键强制攻击；抬起时不再追加普通点击 | `IN:ra2_input_tick`；`aot/hal/ra2_hal.c:ra2_hal_tick`；`RA2MetalView.swift:draw(in:)` | 未验证 |
| T7 | 点击右上角菜单；从顶边或底边轻扫一次 | 右上角菜单可点开；单次边缘轻扫不直接拉出通知中心或控制中心，第二次才触发系统手势 | `VC:preferredScreenEdgesDeferringSystemGestures`；`VC:viewDidAppear` | 已验证（较早版本：不触发系统手势）。右上角和菜单曾有问题，已修复，当前版本需复测 |
| T8 | 在对局运行画面查看并逐个点左侧中间的 HUD 按钮：`F-Atk`、`F-Move`、`Home` | 对局中从上到下仅显示这 3 个按钮，位于安全区内；点 HUD 不会同时向下面的游戏画面发送点击；非对局期间始终全屏显示原生浅色 `LAN Lobby` / `Room` 导航界面 | `VC:setupHUDOverlay`、`VC:setLobbyVisible` | 未验证（`wip/ipad-lobby-v2` 已统一为单一原生大厅界面，移除独立外部桥接设置页及 `Lobby`/`Bridge` HUD 按钮） |
| T9 | 选中单位，点 `F-Atk`，连续两次点击地面；再点一次 `F-Atk`。同样测 `F-Move` | 开启时按钮变橙色并保持，点击为强制攻击 / 强制移动；再次点击恢复普通模式；两者互斥 | `VC:toggleInputMode`、`VC:updateModeButtonStyles`；`IN:ra2_input_set_mode` | 已验证（较早版本的基础功能）。当前开关式实现真机未验证 |
| T10 | 把镜头移离基地，分别在普通模式与开启 `F-Atk` / `F-Move` 高亮状态下点 `Home` | 镜头均回到己方基地；若原处于 `F-Atk` / `F-Move`，先自动退出粘滞修饰键（按钮恢复未高亮）再发送一次无修饰 `H` 键按下、字符与抬起 | `VC:tapHome`、`VC:updateModeButtonStyles`、`VC:restoreGameKeyFocus`；`IN:ra2_input_tap_command_key` | 未验证（真机待复测；`18930f6` 已修复粘滞修饰键污染、同帧 `GetKeyState` 快照同步与联机 `MapVirtualKeyA`/`ToAscii`，Linux `aot-x86_64` `h_key` 实局与双架构 HAL 单测均已通过，见第 8 节） |
| T11 | 鼠标模式下用手指点一个 HUD 按钮 | 切到触屏模式，光标隐藏；只触发该按钮 | `VC:toggleInputMode`；`Touch:touchesBegan`；`RA2HUDButton:touchesBegan`；`IN:ra2_input_note_touch` | 未验证；已在 8c27704 修复（Swift 部分未验证）（见第 8 节） |
| T12 | 进入对局，手指轻点战场空地后抬起；再单指拖动框选后抬起。可用 1024×768 以及其他分辨率 | 每次抬起后，光标停到右侧栏顶部的旗子区。1024×768 下游戏坐标为 (935,121)；其他分辨率为 (游戏宽度−89,121) | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证；只有 1024×768 有 ra2-aot 的 Wine 基线，其他分辨率未验证 |
| T13 | 光标停到旗子区后等待 3 秒以上，不要碰屏幕和鼠标 | 画面不卷屏，不会持续漂移 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证 |
| T14 | 光标停到旗子区后等待 3 秒以上，并观察之前触摸单位留下的提示 | 旗子区不出提示，之前的单位提示消失 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证（真机待复测；`18930f6` 已验证停靠仅发单条 `WM_MOUSEMOVE` 且 Linux 实局 `CCToolTip` 正常显隐） |
| T15 | 用手指点一下右侧栏顶部的旗子区 | 记录是否触发任何操作，例如选中单位、下达命令或打开菜单 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证 |
| T16 | 指针锁定时，手指轻点战场后，不要再碰屏幕，稍微移动鼠标或触控板 | 切到鼠标后，光标从最后的触点继续移动，而不是从旗子区开始 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证（HAL 单测覆盖） |

## 2. 鼠标 / 触控板模式

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| M1 | 移动鼠标；依次打开主菜单（如有）、局内菜单、游戏控制、外交菜单，最后到结算页 | 这些界面显示一个宿主光标；箭头尖端（左上角）对准实际点击的控件；系统指针隐藏，没有双光标。IDC_WAIT 时显示沙漏，其余显示箭头 | `Cursor:refresh`、`Cursor:applyShape`；`IN:ra2_input_get_host_cursor_overlay`；`aot/runtime/win32_shim.c:win32_init`（注册光标状态提供器及合成 `WM_NCHITTEST`/`WM_SETCURSOR`）；`aot/hal/ra2_hal_video.c:ra2_video_game_to_screen`；`Touch:pointerInteraction(_:styleFor:)`；`VC:keepCursorOverlayOnTop` | 未验证（真机待复测；`18930f6` 已合入运行时光标状态反向注册与合成 `WM_NCHITTEST`/`WM_SETCURSOR`，双架构 `test_hal` / `test_ra2_cursor_state` 已通过） |
| M2 | 关闭菜单回到战场，把鼠标移到不同地形和单位上 | 游戏自己画光标时宿主光标隐藏；任何时刻只有一个光标 | `IN:ra2_input_set_cursor_state_provider`（由 `win32_init` 注册）；`IN:ra2_input_get_host_cursor_overlay`；`aot/runtime/dispatch.c`（鼠标态放行 `0x007b93f0` 自绘） | 未验证（真机待复测；`18930f6` 已合入运行时光标状态提供器与 `ShowCursor` 计数联动，游戏自绘光标期间 `ShowCursor` 计数 `< 0` 会隐藏宿主光标） |
| M3 | 把鼠标移到建造栏或顶栏按钮图标上静止悬停约 1–2 秒 | 约 1 秒后（`CCToolTip` 默认 `delay=1000 ms`；`0xa8f7d8` 核实为调试格子坐标开关，保持 `0`）显示该项目的名称或价格提示 | `IN:ra2_input_mouse_move`、`IN:ra2_input_mouse_move_relative`、`IN:emit_mouse_move_if_changed_locked`；`aot/runtime/win32_shim.c`、`aot/runtime/win32_dialog.c` | 未验证（真机待复测；`18930f6` 已补齐主窗口 `WM_CREATE` 初始化 `CCToolTip`、`WM_TIMER` 公平轮询与双端静止 `WM_MOUSEMOVE` 去重，Linux `aot-x86_64` 实局悬停渲染“選項按鈕”/“外交按鈕”已通过） |
| M4 | 把鼠标停在一个单位上不动约 2 秒；再移到另一个单位 | 悬停到期后显示单位名称；移开后原提示立即隐藏并在新目标上重新计时显示 | `IN:ra2_input_mouse_move`、`IN:ra2_input_mouse_move_relative`、`IN:emit_mouse_move_if_changed_locked`；`aot/runtime/win32_shim.c`、`aot/runtime/win32_dialog.c` | 未验证（真机待复测；`18930f6` 已合入 `CCToolTip` 初始化、`SetTimer` 重置 `fired_epoch` 与双端静止 `WM_MOUSEMOVE` 去重，双架构单测已通过） |
| M5 | 锁定状态下向四个方向移动鼠标；左键、右键各点一次；按住左键拖动框选 | 方向正确；左键选择、右键下达命令或取消；可以拖动框选；以 `gcmouse.*` 为准，UIKit 的绝对位置被忽略 | `Touch:attachMouse`、`Touch:lockedButton`；`IN:ra2_input_mouse_move_relative`、`IN:ra2_input_mouse_button_at_cursor` | 已验证（较早版本：方向、左右键、拖动框选）。宿主光标未验证 |
| M6 | 锁定状态下把鼠标一直推向四个边缘，再往回移动一点；在菜单里点四个角落的控件 | 光标停在游戏画面边缘；往回移动时立即跟随；角落控件点击准确 | `IN:ra2_input_mouse_move_relative` | 未验证（HAL 单测覆盖 letterbox 下的累加和钳制） |
| M7 | 在未锁定状态下用鼠标或触控板悬停、点击、拖动 | 宿主光标出现在鼠标所指位置；触控板单击当作鼠标左键，副键当作右键，不会被当成手指 | `Touch:handleHover`、`Touch:touchesBegan`、`Touch:touchesMoved`、`Touch:touchesEnded`；`IN:ra2_input_mouse_move`、`IN:ra2_input_mouse_button` | 未验证 |
| M8 | 鼠标操作后，使界面锁定状态发生变化；按住鼠标时断开鼠标 | 没有按键卡住；仅锁定状态变化不改变触屏/鼠标模式；同一次点击不触发两次 | `Touch:pointerLockChanged`、`Touch:releaseGCButtons`、`Touch:releasePointerButtons` | 未验证 |
| M9 | 锁定和未锁定两种状态下，在建造栏和键盘设置的命令列表上向上、向下滚动 | 两个方向都能滚动，方向符合直觉；未锁定时滚轮作用在鼠标所在位置 | `Touch:attachMouse`、`Touch:handleIndirectScroll`；`IN:ra2_input_mouse_wheel`、`IN:ra2_input_get_cursor_screen_pos` | 未验证；未锁定时改用 HAL 当前光标位置，已在 8c27704 修复（Swift 部分未验证） |
| M10 | 轮流操作：手指按下 → 移动鼠标 → 手指按下 → 鼠标点击 → 手指按下。锁定和未锁定各做一遍 | 每次都立即切换（光标在下一个显示帧更新）；手指按下后不会因为迟到的 hover 结束事件又出现光标 | `IN:ra2_input_touch_event`、`IN:note_device_locked`；`Touch:handleHover`；`Cursor:refresh` | 未验证（HAL 单测覆盖设备状态切换） |
| M11 | 触屏模式下按外接键盘；进入会由游戏自行设置光标位置的界面 | 仍保持触屏模式，不出现光标 | `IN:ra2_input_key_event`、`IN:ra2_input_set_cursor_pos` | 未验证（HAL 单测覆盖） |
| M12 | 开启 `F-Atk`，用鼠标左键点击地面，然后关闭 `F-Atk` | 鼠标左键也执行强制攻击；关闭后恢复普通左键 | `IN:emit_host_mouse_btn_locked`；`VC:toggleInputMode` | 未验证 |
| M13 | 指针锁定时，把宿主光标移到左侧 HUD 的 `F-Atk` 上，按住鼠标左键不放，观察按钮何时触发。再到 HUD 按钮边缘附近以及按钮旁边的游戏画面点击，看是否误触。然后在另一个 HUD 按钮上按住左键，拖出按钮范围后再抬起 | HUD 按钮在**按下时**就会触发，不像普通按钮那样等抬起才触发；只触发一次。HUD 附近的点击只作用于光标实际所在的对象，不误触 HUD，HUD 上的点击也不发给游戏。**按住后拖出按钮范围不能取消**：按下时已经触发，抬起时也不应给游戏发送按下或释放事件 | `Touch:lockedButton`、`Touch:releaseGCButtons`；`VC:publishHUDRects`、`VC:activateHUDButton`；`IN:ra2_input_set_hud_rects`、`IN:ra2_input_hud_hit_test`、`IN:ra2_input_hud_mouse_button` | 未验证（HAL 单测覆盖命中和吞掉事件；Swift 部分未验证） |
| M14 | 尽量让同一批事件同时包含手指触摸和触控板/鼠标事件，或快速交替这两类输入；覆盖按下、移动、抬起和取消 | 每个触摸按自己的类型处理：手指走触摸路径，indirectPointer 走鼠标路径；没有按键或触摸卡住 | `Touch:split`、`Touch:touchesBegan`、`Touch:touchesMoved`、`Touch:touchesEnded`、`Touch:touchesCancelled` | 未验证 |

## 3. 设置页、滑块与下拉框

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| S1 | 打开局内菜单 → 游戏控制，分别用手指和鼠标把 2 条滑块拖到两端和中间 | 滑块跟随，不崩溃，返回后设置生效 | `aot/runtime/win32_dialog.c:trackbar_msg`；`IN:ra2_input_touch_event`、`IN:ra2_input_mouse_button` | 未验证（iPad 真机；Linux x86_64 和 qemu-aarch64 实局通过） |
| S2 | 在音效设置中拖动 3 条音量滑块 | 音量随之变化，抬起后不会卡住 | `aot/runtime/win32_dialog.c:trackbar_msg`；`IN:ra2_input_touch_event` | 未验证（iPad 真机；Linux x86_64 实局通过） |
| S3 | 打开键盘设置，展开“類別”下拉框，从“選項”切到“隊伍”；滚动右侧命令列表；关闭下拉框 | 下拉框正常展开，游戏不退出；列表内容更新且可滚动；关闭后没有残影或错位 | `aot/runtime/win32_dialog.c:combobox_msg`、`aot/runtime/win32_dialog.c:listbox_msg` | 未验证（iPad 真机；Linux x86_64 和 qemu-aarch64 实局通过）。旧版本点下拉框会退出 |
| S4 | 用手指长按设置页里的滑块或下拉框超过 0.5 秒，再抬起 | 记录实际行为：触发几次，是否误操作 | `IN:ra2_input_tick` | 未验证：长按不区分界面，统一发 Ctrl + 左键 |
| S5 | 在 `LAN Lobby` 点右上角 `Join Address...`（或底部 `Join by IP Address or URL...`），输入 `IP:16080` 或粘贴完整根 URL（如 `https://<tunnel>.trycloudflare.com`、`https://example.com:8443`、`http://192.168.1.10:18080`）与可选 Token 并点 `Join` | 自动识别 `HTTP/HTTPS` 与端口并保留 Keychain Token；若远端支持房间协议则进入多槽位 `Room`，若远端为无房间云桥接（`POST /api/room/join -> 404` + `GET /api/health -> 200`）则自动以 Direct Bridge Guest Mode 进入同一 `Room` 页（点右上角 `Ready` 开始长轮询 `/api/launch`） | `Hall:joinAddressTapped`；`RA2BridgeLobbyAdapter.swift:joinRoom`；`RA2BridgeCore.swift`；`RA2Keychain.swift` | 未验证（macOS Swift 单测 `test_bridge_https.swift` 与 `test_ipad_lobby.swift` 已覆盖 HTTP/HTTPS URL 解析与 `404 -> /api/health -> /api/launch` Direct Bridge 模式） |
| S6 | 在 `Join by IP Address or URL` 弹窗中粘贴带非根路径/参数的链接（如 `https://.../vnc.html?autoconnect=1` 或 `https://.../api/launch`），或端口填 `0`、`65536` 并点 `Join` | 立即弹出原生英文 `UIAlertController`（`"Unable to Join Room"`）；误粘观战或 API 路径时精确提示 `"Enter the root bridge URL without /vnc.html or /api/ paths."` | `Hall:joinAddressTapped`；`RA2BridgeCore.swift:RA2BridgeEndpointParser` | 未验证（macOS Swift 单测 `test_bridge_https.swift` 与 `test_ipad_lobby.swift` 已覆盖） |
| S7 | 对局进行中打开 `Bridge` 保存配置（或点 Cancel / 下拉手势关闭）；返回游戏 | 当前对局不受影响，配置在本局结束上报后生效；关闭 `.formSheet` 后 `touchView` 自动恢复 `firstResponder`，外接键盘（含指针锁定模式）与鼠标立即恢复可用 | `Engine:updateBridgeConfig`；`Bridge:viewDidDisappear`（`onDismiss`）；`VC:tapBridgeSettings`、`VC:restoreGameKeyFocus`、`VC:pressesBegan` | 未验证（真机待复测；`18930f6` 已在 `4762025` 修复 `.formSheet` 关闭不触发 `viewDidAppear` 导致外接键盘失焦的问题） |
| S8 | 把 iPad 从一侧横屏翻到另一侧横屏，再点游戏控件 | 画面保持横屏；点击和宿主光标位置仍准确 | `VC:viewWillTransition(to:with:)`；`RA2MetalView.swift:syncViewportBounds` | 未验证 |
| S9 | 鼠标模式下显示宿主光标，打开 `Bridge` 设置页（`.formSheet` 模态控制器）或处于原生局域网大厅（`RA2LANHallViewController` / `RA2RoomViewController`）。分别用鼠标和触屏点输入框、下拉菜单和按钮；进入对局或返回待机画布后移动鼠标并按键盘 | 大厅与设置页显示期间 `prefersPointerLocked` 为 `false`，释放指针锁定供触控板/鼠标原生点击 UIKit 控件；进入对局或外部桥接画布后自动恢复指针锁定与 `touchView` `firstResponder`，鼠标模式下单光标准确、触屏模式下不显示光标 | `VC:prefersPointerLocked`、`VC:setLobbyVisible`、`VC:tapBridgeSettings`、`VC:restoreGameKeyFocus`；`Bridge:viewDidDisappear`；`Cursor:refresh`；`Touch:pointerLockChanged` | 未验证（真机待复测；`18930f6` 已合入宿主光标状态提供器与 `.formSheet` 关闭后焦点恢复） |
| S10 | 启动 App 进入全英文原生浅色 `UITableView(style: .grouped)` `LAN Lobby`：修改 `Player Name`、切换 `Protocol`（核对默认 `RA2Cloud Bridge` 与 5 个 `Coming Soon` 预留项）；点右上角 `Create Room` 进入左右双表 `Room` 页（`RA2RoomViewController`），核对右上角地图预览卡片及出生点编号，点预览图或 `Map` 行进入带 `UISearchController` 的 `RA2MapPickerViewController` 核对每行缩略图预览与加高行高并切换地图（含从机连接自定义地图主机回退 `/api/room/map-preview` 实时刷新），最后在无散装 `mp.dat`/`spawner.xdp` 的标准 `Documents/RA2/` 环境下点 `Start Match` | 全程 100% 英文、浅色原生 iOS 分组列表风格（无黑底、无自定义圆角/边框嵌套）；右上角实时展示当前地图缩略预览与 `1..8` 出生点标记，选图列表 `68pt` 行高异步缓存渲染缩略图且滚动流畅；自动从 `.mix` 提取官方英文地图并从 `ra2md.mix` 自动拼接 743,207 B YR 1.001 `spawner.xdp` 顺利开局；任何未准备或缺资源条件均立即弹出英文 `UIAlertController` 提示；赛后上报 `/api/done` 自动回到 `Room` 页 | `Sources/Lobby/RA2MixArchive.[ch]`、`RA2MapPreview.swift`、`RA2MapPreviewImageRenderer.swift`、`RA2MixCatalog.swift`、`RA2EmbeddedBridgeServer.swift`、`RA2BridgeLobbyAdapter.swift`、`RA2LANHallViewController.swift`、`RA2RoomViewController.swift`、`RA2MapPickerViewController.swift` | 已验证（BOSS 真机验证大厅/房间/单机开局正常；本地 `/workspace/HTRA2Game` 实测 288/288 张官方地图 LZO1X RGB888 预览解码与 `spawner.xdp` SHA-256 100% 匹配，macOS Swift 单测 `test_ipad_lobby.swift` 全链路覆盖） |
| S11 | 在 GitHub Actions `macos-15`（Apple Silicon `arm64`）触发 `.github/workflows/ios-sim-e2e.yml`：构建全量 AOT Lifted `iphonesimulator` 版 `RA2iPad.app`，默认启动单台 iPad 模拟器（`HostPad` `1P + AI`，亦可通过 `e2e_mode=dual` 选跑双机锁步联机）并注入标准 `Documents/RA2/` 资产与 `baked` 镜像，全自动跑通 `LAN Lobby`（含局域网房间发现）→ 建房 → `Map Picker` `68pt` 行高缩略图加载与英文选图 → `Room` 8 槽位 / 13 项规则 / 右上角地图预览实时刷新 → `Start Match` 全量 AOT `1024x768` 进局持续推进逻辑帧与 Metal 渲染帧 → 赛后 `/api/done` 自动回房，并采集全套正向横屏高清 PNG 截图 | 全程零崩溃、零死锁；`game_frame`、`aot_nonblack`、`metal_draws`、`metal_uploads` 持续推进；产出的 Artifact `RA2iPad-sim-e2e-screenshots` 仅包含正向高清横屏 PNG 截图与 `E2E_SUMMARY.md` / `e2e_report.json`（零 `.mix`/`.xdp`/`baked` 资产泄露），且不影响真机 `ios-arm64` 缓存键 | `.github/workflows/ios-sim-e2e.yml`、`Sources/App/RA2SimulatorE2EDriver.swift`、`targets/ipad/scripts/{fetch_ipad_game_assets.py,normalize_sim_screenshot.swift,run_dual_sim_e2e.py}` | `macos-15` CI 自动化实测覆盖 |

## 4. 性能浮层

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| P1 | 启动 App，看左上角 | 状态文字下方约 4 pt 处显示 `FPS … CPU … MEM …M`，初始为 `--`，约每秒刷新一次；不与左侧按钮栏重叠 | `VC:setupHUDOverlay`、`VC:startPerfTimer`、`VC:refreshPerfHUD` | 未验证 |
| P2 | 以 GameSpeed=1 进入对局，观察 1 分钟，并对照 `ra2_host.log` 的心跳 | FPS 为每秒上传到 Metal 的新帧数，通常不超过视图设置的 60；对局中括号内 `Lxx` 为逻辑帧率，GameSpeed=1 上限约 62.5；与日志心跳大致一致 | `VC:refreshPerfHUD`；`RA2AOTShim.c:ra2_shell_diag_note_draw` | 未验证。GameSpeed=0 不限帧，不要用 0 档作为正常基准 |
| P3 | 对比待机和对局中的 CPU | CPU 是各非空闲线程占用之和，可以超过 100%；不出现负数，不持续显示 `--`；待机时一般低于对局中 | `RA2AOTShim.c:sample_cpu_percent` | 未验证 |
| P4 | 完整玩一局，再连续玩第二局，记录 MEM | MEM 为 `phys_footprint`（MB）；同一局内不持续快速上涨；第二局结束后不明显高于前一局；iPad 9（3 GB）不因内存被系统杀掉 | `RA2AOTShim.c:ra2_shell_diag_snapshot`；`VC:refreshPerfHUD` | 未验证 |
| P5 | 用手指点性能浮层下面的游戏画面 | 浮层不拦截触摸，点击传到游戏 | `VC:setupHUDOverlay` | 未验证 |

## 5. 前后台切换

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| B1 | 开启 `F-Atk`，按住鼠标左键或手指拖动时切到主屏幕 | 返回后没有卡住的按键或框选；`F-Atk`/`F-Move` 恢复关闭 | `VC:appWillResignActive`、`VC:appDidEnterBackground`；`Touch:releaseAllInputs`；`IN:ra2_input_set_app_active`、`IN:ra2_input_release_all_keys` | 未验证；外接键盘按键在失活时统一释放，已在 8c27704 修复（Swift 部分未验证） |
| B2 | 切到后台约 30 秒后返回；再锁屏后解锁 | App 不崩溃；画面、声音和性能浮层恢复；FPS 恢复后没有异常巨大的值 | `VC:appDidBecomeActive`、`VC:stopPerfTimer`、`VC:startPerfTimer`；`RA2AudioEngine.swift:resumeIfNeeded` | 未验证 |
| B3 | 鼠标模式下切到后台再返回；触屏模式下重复一次 | 返回后保持切换前的输入设备模式；鼠标移动后光标正常；锁定状态与日志一致 | `VC:appDidBecomeActive`、`VC:viewDidAppear`；`Touch:pointerLockChanged` | 未验证 |
| B4 | 对局中拉下控制中心再关闭；触发一次音频中断 | 游戏画面继续响应，音频恢复 | `VC:appWillResignActive`；`RA2AudioEngine.swift:handleInterruption` | 未验证 |
| B5 | 缺少资产时启动，切到“文件”App 放入资产后返回 | 自动重新检查资产，通过后资产面板消失 | `VC:appDidBecomeActive`、`VC:recheckAssets`、`VC:showAssetProblems` | 未验证 |

## 6. 外接键盘

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| K1 | 对局中按字母键 `Q W E R K L X Z F P T D`，以及 Ctrl + 点击地面 | 对应游戏快捷键生效；Ctrl 松开后恢复 | `Touch:pressesBegan`、`Touch:pressesEnded`、`Touch:win32VK(for:)`；`IN:ra2_input_key_event` | 已验证（较早版本） |
| K2 | 按 Esc 打开局内菜单，点“继续”关闭；把镜头移离基地后按外接键盘 `H`；再按物理 `Home` 键 | Esc 能打开菜单；按 `H`（`0x48`，`CenterBase`）镜头回到己方基地；物理 `Home` 键（`VK_HOME` `0x24`，`LeftSidebarUp`）触发左栏上滚，不混映射为 `H` 且不误发功能键私有区 `WM_CHAR` | `Touch:handleKeyPresses`、`Touch:win32VK(for:)`、`Touch:win32Char(for:vk:)`；`VC:pressesBegan`；`IN:ra2_input_key_event`、`IN:vk_to_lparam_scan` | 未验证（真机待复测；`18930f6` 已补齐 US AT Set-1 扫描码 `lParam`、扩展键映射、Apple 功能键私有区 `WM_CHAR` 过滤与按键焦点兜底，Linux `aot-x86_64` `h_key` 实局与双架构单测已通过，见 T10 与第 8 节） |
| K3 | 连续按 Tab，再按方向键 | Tab 和方向键传到游戏；HUD 按钮不获得焦点，画面不卡顿 | `VC:shouldUpdateFocus(in:)`；`RA2HUDButton:canBecomeFocused` | 未验证 |
| K4 | 打开 `Bridge`，用外接键盘在 Host 中输入文字（含字母 `h`），分别通过 Save、Cancel 或下拉关闭表单后再按游戏快捷键（如 `H`、`Esc`、`Tab`） | 表单打开时按键只进入输入框，不触发背后游戏热键；任一方式关闭表单后 `touchView` 自动恢复 `firstResponder`，快捷键立即恢复给游戏（指针锁定下无需先触摸屏幕） | `VC:tapBridgeSettings`、`VC:isGameKeyInputActive`、`VC:restoreGameKeyFocus`、`VC:pressesBegan`；`Bridge:viewDidDisappear`；`Touch:handleKeyPresses` | 未验证（真机待复测；`18930f6` 已在 `4762025` 修复 `.formSheet` 关闭后焦点恢复与控制器按键兜底转发） |
| K5 | 按住 Shift 或方向键时切到后台，松开后再返回 | 返回后方向键和修饰键不再保持按下 | `IN:ra2_input_set_app_active`；`Touch:pressesCancelled`；`IN:ra2_input_release_all_keys` | 未验证；已在 8c27704 修复（Swift 部分未验证）（见第 8 节） |

## 7. 结算页

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| E1 | 自然打完一局（不要用 ESC 菜单放弃，否则可能不停留在结算页），查看结算页 | 显示标题、表头、玩家数据和“继续”按钮，文字不缺失 | `aot/runtime/win32_dialog.c`；见 [ra2-dialogs.md](ra2-dialogs.md) | 已验证（`777778e`）。当前版本建议复测 |
| E2 | 触屏模式下点“继续”；另一局用鼠标点“继续” | 两种方式都能关闭结算页并正常退出，不卡死；日志出现 `ra2_aot_run returned 0`，大厅中该任务标记完成 | `aot/runtime/win32_shim.c` 的 `ShowCursor` 处理；`Engine:launchMatch` | 已验证（较早期的 iPad 真机操作，`777778e`）。当前版本的鼠标操作未验证 |
| E3 | 退出结算页后不重启 App，从同一大厅再开一局 | 第二局正常进入，输入设备和光标工作正常 | `Engine:launchMatch` | 未验证 |

## 8. 历史问题修复记录与真机关注点

以下为代码审查与早期测试中定位的问题及截至 `main`（`18930f6`）的修复状态，均待用 `18930f6` iOS `full` IPA 在 iPad 真机复测确认：

1. **宿主光标浮层被 HUD 遮挡。** `VC:setupCanvasViews` 先添加光标浮层，之后 `VC:setupHUDOverlay` 添加状态文字、性能浮层和左侧按钮，所以这些 HUD 元素画在光标上面；资产面板也会移到最前。鼠标移到这些位置时光标可能被盖住。 **已在 `8c27704`（随 `0649c45` 合入）修复（真机待复测）。** 现在 `VC:viewDidLayoutSubviews` 和 `VC:showAssetProblems` 都会调用 `VC:keepCursorOverlayOnTop`，把光标浮层移到最上层。弹出的 Bridge 设置页仍会盖住它（见 S9）。
2. **未锁定时 hover 坐标可能偏旧。** `Touch:handleHover` 忽略 ended/cancelled，因此不更新 `hoverPoint`；这是为了避免迟到的 hover 把触屏切回鼠标。`Touch:handleIndirectScroll` 用 `hoverPoint` 发送滚轮，手指操作后若没有新的 hover，滚轮会落在旧位置。`hoverPoint` 初始值为 `(0, 0)`。 **已在 `8c27704`（随 `0649c45` 合入）修复（真机待复测）。** 现在 `Touch:handleIndirectScroll` 改用 `IN:ra2_input_get_cursor_screen_pos` 取得 HAL 当前光标的位置。
3. **只收到鼠标释放事件时不会切到鼠标。** `IN:ra2_input_mouse_button` 和 `IN:ra2_input_mouse_button_at_cursor` 只在按下时切到鼠标，避免锁定切换或断开连接时补发的释放造成误切换。
4. **手指点击 HUD 按钮不会切回触屏。** HUD 按钮是独立的 UIKit 按钮，不经过 `Touch:touchesBegan`；`VC:toggleInputMode`、`VC:tapHome`、`VC:tapBridgeSettings` 都不通知 HAL 这是手指输入。鼠标模式下用手指点 HUD，宿主光标会继续显示，直到手指碰到游戏画面。 **已在 `8c27704`（随 `0649c45` 合入）修复（真机待复测）。** 现在 `RA2HUDButton:touchesBegan` 在手指触摸时调用 `IN:ra2_input_note_touch`，切回触屏且不给游戏发消息；indirectPointer 不切换。
5. **锁定时用宿主光标点不到 HUD 按钮。** 锁定时 GCMouse 事件只发给 HAL（`Touch:lockedButton`），HUD 是原生 UIKit 按钮，需要触屏点击或未锁定状态下的系统指针点击才能触发。 **已在 `8c27704`（随 `0649c45` 合入）修复（真机待复测）。** 现在 `Touch:lockedButton` 通过 `IN:ra2_input_hud_mouse_button` 做命中测试，由 `VC:publishHUDRects` 提供按钮位置，由 `VC:activateHUDButton` 触发动作（见 M13）。
6. **App 失去活动时不释放外接键盘按键。** `IN:ra2_input_set_app_active` 只释放三个鼠标键，并把输入模式恢复为普通模式（释放该模式的修饰键）；`Touch:releaseAllInputs` 也只处理鼠标。若在后台松开了方向键、Shift 等键，可能残留按下状态。 **已在 `8c27704`（随 `0649c45` 合入）修复（真机待复测）。** 现在 `IN:ra2_input_set_app_active` 在失活时调用 `IN:release_all_keys_locked`，也可单独调用 `IN:ra2_input_release_all_keys`。
7. **同一批触摸混合手指和触控板时按第一个元素分类。** `Touch` 的四个触摸回调都用无序集合 `touches.first` 的类型决定整批事件的去向。若同一批同时包含直接触摸和 indirectPointer，可能把其中一类发到错误的路径。 **已在 `8c27704`（随 `0649c45` 合入）修复（真机待复测）。** 现在四个回调都先用 `Touch:split` 按每个触摸自己的类型分组（见 M14）。
8. **H 键 / `Home` HUD 回基地失效根因与修复。** `langmd.mix` / `ra2.mix` 内 `KEYBOARDMD.INI` 定义 `CenterBase=72`（无修饰 `'H'` `0x48`），而 `VK_HOME=36`（`0x24`）为 `LeftSidebarUp=36`。此前 iPad 上失效由三项原因叠加造成，**已在 `afa3537` 与 `4762025`（随 `18930f6` 合入）全部修复（双架构单测与 Linux `aot-x86_64` `h_key` 实局通过，真机待复测）**：
   - 早期联机模式（`0x55e420` → `WWKeyboardClass::To_ASCII` `0x54f450`）依赖 `MapVirtualKeyA` / `ToAscii`（已在 `afa3537` 补齐）；
   - 开启 `F-Atk` / `F-Move` 时 HAL 常驻按住 `VK_CONTROL` / `VK_MENU`，原 `VC:tapHome` 未退出战术模式导致 `WWKeyboardClass` 编码为 `Ctrl+H`（`0x248`）或 `Alt+H`（`0x448`），现改走 `IN:ra2_input_tap_command_key('H', 'h')` 原子退出粘滞模式并配合逐消息 `GetKeyState` 快照同步（见 T10）；
   - iPadOS 打开并关闭 `Bridge` `.formSheet` 弹窗不重调 `VC:viewDidAppear`，导致 `RA2TouchInputView` 丢失 `firstResponder`（指针锁定下尤甚），且外接键盘缺少扩展键值与 `lParam` 扫描码，现已补齐关闭回调焦点恢复、控制器 `pressesBegan/Ended/Cancelled` 兜底转发、扩展 HID 键值映射、Apple 功能键私有区 `WM_CHAR` 过滤及 US AT Set-1 扫描码（见 S7、K2、K4）。
9. **光标切换日志只记前 40 次。** `Cursor:refresh` 的 `[cursor]` 日志在 40 条后停止，长时间测试时后面的切换没有记录。
10. **菜单宿主光标反向注册与触屏软件光标隐藏。** 原 `RA2CursorQuery.c` 弱符号查询已移除，改为运行时初始化时调用 `ra2_input_set_cursor_state_provider()`。**已在 `0649c45` 与 `dc87f07`（随 `18930f6` 合入）落地（真机待复测）**：`aot/runtime/win32_shim.c:win32_init` 已完成提供器注册与合成 `WM_NCHITTEST`/`WM_SETCURSOR`，并经烘焙镜像逐字节核对确认后在 `aot/runtime/dispatch.c` 包装 `0x007b93f0`，于非鼠标态跳过 `WWMouseClass` 软件光标绘制且保持隐藏计数 `>= 0`（不影响 `CCToolTip` 提示，见 T1、M1、M2）。
11. **悬停提示（ToolTip）初始化、`WM_TIMER` 与静止 `WM_MOUSEMOVE` 去重。** 此前主窗口 `CreateWindowExA` 未派发 `WM_NCCREATE`/`WM_CREATE` 导致 `CCToolTip` 实例 `[0x00887368]` 为空，且持续非空队列可能饿死合成 `WM_TIMER`、亚像素 hover / `GCMouse` 微移同像素重复 `WM_MOUSEMOVE` 会反复重置 `0x54544950`（`1000 ms`）悬停计时器。**已在 `dc87f07` 与 `4762025`（随 `18930f6` 合入）修复（Linux `aot-x86_64` 实局悬停渲染已通过，真机待复测）**，见 M3、M4 与 [aot-cursor-tooltip-handoff.md](aot-cursor-tooltip-handoff.md)。
12. **Linux 系统光标可能重影。** `targets/linux/ra2_linux_sdl2.c` 没有调用 `SDL_ShowCursor`，系统光标一直显示。此项不影响 iPad，留作对照。
13. **结算页与 ShowCursor。** 历史修复依赖 ShowCursor 计数语义，后续改动不要修改该语义。
