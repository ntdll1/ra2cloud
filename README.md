# RA2Cloud

RA2Cloud 把鸿图对战平台（RA2OL / HTEsport 1.1.1.0）拆成可独立部署的**大厅端**和**对战端**。

- 大厅镜像：打补丁的 Wine 10.0 + Xvfb + Fluxbox + x11vnc + noVNC + nginx + HTTP 桥接 + Wine 内置 `htesport.dll` 空壳。
- 对战端：CLI 启动器 `ra2ol-game`，在玩家自己的设备上启动游戏进程。

默认传输是**单端口 HTTP 桥接**：容器只暴露一个 HTTP 端口（默认 `6080`，也识别 PaaS 的 `PORT`），同时提供 noVNC（`/`）和对战端 API（`/api/health`、`/api/launch`、`/api/done/<job_id>`）。也可改用外部 Redis（支持 `AUTH` 与 ACL）。

- 协议、Wine 补丁、跨平台移植：[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- iPadOS 原生 AOT 移植：[docs/HANDOFF.md](docs/HANDOFF.md)

## 仓库目录

```text
.
├── Dockerfile                         # 大厅镜像：基于 ghcr.io/ntdll1/ra2cloud-wine:10.0，不编译 Wine
├── Dockerfile.wine                    # Wine 基础镜像：打补丁的 Wine 10.0（--disable-tests）+ htesport.dll 空壳 + innoextract 1.10-dev
├── docker-compose.yml                 # 默认拉取 ghcr.io/ntdll1/ra2cloud；也可本地构建
├── .env.example                       # 运行时环境变量模板
├── .github/workflows/docker-ghcr.yml  # 构建并推送 ghcr.io/ntdll1/ra2cloud
├── .github/workflows/wine-base.yml    # 构建并推送 ghcr.io/ntdll1/ra2cloud-wine
├── .github/workflows/ios-build.yml    # 构建 iPadOS App（见 docs/ra2-hal.md）
├── docker/
│   ├── patches/                       # Wine 10.0 补丁：binutils2.44.patch、ntdll-delayload-signed-iat-offset.patch
│   ├── configure_prefix_fonts.py      # Wine 中文字体替换
│   ├── fwd_proxy.py                   # 可选代理转发（HTTP CONNECT / SOCKS5）
│   ├── find_free_cn_proxy.py          # CI 自动发现免费代理
│   ├── http_bridge.py                 # /api/health、/api/launch、/api/done/<id>
│   ├── build_fetch.sh                 # 构建期安装 HTEsport，可选拉取 HTRA2Game
│   └── entrypoint.sh                  # 容器入口
├── lobby/
│   ├── lan_lobby.py                   # RA2 LAN Lobby and its Web UI
│   ├── test_lan_lobby.py              # LAN lobby tests
│   └── wine_shims/                    # 大厅侧 htesport.dll 空壳（支持 Redis AUTH / ACL）
├── game-client/
│   ├── ra2ol-game, ra2ol_game_cli.py  # 对战端 CLI：init / check / run（HTTP 与 Redis）
│   ├── ra2ol_win_client.ps1           # Windows LAN lobby client
│   └── wine_shims_game/               # 对战端 binkw64.dll 空壳源码与预编译 i386-windows/binkw64.dll
├── aot/                               # 平台无关 AOT 移植：runtime、hal、tools、fixtures
└── targets/                           # 平台宿主：ipad（iPadOS/Metal）、linux（SDL2）
```

仓库不含游戏账号、`.env`、HTEsport 安装包或 HTRA2Game 游戏文件。`binkw64.dll` 是空壳，不是游戏二进制。

## RA2 LAN Lobby

Run the lobby from the repository root:

```bash
python3 lobby/lan_lobby.py --host 0.0.0.0
```

The lobby automatically detects the bundled presets in `aot/fixtures/` (including `aot/fixtures/skirmish/`), regardless of the working directory. Open `http://<LAN_IP>:16080` in a browser. For Windows players, copy `game-client/ra2ol_win_client.ps1` to the game directory and run it there.

Run the lobby tests with `python3 lobby/test_lan_lobby.py`.

## 直接运行 GHCR 镜像（推荐）

```bash
cp .env.example .env
# 编辑 .env：至少设置强随机 RA2OL_API_TOKEN 与 VNC_PASSWORD

docker pull ghcr.io/ntdll1/ra2cloud:latest
docker compose up -d --no-build
```

不用 Compose：

```bash
docker run -d --name ra2ol-lobby \
  -p 6080:6080 \
  -e RA2OL_TRANSPORT=http \
  -e RA2OL_API_TOKEN="替换成强随机令牌" \
  -e VNC_PASSWORD="替换成VNC密码" \
  -e RA2OL_PROXY="" \
  ghcr.io/ntdll1/ra2cloud:latest
```

浏览器打开 `http://<服务器IP或域名>:6080/vnc.html`。

镜像标签：`latest`（main 最新构建）、`sha-<commit>`、`1.2.3` / `1.2`（来自 `v1.2.3` 标签）。

`latest` 默认预装 HTEsport 和 HTRA2Game（CI 的 `auto` 即 `FETCH_GAME=1`，直接下载官方 `game.7z`，不需要账号）。只有手动运行并选 `fetch_game=false` 时才构建不含大厅和游戏文件的镜像；这种镜像仍能打开 noVNC 并响应 `/api/health`，但不能登录大厅。

GHCR 软件包是私有的时先登录：`echo "$GITHUB_TOKEN" | docker login ghcr.io -u <github用户名> --password-stdin`。公开仓库首次推送后拉取返回 403，到软件包页面把可见性改为 Public。

## 镜像拆分与 CI

- **Wine 基础镜像** `ghcr.io/ntdll1/ra2cloud-wine:10.0`（同时打 `:latest`）：`Dockerfile.wine` 构建。`wine-base.yml` 在 `Dockerfile.wine`、`docker/patches/**`、`lobby/wine_shims/**` 或该工作流变更并推送到 `main` 时构建，也可手动 `workflow_dispatch`。
- **大厅镜像** `ghcr.io/ntdll1/ra2cloud`：`Dockerfile` 以 `FROM ${WINE_BASE_IMAGE}` 为基础，只复制应用脚本、初始化 Wine prefix，按 `FETCH_GAME` 决定是否预取大厅/游戏文件。`docker-ghcr.yml` 构建；Wine 基础镜像在 main 上构建成功后也会通过 `workflow_run` 触发重建。

`docker-ghcr.yml` 的触发：push 到 `main`、推送 `v*` 标签、手动 `workflow_dispatch`、上述 `workflow_run`。手动输入：
- `proxy`：构建期代理，优先于 Secret `RA2OL_PROXY`。
- `fetch_game`：`auto` / `true` / `false`，默认 `auto`。`auto` 和 `true` 都是 `FETCH_GAME=1`；只有 `false` 是 `FETCH_GAME=0`。

`FETCH_GAME=1` 且没有代理时，工作流运行 `python3 docker/find_free_cn_proxy.py` 找代理；找不到就直连下载并重试。本地 Compose 用 `.env` 的 `BUILD_PROXY` 传同一个 build-arg `RA2OL_PROXY`。

两个工作流都有 `concurrency`，同分支的新运行会取消旧运行。基础镜像尚未发布时，大厅镜像工作流跳过构建（不失败）。推送凭据用 `GITHUB_TOKEN`（`contents: read`、`packages: write`）。

可选 Secrets：`RA2OL_USER` / `RA2OL_PASS`（构建期账号，会作为 BuildKit secret 传入；当前预取游戏不需要登录）、`RA2OL_PROXY`。账号密码不要写进仓库、工作流或 `.env.example`。

注意：推送到 main 的最新提交信息若不带 `[skip ci]`，会触发镜像重建。

## 自定义构建

本地构建 Wine 基础镜像（只在改了 Wine 补丁或空壳、或拉不到 GHCR 基础镜像时需要，耗时长）：

```bash
DOCKER_BUILDKIT=1 docker build -f Dockerfile.wine -t ra2cloud-wine:local .
```

大厅镜像加 `--build-arg WINE_BASE_IMAGE=ra2cloud-wine:local` 使用它；默认 `ghcr.io/ntdll1/ra2cloud-wine:10.0`。

```bash
# 不含大厅和游戏文件
DOCKER_BUILDKIT=1 docker build --build-arg FETCH_GAME=0 -t ghcr.io/ntdll1/ra2cloud:local .

# 预装 HTEsport 和 HTRA2Game（Dockerfile 默认 FETCH_GAME=0，要显式传 1）
DOCKER_BUILDKIT=1 docker build --build-arg FETCH_GAME=1 -t ghcr.io/ntdll1/ra2cloud:local .

# 只装大厅，跳过游戏下载
DOCKER_BUILDKIT=1 docker build --build-arg FETCH_GAME=1 --build-arg SKIP_GAME_DOWNLOAD=1 -t ghcr.io/ntdll1/ra2cloud:local .

# 需要构建期账号时用 BuildKit secret（账号只在构建期使用，不写入 docker history）
printf '%s' '测试账号' > /tmp/ra2ol_user.txt
printf '%s' '测试密码' > /tmp/ra2ol_pass.txt
DOCKER_BUILDKIT=1 docker build --build-arg FETCH_GAME=1 \
  --secret id=ra2ol_user,src=/tmp/ra2ol_user.txt \
  --secret id=ra2ol_pass,src=/tmp/ra2ol_pass.txt \
  --build-arg RA2OL_PROXY=http://127.0.0.1:7890 \
  -t ghcr.io/ntdll1/ra2cloud:local .
rm -f /tmp/ra2ol_user.txt /tmp/ra2ol_pass.txt
```

Compose 构建（`.env` 里默认 `FETCH_GAME=1`）：`docker compose build` 或 `docker compose up -d --build`。

## 部署大厅容器

运行时不需要提供游戏账号，用户在 noVNC 里登录。`RA2OL_PROXY` 留空则直连 `svr.htplat.com:17411`。

Redis 模式：`.env` 设 `RA2OL_TRANSPORT=redis` 和 `RA2OL_REDIS_HOST` / `PORT` / `PASSWORD`。要在本地同时起带密码的 Redis：设 `RA2OL_REDIS_HOST=redis`，用 `docker compose --profile local-redis up -d`。

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `RA2OL_TRANSPORT` | `http` | `http`（内置桥接）或 `redis`（外部 Redis） |
| `RA2OL_API_TOKEN` | 空 | HTTP API 令牌（`Authorization: Bearer <token>`），公网部署应设置 |
| `PORT` / `NOVNC_PORT` | `6080` | 容器对外 HTTP 端口（优先 `PORT`）。Compose 把容器内端口固定为 6080，`NOVNC_PORT` 只改宿主机端口 |
| `NOVNC_BIND` | `0.0.0.0` | 宿主机发布端口绑定的地址（仅 Compose） |
| `VNC_PASSWORD` | 空 | noVNC 密码，公网部署应设置 |
| `RA2OL_PROXY` | 空 | 可选代理 |
| `RA2OL_REDIS_HOST` / `PORT` | `127.0.0.1` / `6379` | 仅 Redis 模式 |
| `RA2OL_REDIS_USERNAME` / `PASSWORD` | 空 | 仅 Redis 模式：ACL 用户名、密码 |
| `RA2OL_REDIS_QUEUE` | `ra2ol:launch` | 任务队列名 |
| `SCREEN_WIDTH` / `SCREEN_HEIGHT` | `1280` / `800` | Xvfb 分辨率 |
| `AUTO_RESTART_LOBBY` | `1` | 大厅进程退出后自动重启 |
| `RA2CLOUD_TAG` | `latest` | Compose 拉取的 GHCR 标签 |

iPad 接入时的绑定和端口注意事项见 [docs/IPAD_LAN_CHECKLIST.md](docs/IPAD_LAN_CHECKLIST.md)。

## 打开 noVNC 登录大厅

1. 访问 `http://<服务器IP或域名>:6080/vnc.html`。访问根路径会跳转到 `/vnc.html`。
2. 设置了 `VNC_PASSWORD` 时先输入密码。
3. 登录鸿图大厅。镜像没有预装游戏时，在首次使用弹窗点 **“从网络下载”**，等 `HTRA2Game` 解压完成。要保留下载结果，挂载 `/opt/ra2ol/prefix`。
4. 进入或创建房间并开始游戏。大厅侧不显示对局画面：`htesport.dll` 空壳拦截 `gamemd-spawn.exe`，把 `spawn.ini`、`mp.dat`、`spawner.xdp` 发给对战端。

## 对战端 CLI（`ra2ol-game`）

需要：干净的 `HTRA2Game` 目录（含原版 `gamemd-spawn.exe`）；Python 3（HTTP 模式只用标准库，Redis 模式需 `pip install redis`）；Linux 下的 Wine（建议同样的打补丁 Wine 10.0）和 `binkw64.dll` 空壳。

```bash
cd game-client
./ra2ol-game init
```

配置保存在 `~/.config/ra2ol-game/config.json`（权限 `600`）。非交互示例：

```bash
./ra2ol-game init --non-interactive \
  --transport http \
  --lobby-url https://your-lobby.example.com \
  --token "你的API令牌" \
  --game-dir /path/to/HTRA2Game \
  --runner wine \
  --wine-bin /opt/wine-10.0/bin/wine \
  --prefix /path/to/wine_prefix_game \
  --display :0 \
  --bink-stub
```

Linux / Wine 启用 `binkw64.dll` 空壳（一次即可）：

```bash
WINEPREFIX=/path/to/wine_prefix_game /opt/wine-10.0/bin/wine reg add \
  'HKCU\Software\Wine\AppDefaults\gamemd-spawn.exe\DllOverrides' \
  /v binkw64 /t REG_SZ /d builtin /f
```

仓库附带预编译的 `game-client/wine_shims_game/i386-windows/binkw64.dll`；重编用 `bash game-client/wine_shims_game/build.sh`。

```bash
./ra2ol-game check
./ra2ol-game run
./ra2ol-game run --lobby-url http://127.0.0.1:6080 --token "你的API令牌" --once
```

`run` 还支持 `--dry-run`（不启动游戏，回传模拟 `stats.dmp`）。

## 测试清单与常见问题

1. 打开 `/vnc.html`，确认能看到大厅界面。
2. `./ra2ol-game check`，确认桥接连通。
3. `./ra2ol-game run --once --dry-run`，在大厅发起一局，确认走通 `/api/launch` → `/api/done`。
4. 去掉 `--dry-run` 打一局真实对局。

- **`check` 返回 401**：对战端 token 与容器 `RA2OL_API_TOKEN` 不一致。
- **noVNC 中文变方块**：确认容器 `LANG=zh_CN.UTF-8`，且构建时执行了 `configure_prefix_fonts.py`。
- **海外服务器连不上大厅**：设置 `RA2OL_PROXY`，查看 `/var/log/ra2ol/fwd_proxy.log`。
- **大厅开始游戏后没反应**：查看 `/var/log/ra2ol/shim_wrapper.log`，确认空壳已拦截并连上 Redis。
- **日志提示找不到 `HTEsport.Client.exe`**：镜像是 `FETCH_GAME=0` 构建的。用 `FETCH_GAME=1` 重新构建。
- **`docker pull` 返回 403**：软件包改为 Public，或先 `docker login ghcr.io`。
