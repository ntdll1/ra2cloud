# 共享 Linux 机器（Debian 13 trixie）环境与资产准备

共享机器上的安装与重建步骤。游戏资产、baked / lifted / bin 产物都不入库。

机器重建后按本文恢复工具链、Wine、游戏资产和 AOT 产物。使用缓存的 lifted 产物前，核对 `SEED_KEY.txt` 与当前工具是否一致。项目当前状态见 [PROGRESS_ra2.md](PROGRESS_ra2.md#项目进展)。

## 1. 工具链

```bash
sudo dpkg --add-architecture arm64
sudo dpkg --add-architecture i386          # 运行镜像提取的 32 位 wine 加载器需要
sudo apt-get update
sudo apt-get install -y gcc-aarch64-linux-gnu g++-aarch64-linux-gnu binutils-aarch64-linux-gnu \
  qemu-user qemu-user-static binfmt-support \
  libsdl2-dev libsdl2-dev:arm64 \
  7zip innoextract skopeo python3 python3-capstone \
  libc6:i386 libfreetype6:i386 libx11-6:i386 ...   # 其余 i386 运行库见第 2 节
```

| 工具 | 版本 / 路径 |
| --- | --- |
| aarch64-linux-gnu-gcc / g++ | 14.2.0 |
| aarch64-linux-gnu-ar | binutils 2.44 |
| qemu-aarch64 | 10.0.13 |
| SDL2 x86_64 / arm64 | 2.32.4（multiarch 共存；arm64 用 `aarch64-linux-gnu-pkg-config`） |
| Python3 / capstone | 3.13.5 / 5.0.7（`python3-capstone`）。lift 结果依赖 capstone 版本，iOS CI 固定 5.0.7 |
| SoftFloat 3e | 共享副本 `/workspace/ra2-build/softfloat-3e`，含 `build/{Linux-x86_64-GCC,Linux-AArch64-GCC}/softfloat.a` |
| Wine | 10.0，`/opt/wine-10.0` |
| innoextract | 1.10-dev，`/usr/local/bin/innoextract`（Debian 自带 1.9 解不开 HTEsport 安装包） |
| 7-Zip | 25.01 |

SoftFloat：
- 各 worktree 的 `aot/third_party/softfloat-3e` 是指向共享副本的符号链接（已 gitignore）。新 worktree：`mkdir -p aot/third_party && ln -s /workspace/ra2-build/softfloat-3e aot/third_party/softfloat-3e`。
- 重建：`aot/tools/setup_softfloat.sh [x86_64|aarch64|all]`。目录不存在时它会 `git clone --depth 1` 上游最新版。
- 新机器的共享副本是上游 `c7108fe`；旧机器用的提交没有记录，两边是否一致未验证。

机器没有注册 aarch64 的 `binfmt_misc`，aarch64 程序要显式用 `qemu-aarch64 -L /usr/aarch64-linux-gnu` 运行（Makefile 的 cross-test 已如此）。

## 2. Wine 10.0（从镜像提取，无需编译）

```bash
mkdir -p /workspace/ra2-dl && cd /workspace/ra2-dl
skopeo copy --override-os linux --override-arch amd64 docker://ghcr.io/ntdll1/ra2cloud-wine:10.0 dir:wine-img
mkdir -p rootfs
for l in $(python3 -c 'import json;print(" ".join(x["digest"].split(":")[1] for x in json.load(open("wine-img/manifest.json"))["layers"]))'); do
  tar -xf wine-img/$l -C rootfs
done
sudo cp -a rootfs/opt/wine-10.0 /opt/wine-10.0
sudo mkdir -p /opt/ra2ol && sudo cp -a rootfs/opt/ra2ol/wine_shims /opt/ra2ol/
sudo cp -a rootfs/usr/local/bin/innoextract /usr/local/bin/
```

- 这是按 `Dockerfile.wine` 打过补丁的 Wine 10.0，32+64 位分离构建。
- `bin/wine` 是 32 位 ELF，需要 `libc6:i386` 及 i386 运行库（libfreetype6、libx11-6、libxext6、libasound2t64、libpulse0、libudev1 等 `:i386`）。只装 `libc6:i386` 时 `wine64` 初始化 prefix 会卡住。
- 检查：`/opt/wine-10.0/bin/wine --version` 输出 `wine-10.0`。

## 3. 官方 HTRA2Game（仓库外 `/workspace/HTRA2Game`）

按 `docker/build_fetch.sh` 的逻辑，不需要登录：

1. 下载 `http://8.140.28.142:90/game.7z`，解压到 `/workspace/HTRA2Game`。
2. 下载 HTEsport 安装包 `https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe`，用 innoextract 解开，再依次覆盖 9 个 `update.htplat.com` 更新包（列表见 `docker/build_fetch.sh` 或 `.github/workflows/ios-build.yml`），得到含 `RA2/Res/*.dat`、`RA2/Map/Packge/tx.ra2pk` 的目录。`update.htplat.com` 偶发空响应，重试即可。
3. 依次用 7z 覆盖解压 `InstallN.dat`、`InstallMN.dat`、`InstallMN2.dat`、`ares2.dat`、`cncddraw.dat` 到游戏目录。
4. 解压 `tx.ra2pk`，把其中 `expandmd06.mix` 复制为 `expandSPAWN06.mix`。

校验：`md5sum /workspace/HTRA2Game/gamemd-spawn.exe` = `4ba642ae693d31be6055ab599c9efd43`。

只需要 `gamemd-spawn.exe` 和 `HTEsport.dll`（例如只做 baked）时，可以改用 draft release 的游戏缓存（asset 964874391），不必等完整 `game.7z`。

## 4. 烘焙与 lift

产物目录约定 `/workspace/ra2-build/{baked,lifted,bin}`。

```bash
export RA2_BAKED_DIR=/workspace/ra2-build/baked
export RA2_LIFTED_DIR=/workspace/ra2-build/lifted
python3 aot/tools/bake_image.py --game-dir /workspace/HTRA2Game --out-dir "$RA2_BAKED_DIR"

python3 aot/tools/discover_cfg.py
python3 aot/tools/lift_c.py
python3 aot/tools/lift_imm.py
python3 aot/tools/lift_missing.py     # 必须在 lift_imm.py 之后，否则跳转表不闭合
```

- `discover_cfg.py` / `lift_*.py` 默认读写 `aot/baked` 和 `aot/lifted`，所以要设 `RA2_BAKED_DIR`、`RA2_LIFTED_DIR`。
- lifted 可以不重新生成：draft release 有种子（asset 965069143，`ra2-lifted-08caebf.tar.zst`）。种子里的 `SEED_KEY.txt` 与当前的 exe/dll md5、capstone 版本和 6 个工具脚本一致时直接使用（比较时忽略 `base_commit=` 行）。新机器已这样恢复，共 64 个分片。

当前 baked 的 sha256：
- `gamemd_baked.bin`：`29c0e3394379e19571ca022475caf7b81038b7d8e856b17ae536c6067c4689fa`
- `htesport_baked.bin`：`88d7df2d966197243b96cb2642ee7bc30e37e2a77636cf7af07b29789576cf17`

### 编译 lifted 分片

```bash
cd aot
CFLAGS="-std=c11 -O1 -Wno-unused-label -Wno-unused-variable -Wno-unused-but-set-variable -Iruntime -Ithird_party/softfloat-3e/source/include -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN"
# x86_64
mkdir -p "$RA2_LIFTED_DIR/obj"
printf "%s\n" "$RA2_LIFTED_DIR"/shard_*.c "$RA2_LIFTED_DIR/dispatch_table.c" | xargs -P6 -I{} bash -c \
  'f="{}"; b=$(basename "$f" .c); gcc '"$CFLAGS"' -c "$f" -o "'"$RA2_LIFTED_DIR"'/obj/${b}.o"'
ar rcs "$RA2_LIFTED_DIR/libra2_lifted.a" "$RA2_LIFTED_DIR"/obj/*.o
# aarch64
mkdir -p "$RA2_LIFTED_DIR/aarch64/obj"
printf "%s\n" "$RA2_LIFTED_DIR"/shard_*.c "$RA2_LIFTED_DIR/dispatch_table.c" | xargs -P6 -I{} bash -c \
  'f="{}"; b=$(basename "$f" .c); aarch64-linux-gnu-gcc '"$CFLAGS"' -c "$f" -o "'"$RA2_LIFTED_DIR"'/aarch64/obj/${b}.o"'
aarch64-linux-gnu-ar rcs "$RA2_LIFTED_DIR/aarch64/libra2_lifted.a" "$RA2_LIFTED_DIR"/aarch64/obj/*.o
```

两个架构共用 `lifted/` 顶层的同一套 C 源码；`lifted/aarch64/` 只放编译产物。

### 链接 runner

```bash
export RA2_BIN_DIR=/workspace/ra2-build/bin
make -C aot/runtime ARCH=x86_64 USE_SDL2=1 \
  OUT_DIR="$RA2_BIN_DIR/x86_64" OBJ_DIR="$RA2_BIN_DIR/obj-x86_64" \
  LIFTED_LIB="$RA2_LIFTED_DIR/libra2_lifted.a"
make -C aot/runtime ARCH=aarch64 USE_SDL2=1 \
  OUT_DIR="$RA2_BIN_DIR/aarch64" OBJ_DIR="$RA2_BIN_DIR/obj-aarch64" \
  LIFTED_LIB="$RA2_LIFTED_DIR/aarch64/libra2_lifted.a"
```

- **找不到 `LIFTED_LIB` 时，Makefile 会静默改用 `lifted_stub.o`**，生成的 runner 不含翻译后的游戏代码。构建后检查构建目录里没有 `lifted_stub.o`，或用 `nm` 确认有 lifted 函数。
- Makefile 不记录头文件依赖。改了头文件后用干净的 `OBJ_DIR`。
- 别人正在用共享 runner 验收时，不要覆盖它；先输出到别的 `OUT_DIR`。
- x86_64 的默认 `OUT_DIR` 是 `aot/bin`，`run_match.py` 在 `bin/x86_64/ra2_aot_runner` 不存在时会退回 `/workspace/ra2-build/bin/ra2_aot_runner`。

冒烟：`SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy <runner> --smoke`（aarch64 前加 `qemu-aarch64 -L /usr/aarch64-linux-gnu`）。只检查 SoftFloat、画面和音频，不进入对局。

## 5. 下载缓存与联机测试素材（`/workspace/ra2-dl`）

长期保留，不要删除；禁止入库。

| 路径 | 用途 |
| --- | --- |
| `game.7z`、`dl_game.log` | 官方游戏包及下载日志，重建 HTRA2Game 时免重新下载 |
| `ht/` | HTEsport 安装包及解出的目录；`ht/x_all/RA2/Map/Official/` 是联机测试用的官方地图 |
| `prefix-test2/` | 已完成 `wineboot --init` 的 Wine prefix 模板。`run_match.py --wine-prefix-template` / `RA2_WINE_PREFIX_TEMPLATE` 用它复制每局的 prefix |
| `wine-img/`、`rootfs/` | 提取 Wine 时的镜像层和根文件系统，重装时复用 |
| `HTRA2Game.sha256` | `/workspace/HTRA2Game` 的校验清单 |

联机测试命令见 [PROGRESS_ra2.md](PROGRESS_ra2.md)。

## 6. 单元测试与单人测试

```bash
make -C aot/hal test
make -C aot/hal cross-test
make -C targets/linux test
make -C targets/linux cross-test
make -C aot/runtime ctx-test
make -C aot/runtime ctx-test-aarch64
make -C aot/runtime lib-test
make -C aot/runtime lib-test-aarch64
sh aot/tools/test_bridge_all.sh
python3 lobby/test_lan_lobby.py
```

单人场景套件（Wine 和 x86_64 AOT）：

```bash
python3 aot/tools/run_solo_suite.py list
setsid nohup python3 aot/tools/run_solo_suite.py run --engine wine > /tmp/solo-wine.log 2>&1 &
python3 aot/tools/run_solo_suite.py run --engine aot-x86_64 \
  --runner /workspace/ra2-build/bin/x86_64/ra2_aot_runner ingame_menu h_key
python3 aot/tools/run_solo_suite.py analyze <work-dir>
```

单局脚本 `aot/tools/run_solo.py`、场景列表和结果文件见 [solo README](../aot/fixtures/solo/README.md)。

`stats.dmp` 字段：AFPS 平均 fps，DURA 对局时长，SPED GameSpeed，CMP 结局，OOSY 不同步次数，FINI 是否正常结束。格式见 [PROGRESS_ra2.md](PROGRESS_ra2.md#statsdmp-格式)。

## 7. 局域网大厅与 iPad 接入

### 8 槽位局域网大厅

```bash
python3 lobby/lan_lobby.py --host 0.0.0.0 --http-port 16080 --udp-port 50000
```

- 在浏览器打开 `http://<LAN_IP>:16080`。`--host` 默认 `127.0.0.1`，局域网玩家接入时必须改为 `0.0.0.0` 或宿主机的局域网 IP。可选 `--token` 启用令牌。仅在可信局域网运行。
- 预设文件默认取 `aot/fixtures/`（相对脚本位置解析），可用 `--fixture-dir` 覆盖。`--game-dir` 可提供额外地图以及 `mp.dat` / `spawner.xdp`。
- iPad：在左侧 HUD 点 **Bridge**，**Host** 填 `<LAN_IP>`，**Port** 填 `16080`。
- Windows：把 `game-client/ra2ol_win_client.ps1` 复制到游戏目录，运行：

```powershell
powershell -ExecutionPolicy Bypass -File .\ra2ol_win_client.ps1 -Server http://<LAN_IP>:16080
```

- Linux/Wine：从仓库根目录运行（首次使用先按[客户端配置](#对战端-cli-ra2ol-game)初始化）：

```bash
python3 game-client/ra2ol_game_cli.py run --transport http --lobby-url http://<LAN_IP>:16080
```

- 客户端会自动加入房间，主机设置房间后点 **Start Match**。默认 **LAN Direct** 要求玩家之间 UDP 端口互通（从 `28581` 起）；**UDP Tunnel Relay** 要求各玩家能访问大厅的 UDP 中继端口（默认 `50000`）。

### 单人对 AI 测试

- 遭遇战 fixture：`aot/fixtures/skirmish/`，地图和 spawner 放法见该目录 [README](../aot/fixtures/skirmish/README.md)。启动命令：
  `python3 lobby/lan_lobby.py --host 0.0.0.0 --http-port <port> --udp-host 0.0.0.0 --udp-port 50000 --token "$RA2OL_API_TOKEN" --fixture-dir aot/fixtures/skirmish --game-dir aot/fixtures/skirmish`
- 投递任务：`curl -X POST -H "Authorization: Bearer $RA2OL_API_TOKEN" --data-binary @aot/fixtures/skirmish/spawn_1p_skirmish_normal.ini http://127.0.0.1:<port>/api/enqueue`
  - 必须用 POST，路径错了会返回 `not_found`。
  - 换成 `_easy.ini` 或 `_hard.ini` 就是换难度。
- 也可以用 `--spawn-ini <path> --auto-enqueue`，启动时直接把这个 ini 放进队列。
- **注意 GameSpeed**：单人局 GameSpeed=0 不限帧，游戏会快好几倍。正常节奏用 1 或更高。
- 不要用 `aot/fixtures/spawn_2p_sample.ini` 跑单人：它的 Tunnel 是 `127.0.0.1`，真机上会一直黑屏等对手。

真机 iPad 可连接局域网大厅（`16080`）或 Docker 大厅（默认 `6080`）。下面以 Docker 大厅为例说明部署、鉴权和隧道要求。

### 启动 Docker 大厅

- 使用 `RA2OL_TRANSPORT=http`（默认）。默认容器部署只发布一个端口：
  - 宿主机 `NOVNC_BIND`（默认 `0.0.0.0`）:`NOVNC_PORT`（默认 `6080`）→ 容器 nginx `6080`。nginx 同时提供 noVNC 和 `/api/*`。
  - 容器内 `http_bridge.py` 固定监听 `127.0.0.1`，端口为 `BRIDGE_PORT`（默认 `6081`）；内置 Redis 固定监听 `127.0.0.1:6379`。**不要**发布 6081、6379、5900 或 6082。
  - 同一个入口也提供 noVNC，所以要同时设置 `VNC_PASSWORD`。`RA2OL_API_TOKEN` 只保护 `/api/*`。
- 在宿主机上设置随机令牌，并绑定到宿主机的局域网 IP 或 VPN 网卡 IP（替换下面的地址）：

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
- 如需不经容器直接运行桥接（令牌同样读取环境变量 `RA2OL_API_TOKEN`）：

```bash
python3 docker/http_bridge.py --bind 192.168.1.10 --port 6081 \
  --redis-host 127.0.0.1 --redis-port 6379 --queue ra2ol:launch
```

  桥接监听地址和端口只由 `--bind`（默认 `127.0.0.1`，也支持 `::1` 等 IPv6 地址）和 `--port`（默认 `6081`）决定。

### 检查网络与鉴权

用 `/api/health` 检查连通性。**不要**用 `/api/launch` 做连通性测试：它会从队列中取走任务。

```bash
LOBBY=192.168.1.10:6080

# 不带令牌：应为 401
curl -sS -o /dev/null -w '%{http_code}\n' "http://$LOBBY/api/health"

# 带令牌：应为 200，JSON 中 "ok": true、"auth": true
printf 'header = "Authorization: Bearer %s"\n' "$RA2OL_API_TOKEN" |
  curl -sS --config - "http://$LOBBY/api/health"
```

- iPad 与宿主机在同一局域网，或 iPad 已加入同一个 VPN（如 WireGuard / Tailscale）。iPad 上填 `127.0.0.1` 会连接它自己。
- iPad App 的 Bridge 设置：
  - **Host**：只填 IP 或主机名，例如 `192.168.1.10`，不要带 `http://`、端口或路径。
  - **Port**：填宿主机发布的端口，局域网大厅默认 `16080`，Docker 大厅默认 `6080`。App 初始值为 `127.0.0.1:18080`，必须修改。
  - **Token**：与局域网大厅的 `--token` 或 Docker 大厅的 `RA2OL_API_TOKEN` 相同，最多 255 字节，保存在 Keychain。建议使用十六进制令牌。
- 在 iPad 设置中允许 App 访问“本地网络”，并让 App 在前台开始轮询。
- iPad 原生客户端只发送**明文 HTTP**，不支持 HTTPS。跨不可信网络时使用加密 VPN；只提供 HTTPS 的反向代理入口不能直接供 iPad App 使用。
- 外部反向代理或隧道必须：
  - 原样转发 `Authorization` 和 `X-Token`。iPad 发送 `Authorization: Bearer <token>`；不要把令牌放进 URL 查询参数。
  - 保留 `/api/health`、`/api/launch`、`/api/done/<job_id>` 路径，不向原生客户端返回重定向。
  - 读取超时大于 55 秒（容器内 nginx 为 120 秒），请求体上限设为 16 MiB 或足够容纳 `stats.dmp`。
  - 不把响应压缩为 gzip；iPad 请求的是 `Accept-Encoding: identity`。
  - 访问日志不记录查询参数或认证请求头。
- CORS：桥接不返回 `Access-Control-*` 头，`OPTIONS` 返回 501。iPad 原生 C 客户端和 `ra2ol-game` 不受浏览器 CORS 限制，同源网页也可通过同一入口访问。若要支持跨域浏览器前端，只能在外层代理上为指定来源添加 CORS。

### 开局与结算

- iPad 已准备好游戏资源，然后在局域网大厅网页点 **Start Match**，或在 noVNC 登录 Docker 大厅并发起一局。iPad 必须收到 `spawn.ini`、`mp.dat`、`spawner.xdp` 三个文件才会开局，文件写在 App 的 `Library/Application Support/RA2/`。
- 使用包含本版本 `aot/runtime/ra2_bridge_client.c` 的 iPad App。大厅发送的 `cmd` 是 Base64；C 客户端会解码后交给运行时，见 [ARCHITECTURE.md](ARCHITECTURE.md#32-get-apilaunchtimeout25)。
- 游戏联机流量不经过 HTTP 桥接。`spawn.ini` 中的 `[Tunnel]`（`Ip`、`Port`）由大厅写入，桥接不会改写；它必须是 iPad 可达的 UDP 地址，不能是 `127.0.0.1`。仅转发 HTTP 的 TCP 隧道不会转发该 UDP 流量。
- 对局结束后确认日志中同一 `job_id` 先有 `dispatched`，后有 `completed ... rc=0`，并且大厅完成结算。再连续开一局，确认两个 `job_id` 不同。

```bash
docker compose exec lobby tail -n 50 /var/log/ra2ol/http_bridge.log
docker compose exec lobby tail -n 50 /var/log/ra2ol/shim_wrapper.log
```

### 排障

| 现象 | 检查 |
| --- | --- |
| 连接超时或被拒绝 | 检查 `NOVNC_BIND`、宿主机防火墙、VPN 路由；`NOVNC_BIND=127.0.0.1` 时 iPad 无法访问 |
| 401 | iPad 与服务端令牌不一致；令牌只放在查询参数中；外层代理丢弃了认证头 |
| 502 / 503 | 502 通常是 nginx 连不上桥接；503 通常是桥接连不上 Redis。恢复后下一次请求会重新连接 |
| 413 / 400 | 检查 `/api/done` 请求体大小（桥接上限 16 MiB），以及是否使用 `Content-Length` |
| 轮询报错 | 查看容器内 `http_bridge.log`；iPad 轮询出错后每 3 秒重试 |

桥接会关闭 30 秒没有读写的客户端连接；这不影响最长 55 秒的 `/api/launch` 长轮询。Redis 连接超时为 5 秒，单次读写超时为 65 秒。`/api/launch` 取走任务后不会重发：领取任务时若网络断开，需要重新发起对局。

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
- **大厅镜像** `ghcr.io/ntdll1/ra2cloud`：`Dockerfile` 以 `FROM ${WINE_BASE_IMAGE}` 为基础，只复制应用脚本、初始化 Wine prefix，按 `FETCH_GAME` 决定是否预取大厅/游戏文件。`docker-ghcr.yml` 构建。

`docker-ghcr.yml` 的触发：推送 `v*` 标签、手动 `workflow_dispatch`。手动输入：
- `proxy`：构建期代理，优先于 Secret `RA2OL_PROXY`。
- `fetch_game`：`auto` / `true` / `false`，默认 `auto`。`auto` 和 `true` 都是 `FETCH_GAME=1`；只有 `false` 是 `FETCH_GAME=0`。

`FETCH_GAME=1` 且没有代理时，工作流运行 `python3 docker/find_free_cn_proxy.py` 找代理；找不到就直连下载并重试。本地 Compose 用 `.env` 的 `BUILD_PROXY` 传同一个 build-arg `RA2OL_PROXY`。

两个工作流都有 `concurrency`，同分支的新运行会取消旧运行。基础镜像尚未发布时，大厅镜像工作流跳过构建（不失败）。推送凭据用 `GITHUB_TOKEN`（`contents: read`、`packages: write`）。

可选 Secrets：`RA2OL_USER` / `RA2OL_PASS`（构建期账号，会作为 BuildKit secret 传入；当前预取游戏不需要登录）、`RA2OL_PROXY`。账号密码不要写进仓库、工作流或 `.env.example`。

注意：推送到 `main` 时，相关路径的改动会触发 iOS `full` 构建或 Wine 基础镜像构建。只提交文档时，可在提交信息中加 `[skip ci]`。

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

iPad 接入时的绑定和端口注意事项见上文[局域网大厅与 iPad 接入](#7-局域网大厅与-ipad-接入)。

## 打开 noVNC 登录大厅

1. 访问 `http://<服务器IP或域名>:6080/vnc.html`。访问根路径会跳转到 `/vnc.html`。
2. 设置了 `VNC_PASSWORD` 时先输入密码。
3. 登录鸿图大厅。镜像没有预装游戏时，在首次使用弹窗点 **“从网络下载”**，等 `HTRA2Game` 解压完成。要保留下载结果，挂载 `/opt/ra2ol/prefix`。
4. 进入或创建房间并开始游戏。大厅侧不显示对局画面：`htesport.dll` 空壳拦截 `gamemd-spawn.exe`，把 `spawn.ini`、`mp.dat`、`spawner.xdp` 发给对战端。

## 对战端 CLI ra2ol-game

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

## 坑

- **不要把 `/workspace/HTRA2Game` `chmod` 成只读**：`run_match.py` 复制出的 `ddraw.ini` 也会变成只读，报 `PermissionError`。用 `/workspace/ra2-dl/HTRA2Game.sha256` 检查是否被改动：`cd /workspace/HTRA2Game && sha256sum -c /workspace/ra2-dl/HTRA2Game.sha256`（清单中的路径是 `./xxx`，要在游戏目录里执行）。
- **长回归放后台跑**：用 `setsid`/`nohup`。挂在前台命令上时，命令被中止会一起杀掉回归。
- 跨架构对局（qemu-aarch64）与别的对局并行时会饿死、不发包。0-OOS 回归要独占 CPU。
- 单局对战约占 2 核，可与轻任务并行；占满全部 CPU 的编译和 lift 单独执行，或限制进程数加 `nice`，留出至少 2 核。
- 改运行时代码后跑双架构 0-OOS 回归；改 HAL 后跑 `test` 和 `cross-test`。
- 游戏资产、baked、lifted、二进制、IPA、日志和令牌都不进仓库，也不贴到聊天里。
