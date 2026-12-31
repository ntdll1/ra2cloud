# 单人 1P 对 AI 遭遇战 fixture

用于真机测试的单人对 AI 遭遇战：有基地和 MCV，10000 资金，`UnitCount=10`，1 个 AI，无倒计时，`GameSpeed=1`（`62.5` 逻辑 fps 上限；`GameSpeed` `1..4` 每帧 `N×16 ms`，实测 `Wine` `62.50 / 31.25 / 20.85 / 15.65` fps、`aot-x86_64` `62.50 / 31.25 / 20.80 / 15.60` fps）。单人局 `GameSpeed=0` 不限帧（实测 `Wine` `679.4` fps、`aot-x86_64` `228.7` fps），快速回归用的 `GameSpeed=0` 变体保留在 `aot/tools/calib/scenarios/spawn_1p_skirmish_fast.ini`。

| 文件 | AI 难度（`[HouseHandicaps] Multi2`） |
| --- | --- |
| `spawn_1p_skirmish_easy.ini` | 2 = Easy |
| `spawn_1p_skirmish_normal.ini` | 1 = Normal |
| `spawn_1p_skirmish_hard.ini` | 0 = Hard |
| `spawn_1p_skirmish.ini` | 同 normal |

难度编号（CnCNet 约定）已由 `aot/tools/calib/calib.py diff` 在 `Wine` 与 `aot-x86_64` 双引擎实测确认：`0 = Hard`（AI 护甲 `1.2`、攻击间隔 `0.8`、建造时间 `1.28` / rules `0.8`、初始资金 `50000`），`1 = Normal`（护甲 `1.0`、攻击间隔 `1.0`、建造时间 `1.6`、初始资金 `10000`），`2 = Easy`（护甲 `0.8`、攻击间隔 `1.2`、建造时间 `1.6`、初始资金 `10000`）。

地图和 spawner 是游戏资产，**不入库**。放到 ini 旁边：

- `mp.dat`：官方 8 人图 “Yuri Submarine Pen”，sha256 `dece423f5ae0ed2df0e1e4702c3750bb5f37f970e89e3083ee3ad9d3c038fa4a`。来源：HT 资产包中的 `RA2/Map/Official/e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde`，复制并改名为 `mp.dat`。
- `spawner.xdp`：与 mock 大厅用的相同。

用 mock 大厅投递（请求体是 spawn.ini 原文，只接受 POST）：

```sh
python3 lobby/lan_lobby.py --host 0.0.0.0 --http-port <port> \
  --udp-host 0.0.0.0 --udp-port 50000 --token "$RA2OL_API_TOKEN" \
  --fixture-dir aot/fixtures/skirmish --game-dir aot/fixtures/skirmish
curl -X POST -H "Authorization: Bearer $RA2OL_API_TOKEN" \
  --data-binary @aot/fixtures/skirmish/spawn_1p_skirmish_normal.ini \
  http://127.0.0.1:<port>/api/enqueue
```

也可以启动时加 `--spawn-ini <path> --auto-enqueue`。更多说明见 [env-setup.md](../../../docs/env-setup.md#5-单人对-ai-测试mock-大厅)。
