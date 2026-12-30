# RA2Cloud

RA2Cloud 将红警 2（RA2OL / HTEsport）的**大厅**与**对战端**分离：大厅分发开局文件，各玩家在自己的 iPad、Windows 或 Linux/Wine 设备上运行游戏。iPad 和 Linux 原生运行时通过 [`aot/`](aot/) 中的 AOT 转译执行游戏。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `aot/hal/` | 平台无关 HAL：视频、音频、输入、时钟 |
| `aot/runtime/` | AOT 运行时：加载器、Win32/COM 兼容层、对话框、HTTP 桥接客户端 |
| `aot/tools/` | 烘焙、lift、联机与单人测试、资源打包工具 |
| `aot/fixtures/` | 单人遭遇战、双人对局和测试场景 |
| `aot/third_party/` | 本地 SoftFloat 依赖（不入库） |
| `targets/linux/` | Linux SDL2 宿主 |
| `targets/ipad/` | iPadOS 宿主（Swift / Metal / CoreAudio）及打包脚本 |
| `lobby/` | `lan_lobby.py`：8 槽位局域网大厅；`test_lan_lobby.py`：大厅测试；`wine_shims/`：Docker 大厅的 `htesport.dll` 空壳 |
| `game-client/` | `ra2ol_game_cli.py` 和入口 `ra2ol-game`：Linux/Wine 客户端；`ra2ol_win_client.ps1`：Windows 客户端；`wine_shims_game/`：Wine 用 `binkw64.dll` 空壳 |
| `docker/`、`Dockerfile*`、`docker-compose.yml` | 原鸿图对战平台的 Docker 大厅 |
| `docs/` | 技术文档 |
| `.github/workflows/` | iOS 与 Docker 镜像构建 |

仓库不含游戏账号、`.env`、HTEsport 安装包或 HTRA2Game 游戏文件。`game-client/wine_shims_game/i386-windows/binkw64.dll` 是仓库自带的 Wine 空壳，不是游戏二进制。

## 快速上手：8 槽位局域网大厅

大厅只需 Python 3 标准库。将所有设备连到同一局域网，在仓库根目录启动：

```bash
python3 lobby/lan_lobby.py --host 0.0.0.0
```

浏览器打开 `http://<LAN_IP>:16080`。不加 `--host` 时默认只监听 `127.0.0.1`。可用 `--token <token>` 启用令牌；大厅仅供可信局域网使用，不要暴露到公网。

大厅默认读取 `aot/fixtures/` 中的预设（含 `aot/fixtures/skirmish/`）。需要额外地图或缺少 `mp.dat` / `spawner.xdp` 时，加 `--game-dir /path/to/maps`，地图文件的准备方式见 [skirmish README](aot/fixtures/skirmish/README.md)。

### 连接客户端

**iPad**：安装 `full` 版本的 App，并按 [ra2-hal.md](docs/ra2-hal.md#真机侧载) 导入游戏资源。点左侧 HUD 的 **Bridge**，**Host** 填大厅主机的局域网 IP（不带 `http://` 或端口），**Port** 填 `16080`，如有令牌则填入 **Token**，然后保存。App 只能连接明文 HTTP，并需要 iPadOS 的本地网络访问权限。

**Windows**：将 `game-client/ra2ol_win_client.ps1` 复制到含 `gamemd-spawn.exe` 的 HTRA2Game 目录，在该目录运行：

```powershell
powershell -ExecutionPolicy Bypass -File .\ra2ol_win_client.ps1 -Server http://<LAN_IP>:16080
```

脚本不在游戏目录时用 `-GameDir C:\HTRA2Game` 指定目录；大厅启用令牌时加 `-Token <token>`。可选参数还有 `-Name`、`-Target`、`-Once`。

**Linux / Wine**：预先按 [Wine 空壳设置](docs/env-setup.md#对战端-cli-ra2ol-game) 配置 Wine，然后运行：

```bash
python3 game-client/ra2ol_game_cli.py init --non-interactive \
  --transport http --lobby-url http://<LAN_IP>:16080 \
  --game-dir /path/to/HTRA2Game --runner wine --bink-stub
python3 game-client/ra2ol_game_cli.py check
python3 game-client/ra2ol_game_cli.py run
```

### 开始对局

客户端连上后会自动加入房间。房间共 8 个槽位，可设为玩家或 AI；初始时槽位 1–7 为空，槽位 8 为简单难度 AI。在网页上设置阵营、地图和规则，点击 **Start Match**。对局结束后，各客户端向大厅回传 `stats.dmp`。

网络模式默认 **LAN Direct**：玩家之间通过 UDP 端口（从 `28581` 起）直连，请在各设备防火墙中放行。也可以在 **UDP Tunnel Relay** 中切换为大厅中继，默认 UDP 端口 `50000`。

## 本地构建与测试

环境与完整 AOT 构建见 [env-setup.md](docs/env-setup.md)。以下命令从仓库根目录运行：

```bash
# HAL 与 Linux 宿主：x86_64 和 aarch64（需要交叉编译器与 qemu）
make -C aot/hal test
make -C aot/hal cross-test
make -C targets/linux test
make -C targets/linux cross-test

# AOT 运行时（lib-test 使用 stub，不需要游戏文件）
make -C aot/runtime ctx-test
make -C aot/runtime ctx-test-aarch64
make -C aot/runtime lib-test
make -C aot/runtime lib-test-aarch64

# 桥接回归（包含局域网大厅测试）
sh aot/tools/test_bridge_all.sh

# 只跑局域网大厅测试
python3 lobby/test_lan_lobby.py
```

对局回归使用 `bash aot/tools/regress.sh`，见 [PROGRESS_ra2.md](docs/PROGRESS_ra2.md)。Mac 上用 `targets/ipad/scripts/build_xcframework.sh` 构建 XCFramework，再在 `targets/ipad/app` 运行 `xcodegen generate`。

## GitHub Actions：iOS 构建

[`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml)：推送到 `main` 且改动涉及 `aot/**`、`targets/ipad/**` 或该工作流时，自动运行 `full` 构建。

```bash
# Quick compile check: XCFramework, Swift, Metal; cannot start a game (default mode)
gh workflow run ios-build.yml --ref <branch> -f mode=stub -f runner=macos-15-intel

# Full build: fetch game files, bake, lift, and package a playable app
gh workflow run ios-build.yml --ref <branch> -f mode=full -f runner=macos-15-intel
```

成功后下载 artifact `RA2iPad-unsigned-stub` 或 `RA2iPad-unsigned-full`（保留 14 天）。其他输入和侧载步骤见 [ra2-hal.md](docs/ra2-hal.md#ios-ci)。

## Docker 大厅（原鸿图平台）

Docker 大厅在打补丁的 Wine 10.0 中运行 HTEsport 1.1.1.0，通过 noVNC 提供界面。默认只暴露 HTTP 端口 `6080`（也识别 PaaS 的 `PORT`），同时提供 noVNC 和对战端 API；也可使用外部 Redis。

```bash
cp .env.example .env
# Edit .env and set strong random values for RA2OL_API_TOKEN and VNC_PASSWORD.
docker pull ghcr.io/ntdll1/ra2cloud:latest
docker compose up -d --no-build
```

打开 `http://<服务器IP或域名>:6080/vnc.html` 登录大厅。客户端 `game-client/ra2ol_game_cli.py` 的 `--lobby-url` 指向 `http://<服务器IP或域名>:6080`。

- 镜像版本、构建与部署：[env-setup.md 的 Docker 部分](docs/env-setup.md#直接运行-ghcr-镜像推荐)。
- [`docker-ghcr.yml`](.github/workflows/docker-ghcr.yml)：手动运行或推送 `v*` 标签时构建大厅镜像。
- [`wine-base.yml`](.github/workflows/wine-base.yml)：手动运行，或 `main` 上 Wine 相关文件变更时构建 Wine 基础镜像。

## 文档

| 文档 | 内容 |
| --- | --- |
| [ARCHITECTURE.md](docs/ARCHITECTURE.md) | 总体架构、模块边界、HTTP 桥接与 Redis 协议、Wine 补丁 |
| [env-setup.md](docs/env-setup.md) | 开发环境、AOT 构建、局域网与 iPad 接入、Docker 大厅部署 |
| [ra2-aot.md](docs/ra2-aot.md) | 烘焙、lift、AOT 运行时、渲染优化与已知问题 |
| [ra2-hal.md](docs/ra2-hal.md) | HAL、Linux 与 iPadOS 宿主、iOS CI、侧载与日志 |
| [ra2-dialogs.md](docs/ra2-dialogs.md) | 游戏内菜单、设置页和结算页对话框 |
| [PROGRESS_ra2.md](docs/PROGRESS_ra2.md) | 项目进展、联机测试、0-OOS 回归与验收标准 |
