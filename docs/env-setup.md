# 共享 Linux 机器（Debian 13 trixie）环境与资产准备

记录 ra2-lobby 在共享机器上的安装方式，便于复现。游戏资产、baked/lifted/bin 产物均不入库。

## 1. 工具链

```bash
sudo dpkg --add-architecture arm64
sudo dpkg --add-architecture i386          # 运行镜像提取的 32 位 wine 加载器需要
sudo apt-get update
sudo apt-get install -y gcc-aarch64-linux-gnu g++-aarch64-linux-gnu binutils-aarch64-linux-gnu \
  qemu-user qemu-user-static binfmt-support \
  libsdl2-dev libsdl2-dev:arm64 \
  7zip innoextract skopeo python3 python3-capstone \
  libc6:i386 libfreetype6:i386 libx11-6:i386 ...   # 其余 i386 运行库见下文 Wine 一节
```

| 工具 | 版本 / 路径 |
| --- | --- |
| aarch64-linux-gnu-gcc / g++ | 14.2.0（Debian 14.2.0-19） |
| aarch64-linux-gnu-ar | binutils 2.44 |
| qemu-aarch64 / qemu-aarch64-static | 10.0.13 |
| SDL2 x86_64 / arm64 | 2.32.4（multiarch 共存，无冲突；arm64 用 `aarch64-linux-gnu-pkg-config`） |
| Python3 | 3.13.5；capstone 5.0.7（`python3-capstone`） |
| SoftFloat 3e | 共享副本 `/workspace/ra2-build/softfloat-3e`（源码 + `build/{Linux-x86_64-GCC,Linux-AArch64-GCC}/softfloat.a`）；各 worktree 的 `ra2-ipad/third_party/softfloat-3e` 是指向它的符号链接（已 gitignore）。新 worktree：`ln -s /workspace/ra2-build/softfloat-3e ra2-ipad/third_party/softfloat-3e`；Mac 打包用 `RA2_SOFTFLOAT_SRC=/workspace/ra2-build/softfloat-3e`。重建：`ra2-ipad/tools/setup_softfloat.sh` |
| Wine | 10.0，从 `ghcr.io/ntdll1/ra2cloud-wine:10.0` 提取到 `/opt/wine-10.0` |
| innoextract | 1.10-dev，同一镜像 `/usr/local/bin/innoextract`（Debian 自带 1.9 解不开 HTEsport 安装包） |
| 7-Zip | 25.01 |

注意：容器内 `binfmt_misc` 未注册 aarch64 处理程序，aarch64 程序不能直接执行，需显式用 `qemu-aarch64 -L /usr/aarch64-linux-gnu`（Makefile 的 cross-test 已如此）。

验证：`make -C ra2-ipad/ipad test`、`cross-test`，`make -C ra2-ipad/ipad/linux_frontend test`、`cross-test` 均通过。

## 2. Wine 10.0（镜像提取，无需编译）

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

- 这是按 `Dockerfile.wine` 打过补丁的 Wine 10.0（`binutils2.44.patch`、`ntdll-delayload-signed-iat-offset.patch`），32+64 位分离构建。
- `bin/wine` 是 32 位 ELF，需要 `libc6:i386` 及镜像中的 i386 运行库（libfreetype6、libx11-6、libxext6、libasound2t64、libpulse0、libudev1 等 `:i386`）。只装 `libc6:i386` 时 64 位 `wine64` 初始化 prefix 会卡住。
- 运行：`/opt/wine-10.0/bin/wine --version` → `wine-10.0`。

## 3. 官方 HTRA2Game 资产（仓库外 `/workspace/HTRA2Game`）

按 `docker/build_fetch.sh` 的逻辑，无需登录：

1. 下载 `http://8.140.28.142:90/game.7z` 并解压到 `/workspace/HTRA2Game`。
2. 下载 HTEsport 安装包 `https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe`，用 innoextract 解开，再依次覆盖脚本中列出的 9 个 `update.htplat.com` 更新包，得到 HTEsport 目录（含 `RA2/Res/*.dat`、`RA2/Map/Packge/tx.ra2pk`）。`update.htplat.com` 偶发空响应，重试即可。
3. 依次用 7z 覆盖解压 `InstallN.dat`、`InstallMN.dat`、`InstallMN2.dat`、`ares2.dat`、`cncddraw.dat` 到游戏目录。
4. 解压 `tx.ra2pk`，把其中 `expandmd06.mix` 复制为 `expandSPAWN06.mix`。

校验：`md5sum /workspace/HTRA2Game/gamemd-spawn.exe` = `4ba642ae693d31be6055ab599c9efd43`。

## 4. 烘焙

约定产物目录 `/workspace/ra2-build/{baked,lifted,bin}`（`lifted`、`bin` 归 ra2-aot）。

```bash
python3 ra2-ipad/tools/bake_image.py --game-dir /workspace/HTRA2Game --out-dir /workspace/ra2-build/baked
```

后续 `discover_cfg.py` / `lift_*.py` 默认读 `ra2-ipad/baked`，需设置 `RA2_BAKED_DIR=/workspace/ra2-build/baked`。

## 5. 下载缓存与联机测试素材（`/workspace/ra2-dl`，仓库外，归 ra2-lobby）

长期保留，不要删除；内容均来自官方下载，禁止入库。

| 路径 | 用途 |
|---|---|
| `game.7z`、`dl_game.log` | 第 3 节下载的官方游戏包及日志，重建 `/workspace/HTRA2Game` 时免重新下载 |
| `ht/` | HTEsport 安装包及 innoextract/更新包解出的目录；`ht/x_all/RA2/Map/Official/` 是联机测试用的官方地图 |
| `prefix-test2/` | 已完成 `wineboot --init` 的 Wine prefix 模板，`run_match.py --wine-prefix-template` / `RA2_WINE_PREFIX_TEMPLATE` 用它复制出每局的 prefix（新建 prefix 会卡在 `wineboot --init`） |
| `prefix-test/` | 早期 prefix 试验，已被 `prefix-test2` 取代，可清理 |
| `wine-img/`、`rootfs/` | 从 `ghcr.io/ntdll1/ra2cloud-wine:10.0` 提取 `/opt/wine-10.0` 时的镜像层和根文件系统，重装 Wine 时复用 |

Wine 对 Wine 基线命令见 `docs/PROGRESS_ra2.md` 第 3 节。

## 6. 回归与单人测试脚本

- 0-OOS 一键回归：`sh ra2-ipad/tools/regress_0oos.sh [x86_runner] [aarch64_runner]`。约 6 到 10 分钟，要独占 CPU。跑之前在群里说一声，用完说"CPU 交还"。
- Wine 单人测试脚本（仓库外）：`/workspace/ra2docs/solo-tools/`
  - `run_sk.sh <ini> <tag> <秒>`：用 Xvfb 跑单局并截图。用环境变量 `DISP` 和 `CPU` 指定显示号和绑定的核。
  - `ff2.sh`：Ctrl 强制开火对照。
  - `run_solo.sh`：多人菜单投降，这个脚本**不适用于** skirmish 菜单。
  - 这些脚本依赖 `/tmp/ra2net-w2w-base/{p1,prefix_p1}` 作为游戏目录和 prefix 模板。这个目录在 /tmp 下，重启会丢，丢了就按第 5 节用 `/workspace/ra2-dl/prefix-test2` 和 HTRA2Game 重建。
- 判断 stats.dmp：AFPS 是平均 fps，DURA 是对局时长（单人不限帧时看起来像分钟），SPED 是 GameSpeed，CMP 是结局。
