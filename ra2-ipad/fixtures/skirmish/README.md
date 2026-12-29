# 单人 1P 对 AI 遭遇战 fixture

用于真机测试的单人对 AI 遭遇战：有基地和 MCV，10000 资金，`UnitCount=10`，1 个 AI，无倒计时，`GameSpeed=1`（约 45 逻辑 fps 上限）。单人局 `GameSpeed=0` 不限帧，游戏会快好几倍。

| 文件 | AI 难度（`[HouseHandicaps] Multi2`） |
| --- | --- |
| `spawn_1p_skirmish_easy.ini` | 2 = Easy |
| `spawn_1p_skirmish_normal.ini` | 1 = Normal |
| `spawn_1p_skirmish_hard.ini` | 0 = Hard |
| `spawn_1p_skirmish.ini` | 同 normal |

难度编号按 CnCNet 约定，**未实测验证**。

地图和 spawner 是游戏资产，**不入库**。放到 ini 旁边：

- `mp.dat`：官方 8 人图 “Yuri Submarine Pen”，sha256 `dece423f5ae0ed2df0e1e4702c3750bb5f37f970e89e3083ee3ad9d3c038fa4a`。来源：HT 资产包中的 `RA2/Map/Official/e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde`，复制并改名为 `mp.dat`。
- `spawner.xdp`：与 mock 大厅用的相同。

用 mock 大厅投递（请求体是 spawn.ini 原文，只接受 POST）：

```sh
python3 ra2-ipad/tools/mock_lobby_harness.py --host 0.0.0.0 --http-port <port> \
  --udp-host 0.0.0.0 --udp-port 50000 --token "$RA2OL_API_TOKEN" \
  --fixture-dir ra2-ipad/fixtures/skirmish --game-dir ra2-ipad/fixtures/skirmish
curl -X POST -H "Authorization: Bearer $RA2OL_API_TOKEN" \
  --data-binary @ra2-ipad/fixtures/skirmish/spawn_1p_skirmish_normal.ini \
  http://127.0.0.1:<port>/api/enqueue
```

也可以启动时加 `--spawn-ini <path> --auto-enqueue`。更多说明见 [IPAD_LAN_CHECKLIST.md](../../../docs/IPAD_LAN_CHECKLIST.md#5-单人对-ai-测试mock-大厅)。
