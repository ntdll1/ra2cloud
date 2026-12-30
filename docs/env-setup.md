# 共享 Linux 机器（Debian 13 trixie）环境与资产准备

共享机器上的安装与重建步骤。游戏资产、baked / lifted / bin 产物都不入库。

2026-12-30 又换过一台机器，本轮状态见 [HANDOFF.md](HANDOFF.md)。`1db6801` 改了 `lift_c.py`，旧的 lifted 种子不再匹配。

上一台机器的状态（2026-12-29）：工具链、`/opt/wine-10.0`、`/workspace/HTRA2Game`、`/workspace/ra2-build/{baked,lifted,bin,softfloat-3e}`、`/workspace/ra2-dl`（含 `prefix-test2`）都已恢复。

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
- 各 worktree 的 `ra2-ipad/third_party/softfloat-3e` 是指向共享副本的符号链接（已 gitignore）。新 worktree：`ln -s /workspace/ra2-build/softfloat-3e ra2-ipad/third_party/softfloat-3e`。
- 重建：`ra2-ipad/tools/setup_softfloat.sh [x86_64|aarch64|all]`。目录不存在时它会 `git clone --depth 1` 上游最新版。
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
python3 ra2-ipad/tools/bake_image.py --game-dir /workspace/HTRA2Game --out-dir "$RA2_BAKED_DIR"

python3 ra2-ipad/tools/discover_cfg.py
python3 ra2-ipad/tools/lift_c.py
python3 ra2-ipad/tools/lift_imm.py
python3 ra2-ipad/tools/lift_missing.py     # 必须在 lift_imm.py 之后，否则跳转表不闭合
```

- `discover_cfg.py` / `lift_*.py` 默认读写 `ra2-ipad/baked` 和 `ra2-ipad/lifted`，所以要设 `RA2_BAKED_DIR`、`RA2_LIFTED_DIR`。
- lifted 可以不重新生成：draft release 有种子（asset 965069143，`ra2-lifted-08caebf.tar.zst`）。种子里的 `SEED_KEY.txt` 与当前的 exe/dll md5、capstone 版本和 6 个工具脚本一致时直接使用（比较时忽略 `base_commit=` 行）。新机器已这样恢复，共 64 个分片。

当前 baked 的 sha256：
- `gamemd_baked.bin`：`29c0e3394379e19571ca022475caf7b81038b7d8e856b17ae536c6067c4689fa`
- `htesport_baked.bin`：`88d7df2d966197243b96cb2642ee7bc30e37e2a77636cf7af07b29789576cf17`

### 编译 lifted 分片

```bash
cd ra2-ipad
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
make -C ra2-ipad/runtime ARCH=x86_64 USE_SDL2=1 \
  OUT_DIR="$RA2_BIN_DIR/x86_64" OBJ_DIR="$RA2_BIN_DIR/obj-x86_64" \
  LIFTED_LIB="$RA2_LIFTED_DIR/libra2_lifted.a"
make -C ra2-ipad/runtime ARCH=aarch64 USE_SDL2=1 \
  OUT_DIR="$RA2_BIN_DIR/aarch64" OBJ_DIR="$RA2_BIN_DIR/obj-aarch64" \
  LIFTED_LIB="$RA2_LIFTED_DIR/aarch64/libra2_lifted.a"
```

- **找不到 `LIFTED_LIB` 时，Makefile 会静默改用 `lifted_stub.o`**，生成的 runner 不含翻译后的游戏代码。构建后检查构建目录里没有 `lifted_stub.o`，或用 `nm` 确认有 lifted 函数。
- Makefile 不记录头文件依赖。改了头文件后用干净的 `OBJ_DIR`。
- 别人正在用共享 runner 验收时，不要覆盖它；先输出到别的 `OUT_DIR`。
- x86_64 的默认 `OUT_DIR` 是 `ra2-ipad/bin`，`run_match.py` 在 `bin/x86_64/ra2_aot_runner` 不存在时会退回 `/workspace/ra2-build/bin/ra2_aot_runner`。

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

## 6. 单人测试脚本

旧机器的 `/workspace/ra2docs/solo-tools/`（`run_sk.sh`、`ff2.sh`、`run_solo.sh`）已丢失，需要重写。已知用法：
- `run_sk.sh <ini> <tag> <秒>`：用 Xvfb 跑单局并截图，环境变量 `DISP`、`CPU` 指定显示号和绑定的核。
- `ff2.sh`：框选后按住 Ctrl 点地面强制开火，用于灰熊对照。
- `run_solo.sh`：多人菜单投降，不适用于 skirmish 菜单。

`stats.dmp` 字段：AFPS 平均 fps，DURA 对局时长，SPED GameSpeed，CMP 结局，OOSY 不同步次数，FINI 是否正常结束。格式见 [PROGRESS_ra2.md](PROGRESS_ra2.md#statsdmp-格式)。

## 坑

- **不要把 `/workspace/HTRA2Game` `chmod` 成只读**：`run_match.py` 复制出的 `ddraw.ini` 也会变成只读，报 `PermissionError`。用 `/workspace/ra2-dl/HTRA2Game.sha256` 检查是否被改动：`cd /workspace/HTRA2Game && sha256sum -c /workspace/ra2-dl/HTRA2Game.sha256`（清单中的路径是 `./xxx`，要在游戏目录里执行）。
- **长回归放后台跑**：用 `setsid`/`nohup`。挂在前台命令上时，命令被中止会一起杀掉回归。
- 跨架构对局（qemu-aarch64）与别的对局并行时会饿死、不发包。0-OOS 回归要独占 CPU。
