# RA2 iPad 对战端 — 静态烘焙、x86→C11 AOT 翻译器与 Win32 HLE 运行时文档（`ra2-aot`）

> 维护者：`@ra2-aot`  
> 更新时间：2026-12-29 (UTC+8)

---

## 1. 分工与职责边界

负责红警 2 对战端（`gamemd-spawn.exe` + `HTEsport.dll`，`Ares=0` 官方图场景）的脱 Wine 静态化与原生执行核心：

1. **离线静态烘焙**（`tools/bake_image.py`、`tools/build_runnable_pe.py`、`tools/pe_utils.py`）：纯 Python 标准库实现，将 `HTEsport.dll` 的 `.ttopoo` 运行时 hook 表、`.data` CRT 跳转表初始化和重定位离线固化进二进制镜像，消除启动期代码自修改与动态 hook。
2. **静态反汇编与 x86-32 → C11 AOT 翻译器**（`tools/discover_cfg.py`、`tools/lift_c.py`、`tools/lift_missing.py`、`tools/lift_imm.py`）：递归下降恢复控制流（含 `.CRT$XCU` 边界入口、`.text` 跳转表与 1-based MSVC `memcpy` 表、`HTEsport.dll` hook 返回续点），将 x86-32 指令（含 SSE/SSE2 标量与向量指令）静态转译为可移植 C11 代码，x87 80-bit 浮点严格对齐 Berkeley SoftFloat 3e（`8086-SSE`），确保跨架构锁步确定性。
3. **原生 AOT 运行时与 Win32 / COM HLE 适配层**（`runtime/`）：4 GB `MAP_NORESERVE` 客户机地址空间加载器、间接跳转/IAT/COM 虚表分发器、`IBlowfish` `.mix` 解密 HLE、DirectDraw/DirectSound/USER32/WSOCK32/KERNEL32 HLE，并对接 `@ra2-ipad` 的 `libra2_ipad_hal.a` / SDL2 前端与 `@ra2-lobby` 的 `ra2_bridge_client.[ch]`。

---

## 2. 已完成成果与验证状态

### 2.1 Phase 1：离线静态烘焙与 Wine 等价性验证（已完成）

| 产出 | 文件 | 说明与验证结果 |
|---|---|---|
| 平坦虚存烘焙器 | `tools/bake_image.py`、`tools/pe_utils.py` | 静态解析 48/48 个 CRT `.data` 跳转初始化项、固化全部 69 处 `HTEsport.dll` hook（68 个 `.ttopoo` + 1 处 `DllMain` patch），输出 `gamemd_baked.bin`（`@0x00400000`，入口 `0x007cd80f`）、`htesport_baked.bin`（`@0x10000000`）与 `manifest.json`（473 个 IAT 槽位 = 414 个去重符号）。 |
| Wine 可执行烘焙 PE | `tools/build_runnable_pe.py` | 生成 `gamemd-baked.exe` + `HTEsprtb.dll`（固定基址 `0x12000000`、关闭 ASLR、NOP 掉 `DllMain` 运行时打补丁逻辑）。经 `@ra2-lobby` 实测双人 UDP 锁步 + 2 AI 完整对局：**零 OOS、零崩溃、双方 `stats.dmp`（2,416 字节）逐字节一致**。 |
| `VirtualProtect` 审计 | — | 确认对局中 `HTEsprtb.dll` 的 25 次 `VirtualProtect` 全部来自 MSVC UCRT 对 128 字节 `GetProcAddress` 缓存页的 `RW↔RO` 切换，**零二次自修改代码**。 |

### 2.2 Phase 2：x86→C11 AOT 翻译器与原生运行时（已完成）

| 模块 | 文件 | 核心能力与实测状态 |
|---|---|---|
| CFG 发现 | `tools/discover_cfg.py` | 递归下降 + `.rdata`/`.data` 指针扫描（含指令边界匹配 `.CRT$XCU` 构造器）+ `.text` 间接跳转表（含 1-based MSVC `memcpy` 对齐表）+ `HTEsport.dll` hook 续点种子。 |
| x86→C11 翻译器 | `tools/lift_c.py`、`lift_missing.py`、`lift_imm.py` | 完整 8/16/32 位 ALU/移位/乘除/位操作/串指令 + x87 FPU + SSE/SSE2（覆盖 `HTEsport.dll` APM 计时与浮点转换）；全量翻译 **36,718 个函数**、**4,594,305 条指令（99.83% 直译）**，64 分片并行交叉编译为 `aarch64` `libra2_lifted.a` 零报错。 |
| 80-bit x87 确定性浮点 | `runtime/x87_fpu.[ch]` | 基于 Berkeley SoftFloat 3e（`SPECIALIZE_TYPE=8086-SSE`，`-DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN`），`1.0 / 3.0` 与 `sqrt(2)` 10 字节输出与原生 x87 逐位一致。 |
| CPU / 内存 / 加载与分发 | `runtime/cpu_state.h`、`mem.h`、`loader.c`、`dispatch.c`、`iat_table.h` | 4 GB `MAP_NORESERVE` 客户机地址空间 + 合成 IAT/COM 虚表 thunk 分发（加载烘焙镜像位于 `ra2_dispatch_init()` 之前，确保 IAT stub 不被覆盖）；支持 `--dump-frames` 与 `--dump-last-frame`。 |
| `IBlowfish` 与 COM HLE | `runtime/blowfish.[ch]`、`runtime/com_hle.[ch]` | 逆向对齐 Westwood `Blowfish.dll` 虚表与大端块序，实测解密 `RA2MD.MIX`、`RA2.MIX`、`LANGUAGE.MIX`、`LANGMD.MIX` 等主包及嵌套加密子 `.mix`（18–20 把密钥、3,173+ 解密块）。 |
| Win32 & HAL 对接 | `runtime/win32_shim.[ch]` | 覆盖 133 个实测命中 API；`EDRAW`/`DSOUND`/`USER32`/时钟已直连 `@ra2-ipad` 的 `libra2_ipad_hal.a` 与 SDL2 交互前端；已实现 `WSOCK32` 非阻塞 POSIX UDP 适配层。`USER32!SendMessageA/W` 同步调用已注册的 WndProc，`PostMessageA/W` 进入投递队列；`WSAAsyncSelect` 在 `PeekMessageA`/`GetMessageA` 中以零超时 poll 套接字，按 Windows 语义投递 `FD_READ`（recv/recvfrom 后重新使能）与 `FD_WRITE`（启用时一次，send/sendto 返回 `WSAEWOULDBLOCK` 后再使能），`wParam`=套接字句柄，`lParam`=事件；另补 `recv`/`send`。 |

### 2.3 无 Wine 实机跑通结果（x86_64 原生 & ARM64 `qemu-aarch64`）

- **x86_64 原生（`bin/ra2_aot_runner`）**：1920×1080 1P + 1 AI 遭遇战实测 18 秒零崩溃：累计 **5,659 万次 guest 调用**、**170.5 万次 Win32 IAT 调用（129 个 API）**、**953 帧呈递（948 帧非黑屏，约 50+ FPS）**、18,599 次 DirectDraw surface 锁与 116 次 DirectSound 音频缓冲锁。
- **ARM64 `aarch64`（`bin/aarch64/ra2_aot_runner`，`qemu-aarch64` + SDL2）**：在 `HTRA2Game` 官方资产上以 `-SPAWN` + `XDustbowl.MAP`（1P + 1 AI）完成真实战场持续运行与键鼠交互验证（`EXIT=0`，零崩溃、零未映射调用、零冷指令中止）：
  - **120s 持续运行**：累计 **4,769 万次 guest 调用**、**117.9 万次 Win32 IAT 调用（130 个 API）**、**879 帧呈递（874 帧非黑屏，整体 ~7.3 FPS，战场阶段 ~10–12 FPS）**、23,526 次 DirectDraw surface 锁、**114 次 DirectSound 音频缓冲锁**、18 把 IBlowfish 密钥 / 3,173 解密块。
  - **85s 键鼠交互验证（`xdotool` 鼠标点击 + 键盘输入）**：完整通过 `HTEsport.dll` SSE2 APM 统计路径，累计 **4,866 万次 guest 调用**、**118.1 万次 Win32 IAT 调用（133 个 API）**、**942 帧呈递（937 帧非黑屏，整体 ~11.1 FPS，战场阶段 ~18–20 FPS）**、**119 次 DirectSound 音频缓冲锁**；导出画面可见盟军侧边栏、金钱计数增长、沙漠地形、基地车、灰熊坦克与战争迷雾。

---

## 3. 复现与构建说明（不含生成产物与日志）

仓库仅保留源码、工具脚本与文档；中间烘焙镜像（`baked/`）、生成 C 分片（`lifted/`）、目标文件（`*.o`/`*.a`）与二进制（`bin/`）均通过环境变量或 Make 参数输出至仓库外构建目录（团队约定统一放 `/workspace/ra2-build/{baked,lifted,bin}`，不硬编码进仓库，保持 gitignore）：

```bash
export RA2_BAKED_DIR=/workspace/ra2-build/baked
export RA2_LIFTED_DIR=/workspace/ra2-build/lifted
export RA2_BIN_DIR=/workspace/ra2-build/bin

# 1. 从外部游戏目录离线烘焙平坦镜像（游戏文件放在仓库外，禁止提交）
python3 ra2-ipad/tools/bake_image.py --game-dir /workspace/HTRA2Game --out-dir "$RA2_BAKED_DIR"

# 2. 静态控制流发现与全量分片翻译为 C11（含跳转表、hook 续点与立即数闭包）
python3 ra2-ipad/tools/discover_cfg.py
python3 ra2-ipad/tools/lift_c.py
python3 ra2-ipad/tools/lift_imm.py
python3 ra2-ipad/tools/lift_missing.py

# 3. 编译 lifted 分片（8 核共享机建议 -P6；x86_64 与 aarch64 分别输出到 $RA2_LIFTED_DIR/ 与 $RA2_LIFTED_DIR/aarch64/）
cd ra2-ipad
mkdir -p "$RA2_LIFTED_DIR/aarch64/obj"
CFLAGS="-std=c11 -O1 -Wno-unused-label -Wno-unused-variable -Wno-unused-but-set-variable -Iruntime -Ithird_party/softfloat-3e/source/include -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN"
printf "%s\n" "$RA2_LIFTED_DIR"/shard_*.c "$RA2_LIFTED_DIR/dispatch_table.c" | xargs -P6 -I{} bash -c \
  'f="{}"; b=$(basename "$f" .c); aarch64-linux-gnu-gcc '"$CFLAGS"' -c "$f" -o "'"$RA2_LIFTED_DIR"'/aarch64/obj/${b}.o"'
aarch64-linux-gnu-ar rcs "$RA2_LIFTED_DIR/aarch64/libra2_lifted.a" "$RA2_LIFTED_DIR"/aarch64/obj/*.o

# 4. 链接 SoftFloat 3e + runtime + HAL + SDL2 前端并跑冒烟自测
make -C runtime ARCH=x86_64 USE_SDL2=1 \
  OUT_DIR="$RA2_BIN_DIR/x86_64" OBJ_DIR="$RA2_BIN_DIR/obj-x86_64" \
  LIFTED_LIB="$RA2_LIFTED_DIR/libra2_lifted.a" test
make -C runtime ARCH=aarch64 USE_SDL2=1 \
  OUT_DIR="$RA2_BIN_DIR/aarch64" OBJ_DIR="$RA2_BIN_DIR/obj-aarch64" \
  LIFTED_LIB="$RA2_LIFTED_DIR/aarch64/libra2_lifted.a" test

# 5. 在外部运行目录（软链 HTRA2Game/* 并放入 spawn.ini）启动真实战场
SDL_AUDIODRIVER=dummy DISPLAY=:7 qemu-aarch64 -L /usr/aarch64-linux-gnu \
  "$RA2_BIN_DIR/aarch64/ra2_aot_runner" \
  --baked-dir "$RA2_BAKED_DIR" \
  --sdl2 --window-size 1024x768 --cmdline "gamemd-spawn.exe -SPAWN" \
  --max-seconds 120 --dump-last-frame /tmp/ra2_last.ppm
```

---

## 4. 下一步计划

1. **ARM64 (QEMU) vs x86 (Wine) 跨架构联机零 OOS 验证**（交接 `@ra2-lobby`）：使用 `/workspace/ra2-build/bin/x86_64/ra2_aot_runner` 与 `/workspace/ra2-build/bin/aarch64/ra2_aot_runner` 对接 `run_match.py` / `mock_lobby_harness.py`，验证完整对局零不同步与 `stats.dmp` 逐字节一致。
2. **iPadOS Xcode 壳工程合拢与 `ra2_aot_run` 库化**（配合 `@ra2-hal`）：将 `libra2_lifted.a`（arm64）+ `softfloat.a` + `runtime/`（含 `RA2_CTX_ASM` + `ra2_ctx_aarch64.S`）接入 iPadOS Metal/Audio/Touch 宿主。
3. **多局复用 teardown（必做）**：在 `ra2_aot_run` 第一版合入之后、iPad 真机联调之前完成完整运行时 teardown；**验收标准**：同一进程连续 `ra2_aot_run` 两局，第二局能正常进入战场，内存不持续上涨。
4. **默认命令行统一收尾**：证据审计已完成（见下方实测结论），`HTEsport.dll` 不依赖进程名，可将 `loader.c` 默认命令行与 `g_exe_path` 统一为 `gamemd-spawn.exe -SPAWN`（待随下一批提交合入并回归确认）。
5. **AOT 热路径优化（延后至零 OOS 锁步通过后）**：直接调用去查表、寄存器局部化消别名、按需标志位计算，每步以逐帧状态哈希校验确定性。

> **协作式线程、声音循环根因与双架构全量重 Lift 实测结论（2026-12-29 UTC+8）**：
> - **全量重 Lift 与跳转表闭合**：基于 `/workspace/HTRA2Game/gamemd-spawn.exe`（MD5 `4ba642ae693d31be6055ab599c9efd43`）与 `/workspace/ra2-build/baked`（含 `773e228` 段覆盖/moffs 与 hook/thunk/reloc CFG 改进），`discover_cfg.py` 覆盖率 **88.43%**（196,754 基本块、1,255,592 条指令），`lift_c.py` 直译 **2,830,604 / 2,834,434 条指令（99.86%）**；发现 `shard_imm_*.c` 中的音频跳转表 `0x00409fdc -> 0x00409f7d` 需在 `lift_imm.py` 之后再跑 `lift_missing.py` 闭合（补齐 859 个跳转表/目标，共扫描 437 张跳转表），最终产物 **36,709 个函数**、81 个 C 分片，并行 `-P6` 编译为 `/workspace/ra2-build/lifted/libra2_lifted.a`（118 MB）与 `/workspace/ra2-build/lifted/aarch64/libra2_lifted.a`（125 MB）。
> - **协程上下文接口与协作式线程（`ra2_ctx.h` + `guest_threads.[ch]`）**：已将 `ucontext` 抽离为 `runtime/ra2_ctx.h` + `runtime/ra2_ctx_ucontext.c`，并兼容 `@ra2-hal` 合入的 `RA2_CTX_ASM` + `ra2_ctx_aarch64.S`（`make ctx-test` 与 `make ctx-test-aarch64` 均通过：`coroutines=3 rounds=6 checks=27`；`guest_threads.c` 在 `-DRA2_CTX_ASM` 下零警告通过编译）。修复了 `win32_shim.c` `#define _GNU_SOURCE` 顺序编译错误、guest 线程栈基址由 `0x60000000` 迁至 `0x70000000`（避开 `VirtualAlloc`）、`SetEvent`/`ReleaseMutex`/`ReleaseSemaphore`/`LeaveCriticalSection` 立即唤醒等待线程防止丢失唤醒/饥饿、补齐 `TryEnterCriticalSection`/`CreateSemaphoreA/W`/`ReleaseSemaphore` 及 `ra2_log.c` `:` 分隔符对称解析。独立单元测试在 x86_64 与 `qemu-aarch64` 均通过（`switches=15`）；双架构 `--smoke` 均通过（`presented=3 nonblack=3`）。
> - **单机战场与音频流线程 `0x004095b0` 实测（`XDustbowl.MAP`，1P + 1 AI，`SDL_AUDIODRIVER=dummy`，Xvfb + `xdotool` 点击，零崩溃、零未映射调用、零冷指令）**：
>   - **x86_64 原生（`/workspace/ra2-build/bin/x86_64/ra2_aot_runner`，18s）**：呈递 **830 帧**，DirectDraw 锁 **22,115 次**，Win32 IAT 覆盖 **134 个 API**，IBlowfish 18 把密钥 / 3,173 解密块；协作式线程切换 **1,806 次**，音频流线程 `0x004095b0` 调度 **396 次（161,717 次 guest 调用、2,452 次 IAT 调用）**；DirectSound **Play=64 / Stop=67 / Lock=107**，单位语音（`buf=3`）按 11,264 字节（45,056 / 4）分片播完后立即调用 `Stop`（`status 0x5 -> 0x0`）不再循环，背景流（`buf=4`）按 11,264 字节稳定续填。
>   - **ARM64 `aarch64`（`/workspace/ra2-build/bin/aarch64/ra2_aot_runner`，`qemu-aarch64`，45s）**：呈递 **224 帧**，DirectDraw 锁 **19,980 次**，Win32 IAT 覆盖 **134 个 API**，IBlowfish 18 把密钥 / 3,173 解密块；协作式线程切换 **981 次**，音频流线程 `0x004095b0` 调度 **291 次（158,342 次 guest 调用、1,724 次 IAT 调用）**；DirectSound **Play=91 / Stop=91 / Lock=122**，零循环残留。
> - **Release 日志开关实测**：未设置 `RA2_LOG` 时默认静默（无 `[THREAD]`/`[DS]`/`[FILE]`/`[VIDEO]`/`[WSOCK]`/IAT 统计输出，8s 运行仅输出 2 行 `[LOADER]` 启动横幅与超时信号摘要）；设置 `RA2_LOG=thread,com,stats,file` 后按类别精准开启。
> - **默认命令行与模块名证据审计**：检索 `HTEsport.dll`（ASCII 与 UTF-16LE）仅含 `0x7a758: spawn.ini`，无任何 `"gamemd"` 或 `"HTEspr"` 字符串；`gamemd-spawn.exe` 仅含 UI 键 `0x435708: STT:MainButtonExitGamemd`。运行期开启 `RA2_LOG=file` 实测：`GetCommandLineA` 仅被 `gamemd-spawn.exe` 自身调用 2 次（`0x007cd89b` CRT、`0x00b7d705` spawner 解析 `-SPAWN`），`GetModuleFileNameA` 仅被 `gamemd-spawn.exe` 调用 4 次（`0x007d5ba2`、`0x006bbfe1`、`0x006bb3b4`、`0x00b7c2a1`），`HTEsport.dll`（`0x10000000` 段）全程 **0 次**调用。结论：`gamemd-spawn.exe -SPAWN` 可安全作为默认命令行。

> ra2_aot_run library entry (2026-12-29 UTC+8):
> - Interface is runtime/ra2_aot.h. Host calls ra2_hal_init() first, then blocks in ra2_aot_run() on a dedicated thread. The library does not init or shut down HAL and does not touch SDL2.
> - Return: guest exit code >= 0; -1 bad cfg; -2 already run in this process; -3 arena mmap failed; -4 baked load failed; -5 guest fatal.
> - ra2_aot_request_stop(exit_code) is callable from any thread, sets an atomic flag and calls ra2_input_post_quit. Checked at PeekMessage/GetMessage, Sleep/Wait, Flip/Present and the scheduler loop.
> - Fatal errors use ra2_halt_fatal_error. If the fatal happens on a guest coroutine stack or the scheduler stack, the runtime switches back to the host stack before longjmp into ra2_aot_run, which returns -5 without exiting the process.
> - Library objects no longer call exit/abort/_exit. Signal handlers stay in the Linux thin shell loader.c. SIGALRM for --max-seconds calls ra2_aot_request_stop(0).
> - Present: the library installs an internal callback that calls ra2_thread_yield() and checks the stop flag, then calls the host callback registered earlier. HAL gained read-only ra2_video_get_present_callback(). Before return, the host callback is restored, file handles are closed, coroutine stacks are freed and the guest arena is unmapped. Full multi-run teardown remains the next mandatory item.
> - Overlay runtime/ra2_fs.[ch]: reads look in user_dir then game_dir. Writes (write access, CREATE_NEW/CREATE_ALWAYS/OPEN_ALWAYS/TRUNCATE_EXISTING), deletes and directory creation go to user_dir. Opening an existing game_dir file for write copies it up first. user_dir NULL means game_dir. baked_dir is read-only. Thin shell adds --game-dir/--user-dir and RA2_GAME_DIR/RA2_USER_DIR.
> - Default command line when command_line is NULL: gamemd-spawn.exe -SPAWN. g_exe_path is C:\HTRA2Game\gamemd-spawn.exe.
> - Unit tests: make -C ra2-ipad/runtime lib-test and lib-test-aarch64, no game files. Bad cfg -> -1; missing baked dir -> -4; second call -> -2; zero baked unmapped entry -> -5 and process stays alive; fatal on a coroutine stack switches back to the host stack. Overlay read/write, case-insensitive lookup, copy-up and NULL user_dir fallback passed.
> - Dual-arch --smoke passed. ctx-test and ctx-test-aarch64 passed (coroutines=3 rounds=6 checks=27). guest_threads.c compiles with -DRA2_CTX_ASM on x86_64 and aarch64.
> - nm on runtime objects: only thin-shell rt_loader.o references _exit; library objects have no exit/abort/_exit.
> - Skirmish with spawn.ini only in user_dir and --max-seconds: x86_64 25s exit 0, [HALT] stop requested (code=0x00000000), presented=3154 nonblack=3147. qemu-aarch64 45s exit 0, stop requested, presented=1381 nonblack=1374, cooperative switches 2939, audio thread 0x004095b0 scheduled 528 times. Neither log matched unmapped/cold/segfault/fatal.
> - In those timed stops user_dir still contained only spawn.ini, and game_dir gained no regular files. Whether stats.dmp written at match end lands in user_dir still needs a longer match or a full lobby match.
> - Known gaps: CopyFileA is in the IAT but unimplemented (calling it takes the unimplemented-IAT fatal path). There is no MoveFile implementation. Host absolute paths starting with / bypass the overlay.
