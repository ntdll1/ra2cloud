# RA2Cloud 架构说明

`ntdll1/ra2cloud` 把鸿图对战平台（RA2OL / HTEsport）拆成**大厅端**与**对战端**。大厅跑在带 Wine 的 Linux 容器里；对战端只领取开局任务并启动 `gamemd-spawn.exe`，所以游戏侧可以单独移植到其他平台（例如 iPad）。

## 1. 解耦目标

原版流程中，`HTEsport.Client.exe` 在用户点击开始后，在**同一台机器**上拉起 `gamemd-spawn.exe`。云端大厅这样做就得在服务器上渲染对局，带宽、GPU 和延迟都不合适。

| 角色 | 运行位置 | 职责 |
| --- | --- | --- |
| 大厅（Lobby） | 容器 `ghcr.io/ntdll1/ra2cloud` | 用打补丁的 Wine 10.0 运行 HTEsport，提供 noVNC 登录界面；拦截开局，把对局文件发给对战端 |
| 对战端（Game） | 玩家本机或任意能跑游戏的设备 | 等待开局，写入 `spawn.ini` / `mp.dat` / `spawner.xdp`，启动游戏，回传 `stats.dmp` |

大厅**不渲染对局**。Wine 内置空壳 `htesport.dll` 在 `gamemd-spawn.exe` 加载时接管进程，把开局材料交给传输层。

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

## 2. 大厅容器内部结构

入口是 `docker/entrypoint.sh`，对外只有一个 HTTP 端口（`$PORT` 或 `$NOVNC_PORT`，默认 `6080`）：

1. **Xvfb + Fluxbox**：无头显示。
2. **x11vnc + websockify + nginx**：浏览器通过 `/vnc.html` 操作大厅。x11vnc（5900）和 websockify（6082）只监听 `127.0.0.1`。
3. **HTEsport.Client.exe**：运行在 Wine prefix `/opt/ra2ol/prefix`。
4. **Wine builtin `htesport.dll`**：由 `lobby/wine_shims/` 编译，通过 `DllOverrides` 对 `gamemd-spawn.exe` 生效，不替换游戏目录里的原版 DLL。
5. **传输层**：
   - `RA2OL_TRANSPORT=http`（默认）：容器内启动只绑定 `127.0.0.1:6379` 的 Redis，以及 `docker/http_bridge.py`（`127.0.0.1:6081`，`BRIDGE_PORT` 可改）。nginx 把 `/api/*` 反代到桥接。
   - `RA2OL_TRANSPORT=redis`：空壳直接连接外部 Redis。

可选代理：设置 `RA2OL_PROXY` 后，`docker/fwd_proxy.py` 把 `svr.htplat.com:17411` 转到 `127.0.0.2:17411`，支持 HTTP CONNECT 与 SOCKS5。

中文字体：`docker/configure_prefix_fonts.py` 把 SimSun / Microsoft YaHei 等替换为 Noto Sans CJK SC。

## 3. HTTP 桥接协议

对战端只需访问大厅的 HTTP 端口。设置了 `RA2OL_API_TOKEN` 后，所有 `/api/*` 请求必须带：

- `Authorization: Bearer <token>`，或
- `X-Token: <token>`

未设置令牌时不鉴权，公网部署应始终设置。iPad 接入见 [IPAD_LAN_CHECKLIST.md](IPAD_LAN_CHECKLIST.md)。

### 3.1 `GET /api/health`

健康检查。成功返回 JSON，例如：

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

- `timeout` 限制在 1–55 秒，默认 25 秒。
- 队列为空返回 **204 No Content**，对战端应立即再次请求。
- 有任务返回 **200** JSON。请求头含 `Accept-Encoding: gzip` 时响应 gzip 压缩，并带 `Content-Encoding: gzip`。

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

大厅空壳写入 Redis 队列 `ra2ol:launch`（`RA2OL_REDIS_QUEUE` 可改）的是 `key=value` 文本，不是 JSON。桥接 `BLPOP` 后转成上述 JSON，Base64 字段原样转发。

任务一旦发出，客户端在收到响应前断开，任务就丢了；协议没有确认机制，需要重新发起对局。

#### `cmd` 的编码

Redis 队列中的 `cmd=` 行和 JSON 字段 `cmd` **都是命令行原始字节的 Base64**。

- 生产端：`lobby/wine_shims/htesport_shim.c` 在 `DllMain` 中读取 `GetCommandLineA()` 的原始字节（不含结尾 NUL），编码后 `RPUSH`。
- 格式：RFC 4648 标准字母表（`A-Z a-z 0-9 + /`，`=` 补齐），单行。不用 URL-safe Base64，不转码。字节是 Wine 进程 ANSI 代码页的字节。
- 示例：`Z2FtZW1kLXNwYXduLmV4ZSAtU1BBV04=` 解码一次得到 `gamemd-spawn.exe -SPAWN`。空字符串表示没有命令行（缺字段也按空字符串转发）。
- iPad 消费端：`ra2-ipad/runtime/ra2_bridge_client.c` 解码后写入 `ra2_launch_job_t.cmd`（最多 255 字节加 NUL），Swift 和运行时使用**已解码**的命令行。超过 255 字节或含 NUL 时，客户端在写文件前返回 -1。
- Linux 消费端：`game-client/ra2ol_game_cli.py` 不执行收到的 `cmd`，固定启动本地 `gamemd-spawn.exe -SPAWN`。
- 兼容旧数据：C 客户端仍接受旧 mock 的明文 `cmd`。只有字段不是合法的规范 Base64 时才按明文保留。`mock_lobby_harness.py` 现在也发送 Base64；`POST /api/enqueue` 接收明文 `cmd` 并负责编码。

### 3.3 `POST /api/done/<job_id>`

游戏进程退出后回传结算。`job_id` 只允许 `[A-Za-z0-9_.-]{1,128}`。请求体为 JSON：

```json
{
  "rc": 0,
  "stats_dmp": "<stats.dmp 的 Base64，可为空>"
}
```

- 字段名是 `stats_dmp`。桥接和 mock 也接受旧字段 `stats.dmp` 并打印 WARNING；两者都有时以 `stats_dmp` 为准。
- 领取完整任务后，C 客户端会删除目录里上一局留下的 `stats.dmp`（`ra2ol-game` 在开局前做同样的事），避免本局没有结算数据时上报旧结果。
- `stats.dmp` 缺失或为空时仍返回 200，但打印 WARNING。C 客户端此时返回 `RA2_BRIDGE_NO_STATS`（-2），表示已上报但没有结算数据。
- 请求体上限 16 MiB。JSON 不是对象、`rc` 不是整数、`stats_dmp` 非法时返回 400。

桥接把结果写入 Redis 列表 `ra2ol:done:<job_id>`（`rc=` / `stats.dmp=` 行），600 秒过期。大厅空壳 `BLPOP` 这个键，把 `stats.dmp` 写回游戏目录，以 `rc` 作为 `gamemd-spawn.exe` 的退出码，大厅据此结算。

同一 `job_id` 只转发第一次成功写入的结果。之后的重复上报（例如响应丢失后客户端重试）仍返回 200，响应中 `rc` 是第一次的值并带 `"duplicate": true`，日志记为 `duplicate /api/done ignored`。`RPUSH` 失败返回 503 时不记录，重试会正常转发。去重记录保存在桥接进程内存中，保留 1 小时、最多 4096 条，桥接重启后清空。

成功响应：

```json
{ "ok": true, "job_id": "20261228_153000_42", "rc": 0 }
```

`game-client/ra2ol_game_cli.py` 请求时发送 `Accept-Encoding: gzip`，自动解压 gzip 响应。iPad 的 C 客户端请求 `identity`，收到 gzip 响应返回 -1。

## 4. 可选 Redis 传输

大厅空壳和对战端可直连同一 Redis，跳过 HTTP 桥接。

空壳认证顺序：

1. `RA2OL_REDIS_PASSWORD` 为空：不发 `AUTH`。
2. 只有密码：`AUTH <password>`。
3. 同时设置 `RA2OL_REDIS_USERNAME` 和密码：`AUTH <username> <password>`（Redis 6+ ACL）。

随后：开局 `RPUSH <RA2OL_REDIS_QUEUE> <payload>`；等待结算时循环 `BLPOP ra2ol:done:<job_id> 30`，超时继续等，断线后重新 `AUTH`。

对战端 Redis 模式需要 `pip install redis`，并配置相同的 host / port / username / password / queue。

## 5. Wine 10.0 补丁

在 Debian trixie 上从源码编译 Wine 10.0（先 64 位、再 32 位），应用 `docker/patches/` 的两个补丁：

| 补丁 | 作用 |
| --- | --- |
| `binutils2.44.patch` | 修复用 binutils-mingw-w64 2.44 构建 Wine 时的崩溃（Wine bug 57819 / Debian 1101977）。通过 `output_import_section()` 区分普通导入段与延迟导入段。 |
| `ntdll-delayload-signed-iat-offset.patch` | `LdrResolveDelayLoadedAPI` 的 IAT 偏移改为有符号类型，允许负偏移。HTEsport / 游戏相关模块的延迟加载依赖这一点。 |

产物安装到 `/opt/wine-10.0`，也用于编译 `htesport.dll` 空壳。Linux 对战端建议用同一版本。

镜像分两层：`Dockerfile.wine` 生成 `ghcr.io/ntdll1/ra2cloud-wine:10.0`；`Dockerfile` 以 `ARG WINE_BASE_IMAGE` 为基础生成大厅镜像。详见 [README.md](../README.md#镜像拆分与-ci)。

## 6. `binkw64.dll` 空壳

游戏进程会加载 Bink 视频库 `binkw64.dll`。Wine 下原版 Bink DLL 常无法正常工作，导致启动失败或卡在片头。

`game-client/wine_shims_game/` 提供 Wine builtin 空壳（`binkw64_shim.c` + `binkw64.spec`）：导出原版所需的 `_Bink*Ex` 函数，全部为空实现（打开视频返回 `NULL`）。预编译产物 `i386-windows/binkw64.dll` 是 32 位 PE，带 Wine builtin 标记。

在游戏用的 Wine prefix 中执行一次 README 中的 `wine reg add ... binkw64 builtin`。之后 `gamemd-spawn.exe` 加载空壳，跳过 Bink 视频。这是 **Wine 专属**机制。该 DLL 不是游戏文件。

## 7. 构建期文件获取与 `FETCH_GAME`

`Dockerfile` 默认 `ARG FETCH_GAME=0`（Compose 的 `.env` 默认 `1`）：

- **`FETCH_GAME=0`**：跳过 `docker/build_fetch.sh`。镜像不含 HTEsport 客户端和 HTRA2Game。
- **`FETCH_GAME=1`**：安装 HTEsport 1.1.1.0，再直接下载官方 `game.7z`（`GAME_7Z_URL`，默认 `http://8.140.28.142:90/game.7z`）组装 `C:\HTRA2Game`，**不需要登录**。然后写入注册表 `HKLM\Software\HTESport` 的 `GamePath=C:\HTRA2Game`，大厅据此认为游戏已安装；`entrypoint.sh` 在游戏目录存在但该值缺失时补写。`SKIP_GAME_DOWNLOAD=1` 跳过游戏下载。脚本退出前清空 prefix 里的登录痕迹、日志和临时文件。

HTEsport 安装包由 Inno Setup 6.3.0 制作，Debian 自带的 `innoextract` 1.9 解不开，所以基础镜像从源码构建 `innoextract` 1.10-dev。

没有预装游戏时，可在容器启动后通过 noVNC 手动下载。建议挂载 `/opt/ra2ol/prefix`。

账号只通过 BuildKit secrets（`ra2ol_user` / `ra2ol_pass`）传入。

## 8. 把对战端移植到其他平台

大厅留在 Linux 容器里，其他平台只实现游戏侧：

1. 访问大厅 HTTP 入口。
2. `GET /api/health` 确认连通与鉴权。
3. 循环 `GET /api/launch?timeout=25`，带 `Authorization: Bearer <token>`。
4. 收到 200 后解析 JSON（gzip 时先解压），解码 `cmd` 的 Base64，把 `files` 写成 `spawn.ini`、`mp.dat`、`spawner.xdp`。
5. 启动游戏，对局结束后读取 `stats.dmp`。
6. `POST /api/done/<job_id>`，提交 `{ "rc": ..., "stats_dmp": "..." }`。

对战端不需要运行 HTEsport 大厅、安装大厅 prefix、连接 Redis（除非选 Redis 模式）或了解 nginx / noVNC。Linux 参考实现是 `game-client/ra2ol-game`；iPad 实现是 `ra2-ipad/runtime/ra2_bridge_client.c`。

游戏联机的 UDP 流量不经过 HTTP 桥接，而是按 `spawn.ini` 的 `[Tunnel]` 走，见 [PROGRESS_ra2.md](PROGRESS_ra2.md#tunnel-udp-中继)。
