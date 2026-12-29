# RA2Cloud iPadOS 原生 AOT 移植交接文档（`v0.1.0-ipad-handoff`）

交接时间：2026-12-29 (UTC+8)  
仓库：`https://github.com/ntdll1/ra2cloud`（主分支 `main`，交接标签 `v0.1.0-ipad-handoff`）

---

## 1. 当前版本里程碑（已全部合入 `main` 并验证）

### 1.1 AOT 运行时、Lifters 与多局生命周期（`ra2-ipad/runtime`、`ra2-ipad/tools`）
- **正式库入口与可控停止**：`ra2_aot_run()` / `ra2_aot_request_stop()` 已打通并接入 iPad 宿主；`switch_to_scheduler()` 恢复点检查停止标志，Linux 薄壳带 5s watchdog；库对象 `nm` 零 `exit`/`abort`/`_exit` 调用。
- **多局完整 teardown（零泄漏）**：移除单次运行锁 `g_has_run`，补全 `com_hle_shutdown()`、socket/分配器/线程/HAL 输入队列复位，修复 `on_video_present` 内 `longjmp` 导致的 3 MB/局视频缓冲泄漏。5 局连续战场验证：`rc=0`、`callback_held=0`、`FD=3`，第 2–5 局 live heap 恒定 `7,871,392 B`。
- **对局结算彻底打通**：初始化 `HTEsport.dll` CRT（`__security_init_cookie` + `dllmain_crt_dispatch(DLL_PROCESS_ATTACH)`）修复 `fn_10002170` `std::map` 死循环；替换音频退出自旋 `fn_00409ff0` 为让出式 HLE；补齐 `FlsGetValue2`、`CoDisconnectObject`、`CoRevokeClassObject`、`OLEAUT32!ord#34`。
- **全局基本块去重（瘦身 ~69%）**：`lift_c.py` 新增 `Lifter.lift_deduplicated()`（单归属多入口 `switch (c->eip)` + O(1) 宿主栈深度 `ra2_dispatch_loop()`/`ra2_tail_jmp()`，`HT_BITS=18`）：
  - C 源码：`252.3 MiB -> 76.6 MiB`（**-69.6%**），分片 `80 -> 64`，重复指令率 `71.57% -> 0.00%`。
  - `libra2_lifted.a`：`x86_64` `117.9 -> 37.3 MiB`（-68.4%），`aarch64` `124.6 -> 40.0 MiB`（-67.9%）。
  - 双架构 `lib-test` / `lib-test-aarch64` / `ctx-test` / `--smoke` / 双架构遭遇战 / Wine 对去重版 `aot-x86_64` 锁步结算（`OOSY=0`）全过。

### 1.2 跨架构联机验收与单端口 HTTP 桥接（`docker/`、`ra2-ipad/runtime/ra2_bridge_client.c`、`ra2-ipad/tools/`）
- **端到端跨架构零 OOS 结算全部通过**：
  - **Wine（p1）对 `aot-x86_64`（p2）**：43.6s 结算通过，`exitCode=0`、`OOSY=0`、`FINI=1`、0 丢包、`stats.dmp` 1716 B 仅落盘 `user_dir`、`/api/done` 双端 HTTP 200。
  - **Wine（p1）对 `aot-aarch64`（p2，`qemu-aarch64`）**：263.6s 自然打完结算通过，`exitCode=0`、`OOSY=0`、0 丢包、`stats.dmp` 1716 B 仅落盘 `user_dir`、`/api/done` 双端 HTTP 200。
  - **纯 AOT 跨架构（`aot-x86_64` 对 `aot-aarch64`）**：260.0s 自然打完结算通过，`OOSY=0`、584 包 0 丢包、`/api/done` 双端 HTTP 200。
  - **同大厅连续 2 局复用**：两局分别 68.0s / 64.0s 结算通过，修复了 `mock_lobby_harness.py` 跨局残留 UDP 端口映射 bug，全程 `/workspace/HTRA2Game` 前后快照零变化。
- **桥接客户端与服务端生产级加固**：
  - `ra2_bridge_client.c`：增加 connect/poll/done 超时、`Content-Length` 截断检测、`Transfer-Encoding: chunked` 解码、IPv6（`::1`/`[::1]`）支持、3 文件完整性校验、`job_id` 合法性校验、Base64 `cmd` 解码（兼容旧明文）。
  - `docker/http_bridge.py` & `entrypoint.sh` & `fwd_proxy.py`：严格 JSON/body 校验、日志与错误凭据脱敏、iPad 局域网/隧道接入支持。
  - 回归套件 `sh ra2-ipad/tools/test_bridge_all.sh` 全绿（含 6 项 `/api/done` + client/mock + 边界测试 + 11 项部署与 `cmd` 编码测试）。

### 1.3 HAL、iPadOS 宿主与云端 macOS CI（`ra2-ipad/ipad/`、`.github/workflows/ios-build.yml`）
- **云端无 Mac 编译打通**：`.github/workflows/ios-build.yml` 支持 `mode=stub` / `mode=full` 与可选 runner（`macos-15-intel`、`macos-14`、`macos-15`、`macos-latest`），强制 `ARCHS=arm64 ONLY_ACTIVE_ARCH=NO`，`build_xcframework.sh` 改用 `otool -l` 兼容 Xcode 16+。
  - 首次全绿构建：[Run #52440112541](https://github.com/ntdll1/ra2cloud/actions/runs/52440112541)（`macos-15-intel`，Xcode 16.4 / iPhoneOS 18.5 SDK，`mode=stub`），成功产出 `RA2iPad-unsigned-stub`（`RA2AOT.xcframework` + iOS Simulator arm64 + iPadOS Device arm64 `.ipa`）。
  - **TrollStore 4 GB 权限内嵌（`7fcd8f1`）**：打包 `.ipa` 前执行无证书 `codesign --force --sign - --entitlements ra2-ipad/ipad/app/RA2iPad.entitlements`（并用 `codesign -d --entitlements :-` 校验），确保 TrollStore 安装时自动继承 `com.apple.developer.kernel.extended-virtual-addressing`，同时不影响 Sideloadly / AltStore / Xcode 重签。
  - **游戏二进制缓存与代理回退（`25adcb9`、`874c46c`）**：`ios-build.yml` 支持环境变量 `RA2_GAME_CACHE_URL`（按 `inputs.game_cache_url` → `vars.RA2_GAME_CACHE_URL` → `secrets.RA2_GAME_CACHE_URL` 依次读取，缓存仅含 `gamemd-spawn.exe` + `HTEsport.dll` 的 2.9 MB 压缩包，支持直链及 `tmpfiles.org`）；命中缓存秒进云端 `bake + lift`，未命中自动回退原始下载（并接入 `docker/find_free_cn_proxy.py` 自动代理发现），job 超时调至 `180` 分钟。建议在仓库 **Settings → Secrets and variables → Actions → Variables** 配置长期 `RA2_GAME_CACHE_URL` 直链。
- **Swift 宿主与真机生命周期加固**：
  - 补齐 `RA2iPad.entitlements`（`com.apple.developer.kernel.extended-virtual-addressing`）与 `Info.plist` 权限键。
  - 修复 `RA2BridgeSession.reportDone` 对 `-2`（无 `stats.dmp` 但已 HTTP 200 上报）的处理与 `-1` 瞬断 3 次退避重试；修复 `launchMatch` 拒单与 `stopAll()` 期间对局遗漏 `/api/done`。
  - 修复切后台继续提交 Metal command buffer 崩溃、音频会话中断/拔耳机永久静音、横竖屏/Stage Manager 视口与触控坐标同步、硬件按键 `pressesCancelled` 卡键及 `applicationWillTerminate` 清理。
  - 新增设置页 Host 合法性校验与明文 HTTP 提示。

---

## 2. 核心文档索引

| 文档 | 内容 |
|---|---|
| [docs/ARCHITECTURE.md](ARCHITECTURE.md) | 大厅/对战端解耦架构、单端口 HTTP 桥接与 `[Tunnel]` 协议 |
| [docs/PROGRESS_ra2.md](PROGRESS_ra2.md) | 联机、跨架构结算与桥接回归详细记录 |
| [docs/ra2-aot.md](ra2-aot.md) | AOT 运行时、多局 teardown、结算修复与基本块去重数据 |
| [docs/ra2-hal.md](ra2-hal.md) | HAL、iPadOS 宿主架构及第 8 节真机侧载/资产拷贝指南 |
| [docs/IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md) | 真机 iPad 通过局域网/隧道接入云端大厅的部署检查清单 |
| [docs/env-setup.md](env-setup.md) | Linux 共享构建/测试环境搭建步骤 |

---

## 3. 本机共享环境与产物路径（均在 Git 之外，切勿提交游戏资产）

- 仓库主目录：`/workspace/ra2cloud`（`main`）；子 worktree：`/workspace/wt/{net,aot,ios}`（对应 `wip/{net,aot,ios}`，均已合入 `main`）。
- 官方游戏目录（只读基线，不要污染）：`/workspace/HTRA2Game`（`gamemd-spawn.exe` MD5 `4ba642ae693d31be6055ab599c9efd43`）。
- 下载缓存与 Wine prefix 模板：`/workspace/ra2-dl`。
- 构建输出：
  - `/workspace/ra2-build/softfloat-3e`（已软链到 `ra2-ipad/third_party/softfloat-3e`）
  - `/workspace/ra2-build/baked`（`gamemd_baked.bin`、`htesport_baked.bin`、`manifest.json`）
  - `/workspace/ra2-build/lifted`（已切正为 64 分片去重版；旧 80 分片基线保留在 `lifted.bak`）
  - `/workspace/ra2-build/bin/{x86_64,aarch64}/ra2_aot_runner`（已切正为去重瘦身版：33.6 MB / 36.3 MB）
- 常用本机一键校验：
  - `make -C ra2-ipad/ipad test`（HAL 7 项单测 + `ra2_bridge_client.c` 编译）
  - `make -C ra2-ipad/runtime lib-test lib-test-aarch64`（双架构 AOT 库入口 + 多局 teardown）
  - `sh ra2-ipad/tools/test_bridge_all.sh`（全部桥接/边界/部署回归）

---

## 4. 留给下一团队的后续事项（按优先级）

1. **下载并真机侧载完整版 `RA2iPad-unsigned-full.ipa`**：
   - 在 GitHub Actions `iOS Build`（`.github/workflows/ios-build.yml`）获取 `mode=full`（`runner=macos-15-intel`）产出的 `.ipa`，按 `docs/ra2-hal.md` 第 8 节重签侧载到真机 iPad，并拷贝游戏资产与 baked 文件到 `Documents/RA2/`。
   - 实测真机：4 GB 虚拟地址空间申请、Metal 渲染帧率与旋屏/Stage Manager 视口、音频延迟与中断恢复、触控/键鼠操作，以及按 `docs/IPAD_LAN_CHECKLIST.md` 连真实云端大厅完成真机对战结算。
2. **AOT 热路径性能优化（严格保持双架构 0-OOS）**：
   - 对 15–30s 真实战场做热点剖析（间接跳转 dispatch 哈希、`ra2_tail_jmp`、x87/softfloat、DDraw/Surface blit），逐项优化并每次跑双架构遭遇战 + Wine 对 AOT 0-OOS 结算回归。
3. **安全与运维收尾**：
   - 交接完成后及时在 GitHub 撤销/轮换本次开发使用的临时 PAT。
   - 线上部署 iPad 接入云端大厅时，建议在 `http_bridge.py` 前置 HTTPS / WireGuard / Tailscale 隧道（C 端当前为明文 HTTP）。
