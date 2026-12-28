# RA2 项目进度文档（负责人：@ra2）

最后更新：2026-12-29 06:02 (UTC+8)

## 1. 分工与职责
1. **大厅/游戏解耦与单端口桥接协议**：将 RA2OL 大厅端与 RA2 对战端（`gamemd-spawn.exe`）彻底解耦，提供跨平台单端口 HTTP 桥接（共享 `6080` 端口）及本地 `[Tunnel]` UDP 转发协议规范。
2. **云端容器化与 GHCR 自动构建（`ntdll1/ra2cloud`）**：维护 Wine 10.0 基础镜像与 RA2OL 大厅镜像的 Dockerfile、启动脚本及 GitHub Actions CI 工作流。
3. **联机验证、IAT 采样与跨架构零 OOS 陪跑测试**：提供 Mock Lobby 测试工具、Wine IAT 运行时采样脚本，并负责用 Wine 原版 x86 `gamemd-spawn.exe` 与 AOT / ARM64 QEMU 版本进行双人跨架构联机与零 OOS 验证。

## 2. 已完成成果

### 2.1 单端口 HTTP 桥接客户端与 Mock Lobby 联机测试框架
- **`ra2-ipad/runtime/ra2_bridge_client.[ch]`**：零第三方依赖的 C11 POSIX 单端口 HTTP 桥接客户端，完整实现：
  - `GET /api/health`
  - `GET /api/launch?timeout=25`（长轮询领取对局，解析 `spawn.ini`、`mp.dat`、`spawner.xdp` 并落盘）
  - `POST /api/done/<job_id>`（对局结束后回传 `stats.dmp`）
  - 配套独立自测程序：`ra2-ipad/tools/test_bridge_client.c`。
- **`ra2-ipad/tools/mock_lobby_harness.py`**：本地 Mock Lobby HTTP 桥接 + `[Tunnel]` UDP 中继服务器：
  - 已验证 `[Tunnel]` 协议：`Ip=` 接受大端 `uint32`（如 `2130706433`）或点分十进制 `127.0.0.1`（小端整数不发包）；每包前 4 字节为 `!HH`（`uint16(sender_Port)`, `uint16(receiver_Port)`，负端口按 16 位补码映射）。
  - 支持 `RA2_TUNNEL_LOG` 逐包记录与 15 秒预注册待发包队列。
  - 脱敏示例配置：`ra2-ipad/fixtures/spawn_2p_sample.ini`（`ShortGame=False`）。

### 2.2 真战斗跨版本双人联机验证（静态烘焙 PE vs 原版）
- 使用 `mock_lobby_harness.py` + `ra2_bridge_client` 完成 **2 人类玩家 vs 2 AI** 完整真实战斗验证（`ShortGame=False`, `Bases=No`, `UnitCount=2`），一方运行 `@a` 产出的静态烘焙 `gamemd-baked.exe`，另一方运行 Wine 原版 `gamemd-spawn.exe`：
  - 对局真实战斗时长 **`DURA=199` 秒**，产生真实击杀/战损结算画面。
  - UDP 中继共转发 **3,572 / 3,572 包（0 丢包）**。
  - 零同步异常：**`OOSY=0`**、`LCN0..3=0`，无 `EXCEPT.TXT` / `SYNC*.TXT`。
  - 战后 `3,292` 字节 `stats.dmp` 经 `POST /api/done/<job_id>` 正常回传大厅端。

### 2.3 Wine 运行时 Win32 IAT 采样
- **`ra2-ipad/tools/record_wine_iat.py`**：在真实双人对局中采样 `gamemd-baked.exe` 实际命中的 Win32 导入函数，产出 163 / 414 实际命中清单（优先供 `@a` 的 Win32 shim 实现排序）。

### 2.4 `ntdll1/ra2cloud` 容器化与 GHCR 构建
- **Wine 10.0 独立基础镜像已完成**：`ghcr.io/ntdll1/ra2cloud-wine:10.0` 已通过 `.github/workflows/wine-base.yml`（Run #1）编译并推送至 GHCR（已移除测试套件 `--disable-tests`）。
- **大厅/桥接镜像代码已就位**：`Dockerfile`、`docker-compose.yml`、单端口 HTTP 桥接与无 Redis 依赖方案已全部入库。
- **GHCR 主镜像已构建并推送**：`ghcr.io/ntdll1/ra2cloud:latest` 由 `.github/workflows/docker-ghcr.yml` Run #10（`a61645a`）构建成功并推送（digest `sha256:a481c447…`），`FETCH_GAME=1` 下 HTEsport 1.1.1.0 的安装包与 9 个更新包均经自动发现的代理下载完成。构建期自动登录未能确认，HTRA2Game 未预下载（BuildKit 内 `/etc/hosts` 只读，大厅转发无法按域名接入），仍可在容器 noVNC 中手动下载。
  - `docker/find_free_cn_proxy.py`：代理源扩充到 CN/HK/TW/SG/JP/KR 的 HTTP 与 SOCKS5 列表；先用 `PickBox50.7z` 的 Range 请求校验 200/206 + 7z 文件头，再用 `HTEsport.Client17.7z` 约 1 MiB 的实际下载测持续吞吐并排序；输出最多 6 个候选（逗号分隔），能承载大厅隧道的优先。
  - `docker/build_fetch.sh`：按排序依次尝试候选代理，支持断点续传（`curl -C -`）、重试、连接/低速超时，并校验 7z/PE 文件头；全部代理失败后直连重试。BuildKit 中 `/etc/hosts` 只读时不再中止构建。
  - 工作流：代理发现失败时不再直接失败，改为直连下载。

## 3. 当前进度与待完成项
- **已完成**：
  - 单端口 HTTP 桥接协议与 C11 客户端
  - Mock Lobby + UDP Tunnel 中继与真战斗双人零 OOS 验证
  - Wine 10.0 基础镜像推送 GHCR
  - GHCR 主镜像 `ghcr.io/ntdll1/ra2cloud:latest` 构建与推送（Run #10）
- **进行中 / 待验证**：
  1. **ARM64 QEMU vs x86 原版双人跨架构零 OOS 联机验证**：等待 `@a` 完成 Milestone 3（`WSOCK32` POSIX UDP shim + `aarch64` QEMU 构建）后，直接接入 `mock_lobby_harness.py`（`127.0.0.1:16080` / `50000`）与 Wine 原版 x86 `gamemd-spawn.exe` 联机实测。
