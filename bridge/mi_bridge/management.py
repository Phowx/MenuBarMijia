"""Read and update installed HomeKit mappings without exposing device credentials."""

import fcntl
import hashlib
import json
import logging
import os
import tempfile
from pathlib import Path

import tomlkit

from .config import build_device, load_config

PAIRING_FILE = "pairing-info.json"
LOG = logging.getLogger(__name__)


def write_private(path, content):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        draft = Path(file.name)
        try:
            file.write(content)
            file.flush()
            draft.replace(path)
        finally:
            draft.unlink(missing_ok=True)


def configure_pairing(config, driver):
    details = {
        "pid": os.getpid(),
        "pin": driver.state.pincode.decode("ascii"),
    }
    try:
        details["uri"] = driver.accessory.xhm_uri()
    except (ImportError, NameError):
        LOG.warning("二维码依赖不可用，仍可用配对码添加桥")
    write_private(config.state_dir / PAIRING_FILE, json.dumps(details).encode())


def pairing_info(config):
    state_path = config.state_dir / "homekit.state"
    paired = state_path.is_file() and bool(json.loads(state_path.read_text())["paired_clients"])
    pairing_path = config.state_dir / PAIRING_FILE
    result = {"name": config.name, "paired": paired}
    if not paired:
        try:
            result.update(json.loads(pairing_path.read_text()))
        except FileNotFoundError:
            pass
    return result


def revision(content):
    return hashlib.sha256(content).hexdigest()


def catalog(path):
    content = path.read_bytes()
    config = tomlkit.parse(content.decode())
    mappings = [{
        "aid": item["aid"], "name": item["name"], "kind": item["kind"],
        "backend": item["backend"], "did": str(item.get("did", "")),
        "command_value": item.get("command_value"),
        "source": tomlkit.dumps({"devices": [item]}).strip(),
    } for item in config.get("devices", [])]
    return {"revision": revision(content), "mappings": mappings}


async def discover(config):
    if not config.cloud:
        raise ValueError("设备发现需要 [cloud]")
    devices = await config.cloud.devices()
    return [{
        "did": str(item["did"]), "name": str(item.get("name") or item["did"]),
        "model": str(item.get("model") or ""),
        "online": bool(item["isOnline"]) if "isOnline" in item else None,
    } for item in devices if item.get("did")]


def draft_mapping(request):
    model = request.get("model", "")
    kind, fields = {
        "pmfbj.light.xsx340": ("light", {"on": [2, 1]}),
        "xiaomi.switch.w1": ("switch", {"on": [2, 1]}),
        "xiaomi.switch.w3": ("switch", {"on": [2, 1]}),
        "xiaomi.plug.04": ("outlet", {"on": [2, 1], "electric_power": [11, 2]}),
        "miaomiaoce.sensor_ht.t1": ("temperature_humidity", {"temperature": [2, 1], "humidity": [2, 2], "battery_level": [3, 1]}),
        "miaomiaoce.sensor_ht.t2": ("temperature_humidity", {"temperature": [2, 1], "humidity": [2, 2], "battery_level": [3, 1]}),
        "mxiot.motor.mxv2": ("momentary_switch", {"command": [3, 12], "status": [2, 2]}),
    }.get(model, ("switch", {}))
    props = tomlkit.inline_table()
    props.update(fields)
    entry = tomlkit.table()
    entry.update({"name": request["name"], "kind": kind, "backend": "cloud", "did": request["did"], "properties": props})
    if kind == "momentary_switch":
        entry["command_value"] = 11
    return {"source": tomlkit.dumps({"devices": [entry]}).strip()}


def parse_mapping(config, request):
    parsed = tomlkit.parse(request["source"].rstrip() + "\n\n")
    if set(parsed) != {"devices"} or not isinstance(parsed["devices"], list) or len(parsed["devices"]) != 1:
        raise ValueError("每次只能编辑一个 [[devices]] 配件映射")
    entry = parsed["devices"][0]
    if entry.get("backend") not in ("cloud", "lan"):
        raise ValueError("已部署的桥仅接受 cloud 或 lan 配件")
    if "aid" in entry and entry["aid"] != request.get("aid"):
        raise ValueError("配件编号 aid 由桥保留和分配")
    entry["aid"] = request.get("aid") or 2
    spec = build_device(entry.unwrap(), config.cloud)
    return entry, spec


async def probe_mapping(config, request):
    _, spec = parse_mapping(config, request)
    props = spec.readable_properties
    values = await spec.backend.read(props.values())
    return {name: {"siid": prop.siid, "piid": prop.piid, "value": values.get(prop)} for name, prop in props.items()}


def route(item):
    return (item["backend"], item.get("did"), item.get("host"), item.get("token_env"), item["properties"])


def route_commands(item):
    if item["kind"] == "paired_switch":
        return set(item["command_values"].values())
    return {item.get("command_value")}


def save_config(config_path, before, parsed):
    updated = tomlkit.dumps(parsed).encode()
    with tempfile.NamedTemporaryFile(dir=config_path.parent) as candidate:
        candidate.write(updated)
        candidate.flush()
        load_config(candidate.name)
    write_private(config_path.with_suffix(".previous.toml"), before)
    write_private(config_path, updated)
    return {"changed": True}


def save_mapping(config_path, request):
    with config_path.with_suffix(".lock").open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        before = config_path.read_bytes()
        if revision(before) != request["revision"]:
            raise ValueError("配置已被其他操作修改，请刷新配件列表后重试")
        parsed = tomlkit.parse(before.decode())
        entry, _ = parse_mapping(load_config(config_path), request)
        mappings = parsed.get("devices", [])
        aid = request.get("aid")
        if aid is None:
            reserved = parsed.get("bridge", {}).get("retired_aids", [])
            aid = max([1, *reserved, *(item["aid"] for item in mappings)]) + 1
            entry["aid"] = 8 if aid == 7 else aid
        else:
            for index, item in enumerate(mappings):
                if item["aid"] == aid:
                    if item.unwrap() == entry.unwrap():
                        return {"changed": False}
                    if item["kind"] != entry["kind"]:
                        raise ValueError("更改现有配件类型会影响 HomeKit 服务，请创建新配件")
                    break
            else:
                raise ValueError("配件已不存在，请刷新列表")
        if any(item["aid"] != aid and route(item) == route(entry)
               and route_commands(item) & route_commands(entry) for item in mappings):
            raise ValueError("该设备的这组 MIoT 属性已经有相同的配件映射")
        if request.get("aid") is None:
            mappings.append(entry)
        else:
            mappings[index] = entry
        return save_config(config_path, before, parsed)


def merge_switch_mappings(config_path, request):
    pairs = request.get("pairs")
    if not isinstance(pairs, list) or not pairs:
        raise ValueError("请指定要合并的点按开关")
    with config_path.with_suffix(".lock").open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        before = config_path.read_bytes()
        if revision(before) != request["revision"]:
            raise ValueError("配置已被其他操作修改，请刷新配件列表后重试")
        parsed = tomlkit.parse(before.decode())
        mappings = parsed.get("devices", [])
        by_aid = {item["aid"]: item for item in mappings}
        used = set()
        retired = set()
        for pair in pairs:
            on_id, off_id, name = pair["on_aid"], pair["off_aid"], pair["name"]
            if (type(on_id) is not int or type(off_id) is not int or on_id == off_id
                    or used.intersection({on_id, off_id}) or not isinstance(name, str) or not name.strip()):
                raise ValueError("请为每个组合开关填写名称并选择两个不同的点按配件")
            on, off = by_aid.get(on_id), by_aid.get(off_id)
            if (on is None or off is None or on["kind"] != "momentary_switch" or off["kind"] != "momentary_switch"
                    or route(on) != route(off) or on["command_value"] == off["command_value"]):
                raise ValueError("只能合并使用同一设备和属性、且指令值不同的点按开关")
            commands = tomlkit.inline_table()
            commands.update({"on": on.pop("command_value"), "off": off["command_value"]})
            on.update({"name": name.strip(), "kind": "paired_switch", "command_values": commands})
            used.update((on_id, off_id))
            retired.add(off_id)
        for index in range(len(mappings) - 1, -1, -1):
            if mappings[index]["aid"] in retired:
                del mappings[index]
        bridge = parsed.setdefault("bridge", tomlkit.table())
        bridge["retired_aids"] = sorted(set(bridge.get("retired_aids", [])) | retired)
        return save_config(config_path, before, parsed)
