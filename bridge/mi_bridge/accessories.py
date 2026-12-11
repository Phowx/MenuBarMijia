"""Map confirmed MIoT values to HomeKit services."""

import asyncio
import logging
from collections.abc import Callable
from dataclasses import dataclass
from functools import partial

from pyhap.accessory import Accessory
from pyhap.const import (
    CATEGORY_LIGHTBULB, CATEGORY_OUTLET, CATEGORY_SENSOR, CATEGORY_SWITCH, CATEGORY_THERMOSTAT,
)

from .backends import DeviceError

LOG = logging.getLogger(__name__)
HAP_MODES = {"off": 0, "heat": 1, "cool": 2, "auto": 3}
HAP_ACTIVITY = {"idle": 0, "heat": 1, "cool": 2}


@dataclass
class Binding:
    name: str
    read: Callable
    write: Callable | None = None
    options: dict | None = None
    service: str | None = None


def bool_value(value):
    if type(value) in {bool, int} and value in (0, 1):
        return bool(value)
    raise ValueError("预期开关值为 true/false 或 0/1")


def number(value):
    if type(value) in {float, int}:
        return value
    raise ValueError("预期数值")


def lamp_bindings(spec):
    props = spec.properties
    bindings = [
        Binding("On", lambda state: bool_value(state[props["on"]]),
                lambda value: {props["on"]: bool_value(value)}),
    ]
    if brightness := props.get("brightness"):
        low, high = spec.brightness_range
        bindings.append(Binding(
            "Brightness",
            lambda state: max(0, min(100, round((number(state[brightness]) - low) * 100 / (high - low)))),
            lambda value: {brightness: round(low + number(value) * (high - low) / 100)},
        ))
    if prop := props.get("color_temperature"):
        minimum, maximum = spec.kelvin_range
        bounds = {"minValue": round(1_000_000 / maximum), "maxValue": round(1_000_000 / minimum)}

        def to_mired(state):
            kelvin = number(state[prop])
            if not minimum <= kelvin <= maximum:
                raise ValueError("色温超出设备范围")
            return round(1_000_000 / kelvin)

        def to_kelvin(value):
            return {prop: min(maximum, max(minimum, round(1_000_000 / number(value))))}

        bindings.append(Binding("ColorTemperature", to_mired, to_kelvin, {"properties": bounds}))
    return bindings


def outlet_bindings(spec):
    on = spec.properties["on"]
    power = spec.properties["electric_power"]
    in_use = Binding("OutletInUse", lambda state: bool_value(state[on]) and number(state[power]) > 0)
    return [*lamp_bindings(spec), in_use]


def sensor_bindings(spec):
    props = spec.properties
    bindings = [
        Binding("CurrentTemperature", lambda state: number(state[props["temperature"]])),
        Binding("CurrentRelativeHumidity", lambda state: number(state[props["humidity"]]), service="HumiditySensor"),
    ]
    if battery := props.get("battery_level"):
        def battery_level(state):
            return number(state[battery])

        bindings.extend((
            Binding("BatteryLevel", battery_level, service="BatteryService"),
            Binding("ChargingState", lambda state: 2, service="BatteryService"),  # Not chargeable.
            Binding("StatusLowBattery", lambda state: int(battery_level(state) <= 20), service="BatteryService"),
        ))
    return bindings


def momentary_switch_bindings(spec):
    command, status = spec.properties["command"], spec.properties["status"]

    def read(state):
        if status not in state:
            raise KeyError(status)
        return False

    def write(value):
        return {command: spec.command_value} if bool_value(value) else {}

    return [Binding("On", read, write)]


def climate_bindings(spec):
    props = spec.properties
    on, mode = props["on"], props["mode"]
    current, target = props["current_temperature"], props["target_temperature"]
    options = {"valid_values": {name.title(): HAP_MODES[name] for name in ("off", *spec.mode_values)}}
    by_device = {value: HAP_MODES[name] for name, value in spec.mode_values.items()}
    by_home = {HAP_MODES[name]: value for name, value in spec.mode_values.items()}
    actual_activity = {value: HAP_ACTIVITY[name] for name, value in spec.activity_values.items()}
    low, high, step = spec.temperature_range

    def target_mode(state):
        return by_device[state[mode]] if bool_value(state[on]) else 0

    def set_mode(value):
        if value == HAP_MODES["off"]:
            return {on: False}
        if not spec.control_mode:
            # HomeKit uses a mode selection to turn a thermostat on. A zone
            # that follows a central controller must only forward the power request.
            return {on: True}
        # Preserve MIoT ordering, with the requested mode before the power command.
        return {mode: by_home[value], on: True}

    def activity(state):
        if not bool_value(state[on]):
            return 0
        return actual_activity[state[props["activity"]]]

    return [
        Binding("TargetHeatingCoolingState", target_mode, set_mode, options),
        Binding("CurrentHeatingCoolingState", activity),
        Binding("CurrentTemperature", lambda state: number(state[current])),
        Binding("TargetTemperature", lambda state: number(state[target]),
                lambda value: {target: number(value)},
                {"properties": {"minValue": low, "maxValue": high, "minStep": step}}),
    ]


class MiotAccessory(Accessory):
    def __init__(self, driver, spec):
        self.spec = spec
        self.backend = spec.backend
        self.lock = asyncio.Lock()
        self.confirmed = {}
        self.missing = set()
        self.last_error = None
        self.pending = set()
        super().__init__(driver, spec.name, aid=spec.aid)
        service_name, category, build = {
            "light": ("Lightbulb", CATEGORY_LIGHTBULB, lamp_bindings),
            "switch": ("Switch", CATEGORY_SWITCH, lamp_bindings),
            "outlet": ("Outlet", CATEGORY_OUTLET, outlet_bindings),
            "temperature_humidity": ("TemperatureSensor", CATEGORY_SENSOR, sensor_bindings),
            "momentary_switch": ("Switch", CATEGORY_SWITCH, momentary_switch_bindings),
            "climate": ("Thermostat", CATEGORY_THERMOSTAT, climate_bindings),
        }[spec.kind]
        self.category = category
        self.bindings = build(spec)
        optional = [b.name for b in self.bindings if b.name in {"Brightness", "ColorTemperature"}]
        service = self.add_preload_service(service_name, chars=optional)
        self.set_primary_service(service)
        services = {service_name: service}
        self.characteristics = {}
        self.set_info_service(model=spec.kind, serial_number=f"mi-bridge-{spec.aid}")
        for binding in self.bindings:
            target_service = binding.service or service_name
            if target_service not in services:
                services[target_service] = self.add_preload_service(target_service)
            char = services[target_service].configure_char(binding.name, **(binding.options or {}))
            self.characteristics[binding.name] = char
            if binding.write:
                char.setter_callback = partial(self.queue_write, binding)

    @property
    def available(self):
        return bool(self.confirmed) and self.last_error is None

    def queue_write(self, binding, value):
        char = self.characteristics[binding.name]
        previous = self.confirmed.get(binding.name, char.value)
        if not self.available:
            char.set_value(previous, should_notify=False)
            raise DeviceError("设备暂时不可用")
        if len(self.pending) >= 16:
            char.set_value(previous, should_notify=False)
            raise DeviceError("设备写入队列已满")
        try:
            changes = binding.write(value)
        except (KeyError, ValueError, TypeError):
            char.set_value(previous, should_notify=False)
            raise
        if not changes:
            return
        task = asyncio.create_task(self.write(binding.name, changes))
        self.pending.add(task)
        task.add_done_callback(self.pending.discard)

    async def refresh(self):
        async with self.lock:
            await self._refresh_locked()

    async def _refresh_locked(self):
        try:
            values = await self.backend.read(self.spec.readable_properties.values())
        except DeviceError as exc:
            status = str(exc)
            if status != self.last_error:
                LOG.warning("%s：%s", self.display_name, status)
            self.last_error = status
            return
        if self.last_error is not None:
            LOG.info("%s 恢复读取", self.display_name)
        self.last_error = None
        for binding in self.bindings:
            try:
                value = binding.read(values)
            except (KeyError, TypeError, ValueError):
                self.missing.add(binding.name)
                continue
            self.missing.discard(binding.name)
            self.confirmed[binding.name] = value
            self.characteristics[binding.name].set_value(value)

    async def write(self, name, changes):
        async with self.lock:
            try:
                await self.backend.write(changes)
                if self.spec.kind == "momentary_switch":
                    LOG.info("%s：MIoT 已接收指令", self.display_name)
            except DeviceError as exc:
                LOG.warning("%s 写入失败：%s", self.display_name, exc)
            # A HAP callback only queues a write. Use the actual readback to
            # confirm it and to undo optimistic values on failures.
            await self._refresh_locked()
            if name in self.confirmed and (self.last_error or name in self.missing):
                self.characteristics[name].set_value(self.confirmed[name])

    async def run(self):
        while not self.driver.aio_stop_event.is_set():
            await self.refresh()
            try:
                await asyncio.wait_for(self.driver.aio_stop_event.wait(), self.spec.poll_interval)
            except TimeoutError:
                continue

    async def stop(self):
        pending = self.pending.copy()
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
