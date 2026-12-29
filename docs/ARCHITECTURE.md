# RA2Cloud 架构说明

本文说明 `ntdll1/ra2cloud` 如何把鸿图对战平台（RA2OL / HTEsport）拆成**大厅端**与**对战端**两套可独立部署的组件，以及它们之间的传输协议。大厅继续跑在带 Wine 的 Linux 容器里；对战端只消费开局任务并启动 `gamemd-spawn.exe`，因此可以把游戏侧单独移植到其他平台（例如 iPad）。

---

## 1. 解耦目标

原版流程里，大厅客户端 `HTEsport.Client.exe` 在用户点击开始后，会在**同一台机器**上拉起 `gamemd-spawn.exe`。云端大厅如果也这样做，就必须在服务器上渲染完整对局画面，带宽、GPU 和操作延迟都不合适。

本项目把这条链路拆开：

| 角色 | 运行位置 | 职责 |
| --- | --- | --- |
| 大厅（Lobby） | Docker 容器 `ghcr.io/ntdll1/ra2cloud` | 用打补丁的 Wine 10.0 运行 HTEsport，提供 noVNC 登录界面；拦截开局，把对局文件发给对战端 |
| 对战端（Game） | 玩家本机或任意能跑游戏的设备 | 等待开局信号，写入 `spawn.ini` / `mp.dat` / `spawner.xdp`，启动游戏，回传 `stats.dmp` |

大厅**不渲染对局**。Wine 内置空壳 `htesport.dll` 在 `gamemd-spawn.exe` 加载时接管进程，把开局材料打包后交给传输层。对战端拿到材料后在本地启动真正的游戏进程。

```text
  浏览器 noVNC                 大厅容器                              对战端
 ─────────────►  HTEsport.Client.exe (Wine)
                      │ 开始游戏
                      ▼
                 gamemd-spawn.exe
                      │ 加载 Wine builtin htesport.dll
                      ▼
                 打包 spawn.ini / mp.dat / spawner.xdp
                      │
          ┌───────────┴───────────┐
          │ HTTP 桥接（默认）      │ Redis 直连（可选）
          │ /api/launch           │ RPUSH ra2ol:launch
          │ /api/done/<job_id>    │ BLPOP ra2ol:done:<job_id>
          └───────────┬───────────┘
                      ▼
                 ra2ol-game 或其他平台客户端
                      │
                      ▼
                 本地 gamemd-spawn.exe -SPAWN
                      │
                      ▼
                 回传 rc + stats.dmp
```

---

## 2. 大厅容器内部结构

容器入口是 `docker/entrypoint.sh`，默认监听单一 HTTP 端口（`$PORT` 或 `$NOVNC_PORT`，默认 `6080`）：

1. **Xvfb + Fluxbox**：提供无头显示。
2. **x11vnc + websockify + nginx**：浏览器通过 `/vnc.html` 操作大厅。
3. **HTEsport.Client.exe**：运行在 Wine prefix `/opt/ra2ol/prefix`。
4. **Wine builtin `htesport.dll`**：由 `lobby/wine_shims/` 编译，通过 `DllOverrides` 对 `gamemd-spawn.exe` 生效，无需替换游戏目录里的原版 DLL。
5. **传输层**：
   - `RA2OL_TRANSPORT=http`（默认）：容器内启动仅绑定 `127.0.0.1` 的 Redis，以及 `docker/http_bridge.py`。nginx 把 `/api/*` 反代到桥接进程。
   - `RA2OL_TRANSPORT=redis`：空壳直接连接外部 Redis。

可选代理：设置 `RA2OL_PROXY` 后，`docker/fwd_proxy.py` 把 `svr.htplat.com:17411` 转到 `127.0.0.2:17411`，支持 HTTP CONNECT 与 SOCKS5。

中文字体由 `docker/configure_prefix_fonts.py` 写入 Wine prefix，把 SimSun / Microsoft YaHei 等替换为 Noto Sans CJK SC，避免 noVNC 里出现方块字。

---

## 3. HTTP 桥接协议

默认模式下，对战端只需要能访问大厅的 HTTP(S) 端口，不必暴露 Redis。所有 `/api/*` 请求在设置了 `RA2OL_API_TOKEN` 后必须携带：

- `Authorization: Bearer <token>`，或
- `X-Token: <token>`

未设置令牌时接口不鉴权，公网部署应始终设置。真机 iPad 接入步骤见 [IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md)。

### 3.1 `GET /api/health`

健康检查。成功时返回 JSON，例如：

```json
{
  "ok": true,
  "transport": "http",
  "queue": "ra2ol:launch",
  "queue_len": 0,
  "auth": true
}
```

Redis 不可用时返回 `503`。

### 3.2 `GET /api/launch?timeout=25`

长轮询领取一局任务。

- `timeout` 会被限制在 1–55 秒，默认 25 秒。
- 队列为空时返回 **204 No Content**，对战端应立即再次请求。
- 有任务时返回 **200** JSON。若请求头包含 `Accept-Encoding: gzip`，响应体会 gzip 压缩，并带 `Content-Encoding: gzip`。`spawn.ini` / `mp.dat` 体积较大，gzip 能明显减少跨网传输。

任务 JSON 结构：

```json
{
  "job_id": "20261228_153000_42",
  "cmd": "Z2FtZW1kLXNwYXduLmV4ZSAtU1BBV04=",
  "files": {
    "spawn.ini": "<Base64>",
    "mp.dat": "<Base64>",
    "spawner.xdp": "<Base64>"
  }
}
```

这些字段来自大厅空壳写入 Redis 队列 `ra2ol:launch`（可由 `RA2OL_REDIS_QUEUE` 修改）的 `key=value` 文本。Redis 中保存的不是 JSON。桥接进程执行 `BLPOP`，再转换成上述 JSON。各 Base64 字段原样转发。

#### `cmd` 的编码

无论是 Redis 队列中的 `cmd=` 行，还是 `GET /api/launch` 返回的 JSON 字段 `cmd`，**`cmd` 都是命令行原始字节的 Base64**。

- 生产端：`lobby/wine_shims/htesport_shim.c` 在 `DllMain` 中读取 `GetCommandLineA()` 的原始字节（不含结尾 NUL），编码后 `RPUSH` 到队列。
- 格式：RFC 4648 第 4 节的标准字母表（`A-Z a-z 0-9 + /`，用 `=` 补齐），单行、无换行。不使用 URL-safe Base64，也不对内容做转码。`GetCommandLineA()` 返回的是 Wine 进程所用 ANSI 代码页的字节。
- 示例：`Z2FtZW1kLXNwYXduLmV4ZSAtU1BBV04=` 解码一次得到 `gamemd-spawn.exe -SPAWN`。路径、引号、反斜杠、空格和非 ASCII 字节都保留在解码结果中。空字符串表示没有命令行（缺少该字段也按空字符串转发）。
- iPad 消费端：`ra2-ipad/runtime/ra2_bridge_client.c` 解码后写入 `ra2_launch_job_t.cmd`（最多 255 字节加 NUL），Swift 和运行时直接使用这个**已解码**的命令行。解码结果超过 255 字节或包含 NUL 时，客户端在写文件前返回 -1。
- Linux 消费端：`game-client/ra2ol_game_cli.py` 不执行收到的 `cmd`，HTTP 和 Redis 模式都固定启动本地的 `gamemd-spawn.exe -SPAWN`。
- 兼容旧数据：C 客户端仍接受旧版 mock 发送的明文 `cmd`，例如 `gamemd-spawn.exe -SPAWN`。只有当字段不是合法的规范 Base64 时才按明文保留；合法且规范的 Base64 一律解码。因此新的生产端必须发送 Base64。`mock_lobby_harness.py` 现在也发送 Base64；它的测试接口 `POST /api/enqueue` 仍接收明文 `cmd` 并负责编码。

### 3.3 `POST /api/done/<job_id>`

对战端在游戏进程退出后回传结算。`job_id` 只允许 `[A-Za-z0-9_.-]{1,128}`。请求体为 JSON：

```json
{
  "rc": 0,
  "stats_dmp": "<stats.dmp 的 Base64，可为空>"
}
```

桥接进程把它写回 Redis 列表 `ra2ol:done:<job_id>`（内容为 `rc=` / `stats.dmp=` 行），并设置 600 秒过期。大厅空壳一直 `BLPOP` 这个键；拿到结果后把 `stats.dmp` 写回游戏目录，并以 `rc` 作为 `gamemd-spawn.exe` 的退出码，大厅据此完成结算。

成功响应：

```json
{ "ok": true, "job_id": "20261228_153000_42", "rc": 0 }
```

参考实现见 `game-client/ra2ol_game_cli.py`：请求时发送 `Accept-Encoding: gzip`，收到 gzip 响应后自动解压。

---

## 4. 可选 Redis 传输

高级部署可以让大厅空壳和对战端都直连同一 Redis，跳过 HTTP 桥接。

空壳连接后的认证顺序：

1. 若 `RA2OL_REDIS_PASSWORD` 为空，不发送 `AUTH`。
2. 若只设置了密码，发送 Redis `AUTH <password>`。
3. 若同时设置了 `RA2OL_REDIS_USERNAME` 与密码，发送 Redis 6+ ACL 形式的 `AUTH <username> <password>`。

随后：

- 开局：`RPUSH <RA2OL_REDIS_QUEUE> <payload>`，默认队列名 `ra2ol:launch`。
- 等待结算：循环 `BLPOP ra2ol:done:<job_id> 30`，超时则继续等；连接断开则重新 `AUTH` 后再等。

对战端 Redis 模式需要 `pip install redis`，并配置相同的 host / port / username / password / queue。HTTP 模式不需要第三方 Python 包。

容器内 HTTP 模式使用的本地 Redis **只绑定 127.0.0.1**，不会把 Redis 端口暴露到公网。

---

## 5. Wine 10.0 补丁

大厅镜像在 Debian trixie 上从源码编译 Wine 10.0（先 64 位、再 32 位），并应用 `docker/patches/` 中的两个补丁：

| 补丁 | 作用 |
| --- | --- |
| `binutils2.44.patch` | 修复用 binutils-mingw-w64 2.44 构建 Wine 时的崩溃（Wine bug 57819 / Debian 1101977）。通过 `output_import_section()` 区分普通导入段与延迟导入段。 |
| `ntdll-delayload-signed-iat-offset.patch` | `LdrResolveDelayLoadedAPI` 的 IAT 偏移改为有符号类型，允许负偏移。HTEsport / 游戏相关模块的延迟加载依赖这一行为。 |

编译产物安装到 `/opt/wine-10.0`。同一套 Wine 也用于编译大厅空壳 `htesport.dll`。对战端在 Linux 上建议使用相同版本的打补丁 Wine。

镜像分为两层：

- `Dockerfile.wine` 生成独立的 Wine 基础镜像 `ghcr.io/ntdll1/ra2cloud-wine:10.0`：编译打补丁的 Wine 10.0（64 位与 32 位均使用 `--disable-tests`）、`htesport.dll` 空壳和 `innoextract` 1.10-dev，并安装 Debian trixie 运行时依赖。由 `.github/workflows/wine-base.yml` 单独构建推送。
- `Dockerfile` 生成大厅镜像 `ghcr.io/ntdll1/ra2cloud:latest`，以 `ARG WINE_BASE_IMAGE=ghcr.io/ntdll1/ra2cloud-wine:10.0` / `FROM ${WINE_BASE_IMAGE}` 为基础，只加入应用脚本、初始化 Wine prefix，并按 `FETCH_GAME` 预取文件，不再编译 Wine。本地构建可用 `--build-arg WINE_BASE_IMAGE=<本地基础镜像>` 覆盖。

---

## 6. `binkw64.dll` 空壳

红警 2 相关进程会加载 Bink 视频库 `binkw64.dll`。在 Wine 下原版 Bink DLL 经常无法正常工作，导致游戏启动失败或卡在片头。

`game-client/wine_shims_game/` 提供一个 **Wine builtin 空壳**：

- 源码：`binkw64_shim.c` + `binkw64.spec`
- 导出原版所需的 13 个 `_Bink*Ex` 函数，全部为空实现（打开视频返回 `NULL`，其余为 no-op）
- 预编译产物：`i386-windows/binkw64.dll`（32 位 PE，带 Wine builtin 标记）

在游戏用 Wine prefix 中执行一次：

```bash
wine reg add 'HKCU\Software\Wine\AppDefaults\gamemd-spawn.exe\DllOverrides' \
  /v binkw64 /t REG_SZ /d builtin /f
```

之后 `gamemd-spawn.exe` 会加载这份空壳，跳过 Bink 视频，直接进入对局。这是 **Wine 专属**机制；Windows 原生运行不走这条覆盖路径。

仓库中的 `binkw64.dll` 是上述空壳的编译结果，**不是**游戏文件，也不包含 Bink 编解码实现。

---

## 7. 构建期文件获取与 `FETCH_GAME`

`Dockerfile` 默认 `ARG FETCH_GAME=0`：

- **`FETCH_GAME=0`**：跳过 `docker/build_fetch.sh`。镜像仍包含 Wine 10.0、Xvfb、noVNC、nginx、HTTP bridge 和 `htesport.dll` 空壳，但不预装 HTEsport 客户端和 HTRA2Game。GitHub Actions 在尚未配置 `RA2OL_USER` / `RA2OL_PASS` 时走这条路径，保证首次推送到 GHCR 能够成功。
- **`FETCH_GAME=1`**：运行 `build_fetch.sh`，下载并组装官方 HTEsport 1.1.1.0。该安装包由 Inno Setup 6.3.0 制作，Debian 自带的 `innoextract` 1.9 无法解开，因此镜像会从源码构建支持 6.3.x 的 `innoextract` 1.10-dev。若通过 BuildKit secrets 提供了测试账号，还会尝试无头登录并触发“从网络下载”以获取 HTRA2Game。脚本退出前会清空 `config.data`、日志和临时文件。

`HTRA2Game` 没有独立直链安装包，只能通过大厅客户端下载。即使构建期没有预装游戏文件，也可以在容器启动后打开 noVNC，登录并手动点一次“从网络下载”。建议此时挂载 `/opt/ra2ol/prefix` 以免重建容器后丢失。

账号密码只应通过 BuildKit secrets（`ra2ol_user` / `ra2ol_pass`）传入，不要写进仓库、`.env` 或镜像层。

---

## 8. 把对战端移植到其他平台（例如 iPad）

解耦之后，**大厅可以继续留在 Linux 容器里**，其他平台只需要实现游戏侧：

1. 用 HTTPS 访问大厅源站（或平台提供的反向代理）。
2. 调用 `GET /api/health` 确认连通与鉴权。
3. 循环 `GET /api/launch?timeout=25`，带上 `Authorization: Bearer <token>` 和 `Accept-Encoding: gzip`。
4. 收到 200 后 gunzip、解析 JSON，解码 `cmd` 的 Base64 得到命令行，把 `files` 里的 Base64 内容写成 `spawn.ini`、`mp.dat`、`spawner.xdp`。
5. 在该平台可用的运行时中启动游戏（iPad 上通常是已有的红警 2 兼容层 / 移植版本），对局结束后读取 `stats.dmp`。
6. `POST /api/done/<job_id>`，提交 `{ "rc": ..., "stats_dmp": "..." }`。

对战端**不需要**：

- 运行 HTEsport 大厅
- 安装本仓库的 Wine 10.0 大厅 prefix
- 连接 Redis（除非主动选择 Redis 模式）
- 理解 nginx / noVNC 内部结构

因此 iPad、Android、另一台 Windows/Linux 游戏机都可以作为独立客户端，只要能保存游戏目录、启动对局进程，并按上述三个 HTTP 接口与大厅对话。Linux 参考实现是 `game-client/ra2ol-game`；其他平台按同一协议重写 UI 与进程启动部分即可。

---

## 9. 目录与职责对照

| 路径 | 职责 |
| --- | --- |
| `lobby/wine_shims/` | 大厅侧 `htesport.dll` 空壳源码与编译脚本 |
| `game-client/` | 对战端 CLI `ra2ol-game` 与 `binkw64.dll` 空壳 |
| `docker/http_bridge.py` | HTTP 桥接协议实现 |
| `docker/fwd_proxy.py` | 大厅连平台服务器时的可选代理转发 |
| `docker/build_fetch.sh` | 构建期安装 HTEsport / 可选拉取游戏文件 |
| `docker/entrypoint.sh` | 容器运行时编排 |
| `docker/configure_prefix_fonts.py` | Wine 中文字体 |
| `docker/patches/` | Wine 10.0 必需补丁 |
| `Dockerfile.wine` | Wine 基础镜像：编译打补丁 Wine 10.0（`--disable-tests`）+ `htesport.dll` + `innoextract` 1.10-dev + 运行时依赖 |
| `Dockerfile` | 大厅镜像：基于 `ghcr.io/ntdll1/ra2cloud-wine:10.0`，加入应用脚本与可选的 `FETCH_GAME` 预取 |
| `.github/workflows/wine-base.yml` | 构建并推送 `ghcr.io/ntdll1/ra2cloud-wine` |
| `.github/workflows/docker-ghcr.yml` | 构建并推送 `ghcr.io/ntdll1/ra2cloud` |
