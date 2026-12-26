"""Map confirmed MIoT values to HomeKit services."""

import asyncio
import json
import logging
import time
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime
from functools import partial

from pyhap.accessory import Accessory
from pyhap.const import (
    CATEGORY_LIGHTBULB, CATEGORY_OUTLET, CATEGORY_SENSOR, CATEGORY_SWITCH, CATEGORY_THERMOSTAT,
)

from .backends import CloudDevice, DeviceError, LanDevice
from .errors import NetworkError, RejectedError, UnconfirmedWriteError
from .management import write_private

LOG = logging.getLogger(__name__)
HAP_MODES = {"off": 0, "heat": 1, "cool": 2, "auto": 3}
HAP_ACTIVITY = {"idle": 0, "heat": 1, "cool": 2}
# A cloud write can be acknowledged before its state becomes visible to reads.
WRITE_READBACK_DELAYS = (0, .3, .6, 1, 1.5, 2)
CLOUD_CONFIRMED_CHARACTERISTICS = {"On", "Brightness", "ColorTemperature"}
CONTROL_KINDS = {"light", "switch"}


def uncertain_write_error(error):
    return isinstance(error, (UnconfirmedWriteError, NetworkError, TimeoutError))


def error_summary(error):
    if isinstance(error, DeviceError):
        return error.safe_summary()
    if isinstance(error, TimeoutError):
        return "请求超时"
    return "设备操作失败"


def value_text(value):
    if isinstance(value, bool):
        return f"{value}（{'开' if value else '关'}）"
    return str(value)


@dataclass
class Binding:
    name: str
    read: Callable
    write: Callable | None = None
    options: dict | None = None
    service: str | None = None


@dataclass
class CommandTrace:
    received_at: str
    received_mono: float
    sequence: int
    name: str
    target: object
    write_unconfirmed: bool = False
    write_error: str | None = None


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


def remote_switch_bindings(spec, last_on=lambda: False):
    command, status = spec.properties["command"], spec.properties["status"]

    def read(state):
        if status not in state:
            raise KeyError(status)
        return last_on()

    def write(value):
        on = bool_value(value)
        if spec.kind == "paired_switch":
            return {command: spec.command_values["on" if on else "off"]}
        return {command: spec.command_value} if on else {}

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
    def __init__(self, driver, spec, state_dir=None):
        self.spec = spec
        self.backend = spec.backend
        self.batched_poll = isinstance(self.backend, CloudDevice) or (
            isinstance(self.backend, LanDevice) and self.backend.poller is not None
        )
        self.lock = asyncio.Lock()
        self.write_revision = 0
        self.new_write = asyncio.Event()
        self.write_targets = {}
        self.confirmed = {}
        self.missing = set()
        self.last_error = None
        self.pending = set()
        self.command_state_path = (
            state_dir / f"paired-switch-{spec.aid}.json"
            if state_dir is not None and spec.kind == "paired_switch" else None
        )
        self.last_command_on = self._load_command_state()
        super().__init__(driver, spec.name, aid=spec.aid)
        service_name, category, build = {
            "light": ("Lightbulb", CATEGORY_LIGHTBULB, lamp_bindings),
            "switch": ("Switch", CATEGORY_SWITCH, lamp_bindings),
            "outlet": ("Outlet", CATEGORY_OUTLET, outlet_bindings),
            "temperature_humidity": ("TemperatureSensor", CATEGORY_SENSOR, sensor_bindings),
            "momentary_switch": ("Switch", CATEGORY_SWITCH, remote_switch_bindings),
            "paired_switch": ("Switch", CATEGORY_SWITCH, partial(remote_switch_bindings, last_on=lambda: self.last_command_on)),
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
            if spec.kind == "paired_switch":
                char.set_value(self.last_command_on, should_notify=False)
            if binding.write:
                char.setter_callback = partial(self.queue_write, binding)

    @property
    def available(self):
        return bool(self.confirmed) and self.last_error is None

    def _load_command_state(self):
        if self.command_state_path is None:
            return False
        try:
            data = json.loads(self.command_state_path.read_bytes())
            return isinstance(data, dict) and data.get("key") == self.spec.command_state_key and data.get("on") is True
        except (OSError, ValueError):
            return False

    def _save_command_state(self):
        if self.command_state_path is not None:
            try:
                write_private(self.command_state_path, json.dumps({
                    "key": self.spec.command_state_key, "on": self.last_command_on,
                }).encode())
            except OSError:
                LOG.warning("%s：无法保存上次接受的开关指令", self.display_name)

    def _log_control(self, command, result, *, actual=None, attempts=0,
                     queue_ms=0.0, write_ms=0.0, readback_ms=0.0, reason=None):
        total_ms = (time.monotonic() - command.received_mono) * 1000
        extra = f" 原因={reason}" if reason else ""
        LOG.info(
            "%s：控制 接收时间=%s 序号=%d 属性=%s 目标=%s 结果=%s 实际=%s "
            "排队=%.0fms 写请求=%.0fms 回读=%.0fms 总计=%.0fms 回读次数=%d%s",
            self.display_name, command.received_at, command.sequence, command.name,
            value_text(command.target), result,
            value_text(actual) if actual is not None else "-",
            queue_ms, write_ms, readback_ms, total_ms, attempts, extra,
        )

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
        self.write_revision += 1
        sequence = self.write_revision
        self.new_write.set()
        command = None
        if (isinstance(self.backend, CloudDevice)
                and self.spec.kind in CONTROL_KINDS
                and binding.name in CLOUD_CONFIRMED_CHARACTERISTICS):
            command = CommandTrace(
                datetime.now().astimezone().isoformat(timespec="milliseconds"),
                time.monotonic(), sequence, binding.name, binding.read(changes),
            )
        task = asyncio.create_task(self.write(binding, changes, sequence, command))
        self.pending.add(task)
        task.add_done_callback(self.pending.discard)

    async def refresh(self, *, poll=False):
        if poll and self.batched_poll:
            await self._refresh_state(self.backend.poll, poll=True)
            return
        if self.spec.kind == "paired_switch":
            # These polls only read reachability, so a queued poll need not hold up commands.
            await self._refresh_state()
            return
        async with self.lock:
            await self._refresh_state()

    async def _refresh_state(self, read=None, *, poll=False):
        values = await self._read_state(read or self.backend.read, poll=poll)
        if values is not None:
            self._publish_state(values)

    async def _read_state(self, read, *, poll=False, revision=None):
        if poll:
            if self.pending or self.lock.locked():
                return None
            revision = self.write_revision
        error = None
        try:
            values = await read(self.spec.readable_properties.values())
        except DeviceError as exc:
            values = None
            error = str(exc)
        # A queued background poll must neither block writes nor overwrite newer state.
        if revision is not None and revision != self.write_revision:
            return None
        self._record_read_error(error)
        return values

    def _record_read_error(self, error):
        if error is not None:
            if error != self.last_error:
                LOG.warning("%s：%s", self.display_name, error)
        elif self.last_error is not None:
            LOG.info("%s 恢复读取", self.display_name)
        self.last_error = error

    def _publish_state(self, values, *, immediate=()):
        for binding in self.bindings:
            try:
                value = binding.read(values)
            except (KeyError, TypeError, ValueError):
                self.missing.add(binding.name)
                continue
            self.missing.discard(binding.name)
            self.confirmed[binding.name] = value
            if self.spec.kind == "paired_switch" and self.pending:
                continue
            if binding.name in immediate:
                self._publish_immediately(binding.name, value)
            else:
                self.characteristics[binding.name].set_value(value)

    def _publish_immediately(self, name, value):
        characteristic = self.characteristics[name]
        characteristic.set_value(value, should_notify=False)
        self.publish(value, characteristic, immediate=True)

    async def _confirm_cloud_write(self, revision, command=None):
        self.new_write.clear()
        last_values = None
        last_error = None
        attempts = 0
        for delay in WRITE_READBACK_DELAYS:
            if delay:
                try:
                    await asyncio.wait_for(self.new_write.wait(), delay)
                except TimeoutError:
                    pass
            if revision != self.write_revision:
                return None, attempts, last_error
            attempts += 1
            try:
                values = await self.backend.read_after_write(self.spec.readable_properties.values())
            except (DeviceError, TimeoutError) as error:
                last_error = error_summary(error)
                if command is not None and isinstance(error, RejectedError):
                    break
                continue
            if revision != self.write_revision:
                return None, attempts, last_error
            last_values = values
            try:
                if all(binding.read(values) == target for binding, target in self.write_targets.values()):
                    break
            except (KeyError, ValueError, TypeError):
                continue
        # Keep the accessory writable while a command is being confirmed by readback.
        if revision == self.write_revision:
            self._record_read_error(last_error if last_values is None else None)
        return last_values, attempts, last_error

    async def write(self, binding, changes, revision, command):
        name = binding.name
        cloud = isinstance(self.backend, CloudDevice)
        in_scope = cloud and self.spec.kind in CONTROL_KINDS and name in CLOUD_CONFIRMED_CHARACTERISTICS
        immediate = cloud and name in CLOUD_CONFIRMED_CHARACTERISTICS and self.spec.kind not in {
            "momentary_switch", "paired_switch",
        }
        async with self.lock:
            queue_ms = (time.monotonic() - command.received_mono) * 1000 if command else 0.0
            self.write_targets.pop(name, None)
            write_rejected = False

            def finish(result, *, actual=None, attempts=0, readback_ms=0.0, reason=None):
                if command is not None:
                    self._log_control(
                        command, result, actual=actual, attempts=attempts,
                        queue_ms=queue_ms, write_ms=write_ms, readback_ms=readback_ms,
                        reason=reason,
                    )

            request_started = time.monotonic()
            try:
                await self.backend.write(changes)
            except (DeviceError, TimeoutError) as exc:
                if isinstance(exc, TimeoutError) and not in_scope:
                    raise
                write_ms = (time.monotonic() - request_started) * 1000
                if command is not None:
                    command.write_error = error_summary(exc)
                if in_scope and uncertain_write_error(exc):
                    if command is not None:
                        command.write_unconfirmed = True
                        self.write_targets[name] = (binding, command.target)
                    else:
                        self.write_targets[name] = (binding, binding.read(changes))
                else:
                    write_rejected = in_scope
                    if command is None:
                        LOG.warning("%s 写入失败：%s", self.display_name, exc)
            else:
                write_ms = (time.monotonic() - request_started) * 1000
                if self.spec.kind == "paired_switch":
                    self.last_command_on = changes[self.spec.properties["command"]] == self.spec.command_values["on"]
                    self.confirmed[name] = self.last_command_on
                    self._save_command_state()
                if self.spec.kind in ("momentary_switch", "paired_switch"):
                    LOG.info("%s：MIoT 已接收指令", self.display_name)
                if immediate:
                    self.write_targets[name] = (binding, binding.read(changes))
            if revision != self.write_revision:
                finish("被新指令取代")
                return
            if self.spec.kind == "paired_switch":
                # The status property indicates reachability, not the last remote command.
                # Send the accepted state (or roll it back on rejection) to the writing client too.
                self._publish_immediately("On", self.last_command_on)
                return
            # A HAP callback only queues a write. Use the actual readback to
            # confirm it and to undo optimistic values on failures.
            readback_ms = 0.0
            attempts = 0
            last_read_error = None
            if write_rejected:
                # A definite failure of the current command wins over stale targets.
                values = None
            elif self.write_targets:
                readback_started = time.monotonic()
                values, attempts, last_read_error = await self._confirm_cloud_write(revision, command)
                readback_ms = (time.monotonic() - readback_started) * 1000
            else:
                readback_started = time.monotonic()
                read = self.backend.read_after_write if cloud else self.backend.read
                values = await self._read_state(read, revision=revision)
                readback_ms = (time.monotonic() - readback_started) * 1000
                attempts = 1
            if revision != self.write_revision:
                finish("被新指令取代", attempts=attempts, readback_ms=readback_ms)
                return
            affected = self.write_targets.keys() | {name}
            self.write_targets.clear()
            if values is not None:
                self._publish_state(values, immediate=affected if immediate else ())
            for changed in affected:
                if changed in self.confirmed and (values is None or changed in self.missing):
                    previous = self.confirmed[changed]
                    if immediate:
                        self._publish_immediately(changed, previous)
                    else:
                        self.characteristics[changed].set_value(previous)
            if command is not None:
                valid = values is not None and name not in self.missing
                actual = self.confirmed.get(name) if valid else None
                if valid and actual == command.target:
                    result = "云写未确认但回读已匹配" if command.write_unconfirmed else "回读确认"
                elif not valid:
                    result = "失败"
                else:
                    result = "不一致"
                if result == "失败":
                    reason = last_read_error or command.write_error or "回读未获得有效状态"
                elif command.write_unconfirmed or result == "不一致":
                    reason = command.write_error
                else:
                    reason = None
                finish(result, actual=actual if result != "失败" else None,
                       attempts=attempts, readback_ms=readback_ms, reason=reason)

    async def run(self):
        loop = asyncio.get_running_loop()
        deadline = loop.time()
        while not self.driver.aio_stop_event.is_set():
            await self.refresh(poll=True)
            delay = self.spec.poll_interval
            if self.batched_poll:
                # Keep accessories on the same cadence independent of request duration.
                now = loop.time()
                deadline += delay
                if deadline <= now:
                    deadline = now + delay
                delay = deadline - now
            try:
                await asyncio.wait_for(self.driver.aio_stop_event.wait(), delay)
            except TimeoutError:
                continue

    async def stop(self):
        pending = self.pending.copy()
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
