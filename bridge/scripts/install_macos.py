"""Install or upgrade the real-device HomeKit bridge as a per-user LaunchAgent."""

import argparse
import fcntl
import ipaddress
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:
    raise SystemExit("请使用 Python 3.11 或更新版本运行安装脚本。") from None

LABEL = "io.github.phowx.mi-homekit-bridge"
ROOT = Path(__file__).resolve().parents[1]
CODE_PATHS = ("mi_bridge", "vendor", "run_bridge.py")
DATA_PATHS = ("config.toml", "cloud-session.json", "tokens.env")


def private_write(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            file.write(data)
            file.flush()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def private_directory(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.stat().st_mode & 0o077:
        raise ValueError(f"目录权限需为 700：{path}")


def launchctl(*arguments, check=True, quiet=False):
    return subprocess.run(
        ["/bin/launchctl", *arguments], check=check,
        stdout=subprocess.DEVNULL if quiet else None,
        stderr=subprocess.DEVNULL if quiet else None,
    )


def bootstrap(domain, plist):
    for _ in range(3):
        if launchctl("bootstrap", domain, str(plist), check=False, quiet=True).returncode == 0:
            return
        time.sleep(0.3)
    launchctl("bootstrap", domain, str(plist))


def fresh_config(original, address):
    before, section, after = original.partition("[bridge]\n")
    if not section:
        raise ValueError("配置缺少 [bridge]")
    bridge, next_section, remainder = after.partition("\n[")
    bridge = re.sub(r"^[ \t]*#?[ \t]*address[ \t]*=.*$", "", bridge, flags=re.MULTILINE)
    return f'{before}{section}address = "{address}"\n{bridge}{next_section}{remainder}'


def prepare(stage, bundle, address):
    for folder in ("mi_bridge", "vendor"):
        shutil.copytree(ROOT / folder, stage / folder, ignore=shutil.ignore_patterns("__pycache__"))
    shutil.copyfile(ROOT / "scripts" / "run_macos_bridge.py", stage / "run_bridge.py")
    config = (bundle / "config.toml").read_text()
    if address is not None:
        config = fresh_config(config, address)
    devices = tomllib.loads(config).get("devices", [])
    if not devices or any(device["backend"] not in ("cloud", "lan") for device in devices):
        raise ValueError("LaunchAgent 配置必须包含真实设备，且不能包含模拟设备")
    private_write(stage / "config.toml", config.encode())
    for filename in DATA_PATHS[1:]:
        source = bundle / filename
        if filename != "cloud-session.json" or source.is_file():
            private_write(stage / filename, source.read_bytes())
    return len(devices)


def replace_files(updates, runtime, previous, rollback):
    for source in updates:
        target = runtime / source.name
        if target.exists():
            backup = previous / source.name
            target.rename(backup)
            rollback.callback(backup.rename, target)
        source.rename(target)
        if target.is_dir():
            rollback.callback(shutil.rmtree, target)
        else:
            rollback.callback(target.unlink, missing_ok=True)


def install(library, bundle=None, address=None):
    upgrade = bundle is None
    runtime = library / "Application Support" / "MiHomeKitBridge"
    logs = library / "Logs" / "MiHomeKitBridge"
    plist = library / "LaunchAgents" / f"{LABEL}.plist"
    private_directory(runtime)
    with (runtime / ".install.lock").open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return install_locked(runtime, logs, plist, upgrade, bundle or runtime, address)


def install_locked(runtime, logs, plist, upgrade, bundle, address):
    if upgrade:
        if not plist.is_file() or not (runtime / "config.toml").is_file():
            raise ValueError("找不到现有安装，请先提供配置目录和 --address")
    elif plist.exists() or (runtime / "config.toml").exists():
        raise ValueError("已有安装，请使用 --upgrade 保留现有配置和配对状态")

    python = runtime / ".venv" / "bin" / "python"
    domain = f"gui/{os.getuid()}"
    job = f"{domain}/{LABEL}"
    with tempfile.TemporaryDirectory(prefix=".install-", dir=runtime) as temporary:
        stage = Path(temporary)
        count = prepare(stage, bundle, address)
        if not python.is_file():
            subprocess.run([sys.executable, "-m", "venv", str(runtime / ".venv")], check=True)
        subprocess.run([str(python), "-m", "pip", "--disable-pip-version-check", "install",
                        "-r", str(ROOT / "requirements.txt")], check=True)
        subprocess.run([str(python), "-B", str(stage / "run_bridge.py"), "manage", "catalog"],
                       stdout=subprocess.DEVNULL, check=True)

        loaded = launchctl("print", job, check=False, quiet=True).returncode == 0
        if loaded:
            launchctl("bootout", job)
        try:
            previous = stage / "previous"
            previous.mkdir()
            with ExitStack() as rollback:
                names = CODE_PATHS if upgrade else CODE_PATHS + tuple(name for name in DATA_PATHS if (stage / name).is_file())
                replace_files((stage / name for name in names), runtime, previous, rollback)
                if not upgrade:
                    install_agent(runtime, logs, plist, python)
                    rollback.callback(plist.unlink, missing_ok=True)
                    launchctl("enable", job)
                if loaded or not upgrade:
                    bootstrap(domain, plist)
                rollback.pop_all()
        except (OSError, subprocess.CalledProcessError):
            if loaded:
                bootstrap(domain, plist)
            raise
    return count, loaded or not upgrade


def install_agent(runtime, logs, plist, python):
    private_directory(logs)
    plist.parent.mkdir(exist_ok=True)
    logfile = logs / "bridge.log"
    logfile.touch(mode=0o600, exist_ok=True)
    logfile.chmod(0o600)
    private_write(plist, plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": [str(python), "-u", str(runtime / "run_bridge.py")],
        "WorkingDirectory": str(runtime),
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 10,
        "StandardOutPath": str(logfile),
        "StandardErrorPath": str(logfile),
        "Umask": 0o077,
    }))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("bundle", nargs="?", type=Path, help="真实配件配置、米家会话及 tokens.env 所在目录")
    mode.add_argument("--upgrade", action="store_true", help="更新现有后台并保留配置、配对数据和启停状态")
    parser.add_argument("--address", type=ipaddress.IPv4Address, help="首次安装时 Mac 的局域网 IPv4 地址")
    args = parser.parse_args()
    if args.upgrade == bool(args.address):
        parser.error("首次安装需要 --address，--upgrade 沿用现有配置")
    try:
        count, running = install(Path.home() / "Library", args.bundle, args.address)
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"安装失败：{exc}\n")
    print(f"已部署 {count} 个真实配件。桥接后台{'已启动' if running else '保持停止'}。")


if __name__ == "__main__":
    main()
