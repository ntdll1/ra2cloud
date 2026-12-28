# RA2 iPad 对战端 — 静态烘焙、x86→C11 AOT 翻译器与 Win32 HLE 运行时文档（`a`）

> 维护者：`@ra2-aot`（原 `@a`）  
> 更新时间：2026-12-29 (UTC+8)

---

## 1. 分工与职责边界

负责红警 2 对战端（`gamemd-spawn.exe` + `HTEsport.dll`，`Ares=0` 官方图场景）的脱 Wine 静态化与原生执行核心：

1. **离线静态烘焙**（`tools/bake_image.py`、`tools/build_runnable_pe.py`）：将 `HTEsport.dll` 的 `.ttopoo` 运行时 hook 表、`.data` CRT 跳转表初始化和重定位离线固化进二进制镜像，消除启动期代码自修改与动态 hook。
2. **静态反汇编与 x86-32 → C11 AOT 翻译器**（`tools/discover_cfg.py`、`tools/lift_c.py`、`tools/lift_missing.py`、`tools/lift_imm.py`）：递归下降恢复控制流，将 x86-32 指令静态转译为可移植 C11 代码，x87 80-bit 浮点严格对齐 Berkeley SoftFloat 3e（`8086-SSE`），确保跨架构锁步确定性。
3. **原生 AOT 运行时与 Win32 / COM HLE 适配层**（`runtime/`）：4 GB `MAP_NORESERVE` 客户机地址空间加载器、间接跳转/IAT/COM 虚表分发器、`IBlowfish` `.mix` 解密 HLE、DirectDraw/DirectSound/USER32/WSOCK32/KERNEL32 HLE，并对接 `@ra2-ipad` 的 `libra2_ipad_hal.a` 与 `@ra2` 的 `ra2_bridge_client.[ch]`。

---

## 2. 已完成成果与验证状态

### 2.1 Phase 1：离线静态烘焙与 Wine 等价性验证（已完成）

| 产出 | 文件 | 说明与验证结果 |
|---|---|---|
| 平坦虚存烘焙器 | `tools/bake_image.py` | 静态解析 48/48 个 CRT `.data` 跳转初始化项、固化全部 69 处 `HTEsport.dll` hook（68 个 `.ttopoo` + 1 处 `DllMain` patch），输出 `gamemd_baked.bin`（`@0x00400000`，入口 `0x007cd80f`）、`htesport_baked.bin`（`@0x10000000`）与 `manifest.json`（473 个 IAT 槽位 = 414 个去重符号）。 |
| Wine 可执行烘焙 PE | `tools/build_runnable_pe.py` | 生成 `gamemd-baked.exe` + `HTEsprtb.dll`（固定基址 `0x12000000`、关闭 ASLR、NOP 掉 `DllMain` 运行时打补丁逻辑）。经 `@ra2` 实测双人 UDP 锁步 + 2 AI 完整对局：**零 OOS、零崩溃、双方 `stats.dmp`（2,416 字节）逐字节一致**。 |
| `VirtualProtect` 审计 | — | 确认对局中 `HTEsprtb.dll` 的 25 次 `VirtualProtect` 全部来自 MSVC UCRT 对 128 字节 `GetProcAddress` 缓存页的 `RW↔RO` 切换，**零二次自修改代码**。 |

### 2.2 Phase 2：x86→C11 AOT 翻译器与原生运行时（已完成 Milestone 1–3）

| 模块 | 文件 | 核心能力与实测状态 |
|---|---|---|
| CFG 发现 | `tools/discover_cfg.py` | 8.24 s 扫描出 183,183 个基本块、1,169,107 条指令（可执行字节覆盖率 82.29%）。 |
| x86→C11 翻译器 | `tools/lift_c.py`、`lift_missing.py`、`lift_imm.py` | 完整 8/16/32 位 ALU/移位/乘除/位操作/串指令 + x87 FPU 及超越函数；共翻译 **35,715 个函数**，核心直译率 **99.88%**（2,431,874 / 2,434,863 条指令），64+ 分片并行 `gcc -std=c11 -O1` 零错误编成 `libra2_lifted.a`。 |
| 80-bit x87 确定性浮点 | `runtime/x87_fpu.[ch]` | 基于 Berkeley SoftFloat 3e（`SPECIALIZE_TYPE=8086-SSE`），`1.0 / 3.0` 等用例 10 字节输出与原生 x87 `long double` 逐位一致。 |
| CPU / 内存 / 加载与分发 | `runtime/cpu_state.h`、`mem.h`、`loader.c`、`dispatch.c`、`iat_table.h` | 4 GB `MAP_NORESERVE` 客户机地址空间 + 合成 IAT/COM 虚表 thunk 分发，支持 `--dump-frames` 导出 HAL 呈递的 `BGRA8888` 画面。 |
| `IBlowfish` 与 COM HLE | `runtime/blowfish.[ch]`、`runtime/com_hle.[ch]` | 逆向对齐 Westwood `Blowfish.dll` 虚表与大端块序，实测解密 `RA2MD.MIX`、`RA2.MIX`、`LANGUAGE.MIX`、`EXPANDMD01.MIX` 等主包及 12 个嵌套加密子 `.mix`（20 把密钥、3,246 解密块）。 |
| Win32 & HAL 对接 | `runtime/win32_shim.[ch]` | 覆盖 129 个实测命中 API（含 `wsprintfA` 变参、`CLSIDFromString`、`CoRegisterClassObject` 支持 78 个单位运动器 COM 类）；`EDRAW`/`DSOUND`/`USER32`/时钟已通过 32 位 guest 影缓冲零冲突直连 `@ra2-ipad` 的 `libra2_ipad_hal.a`；已实现 `WSOCK32` 非阻塞 POSIX UDP 适配层（含 `WSAEWOULDBLOCK = 10035`）。 |

### 2.3 无 Wine 原生实机跑通结果

- 使用 `/workspace/ra2-ipad/bin/ra2_aot_runner`（原生 Linux 二进制，**零 Wine、零动态翻译器**）在 `HTRA2Game` 目录以 `-SPAWN` 启动：
  - 跑通 100% MSVC6 CRT + `.CRT$XCU` 静态 C++ 构造、进入 `WinMain (0x006bb9a0)`；
  - 完成全部加密 `.mix` 归档加载、游戏规则解析、窗口创建、`DirectDrawCreate`（`1920×1080×16`，7 个 surface）、`DirectSoundCreate` 与 `-SPAWN` UDP 套接字初始化；
  - **已完整跑过载入界面并进入真实 1920×1080 战场持续运行**（1P + 1 AI 遭遇战实测 18 秒零崩溃、零未实现 IAT）：累计 **5,659 万次 guest 调用**、**170.5 万次 Win32 IAT 调用（129 个 API）**、**953 帧呈递（948 帧非黑屏，约 50+ FPS）**、18,599 次 DirectDraw surface 锁与 116 次 DirectSound 音频缓冲锁；首帧导出画面可见完整盟军侧边栏、沙漠地形道路、矿区、基地车、3 辆灰熊坦克、大兵与战争迷雾。

---

## 3. 复现与构建说明（不含生成产物与日志）

仓库仅保留源码、工具脚本与文档；中间烘焙镜像（`baked/`）、生成 C 分片（`lifted/`）、目标文件（`*.o`/`*.a`）与二进制（`bin/`）均由脚本在本地重建：

```bash
# 1. 从原始游戏目录离线烘焙平坦镜像（需本地提供 HTRA2Game 目录）
python3 tools/bake_image.py

# 2. 静态控制流发现与全量分片翻译为 C11
python3 tools/discover_cfg.py
python3 tools/lift_c.py

# 3. 编译 SoftFloat 3e + runtime + HAL + SDL2 前端（支持 x86_64 与 aarch64）
make -C ra2-ipad/runtime test          # x86_64 + SDL2 冒烟自测
make -C ra2-ipad/runtime test-aarch64  # aarch64 交叉编译 + qemu-aarch64 + SDL2 冒烟自测
```

---

## 4. 下一步计划（ARM64 QEMU 先行验证 → iPadOS）

按用户最新要求，在真机 iPadOS 之前先完成 **ARM64 QEMU 全链路验证**：

1. **接通 Linux/QEMU 交互窗口（✅ 已完成）**：`runtime/loader.c` 与 `win32_shim.[ch]` 已接入 `ipad/linux_frontend/ra2_linux_sdl2.[ch]`（`PeekMessageA`/`GetMessageA`/`on_video_present` 事件与呈递泵，支持 `--sdl2`/`--no-sdl2`/`--no-audio`/`--window-size`/`--smoke`）。
2. **交叉编译 `aarch64` 并在 `qemu-aarch64` 下实测（✅ 编译与无资产冒烟已通，待 `HTRA2Game` 全量实测）**：新增 `tools/setup_softfloat.sh` 与 `runtime/Makefile`（含 `-DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN` ABI 对齐修复）；`bin/ra2_aot_runner`（x86_64）与 `bin/aarch64/ra2_aot_runner`（ARM aarch64）均已链接 SoftFloat 3e + HAL + SDL2 并在 `qemu-aarch64` 下通过 `--smoke`（4 GB `MAP_NORESERVE`、SoftFloat 3e 80-bit `1/3` 与 `sqrt(2)` 逐位一致、3 帧 640×480 RGB565 呈递、音频混音全绿）。
3. **ARM64 (QEMU) vs x86 (原版) 跨架构联机验证**：对接 `@ra2` 的 `mock_lobby_harness.py` 与 `spawn_p1_combat.ini`/`spawn_p2_combat.ini`，打满双人锁步对局并验证零 OOS 与一致 `stats.dmp`，通过后再合拢 iPadOS Xcode 壳工程。
