# wip/aot-present 实现与实测报告

## 目标与改动
1. **合并同帧多次 primary present**（`ra2-ipad/runtime/com_hle.{h,c}`、`win32_shim.c`、`ra2_aot.c`）：
   - primary surface 上的 `Unlock` / `Blt` / `BltFast` 仅标记 `g_primary_dirty = 1`（`mark_primary_dirty`），不再立即整帧拷贝并触发 `ra2_video_present()`；`M_DDS_FLIP` 仍即时 flush，`M_DD_SET_DISPLAY_MODE` 清除脏标志。
   - 在真正帧/空闲边界统一调用 `com_hle_flush_present(c)`：`PeekMessageA`、`GetMessageA`、`Sleep(ms > 0)`、`SleepEx(ms > 0)`，以及退出前 `ra2_aot_run` 中 `com_hle_flush_present_noyield(&cpu)`（确保末帧 dump 完整）。
   - **关键定位**：实测发现 RA2 每逻辑帧在两次 primary `Blt` 之间会调用一次 `WaitForSingleObject`，因此**不能**在 `WaitForSingleObject` / `WaitForMultipleObjects` 中 flush，否则每逻辑帧仍会拆成 2 次 present；对无消息泵的加载/紧循环提供 33 ms 兜底 flush。
2. **优化 `frame_is_nonblack`**（`ra2-ipad/runtime/ra2_aot.c`）：
   - `ra2_host_frames_nonblack > 0` 且当前帧不打印 `RA2_LOG_VIDEO` 详细像素数时，直接跳过全帧像素扫描（保持 `ra2_host_frames_nonblack` 与 `ra2_host_last_nonblack_seq` 语义不变）。
   - 需要扫描且不要求精确计数时，达到 `nb > 100` 即提前返回。

## 实测对比（2026-12-30，x86_64，单人 1P vs AI，Xvfb + llvmpipe，25s `run_solo.py --probe`）

| 场景 | 基线 `main` (`059ba96`) | `wip/aot-present` | 变化 |
|---|---:|---:|---|
| `SDL_RENDER_VSYNC=1` 稳态逻辑帧率（10s→25s） | **30.89 fps**（frame 149→621） | **61.08 fps**（frame 294→1232） | **+97.7%（约 2.0×，跑满 60fps）** |
| `SDL_RENDER_VSYNC=1` 总 present 次数 | 1,330（2.14 次/逻辑帧） | 1,322（1.07 次/逻辑帧，稳态 1.00×） | 单帧 present 减半 |
| `SDL_RENDER_VSYNC=0` 稳态逻辑帧率（10s→25s） | 61.09 fps（frame 302→1229） | 59.76 fps（frame 279→1229） | 持平（游戏自身限帧） |
| `SDL_RENDER_VSYNC=0` 总 present 次数 | 2,592（2.11 次/逻辑帧） | **1,340**（1.09 次/逻辑帧，稳态 1.00×） | **-48.3% present（整帧 memcpy + RGB565→BGRA 减半）** |

- 视觉抽检：`VSYNC=1` 末帧截图（`shot_0059_t0025.699_final.png`）战区、单位、侧边栏、底部栏与光标完整，无黑屏或撕裂。
- iPad 真机实测帧率收益：**未验证**（预期同样减少约一半 `present_dds_to_hal` 整帧拷贝、RGB565→BGRA 转换与 `frame_is_nonblack` 扫描）。

## 回归验证
- 双架构 `lib-test` & `lib-test-aarch64`：PASS。
- 双架构 `--smoke`（x86_64 + qemu-aarch64，链接真实 `/workspace/ra2-build/lifted`）：PASS。
- 双架构 0-OOS 回归（`regress_0oos.sh`）：**PASS**（`wine_vs_x86` 47.6s `udp=382/382/drop0` `OOSY=0`；`x86_vs_a64` 282.0s `udp=587/587/drop0` `OOSY=0`，目录 `/workspace/ra2-build/logs/p5-aot-present-oos`）。
