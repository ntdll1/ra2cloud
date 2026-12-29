# 1P vs AI skirmish fixtures

PvE skirmish for real-device testing: bases with an MCV, 10000 credits, 1 AI, no countdown, GameSpeed=1 (capped at ~45 logic fps; GameSpeed=0 is uncapped in 1P and the game runs many times too fast).

| File | AI level (`[HouseHandicaps] Multi2`) |
|---|---|
| `spawn_1p_skirmish_easy.ini` | 2 = Easy |
| `spawn_1p_skirmish_normal.ini` | 1 = Normal |
| `spawn_1p_skirmish_hard.ini` | 0 = Hard |
| `spawn_1p_skirmish.ini` | same as normal |

The map and spawner are game assets and are **not** in the repo. Put them next to the ini files:

- `mp.dat`: official 8-player map "Yuri Submarine Pen",
  sha256 `dece423f5ae0ed2df0e1e4702c3750bb5f37f970e89e3083ee3ad9d3c038fa4a`. Source: `RA2/Map/Official/e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde` from the HT asset bundle, copied and renamed to `mp.dat`.
- `spawner.xdp`: same as the mock-lobby kit (`9969415a…`).

Usage with the mock lobby (raw spawn.ini body, POST only):

```sh
python3 ra2-ipad/tools/mock_lobby_harness.py --host 0.0.0.0 --http-port <port> \
  --udp-host 0.0.0.0 --udp-port 50000 --token "$RA2OL_API_TOKEN" \
  --fixture-dir ra2-ipad/fixtures/skirmish --game-dir ra2-ipad/fixtures/skirmish
curl -X POST -H "Authorization: Bearer $RA2OL_API_TOKEN" \
  --data-binary @ra2-ipad/fixtures/skirmish/spawn_1p_skirmish_normal.ini \
  http://127.0.0.1:<port>/api/enqueue
```
