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

本节命令中的 /workspace/ra2-build 和 /workspace/HTRA2Game 都位于共享机器（box）上。

仓库仅保留源码、工具脚本与文档；中间烘焙镜像（`baked/`）、生成 C 分片（`lifted/`）、目标文件（`*.o`/`*.a`）与二进制（`bin/`）均通过环境变量或 Make 参数输出至仓库外构建目录（团队约定统一放 共享机器（box）上的 `/workspace/ra2-build/{baked,lifted,bin}`，不硬编码进仓库，保持 gitignore）：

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

## 4. 交接说明（2026-12-29 UTC+8）

下文路径除仓库内相对路径外，均指共享机器（box）上的路径。工作目录是共享机器（box）上的 /workspace/wt/aot，分支 wip/aot；只推送到 wip/aot。

### 4.1 已完成并验证

- **上下文切换 ctx-test**（64c6a52、9ae2907、2493f93）：make -C ra2-ipad/runtime ctx-test 与 make -C ra2-ipad/runtime ctx-test-aarch64 通过，结果均为 ALL CTX TESTS PASSED coroutines=3 rounds=6 checks=27。guest_threads.c 在 x86_64 和 aarch64 上加 -DRA2_CTX_ASM 可编译。
- **双架构 smoke**（516d706、9ae2907、eb63d32）：SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy <runner> --smoke，aarch64 通过 qemu-aarch64 -L /usr/aarch64-linux-gnu 运行。SoftFloat 与 SDL2 检查均通过，输出 ALL CHECKS PASSED。库化后 smoke 不注册库内 present 回调，末行显示 presented=0 nonblack=0，SDL2 行为 presented=1，属于已知显示差异。
- **声音循环修复与协作式线程**（64c6a52、9ae2907、b48bc7d，记录于 216b28f）：游戏通过 CreateThread(0x004095b0) 创建音频流线程，原先该线程从未运行，导致语音和音效循环。现在所有 guest 协作线程在调用 ra2_aot_run() 的线程内调度。开启 RA2_LOG=thread,stats 运行战场，可看到音频线程被调度；首轮 x86_64 18 秒调度 396 次，qemu-aarch64 45 秒调度 291 次，单位语音播完后调用 Stop。
- **Release 日志开关**（64c6a52、9ae2907、1cbc16d、b48bc7d）：不设置 RA2_LOG 时默认静默；RA2_LOG=file,video,iat,wsock,com,thread,stats 或 all 按类别开启。验证方法是分别在未设置和设置 RA2_LOG=thread,com,stats,file 时运行 runner 并比较 stderr。
- **默认命令行审计与统一**（1cbc16d、216b28f、eb63d32）：用 strings 和 strings -el 检查 HTEsport.dll，只有 0x7a758 处的 spawn.ini，没有 gamemd；gamemd-spawn.exe 只有 STT:MainButtonExitGamemd。RA2_LOG=file 下，GetCommandLineA 由 exe 调用 2 次，GetModuleFileNameA 由 exe 调用 4 次，HTEsport.dll 调用 0 次。因此 command_line 为 NULL 时默认为 gamemd-spawn.exe -SPAWN。
- **lift 顺序修复**（773e228，记录于 216b28f）：首次翻译后出现未映射跳转 0x00409f7d，来源是 shard_imm 分片中的跳转表 0x00409fdc。改为依次运行 python3 ra2-ipad/tools/discover_cfg.py、lift_c.py、lift_imm.py、lift_missing.py 后，补充 859 个目标，最终 36,709 个函数，该未映射跳转消失。生成的 C 用 -P6 编译。
- **单机战场回归**（9ae2907、216b28f、eb63d32）：Xvfb + xdotool 点击，XDustbowl.MAP、1P + 1 AI。x86_64 18 秒呈递 830 帧；qemu-aarch64 45 秒呈递 224 帧。库化后再运行：在只有符号链接游戏文件的目录旁建 user_dir，仅把 spawn.ini 放进 user_dir，执行 SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy <runner> --baked-dir <baked> --sdl2 --game-dir <game> --user-dir <user> --max-seconds <N>。x86_64 N=20、25、60，以及 qemu-aarch64 N=45，均退出码 0，日志为 [HALT] stop requested (code=0x00000000)，无崩溃、无未映射调用。25 秒 x86_64 呈递 3154 帧；45 秒 aarch64 呈递 1381 帧。
- **ra2_aot_run 与 user_dir 叠加层**（a03ccc8、fdd7b7a、eb63d32、5a94503，记录于 58a0a2d）：make -C ra2-ipad/runtime lib-test 与 make -C ra2-ipad/runtime lib-test-aarch64 均通过，不依赖游戏文件。覆盖非法 cfg 返回 -1、baked 路径错误返回 -4、-2 错误路径（a3f1638 之前为第二次调用，之后为并发重入）、人为致命错误返回 -5 且进程不退出、协程栈上的致命错误切回宿主栈，以及叠加层的读优先顺序、写时复制、子目录和 NULL user_dir 回退。对 release 目标文件执行 nm <obj>/rt_*.o | grep -E ' U (exit|abort|_exit)$'，两种架构都只有 Linux 薄壳 rt_loader.o 引用 _exit。上面的战场回归也证明 spawn.ini 只放在 user_dir 时能启动。
- **超时排查历史记录**：2026-12-29 用 58a0a2d 的 x86_64 runner，以 RA2_LOG=thread,stats 和 strace -f -tt 重跑 --max-seconds 60。SIGALRM 处理器安装正常，alarm(60) 返回 0；运行期间没有其他 alarm 或 setitimer 覆盖计时器。SIGALRM 在 60 秒时准时到达（08:26:44 UTC+8），约 11 毫秒后 runner 执行 alarm(0) 返回，最终退出码 0。60 秒与之前 25 秒、45 秒的区别不明显：这几次停止时游戏都还在频繁经过让出点。

- **停止检查与 5 秒薄壳兜底（已完成）**（c55d00c，合入 main 于 cbfd8bf）：guest_threads.c 的 switch_to_scheduler() 在线程恢复后调用 ra2_aot_check_stop()。Linux 薄壳 loader.c 的 watchdog 线程在停止请求发出 5 秒后若 ra2_aot_run() 仍未返回，会打印摘要并以 142 退出；_exit 只在薄壳中使用。首次验证时 lib-test 和 x86_64 --smoke 通过，缺少 baked 目录时库返回 -4、进程退出码 132。随后重建双架构 runner 并回归：x86_64 --max-seconds 15，退出码 0，presented=3919 nonblack=3912；qemu-aarch64 --max-seconds 25，退出码 0，presented=48 nonblack=39；两者均为 [HALT] stop requested，无崩溃、无未映射调用。
- **多局 teardown（已完成）**（a3f1638，合入 main 于 0bd1b50）：去掉单进程只能运行一次的 g_has_run，改为原子 g_in_use，仅拦截并发重入并返回 -2。每次返回前重置 CPU 状态，销毁 HAL DirectSound 音频缓冲，关闭文件句柄和套接字，释放协程栈、清空相关状态表并 munmap 4 GB arena；进入和返回前清理 HAL 输入队列中残留的消息。tests/test_ra2_aot_multirun.c 已接入 lib-test 和 lib-test-aarch64，覆盖并发重入、顺序运行 3 次、分配器重置和输入队列清理。在 0bd1b50 上重跑 lib-test 与 lib-test-aarch64，均全部通过（包括 MULTIRUN TEST PASSED）。

#### 4.1.1 同一进程连续三局真实战场验收（0bd1b50）

共享机器（box）上的 /tmp/ra2-teardown-test 为 x86_64 程序，链接真实的 /workspace/ra2-build/lifted/libra2_lifted.a 和 /workspace/ra2-build/softfloat-3e/build/Linux-x86_64-GCC/softfloat.a。game_dir 为 /workspace/HTRA2Game，baked_dir 为 /workspace/ra2-build/baked；临时 user_dir 仅有 spawn.ini（XDustbowl.MAP，1P + 1 AI，未设置 IsSinglePlayer=Yes）。同一进程连续调用 3 次 ra2_aot_run()，每局 10 秒后由辅助线程调用 ra2_aot_request_stop(0)。

| 阶段 | rc | presented | nonblack | VmRSS (kB) | 打开的 FD |
|---|---:|---:|---:|---:|---:|
| 运行前 | — | — | — | 3496 | 3 |
| 第 1 局 | 0 | 2805 | 2799 | 77080 | 3 |
| 第 2 局 | 0 | 2795 | 2790 | 80168 | 3 |
| 第 3 局 | 0 | 2903 | 2897 | 87840 | 3 |

测试进程退出码为 0。三局均正常停止并呈递非黑屏帧；另一次带呈递回调的复测中，三局分别有 1286、1414、1318 帧在地图区域显示内容，截图可见战场地形和侧边栏。FD 数始终为 3，没有句柄泄漏。结束后 user_dir 仍只有 spawn.ini，内容未变；HTRA2Game 前后均为 114 个条目，没有新增、删除或变更。

**内存验收未通过**：VmRSS 从第 1 局到第 3 局持续增长，依次增加 3088 kB 和 7672 kB。另一次诊断测试连续运行 5 局，VmRSS 依次为 78104、78180、85852、88924、91996 kB；其中第 3、4、5 局结束后的宿主堆在用量（mallinfo2）每局都增加 3,145,744 字节，相当于一个 1024×768×4 字节的 BGRA 帧缓冲加 16 字节。结合代码，较可能的原因是 on_video_present() 在呈递回调中因停止而跳出，HAL 的 callback_held 未清除；下一局切换显示模式时，ipad/ra2_hal_video.c 的 retire_buffer_locked() 会保留该旧缓冲。此原因尚未通过当时的测试验证。后续已确认该原因并修复，见 4.1.4。

#### 4.1.2 基于 0bd1b50 重建的 release runner

使用 USE_SDL2=1、/tmp 下干净的 OBJ_DIR 和现有双架构 libra2_lifted.a 构建非 stub release runner。两种架构均设置 SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy 运行 --smoke，aarch64 通过 qemu-aarch64 -L /usr/aarch64-linux-gnu 运行。

| 共享机器（box）上的文件 | 大小 | --smoke 结果 |
|---|---:|---|
| /workspace/ra2-build/bin/x86_64/ra2_aot_runner.new | 108,891,576 字节（约 104 MiB） | 退出码 0，ALL CHECKS PASSED |
| /workspace/ra2-build/bin/aarch64/ra2_aot_runner.new | 115,961,720 字节（约 111 MiB） | 退出码 0，ALL CHECKS PASSED |

两者的 --smoke 输出相同：

```text
[SMOKE] Starting AOT runtime + SoftFloat 3e + HAL + SDL2 smoke test...
[SMOKE] PASS: SoftFloat 3e 80-bit x87 (1/3 and sqrt(2)) bit-exact
[SMOKE] PASS: SDL2 presented=1 frames, audio mix active
[SMOKE] ALL CHECKS PASSED (presented=0 nonblack=0)
```

nm 检查两种架构的 release 目标文件，仅 Linux 薄壳的 rt_loader.o 引用 _exit，库对象没有 exit、abort 或 _exit。原有 /workspace/ra2-build/bin/{x86_64,aarch64}/ra2_aot_runner 未覆盖，ra2-lobby 仍可继续用于联机验收。

#### 4.1.3 结算与退出卡死修复（04413f1）

- Wine 对 aot-x86_64 联机时，对局结束后 AOT 在 fn_00b7eed0 -> fn_006c7989 -> fn_1000c4f0 -> fn_1000d4a0 -> fn_10002170 中占满 CPU，没有写出 stats.dmp。原因是启动前没有执行 HTEsport.dll 的 MSVC/UCRT 初始化和 C++ 静态构造器，结算时使用的 std::map 哨兵节点 0x10090670 未初始化。
- 现在 ra2_aot_run() 在启动游戏入口前调用 0x1003499f（__security_init_cookie）和 0x100340fb（dllmain_crt_dispatch，DLL_PROCESS_ATTACH）。不调用 HTEsport.dll 的用户 DllMain（0x1001e0e0），因为其 .ttopoo hook 已经烘焙进镜像。CRT 初始化失败时以致命错误结束。
- 音频线程退出时，原 fn_00409ff0 忙等 0x87e858 而不让出，协作式调度下音频线程无法运行来设置该标志。现在分发器把 0x00409ff0 替换为协作式 HLE 实现。
- 补齐 FlsGetValue2、CoDisconnectObject、CoRevokeClassObject 和 OLEAUT32.dll!ord#34（RevokeActiveObject）。
- 修复后的一次 Wine（p1）对 aot-x86_64（p2）对局正常结算：两端退出码均为 0，AOT 以 ExitProcess(0) 结束，stats.dmp（1716 字节）写入 user_dir；两端 OOSY=0，UDP 转发 0 丢包，两端 /api/done 均返回 200。aarch64 的完整联机结算验收留给 @ra2-lobby。

#### 4.1.4 视频帧缓冲泄漏修复与连续五局验收

**原因**：ra2_video_present() 在调用呈递回调前置 callback_held=true，回调正常返回后才清除。原先 on_video_present() 在回调内部调用 ra2_thread_yield() 和 ra2_aot_check_stop()；若此时请求停止，longjmp 会直接跳出回调，导致 callback_held 残留。下一局 ra2_video_set_mode() 分配新缓冲时，retire_buffer_locked() 会保留这块已无人释放的旧缓冲，每局泄漏一个 1024×768×4 字节的 BGRA 缓冲加 16 字节，即 3,145,744 字节。

**修复**：on_video_present() 现在只做帧统计、帧转储并调用宿主回调。游戏内唯一调用 ra2_video_present() 的是 com_hle.c 的 present_dds_to_hal()；它在 ra2_video_present() 成功返回、HAL 已释放 callback_held 之后，再调用 ra2_thread_yield() 和 ra2_aot_check_stop()。其他直接呈递入口只有 Linux 薄壳的 smoke 测试、iPad 待机画面和 HAL 测试。串接的宿主回调也必须正常返回，不得在回调内让出 guest 线程或跳出。

**验收**：lib-test、lib-test-aarch64、ctx-test、ctx-test-aarch64 全部通过。x86_64 和 aarch64 的 release 目标文件经 nm 检查，库对象均无 exit、abort 或 _exit（只有 Linux 薄壳 rt_loader.o 引用 _exit）。

共享机器（box）上的 /tmp/ra2-teardown-test 重新链接真实的 /workspace/ra2-build/lifted/libra2_lifted.a，使用与 4.1.1 相同的单机配置，在同一进程连续运行 5 局。每局运行 10 秒后，宿主回调在下一次呈递时调用 ra2_aot_request_stop(0)，确保每局都在呈递回调期间触发停止。

| 阶段 | rc | presented | nonblack | VmRSS (kB) | 打开的 FD | 堆在用量 uordblks + hblkhd (字节) |
|---|---:|---:|---:|---:|---:|---:|
| 运行前 | — | — | — | 3496 | 3 | — |
| 第 1 局 | 0 | 2849 | 2844 | 78312 | 3 | 7,883,632 |
| 第 2 局 | 0 | 2885 | 2880 | 78324 | 3 | 7,871,392 |
| 第 3 局 | 0 | 2879 | 2874 | 85996 | 3 | 7,871,392 |
| 第 4 局 | 0 | 2903 | 2898 | 78444 | 3 | 7,871,392 |
| 第 5 局 | 0 | 2843 | 2838 | 85996 | 3 | 7,871,392 |

测试进程退出码为 0。五局都进入了战场并显示侧边栏，地图区域有内容的帧数依次为 1286、1222、822、1030、1174。每局结束后 HAL 的 callback_held 和 callback_detached 均为 0，FD 始终为 3。第 2 至第 5 局的堆在用量完全相同，每局 3 MB 的泄漏已经消除。VmRSS 没有持续增长，但在约 78 MB 和 86 MB 之间波动：这 7672 kB 来自 glibc 已释放但仍保留的分配器内存，heap arena 的差值 7,864,320 字节正好等于一个 1024×768 RGB565 源缓冲加两个 BGRA 缓冲。

本次同时重新构建了双架构非 stub release runner，使用 SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy 运行 --smoke：

| 共享机器（box）上的文件 | 大小 | --smoke 结果 |
|---|---:|---|
| /workspace/ra2-build/bin/x86_64/ra2_aot_runner.new | 108,906,568 字节 | 退出码 0，ALL CHECKS PASSED |
| /workspace/ra2-build/bin/aarch64/ra2_aot_runner.new | 115,972,344 字节 | qemu-aarch64 下退出码 0，ALL CHECKS PASSED |

两个目录中正在用于联机验收的 ra2_aot_runner 未覆盖。

#### 4.1.5 Lifted 代码全局去重（基本块单一归属 + 尾跳转分发循环）

**背景**：去重前（80 个分片，264.5 MB C 源码），由于 `lift_c.py`、`lift_imm.py` 与 `lift_missing.py` 对每个函数/中间入口独立做递归反汇编与代码生成，646,484 个 `L_<addr>:` 标签中仅有 228,649 个唯一（重复率 64.63%），4,573,978 条指令中仅有 1,300,158 条唯一（重复率 71.57%，其中 `shard_imm_*` 重复率高达 97.17%）。

**设计与实现**：
- **全局基本块单一归属**（`ra2-ipad/tools/lift_c.py` 的 `Lifter.lift_deduplicated()`，并统一接入 `lift_imm.py` / `lift_missing.py`）：全局只对每个 guest 指令地址反汇编一次；所有函数入口、分支目标、条件分支顺序落入点以及入度 ≥ 2 的重同步落入点均作为全局基本块 leader，保证基本块严格两两不相交；每个基本块仅归属单一 owner C 函数（单函数上限 4,000 条指令，`0x00409ff0` / `0x1001dbf0` 固定为独立根以避免绕过分发器 HLE 钩子），按指令数贪心均衡切分至 64 个分片。
- **多入口 owner 函数 + O(1) 栈深度尾跳转循环**（`ra2-ipad/runtime/cpu_state.h`、`ra2-ipad/runtime/dispatch.c`）：保持 `lifted_fn_t`（`void (*)(CPU *)`）ABI 不变；owner 内有多个外部入口时函数头部用 `switch (c->eip)` 跳至对应 `L_<addr>:` 标签，单入口 owner 无额外分支；同 owner 跳转仍为本地 `goto`；跨 owner 跳转/顺序落入/间接跳转改为 `ra2_tail_jmp(c, target_va); return;`，由 `dispatch.c` 的 `ra2_dispatch_loop()` 循环分发，跨 owner 循环不增长宿主栈；分发哈希表 `HT_BITS` 由 17 增至 18（262,144 槽）。

**去重前后量化对比**（产物位于 `/workspace/ra2-build/lifted-dedup` 与 `/workspace/ra2-build/bin/{x86_64,aarch64}/ra2_aot_runner.new`，未覆盖基线 `/workspace/ra2-build/lifted` 与现役 `ra2_aot_runner`）：

| 指标 | 去重前（`lifted/`） | 去重后（`lifted-dedup/`） | 变化 |
|---|---:|---:|---:|
| 分片文件数（`shard_*.c`） | 80 | 64 | -20.0% |
| C 源码总大小（`shard_*.c`） | 264,536,085 B (252.3 MiB) | 80,332,908 B (76.6 MiB) | -69.6% |
| 分发入口数（`dispatch_table.c`） | 36,624 | 41,442（含全部 36,624 基线入口，0 缺失） | +4,818 跨 owner 入口 |
| Owner C 函数数 | 36,624 | 26,772 | -26.9% |
| `L_<addr>:` 标签数（重复率） | 646,484（64.63% 重复） | 232,334（0.00% 重复） | -64.1% |
| 转译指令数（重复率） | 4,573,978（71.57% 重复） | 1,301,387（0.00% 重复） | -71.6% |
| x86_64 `libra2_lifted.a` | 123,659,458 B (117.9 MiB) | 39,088,618 B (37.3 MiB，62s 编译) | -68.4% |
| aarch64 `libra2_lifted.a` | 130,685,842 B (124.6 MiB) | 41,918,874 B (40.0 MiB，81s 编译) | -67.9% |
| x86_64 `ra2_aot_runner` | 108,906,448 B (103.9 MiB) | 34,435,616 B (32.8 MiB) | -68.4% |
| aarch64 `ra2_aot_runner` | 115,972,248 B (110.6 MiB) | 37,226,440 B (35.5 MiB) | -67.9% |

**验收结果**：
- `make -C ra2-ipad/runtime lib-test lib-test-aarch64 ctx-test ctx-test-aarch64` 全部通过；双架构 `nm` 检查确认运行时/HAL/lifted 库对象均无 `exit`/`abort`/`_exit`。
- 双架构 `.new` runner `--smoke` 通过（SoftFloat 3e 80-bit x87 逐位一致、SDL2 呈递与混音正常）。
- 双架构单机战场遭遇战回归（`XDustbowl.MAP`，1P + 1 AI）：`x86_64` `--max-seconds 15` `rc=0`（`calls=71,798,717`，`presented=4095`，`nonblack=4088`）；`aarch64`（`qemu-aarch64`）`--max-seconds 40` `rc=0`（`calls=50,659,574`，`presented=1150`，`nonblack=1143`），零未映射跳转/调用、零崩溃。
- **Wine vs `aot-x86_64`（`.new`）端到端锁步结算验收**（`run_match.py`）：`exit_code=0`，`outcome=settled`（49.6s），双方 `exit_code=0`、`oosy=0`、`fini=1`、`stats.dmp=1716 B`、`/api/done=200`、UDP 转发 402 包 / **0 丢包**、无 `SYNC`/`EXCEPT`。
- **连续两局真实战场 teardown 验证**：同进程连续两局均 `rc=0`、`presented=2764`/`nonblack=2759`、`callback_held=0`、`arenas4g=0`、`fds=3`、`VmRSS` 44,880 → 44,892 kB（无泄漏回归）。

### 4.2 做了但没验证

- **stats.dmp 写入位置**：user_dir 叠加层的写入语义只有单元测试覆盖。真实单机定时停止的测试中，游戏没有写出 stats.dmp 或 INI；game_dir 没有新增文件，user_dir 仍只有 spawn.ini。等 @ra2-lobby 打完整局，确认 stats.dmp 写进 user_dir 且 game_dir 未改变。
- **--max-seconds 长跑**：c55d00c 已补充恢复点停止检查和 5 秒薄壳兜底，较短的双架构定时停止已通过；修复后尚未重跑 360 秒长测，也未记录 5 秒强制退出兜底的实际触发测试。以下是修复前的历史记录。
  - 失败的一次：x86_64，RA2_LOG=file，在 strace 下运行 --max-seconds 360，外层 timeout 400。没有自行退出，400 秒时被外层 SIGTERM 结束，外层返回 124。游戏打开 gamemd-spawn.exe 读取后，SIGALRM 出现在跟踪记录中；SIGTERM 时的栈位于 HTEsport.dll 的 fn_10002170（树查找循环）及 fn_006c7989 等游戏函数，不是调度器空转。
  - 同一版本 58a0a2d 用 RA2_LOG=thread,stats 和 strace -f -tt 重跑 --max-seconds 360：SIGALRM 在 360 秒准时到达（08:32:03 UTC+8），约 13 毫秒后 runner 返回，退出码 0，呈递 123923 帧，协作切换 81256 次，无崩溃记录。这次停止前运行在正常战场循环中，没有再次打开 gamemd-spawn.exe。
  - 因此问题没有稳定复现，根因未最终确认。较可信的推测是信号到达时游戏正处于长时间不经过让出点的计算或文件读取阶段；第一次失败记录没有时间戳，无法确定信号是否被延迟递送。
- **present_cb 串接约定**（a03ccc8）：ra2_aot_run() 开始时保存宿主现有的 present 回调和 user_data，安装库内回调；库内回调统计并转储帧后调用宿主回调；ra2_video_present() 返回后，com_hle.c 再执行 ra2_thread_yield() 并检查停止标志。返回前恢复宿主回调。**约定：ra2_aot_run() 运行期间，宿主不能调用 ra2_video_set_present_callback。** 如果宿主在运行期间替换回调，会去掉库内的帧统计和宿主回调串接，而且 run 返回时会用开始时保存的旧回调覆盖宿主的新设置。宿主应在调用 ra2_aot_run() 之前通过 ra2_hal_config_t.present_cb 或 ra2_video_set_present_callback 设置回调。该新增接口待 @ra2-hal 审核；Linux 薄壳通过这条串接轮询 SDL2，iPad Metal 宿主上的串接尚未实测。

### 4.3 未完成（按优先级）

1. **超时停止（已完成）**：c55d00c 在 guest_threads.c 的 switch_to_scheduler() 恢复点补充停止检查，并仅在 Linux 薄壳 loader.c 中加入 5 秒后 _exit(142) 的兜底。验证见 4.1；历史长跑记录见 4.2。
2. **完整 teardown（已完成）**：a3f1638（合入 main 0bd1b50）去掉了 g_has_run 限制，支持同一进程顺序运行多局，并加入 test_ra2_aot_multirun。同一进程连续三局真实战场均正常进入战场并以 rc=0 返回，FD 无泄漏；当时发现的视频帧缓冲泄漏（见 4.1.1）已修复，连续五局真实验收见 4.1.4。
3. **lifted 代码去重（已完成）**：已实现全局基本块单一归属 + 多入口 owner + O(1) 栈尾跳转分发循环，0% 指令/标签重复，x86_64/aarch64 `libra2_lifted.a` 分别由 118/125 MiB 降至 37.3/40.0 MiB（-68%），双架构战场与 Wine vs AOT 锁步结算验收通过（见 4.1.5）。原说明：lift_c 产出 28,549 个函数，lift_imm 加 lift_missing 之后变成 36,709 个；共享机器（box）上的 /workspace/ra2-build/lifted/libra2_lifted.a 为 118 MB，/workspace/ra2-build/lifted/aarch64/libra2_lifted.a 为 125 MB。怀疑从函数中间入口重新翻译，导致同一段 guest 代码存在多份（未证实）。下一步先扫描生成的 shard_*.c 中的 L_<地址> 标签，统计每个 guest 地址被翻译了几次；再把中间入口改为跳进已有函数的标签，或拆成共享块；用逐帧状态哈希和双架构战场回归验证确定性。
4. **热路径性能优化**：交接时参考数据为 qemu-aarch64 首轮 224 帧/45 秒。放到零 OOS 联机验收通过之后。下一步：直接调用去查表、寄存器局部化消别名、按需计算标志位；每步用逐帧状态哈希校验。
5. **用户的 Mac 上做 Xcode 实机编译**（配合 @ra2-hal、@ra2-ios）：把 arm64 的 libra2_lifted.a、softfloat.a 和 runtime/（RA2_CTX_ASM + ra2_ctx_aarch64.S）接入 iPadOS Metal/Audio/Touch 宿主，在用户的 Mac 上用 Xcode 编译并上真机。
6. **跨架构联机零 OOS 验证**（交给 @ra2-lobby）：用共享机器（box）上的 /workspace/ra2-build/bin/x86_64/ra2_aot_runner 和 /workspace/ra2-build/bin/aarch64/ra2_aot_runner 对接 run_match.py / mock_lobby_harness.py，比较双方 stats.dmp。

### 4.4 已知问题和坑

- lift_missing.py 必须在 lift_imm.py 之后补跑，否则 shard_imm 中的跳转表不闭合。
- guest 线程栈基址是 0x70000000，要避开 VirtualAlloc 的区间。
- 包含 ra2_log.h 等系统相关头文件之前必须先定义 #define _GNU_SOURCE，即 ra2_log.h 要放在 _GNU_SOURCE 之后 include。
- 共享机器（box）没有注册 aarch64 的 binfmt，aarch64 程序必须用 qemu-aarch64 -L /usr/aarch64-linux-gnu 运行。
- 不要在别人验收中途替换共享产物。ra2-lobby 正在用 cbfd8bf 构建的 runner 做联机验收；基于 0bd1b50 的新构建只输出到共享机器（box）上的 /workspace/ra2-build/bin/{x86_64,aarch64}/ra2_aot_runner.new，等协调人通知后再替换。
- 第 3 节第 4 步的 make 命令会直接写入共享发布目录；实际构建请先把 OUT_DIR 指向临时目录。Makefile 没有记录头文件依赖，改了头文件后要使用干净的 OBJ_DIR，避免旧目标文件残留。
- IAT 中有 CopyFileA，但运行时没有实现，调用会触发未实现 IAT 并返回 -5；也没有 MoveFile*，所以改名的叠加层语义尚未实现。
- 以 / 开头的宿主绝对路径不经过 user_dir 叠加层。
- 叠加层下删除只存在于 game_dir 的文件会返回 ERROR_ACCESS_DENIED；删除 user_dir 中的副本后，game_dir 里的同名文件会重新可见（没有 whiteout）。
- Linux 薄壳的 g_sig_cpu 在库化后没有赋值，SIGSEGV 诊断中的 eip/esp 显示为 0。SIGTERM/SIGINT 仍由薄壳直接结束进程。
- SIGALRM 处理器调用 ra2_aot_request_stop()，后者会调用 ra2_input_post_quit() 并对 HAL 输入互斥锁加锁。这不是严格异步信号安全的；如果信号恰好打断持有同一把锁的代码，理论上会死锁。本次未观察到这种情况。
- ra2_aot_run() 开始时会清除此前的停止请求。
- 薄壳把库的负返回值映射为 128 + (-返回值)。
- 路径说明：游戏资源在共享机器（box）上的 /workspace/HTRA2Game，构建产物在共享机器（box）上的 /workspace/ra2-build；不要把生成物提交进仓库。

### 4.5 P2 性能优化与真机问题交接（2026-12-29 晚，UTC+8）

wip/aot 相对 main（08caebf）新增 4 个提交：

| 提交 | 内容 | 验证 | 建议 |
|---|---|---|---|
| `61d4e82` | step1：`cpu_state.h` 中 60 个 alu_*/set_flags_*/calc_pf 助手加 `RA2_HOT_INLINE`（always_inline） | step2 回归（含 step1）双架构 0-OOS PASS；x86_64 帧耗时 30.15 → 28.40 ms（−5.8%）；已进 iOS 包（wip/ios@a083a7e，CI 52546614129） | 合入 main |
| `4708fae` | step2：dispatch.c 哈希表合并为 `ht_slot_t ht[]`（HT_BITS=18）+ 4096 项直接映射前置缓存 `dc[]`（不缓存未命中） | `regress_0oos.sh` 第二轮 PASS（第一轮 wine_vs_x86 UDP 丢 157 包判 FAIL，OOSY=0，判为环境偶发）；帧耗时 28.68 ms，相对 step1 在噪声内，无收益 | **暂不合入**，先查无收益原因 |
| `d8907fc` | `RA2_LOG=input`：Peek/GetMessageA 与 DispatchMessageA 的鼠标（0x0200–0x020E）/键盘（0x0100–0x0109）消息逐条打印，GetCursorPos 每 120 次采样一条 | 仅 -fsyntax-only；真机 2248 日志已正常产出 `[input]` 行 | 合入 main |
| `27d2db7` | `ra2_aot.h` 新增只读 `uint32_t ra2_aot_peek_u32(uint32_t va)`（无锁、原子读 g_run_cpu，未运行返回 0）；宿主用它读 CurrentFrame 0xA8ED84 算逻辑 fps | -fsyntax-only；已 cherry-pick 进 iOS 包 a083a7e | 合入 main |

合入建议：按 `61d4e82`、`d8907fc`、`27d2db7` 顺序 cherry-pick 到 main（已验证可在 step1 之上干净应用、不带 step2），或在 PR 中 revert `4708fae`。

#### 4.5.1 性能数据

详见 `/workspace/ra2docs/perf-baseline.md` 第 7 节（box 独占、x86_64、30 s 跑取后 20 s、三轮交替）：base 30.15 ms / 33.2 fps，step1 28.40 ms / 35.2 fps，step2 28.68 ms / 34.9 fps。原始数据 `/workspace/ra2-build/perf/results.txt`，脚本 `perf/run_p2.sh`、`measure.sh`、`fstats.py`。aarch64 在 box 上靠 qemu 运行，uprobe 帧耗时无参考意义，未测。

真机：GameSpeed=0 在单人局不限帧，Donald 反馈"比正常还快"，"慢一半"已不成立；逻辑帧计数（peek CurrentFrame）已在 a083a7e 包中，待下一份真机日志确认逻辑 fps。

#### 4.5.2 灰熊坦克不开炮（未解决，最高优先级）

现象（真机 aarch64，skirmish fixture，日志 `/workspace/ra2docs/device-logs/2248/`）：敌我双方灰熊都不开火，攻击光标正常，下攻击令无效；光棱坦克、美国大兵正常攻击。Wine 对照（ra2-lobby，GameSpeed=1，`/tmp/solo/ff2/`，脚本 `/tmp/solo/ff2.sh`：Xvfb + xdotool 框选后 Ctrl+点地面强制开火）灰熊能开炮，因此是我们这边的问题，不是 HT 规则。

已排除：
- 输入命令路径：触摸先发 MOUSEMOVE 再按键（ra2-hal 核对 big.log），攻击准星正确。
- HT mod 规则：Wine 下正常。

注意：现有双架构 0-OOS 回归地图大概率没有灰熊，因此没覆盖到这条路径。

box 上 x86_64 AOT 复现进度（未下结论，aarch64 未跑）：
- 脚本 `/workspace/aot-nofire/ff_aot.sh`（由 ff2.sh 改，Xvfb `:96` + `--sdl2` 800×600）：`DISP=96 PORT=28796 /workspace/aot-nofire/ff_aot.sh /workspace/ra2-build/bin/x86_64/ra2_aot_runner.new <tag>`；结果在 `/workspace/aot-nofire/ffaot/{x86b,x86c,obs,keytest}`。
- 框选成功（出现血条），Ctrl+点地面后单位拉出绿线并移动，后续截图未见炮口闪光/弹坑。
- **但测试本身可疑**：光标一直是绿色十字、未变攻击光标；`keytest.sh` 里按 Esc 也没弹菜单。独立 SDL 程序能收到 Ctrl（scancode 224）和 Esc，所以怀疑是 runner 侧键盘事件（`ra2_linux_sdl2.c` → `ra2_input_key_event`）或焦点问题，强制开火被当成了移动。

下一步：
1. gdb 断 `ra2_input_key_event`，确认 xdotool 的 Ctrl/Esc 是否进 HAL；用含 `d8907fc` 的 runner 开 `RA2_LOG=input`（`.new` 不含该日志）。
2. 键盘不通则改用"选中灰熊后点敌方单位"直接攻击（不依赖 Ctrl），或等 AI 进攻看自动还击。
3. x86_64 若能开火 → 用 qemu 跑 aarch64 对比，重点查 softfloat 三角/开方、`ra2_ctx_aarch64.S`、lifted C 中跨架构行为不同的 UB（移位、有符号溢出、浮点→整数转换越界：x86 cvttsd2si 返回 0x80000000，aarch64 饱和）；
   x86_64 也不开火 → 查 105mm/Cannon 弹道函数的 lift。
4. 也可用同 ini 无输入跑 x86_64 与 aarch64，按 CurrentFrame（0xA8ED84，`ra2_aot_peek_u32`）对比状态找首个分歧。

#### 4.5.3 其他遗留

- 网络握手等待路径不响应停止请求（`ra2_aot_run` 5 s 内不返回，薄壳 142 退出），需在 wsock recv/等待循环调用 `ra2_aot_check_stop()`。
- step2 无收益原因待用 perf record 查（猜测原哈希本就近乎一次命中，`ra2_dispatch_loop` 7% 主要是循环与间接调用本身）。
- 后续热点：x87/softfloat（9.7%）、未解析 libc（6.9%）、lifted 热点函数（fn_00491820 等，见 perf-baseline 第 3 节）。
- lift_c.py 条件判断多余括号（如 `if ((c->sf == c->of))`）；lift_imm 并行化（目前单线程 15.5 min、3.7 GB RSS）。

---

## 5. 此前实测记录

> **协作式线程、声音循环根因与双架构全量重 Lift 实测结论（2026-12-29 UTC+8）**：
> - **全量重 Lift 与跳转表闭合**：基于 共享机器（box）上的 `/workspace/HTRA2Game/gamemd-spawn.exe`（MD5 `4ba642ae693d31be6055ab599c9efd43`）与 `/workspace/ra2-build/baked`（含 `773e228` 段覆盖/moffs 与 hook/thunk/reloc CFG 改进），`discover_cfg.py` 覆盖率 **88.43%**（196,754 基本块、1,255,592 条指令），`lift_c.py` 直译 **2,830,604 / 2,834,434 条指令（99.86%）**；发现 `shard_imm_*.c` 中的音频跳转表 `0x00409fdc -> 0x00409f7d` 需在 `lift_imm.py` 之后再跑 `lift_missing.py` 闭合（补齐 859 个跳转表/目标，共扫描 437 张跳转表），最终产物 **36,709 个函数**、81 个 C 分片，并行 `-P6` 编译为 `/workspace/ra2-build/lifted/libra2_lifted.a`（118 MB）与 `/workspace/ra2-build/lifted/aarch64/libra2_lifted.a`（125 MB）。
> - **协程上下文接口与协作式线程（`ra2_ctx.h` + `guest_threads.[ch]`）**：已将 `ucontext` 抽离为 `runtime/ra2_ctx.h` + `runtime/ra2_ctx_ucontext.c`，并兼容 `@ra2-hal` 合入的 `RA2_CTX_ASM` + `ra2_ctx_aarch64.S`（`make ctx-test` 与 `make ctx-test-aarch64` 均通过：`coroutines=3 rounds=6 checks=27`；`guest_threads.c` 在 `-DRA2_CTX_ASM` 下零警告通过编译）。修复了 `win32_shim.c` `#define _GNU_SOURCE` 顺序编译错误、guest 线程栈基址由 `0x60000000` 迁至 `0x70000000`（避开 `VirtualAlloc`）、`SetEvent`/`ReleaseMutex`/`ReleaseSemaphore`/`LeaveCriticalSection` 立即唤醒等待线程防止丢失唤醒/饥饿、补齐 `TryEnterCriticalSection`/`CreateSemaphoreA/W`/`ReleaseSemaphore` 及 `ra2_log.c` `:` 分隔符对称解析。独立单元测试在 x86_64 与 `qemu-aarch64` 均通过（`switches=15`）；双架构 `--smoke` 均通过（`presented=3 nonblack=3`）。
> - **单机战场与音频流线程 `0x004095b0` 实测（`XDustbowl.MAP`，1P + 1 AI，`SDL_AUDIODRIVER=dummy`，Xvfb + `xdotool` 点击，零崩溃、零未映射调用、零冷指令）**：
>   - **x86_64 原生（共享机器（box）上的 `/workspace/ra2-build/bin/x86_64/ra2_aot_runner`，18s）**：呈递 **830 帧**，DirectDraw 锁 **22,115 次**，Win32 IAT 覆盖 **134 个 API**，IBlowfish 18 把密钥 / 3,173 解密块；协作式线程切换 **1,806 次**，音频流线程 `0x004095b0` 调度 **396 次（161,717 次 guest 调用、2,452 次 IAT 调用）**；DirectSound **Play=64 / Stop=67 / Lock=107**，单位语音（`buf=3`）按 11,264 字节（45,056 / 4）分片播完后立即调用 `Stop`（`status 0x5 -> 0x0`）不再循环，背景流（`buf=4`）按 11,264 字节稳定续填。
>   - **ARM64 `aarch64`（共享机器（box）上的 `/workspace/ra2-build/bin/aarch64/ra2_aot_runner`，`qemu-aarch64`，45s）**：呈递 **224 帧**，DirectDraw 锁 **19,980 次**，Win32 IAT 覆盖 **134 个 API**，IBlowfish 18 把密钥 / 3,173 解密块；协作式线程切换 **981 次**，音频流线程 `0x004095b0` 调度 **291 次（158,342 次 guest 调用、1,724 次 IAT 调用）**；DirectSound **Play=91 / Stop=91 / Lock=122**，零循环残留。
> - **Release 日志开关实测**：未设置 `RA2_LOG` 时默认静默（无 `[THREAD]`/`[DS]`/`[FILE]`/`[VIDEO]`/`[WSOCK]`/IAT 统计输出，8s 运行仅输出 2 行 `[LOADER]` 启动横幅与超时信号摘要）；设置 `RA2_LOG=thread,com,stats,file` 后按类别精准开启。
> - **默认命令行与模块名证据审计**：检索 `HTEsport.dll`（ASCII 与 UTF-16LE）仅含 `0x7a758: spawn.ini`，无任何 `"gamemd"` 或 `"HTEspr"` 字符串；`gamemd-spawn.exe` 仅含 UI 键 `0x435708: STT:MainButtonExitGamemd`。运行期开启 `RA2_LOG=file` 实测：`GetCommandLineA` 仅被 `gamemd-spawn.exe` 自身调用 2 次（`0x007cd89b` CRT、`0x00b7d705` spawner 解析 `-SPAWN`），`GetModuleFileNameA` 仅被 `gamemd-spawn.exe` 调用 4 次（`0x007d5ba2`、`0x006bbfe1`、`0x006bb3b4`、`0x00b7c2a1`），`HTEsport.dll`（`0x10000000` 段）全程 **0 次**调用。结论：`gamemd-spawn.exe -SPAWN` 可安全作为默认命令行。

> ra2_aot_run library entry (2026-12-29 UTC+8):
> - Interface is runtime/ra2_aot.h. Host calls ra2_hal_init() first, then blocks in ra2_aot_run() on a dedicated thread. The library does not init or shut down HAL and does not touch SDL2.
> - Return: guest exit code >= 0; -1 bad cfg; -2 already run in this process; -3 arena mmap failed; -4 baked load failed; -5 guest fatal.
> - ra2_aot_request_stop(exit_code) is callable from any thread, sets an atomic flag and calls ra2_input_post_quit. Checked at PeekMessage/GetMessage, Sleep/Wait, Flip/Present and the scheduler loop.
> - Fatal errors use ra2_halt_fatal_error. If the fatal happens on a guest coroutine stack or the scheduler stack, the runtime switches back to the host stack before longjmp into ra2_aot_run, which returns -5 without exiting the process.
> - Library objects no longer call exit/abort/_exit. Signal handlers stay in the Linux thin shell loader.c. SIGALRM for --max-seconds calls ra2_aot_request_stop(0).
> - Present: the library installs an internal callback that records and dumps frames, then calls the host callback registered earlier; com_hle.c calls ra2_thread_yield() and checks the stop flag after ra2_video_present() returns. HAL gained read-only ra2_video_get_present_callback(). Before return, the host callback is restored, file handles are closed, coroutine stacks are freed and the guest arena is unmapped. Full multi-run teardown remains the next mandatory item.
> - Overlay runtime/ra2_fs.[ch]: reads look in user_dir then game_dir. Writes (write access, CREATE_NEW/CREATE_ALWAYS/OPEN_ALWAYS/TRUNCATE_EXISTING), deletes and directory creation go to user_dir. Opening an existing game_dir file for write copies it up first. user_dir NULL means game_dir. baked_dir is read-only. Thin shell adds --game-dir/--user-dir and RA2_GAME_DIR/RA2_USER_DIR.
> - Default command line when command_line is NULL: gamemd-spawn.exe -SPAWN. g_exe_path is C:\HTRA2Game\gamemd-spawn.exe.
> - Unit tests: make -C ra2-ipad/runtime lib-test and lib-test-aarch64, no game files. Bad cfg -> -1; missing baked dir -> -4; second call -> -2; zero baked unmapped entry -> -5 and process stays alive; fatal on a coroutine stack switches back to the host stack. Overlay read/write, case-insensitive lookup, copy-up and NULL user_dir fallback passed.
> - Dual-arch --smoke passed. ctx-test and ctx-test-aarch64 passed (coroutines=3 rounds=6 checks=27). guest_threads.c compiles with -DRA2_CTX_ASM on x86_64 and aarch64.
> - nm on runtime objects: only thin-shell rt_loader.o references _exit; library objects have no exit/abort/_exit.
> - Skirmish with spawn.ini only in user_dir and --max-seconds: x86_64 25s exit 0, [HALT] stop requested (code=0x00000000), presented=3154 nonblack=3147. qemu-aarch64 45s exit 0, stop requested, presented=1381 nonblack=1374, cooperative switches 2939, audio thread 0x004095b0 scheduled 528 times. Neither log matched unmapped/cold/segfault/fatal.
> - In those timed stops user_dir still contained only spawn.ini, and game_dir gained no regular files. Whether stats.dmp written at match end lands in user_dir still needs a longer match or a full lobby match.
> - Known gaps: CopyFileA is in the IAT but unimplemented (calling it takes the unimplemented-IAT fatal path). There is no MoveFile implementation. Host absolute paths starting with / bypass the overlay.
