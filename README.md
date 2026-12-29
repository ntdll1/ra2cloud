# RA2Cloud

RA2Cloud 把鸿图对战平台（RA2OL / HTEsport 1.1.1.0）拆成可独立部署的**大厅端**和**对战端**。

大厅镜像集成了打补丁的 **Wine 10.0 + Xvfb + Fluxbox + x11vnc + noVNC + nginx + HTTP 桥接 + Wine 内置 `htesport.dll` 空壳**。对战端提供 CLI 启动器 `ra2ol-game`，在玩家自己的设备上启动真正的游戏进程。

默认传输模式是**单端口 HTTP 桥接**：容器只暴露一个 HTTP 端口（默认 `6080`，也识别 PaaS 的 `PORT`），同时提供 noVNC 画面（`/`）和对战端 API（`/api/health`、`/api/launch`、`/api/done/<job_id>`）。也可以改用外部 Redis（支持 `AUTH` 与 ACL）。

更完整的协议、Wine 补丁和跨平台移植说明见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

iPadOS 原生 AOT 移植的当前里程碑、CI 构建与团队交接入口见 [docs/HANDOFF.md](docs/HANDOFF.md)。

---

## 仓库目录

```text
.
├── Dockerfile                         # 大厅应用镜像：基于 ghcr.io/ntdll1/ra2cloud-wine:10.0，不再编译 Wine
├── Dockerfile.wine                    # Wine 基础镜像：编译打补丁 Wine 10.0（--disable-tests）+ htesport.dll + innoextract 1.10-dev
├── docker-compose.yml                 # 默认拉取 ghcr.io/ntdll1/ra2cloud；也可本地构建
├── .env.example                       # 运行时环境变量模板
├── .github/workflows/docker-ghcr.yml  # 构建并推送大厅镜像 ghcr.io/ntdll1/ra2cloud
├── .github/workflows/wine-base.yml    # 构建并推送 Wine 基础镜像 ghcr.io/ntdll1/ra2cloud-wine
├── docs/
│   └── ARCHITECTURE.md                # 大厅 / 对战端解耦架构与 HTTP 协议
├── docker/
│   ├── patches/                       # Wine 10.0 必需补丁
│   │   ├── binutils2.44.patch
│   │   └── ntdll-delayload-signed-iat-offset.patch
│   ├── configure_prefix_fonts.py      # Wine 中文字体替换
│   ├── fwd_proxy.py                   # 可选代理转发（HTTP CONNECT / SOCKS5）
│   ├── find_free_cn_proxy.py          # GitHub Actions 自动发现免费中国大陆 HTTP 代理
│   ├── http_bridge.py                 # /api/health、/api/launch、/api/done/<id>
│   ├── build_fetch.sh                 # 构建期安装 HTEsport，可选拉取 HTRA2Game
│   └── entrypoint.sh                  # 容器入口
├── lobby/wine_shims/
│   ├── htesport_shim.c                # 大厅侧 Wine 内置空壳（支持 Redis AUTH / ACL）
│   ├── htesport.spec
│   └── build.sh
└── game-client/
    ├── ra2ol-game                     # 对战端 CLI 入口
    ├── ra2ol_game_cli.py              # init / check / run（HTTP 与 Redis）
    └── wine_shims_game/
        ├── binkw64_shim.c             # 对战端 binkw64.dll 空壳源码
        ├── binkw64.spec
        ├── build.sh
        └── i386-windows/binkw64.dll   # 预编译的 32 位 Wine builtin 空壳
```

仓库**不包含**游戏账号、`.env`、HTEsport 安装包或 HTRA2Game 游戏文件。`binkw64.dll` 是空壳，不是游戏二进制。

---

## 直接运行 GHCR 镜像（推荐）

无需本地编译 Wine。先复制环境变量模板，再拉取并启动：

```bash
cp .env.example .env
# 编辑 .env：至少设置强随机 RA2OL_API_TOKEN 与 VNC_PASSWORD

docker pull ghcr.io/ntdll1/ra2cloud:latest
docker compose up -d --no-build
```

也可以不用 Compose：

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

> **关于 `latest` 里有没有大厅/游戏文件**  
> GitHub Actions 在尚未配置 `RA2OL_USER` / `RA2OL_PASS` 时，会以 `FETCH_GAME=0` 构建基础镜像：包含 Wine 10.0、noVNC、nginx、HTTP 桥接和 `htesport.dll` 空壳，但**不会**预装 HTEsport 客户端和 HTRA2Game。此时容器仍会启动，noVNC 与 `/api/health` 可用；要真正登录大厅，需要维护者补上 Secrets 后重新构建，或按下一节在本地用 `FETCH_GAME=1` 自定义构建。  
> 配置 Secrets 并成功预取后，`latest` 会带上大厅客户端；若构建期仍未下完 HTRA2Game，可在 noVNC 里登录后手动点一次“从网络下载”。

查看已发布标签：

```bash
# latest：main 分支最新构建
# sha-<commit>：对应某次提交
# 1.2.3 / 1.2：来自 v1.2.3 这类版本标签
docker pull ghcr.io/ntdll1/ra2cloud:latest
```

若 GHCR 软件包是私有的，先登录：

```bash
echo "$GITHUB_TOKEN" | docker login ghcr.io -u <github用户名> --password-stdin
```

公开仓库首次成功推送后，如拉取返回 403，请到 GitHub 该软件包页面把可见性改为 Public。

---

## 镜像拆分：Wine 基础镜像 + 大厅镜像

为避免每次构建都重新编译 Wine，镜像拆成两层：

- **Wine 基础镜像** `ghcr.io/ntdll1/ra2cloud-wine:10.0`（同时打 `:latest`）：由 `Dockerfile.wine` 构建，包含打补丁的 Wine 10.0（64 位与 32 位 `./configure` 均加了 `--disable-tests`，跳过单元测试编译）、`htesport.dll` 空壳、`innoextract` 1.10-dev，以及 Debian trixie 运行时依赖、`zh_CN.UTF-8` 与中文字体。由 `.github/workflows/wine-base.yml` 在 `Dockerfile.wine`、`docker/patches/**`、`lobby/wine_shims/**` 或该工作流本身变更并推送到 `main` 时构建，也可手动 `workflow_dispatch`。
- **大厅镜像** `ghcr.io/ntdll1/ra2cloud:latest`：由 `Dockerfile` 以 `FROM ${WINE_BASE_IMAGE}` 基于上述基础镜像构建，只复制应用脚本、初始化 Wine prefix，并按 `FETCH_GAME` 决定是否预取大厅/游戏文件，**不再编译 Wine 或 innoextract**。由 `.github/workflows/docker-ghcr.yml` 构建；Wine 基础镜像构建成功后也会通过 `workflow_run` 自动重新构建大厅镜像。

两个工作流都配置了 `concurrency`，同一分支上的新运行会自动取消旧的运行。若大厅镜像工作流运行时基础镜像尚未发布，会跳过构建（不会失败），等基础镜像发布后再自动构建。

---

## 自定义构建

本地构建适合需要改 Wine 补丁、预装大厅文件，或 CI 尚未发布完整镜像的情况。默认直接使用 GHCR 上已发布的 Wine 基础镜像，无需本地编译 Wine。

### 可选：本地构建 Wine 基础镜像

只有修改了 Wine 补丁或 `htesport.dll` 空壳，或无法拉取 GHCR 基础镜像时才需要。编译 Wine 10.0 需要较长时间。

```bash
DOCKER_BUILDKIT=1 docker build -f Dockerfile.wine -t ra2cloud-wine:local .
```

然后在下面的 `docker build` 命令中加上 `--build-arg WINE_BASE_IMAGE=ra2cloud-wine:local`，让大厅镜像基于本地基础镜像构建。不指定时默认 `WINE_BASE_IMAGE=ghcr.io/ntdll1/ra2cloud-wine:10.0`。

### 只构建基础镜像（与未配置 Secrets 时的 CI 相同）

```bash
DOCKER_BUILDKIT=1 docker build \
  --build-arg FETCH_GAME=0 \
  -t ghcr.io/ntdll1/ra2cloud:local .
```

### 预装 HTEsport，并用 BuildKit Secret 传入测试账号

账号只在构建期使用，不会写入 `docker history`。脚本结束前会清空 prefix 里的登录痕迹。

```bash
printf '%s' '你的测试账号' > /tmp/ra2ol_user.txt
printf '%s' '你的测试密码' > /tmp/ra2ol_pass.txt

# 带代理（http://[u:p@]h:p 或 socks5://[u:p@]h:p）
DOCKER_BUILDKIT=1 docker build \
  --build-arg FETCH_GAME=1 \
  --secret id=ra2ol_user,src=/tmp/ra2ol_user.txt \
  --secret id=ra2ol_pass,src=/tmp/ra2ol_pass.txt \
  --build-arg RA2OL_PROXY=http://127.0.0.1:7890 \
  -t ghcr.io/ntdll1/ra2cloud:local .

# 不使用代理
DOCKER_BUILDKIT=1 docker build \
  --build-arg FETCH_GAME=1 \
  --secret id=ra2ol_user,src=/tmp/ra2ol_user.txt \
  --secret id=ra2ol_pass,src=/tmp/ra2ol_pass.txt \
  -t ghcr.io/ntdll1/ra2cloud:local .

rm -f /tmp/ra2ol_user.txt /tmp/ra2ol_pass.txt
```

只安装大厅、跳过构建期游戏下载：

```bash
DOCKER_BUILDKIT=1 docker build \
  --build-arg FETCH_GAME=1 \
  --build-arg SKIP_GAME_DOWNLOAD=1 \
  -t ghcr.io/ntdll1/ra2cloud:local .
```

用 Compose 自定义构建（`.env` 里默认 `FETCH_GAME=1`）：

```bash
cp .env.example .env
docker compose build
docker compose up -d --build
```

构建完成后，把 `.env` 中的镜像标签改成你的本地标签，或继续使用 `docker-compose.yml` 里的 `image:` 字段指向刚构建的镜像。

---

## GitHub Actions 与 Secrets

工作流文件：`.github/workflows/docker-ghcr.yml`。

触发条件：

- push 到 `main`
- 推送 `v*` 版本标签
- 手动 `workflow_dispatch`（可选输入 `proxy`，以及 `fetch_game`：`auto` / `true` / `false`）
- `wine-base.yml` 在 `main` 上成功完成后（`workflow_run`）

工作流会先做语法检查，再构建并推送 `ghcr.io/ntdll1/ra2cloud`：

- `main` 分支更新 `latest`
- `v1.2.3` 这类标签生成 semver 标签
- 每次构建都会带 `sha-<commit>` 标签

### 可选 Secrets

在仓库 **Settings → Secrets and variables → Actions** 中添加：

| Secret | 是否必需 | 说明 |
| --- | --- | --- |
| `RA2OL_USER` | 预取游戏文件时必需 | 构建期测试账号。必须与 `RA2OL_PASS` 同时为非空 |
| `RA2OL_PASS` | 预取游戏文件时必需 | 构建期测试密码 |
| `RA2OL_PROXY` | 可选 | 构建期代理。手动运行时，`workflow_dispatch` 的 `proxy` 输入优先于该 Secret。两者都留空且本次为 `FETCH_GAME=1` 时，工作流会自动发现可用的免费中国大陆 HTTP 代理 |

行为：

1. **两个 Secrets 都已设置且非空**：通过 BuildKit secrets 传入 `ra2ol_user` / `ra2ol_pass`，并以 `FETCH_GAME=1` 构建，尝试把大厅客户端和游戏文件打进镜像。
2. **尚未设置**：自动改用 `FETCH_GAME=0`，只构建基础镜像并推送到 GHCR，保证首次工作流可以成功。Actions 摘要里会写明如何补上 Secrets。
3. 手动运行且 `fetch_game=false`：即使 Secrets 已存在，也构建基础镜像。
4. 手动运行且 `fetch_game=true` 但 Secrets 为空：回退到 `FETCH_GAME=0`，避免构建失败。
5. **`FETCH_GAME=1` 且未提供 `RA2OL_PROXY` / `proxy`**：GitHub-hosted runner 位于海外，直连 `svr.htplat.com:17411` 大约 8 秒后会被断开。工作流会在 `docker/build-push-action` 之前运行 `python3 docker/find_free_cn_proxy.py`，把发现到的 `http://<ip>:<port>` 作为 Dockerfile 所需的 `RA2OL_PROXY` build-arg 传入。本地 Compose 仍可用 `.env` 里的 `BUILD_PROXY` 映射到同一个 build-arg。

请勿把账号密码写进仓库、工作流文件或 `.env.example`。

工作流使用 `GITHUB_TOKEN` 登录 GHCR，权限为 `contents: read` 与 `packages: write`。

---

## 部署大厅容器

运行时**不需要**在容器环境变量里提供游戏账号，用户通过浏览器打开 noVNC 登录即可。`RA2OL_PROXY` 可选：留空则直连 `svr.htplat.com:17411`。

### 单端口 HTTP 模式（默认）

适合个人 VPS 或第三方 Docker 托管平台。只需暴露一个 HTTP 端口。

```bash
cp .env.example .env
# 编辑 .env，至少设置强随机 RA2OL_API_TOKEN 与 VNC_PASSWORD
docker compose pull
docker compose up -d --no-build
```

若要改用本地自定义构建，见上文「自定义构建」，然后执行 `docker compose up -d --build`。

### 外部 Redis 模式（可选）

```bash
# .env 中设置 RA2OL_TRANSPORT=redis 以及 RA2OL_REDIS_HOST / PORT / PASSWORD
docker compose pull
docker compose up -d --no-build

# 同时在本地拉起带密码的 Redis：
# RA2OL_TRANSPORT=redis、RA2OL_REDIS_HOST=redis、RA2OL_REDIS_PASSWORD=强密码
docker compose --profile local-redis up -d
```

### 环境变量

| 变量名 | 默认值 | 说明 |
| --- | --- | --- |
| `RA2OL_TRANSPORT` | `http` | `http`（单端口内置桥接）或 `redis`（直连外部 Redis） |
| `RA2OL_API_TOKEN` | 空 | HTTP API 鉴权令牌（`Authorization: Bearer <token>`），公网部署应设置 |
| `PORT` / `NOVNC_PORT` | `6080` | 容器对外 HTTP 端口（优先读取 `PORT`） |
| `VNC_PASSWORD` | 空 | noVNC 访问密码，公网部署应设置 |
| `RA2OL_PROXY` | 空 | 可选代理；留空则直连 |
| `RA2OL_REDIS_HOST` | `127.0.0.1` | 仅 Redis 模式：外部 Redis 主机 |
| `RA2OL_REDIS_PORT` | `6379` | 仅 Redis 模式：外部 Redis 端口 |
| `RA2OL_REDIS_USERNAME` | 空 | 仅 Redis 模式：ACL 用户名 |
| `RA2OL_REDIS_PASSWORD` | 空 | 仅 Redis 模式：密码 |
| `RA2OL_REDIS_QUEUE` | `ra2ol:launch` | 任务队列名 |
| `SCREEN_WIDTH` / `SCREEN_HEIGHT` | `1280` / `800` | Xvfb 分辨率 |
| `RA2CLOUD_TAG` | `latest` | Compose 拉取的 GHCR 标签 |

---

## 打开 noVNC 登录大厅

1. 访问 `http://<服务器IP或域名>:6080/vnc.html`。第三方平台访问其 HTTPS 根路径时，会跳转到 `/vnc.html`。
2. 如设置了 `VNC_PASSWORD`，先输入密码。
3. 在鸿图大厅界面登录。若镜像构建时跳过了游戏下载，在首次使用弹窗点一次 **“从网络下载”**，等待 `HTRA2Game` 解压完成。
4. 进入或创建房间并开始游戏。大厅侧不会真正弹出对局画面，Wine 内置 `htesport.dll` 会拦截 `gamemd-spawn.exe`，把 `spawn.ini`、`mp.dat`、`spawner.xdp` 发给对战端。

---

## 配置并启动对战端 CLI（`ra2ol-game`）

对战端需要：

- 一份干净的 `HTRA2Game` 游戏目录（含原版 `gamemd-spawn.exe`）
- Python 3（HTTP 模式只用标准库；Redis 模式需要 `pip install redis`）
- Linux 下安装 Wine（建议与大厅相同的打补丁 Wine 10.0），并启用 `binkw64.dll` 空壳

协议细节见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。其他平台（例如 iPad）只需实现同一套 HTTP 接口，不必搬迁大厅容器。

### 初始化配置

```bash
cd game-client
./ra2ol-game init
```

配置保存在 `~/.config/ra2ol-game/config.json`（权限 `600`）。

非交互示例：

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

### Linux / Wine 启用 `binkw64.dll` 空壳（一次即可）

```bash
WINEPREFIX=/path/to/wine_prefix_game /opt/wine-10.0/bin/wine reg add \
  'HKCU\Software\Wine\AppDefaults\gamemd-spawn.exe\DllOverrides' \
  /v binkw64 /t REG_SZ /d builtin /f
```

仓库已附带预编译的 `game-client/wine_shims_game/i386-windows/binkw64.dll`。如需重编，运行 `bash game-client/wine_shims_game/build.sh`。

### 自检与启动

```bash
./ra2ol-game check
./ra2ol-game run
./ra2ol-game run --lobby-url http://127.0.0.1:6080 --token "你的API令牌" --once
```

---

## 测试清单与常见问题

1. 打开 `http://<host>:6080/vnc.html`，确认能看到大厅界面（若当前 `latest` 仍是 `FETCH_GAME=0` 基础镜像，则至少应能打开 noVNC，且 `GET /api/health` 返回 JSON）。
2. 对战端运行 `./ra2ol-game check`，确认 HTTP 桥接连通。
3. 对战端运行 `./ra2ol-game run --once --dry-run`，在大厅发起一局，确认走通 `/api/launch` → `/api/done`。
4. 去掉 `--dry-run` 后再打一局真实对局。

常见问题：

- **`ra2ol-game check` 返回 401**：对战端 token 与容器 `RA2OL_API_TOKEN` 不一致。
- **noVNC 中文变成方块**：确认容器 `LANG=zh_CN.UTF-8`，且构建时已执行 `configure_prefix_fonts.py`。
- **海外服务器连不上大厅**：设置 `RA2OL_PROXY`，并查看 `/var/log/ra2ol/fwd_proxy.log`。
- **大厅开始游戏后没有反应**：查看 `/var/log/ra2ol/shim_wrapper.log`，确认空壳已拦截并连上本地或外部 Redis。
- **容器日志提示找不到 `HTEsport.Client.exe`**：当前镜像是 `FETCH_GAME=0` 基础镜像。配置 GitHub Secrets 后重跑工作流，或本地用 `FETCH_GAME=1` 重新构建。
- **`docker pull` GHCR 返回 403**：将软件包可见性改为 Public，或先 `docker login ghcr.io`。
