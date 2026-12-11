"""Run the bridge and inspect devices before adding them to Apple Home."""

import argparse
import asyncio
import json
import logging
import os
import signal
import sys
from pathlib import Path

from pyhap.accessory import Bridge
from pyhap.accessory_driver import AccessoryDriver
from pyhap.const import HAP_SERVER_STATUS

from . import management
from .accessories import MiotAccessory
from .backends import DeviceError, LanDevice
from .config import load_config


class Driver(AccessoryDriver):
    def get_characteristics(self, char_ids):
        result = super().get_characteristics(char_ids)
        for entry in result["characteristics"]:
            accessory = self.accessory.accessories.get(entry["aid"])
            if accessory and accessory.missing:
                char = accessory.iid_manager.get_obj(entry["iid"])
                if any(accessory.characteristics[name] is char for name in accessory.missing):
                    entry.pop("value", None)
                    entry["status"] = HAP_SERVER_STATUS.SERVICE_COMMUNICATION_FAILURE
        return result


def make_driver(config, advertise=True):
    config.state_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.name == "posix" and config.state_dir.stat().st_mode & 0o077:
        raise ValueError(f"HomeKit 配对目录权限过宽，请设置 chmod 700：{config.state_dir}")
    driver = Driver(
        loop=asyncio.get_running_loop(), port=config.port, address=config.address,
        persist_file=str(config.state_dir / "homekit.state"), advertise=advertise,
    )
    bridge = Bridge(driver, config.name)
    for spec in config.devices:
        bridge.add_accessory(MiotAccessory(driver, spec, config.state_dir))
    driver.add_accessory(bridge)
    return driver


async def run_bridge(config, publish_pairing=False):
    if not config.devices:
        raise ValueError("至少配置一个 [[devices]]")
    driver = make_driver(config)
    pairing_file = config.state_dir / management.PAIRING_FILE
    if publish_pairing:
        pairing_file.unlink(missing_ok=True)
    loop = asyncio.get_running_loop()
    halt = asyncio.Event()
    registered = []
    for signum in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(signum, halt.set)
            registered.append(signum)
        except NotImplementedError:
            break
    try:
        await driver.async_start()
        try:
            if publish_pairing and not driver.state.paired:
                try:
                    management.configure_pairing(config, driver)
                except OSError as exc:
                    logging.warning("无法保存给管理界面使用的配对信息：%s", exc)
            await halt.wait()
        finally:
            await driver.async_stop()
    finally:
        if publish_pairing:
            pairing_file.unlink(missing_ok=True)
        for signum in registered:
            loop.remove_signal_handler(signum)
        lan_pollers = {
            spec.backend.poller for spec in config.devices
            if isinstance(spec.backend, LanDevice) and spec.backend.poller is not None
        }
        await asyncio.gather(*(poller.close() for poller in lan_pollers))


async def inspect(config, command, aid):
    if command == "discover":
        if not config.cloud:
            raise ValueError("设备发现需要 [cloud]")
        fields = ("name", "model", "did", "parent_id", "pid", "isOnline")
        devices = await config.cloud.devices()
        result = [{key: device[key] for key in fields if key in device} for device in devices]
    else:
        device = next((device for device in config.devices if device.aid == aid), None)
        if not device:
            raise ValueError(f"没有 aid={aid} 的设备")
        properties = device.readable_properties
        values = await device.backend.read(properties.values())
        result = {
            key: {"siid": prop.siid, "piid": prop.piid, "value": values[prop]}
            if prop in values else {"siid": prop.siid, "piid": prop.piid, "available": False}
            for key, prop in properties.items()
        }
    print(json.dumps(result, ensure_ascii=False, indent=2))


async def manage(path, config, action):
    if action == "catalog":
        return management.catalog(path)
    if action == "discover":
        return await management.discover(config)
    if action == "pairing":
        return management.pairing_info(config)
    request = json.load(sys.stdin)
    if action == "draft":
        return management.draft_mapping(request)
    if action == "probe":
        return await management.probe_mapping(config, request)
    if action == "merge-switches":
        return management.merge_switch_mappings(path, request)
    return management.save_mapping(path, request)


async def execute(args, config):
    try:
        if args.command == "run":
            await run_bridge(config, args.pairing_info)
        elif args.command == "manage":
            path = Path(args.config).resolve()
            result = await manage(path, config, args.action)
            print(json.dumps(result, ensure_ascii=False))
        else:
            await inspect(config, args.command, getattr(args, "aid", None))
    finally:
        if config.cloud is not None:
            await config.cloud.close()


def main():
    parser = argparse.ArgumentParser(description="独立的米家 HomeKit 桥")
    parser.add_argument("-c", "--config", default="config.mock.toml")
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run", help="启动 HomeKit Bridge")
    run.add_argument("--pairing-info", action="store_true", help="为本机管理界面提供配对信息")
    sub.add_parser("discover", help="列出米家云设备和设备型号")
    probe = sub.add_parser("probe", help="只读测试某个配件的 MIoT 属性")
    probe.add_argument("aid", type=int)
    admin = sub.add_parser("manage", help="为本机应用提供 JSON 管理接口")
    admin.add_argument("action", choices=("catalog", "discover", "pairing", "draft", "probe", "save", "merge-switches"))
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    try:
        asyncio.run(execute(args, load_config(args.config)))
    except (DeviceError, OSError, TypeError, ValueError, KeyError) as exc:
        sys.exit(f"错误：{exc}")
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
