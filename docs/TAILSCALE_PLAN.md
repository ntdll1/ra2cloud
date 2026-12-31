# Tailscale 跨网段接入方案（草案，待批准后实施）

> 状态：**纯方案草案，未安装、未部署、未实网验证**（文档对齐基准：`main` `18930f6`）。须经用户明确批准，并由用户本人完成 Tailscale 账号、ACL 策略与一次性 `tag:ra2-box` Auth Key 配置后，才可执行任何安装或接入步骤。

## 1. 目标、架构边界与安全原则

让 **iPad、Windows PC、Mac 与 Linux 宿主机（box）** 在跨网段/异地网络下通过 Tailscale 私网（`100.64.0.0/10`）稳定互联，复现局域网联机体验：

- **零协议改动**：继续沿用现有单端口 HTTP 桥接契约（`GET /api/health`、`GET /api/launch`、`POST /api/done/<job_id>`）与 CnCNet / RA2OL `spawn.ini` `[Tunnel]` UDP 中继协议。
- **严禁使用 Tailscale Funnel / Serve**：不暴露任何公网入口，仅走 Tailscale 私网 `100.64.0.0/10` 点对点或 DERP 加密隧道。iPad 桥接层（`aot/runtime/ra2_bridge_client.c`，由 `RA2BridgeSession.swift` 封装）直接基于 POSIX TCP `socket`/`connect` 发送明文 HTTP/1.1 请求，不经过 `NSURLSession`，因此即使 `Info.plist` 的 `NSAllowsLocalNetworking` 不覆盖 RFC 6598 `100.64.0.0/10` 网段，也不会触发 iOS ATS 拦截。
- **明确区分仓库内两套大厅架构**：
  1. **自建多端对战大厅（跨网段联机推荐主路径：`lobby/lan_lobby.py`）**：提供 HTTP `16080`（内置 8 槽位 Web UI + `/api/*` 定向任务派发）与本地 UDP `50000` 帧同步中继，支持 2–8 槽位（多台 iPad / Windows / Linux / Mac 真人或 AI）同房跨网段对战。
  2. **原鸿图平台远程桥接容器（可选单人远控路径：`docker/`）**：由 `docker-compose.yml` + `docker/entrypoint.sh` + `docker/http_bridge.py` 组成，通过单端口 HTTP `6080`（nginx 反代 `/` noVNC 桌面与 `127.0.0.1:6081` `/api/*` 桥接 + 容器内 Redis）远程驱动容器内的鸿图 Wine 客户端。该模式走鸿图官方大厅（`svr.htplat.com:17411`）及官方中继，**不运行本地 UDP `50000` 中继**；且 `http_bridge.py` 采用单队列 `BLPOP`（无 `client_id` 定向分发），单容器仅对应单名远程玩家的鸿图账号。
- **单向最小权限隔离**：宿主机节点统一打标签 `tag:ra2-box`；ACL 仅放行用户自有成员设备（`autogroup:member`）单向访问 `tag:ra2-box` 的指定服务端口，**严禁**放行 `tag:ra2-box` 反向访问用户个人设备的任何端口。

---

## 2. 拓扑、端口与各端衔接配置

### 2.1 服务端绑定规划（禁止暴露 `0.0.0.0` 到公网网卡）

| 部署形态 | 入口组件 | 绑定参数 / 环境变量 | 监听协议与端口 | 鉴权与关键边界说明 |
| --- | --- | --- | --- | --- |
| 自建多端大厅（主推） | `lobby/lan_lobby.py` | `--host <box-100.x> --http-port 16080 --udp-port 50000 --token "$RA2_LOBBY_TOKEN"` | TCP `16080`（Web UI + `/api/*`）<br>UDP `50000`（`[Tunnel]` 中继） | `--udp-host` 未传时自动继承 `--host <box-100.x>`；开启 `--token` 后，`GET /`（Web UI 静态页）与 `GET /api/health` 仍免鉴权以便浏览器加载页面，其余 `/api/ui/*`、`/api/launch`、`/api/done/*` 均强制校验 `Authorization: Bearer <token>`（或 `X-Token`） |
| 原鸿图桥接容器（可选） | `docker-compose.yml` / `docker/entrypoint.sh` | `NOVNC_BIND=<box-100.x>`<br>`NOVNC_PORT=6080`<br>`RA2OL_API_TOKEN=<token>`<br>`VNC_PASSWORD=<strong-pass>` | TCP `6080`（noVNC + `/api/*`） | **双重鉴权必配**：`RA2OL_API_TOKEN` 仅保护 `/api/*`（含 `/api/health`），根路径 `/` 会 302 跳转至 `/vnc.html` 远程桌面且不经 `http_bridge.py` 校验，因此接入 tailnet 时**必须**同时设置强 `VNC_PASSWORD` 并限制 `NOVNC_BIND=<box-100.x>` |

### 2.2 `lobby/lan_lobby.py` Web UI 跨网段开局必做设置

在浏览器打开 `http://<box-100.x>:16080/` 主持跨网段对局时，须注意以下 3 个与现有代码逻辑直接相关的衔接点：

1. **填入页面访问令牌**：若服务端启用了 `--token`，先展开底部 `Advanced Settings`，在 `Access Token for This Page`（`uiBearer`）填入 Token，页面才能轮询 `/api/ui/state` 与点击开局（也可在未设初始命令行 Token 时，先通过本机回环访问页面并在 `Server Token` 栏在线设置，避免命令行参数出现在多用户 `ps` 列表中）。
2. **网络模式必须切换为 `UDP Tunnel Relay`**：Web UI 的 `Network Mode` 默认值为 `LAN Direct (Default)`（点对点直连玩家各自 UDP `28581..28588`）。在单向 ACL（仅放行客户端访问 `tag:ra2-box:50000`、未放行客户端互访或盒端回连）或跨 NAT 场景下，必须展开 `UDP Tunnel Relay` 面板并将 `Network Mode` 切换为 **`UDP Tunnel Relay`**。
3. **在 `Detected LAN IP` 下拉框显式选中 `100.x.y.z`**：`lan_lobby.py` 的 `_score_lan_candidate()` 对 `100.64.0.0/10`（`-40`，标记 `cgnat/vpn`）及 `tailscale*` 虚拟网卡（`-50`）默认降权；即便浏览器通过 `Host: <box-100.x>:16080` 访问（`+25`），其综合得分仍低于宿主机物理/容器局域网网卡（如 `192.168.x.x` / `172.x.x.x`），因此下拉框第一项不会自动选中 Tailscale 地址。房主需在 `Detected LAN IP` 下拉列表中手动选择 `100.x.y.z (tailscale0, cgnat/vpn)`（或在右侧手动输入框填入 `<box-100.x>`）。
   > 后续代码优化备选（待方案获批实施时可一并提交）：当 `lan_lobby.py --host` 显式绑定为某个具体非回环单播 IPv4（如 `<box-100.x>`）时，可在 `list_lan_ips()` 中将该绑定 IP 置顶为默认候选。

### 2.3 各玩家客户端接入填写规范

- **iPad 客户端（`RA2 iPad` -> `Bridge` 设置页 `RA2BridgeSettingsViewController.swift`）**：
  表单采用 **Host / Port / Token 三栏分离校验**，切勿在 `Host` 栏粘贴带 `http://` 的完整 URL：
  - `Host`：仅填 `<box-100.x>`（纯 Tailscale IPv4 或 MagicDNS 主机名，**严禁带 `http://` 前缀、`:端口` 或 `/路径`**，否则 `RA2BridgeSettings.validateHost` 会拒绝保存）。
  - `Port`：填 `16080`（连接 `lan_lobby.py`）或 `6080`（连接 `docker/` 容器）。
  - `Token`：填服务端配置的 API Token（持久化在 iOS Keychain，`ra2_bridge_client.c` 自动附加 `Authorization: Bearer <token>`）。
  - `[Tunnel] Ip` 格式：大厅对 iPad 下发标准点分十进制 `Ip=<box-100.x>`、`Port=50000`。
- **Windows PC 客户端（`game-client/ra2ol_win_client.ps1`）**：
  将脚本放入 `HTRA2Game` 游戏目录后执行：
  ```powershell
  powershell -ExecutionPolicy Bypass -File .\ra2ol_win_client.ps1 -Server http://<box-100.x>:16080 -Token <token>
  ```
  `lan_lobby.py`（识别 PowerShell UA）与 `ra2ol_win_client.ps1`（`Convert-TunnelIpForBinkw64`）均会将 `[Tunnel] Ip=100.x.y.z` 幂等转换为大端十进制 `uint32`（`100.64.0.0/10` 对应约 `1.68×10^9`，无 32 位溢出风险），防止原版 `Binkw64.dll` 将点分 IP 截断改写为 `0.0.0.100`，同时保持 `[OtherN]` 段不变。
- **Linux / macOS Wine 对战客户端（`game-client/ra2ol_game_cli.py`）**：
  ```bash
  ./game-client/ra2ol-game check --lobby-url http://<box-100.x>:16080 --token <token>
  ./game-client/ra2ol-game run   --lobby-url http://<box-100.x>:16080 --token <token>
  ```

---

## 3. 推荐 Tailscale ACL 策略（最小权限，仅由用户在控制台配置）

在 Tailscale Admin Console 中按协议与端口精确收敛放行面（已剔除历史废弃端口 `18080`）：

```jsonc
{
  "tagOwners": {
    "tag:ra2-box": ["autogroup:admin"]
  },
  "acls": [
    {
      // 允许用户自有设备访问 tag:ra2-box 的自建大厅 HTTP (16080)
      // 如需同时使用 docker/ 鸿图桥接容器，再按需加入 "tag:ra2-box:6080"
      "action": "accept",
      "proto": "tcp",
      "src": ["autogroup:member"],
      "dst": [
        "tag:ra2-box:16080"
      ]
    },
    {
      // 允许用户自有设备访问 tag:ra2-box 的 CnCNet/RA2OL UDP 帧同步中继 (50000)
      "action": "accept",
      "proto": "udp",
      "src": ["autogroup:member"],
      "dst": [
        "tag:ra2-box:50000"
      ]
    }
  ]
}
```

- **单向访问红线**：严禁添加任何 `"src": ["tag:ra2-box"]` 访问 `"autogroup:member"` 的规则。
- **SSH 默认关闭**：不开启 Tailscale SSH，也不在 ACL 中对 `tag:ra2-box` 放行 `22` 端口（除非用户另有独立运维需求）。

---

## 4. 密钥安全与合规红线

1. **Tailscale Auth Key 属性要求**：必须在 Tailscale Admin Console 生成 **`Reusable = false`（一次性）、`Ephemeral = true`（临时节点）、`Pre-authorized = true`、`Tags = tag:ra2-box`** 的受限密钥。
2. **严禁落盘或入库**：`TS_AUTHKEY`、`RA2_LOBBY_TOKEN`、`RA2OL_API_TOKEN` 与 `VNC_PASSWORD` 仅允许通过受控环境变量或密钥管理器注入；**绝对禁止**写入 Git 仓库、`.git/config`、启动脚本、构建镜像层、测试日志或粘贴到聊天频道中。
3. **用后即焚与多用户隔离**：`tailscale up` 完成后立即在当前会话 `unset TS_AUTHKEY`；在多人共用机器上运行 `lan_lobby.py` 时，优先通过本机回环调 `/api/ui/config` 注入 `token`（或后续扩展环境变量读取），避免明文 Token 暴露在 `ps aux` 命令行中。

---

## 5. 前置条件核查与批准后实施步骤（当前未执行）

### 5.1 本机（Linux box）内核前置条件只读核查结论

已在**不安装任何软件包、不改动任何系统配置**的前提下完成只读核查：
- 字符设备 `/dev/net/tun` 已就绪（`crw-rw-rw- 10, 200`）；
- `sudo` 具备完整 `CAP_NET_ADMIN` 能力（`CapEff: 000001ffffffffff`）。
- **结论**：若方案获用户批准，本机可直接运行标准内核态 `tailscaled`（原生 `tailscale0` 网卡，完整支持 TCP `16080` 与入站 UDP `50000` 绑定转发），无需退化到入站 UDP 受限的 `--tun=userspace-networking` 模式（第三方无 `/dev/net/tun` 的受限容器仍需规避或单独实测 UDP 入站可行性）。

### 5.2 阶段 A：用户侧准备（仅用户本人操作）
1. 登录 Tailscale Admin Console，配置第 3 节 `tagOwners` 与 `acls`（若需用 `docker/` 容器再将 `tag:ra2-box:6080` 加入 TCP 白名单）。
2. 在参与联机的 iPad、Windows PC / Mac 上安装并登录同一 tailnet 的 Tailscale 客户端（iPad 首次开启需系统授权添加 VPN 配置）。
3. 生成一次性、`Ephemeral`、绑定 `tag:ra2-box` 的 Auth Key，通过安全环境变量通道提供。

### 5.3 阶段 B：宿主机接入与大厅绑定（严禁在获批前执行）
1. 安装并启动内核态 `tailscaled`，使用最小权限参数注册节点：
   ```bash
   tailscale up --auth-key="$TS_AUTHKEY" --advertise-tags=tag:ra2-box --accept-routes=false --ssh=false
   unset TS_AUTHKEY
   ```
2. 获取分配的 `<box-100.x>`（`tailscale ip -4`），显式绑定该私网 IP 启动大厅：
   - 自建多端大厅：
     ```bash
     python3 lobby/lan_lobby.py --host <box-100.x> --http-port 16080 --udp-port 50000
     ```
     随后在本机通过 `/api/ui/config` 或 Web UI `Advanced Settings` 设置访问 Token。
   - 或原鸿图容器（按需）：以 `NOVNC_BIND=<box-100.x> RA2OL_API_TOKEN=... VNC_PASSWORD=... docker compose up -d lobby` 启动。

### 5.4 阶段 C：跨网段联机验收清单（待获批部署后实测）
1. **链路与延迟核验**：`tailscale status` 确认宿主机在线且带 `tag:ra2-box`；从 iPad / Windows 侧执行 `tailscale ping <box-100.x>`，确认是否打洞直连（Direct）或走 DERP 中继，记录稳态 RTT（RA2 锁步帧同步建议 RTT `< 80 ms`）。
2. **端口隔离与鉴权核验**：确认宿主机公网/物理网卡未暴露未鉴权端口；不带 Token 请求 `http://<box-100.x>:16080/api/launch` 返回 `401 unauthorized`。
3. **双端配对与 0-OOS 实局验收**：
   - iPad `Bridge` 页填 `Host=<box-100.x>`、`Port=16080`、`Token=<token>` 并开启轮询；
   - Windows 运行 `ra2ol_win_client.ps1 -Server http://<box-100.x>:16080 -Token <token>`；
   - Web UI 确认两端均出现在 `Connected Clients`，切换 `Network Mode = UDP Tunnel Relay`、选中 `100.x.y.z` 后点击 `Start Match`；
   - 核验 `Live UDP Relay Statistics` 双端均完成注册且 `Forwarded > 0`、`Dropped = 0`，实局对战无 OOS 弹窗，正常结算后两端 `POST /api/done/<job_id>` 均回传非空 `stats_dmp`（`result_ok=true`）。

---

## 6. 风险与注意事项

- **对称型 NAT 与 DERP 中继抖动**：若移动蜂窝网络或企业防火墙两侧均为严格对称型 NAT 导致 WireGuard 打洞失败，UDP `50000` 帧同步包将退化为经 Tailscale DERP TCP 中继转发，RTT 抖动可能引起局内锁步卡顿；建议优先在至少一端具备可打洞 NAT（家庭宽带/常见 Wi-Fi）的环境下实测。
- **iOS 单活跃 VPN 与桌面代理软件冲突**：iPadOS 同一时刻仅允许一个系统 VPN 隧道处于连接态（开启 Tailscale 时会断开其他代理 VPN）；Windows / macOS 若同时运行 Clash / Mihomo 等 TUN 或 Fake-IP 代理，必须将 `100.64.0.0/10`（及 `*.ts.net`）加入直连绕行规则，防止连接被劫持至 `198.18.0.0/15`。
- **客户端自动标识依赖独立源 IP**：iPad `ra2_bridge_client.c` 轮询 `GET /api/launch` 时不携带显式 `client_id` 参数，`lan_lobby.py` 按 TCP 来源地址自动注册为 `auto-<source_ip>`。标准 Tailscale 每台设备拥有唯一 `100.x` 地址，多台 iPad 同房不会冲突；但切勿在多台 iPad 前方经过同一台做源地址伪装（SNAT/Masquerade）的子网路由节点接入，否则会因源 IP 相同而共享同一客户端槽位。
- **容器/环境重建幂等性**：宿主机重启或重建清空 `/var/lib/tailscale` 后，因节点采用 `Ephemeral = true`，旧节点会自动从 tailnet 过期清理，不会残留僵尸设备，重新注入一次性 Auth Key 即可恢复。
