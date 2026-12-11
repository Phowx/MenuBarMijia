"""Load an explicit, model-specific accessory configuration."""

import hashlib
import os
import re
import tomllib
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path

from .backends import Cloud, CloudDevice, LanDevice, MockDevice, Property

COMMON = {"on"}
SCHEMAS = {
    "switch": (COMMON, set()),
    "light": (COMMON, {"brightness", "color_temperature"}),
    "outlet": (COMMON | {"electric_power"}, set()),
    "temperature_humidity": ({"temperature", "humidity"}, {"battery_level"}),
    "momentary_switch": ({"command", "status"}, set()),
    "paired_switch": ({"command", "status"}, set()),
    "climate": (COMMON | {"mode", "current_temperature", "target_temperature"}, {"activity"}),
}


@dataclass
class DeviceSpec:
    aid: int
    name: str
    kind: str
    backend: object
    properties: dict
    poll_interval: float
    brightness_range: tuple = (0, 100)
    kelvin_range: tuple = (2700, 6500)
    temperature_range: tuple = (16, 30, 1)
    mode_values: dict = field(default_factory=dict)
    activity_values: dict = field(default_factory=dict)
    control_mode: bool = True
    command_value: int | None = None
    command_values: dict = field(default_factory=dict)
    command_state_key: str = ""

    @property
    def readable_properties(self):
        return {name: prop for name, prop in self.properties.items() if name != "command"}


@dataclass
class Config:
    name: str
    port: int
    address: str | None
    state_dir: Path
    devices: list
    cloud: Cloud | None


def config_relative(path, value):
    return (path.parent / Path(value).expanduser()).resolve()


def prop_range(raw, key, defaults, minimum, maximum):
    value = raw.get(key, defaults)
    if (not isinstance(value, (list, tuple)) or len(value) != len(defaults)
            or not all(type(v) in {int, float} for v in value)
            or not minimum <= value[0] < value[1] <= maximum
            or (len(value) == 3 and not 0 < value[2] <= value[1] - value[0])):
        raise ValueError(f"{key} 的范围格式有误")
    return tuple(value)


def value_mapping(raw, name, allowed):
    mapping = raw.get(name, {})
    if (not isinstance(mapping, dict) or mapping.keys() - allowed
            or not all(type(v) is int for v in mapping.values())
            or len(set(mapping.values())) != len(mapping)):
        raise ValueError(f"{name} 必须用不同的整数映射 {', '.join(sorted(allowed))}")
    return mapping.copy()


def build_device(raw, cloud):
    kind = raw.get("kind")
    if kind not in SCHEMAS:
        raise ValueError("kind 必须是 " + "、".join(SCHEMAS))
    aid = raw["aid"]
    name = raw["name"]
    if type(aid) is not int or aid < 2 or aid == 7:
        raise ValueError("aid 必须是大于 1 的整数，并跳过 HomeKit 库保留的 7")
    if not isinstance(name, str) or not name.strip():
        raise ValueError("name 不能为空")
    raw_props = raw["properties"]
    required, optional = SCHEMAS[kind]
    if required - raw_props.keys() or raw_props.keys() - required - optional:
        raise ValueError(f"{kind} 属性表需要 {', '.join(sorted(required))}，可选 {', '.join(sorted(optional)) or '无'}")
    props = {}
    for key, ids in raw_props.items():
        if (not isinstance(ids, list) or len(ids) != 2
                or not all(type(v) is int and v > 0 for v in ids)):
            raise ValueError(f"{key} 必须是 [siid, piid] 两个正整数")
        props[key] = Property(*ids)
    if len(set(props.values())) != len(props):
        raise ValueError("同一配件的属性不能重复使用相同的 siid、piid")
    transport = raw["backend"]
    interval = raw.get("poll_interval", 20 if transport == "cloud" else 8)
    minimum = 10 if transport == "cloud" else 1
    if type(interval) not in {float, int} or not minimum <= interval <= 3600:
        raise ValueError(f"poll_interval 必须介于 {minimum} 和 3600 秒")
    if transport == "mock":
        initial = raw.get("initial", {})
        if initial.keys() != props.keys() - {"command"}:
            raise ValueError("模拟设备 initial 需包含全部可读属性")
        backend = MockDevice({props[key]: value for key, value in initial.items()})
    elif transport == "lan":
        token = os.environ.get(raw["token_env"])
        if not token:
            raise ValueError(f"缺少环境变量 {raw['token_env']}")
        if not re.fullmatch(r"[0-9a-fA-F]{32}", token):
            raise ValueError(f"{raw['token_env']} 必须是 32 位十六进制设备 token")
        backend = LanDevice(raw["host"], token, str(raw.get("did") or "") or None)
    elif transport == "cloud":
        if cloud is None:
            raise ValueError("cloud 设备需要配置 [cloud]")
        did = raw.get("did")
        if not isinstance(did, str) or not did.strip():
            raise ValueError("cloud 设备需要字符串 did")
        backend = CloudDevice(cloud, did)
    else:
        raise ValueError("backend 必须是 mock、lan 或 cloud")
    mode_values = value_mapping(raw, "mode_values", {"cool", "heat", "auto"})
    activity_values = value_mapping(raw, "activity_values", {"cool", "heat", "idle"})
    control_mode = raw.get("control_mode", True)
    if "control_mode" in raw and (kind != "climate" or type(control_mode) is not bool):
        raise ValueError("control_mode 只用于空调，必须为 true 或 false")
    command_value = raw.get("command_value")
    if kind == "momentary_switch" and type(command_value) is not int:
        raise ValueError("点按开关需要整数 command_value")
    if kind != "momentary_switch" and "command_value" in raw:
        raise ValueError("command_value 只用于点按开关")
    command_values = value_mapping(raw, "command_values", {"on", "off"})
    if kind == "paired_switch" and command_values.keys() != {"on", "off"}:
        raise ValueError("组合开关需要不同的 on 和 off 指令值")
    if kind != "paired_switch" and "command_values" in raw:
        raise ValueError("command_values 只用于组合开关")
    command_state_key = ""
    if command_values:
        endpoint = (transport, raw.get("did"), raw.get("host"), getattr(cloud, "region", None))
        identity = (endpoint, props["command"], command_values["on"], command_values["off"])
        command_state_key = hashlib.sha256(repr(identity).encode()).hexdigest()
    if kind == "climate":
        if not mode_values:
            raise ValueError("空调至少需要一个 mode_values 枚举")
        if ("activity" in props) != bool(activity_values):
            raise ValueError("空调 activity 属性及 activity_values 应一起配置")
    return DeviceSpec(
        aid, name, kind, backend, props, interval,
        prop_range(raw, "brightness_range", (0, 100), 0, 65535),
        prop_range(raw, "kelvin_range", (2700, 6500), 1000, 20000),
        prop_range(raw, "temperature_range", (16, 30, 1), 0, 60),
        mode_values, activity_values, control_mode, command_value, command_values, command_state_key,
    )


def load_config(path):
    path = Path(path).resolve()
    with path.open("rb") as file:
        raw = tomllib.load(file)
    bridge = raw.get("bridge", {})
    port = bridge.get("port", 51826)
    name = bridge.get("name", "MiOT Bridge")
    if type(port) is not int or not 1024 <= port <= 65535:
        raise ValueError("bridge.port 必须是 1024 至 65535")
    if not isinstance(name, str) or not name or len(name.encode()) > 60:
        raise ValueError("bridge.name 需要 1–60 个 UTF-8 字节")
    cloud = None
    if "cloud" in raw:
        settings = raw["cloud"]
        session_file = settings.get("session_file", "cloud-session.json")
        cloud = Cloud(settings["region"], config_relative(path, session_file), app_session_dir=path.parent)
    devices = []
    lan_climates = defaultdict(list)
    retired_aids = bridge.get("retired_aids", [])
    if not isinstance(retired_aids, list) or not all(type(aid) is int and aid >= 2 for aid in retired_aids):
        raise ValueError("bridge.retired_aids 必须是大于 1 的整数列表")
    aids = set(retired_aids)
    for entry in raw.get("devices", []):
        try:
            device = build_device(entry, cloud)
        except (KeyError, TypeError, ValueError, AttributeError) as exc:
            raise ValueError(f"设备 {entry.get('name', '?')} 配置错误：{exc}") from None
        if device.aid in aids:
            raise ValueError(f"aid 重复：{device.aid}")
        aids.add(device.aid)
        devices.append(device)
        if device.kind == "climate" and isinstance(device.backend, LanDevice):
            key = (entry["host"], os.environ[entry["token_env"]].lower())
            lan_climates[key].append(device.backend)
    for (host, token), zones in lan_climates.items():
        if len(zones) > 1:
            poller = LanDevice(host, token).make_poller()
            for zone in zones:
                zone.poller = poller
    return Config(name, port, bridge.get("address"), config_relative(path, bridge.get("state_dir", "state")), devices, cloud)
