#!/usr/bin/env python3
"""RA2OL 对战端 CLI 启动器（支持 HTTP 单端口模式与 Redis 模式）。

子命令:
  ra2ol-game init   交互式（或命令行参数）生成配置文件 ~/.config/ra2ol-game/config.json
  ra2ol-game check  检查大厅连接（HTTP API 或 Redis）、游戏目录、Wine 与 binkw64 空壳
  ra2ol-game run    启动对战端监听循环，收到对局后自动拉起 gamemd-spawn.exe 并回传结算
"""
import argparse
import base64
import configparser
import getpass
import gzip
import json
import os
import platform
import shlex
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_CONFIG_PATH = Path.home() / ".config" / "ra2ol-game" / "config.json"
DEFAULT_BINK_SHIM_DIR = str(SCRIPT_DIR / "wine_shims_game")

DEFAULTS = {
    "transport": "http",
    "lobby_url": "http://127.0.0.1:6080",
    "api_token": "",
    "redis_host": "127.0.0.1",
    "redis_port": 6379,
    "redis_username": "",
    "redis_password": "",
    "redis_queue": "ra2ol:launch",
    "game_dir": "",
    "work_dir": str(Path.home() / ".local" / "share" / "ra2ol-game"),
    "runner": "native" if platform.system() == "Windows" else "wine",
    "wine_bin": "/opt/wine-10.0/bin/wine",
    "prefix": str(Path.home() / ".wine-ra2ol-game"),
    "display": os.environ.get("DISPLAY", ":0"),
    "bink_stub": True,
    "bink_shim_dir": DEFAULT_BINK_SHIM_DIR,
}


def ts() -> str:
    return time.strftime("%Y-%m-%d %H:%M:%S")


def load_config(path: Path) -> dict:
    cfg = dict(DEFAULTS)
    if path.is_file():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                cfg.update(data)
        except Exception as e:
            print(f"[警告] 读取配置文件失败 ({path}): {e}", file=sys.stderr)
    return cfg


def save_config(path: Path, cfg: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def apply_overrides(cfg: dict, args: argparse.Namespace) -> dict:
    out = dict(cfg)
    mapping = [
        ("transport", "transport"),
        ("lobby_url", "lobby_url"),
        ("token", "api_token"),
        ("redis_host", "redis_host"),
        ("redis_port", "redis_port"),
        ("redis_username", "redis_username"),
        ("redis_password", "redis_password"),
        ("redis_queue", "redis_queue"),
        ("game_dir", "game_dir"),
        ("work_dir", "work_dir"),
        ("runner", "runner"),
        ("wine_bin", "wine_bin"),
        ("prefix", "prefix"),
        ("display", "display"),
        ("bink_shim_dir", "bink_shim_dir"),
    ]
    for arg_name, cfg_key in mapping:
        val = getattr(args, arg_name, None)
        if val is not None:
            out[cfg_key] = val
    bink = getattr(args, "bink_stub", None)
    if bink is not None:
        out["bink_stub"] = bink
    if out.get("lobby_url"):
        out["lobby_url"] = out["lobby_url"].rstrip("/")
    return out


def parse_spawn_summary(spawn_bytes: bytes) -> str:
    try:
        text = spawn_bytes.decode("utf-8", errors="replace")
        cp = configparser.ConfigParser(strict=False)
        cp.read_string(text)
        gid = cp.get("Settings", "GameID", fallback="?")
        tip = cp.get("Tunnel", "Ip", fallback="")
        tport = cp.get("Tunnel", "Port", fallback="")
        tunnel = f"{tip}:{tport}" if tip else "无"
        return f"GameID={gid}, 隧道={tunnel}"
    except Exception:
        return "GameID=?"


def http_request(url: str, token: str = "", method: str = "GET",
                 body_obj=None, timeout: float = 35.0):
    headers = {
        "Accept": "application/json",
        "Accept-Encoding": "gzip",
        "User-Agent": "ra2ol-game-cli/1.0",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None
    if body_obj is not None:
        data = json.dumps(body_obj, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json; charset=utf-8"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        code = resp.status
        raw = resp.read()
        if (resp.headers.get("Content-Encoding") or "").lower() == "gzip" and raw:
            raw = gzip.decompress(raw)
        return code, raw


def make_redis_client(cfg: dict):
    try:
        import redis  # type: ignore
    except ImportError:
        print("[错误] Redis 模式需要安装 python3-redis：pip install redis", file=sys.stderr)
        sys.exit(1)
    return redis.Redis(
        host=cfg["redis_host"],
        port=int(cfg["redis_port"]),
        username=cfg.get("redis_username") or None,
        password=cfg.get("redis_password") or None,
        decode_responses=False,
        socket_connect_timeout=10,
    )


def prompt_str(label: str, default: str = "") -> str:
    suffix = f" [{default}]" if default else ""
    val = input(f"{label}{suffix}: ").strip()
    return val if val else default


def prompt_secret(label: str, existing: str = "") -> str:
    hint = "（留空保持现有，输入 '-' 清空）" if existing else "（无则直接回车）"
    val = getpass.getpass(f"{label}{hint}: ").strip()
    if val == "-":
        return ""
    return val if val else existing


def cmd_init(args: argparse.Namespace) -> int:
    cfg_path = Path(args.config).expanduser()
    cfg = load_config(cfg_path)
    cfg = apply_overrides(cfg, args)

    if not args.non_interactive:
        print("=== RA2OL 对战端配置向导 ===")
        t = prompt_str("传输模式 (http=单端口HTTP推荐 / redis=直连Redis)", cfg["transport"]).lower()
        cfg["transport"] = "redis" if t == "redis" else "http"

        if cfg["transport"] == "http":
            cfg["lobby_url"] = prompt_str("大厅 HTTP/HTTPS 地址 (例如 https://xxx.example.com)", cfg["lobby_url"]).rstrip("/")
            cfg["api_token"] = prompt_secret("API 访问令牌 (RA2OL_API_TOKEN)", cfg.get("api_token", ""))
        else:
            cfg["redis_host"] = prompt_str("Redis 主机地址", cfg["redis_host"])
            cfg["redis_port"] = int(prompt_str("Redis 端口", str(cfg["redis_port"])))
            cfg["redis_username"] = prompt_str("Redis ACL 用户名 (无则回车)", cfg.get("redis_username", ""))
            cfg["redis_password"] = prompt_secret("Redis 密码", cfg.get("redis_password", ""))
            cfg["redis_queue"] = prompt_str("Redis 队列名", cfg["redis_queue"])

        cfg["game_dir"] = prompt_str("HTRA2Game 游戏目录路径", cfg.get("game_dir", ""))
        cfg["work_dir"] = prompt_str("工作日志目录", cfg["work_dir"])
        r = prompt_str("运行方式 (wine / native)", cfg["runner"]).lower()
        cfg["runner"] = "native" if r == "native" else "wine"

        if cfg["runner"] == "wine":
            cfg["wine_bin"] = prompt_str("Wine 可执行文件路径", cfg["wine_bin"])
            cfg["prefix"] = prompt_str("Wine Prefix 路径", cfg["prefix"])
            cfg["display"] = prompt_str("X11 DISPLAY (例如 :0 或 :22)", cfg["display"])
            bink_in = prompt_str("是否启用 Wine 内置 binkw64 空壳 (y/n)", "y" if cfg.get("bink_stub", True) else "n").lower()
            cfg["bink_stub"] = bink_in in ("y", "yes", "1", "true")
            if cfg["bink_stub"]:
                cfg["bink_shim_dir"] = prompt_str("binkw64 空壳目录 (含 i386-windows/binkw64.dll)", cfg["bink_shim_dir"])

    save_config(cfg_path, cfg)
    print(f"[成功] 配置已保存到：{cfg_path}（权限 600）")
    print("下一步可运行：ra2ol-game check")
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    cfg_path = Path(args.config).expanduser()
    cfg = apply_overrides(load_config(cfg_path), args)
    ok_all = True

    print(f"=== RA2OL 对战端环境自检（模式: {cfg['transport']}, 运行器: {cfg['runner']}） ===")

    # 1. Transport connectivity
    if cfg["transport"] == "http":
        url = f"{cfg['lobby_url']}/api/health"
        t0 = time.monotonic()
        try:
            code, raw = http_request(url, token=cfg.get("api_token", ""), timeout=10.0)
            ms = int((time.monotonic() - t0) * 1000)
            info = json.loads(raw.decode("utf-8"))
            if code == 200 and info.get("ok"):
                print(f"[通过] HTTP 大厅桥接连通：{url} ({ms} ms, 队列={info.get('queue')}, 待处理={info.get('queue_len')}, 鉴权={'已开启' if info.get('auth') else '无'})")
            else:
                print(f"[失败] HTTP 大厅返回异常：{code} {info}")
                ok_all = False
        except urllib.error.HTTPError as e:
            print(f"[失败] HTTP 鉴权或接口错误：{e.code} {e.reason}（请检查 --token / RA2OL_API_TOKEN）")
            ok_all = False
        except Exception as e:
            print(f"[失败] 无法连接 HTTP 大厅 ({url})：{e}")
            ok_all = False
    else:
        t0 = time.monotonic()
        try:
            r = make_redis_client(cfg)
            r.ping()
            qlen = r.llen(cfg["redis_queue"])
            ms = int((time.monotonic() - t0) * 1000)
            print(f"[通过] Redis 连通：{cfg['redis_host']}:{cfg['redis_port']} ({ms} ms, 队列={cfg['redis_queue']}, 待处理={qlen})")
        except Exception as e:
            print(f"[失败] Redis 连接或认证失败 ({cfg['redis_host']}:{cfg['redis_port']})：{e}")
            ok_all = False

    # 2. Game directory
    gdir = Path(cfg["game_dir"]).expanduser() if cfg.get("game_dir") else None
    if not gdir or not gdir.is_dir():
        print(f"[失败] 游戏目录不存在：{cfg.get('game_dir') or '(未配置)'}")
        ok_all = False
    else:
        exe_ok = (gdir / "gamemd-spawn.exe").is_file()
        dll_ok = (gdir / "HTEsport.dll").is_file() or (gdir / "htesport.dll").is_file()
        if exe_ok and dll_ok:
            print(f"[通过] 游戏目录有效：{gdir}（已找到 gamemd-spawn.exe 与 HTEsport.dll）")
        else:
            print(f"[失败] 游戏目录缺少关键文件 ({gdir})：gamemd-spawn.exe={exe_ok}, HTEsport.dll={dll_ok}")
            ok_all = False

    # 3. Wine checks
    if cfg["runner"] == "wine":
        wbin = cfg["wine_bin"]
        try:
            out = subprocess.check_output([wbin, "--version"], stderr=subprocess.STDOUT, text=True, timeout=5).strip()
            print(f"[通过] Wine 可用：{wbin} ({out})")
        except Exception as e:
            print(f"[失败] Wine 不可用 ({wbin})：{e}")
            ok_all = False

        pdir = Path(cfg["prefix"]).expanduser()
        if pdir.is_dir() and (pdir / "system.reg").is_file():
            print(f"[通过] Wine Prefix 已初始化：{pdir}")
        else:
            print(f"[警告] Wine Prefix 尚未初始化或不存在：{pdir}（首次运行前请确保已初始化）")

        if cfg.get("bink_stub", True):
            shim_dll = Path(cfg["bink_shim_dir"]).expanduser() / "i386-windows" / "binkw64.dll"
            if shim_dll.is_file():
                print(f"[通过] binkw64 空壳存在：{shim_dll}")
            else:
                print(f"[失败] 未找到 binkw64 空壳：{shim_dll}（请运行 game-client/wine_shims_game/build.sh 编译）")
                ok_all = False

            ureg = pdir / "user.reg"
            if ureg.is_file():
                txt = ureg.read_text(encoding="utf-8", errors="ignore")
                if '"binkw64"="builtin"' in txt:
                    print("[通过] Prefix 已配置 gamemd-spawn.exe 的 binkw64=builtin 覆盖")
                else:
                    print("[警告] Prefix 的 user.reg 中未检测到 binkw64=builtin，建议执行：")
                    print(f"       WINEPREFIX={shlex.quote(str(pdir))} {shlex.quote(wbin)} reg add 'HKCU\\Software\\Wine\\AppDefaults\\gamemd-spawn.exe\\DllOverrides' /v binkw64 /t REG_SZ /d builtin /f")

    print("=== 自检结束：" + ("全部通过" if ok_all else "存在未通过项") + " ===")
    return 0 if ok_all else 1


def execute_match(cfg: dict, job: dict, work_dir: Path, loaddll_log: bool, dry_run: bool, log_fn) -> tuple[int, str]:
    job_id = job.get("job_id") or f"job_{int(time.time())}"
    files = job.get("files") or {}
    gdir = Path(cfg["game_dir"]).expanduser()
    gdir.mkdir(parents=True, exist_ok=True)

    spawn_bytes = b""
    for fname in ("spawn.ini", "mp.dat", "spawner.xdp"):
        b64 = files.get(fname)
        if b64:
            raw = base64.b64decode(b64)
            (gdir / fname).write_bytes(raw)
            if fname == "spawn.ini":
                spawn_bytes = raw
            log_fn(f"已写入 {fname} ({len(raw)} 字节)")
        else:
            log_fn(f"[警告] 对局任务 {job_id} 缺少 {fname}")

    summary = parse_spawn_summary(spawn_bytes) if spawn_bytes else "无 spawn.ini"
    log_fn(f"收到对局任务 job_id={job_id}（{summary}）")

    stats_path = gdir / "stats.dmp"
    if stats_path.exists():
        try:
            stats_path.unlink()
        except OSError:
            pass

    if dry_run:
        log_fn("[演练模式] --dry-run 已启用，跳过真实启动 gamemd-spawn.exe，生成模拟 stats.dmp")
        stats_path.write_bytes(f"DRYRUN_OK_{job_id}".encode("ascii"))
        rc = 0
    else:
        log_fn(f"正在启动游戏 ({cfg['runner']})：gamemd-spawn.exe -SPAWN ...")
        t0 = time.monotonic()
        if cfg["runner"] == "native":
            cmd = [str(gdir / "gamemd-spawn.exe"), "-SPAWN"]
            proc = subprocess.run(cmd, cwd=str(gdir))
            rc = proc.returncode
        else:
            env = os.environ.copy()
            env["WINEPREFIX"] = str(Path(cfg["prefix"]).expanduser())
            env["DISPLAY"] = cfg["display"]
            env["LANG"] = "zh_CN.UTF-8"
            env["LC_ALL"] = "zh_CN.UTF-8"
            env["WINEDEBUG"] = "+loaddll" if loaddll_log else "-all"
            if cfg.get("bink_stub", True):
                env["WINEDLLPATH"] = str(Path(cfg["bink_shim_dir"]).expanduser())
            wine_log = work_dir / f"wine_{job_id}.log"
            with open(wine_log, "wb") as lf:
                proc = subprocess.run(
                    [cfg["wine_bin"], "gamemd-spawn.exe", "-SPAWN"],
                    cwd=str(gdir),
                    env=env,
                    stdout=lf,
                    stderr=subprocess.STDOUT,
                )
            rc = proc.returncode
        elapsed = int(time.monotonic() - t0)
        log_fn(f"对局结束：rc={rc}，耗时 {elapsed} 秒")

    stats_b64 = ""
    if stats_path.is_file():
        sraw = stats_path.read_bytes()
        if sraw:
            stats_b64 = base64.b64encode(sraw).decode("ascii")
            log_fn(f"已读取结算文件 stats.dmp ({len(sraw)} 字节)")
    else:
        log_fn("本局未生成 stats.dmp")

    return rc, stats_b64


def parse_redis_job(raw_bytes: bytes) -> dict:
    kv = {}
    for line in raw_bytes.decode("ascii", errors="replace").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            kv[k] = v
    files = {k: kv[k] for k in ("spawn.ini", "mp.dat", "spawner.xdp") if k in kv}
    return {
        "job_id": kv.get("job_id", ""),
        "cmd": kv.get("cmd", ""),
        "files": files,
    }


def cmd_run(args: argparse.Namespace) -> int:
    cfg_path = Path(args.config).expanduser()
    cfg = apply_overrides(load_config(cfg_path), args)

    if not cfg.get("game_dir"):
        print("[错误] 未配置 game_dir，请先运行 ra2ol-game init 或传入 --game-dir", file=sys.stderr)
        return 1

    work_dir = Path(cfg["work_dir"]).expanduser()
    work_dir.mkdir(parents=True, exist_ok=True)
    log_path = work_dir / "ra2ol_game_worker.log"

    def log_fn(msg: str) -> None:
        line = f"[{ts()}] {msg}"
        print(line, flush=True)
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(line + "\n")

    running = True

    def _stop(signum, frame):
        nonlocal running
        running = False
        log_fn(f"收到信号 {signum}，准备退出...")

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    if cfg["transport"] == "http":
        base = cfg["lobby_url"]
        token = cfg.get("api_token", "")
        log_fn(f"对战端已启动 [HTTP 模式] -> 大厅地址={base}, 游戏目录={cfg['game_dir']}, 运行器={cfg['runner']}")
        log_fn("等待大厅开局信号...")

        while running:
            try:
                code, raw = http_request(
                    f"{base}/api/launch?timeout=25",
                    token=token,
                    timeout=35.0,
                )
            except urllib.error.HTTPError as e:
                log_fn(f"[错误] HTTP 轮询返回 {e.code} {e.reason}，3 秒后重试...")
                time.sleep(3)
                continue
            except Exception as e:
                if not running:
                    break
                log_fn(f"[警告] HTTP 连接异常：{e}，3 秒后重试...")
                time.sleep(3)
                continue

            if code == 204 or not raw:
                continue

            job = json.loads(raw.decode("utf-8"))
            job_id = job.get("job_id") or f"job_{int(time.time())}"
            rc, stats_b64 = execute_match(cfg, job, work_dir, args.loaddll_log, args.dry_run, log_fn)

            try:
                http_request(
                    f"{base}/api/done/{job_id}",
                    token=token,
                    method="POST",
                    body_obj={"rc": rc, "stats_dmp": stats_b64},
                    timeout=20.0,
                )
                log_fn(f"已通过 HTTP 回传结算结果 (job_id={job_id}, rc={rc})")
            except Exception as e:
                log_fn(f"[错误] 回传结算失败 (job_id={job_id})：{e}")

            if args.once:
                break
            log_fn("等待下一局...")
    else:
        r = make_redis_client(cfg)
        r.ping()
        queue = cfg["redis_queue"]
        log_fn(f"对战端已启动 [Redis 模式] -> {cfg['redis_host']}:{cfg['redis_port']} (队列={queue}), 游戏目录={cfg['game_dir']}, 运行器={cfg['runner']}")
        log_fn("等待大厅开局信号...")

        while running:
            try:
                item = r.blpop(queue, timeout=5)
            except Exception as e:
                if not running:
                    break
                log_fn(f"[警告] Redis 异常：{e}，2 秒后重试...")
                time.sleep(2)
                continue
            if not item:
                continue

            _, raw_payload = item
            job = parse_redis_job(raw_payload)
            job_id = job.get("job_id") or f"job_{int(time.time())}"
            rc, stats_b64 = execute_match(cfg, job, work_dir, args.loaddll_log, args.dry_run, log_fn)

            done_lines = [f"rc={rc}"]
            if stats_b64:
                done_lines.append(f"stats.dmp={stats_b64}")
            done_key = f"ra2ol:done:{job_id}"
            r.rpush(done_key, ("\n".join(done_lines) + "\n").encode("ascii"))
            r.expire(done_key, 600)
            log_fn(f"已通过 Redis 回传结算结果 ({done_key}, rc={rc})")

            if args.once:
                break
            log_fn("等待下一局...")

    log_fn("对战端已退出。")
    return 0


def add_common_flags(p: argparse.ArgumentParser) -> None:
    p.add_argument("--config", default=str(DEFAULT_CONFIG_PATH), help=f"配置文件路径（默认 {DEFAULT_CONFIG_PATH}）")
    p.add_argument("--transport", choices=["http", "redis"], default=None, help="传输模式：http（推荐）或 redis")
    p.add_argument("--lobby-url", default=None, help="HTTP 模式大厅地址（如 https://my-lobby.example.com）")
    p.add_argument("--token", default=None, help="HTTP 模式 API 令牌（对应容器 RA2OL_API_TOKEN）")
    p.add_argument("--redis-host", default=None, help="Redis 主机地址")
    p.add_argument("--redis-port", type=int, default=None, help="Redis 端口")
    p.add_argument("--redis-username", default=None, help="Redis ACL 用户名（可选）")
    p.add_argument("--redis-password", default=None, help="Redis 密码（可选）")
    p.add_argument("--redis-queue", default=None, help="Redis 队列名（默认 ra2ol:launch）")
    p.add_argument("--game-dir", default=None, help="HTRA2Game 游戏目录")
    p.add_argument("--work-dir", default=None, help="日志与临时文件目录")
    p.add_argument("--runner", choices=["wine", "native"], default=None, help="运行器：wine 或 native")
    p.add_argument("--wine-bin", default=None, help="Wine 可执行文件路径")
    p.add_argument("--prefix", default=None, help="Wine Prefix 路径")
    p.add_argument("--display", default=None, help="X11 DISPLAY（如 :0 或 :22）")
    p.add_argument("--bink-stub", dest="bink_stub", action="store_true", default=None, help="启用 Wine 内置 binkw64 空壳")
    p.add_argument("--no-bink-stub", dest="bink_stub", action="store_false", help="禁用 Wine 内置 binkw64 空壳")
    p.add_argument("--bink-shim-dir", default=None, help="binkw64 空壳目录（含 i386-windows/binkw64.dll）")


def main() -> int:
    parser = argparse.ArgumentParser(prog="ra2ol-game", description="RA2OL 对战端 CLI 启动器")
    sub = parser.add_subparsers(dest="subcmd", required=True)

    p_init = sub.add_parser("init", help="交互式或通过参数生成配置文件")
    add_common_flags(p_init)
    p_init.add_argument("--non-interactive", action="store_true", help="非交互模式，直接按参数写入配置")
    p_init.set_defaults(func=cmd_init)

    p_check = sub.add_parser("check", help="自检大厅连通性、游戏目录、Wine 与 binkw64 空壳")
    add_common_flags(p_check)
    p_check.set_defaults(func=cmd_check)

    p_run = sub.add_parser("run", help="启动对战端监听并拉起对局")
    add_common_flags(p_run)
    p_run.add_argument("--once", action="store_true", help="处理完一局后自动退出")
    p_run.add_argument("--loaddll-log", action="store_true", help="开启 WINEDEBUG=+loaddll 以便核对 DLL 加载")
    p_run.add_argument("--dry-run", action="store_true", help="演练模式：不启动真实游戏，生成模拟 stats.dmp 回传")
    p_run.set_defaults(func=cmd_run)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
