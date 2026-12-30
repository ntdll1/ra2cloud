# AOT 运行时参考（ra2-aot）

红警 2 对战端（`gamemd-spawn.exe` + `HTEsport.dll`，`Ares=0` 官方图）脱离 Wine 的原生执行：离线烘焙 → 控制流发现 → x86-32 翻译成 C11 → 原生运行时执行。构建命令见 [env-setup.md](env-setup.md#4-烘焙与-lift)，联机验收见 [PROGRESS_ra2.md](PROGRESS_ra2.md)。

## 组成

| 部分 | 文件 | 说明 |
| --- | --- | --- |
| 烘焙 | `tools/bake_image.py`、`pe_utils.py` | 纯 Python。把 `HTEsport.dll` 的 `.ttopoo` 运行时 hook、`.data` CRT 跳转表初始化和重定位固化进镜像。输出 `gamemd_baked.bin`（`@0x00400000`，入口 `0x007cd80f`）、`htesport_baked.bin`（`@0x10000000`）、`manifest.json` |
| 烘焙 PE | `tools/build_runnable_pe.py` | 生成可在 Wine 下运行的 `gamemd-baked.exe` + `HTEsprtb.dll`，用于对照验证 |
| 控制流发现 | `tools/discover_cfg.py` | 递归下降 + 指针扫描 + `.text` 间接跳转表 + hook 续点，输出 `functions.json` |
| 翻译 | `tools/lift_c.py`、`lift_imm.py`、`lift_missing.py` | x86-32（含 x87、SSE/SSE2）翻译为 C11，默认 64 个分片（`lift_c.py --shards`） |
| 运行时 | `runtime/` | 加载器、分发器、guest 线程、Win32/COM HLE、x87、文件系统叠加层、库入口 |
| 上下文切换 | `runtime/ra2_ctx.h`、`ra2_ctx_ucontext.c`、`ra2_ctx_aarch64.S` | Linux 用 ucontext；aarch64 汇编后端由 `RA2_CTX_ASM` 启用 |

`runtime/Makefile` 目标：`all`、`release`、`test`（构建并跑 `--smoke`）、`test-aarch64`、`lib-test`、`lib-test-aarch64`、`ctx-test`、`ctx-test-aarch64`、`cpu-speed-test`（需要真实 lifted 库）、`clean`。`lib-test` 链接 `lifted_stub`，不需要游戏文件。

## 设计约束

- **确定性**：x87 80 位浮点用 Berkeley SoftFloat 3e（`SPECIALIZE_TYPE=8086-SSE`，`-DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN`），保证跨架构锁步一致。`1.0/3.0` 和 `sqrt(2)` 的 10 字节结果与原生 x87 逐位一致。
- **地址空间**：guest 使用 4 GB `MAP_NORESERVE` arena。烘焙镜像在 `ra2_dispatch_init()` 之前加载，避免覆盖 IAT stub。guest 线程栈从 `0x70000000` 分配，避开 `VirtualAlloc` 区间。
- **基本块去重**：`Lifter.lift_deduplicated()` 让每个 guest 地址只翻译一次，每个基本块只属于一个 owner 函数。owner 多入口时用 `switch (c->eip)`；跨 owner 跳转改为 `ra2_tail_jmp(c, target); return;`，由 `ra2_dispatch_loop()` 分发，宿主栈不增长。分发表 `HT_BITS=18`。`0x00409ff0` / `0x1001dbf0` 固定为独立根，避免绕过分发器的 HLE 钩子。
  - 效果：C 源码 252.3 → 76.6 MiB；x86_64 `libra2_lifted.a` 117.9 → 37.3 MiB，aarch64 124.6 → 40.0 MiB。
- **step1**（`61d4e82`，已合入）：`cpu_state.h` 的 ALU/标志位助手加 `RA2_HOT_INLINE`（always_inline）。x86_64 帧耗时 30.15 → 28.40 ms。
- **step2**（`4708fae`，只在 `wip/aot`，未合入）：dispatch 哈希表合并为 `ht_slot_t ht[]`，加 4096 项直接映射前置缓存。帧耗时 28.68 ms，相对 step1 在噪声内，无收益。原因未查。
- **协作式线程**：所有 guest 线程在调用 `ra2_aot_run()` 的线程内调度。音频流线程由 `CreateThread(0x004095b0)` 创建；修复前它从不运行，导致语音和音效循环。
- **HTEsport.dll CRT 初始化**：`ra2_aot_run()` 在进入游戏前调用 `0x1003499f`（`__security_init_cookie`）和 `0x100340fb`（`dllmain_crt_dispatch`，`DLL_PROCESS_ATTACH`）。不调用用户 `DllMain`（`0x1001e0e0`），因为 hook 已烘焙。修复前结算时在 `fn_10002170` 的 `std::map` 中死循环。
- **音频退出**：`0x00409ff0` 原来忙等而不让出，已替换为协作式 HLE。
- **Win32 消息与套接字**：`SendMessageA/W` 同步调用已注册的 WndProc，`PostMessageA/W` 进入投递队列。`WSAAsyncSelect` 在 `PeekMessageA`/`GetMessageA` 中以零超时 poll 套接字，投递 `FD_READ`（recv/recvfrom 后重新使能）和 `FD_WRITE`（启用时一次，send/sendto 返回 `WSAEWOULDBLOCK` 后再使能）。
- **present 回调**：`on_video_present()` 只做统计、转储并调用宿主回调。让出和停止检查放在 `ra2_video_present()` 返回之后（`com_hle.c` 的 `present_dds_to_hal()`）。修复前在回调内停止会 `longjmp` 跳出，`callback_held` 残留，每局泄漏约 3 MB 视频缓冲。宿主串接的回调必须正常返回，不能在回调内让出或跳出。

## 库入口 `runtime/ra2_aot.h`

- 宿主先 `ra2_hal_init()`，再在专用线程（栈 ≥ 8 MB）上阻塞调用 `int ra2_aot_run(const ra2_aot_config_t *cfg)`。库不初始化、不关闭 HAL，也不碰 SDL2。
- 配置：`struct_size`、`game_dir`、`baked_dir`、`user_dir`、`command_line`、`video_width`、`video_height`、`flags`（保留，置 0）。
- `command_line == NULL` 时默认 `gamemd-spawn.exe -SPAWN`。`g_exe_path` 为 `C:\HTRA2Game\gamemd-spawn.exe`。
- 返回值：`>= 0` guest 退出码；`-1` 配置错误；`-2` 并发重入（已有一局在运行）；`-3` arena 映射失败；`-4` baked 加载失败；`-5` guest 致命错误。
- 同一进程可以顺序多次调用 `ra2_aot_run()`。返回前回收 arena、句柄、套接字、协程栈和 HAL 音频缓冲，并清理 HAL 输入队列。连续 5 局验收：第 2–5 局堆在用量恒为 7,871,392 B，FD 恒为 3。
- `ra2_aot_request_stop(exit_code)` 可从任意线程调用。停止标志在 PeekMessage/GetMessage、Sleep/Wait、Flip/Present、`switch_to_scheduler()` 恢复点、每次 Win32 IAT 调用以及每 256 次 guest 分发时检查；后两处只检查标志，不让出线程。`ra2_aot_run()` 开始时会清除此前的停止请求。
- guest 致命错误若发生在协程栈或调度器栈上，先切回宿主栈再返回 -5，进程不退出。
- `uint32_t ra2_aot_peek_u32(uint32_t va)`：只读、无锁，读运行中 guest 的 32 位值；未运行时返回 0。`0xA8ED84` 是 `CurrentFrame`，用于算逻辑 fps。
- **约定**：`ra2_aot_run()` 运行期间宿主不能调用 `ra2_video_set_present_callback`，否则会破坏库内回调串接，返回时还会被旧回调覆盖。
- 库对象不调用 `exit`/`abort`/`_exit`。检查：`nm <obj>/rt_*.o | grep -E ' U (exit|abort|_exit)$'`，只有 Linux 薄壳 `rt_loader.o` 引用 `_exit`。

### 文件系统叠加层 `runtime/ra2_fs.[ch]`

- 读：先 `user_dir`，再 `game_dir`，查找不区分大小写。
- 写（写权限、CREATE_NEW/CREATE_ALWAYS/OPEN_ALWAYS/TRUNCATE_EXISTING）、删除、建目录：落到 `user_dir`。以写方式打开 `game_dir` 中已有的文件时先复制到 `user_dir`。
- `user_dir` 为 NULL 时等于 `game_dir`。`baked_dir` 只读。
- 以 `/` 开头的宿主绝对路径不经过叠加层。
- 删除只存在于 `game_dir` 的文件返回 `ERROR_ACCESS_DENIED`；删除 `user_dir` 中的副本后，`game_dir` 的同名文件会重新可见（没有 whiteout）。
- 联机结算时 `stats.dmp` 只写在 `user_dir`（旧机器实测）。

### Linux 薄壳 `runtime/loader.c`

- 参数：`--baked-dir`、`--game-dir`、`--user-dir`、`--cmdline`、`--max-seconds`、`--sdl2`、`--window-size`、`--dump-frames`、`--dump-last-frame`、`--no-sdl2`、`--smoke`、`--no-audio`、`--trace-iat`。环境变量 `RA2_BAKED_DIR`、`RA2_GAME_DIR`、`RA2_USER_DIR`。
- `--max-seconds` 通过 SIGALRM 调用 `ra2_aot_request_stop(0)`。
- 停止请求发出 5 秒后 `ra2_aot_run()` 仍未返回时，watchdog 打印摘要并以 142 退出。
- 库的负返回值映射为退出码 `128 + (-返回值)`。
- `RA2_LOG`：不设置时静默。类别 `file,video,iat,wsock,com,thread,stats,input,diag`，或 `all`。`diag` 记录资源和对话框桩调用、`ExitProcess`、DirectSound 缓冲的创建/播放/停止/释放，以及主线程两个调度点间隔超过 200 ms 的情况。`input` 逐条打印鼠标（0x0200–0x020E）和键盘（0x0100–0x0109）消息。iPad 宿主默认设为 `stats,video,file,thread,input,diag`。

单机战场示例：

```bash
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy qemu-aarch64 -L /usr/aarch64-linux-gnu \
  /workspace/ra2-build/bin/aarch64/ra2_aot_runner \
  --baked-dir /workspace/ra2-build/baked --sdl2 --window-size 1024x768 \
  --game-dir <game> --user-dir <user> --cmdline "gamemd-spawn.exe -SPAWN" \
  --max-seconds 45 --dump-last-frame /tmp/ra2_last.ppm
```

## 已知问题与坑

- `lift_missing.py` 必须在 `lift_imm.py` 之后运行，否则 `shard_imm` 中的跳转表不闭合（曾出现未映射跳转 `0x00409f7d`）。
- 找不到 `LIFTED_LIB` 时会静默链接 `lifted_stub`，见 [env-setup.md](env-setup.md#链接-runner)。
- **结算时卡死（`a6d4fd1` 已修复，之前的版本都有）**：写统计数据时 `fn_006c7bb1` 调用测 CPU 主频的 `fn_005cafc0`。计时器频率报为 1 GHz，“纳秒差 × 100000”在差值达到 42.95 微秒后溢出 32 位，换算结果可能为 0，在 `0x5cb0d1` 触发整数除零。现象是没有 `stats.dmp`、进程不退出、占满一个核。2026-12-29 的 0-OOS 重跑中 aarch64（qemu）端出现；真机上是否遇到过**未验证**。修复：`dispatch.c` 让 `fn_005cafc0` 固定返回 2000；静态分析显示该值只用于统计和显示。回归测试：`make -C ra2-ipad/runtime cpu-speed-test [ARCH=aarch64] LIFTED_LIB=<libra2_lifted.a>`。
- 整数除零（`103b32a`）：以前只设置 `halted` 和退出码 `0xC0000094`，表现为静默卡死。现在 `ra2_divide_by_zero` 打印 `[DIV0]` 日志（eip 是最近一次调度入口或返回地址）并以致命错误结束；旧的预编译 lifted 库在下一次进入运行时时同样处理。回归测试 `runtime/tests/test_ra2_div_zero.c`。
- `CopyFileA` 在 IAT 中但未实现，调用会走未实现 IAT 的致命错误（-5）。没有 `MoveFile*`。
- 网络握手等待期间不响应停止请求：此前 `ra2_aot_run()` 5 秒内不返回，薄壳以 142 退出。静态排查：握手等待循环 `0x684370`（超时固定 600 tick，约 9.6 秒）每轮经 `0x54f000` 和 `0x48d080` 调用 `PeekMessageA`，本身会检查停止；但首个 UDP 包是加载进度包，在场景加载 3% 时（`0x687594`）就发出，两次进度更新之间的加载代码不经过让出点。因此停止请求可能落在加载阶段，这一点**未验证**。现在每次 Win32 IAT 调用和每 256 次 guest 分发都会检查停止标志，单测 `runtime/tests/test_ra2_stop_poll.c`。复现：`python3 ra2-ipad/tools/test_handshake_stop.py --runner <路径>`（aarch64 加 `--arch aarch64`，`--dump-after` 抓调用栈），尚未用真实 runner 跑过。
- SIGALRM 处理器现在调用 `ra2_aot_request_stop_async()`，只设置原子标志，不再锁 HAL 输入互斥锁。
- 薄壳的 `g_sig_cpu` 库化后没有赋值，SIGSEGV 诊断中的 eip/esp 显示为 0。
- 包含 `ra2_log.h` 等头文件之前要先 `#define _GNU_SOURCE`。
- `--max-seconds` 长跑：修复前有一次 360 秒未自行退出，之后同版本重跑正常，未稳定复现。恢复点停止检查和 5 秒兜底加入后，没有重跑 360 秒长测，**未验证**。
- `lift_c.py` 生成的条件判断有多余括号（如 `if ((c->sf == c->of))`）；`lift_imm.py` 单线程，约 15.5 分钟、3.7 GB RSS。

## 灰熊坦克不开炮（未解决）

现象（真机 aarch64，skirmish）：敌我双方灰熊都不开火，攻击光标正常，下攻击令无效；光棱坦克、美国大兵正常攻击。Wine 下灰熊会开炮，所以问题在我们这边。

已排除：
- 输入命令路径：触摸先发 MOUSEMOVE 再按键，攻击准星正确。
- HT mod 规则：Wine 下正常。

注意：现有双架构 0-OOS 回归地图大概率没有灰熊，覆盖不到这条路径。

x86_64 AOT 在 box 上的复现没有结论，aarch64 未跑。当时框选成功，Ctrl+点地面后单位移动，未见开炮；但光标一直是绿色十字，按 Esc 也没弹菜单。独立 SDL 程序能收到 Ctrl 和 Esc，所以怀疑 runner 侧键盘事件（`ra2_linux_sdl2.c` → `ra2_input_key_event`）或焦点问题，强制开火被当成了移动。**未验证**。复现脚本 `/workspace/aot-nofire/` 和真机日志 `/workspace/ra2docs/device-logs/2248/` 已丢失。

下一步：
1. 确认 Ctrl/Esc 是否进入 `ra2_input_key_event`；用 `RA2_LOG=input` 看 `[input]` 日志。
2. 键盘不通时，改用“选中灰熊后点敌方单位”直接攻击，或等 AI 进攻看自动还击。
3. x86_64 能开火：用 qemu 跑 aarch64 对比，重点查 softfloat 三角/开方、`ra2_ctx_aarch64.S`、跨架构行为不同的 UB（移位、有符号溢出、浮点转整数越界：x86 `cvttsd2si` 返回 `0x80000000`，aarch64 饱和）。这些是猜测，**未验证**。
   x86_64 也不开火：查 105mm/Cannon 弹道函数的 lift。
4. 用同一 ini、无输入分别跑 x86_64 和 aarch64，按 `CurrentFrame`（`ra2_aot_peek_u32(0xA8ED84)`）对比状态，找首个分歧。

### 静态排查（2026-12-30）

- `lift_c.py` 已修复两处 x87 翻译错误，需要重新 lift。回归测试：`python3 ra2-ipad/runtime/tests/test_lift_x87.py`（需要 capstone 5.0.7）。
  - capstone 5 把 `fxch st(i)` 报告为两个操作数 `(st(0), st(i))`，旧代码因此一律生成 `x87_fxch(c, 1)`。
  - 不弹栈的 `ficom` 执行后，`st(0)` 被替换成比较用的整数。
  - 游戏里是否执行到这些指令、是否就是灰熊不开炮的原因，**未验证**。
- 此前运行时没有实现 Win32 对话框：`FindResourceA`/`LoadResource`/`LockResource` 和 `DialogBoxParamA` 固定返回 0，`CreateDialog*ParamA` 未实现，子窗口、`Get/SetWindowLongA`、`SetTimer` 都是桩。反汇编确认游戏在 `0x622650` 统一创建对话框，`FindResourceA` 返回 0 就放弃；局内菜单（模板 181，`0x4f10e0`）、外交菜单（115，`0x6586d0`）和结算页（264，`0x5c9720`）都经过这里。结算页先画背景再创建对话框，与“一闪而过”吻合。
- `runtime/win32_dialog.c`（`26cac40`、`651753e`）实现了 `.rsrc` 读取（`FindResourceA` 只放行对话框资源）、非模态对话框、子窗口、子类化、消息分发、重绘、定时器和勾选框，已加入 `build_xcframework.sh`。`RA2_AUTO_DISMISS_SCORE=1`（`e51ed49`，默认关闭）只认模板 264，在 `ShowWindow` 时自动发 `WM_COMMAND 0x6d1`（lParam 为按钮句柄）。真实游戏和 iOS 编译**未验证**。调用细节见 [ra2-dialogs.md](ra2-dialogs.md)。未完成的审查修复在 `wip/hal-fixes` 的 `91b1097`。
- 弹道求解函数 `0x48a9d0` 在 `0x48aa4e` 有一条 `fxch st(2)`，由开火路径 `0x6fed21` 经 `0x48a8d0` 调用。按旧的错误翻译模拟，高度差不大于 0 时判别式为负、求解失败。游戏内效果**未验证**。
- DirectSound：游戏的音频通道都用约 1 秒的循环环形缓冲（4 块，每块约 240 ms），由音频线程 `0x4095b0` 补数据并在播完时停止。销毁通道（`0x402550`）前会先停止，换格式重建缓冲（`0x402720` → `0x40a340`）只在未播放时进行，所以“释放后继续播放”不太像是重复播放的原因。
  - 音频线程只在主线程让出时运行，而主线程只在消息泵、Sleep/Wait、`SwitchToThread` 和 present 处让出。主线程长时间不让出时，环形缓冲会重播旧数据。
  - 对局结束时游戏用 `0x48d080` 忙等音频：胜负判定后等语音（`0x4f8649`、`0x4f8772`，最多约 1.9 秒），进结算页前等音量淡出（`0x4070b0`，最多 1 秒）和语音（`0x68577a`、`0x685f06`，最多约 4.8 秒）。战役和遭遇战（GameMode 0/5）下 `0x48d080` 不取消息也不 Sleep，音频线程得不到运行；联机（3/4）下它会取消息。
  - `dispatch.c` 现在在这些等待循环调用 `0x48d080` 时每 5 ms 让出一次，其他调用点不变，不需要重新 lift。回归测试 `runtime/tests/test_ra2_audio_wait.c`。这是否消除了结束音效重复，**未验证**。
  - `com_hle.c` 现在在缓冲 `Release` 到 0 时停止并回收 HAL 缓冲。此前每次换格式都会泄漏一个，HAL 上限 32 个用完后新缓冲没有声音。回归测试 `runtime/tests/test_ra2_dsound.c`。
  - 游戏在同一帧请求两次失败语音，但语音队列 `0x752480` 会去重（**未验证**）。
- iPad 宿主只在 `stopAll()` 中请求停止，正常结束时是等 `ra2_aot_run()` 自己返回。

## 其他待办

- step2 无收益原因：用 perf record 查。猜测原哈希本就接近一次命中，`ra2_dispatch_loop` 的开销主要是循环和间接调用本身。**未验证**。
- 性能热点（旧机器 perf 数据，文件已丢失）：x87/softfloat 约 9.7%，未解析 libc 约 6.9%，lifted 热点函数（如 `fn_00491820`）。优化方向：直接调用代替查表、寄存器局部化、按需计算标志位；每步用逐帧状态哈希和双架构 0-OOS 回归验证。
- aarch64 在 box 上靠 qemu 运行，帧耗时数据没有参考意义，未测。
