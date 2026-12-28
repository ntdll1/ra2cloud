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
python3 ra2-ipad/tools/lift_missing.py
python3 ra2-ipad/tools/lift_imm.py

# 3. 编译 lifted 分片（8 核共享机建议 -P6；x86_64 与 aarch64 分别输出到 $RA2_LIFTED_DIR/ 与 $RA2_LIFTED_DIR/aarch64/）
cd ra2-ipad
mkdir -p "$RA2_LIFTED_DIR/aarch64/obj"
CFLAGS="-std=c11 -O1 -Wno-unused-label -Wno-unused-variable -Wno-unused-but-set-variable -Iruntime -Ithird_party/softfloat-3e/source/include -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN"
printf "%s\n" "$RA2_LIFTED_DIR"/shard_*.c "$RA2_LIFTED_DIR/dispatch_table.c" | xargs -P6 -I{} bash -c \
  'f="{}"; b=$(basename "$f" .c); aarch64-linux-gnu-gcc '"$CFLAGS"' -c "$f" -o "'"$RA2_LIFTED_DIR"'/aarch64/obj/${b}.o"'
aarch64-linux-gnu-ar rcs "$RA2_LIFTED_DIR/aarch64/libra2_lifted.a" "$RA2_LIFTED_DIR"/aarch64/obj/*.o

# 4. 链接 SoftFloat 3e + runtime + HAL + SDL2 前端并跑冒烟自测
make -C runtime ARCH=x86_64 USE_SDL2=1 \
  OUT_DIR="$RA2_BIN_DIR" OBJ_DIR="$RA2_BIN_DIR/obj-x86_64" \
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

1. **ARM64 (QEMU) vs x86 (Wine) 跨架构联机零 OOS 验证**（交接 `@ra2-lobby`）：对接 `mock_lobby_harness.py` 与双人 `spawn.ini`，验证完整对局零不同步与 `stats.dmp` 逐字节一致。
2. **iPadOS Xcode 壳工程合拢**（配合 `@ra2-ipad`）：将 `libra2_lifted.a`（arm64）+ `softfloat.a` + `runtime/` 接入 iPadOS Metal/Audio/Touch 宿主。
3. **AOT 热路径优化（延后至零 OOS 锁步通过后）**：直接调用去查表、寄存器局部化消别名、按需标志位计算，每步以逐帧状态哈希校验确定性。
4. **冷路径段前缀与 Hook/Thunk/Reloc 发现收尾**：`tools/lift_c.py` 已支持平坦模型 CS/DS/ES/SS 段覆盖（含 A0–A3 moffs 与 `notrack` 前缀，修复 `0x10011bbc` 等 HTEsport `ds:[...] ` hook 冷路径，剩余非串指令段覆盖冷点=0），`tools/discover_cfg.py` 已补全 `baked_hooks` 相对跳、`FF 25` thunk 及其邻居/落穿点、PE `.reloc` 代码目标与嵌入式跳转表（CFG 覆盖率 82.29%→88.43%，全量翻译 36,418 函数、冷点 7,966→7,363）。复现按第 3 节步骤 1–5；**待完成**：重编 `aarch64` `libra2_lifted.a`、`make -C ra2-ipad/runtime ARCH=aarch64 USE_SDL2=1 test-aarch64` 及 `qemu-aarch64` 战场 `xdotool` 鼠标点击回归。

5. **多局复用 teardown（必做）**：在 `ra2_aot_run` 第一版合入之后、iPad 真机联调之前完成完整运行时 teardown；**验收标准**：同一进程连续 `ra2_aot_run` 两局，第二局能正常进入战场，内存不持续上涨。
6. **默认命令行证据化确认**：待 `/workspace/HTRA2Game` 就绪后，检索 `HTEsport.dll` / `gamemd-spawn.exe` 中 `"gamemd"` 字符串引用并开启 `RA2_LOG=file` 检查 `GetModuleFileNameA/W` 与 `GetCommandLineA/W` 调用方与返回值，依据实测结果最终确定默认命令行（`gamemd-spawn.exe -SPAWN` 或其他）。

> **最新实测进度（2026-12-29 UTC+8）**：
> - **协程上下文接口与协作式线程（已通过单元测试 + 双架构 smoke test）**：已将 `ucontext` 抽离为 `runtime/ra2_ctx.h` + `runtime/ra2_ctx_ucontext.c`（预留 `RA2_CTX_ASM` 编译开关供 `@ra2-hal` 接入 AAPCS64 汇编，保存 `x19–x29, lr, sp, d8–d15` 且不碰 `x18`），`runtime/guest_threads.[ch]` 改用 `ra2_ctx_t`。修复了 `win32_shim.c` 中 `#define _GNU_SOURCE` 顺序导致的编译失败、将 guest 线程栈分配基址由 `0x60000000` 移至 `0x70000000`（避开 `VirtualAlloc` 区间）、`SetEvent`/`ReleaseMutex`/`ReleaseSemaphore`/`LeaveCriticalSection` 立即唤醒等待线程防止丢失唤醒/饥饿、补齐 `TryEnterCriticalSection`/`CreateSemaphoreA/W`/`ReleaseSemaphore` 及 `ra2_log.c` 的 `:` 分隔符对称解析。
> - **实测验证结果**：独立单元测试（覆盖 `CreateThread`、`CREATE_SUSPENDED`/`ResumeThread`、自动/手动复位事件、互斥量、信号量、临界区竞争、`WaitForMultipleObjects`、`Sleep` 超时、`ExitThread` 与线程 TLS/LastError 隔离及 `RA2_LOG` 掩码）在 **x86_64 原生** 与 **aarch64（`qemu-aarch64`）** 均 100% 通过（`switches=15`）；双架构 SoftFloat 3e + runtime + HAL + SDL2 `--smoke` 均通过（`presented=3 nonblack=3`）。
> - **待完成（等待 `@ra2-lobby` 就绪 `/workspace/HTRA2Game` 与 `/workspace/ra2-build/baked`）**：全量重 lift（`773e228`+）与编译 x86_64 / aarch64 `libra2_lifted.a` + runner → 验证音频流线程 `0x004095b0` 调度与 DirectSound 锁/播行为（单机战场点击选基地车确认语音只播一次不循环）→ 验证 release 构建 `RA2_LOG` 默认静默与环境变量开关 → 完成 `GetModuleFileNameA`/`GetCommandLineA` 证据化审计 → x86_64 与 `qemu-aarch64` 战场点击回归。
