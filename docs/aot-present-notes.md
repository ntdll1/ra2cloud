# wip/aot-present 进度笔记（WIP，未完成/未验证）

目标（下个版本）：
1. 同一逻辑帧内多次 primary present 合并，帧边界统一上传/显示。
2. `frame_is_nonblack`（runtime/ra2_aot.c:93）在首次出现非黑画面后不再全帧扫描，保持 `ra2_host_frames_nonblack` / `ra2_host_last_nonblack_seq` 语义。

## 动机（2026-12-30 实测，bin-777778e x86_64，单人 1P vs AI，Xvfb + llvmpipe）
- SDL_RENDER_VSYNC=1：12.6 fps（79 ms/帧）；=0：62.5 fps（16.00 ms/帧，剩余限帧疑似游戏按 GameSpeed Sleep，未验证）。
- 每逻辑帧约 4.9 次 present，每次 SDL_RenderPresent 同步等 vsync。
- VSYNC=0 主线程热点：present_dds_to_hal 链 inclusive 42.5%；RGB565→BGRA 9%；frame_is_nonblack 8%；memcpy 7%。

## 代码调查（静态，未验证）
- present 入口：runtime/com_hle.c:641/648/698/719，primary 上的 Unlock/Blt/BltFast 都调用 present_dds_to_hal（整帧 memcpy com_hle.c:368-371，转换 ra2_hal_video.c:534）。
- 游戏内主要通过 Blt/Unlock 更新 primary（fn_004bb0d0、fn_004baf40），不走 Flip；合并需要在 PeekMessageA/GetMessageA/Sleep 等帧边界及退出前 flush。
- Linux 前端：ra2_linux_sdl2.c:246 创建 renderer 带 SDL_RENDERER_PRESENTVSYNC；loader.c:157-160 每次 present 回调同步调用 ra2_linux_sdl2_poll → SDL_RenderPresent。
- iPad 宿主：不走 SDL，不在游戏线程等 vsync。RA2MetalView.swift 的 MTKView（60 fps，DisplayLink 异步）按 frame_seq 取帧上传；RA2AOTShim.c:120 的 ft_present_cb 只统计间隔、不阻塞。但 iPad 同样经过 present_dds_to_hal，所以重复拷贝/转换/非黑扫描在 iPad 上也存在，两项优化对 iPad 预期也有收益（未验证）。iPad 体感慢不太可能是 vsync 叠加造成（未验证）。

## 验证计划
VSYNC=1/0 帧率对比；与基线逐像素截图一致（固定逻辑帧号 dump）；双架构 lib-test；请 ra2-lobby 跑一局 0-OOS。
