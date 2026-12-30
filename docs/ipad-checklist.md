# iPad 真机核对清单：输入、HUD、设置页与性能浮层

基准：`wip/integration`（`cd52a34`）。本清单只根据代码和现有文档整理，编写时没有重新编译，也没有上真机。
当前 integration 还没有合入 ra2-aot 的 `wip/aot-menu-cursor` 和 `wip/aot-hover-tooltips`，依赖这两项的条目已单独标出。

## 使用说明

- 状态含义：
  - **未验证**：还没有在当前代码的 iPad 真机上核对。括号里注明的 HAL 单测或 Linux 实测不能代替真机结果。
  - **已验证**：现有文档记录过 iPad 真机结果。早期版本的结果只代表当时的版本，仍建议在当前包上复测。
  - **已知问题**：代码上或历史记录中存在异常或缺口，见第 8 节。
- 使用 `mode=full` 构建的包装到 iPad，准备鼠标、触控板和外接键盘。日志在“文件”App → RA2iPad → `Documents/` 下：`ra2_host.log`（`[ptr]`、`[cursor]`）和 `ra2_runtime.log`（`[input]`）。不要把日志或资产提交进仓库，也不要在记录里贴 Token。
- 指针锁定状态看宿主日志里的 `pointer lock changed: locked=`。根视图的 `prefersPointerLocked` 恒为 true，未锁定路径只在系统没有实际锁定时出现。记录实际观察到的状态；如果整个测试过程都是锁定的，未锁定条目记为未能测试。
- 路径缩写：`VC` = `targets/ipad/app/Sources/App/RA2GameViewController.swift`；`Touch` = `targets/ipad/app/Sources/Input/RA2TouchInputView.swift`；`Cursor` = `targets/ipad/app/Sources/Metal/RA2HostCursorOverlayView.swift`；`Engine` = `targets/ipad/app/Sources/App/RA2EngineController.swift`；`Bridge` = `targets/ipad/app/Sources/Bridge/RA2BridgeSettingsViewController.swift`；`IN` = `aot/hal/ra2_hal_input.c`。其余未写完整路径的 Swift 文件和 `RA2AOTShim.c` 位于 `targets/ipad/app/Sources/` 的对应子目录。

## 1. 触屏模式

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| T1 | 重启 App，不碰鼠标，只用手指操作，包括建造栏和单位；再在鼠标模式下用鼠标悬停显示出提示后，用手指按下 | 启动即为触屏模式；没有宿主光标和悬停提示；鼠标模式下按下手指后，光标和提示立即消失 | `Engine:startHAL`；`IN:ra2_input_touch_event`、`IN:ra2_input_get_host_cursor_overlay`；`Cursor:refresh` | 未验证（HAL 单测覆盖光标逻辑）。提示的抑制依赖 ra2-aot `wip/aot-hover-tooltips` |
| T2 | 只连接鼠标，不移动、不点击 | 保持触屏模式，不显示指针 | `Touch:attachMouse`、`Touch:pointerLockChanged` | 未验证 |
| T3 | 单指轻点一个单位，再轻点空地；分别试画面中央和游戏画面靠近左右边缘的位置 | 第一次选中单位，第二次下达移动命令；抬起时触发，位置与手指一致 | `Touch:touchesBegan`、`Touch:touchesEnded`、`Touch:dispatchTouches`；`IN:ra2_input_touch_event`；`aot/hal/ra2_hal_video.c:ra2_video_screen_to_game` | 已验证（较早版本，iPad 9）。当前版本建议复测 |
| T4 | 单指从空地拖过一组单位后抬起 | 出现框选，框内己方单位被选中；移动不到 10 pt 仍按轻点处理 | `IN:ra2_input_touch_event` | 未验证（当前版本） |
| T5 | 双指同时快速轻点后抬起；再双指按住并拖动 | 双指轻点相当于右键（取消选择）；双指拖动相当于右键拖动；默认不缩放或平移宿主画面 | `IN:ra2_input_touch_event`；`Touch:split` | 未验证 |
| T6 | 选中攻击单位，单指按住地面不动约 0.5 秒以上，再抬起 | 保持约 450 ms 时发出一次 Ctrl + 左键强制攻击；抬起时不再追加普通点击 | `IN:ra2_input_tick`；`aot/hal/ra2_hal.c:ra2_hal_tick`；`RA2MetalView.swift:draw(in:)` | 未验证 |
| T7 | 点击右上角菜单；从顶边或底边轻扫一次 | 右上角菜单可点开；单次边缘轻扫不直接拉出通知中心或控制中心，第二次才触发系统手势 | `VC:preferredScreenEdgesDeferringSystemGestures`；`VC:viewDidAppear` | 已验证（较早版本：不触发系统手势）。右上角和菜单曾有问题，已修复，当前版本需复测 |
| T8 | 查看并逐个点左侧中间的 HUD 按钮：`F-Atk`、`F-Move`、`Home`、`Bridge` | 从上到下显示这 4 个按钮，位于安全区内；点 HUD 不会同时向下面的游戏画面发送点击 | `VC:setupHUDOverlay` | 未验证（较早版本的 HUD 按钮数量不同） |
| T9 | 选中单位，点 `F-Atk`，连续两次点击地面；再点一次 `F-Atk`。同样测 `F-Move` | 开启时按钮变橙色并保持，点击为强制攻击 / 强制移动；再次点击恢复普通模式；两者互斥 | `VC:toggleInputMode`、`VC:updateModeButtonStyles`；`IN:ra2_input_set_mode` | 已验证（较早版本的基础功能）。当前开关式实现真机未验证 |
| T10 | 把镜头移离基地，点 `Home` | 镜头回到己方基地；只发送一次 H 键按下和抬起 | `VC:tapHome` | 已知问题：文档记录过 H 键消息已送达但回基地无效，原因未知 |
| T11 | 鼠标模式下用手指点一个 HUD 按钮 | 切到触屏模式，光标隐藏；只触发该按钮 | `VC:toggleInputMode`；`Touch:touchesBegan`；`RA2HUDButton:touchesBegan`；`IN:ra2_input_note_touch` | 未验证；已在 8c27704 修复（Swift 部分未验证）（见第 8 节） |
| T12 | 进入对局，手指轻点战场空地后抬起；再单指拖动框选后抬起。可用 1024×768 以及其他分辨率 | 每次抬起后，光标停到右侧栏顶部的旗子区。1024×768 下游戏坐标为 (935,121)；其他分辨率为 (游戏宽度−89,121) | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证；只有 1024×768 有 ra2-aot 的 Wine 基线，其他分辨率未验证 |
| T13 | 光标停到旗子区后等待 3 秒以上，不要碰屏幕和鼠标 | 画面不卷屏，不会持续漂移 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证 |
| T14 | 光标停到旗子区后等待 3 秒以上，并观察之前触摸单位留下的提示 | 旗子区不出提示，之前的单位提示消失 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证 |
| T15 | 用手指点一下右侧栏顶部的旗子区 | 记录是否触发任何操作，例如选中单位、下达命令或打开菜单 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证 |
| T16 | 指针锁定时，手指轻点战场后，不要再碰屏幕，稍微移动鼠标或触控板 | 切到鼠标后，光标从最后的触点继续移动，而不是从旗子区开始 | `IN:ra2_input_touch_park_default_for`、`IN:ra2_input_set_touch_park`；`Engine:syncTouchPark` | 未验证（HAL 单测覆盖） |

## 2. 鼠标 / 触控板模式

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| M1 | 移动鼠标；依次打开主菜单（如有）、局内菜单、游戏控制、外交菜单，最后到结算页 | 这些界面显示一个宿主光标；箭头尖端（左上角）对准实际点击的控件；系统指针隐藏，没有双光标。IDC_WAIT 时显示沙漏，其余显示箭头 | `Cursor:refresh`、`Cursor:applyShape`；`IN:ra2_input_get_host_cursor_overlay`；`aot/hal/ra2_hal_video.c:ra2_video_game_to_screen`；`Touch:pointerInteraction(_:styleFor:)`；`VC:keepCursorOverlayOnTop` | 未验证，依赖 ra2-aot `wip/aot-menu-cursor`。当前 integration 的宿主光标默认隐藏，`ra2_host.log` 会记录 `runtime exports ra2_cursor_get_state=0` |
| M2 | 关闭菜单回到战场，把鼠标移到不同地形和单位上 | 游戏自己画光标时宿主光标隐藏；任何时刻只有一个光标 | `IN:ra2_input_set_cursor_state_provider`（由运行时注册）；`IN:ra2_input_get_host_cursor_overlay` | 未验证，依赖 ra2-aot `wip/aot-menu-cursor`；游戏自绘光标时是否总会把 ShowCursor 计数降到 0 以下也未验证 |
| M3 | 把鼠标移到建造栏的建筑或单位图标上 | 立即显示该项目的名称和价格 | `IN:ra2_input_mouse_move`、`IN:ra2_input_mouse_move_relative` | 未验证，依赖 ra2-aot `wip/aot-hover-tooltips` |
| M4 | 把鼠标停在一个单位上不动约 2 秒；再移到另一个单位 | 约 2 秒后显示单位名称；移开后提示消失或更新 | `IN:ra2_input_mouse_move`、`IN:ra2_input_mouse_move_relative` | 未验证，依赖 ra2-aot `wip/aot-hover-tooltips` |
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
| S5 | 点 `Bridge`；改一个字段后点 Cancel 再打开；然后保存合法值，重启 App | Cancel 不保存；保存后重启仍保留；Token 输入框隐藏内容 | `VC:tapBridgeSettings`；`Bridge:cancelTapped`、`Bridge:saveTapped` | 未验证。App 初始端口 18080，局域网大厅默认 16080，Docker 大厅默认 6080 |
| S6 | 在 `Bridge` 中分别输入带 `http://` 的 Host，以及端口 `0`、`65536`，并保存 | 表单不关闭，显示红色错误提示 | `Bridge:saveTapped` | 未验证 |
| S7 | 对局进行中打开 `Bridge` 保存配置；关闭表单返回游戏 | 当前对局不受影响，配置在本局结束上报后生效；返回后键盘和鼠标仍可用 | `Engine:updateBridgeConfig`；`VC:viewWillDisappear`、`VC:viewDidAppear` | 未验证 |
| S8 | 把 iPad 从一侧横屏翻到另一侧横屏，再点游戏控件 | 画面保持横屏；点击和宿主光标位置仍准确 | `VC:viewWillTransition(to:with:)`；`RA2MetalView.swift:syncViewportBounds` | 未验证 |
| S9 | 鼠标模式下显示宿主光标，打开 `Bridge` 设置页（另一个视图控制器）。在设置页里分别用鼠标和触屏点输入框、输入内容，再分别用取消和保存关闭；关闭后移动鼠标 | 设置页打开时宿主光标浮层会被设置页盖住，这是当前的层级情况；设置页内鼠标和触屏都能正常操作，点击位置准确。关闭设置页后，鼠标模式下宿主光标恢复显示，只有一个光标，位置准确；触屏模式下不显示光标 | `VC:tapBridgeSettings`、`VC:viewWillDisappear`、`VC:viewDidAppear`、`VC:keepCursorOverlayOnTop`；`Cursor:refresh`；`Touch:pointerLockChanged` | 未验证 |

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
| K2 | 按 Esc 打开局内菜单，点“继续”关闭；按 H | Esc 能打开菜单；H 的行为记录下来 | `Touch:win32VK(for:)` | 未验证（当前版本）；H 见 T10 |
| K3 | 连续按 Tab，再按方向键 | Tab 和方向键传到游戏；HUD 按钮不获得焦点，画面不卡顿 | `VC:shouldUpdateFocus(in:)`；`RA2HUDButton:canBecomeFocused` | 未验证 |
| K4 | 打开 `Bridge`，用外接键盘在 Host 中输入文字，关闭表单后再按游戏快捷键 | 表单打开时文字进入输入框，不影响游戏；关闭后快捷键恢复给游戏 | `VC:tapBridgeSettings`、`VC:viewDidAppear`；`Touch:pressesBegan` | 未验证 |
| K5 | 按住 Shift 或方向键时切到后台，松开后再返回 | 返回后方向键和修饰键不再保持按下 | `IN:ra2_input_set_app_active`；`Touch:pressesCancelled`；`IN:ra2_input_release_all_keys` | 未验证；已在 8c27704 修复（Swift 部分未验证）（见第 8 节） |

## 7. 结算页

| 编号 | 操作步骤 | 预期结果 | 代码位置 | 当前状态 |
| --- | --- | --- | --- | --- |
| E1 | 自然打完一局（不要用 ESC 菜单放弃，否则可能不停留在结算页），查看结算页 | 显示标题、表头、玩家数据和“继续”按钮，文字不缺失 | `aot/runtime/win32_dialog.c`；见 [ra2-dialogs.md](ra2-dialogs.md) | 已验证（`777778e`）。当前版本建议复测 |
| E2 | 触屏模式下点“继续”；另一局用鼠标点“继续” | 两种方式都能关闭结算页并正常退出，不卡死；日志出现 `ra2_aot_run returned 0`，大厅中该任务标记完成 | `aot/runtime/win32_shim.c` 的 `ShowCursor` 处理；`Engine:launchMatch` | 已验证（较早期的 iPad 真机操作，`777778e`）。当前版本的鼠标操作未验证 |
| E3 | 退出结算页后不重启 App，从同一大厅再开一局 | 第二局正常进入，输入设备和光标工作正常 | `Engine:launchMatch` | 未验证 |

## 8. 发现的问题与已知风险

以下问题只记录，本次没有修改代码。除注明外，均为阅读代码所得，未在真机复现。

1. **宿主光标浮层被 HUD 遮挡。** `VC:setupCanvasViews` 先添加光标浮层，之后 `VC:setupHUDOverlay` 添加状态文字、性能浮层和左侧按钮，所以这些 HUD 元素画在光标上面；资产面板也会移到最前。鼠标移到这些位置时光标可能被盖住。 **已在 8c27704 修复（Swift 部分未验证）。** 现在 `VC:viewDidLayoutSubviews` 和 `VC:showAssetProblems` 都会调用 `VC:keepCursorOverlayOnTop`，把光标浮层移到最上层。弹出的 Bridge 设置页仍会盖住它（见 S9）。
2. **未锁定时 hover 坐标可能偏旧。** `Touch:handleHover` 忽略 ended/cancelled，因此不更新 `hoverPoint`；这是为了避免迟到的 hover 把触屏切回鼠标。`Touch:handleIndirectScroll` 用 `hoverPoint` 发送滚轮，手指操作后若没有新的 hover，滚轮会落在旧位置。`hoverPoint` 初始值为 `(0, 0)`。 **已在 8c27704 修复（Swift 部分未验证）。** 现在 `Touch:handleIndirectScroll` 改用 `IN:ra2_input_get_cursor_screen_pos` 取得 HAL 当前光标的位置。
3. **只收到鼠标释放事件时不会切到鼠标。** `IN:ra2_input_mouse_button` 和 `IN:ra2_input_mouse_button_at_cursor` 只在按下时切到鼠标，避免锁定切换或断开连接时补发的释放造成误切换。
4. **手指点击 HUD 按钮不会切回触屏。** HUD 按钮是独立的 UIKit 按钮，不经过 `Touch:touchesBegan`；`VC:toggleInputMode`、`VC:tapHome`、`VC:tapBridgeSettings` 都不通知 HAL 这是手指输入。鼠标模式下用手指点 HUD，宿主光标会继续显示，直到手指碰到游戏画面。 **已在 8c27704 修复（Swift 部分未验证）。** 现在 `RA2HUDButton:touchesBegan` 在手指触摸时调用 `IN:ra2_input_note_touch`，切回触屏且不给游戏发消息；indirectPointer 不切换。
5. **锁定时用宿主光标点不到 HUD 按钮。** 锁定时 GCMouse 事件只发给 HAL（`Touch:lockedButton`），HUD 是原生 UIKit 按钮，需要触屏点击或未锁定状态下的系统指针点击才能触发。 **已在 8c27704 修复（Swift 部分未验证）。** 现在 `Touch:lockedButton` 通过 `IN:ra2_input_hud_mouse_button` 做命中测试，由 `VC:publishHUDRects` 提供按钮位置，由 `VC:activateHUDButton` 触发动作（见 M13）。
6. **App 失去活动时不释放外接键盘按键。** `IN:ra2_input_set_app_active` 只释放三个鼠标键，并把输入模式恢复为普通模式（释放该模式的修饰键）；`Touch:releaseAllInputs` 也只处理鼠标。若在后台松开了方向键、Shift 等键，可能残留按下状态。 **已在 8c27704 修复（Swift 部分未验证）。** 现在 `IN:ra2_input_set_app_active` 在失活时调用 `IN:release_all_keys_locked`，也可单独调用 `IN:ra2_input_release_all_keys`。
7. **同一批触摸混合手指和触控板时按第一个元素分类。** `Touch` 的四个触摸回调都用无序集合 `touches.first` 的类型决定整批事件的去向。若同一批同时包含直接触摸和 indirectPointer，可能把其中一类发到错误的路径。 **已在 8c27704 修复（Swift 部分未验证）。** 现在四个回调都先用 `Touch:split` 按每个触摸自己的类型分组（见 M14）。
8. **H 键 / Home 回基地曾无效。** 文档记录 H 键消息完整送达，但回基地不生效，原因未知。见 [ra2-hal.md](ra2-hal.md)。
9. **光标切换日志只记前 40 次。** `Cursor:refresh` 的 `[cursor]` 日志在 40 条后停止，长时间测试时后面的切换没有记录。
10. **光标状态改为由运行时反向注册。** 原先 `RA2CursorQuery.c` 用弱引用查找运行时符号，iOS 模拟器链接失败，该文件已移除。现在由运行时在初始化时调用 `ra2_input_set_cursor_state_provider()`；运行时注册之前，宿主光标保持隐藏。运行时侧的注册由 ra2-aot 实现，未验证。
11. **Linux 系统光标可能重影。** `targets/linux/ra2_linux_sdl2.c` 没有调用 `SDL_ShowCursor`，系统光标一直显示。此项不影响 iPad，留作对照。
12. **结算页与 ShowCursor。** 历史修复依赖 ShowCursor 计数语义，后续改动不要修改该语义。
