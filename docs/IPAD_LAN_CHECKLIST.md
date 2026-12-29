# 真机 iPad 接入大厅：局域网 / 隧道联调清单

## 1. 启动大厅

- [ ] 使用 `RA2OL_TRANSPORT=http`（默认）。默认容器部署只发布一个端口：
  - 宿主机 `NOVNC_BIND`（默认 `0.0.0.0`）:`NOVNC_PORT`（默认 `6080`）→ 容器 nginx `6080`。nginx 同时提供 noVNC 和 `/api/*`。
  - 容器内 `http_bridge.py` 固定监听 `127.0.0.1`，端口为 `BRIDGE_PORT`（默认 `6081`）；内置 Redis 固定监听 `127.0.0.1:6379`。**不要**发布 6081、6379、5900 或 6082。
  - 同一个入口也提供 noVNC，所以要同时设置 `VNC_PASSWORD`。`RA2OL_API_TOKEN` 只保护 `/api/*`。
- [ ] 在宿主机上设置随机令牌，并绑定到宿主机的局域网 IP 或 VPN 网卡 IP（替换下面的地址）：

```bash
export RA2OL_API_TOKEN="$(openssl rand -hex 32)"
export NOVNC_BIND=192.168.1.10
export NOVNC_PORT=6080
read -rsp 'VNC password: ' VNC_PASSWORD; echo
export VNC_PASSWORD

docker compose build lobby && docker compose up -d --no-build lobby
docker compose ps
```

  不要使用 `.env.example` 中的占位令牌 `change_me_random_token`，也不要把真实令牌写入仓库。Compose 默认拉取已发布镜像，所以要验证本地修改需先构建。Compose 的容器内端口固定为 6080，修改 `NOVNC_PORT` 只改变宿主机端口。
- [ ] 如需不经容器直接运行桥接（令牌同样读取环境变量 `RA2OL_API_TOKEN`）：

```bash
python3 docker/http_bridge.py --bind 192.168.1.10 --port 6081 \
  --redis-host 127.0.0.1 --redis-port 6379 --queue ra2ol:launch
```

  桥接监听地址和端口只由 `--bind`（默认 `127.0.0.1`，也支持 `::1` 等 IPv6 地址）和 `--port`（默认 `6081`）决定。

## 2. 检查网络与鉴权

用 `/api/health` 检查连通性。**不要**用 `/api/launch` 做连通性测试：它会从队列中取走任务。

```bash
LOBBY=192.168.1.10:6080

# 不带令牌：应为 401
curl -sS -o /dev/null -w '%{http_code}\n' "http://$LOBBY/api/health"

# 带令牌：应为 200，JSON 中 "ok": true、"auth": true
printf 'header = "Authorization: Bearer %s"\n' "$RA2OL_API_TOKEN" |
  curl -sS --config - "http://$LOBBY/api/health"
```

- [ ] iPad 与宿主机在同一局域网，或 iPad 已加入同一个 VPN（如 WireGuard / Tailscale）。iPad 上填 `127.0.0.1` 会连接它自己。
- [ ] iPad App 的 Bridge 设置：
  - **Host**：只填 IP 或主机名，例如 `192.168.1.10`，不要带 `http://`、端口或路径。
  - **Port**：填宿主机发布的端口，默认 `6080`。App 初始值为 `127.0.0.1:18080`，必须修改。
  - **Token**：与 `RA2OL_API_TOKEN` 相同，最多 255 字节，保存在 Keychain。建议使用十六进制令牌。
- [ ] 在 iPad 设置中允许 App 访问“本地网络”，并让 App 在前台开始轮询。
- [ ] iPad 原生客户端只发送**明文 HTTP**，不支持 HTTPS。跨不可信网络时使用加密 VPN；只提供 HTTPS 的反向代理入口不能直接供 iPad App 使用。
- [ ] 外部反向代理或隧道必须：
  - 原样转发 `Authorization` 和 `X-Token`。iPad 发送 `Authorization: Bearer <token>`；不要把令牌放进 URL 查询参数。
  - 保留 `/api/health`、`/api/launch`、`/api/done/<job_id>` 路径，不向原生客户端返回重定向。
  - 读取超时大于 55 秒（容器内 nginx 为 120 秒），请求体上限设为 16 MiB 或足够容纳 `stats.dmp`。
  - 不把响应压缩为 gzip；iPad 请求的是 `Accept-Encoding: identity`。
  - 访问日志不记录查询参数或认证请求头。
- [ ] CORS：桥接不返回 `Access-Control-*` 头，`OPTIONS` 返回 501。iPad 原生 C 客户端和 `ra2ol-game` 不受浏览器 CORS 限制，同源网页也可通过同一入口访问。若要支持跨域浏览器前端，只能在外层代理上为指定来源添加 CORS。

## 3. 开局与结算

- [ ] iPad 已准备好游戏资源，然后在 noVNC 登录大厅并发起一局。iPad 必须收到 `spawn.ini`、`mp.dat`、`spawner.xdp` 三个文件才会开局，文件写在 App 的 `Library/Application Support/RA2/`。
- [ ] 使用包含本版本 `ra2_bridge_client.c` 的 iPad App。大厅发送的 `cmd` 是 Base64；C 客户端会解码后交给运行时，见 [ARCHITECTURE.md](ARCHITECTURE.md#32-get-apilaunchtimeout25)。
- [ ] 游戏联机流量不经过 HTTP 桥接。`spawn.ini` 中的 `[Tunnel]`（`Ip`、`Port`）由大厅写入，桥接不会改写；它必须是 iPad 可达的 UDP 地址，不能是 `127.0.0.1`。仅转发 HTTP 的 TCP 隧道不会转发该 UDP 流量。
- [ ] 对局结束后确认日志中同一 `job_id` 先有 `dispatched`，后有 `completed ... rc=0`，并且大厅完成结算。再连续开一局，确认两个 `job_id` 不同。

```bash
docker compose exec lobby tail -n 50 /var/log/ra2ol/http_bridge.log
docker compose exec lobby tail -n 50 /var/log/ra2ol/shim_wrapper.log
```

## 4. 排障

| 现象 | 检查 |
| --- | --- |
| 连接超时或被拒绝 | 检查 `NOVNC_BIND`、宿主机防火墙、VPN 路由；`NOVNC_BIND=127.0.0.1` 时 iPad 无法访问 |
| 401 | iPad 与服务端令牌不一致；令牌只放在查询参数中；外层代理丢弃了认证头 |
| 502 / 503 | 502 通常是 nginx 连不上桥接；503 通常是桥接连不上 Redis。恢复后下一次请求会重新连接 |
| 413 / 400 | 检查 `/api/done` 请求体大小（桥接上限 16 MiB），以及是否使用 `Content-Length` |
| 轮询报错 | 查看容器内 `http_bridge.log`；iPad 轮询出错后每 3 秒重试 |

桥接会关闭 30 秒没有读写的客户端连接；这不影响最长 55 秒的 `/api/launch` 长轮询。Redis 连接超时为 5 秒，单次读写超时为 65 秒。`/api/launch` 取走任务后不会重发：领取任务时若网络断开，需要重新发起对局。

## 5. 单人对 AI 测试（mock 大厅）

- 遭遇战 fixture：`ra2-ipad/fixtures/skirmish/`，地图和 spawner 放法见该目录 README。启动命令：
  `python3 ra2-ipad/tools/mock_lobby_harness.py --host 0.0.0.0 --http-port <port> --udp-host 0.0.0.0 --udp-port 50000 --token "$RA2OL_API_TOKEN" --fixture-dir ra2-ipad/fixtures/skirmish --game-dir ra2-ipad/fixtures/skirmish`
- 投递任务：`curl -X POST -H "Authorization: Bearer $RA2OL_API_TOKEN" --data-binary @ra2-ipad/fixtures/skirmish/spawn_1p_skirmish_normal.ini http://127.0.0.1:<port>/api/enqueue`
  - 必须用 POST，路径错了会返回 not_found。
  - 换成 `_easy.ini` 或 `_hard.ini` 就是换难度。
- 也可以用 `--spawn-ini <path> --auto-enqueue`，启动时直接把这个 ini 放进队列。
- **注意 GameSpeed**：单人局 GameSpeed=0 不限帧，游戏会快好几倍。正常节奏用 1 或更高。
- 不要用 `spawn_2p_sample.ini` 跑单人：它的 Tunnel 是 127.0.0.1，真机上会一直黑屏等对手。
