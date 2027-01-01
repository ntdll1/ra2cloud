# AOT 运行时参考（ra2-aot）

红警 2 对战端（`gamemd-spawn.exe` + `HTEsport.dll`，`Ares=0` 官方图）脱离 Wine 的原生执行：离线烘焙 → 控制流发现 → x86-32 翻译成 C11 → 原生运行时执行。构建命令见 [env-setup.md](env-setup.md#4-烘焙与-lift)，联机验收见 [PROGRESS_ra2.md](PROGRESS_ra2.md)。

## 组成

| 部分 | 文件 | 说明 |
| --- | --- | --- |
| 烘焙 | `aot/tools/bake_image.py`、`pe_utils.py` | 纯 Python。把 `HTEsport.dll` 的 `.ttopoo` 运行时 hook、`.data` CRT 跳转表初始化和重定位固化进镜像。输出 `gamemd_baked.bin`（`@0x00400000`，入口 `0x007cd80f`）、`htesport_baked.bin`（`@0x10000000`）、`manifest.json` |
| 烘焙 PE | `aot/tools/build_runnable_pe.py` | 生成可在 Wine 下运行的 `gamemd-baked.exe` + `HTEsprtb.dll`，用于对照验证 |
| 控制流发现 | `aot/tools/discover_cfg.py` | 递归下降 + 指针扫描 + `.text` 间接跳转表 + hook 续点，输出 `functions.json` |
| 翻译 | `aot/tools/lift_c.py`、`lift_imm.py`、`lift_missing.py` | x86-32（含 x87、SSE/SSE2）翻译为 C11，默认 64 个分片（`lift_c.py --shards`） |
| 运行时 | `aot/runtime/` | 加载器、分发器、guest 线程、Win32/COM HLE、x87、文件系统叠加层、库入口 |
| 上下文切换 | `aot/runtime/ra2_ctx.h`、`ra2_ctx_ucontext.c`、`ra2_ctx_aarch64.S` | Linux 用 ucontext；aarch64 汇编后端由 `RA2_CTX_ASM` 启用 |
| HAL 与宿主 | `aot/hal/`、`targets/linux/`、`targets/ipad/` | 平台无关抽象层，以及 Linux SDL2 和 iPadOS 宿主，见 [ra2-hal.md](ra2-hal.md) |
| SoftFloat | `aot/third_party/softfloat-3e/` | 本地依赖，由 `aot/tools/setup_softfloat.sh` 构建，不入库 |
| iPad 构建 | `targets/ipad/scripts/build_xcframework.sh`、`.github/workflows/ios-build.yml` | 构建 `RA2AOT.xcframework` 和 iPadOS App |

`aot/runtime/Makefile` 目标：`all`、`release`、`test`（构建并跑 `--smoke`）、`test-aarch64`、`lib-test`、`lib-test-aarch64`、`ctx-test`、`ctx-test-aarch64`、`cpu-speed-test`（需要真实 lifted 库）、`clean`。`lib-test` 链接 `lifted_stub`，不需要游戏文件。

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

## 渲染优化：合并同帧 present

已通过 `wip/aot-present`（`1d0ea4d`）合入 `main`，合并提交为 `e474da0`。

### 目标与改动

1. **合并同帧多次 primary present**（`aot/runtime/com_hle.{h,c}`、`win32_shim.c`、`ra2_aot.c`）：
   - primary surface 上的 `Unlock` / `Blt` / `BltFast` 仅标记 `g_primary_dirty = 1`（`mark_primary_dirty`），不再立即整帧拷贝并触发 `ra2_video_present()`；`M_DDS_FLIP` 仍即时 flush，`M_DD_SET_DISPLAY_MODE` 清除脏标志。
   - 在真正帧/空闲边界统一调用 `com_hle_flush_present(c)`：`PeekMessageA`、`GetMessageA`、`Sleep(ms > 0)`、`SleepEx(ms > 0)`，以及退出前 `ra2_aot_run` 中 `com_hle_flush_present_noyield(&cpu)`（确保末帧 dump 完整）。
   - **关键定位**：实测发现 RA2 每逻辑帧在两次 primary `Blt` 之间会调用一次 `WaitForSingleObject`，因此**不能**在 `WaitForSingleObject` / `WaitForMultipleObjects` 中 flush，否则每逻辑帧仍会拆成 2 次 present；对无消息泵的加载/紧循环提供 33 ms 兜底 flush。
2. **优化 `frame_is_nonblack`**（`aot/runtime/ra2_aot.c`）：
   - `ra2_host_frames_nonblack > 0` 且当前帧不打印 `RA2_LOG_VIDEO` 详细像素数时，直接跳过全帧像素扫描（保持 `ra2_host_frames_nonblack` 与 `ra2_host_last_nonblack_seq` 语义不变）。
   - 需要扫描且不要求精确计数时，达到 `nb > 100` 即提前返回。

### 实测对比（2026-12-30，x86_64，单人 1P vs AI，Xvfb + llvmpipe，25s `run_solo.py --probe`）

| 场景 | 基线 `main` (`059ba96`) | `wip/aot-present` | 变化 |
|---|---:|---:|---|
| `SDL_RENDER_VSYNC=1` 稳态逻辑帧率（10s→25s） | **30.89 fps**（frame 149→621） | **61.08 fps**（frame 294→1232） | **+97.7%（约 2.0×，跑满 60fps）** |
| `SDL_RENDER_VSYNC=1` 总 present 次数 | 1,330（2.14 次/逻辑帧） | 1,322（1.07 次/逻辑帧，稳态 1.00×） | 单帧 present 减半 |
| `SDL_RENDER_VSYNC=0` 稳态逻辑帧率（10s→25s） | 61.09 fps（frame 302→1229） | 59.76 fps（frame 279→1229） | 持平（游戏自身限帧） |
| `SDL_RENDER_VSYNC=0` 总 present 次数 | 2,592（2.11 次/逻辑帧） | **1,340**（1.09 次/逻辑帧，稳态 1.00×） | **-48.3% present（整帧 memcpy + RGB565→BGRA 减半）** |

- 视觉抽检：`VSYNC=1` 末帧截图（`shot_0059_t0025.699_final.png`）战区、单位、侧边栏、底部栏与光标完整，无黑屏或撕裂。
- iPad 真机实测帧率收益：**未验证**（预期同样减少约一半 `present_dds_to_hal` 整帧拷贝、RGB565→BGRA 转换与 `frame_is_nonblack` 扫描）。

### 渲染回归验证

- 双架构 `lib-test` & `lib-test-aarch64`：PASS。
- 双架构 `--smoke`（x86_64 + qemu-aarch64，链接真实 `/workspace/ra2-build/lifted`）：PASS。
- 双架构 0-OOS 回归（`regress_0oos.sh`）：**PASS**（`wine_vs_x86` 47.6s `udp=382/382/drop0` `OOSY=0`；`x86_vs_a64` 282.0s `udp=587/587/drop0` `OOSY=0`，目录 `/workspace/ra2-build/logs/p5-aot-present-oos`）。

## 库入口 `aot/runtime/ra2_aot.h`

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

### 文件系统叠加层 `aot/runtime/ra2_fs.[ch]`

- 读：先 `user_dir`，再 `game_dir`，查找不区分大小写。
- 写（写权限、CREATE_NEW/CREATE_ALWAYS/OPEN_ALWAYS/TRUNCATE_EXISTING）、删除、建目录：落到 `user_dir`。以写方式打开 `game_dir` 中已有的文件时先复制到 `user_dir`。
- `user_dir` 为 NULL 时等于 `game_dir`。`baked_dir` 只读。
- 以 `/` 开头的宿主绝对路径不经过叠加层。
- 删除只存在于 `game_dir` 的文件返回 `ERROR_ACCESS_DENIED`；删除 `user_dir` 中的副本后，`game_dir` 的同名文件会重新可见（没有 whiteout）。
- 联机结算时 `stats.dmp` 只写在 `user_dir`（旧机器实测）。

### Linux 薄壳 `aot/runtime/loader.c`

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
- **结算时卡死（`a6d4fd1` 已修复，之前的版本都有）**：写统计数据时 `fn_006c7bb1` 调用测 CPU 主频的 `fn_005cafc0`。计时器频率报为 1 GHz，“纳秒差 × 100000”在差值达到 42.95 微秒后溢出 32 位，换算结果可能为 0，在 `0x5cb0d1` 触发整数除零。现象是没有 `stats.dmp`、进程不退出、占满一个核。2026-12-29 的 0-OOS 重跑中 aarch64（qemu）端出现；真机上是否遇到过**未验证**。修复：`dispatch.c` 让 `fn_005cafc0` 固定返回 2000；静态分析显示该值只用于统计和显示。回归测试：`make -C aot/runtime cpu-speed-test [ARCH=aarch64] LIFTED_LIB=<libra2_lifted.a>`。
- 整数除零（`103b32a`）：以前只设置 `halted` 和退出码 `0xC0000094`，表现为静默卡死。现在 `ra2_divide_by_zero` 打印 `[DIV0]` 日志（eip 是最近一次调度入口或返回地址）并以致命错误结束；旧的预编译 lifted 库在下一次进入运行时时同样处理。回归测试 `aot/runtime/tests/test_ra2_div_zero.c`。
- `CopyFileA` 在 IAT 中但未实现，调用会走未实现 IAT 的致命错误（-5）。没有 `MoveFile*`。
- 网络握手等待期间不响应停止请求：此前 `ra2_aot_run()` 5 秒内不返回，薄壳以 142 退出。静态排查：握手等待循环 `0x684370`（超时固定 600 tick，约 9.6 秒）每轮经 `0x54f000` 和 `0x48d080` 调用 `PeekMessageA`，本身会检查停止；但首个 UDP 包是加载进度包，在场景加载 3% 时（`0x687594`）就发出，两次进度更新之间的加载代码不经过让出点。因此停止请求可能落在加载阶段，这一点**未验证**。现在每次 Win32 IAT 调用和每 256 次 guest 分发都会检查停止标志，单测 `aot/runtime/tests/test_ra2_stop_poll.c`。复现：`python3 aot/tools/test_handshake_stop.py --runner <路径>`（aarch64 加 `--arch aarch64`，`--dump-after` 抓调用栈）。修复 `9f484ed` 已合入；`777778e` 上真实 runner 的双架构 `test_handshake_stop.py` 通过，停止后 0.1 秒内退出。
- SIGALRM 处理器现在调用 `ra2_aot_request_stop_async()`，只设置原子标志，不再锁 HAL 输入互斥锁。
- 薄壳的 `g_sig_cpu` 库化后没有赋值，SIGSEGV 诊断中的 eip/esp 显示为 0。
- 包含 `ra2_log.h` 等头文件之前要先 `#define _GNU_SOURCE`。
- `--max-seconds` 长跑：修复前有一次 360 秒未自行退出，之后同版本重跑正常，未稳定复现。恢复点停止检查和 5 秒兜底加入后，没有重跑 360 秒长测，**未验证**。
- `lift_c.py` 生成的条件判断有多余括号（如 `if ((c->sf == c->of))`）。
- lift 提速（`855deea`）：增量闭合和多进程 Pass 1，`lift_imm.py --jobs` 可指定进程数。本地总耗时从 1302 秒降到 63 秒，65/65 个分片与 `functions.json` 逐字节一致，峰值内存从 6.5 GB 降到 0.76 GB；CI 中 `lift_imm` 从 2560 秒降到 115 秒，完整 iOS 构建从 80 分钟降到 24 分 22 秒。
- PE 静态 TLS（`fs:[0x2c]`）初始化（`9a9f0fb` 已修复）：`HTEsport.dll` 含有 `IMAGE_DIRECTORY_ENTRY_TLS`（`RVA=0x87bc0`，模板 `0x1008a348..0x1008a3e0` 共 152 字节且 `+0x0f = 0x80`，`_tls_index=0` @ `0x10090cb0`）及 6 处 `fs:[0x2c]` 读写（`0x10011a75`、`0x1001bc2c`、`0x10033406`、`0x10033f7c`、`0x10033fd0`、`0x10034095`）。此前未初始化 `TEB+0x2c` 指针表，主线程与工作线程均解引用到客户机零页 `0x00000000..0x00000097` 并发覆写（崩溃转储中零页 `+0x08` 出现 `0x01` 即源于此）。现由 `ra2_tls_init_thread_static()` 在 CRT 初始化前及 `ra2_thread_create()` 中按已映射 PE 的 DataDirectory[9] 为各线程分配独立静态 TLS 块并复制模板与 `SizeOfZeroFill`。回归测试：`aot/runtime/tests/test_ra2_win32_tls_valloc.c`。
- `VirtualFree(MEM_DECOMMIT)` 重提交页清零与 `VirtualAlloc` 上界保护（`9a9f0fb` 已修复）：MSVC6 Small-Block Heap（SBH）以 1 MB 预留区（`0x50000000` 起）和 32 KB Group 管理小块分配，Group 腾空时经 `0x007cfa41` / `0x007d02e2` 调用 `VirtualFree(addr, 0x8000, MEM_DECOMMIT)`，后续再经 `0x007cff24` 调用 `VirtualAlloc(addr, 0x8000, MEM_COMMIT)` 重提交（`__sbh_alloc_new_group` 仅格式化页首尾哨兵而不清零用户区）。此前 `VirtualFree` 为空操作，重提交页保留旧脏数据；现按 Win32 页边界语义在 `MEM_DECOMMIT` 时清零，并限制 `VirtualAlloc` 分配上界为 `0x70000000` 以避开线程栈区。回归测试：`aot/runtime/tests/test_ra2_win32_tls_valloc.c`。
- 单机后期 `0x005781f4`（`CellClass` 虚表为零）Lifter 核查与架构边界：针对真机单机后期（`frame=21359`）在 `fn_00578100`（`0x005781f1: call dword ptr [eax+0x48]`，`esi=0x50a5ec10` 即 `Cell (51,111)` 首双字虚表为 `0`）触发的 `[UNMAPPED CALL]`，已逐指令核对 `fn_00578100` 及其全部被调函数、`CellClass`/`AbstractClass` 构造析构、邻近偏移写函数与 MSVC6 SBH 全套函数的原始 x86 机器码与 lifted C / `cpu_state.h` 标志位实现，排除 Lifter 转译与调用约定偏差。除上述已修复的 `VirtualFree(MEM_DECOMMIT)` Win32 语义差异外，原版引擎自身的悬垂指针或跨类型偏移写缺陷按架构红线不在 `dispatch.c` 打游戏逻辑补丁，以保证与 Windows 原版联机的锁步确定性。

## 灰熊坦克不开炮（已修复）

早期 iPad 真机上，敌我双方灰熊都不开火，攻击光标正常，光棱坦克和美国大兵正常攻击；Wine 下灰熊正常开炮。根因是 `aot/tools/lift_c.py` 的 x87 翻译错误（见下），修复需要重新 lift。

- x86_64 AOT 复测：灰熊发射 13 发 MTNK 炮弹，与游戏开火函数 `0x6fdd50` 的 13 次调用对应，弹道求解 `0x48a9d0` 26 次全部成功。强制开火测试需要在点击后保持 Ctrl 一段时间，避免游戏按普通移动处理；单人场景 `grizzly_fire` 见 [solo README](../aot/fixtures/solo/README.md)。
- iPad 真机：基于 `9fc6978` 和 `777778e` 的 IPA 已确认灰熊开火正常。
- 现有双架构 0-OOS 回归地图大概率没有灰熊，覆盖不到这条路径。

### 静态排查与后续修复（2026-12-30）

- `lift_c.py` 已修复两处 x87 翻译错误，需要重新 lift。回归测试：`python3 aot/runtime/tests/test_lift_x87.py`（需要 capstone 5.0.7）。
  - capstone 5 把 `fxch st(i)` 报告为两个操作数 `(st(0), st(i))`，旧代码因此一律生成 `x87_fxch(c, 1)`。
  - 不弹栈的 `ficom` 执行后，`st(0)` 被替换成比较用的整数。
  - 修复验证见本节开头。
- 此前运行时没有实现 Win32 对话框：`FindResourceA`/`LoadResource`/`LockResource` 和 `DialogBoxParamA` 固定返回 0，`CreateDialog*ParamA` 未实现，子窗口、`Get/SetWindowLongA`、`SetTimer` 都是桩。反汇编确认游戏在 `0x622650` 统一创建对话框，`FindResourceA` 返回 0 就放弃；局内菜单（模板 181，`0x4f10e0`）、外交菜单（115，`0x6586d0`）和结算页（264，`0x5c9720`）都经过这里。结算页先画背景再创建对话框，与“一闪而过”吻合。
- `aot/runtime/win32_dialog.c`（`26cac40`、`651753e`）实现了 `.rsrc` 读取（`FindResourceA` 只放行对话框资源）、非模态对话框、子窗口、子类化、消息分发、重绘、定时器和勾选框，已加入 `build_xcframework.sh`。`RA2_AUTO_DISMISS_SCORE=1`（`e51ed49`，默认关闭）只认模板 264，在 `ShowWindow` 时自动发 `WM_COMMAND 0x6d1`（lParam 为按钮句柄）。`777778e` 的真实双架构 0-OOS 回归及 iPad 真机结算与退出均已通过。调用细节见 [ra2-dialogs.md](ra2-dialogs.md)。`91b1097` 的对话框审查修复也已整理合入（`a605b0a`）：嵌套 guest 调用不再覆盖 USER32 返回值。
- 弹道求解函数 `0x48a9d0` 在 `0x48aa4e` 有一条 `fxch st(2)`，由开火路径 `0x6fed21` 经 `0x48a8d0` 调用。按旧的错误翻译模拟，高度差不大于 0 时判别式为负、求解失败。修复后的灰熊开火已在真机上确认。
- DirectSound：游戏的音频通道都用约 1 秒的循环环形缓冲（4 块，每块约 240 ms），由音频线程 `0x4095b0` 补数据并在播完时停止。销毁通道（`0x402550`）前会先停止，换格式重建缓冲（`0x402720` → `0x40a340`）只在未播放时进行，所以“释放后继续播放”不太像是重复播放的原因。
  - 音频线程只在主线程让出时运行，而主线程只在消息泵、Sleep/Wait、`SwitchToThread` 和 present 处让出。主线程长时间不让出时，环形缓冲会重播旧数据。
  - 对局结束时游戏用 `0x48d080` 忙等音频：胜负判定后等语音（`0x4f8649`、`0x4f8772`，最多约 1.9 秒），进结算页前等音量淡出（`0x4070b0`，最多 1 秒）和语音（`0x68577a`、`0x685f06`，最多约 4.8 秒）。战役和遭遇战（GameMode 0/5）下 `0x48d080` 不取消息也不 Sleep，音频线程得不到运行；联机（3/4）下它会取消息。
  - `dispatch.c` 现在在这些等待循环调用 `0x48d080` 时每 5 ms 让出一次，其他调用点不变，不需要重新 lift。回归测试 `aot/runtime/tests/test_ra2_audio_wait.c`。用户在 `9fc6978` 和 `777778e` 的 iPad 真机上确认对局结束语音正常。
  - `com_hle.c` 现在在缓冲 `Release` 到 0 时停止并回收 HAL 缓冲。此前每次换格式都会泄漏一个，HAL 上限 32 个用完后新缓冲没有声音。回归测试 `aot/runtime/tests/test_ra2_dsound.c`。
  - 游戏在同一帧请求两次失败语音，但语音队列 `0x752480` 会去重（**未验证**）。
- iPad 宿主只在 `stopAll()` 中请求停止，正常结束时是等 `ra2_aot_run()` 自己返回。

## 其他待办

- step2 无收益原因：用 perf record 查。猜测原哈希本就接近一次命中，`ra2_dispatch_loop` 的开销主要是循环和间接调用本身。**未验证**。
- 性能热点（旧机器 perf 数据，文件已丢失）：x87/softfloat 约 9.7%，未解析 libc 约 6.9%，lifted 热点函数（如 `fn_00491820`）。优化方向：直接调用代替查表、寄存器局部化、按需计算标志位；每步用逐帧状态哈希和双架构 0-OOS 回归验证。
- aarch64 在 box 上靠 qemu 运行，帧耗时数据没有参考意义，未测。
