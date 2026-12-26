import asyncio
import base64
import contextlib
import hashlib
import io
import json
import tempfile
import time
import tomllib
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import tomlkit
from micloud import miutils

from mi_bridge.__main__ import make_driver
from mi_bridge.backends import Cloud, CloudDevice, DeviceError, LanDevice, Property
from mi_bridge.errors import NetworkError, RejectedError, UnconfirmedWriteError
from mi_bridge.config import build_device, load_config
from vendor.mini_miio import BasemiIO, HELLO

ROOT = Path(__file__).resolve().parents[1]


class BridgeTest(unittest.IsolatedAsyncioTestCase):
    async def test_cloud_power_ignores_stale_reads_and_reports_final_state_to_home(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Hallway", "kind": "switch", "backend": "cloud",
            "did": "fixture", "properties": {"on": [2, 1]},
        }, cloud)]
        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[18]
            on = switch.characteristics["On"]
            iid = switch.iid_manager.get_iid(on)
            readings = iter([False])
            priority_reads = []

            async def request(endpoint, _data, *, priority=False):
                if endpoint.endswith("/set"):
                    return [{"siid": 2, "piid": 1, "code": 1}]
                value = next(readings)
                if priority:
                    priority_reads.append(value)
                    self.assertIs(on.value, requested)
                return [{"siid": 2, "piid": 1, "code": 0, "value": value}]

            async def set_power(value):
                driver.set_characteristics({"characteristics": [{"aid": 18, "iid": iid, "value": value}]},
                                           ("127.0.0.1", 43210))
                await asyncio.gather(*switch.pending)

            with (patch.object(cloud, "request", side_effect=request),
                  patch.object(switch, "publish") as publish,
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0))):
                await switch.refresh()
                requested = True
                readings = iter([False, False, True])
                await set_power(requested)
                self.assertEqual(priority_reads, [False, False, True])
                self.assertIs(on.value, True)
                self.assertIs(switch.confirmed["On"], True)
                publish.assert_called_with(True, on, immediate=True)

                requested = False
                readings = iter([True, True, True])
                await set_power(requested)
                self.assertIs(on.value, True)
                publish.assert_called_with(True, on, immediate=True)

                polling = asyncio.Event()
                release_poll = asyncio.Event()
                prop = switch.spec.properties["on"]

                async def stale_poll(_props):
                    polling.set()
                    await release_poll.wait()
                    return {prop: True}

                with patch.object(switch.backend, "poll", side_effect=stale_poll):
                    poll = asyncio.create_task(switch.refresh(poll=True))
                    await polling.wait()
                    try:
                        readings = iter([False])
                        await asyncio.wait_for(set_power(False), 1)
                    finally:
                        release_poll.set()
                        await poll
                self.assertIs(on.value, False)
                self.assertIs(switch.confirmed["On"], False)

    async def test_next_cloud_write_interrupts_stale_confirmation_delay(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Switch", "kind": "switch", "backend": "cloud",
            "did": "fixture", "properties": {"on": [2, 1]},
        }, cloud)]
        first_readback = asyncio.Event()
        writes = []

        async def request(endpoint, data, *, priority=False):
            row = data["params"][0]
            if endpoint.endswith("/set"):
                writes.append(row["value"])
                return [{**row, "code": 1}]
            if priority and writes == [True]:
                first_readback.set()
            return [{**row, "code": 0, "value": False}]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[18]
            iid = switch.iid_manager.get_iid(switch.characteristics["On"])

            def set_power(value):
                driver.set_characteristics({"characteristics": [{"aid": 18, "iid": iid, "value": value}]},
                                           ("127.0.0.1", 43210))

            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 30))):
                await switch.refresh()
                set_power(True)
                await asyncio.wait_for(first_readback.wait(), 1)
                set_power(False)
                await asyncio.wait_for(asyncio.gather(*switch.pending), 1)
            self.assertEqual(writes, [True, False])
            self.assertIs(switch.confirmed["On"], False)

    async def test_cloud_brightness_and_color_temperature_wait_for_readback(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Lamp", "kind": "light", "backend": "cloud", "did": "fixture",
            "properties": {"on": [2, 1], "brightness": [2, 2], "color_temperature": [2, 3]},
        }, cloud)]
        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            lamp = driver.accessory.accessories[18]
            chars = lamp.characteristics
            expected = {"Brightness": 90, "ColorTemperature": 250}
            requested = {}
            readbacks = 0

            async def request(endpoint, data, *, priority=False):
                nonlocal readbacks
                if endpoint.endswith("/set"):
                    for row in data["params"]:
                        requested[row["piid"]] = row["value"]
                    return [{**row, "code": 1} for row in data["params"]]
                values = {1: True, 2: 35, 3: 3000}
                if priority:
                    readbacks += 1
                    for name, value in expected.items():
                        self.assertEqual(chars[name].value, value)
                    if readbacks == 2:
                        # The device quantizes Kelvin. Both values map to the same HomeKit mired.
                        values.update({**requested, 3: 4001})
                return [{**row, "code": 0, "value": values[row["piid"]]} for row in data["params"]]

            with (patch.object(cloud, "request", side_effect=request),
                  patch.object(lamp, "publish") as publish,
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0))):
                await lamp.refresh()
                publish.reset_mock()
                driver.set_characteristics({"characteristics": [
                    {"aid": 18, "iid": lamp.iid_manager.get_iid(chars[name]), "value": value}
                    for name, value in expected.items()
                ]}, ("127.0.0.1", 43210))
                await asyncio.gather(*lamp.pending)
                self.assertEqual(readbacks, 2)
                for name, value in expected.items():
                    self.assertEqual(lamp.confirmed[name], value)
                    publish.assert_any_call(value, chars[name], immediate=True)

    async def test_cloud_unconfirmed_write_uses_bounded_readback_and_logs_once(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Hallway", "kind": "switch", "backend": "cloud",
            "did": "secret-fixture-did", "properties": {"on": [2, 1]},
        }, cloud)]
        writes = []
        priority_reads = []
        readings = iter([False, True])

        async def request(endpoint, data, *, priority=False):
            row = data["params"][0]
            if endpoint.endswith("/set"):
                writes.append(row["value"])
                return [{**row, "code": -704042011}]
            if not priority:
                return [{**row, "code": 0, "value": False}]
            value = next(readings)
            priority_reads.append(value)
            return [{**row, "code": 0, "value": value}]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[18]
            on = switch.characteristics["On"]
            iid = switch.iid_manager.get_iid(on)

            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await switch.refresh()
                driver.set_characteristics(
                    {"characteristics": [{"aid": 18, "iid": iid, "value": True}]}, ("127.0.0.1", 43210),
                )
                await asyncio.gather(*switch.pending)
            output = "\n".join(logs.output)
            self.assertEqual(writes, [True])
            self.assertEqual(priority_reads, [False, True])
            self.assertIs(on.value, True)
            self.assertIs(switch.confirmed["On"], True)
            self.assertIn("控制 接收时间=", output)
            self.assertIn("序号=1 属性=On 目标=True（开） 结果=云写未确认但回读已匹配", output)
            self.assertIn("回读次数=2", output)
            for field in ("排队=", "写请求=", "回读=", "总计="):
                self.assertIn(field, output)
            self.assertIn("-704042011", output)
            self.assertNotIn("secret-fixture-did", output)
            self.assertNotIn("Siri", output)

    async def test_cloud_timeout_write_reads_back_once_for_lamp_brightness(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Lamp", "kind": "light", "backend": "cloud", "did": "secret-lamp-did",
            "properties": {"on": [2, 1], "brightness": [2, 2], "color_temperature": [2, 3]},
        }, cloud)]
        writes = []
        priority_reads = []

        async def request(endpoint, data, *, priority=False):
            if endpoint.endswith("/set"):
                writes.append(data["params"][0]["value"])
                raise NetworkError("米家云连接失败或超时")
            if priority:
                priority_reads.append(True)
            values = {1: True, 2: 70 if priority else 55, 3: 3000}
            return [
                {**row, "code": 0, "value": values[row["piid"]]} for row in data["params"]
            ]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            lamp = driver.accessory.accessories[18]
            brightness = lamp.characteristics["Brightness"]
            iid = lamp.iid_manager.get_iid(brightness)

            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await lamp.refresh()
                driver.set_characteristics(
                    {"characteristics": [{"aid": 18, "iid": iid, "value": 70}]}, ("127.0.0.1", 43210),
                )
                await asyncio.gather(*lamp.pending)
            output = "\n".join(logs.output)
            self.assertEqual(writes, [70])
            self.assertEqual(len(priority_reads), 1)
            self.assertEqual(lamp.confirmed["Brightness"], 70)
            self.assertEqual(brightness.value, 70)
            self.assertIn("属性=Brightness 目标=70 结果=云写未确认但回读已匹配", output)
            self.assertIn("米家云连接失败或超时", output)
            self.assertIn("回读次数=1", output)
            self.assertNotIn("secret-lamp-did", output)

    async def test_cloud_unconfirmed_write_reports_actual_when_readback_never_matches(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Switch", "kind": "switch", "backend": "cloud",
            "did": "fixture", "properties": {"on": [2, 1]},
        }, cloud)]
        writes = []
        priority_reads = []

        async def request(endpoint, data, *, priority=False):
            row = data["params"][0]
            if endpoint.endswith("/set"):
                writes.append(row["value"])
                return [{**row, "code": -704042011}]
            if priority:
                priority_reads.append(priority)
            return [{**row, "code": 0, "value": False}]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[18]
            on = switch.characteristics["On"]
            iid = switch.iid_manager.get_iid(on)

            with (patch.object(cloud, "request", side_effect=request),
                  patch.object(switch, "publish") as publish,
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await switch.refresh()
                driver.set_characteristics(
                    {"characteristics": [{"aid": 18, "iid": iid, "value": True}]}, ("127.0.0.1", 43210),
                )
                await asyncio.gather(*switch.pending)
                publish.assert_called_with(False, on, immediate=True)
            output = "\n".join(logs.output)
            self.assertEqual(writes, [True])
            self.assertEqual(priority_reads, [True, True, True])
            self.assertIs(on.value, False)
            self.assertIs(switch.confirmed["On"], False)
            self.assertIn("属性=On 目标=True（开） 结果=不一致 实际=False（关）", output)
            self.assertIn("回读次数=3", output)
            self.assertNotIn("Siri", output)

    async def test_cloud_unconfirmed_write_preempted_by_newer_command(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Switch", "kind": "switch", "backend": "cloud",
            "did": "fixture", "properties": {"on": [2, 1]},
        }, cloud)]
        writes = []
        first_readback = asyncio.Event()

        async def request(endpoint, data, *, priority=False):
            row = data["params"][0]
            if endpoint.endswith("/set"):
                writes.append(row["value"])
                code = -704042011 if row["value"] is True else 1
                return [{**row, "code": code}]
            if priority and writes == [True]:
                first_readback.set()
            return [{**row, "code": 0, "value": False}]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[18]
            on = switch.characteristics["On"]
            iid = switch.iid_manager.get_iid(on)

            def set_power(value):
                driver.set_characteristics(
                    {"characteristics": [{"aid": 18, "iid": iid, "value": value}]}, ("127.0.0.1", 43210),
                )

            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 30)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await switch.refresh()
                set_power(True)
                await asyncio.wait_for(first_readback.wait(), 1)
                set_power(False)
                await asyncio.wait_for(asyncio.gather(*switch.pending), 1)
            output = "\n".join(logs.output)
            self.assertEqual(writes, [True, False])
            self.assertIs(on.value, False)
            self.assertIs(switch.confirmed["On"], False)
            self.assertIn("序号=1 属性=On 目标=True（开） 结果=被新指令取代", output)
            self.assertIn("序号=2 属性=On 目标=False（关） 结果=回读确认", output)

    async def test_cloud_definite_auth_or_protocol_failure_does_not_repeat_requests(self):
        for error, summary in (
            (RejectedError("米家云会话已失效或权限不足，请重新扫码并检查区服"), "米家云明确拒绝请求"),
            (RejectedError("米家云 HTTP 500", codes=(500,)), "米家云明确拒绝请求（500）"),
        ):
            with self.subTest(summary=summary):
                config = load_config(ROOT / "config.mock.toml")
                config.address = "127.0.0.1"
                cloud = Cloud("cn", Path("unused"))
                config.devices = [build_device({
                    "aid": 18, "name": "Switch", "kind": "switch", "backend": "cloud",
                    "did": "fixture", "properties": {"on": [2, 1]},
                }, cloud)]
                writes = 0
                reads = 0

                async def request(endpoint, data, *, priority=False):
                    nonlocal writes, reads
                    row = data["params"][0]
                    if endpoint.endswith("/set"):
                        writes += 1
                        raise error
                    reads += 1
                    return [{**row, "code": 0, "value": False}]

                with tempfile.TemporaryDirectory() as directory:
                    config.state_dir = Path(directory)
                    driver = make_driver(config, advertise=False)
                    switch = driver.accessory.accessories[18]
                    on = switch.characteristics["On"]
                    iid = switch.iid_manager.get_iid(on)
                    with (patch.object(cloud, "request", side_effect=request),
                          patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                          self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                        await switch.refresh()
                        reads = 0
                        driver.set_characteristics(
                            {"characteristics": [{"aid": 18, "iid": iid, "value": True}]},
                            ("127.0.0.1", 43210),
                        )
                        await asyncio.gather(*switch.pending)
                    output = "\n".join(logs.output)
                    self.assertEqual(writes, 1)
                    self.assertEqual(reads, 0)
                    self.assertIs(on.value, False)
                    self.assertIn("结果=失败", output)
                    self.assertIn(summary, output)
                    self.assertIn("回读次数=0", output)

    async def test_cloud_readback_auth_failure_stops_after_one_request(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Switch", "kind": "switch", "backend": "cloud",
            "did": "fixture", "properties": {"on": [2, 1]},
        }, cloud)]
        writes = 0
        reads = 0

        async def request(endpoint, data, *, priority=False):
            nonlocal writes, reads
            row = data["params"][0]
            if endpoint.endswith("/set"):
                writes += 1
                return [{**row, "code": -704042011}]
            reads += 1
            if writes:
                raise RejectedError("fake-token-in-readback 米家云会话已失效", codes=(401,))
            return [{**row, "code": 0, "value": False}]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[18]
            on = switch.characteristics["On"]
            iid = switch.iid_manager.get_iid(on)
            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await switch.refresh()
                reads = 0
                driver.set_characteristics(
                    {"characteristics": [{"aid": 18, "iid": iid, "value": True}]}, ("127.0.0.1", 43210),
                )
                await asyncio.gather(*switch.pending)
            output = "\n".join(logs.output)
            self.assertEqual(writes, 1)
            self.assertEqual(reads, 1)
            self.assertIs(on.value, False)
            self.assertIn("结果=失败", output)
            self.assertIn("米家云明确拒绝请求（401）", output)
            self.assertIn("回读次数=1", output)
            self.assertNotIn("fake-token-in-readback", output)

    async def test_cloud_multi_property_logs_current_property_match(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Lamp", "kind": "light", "backend": "cloud", "did": "fixture",
            "properties": {"on": [2, 1], "brightness": [2, 2], "color_temperature": [2, 3]},
        }, cloud)]
        writes = []
        priority_reads = 0

        async def request(endpoint, data, *, priority=False):
            nonlocal priority_reads
            if endpoint.endswith("/set"):
                writes.append((data["params"][0]["piid"], data["params"][0]["value"]))
                return [{**data["params"][0], "code": 1}]
            if priority:
                priority_reads += 1
            values = {1: True, 2: 55, 3: 4000 if priority else 3000}
            return [{**row, "code": 0, "value": values[row["piid"]]} for row in data["params"]]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            lamp = driver.accessory.accessories[18]
            chars = lamp.characteristics
            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await lamp.refresh()
                driver.set_characteristics({"characteristics": [
                    {"aid": 18, "iid": lamp.iid_manager.get_iid(chars["Brightness"]), "value": 90},
                    {"aid": 18, "iid": lamp.iid_manager.get_iid(chars["ColorTemperature"]), "value": 250},
                ]}, ("127.0.0.1", 43210))
                await asyncio.gather(*lamp.pending)
            output = "\n".join(logs.output)
            self.assertEqual(writes, [(2, 90), (3, 4000)])
            self.assertEqual(priority_reads, 3)
            self.assertEqual(lamp.confirmed["Brightness"], 55)
            self.assertEqual(lamp.confirmed["ColorTemperature"], 250)
            self.assertIn("序号=1 属性=Brightness 目标=90 结果=被新指令取代", output)
            self.assertIn("序号=2 属性=ColorTemperature 目标=250 结果=回读确认 实际=250", output)

    async def test_cloud_multi_property_stops_when_previous_property_matches_second_read(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Lamp", "kind": "light", "backend": "cloud", "did": "fixture",
            "properties": {"on": [2, 1], "brightness": [2, 2], "color_temperature": [2, 3]},
        }, cloud)]
        priority_reads = 0

        async def request(endpoint, data, *, priority=False):
            nonlocal priority_reads
            if endpoint.endswith("/set"):
                return [{**data["params"][0], "code": 1}]
            if priority:
                priority_reads += 1
            brightness = 90 if priority and priority_reads >= 2 else 55
            values = {1: True, 2: brightness, 3: 4000 if priority else 3000}
            return [{**row, "code": 0, "value": values[row["piid"]]} for row in data["params"]]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            lamp = driver.accessory.accessories[18]
            chars = lamp.characteristics
            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await lamp.refresh()
                driver.set_characteristics({"characteristics": [
                    {"aid": 18, "iid": lamp.iid_manager.get_iid(chars["Brightness"]), "value": 90},
                    {"aid": 18, "iid": lamp.iid_manager.get_iid(chars["ColorTemperature"]), "value": 250},
                ]}, ("127.0.0.1", 43210))
                await asyncio.gather(*lamp.pending)
            output = "\n".join(logs.output)
            self.assertEqual(priority_reads, 2)
            self.assertEqual(lamp.confirmed["Brightness"], 90)
            self.assertEqual(lamp.confirmed["ColorTemperature"], 250)
            self.assertIn("序号=2 属性=ColorTemperature 目标=250 结果=回读确认 实际=250", output)

    async def test_cloud_definite_failure_preempts_stale_target_readback_and_rolls_back(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Lamp", "kind": "light", "backend": "cloud", "did": "fixture",
            "properties": {"on": [2, 1], "brightness": [2, 2], "color_temperature": [2, 3]},
        }, cloud)]
        writes = []
        priority_reads = 0

        async def request(endpoint, data, *, priority=False):
            nonlocal priority_reads
            if endpoint.endswith("/set"):
                row = data["params"][0]
                writes.append((row["piid"], row["value"]))
                if row["piid"] == 3:
                    raise RejectedError("米家云会话已失效", codes=(403,))
                return [{**row, "code": 1}]
            if priority:
                priority_reads += 1
            values = {1: True, 2: 90, 3: 4000} if priority else {1: True, 2: 55, 3: 3000}
            return [{**row, "code": 0, "value": values[row["piid"]]} for row in data["params"]]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            lamp = driver.accessory.accessories[18]
            chars = lamp.characteristics
            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await lamp.refresh()
                driver.set_characteristics({"characteristics": [
                    {"aid": 18, "iid": lamp.iid_manager.get_iid(chars["Brightness"]), "value": 90},
                    {"aid": 18, "iid": lamp.iid_manager.get_iid(chars["ColorTemperature"]), "value": 250},
                ]}, ("127.0.0.1", 43210))
                await asyncio.gather(*lamp.pending)
            output = "\n".join(logs.output)
            self.assertEqual(writes, [(2, 90), (3, 4000)])
            self.assertEqual(priority_reads, 0)
            self.assertEqual(lamp.confirmed["Brightness"], 55)
            self.assertEqual(chars["Brightness"].value, 55)
            self.assertEqual(lamp.confirmed["ColorTemperature"], 333)
            self.assertEqual(chars["ColorTemperature"].value, 333)
            self.assertIn("序号=2 属性=ColorTemperature 目标=250 结果=失败", output)
            self.assertIn("米家云明确拒绝请求（403）", output)
            self.assertIn("回读次数=0", output)
            self.assertNotIn("结果=回读确认", output)

    async def test_cloud_control_log_uses_safe_summary_with_numeric_code(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Switch", "kind": "switch", "backend": "cloud",
            "did": "fixture", "properties": {"on": [2, 1]},
        }, cloud)]
        writes = 0

        async def request(endpoint, data, *, priority=False):
            nonlocal writes
            row = data["params"][0]
            if endpoint.endswith("/set"):
                writes += 1
                raise UnconfirmedWriteError(
                    "MIoT 写入未获确认（2.1: fake-token-secret-abc）",
                    codes=(-704042011, "fake-non-numeric-code"),
                )
            return [{**row, "code": 0, "value": True if priority else False}]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[18]
            on = switch.characteristics["On"]
            iid = switch.iid_manager.get_iid(on)
            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await switch.refresh()
                driver.set_characteristics(
                    {"characteristics": [{"aid": 18, "iid": iid, "value": True}]}, ("127.0.0.1", 43210),
                )
                await asyncio.gather(*switch.pending)
            output = "\n".join(logs.output)
            self.assertEqual(writes, 1)
            self.assertIs(switch.confirmed["On"], True)
            self.assertIn("原因=MIoT 写入未获确认（-704042011）", output)
            self.assertNotIn("fake-token-secret-abc", output)
            self.assertNotIn("fake-non-numeric-code", output)

    async def test_paired_switch_keeps_homekit_identity_and_last_accepted_command(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        raw = {
            "aid": 25, "name": "Curtain", "backend": "mock",
            "properties": {"command": [3, 12], "status": [2, 2]},
            "initial": {"status": 9},
        }
        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            config.devices = [build_device({**raw, "kind": "momentary_switch", "command_value": 11}, None)]
            original = make_driver(config, advertise=False).accessory.accessories[25]
            original_iid = original.iid_manager.get_iid(original.characteristics["On"])
            config.devices = [build_device({**raw, "kind": "paired_switch", "command_values": {"on": 11, "off": 12}}, None)]
            driver = make_driver(config, advertise=False)
            switch = driver.accessory.accessories[25]
            characteristic = switch.characteristics["On"]
            self.assertEqual(switch.iid_manager.get_iid(characteristic), original_iid)
            self.assertEqual(switch.category, original.category)
            self.assertIsNotNone(switch.get_service("Switch"))
            await switch.refresh()

            async def toggle(value):
                driver.set_characteristics(
                    {"characteristics": [{"aid": switch.aid, "iid": original_iid, "value": value}]}, ("127.0.0.1", 43210),
                )
                await asyncio.gather(*switch.pending)

            command = switch.spec.properties["command"]
            with (patch.object(switch.backend, "write", wraps=switch.backend.write) as write,
                  patch.object(switch.backend, "read", wraps=switch.backend.read) as read,
                  patch.object(switch, "publish") as publish):
                await toggle(True)
                write.assert_awaited_once_with({command: 11})
                read.assert_not_awaited()
                publish.assert_called_with(True, characteristic, immediate=True)
                self.assertIs(characteristic.value, True)
            restored = make_driver(config, advertise=False).accessory.accessories[25]
            await restored.refresh()
            self.assertIs(restored.characteristics["On"].value, True)
            with (patch.object(switch.backend, "write", side_effect=DeviceError("rejected")),
                  patch.object(switch, "publish") as publish):
                await toggle(False)
                publish.assert_called_with(True, characteristic, immediate=True)
                self.assertIs(characteristic.value, True)
            with patch.object(switch.backend, "write", wraps=switch.backend.write) as write:
                await toggle(False)
                write.assert_awaited_once_with({command: 12})
                self.assertIs(characteristic.value, False)

    async def test_momentary_switch_sends_one_command_and_resets(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        config.devices = [build_device({
            "aid": 2, "name": "Curtain open", "kind": "momentary_switch", "backend": "mock",
            "properties": {"command": [3, 12], "status": [2, 2]},
            "initial": {"status": 0}, "command_value": 11,
        }, None)]
        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            button, = driver.accessory.accessories.values()
            characteristic = button.characteristics["On"]
            iid = button.iid_manager.get_iid(characteristic)
            props = button.spec.properties

            async def press(value):
                driver.set_characteristics(
                    {"characteristics": [{"aid": button.aid, "iid": iid, "value": value}]},
                    ("127.0.0.1", 43210),
                )
                await asyncio.gather(*button.pending)

            with patch.object(button.backend, "read", wraps=button.backend.read) as read:
                await button.refresh()
                self.assertEqual(tuple(read.await_args.args[0]), (props["status"],))
                self.assertIs(characteristic.value, False)
            with patch.object(button.backend, "write", wraps=button.backend.write) as write:
                await press(False)
                write.assert_not_awaited()
                await press(True)
                write.assert_awaited_once_with({props["command"]: 11})
                self.assertIs(characteristic.value, False)
            with patch.object(button.backend, "write", side_effect=DeviceError("unavailable")) as write:
                await press(True)
                write.assert_awaited_once_with({props["command"]: 11})
                self.assertIs(characteristic.value, False)

    async def test_cloud_outlet_keeps_single_readback_without_control_log(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        cloud = Cloud("cn", Path("unused"))
        config.devices = [build_device({
            "aid": 18, "name": "Outlet", "kind": "outlet", "backend": "cloud", "did": "fixture",
            "properties": {"on": [2, 1], "electric_power": [11, 2]},
        }, cloud)]
        writes = 0
        priority_reads = 0

        async def request(endpoint, data, *, priority=False):
            nonlocal writes, priority_reads
            rows = data["params"]
            if endpoint.endswith("/set"):
                writes += 1
                return [{**rows[0], "code": -704042011}]
            if priority:
                priority_reads += 1
            values = {1: False, 2: 0}
            return [{**row, "code": 0, "value": values[row["piid"]]} for row in rows]

        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            outlet = driver.accessory.accessories[18]
            on = outlet.characteristics["On"]
            iid = outlet.iid_manager.get_iid(on)
            with (patch.object(cloud, "request", side_effect=request),
                  patch("mi_bridge.accessories.WRITE_READBACK_DELAYS", (0, 0, 0)),
                  self.assertLogs("mi_bridge.accessories", level="INFO") as logs):
                await outlet.refresh()
                priority_reads = 0
                driver.set_characteristics(
                    {"characteristics": [{"aid": 18, "iid": iid, "value": True}]}, ("127.0.0.1", 43210),
                )
                await asyncio.gather(*outlet.pending)
            output = "\n".join(logs.output)
            self.assertEqual(writes, 1)
            self.assertEqual(priority_reads, 1)
            self.assertIs(on.value, False)
            self.assertNotIn("控制 接收时间=", output)

    async def test_outlet_and_temperature_humidity_services(self):
        config = load_config(ROOT / "config.mock.toml")
        config.address = "127.0.0.1"
        config.devices = [
            build_device({
                "aid": 2, "name": "Outlet", "kind": "outlet", "backend": "mock",
                "properties": {"on": [2, 1], "electric_power": [11, 2]},
                "initial": {"on": False, "electric_power": 0},
            }, None),
            build_device({
                "aid": 3, "name": "Sensor", "kind": "temperature_humidity", "backend": "mock",
                "properties": {"temperature": [2, 1], "humidity": [2, 2], "battery_level": [3, 1]},
                "initial": {"temperature": 21.3, "humidity": 44, "battery_level": 32},
            }, None),
        ]
        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            outlet, sensor = driver.accessory.accessories.values()
            await asyncio.gather(outlet.refresh(), sensor.refresh())
            self.assertIsNotNone(outlet.get_service("Outlet"))
            for service in ("TemperatureSensor", "HumiditySensor", "BatteryService"):
                self.assertIsNotNone(sensor.get_service(service))
            values = {name: char.value for name, char in sensor.characteristics.items()}
            self.assertEqual(values, {
                "CurrentTemperature": 21.3, "CurrentRelativeHumidity": 44,
                "BatteryLevel": 32, "ChargingState": 2, "StatusLowBattery": 0,
            })
            sensor.backend.values[sensor.spec.properties["battery_level"]] = 20
            await sensor.refresh()
            self.assertEqual(sensor.characteristics["StatusLowBattery"].value, 1)

            on = outlet.characteristics["On"]
            iid = outlet.iid_manager.get_iid(on)
            driver.set_characteristics(
                {"characteristics": [{"aid": outlet.aid, "iid": iid, "value": True}]},
                ("127.0.0.1", 43210),
            )
            await asyncio.gather(*outlet.pending)
            self.assertIs(outlet.backend.values[outlet.spec.properties["on"]], True)
            self.assertIs(outlet.characteristics["OutletInUse"].value, False)
            outlet.backend.values[outlet.spec.properties["electric_power"]] = 10
            await outlet.refresh()
            self.assertIs(outlet.characteristics["OutletInUse"].value, True)

    async def test_climate_can_follow_a_shared_mode(self):
        sample = ROOT / "config.mock.toml"
        config = load_config(sample)
        with sample.open("rb") as file:
            climate = tomllib.load(file)["devices"][-1]
        config.devices = [build_device({**climate, "control_mode": False}, None)]
        config.address = "127.0.0.1"
        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            ac, = driver.accessory.accessories.values()
            await ac.refresh()
            target_mode = ac.characteristics["TargetHeatingCoolingState"]
            target_temperature = ac.characteristics["TargetTemperature"]
            mode_iid = ac.iid_manager.get_iid(target_mode)
            temperature_iid = ac.iid_manager.get_iid(target_temperature)
            props = ac.spec.properties

            async def write(iid, value):
                driver.set_characteristics(
                    {"characteristics": [{"aid": ac.aid, "iid": iid, "value": value}]},
                    ("127.0.0.1", 43210),
                )
                await asyncio.gather(*ac.pending)

            with patch.object(ac.backend, "write", wraps=ac.backend.write) as device_write:
                await write(mode_iid, 1)  # Turn on via the HomeKit heat option.
                device_write.assert_awaited_once_with({props["on"]: True})
                self.assertEqual(target_mode.value, 2)  # Actual mode is still cooling.

                ac.backend.values[props["mode"]] = 2  # The central controller selects heat.
                await ac.refresh()
                self.assertEqual(target_mode.value, 1)

                await write(temperature_iid, 23.5)
                device_write.assert_awaited_with({props["target_temperature"]: 23.5})
                await write(mode_iid, 0)
                device_write.assert_awaited_with({props["on"]: False})
                self.assertEqual(target_mode.value, 0)

    async def test_homekit_write_and_readback(self):
        with tempfile.TemporaryDirectory() as directory:
            config = load_config(ROOT / "config.mock.toml")
            config.address = "127.0.0.1"
            config.port = 0
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            with contextlib.redirect_stdout(io.StringIO()):
                await driver.async_start()

            def value(device, key):
                char = device.characteristics[key]
                iid = device.iid_manager.get_iid(char)
                return driver.get_characteristics([f"{device.aid}.{iid}"])["characteristics"][0]

            def set_value(device, key, new_value):
                iid = device.iid_manager.get_iid(device.characteristics[key])
                reply = driver.set_characteristics(
                    {"characteristics": [{"aid": device.aid, "iid": iid, "value": new_value}]},
                    ("127.0.0.1", 43210),
                )
                self.assertIsNone(reply)

            try:
                light, panel, ac = driver.accessory.accessories.values()
                await asyncio.gather(light.refresh(), panel.refresh(), ac.refresh())

                self.assertIs(value(light, "On")["value"], False)
                self.assertEqual(value(light, "Brightness")["value"], 55)
                self.assertEqual(value(light, "ColorTemperature")["value"], 250)
                self.assertIs(value(panel, "On")["value"], True)
                set_value(light, "On", True)
                set_value(light, "Brightness", 70)
                await asyncio.gather(*light.pending)
                self.assertIs(light.backend.values[light.spec.properties["on"]], True)
                self.assertEqual(value(light, "Brightness")["value"], 70)

                # Toggle the lamp outside HAP. A refresh must notify subscribers
                # through set_value and leave the other lamp unchanged.
                light.backend.values[light.spec.properties["on"]] = False
                await light.refresh()
                self.assertIs(value(light, "On")["value"], False)
                self.assertIs(value(panel, "On")["value"], True)

                set_value(ac, "TargetHeatingCoolingState", 2)
                set_value(ac, "TargetTemperature", 23.5)
                await asyncio.gather(*ac.pending)
                self.assertEqual(value(ac, "TargetHeatingCoolingState")["value"], 2)
                self.assertEqual(value(ac, "TargetTemperature")["value"], 23.5)
                self.assertEqual(value(ac, "CurrentTemperature")["value"], 27.5)
                self.assertEqual(value(ac, "CurrentHeatingCoolingState")["value"], 2)

                with patch.object(light.backend, "write", side_effect=DeviceError("test failure")):
                    set_value(light, "On", True)
                    await asyncio.gather(*light.pending)
                self.assertIs(value(light, "On")["value"], False)

                with patch.object(light.backend, "read", side_effect=DeviceError("test disconnect")):
                    await light.refresh()
                self.assertEqual(value(light, "On")["status"], -70402)
                await light.refresh()
                self.assertIs(value(light, "On")["value"], False)
            finally:
                await driver.async_stop()


class FakeMiio(asyncio.DatagramProtocol):
    token = "13371337133713371337133713371337"

    def __init__(self):
        self.crypto = BasemiIO("127.0.0.1", self.token)
        self.value = False

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, raw, address):
        header = bytes.fromhex("213100200000000000001234") + int(time.time()).to_bytes(4, "big")
        if raw == HELLO:
            self.transport.sendto(header + bytes(16), address)
            return
        request = json.loads(self.crypto._unpack_raw(raw).rstrip(b"\0"))
        if request["method"] == "set_properties":
            self.value = request["params"][0]["value"]
        result = [{**request["params"][0], "code": 0, "value": self.value}]
        encrypted = self.crypto._encrypt(json.dumps({"id": request["id"], "result": result}).encode())
        header = header[:2] + (len(encrypted) + 32).to_bytes(2, "big") + header[4:]
        checksum = hashlib.md5(header + bytes.fromhex(self.token) + encrypted).digest()
        self.transport.sendto(header + checksum + encrypted, address)


class TransportTest(unittest.IsolatedAsyncioTestCase):
    async def test_cloud_control_bypasses_queued_polls_without_overlapping_requests(self):
        cloud = Cloud("cn", Path("unused"))
        order = []
        reading = asyncio.Event()
        release = asyncio.Event()

        async def request(_post, _endpoint, data):
            self.assertTrue(cloud.lock.locked())
            name = data.get("name", "queued poll batch")
            order.append(name)
            if name == "active poll":
                reading.set()
                await release.wait()
            if name == "queued poll batch":
                self.assertEqual(len(data["params"]), 3)
                return [
                    {**row, "code": -1 if row["did"] == "offline" else 0, "value": row["did"] == "lamp"}
                    for row in reversed(data["params"])
                ]
            return name

        prop = Property(2, 1)
        lamp = CloudDevice(cloud, "lamp")
        fan = CloudDevice(cloud, "fan")
        offline = CloudDevice(cloud, "offline")
        with (patch("mi_bridge.backends.asyncio.to_thread", side_effect=request),
              patch("mi_bridge.backends.POLL_BATCH_WINDOW", 0)):
            active = asyncio.create_task(cloud.request("miotspec/prop/get", {"name": "active poll"}))
            await reading.wait()
            queued = [asyncio.create_task(device.poll([prop])) for device in (lamp, fan, lamp, offline)]
            async with asyncio.timeout(1):
                while cloud.poller.task is None or cloud.poller.polls:
                    await asyncio.sleep(0)
            write = asyncio.create_task(cloud.request("miotspec/prop/set", {"name": "control"}))
            await asyncio.sleep(0)
            confirmation = asyncio.create_task(cloud.request("miotspec/prop/get", {"name": "confirmation"}, priority=True))
            await asyncio.sleep(0)
            self.assertEqual(order, ["active poll"])
            release.set()
            _, _, _, *values = await asyncio.wait_for(
                asyncio.gather(active, write, confirmation, *queued, return_exceptions=True), 1,
            )
        self.assertEqual(order, ["active poll", "control", "confirmation", "queued poll batch"])
        self.assertEqual(values[:3], [{prop: True}, {prop: False}, {prop: True}])
        self.assertIsInstance(values[3], DeviceError)
        await cloud.close()

    async def test_lan_climate_polling_uses_two_batches_and_falls_back_to_individual_reads(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.toml"
            path.write_text(tomlkit.dumps({"devices": [{
                "aid": 30 + index, "name": f"Zone {index}", "kind": "climate", "backend": "lan",
                "host": "127.0.0.1", "token_env": "LAN_TEST_TOKEN" if index < 6 else "OTHER_TEST_TOKEN",
                "did": f"test.{index}", "mode_values": {"heat": 1},
                "properties": {"on": [2, 1], "mode": [2, 2], "current_temperature": [2, 3],
                               "target_temperature": [2, 4]},
            } for index in range(7)]}))
            with patch.dict("os.environ", {"LAN_TEST_TOKEN": FakeMiio.token, "OTHER_TEST_TOKEN": "0" * 32}):
                zones = load_config(path).devices
        poller = zones[0].backend.poller
        self.assertIsNotNone(poller)
        self.assertTrue(all(zone.backend.poller is poller for zone in zones[:6]))
        self.assertIsNone(zones[6].backend.poller)

        batch_sizes = []

        async def fetch(params):
            batch_sizes.append(len(params))
            return [{**row, "code": 0, "value": row["did"]} for row in reversed(params)]

        with (patch.object(poller, "fetch", side_effect=fetch),
              patch("mi_bridge.backends.POLL_BATCH_WINDOW", 0)):
            results = await asyncio.gather(*(zone.backend.poll(zone.readable_properties.values()) for zone in zones[:6]))
        self.assertEqual(batch_sizes, [12, 12])
        for index, result in enumerate(results):
            self.assertEqual(len(result), 4)
            self.assertEqual(set(result.values()), {f"test.{index}"})

        backend = zones[0].backend
        prop = Property(2, 1)
        rows_without_did = [{"siid": 2, "piid": 1, "code": 0, "value": True}]
        with (patch.object(poller, "fetch", return_value=rows_without_did),
              patch.object(backend, "_get", return_value=rows_without_did) as get):
            self.assertEqual(await backend.poll([prop]), {prop: True})
            get.assert_called_once()
        await poller.close()

    async def test_lan_round_trip(self):
        loop = asyncio.get_running_loop()
        transport, _ = await loop.create_datagram_endpoint(FakeMiio, local_addr=("127.0.0.1", 0))
        try:
            light = LanDevice("127.0.0.1", FakeMiio.token)
            light.client.addr = transport.get_extra_info("sockname")
            prop = Property(2, 1)
            self.assertFalse((await light.read([prop]))[prop])
            await light.write({prop: True})
            self.assertTrue((await light.read([prop]))[prop])
        finally:
            transport.close()

    def test_only_repeated_shared_read_426_signals_and_never_replays(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            shared = path / "app-cloud-session.json"
            hint = path / "app-cloud-426"
            generation = "12345678-1234-4321-ABCD-123456789ABC"
            credentials = {"userId": "123", "serviceToken": "fixture", "region": "cn",
                           "ssecurity": base64.b64encode(b"s" * 16).decode()}
            legacy = path / "legacy.json"
            legacy.write_text(json.dumps(credentials))
            cloud = Cloud("cn", legacy, app_session_dir=path)
            session = miutils.get_session()
            response = Mock(status_code=426, headers={})

            def fail(action="get"):
                with self.assertRaisesRegex(DeviceError, "HTTP 426"):
                    cloud._post("miotspec/prop/" + action, {})

            with (patch("mi_bridge.backends.miutils.get_session", return_value=session),
                  patch.object(session, "post", return_value=response) as post):
                fail()
                fail()
                self.assertFalse(hint.exists())
                shared.write_text(json.dumps({**credentials, "generation": generation}))
                shared.chmod(0o600)
                fail("set")
                fail("set")
                fail()
                response.headers = {"Upgrade": "HTTP/3"}
                fail()
                response.headers = {}
                fail()
                self.assertFalse(hint.exists())
                fail()
                self.assertEqual(hint.read_text(), generation)
                self.assertEqual(hint.stat().st_mode & 0o777, 0o600)
                hint.unlink()
                fail()
                self.assertFalse(hint.exists())
                cloud.recovery_hint.next_hint = 0
                fail()
                self.assertTrue(hint.exists())
                response.status_code = 200
                response.json.return_value = {"code": 0, "result": []}
                cloud._post("miotspec/prop/get", {})
                self.assertFalse(hint.exists())
                self.assertEqual(post.call_count, 11)

    def test_app_cloud_session_replaces_live_credentials_without_using_legacy_after_logout(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            legacy = path / "cloud-session.json"
            shared = path / "app-cloud-session.json"
            security = base64.b64encode(b"s" * 16).decode()
            credentials = {"userId": "123", "serviceToken": "old", "ssecurity": security, "region": "cn"}
            legacy.write_text(json.dumps(credentials))
            cloud = Cloud("cn", legacy, app_session_dir=path)
            self.assertEqual(cloud._credentials()[1], "old")

            shared.write_text(json.dumps({**credentials, "serviceToken": "current"}))
            shared.chmod(0o600)
            self.assertEqual(cloud._credentials()[1], "current")
            shared.write_text(json.dumps({**credentials, "serviceToken": "renewed"}))
            self.assertEqual(cloud._credentials()[1], "renewed")

            shared.write_text(json.dumps({**credentials, "expiresAt": 1}))
            with self.assertRaisesRegex(DeviceError, "授权已过期"):
                cloud._credentials()
            shared.write_text(json.dumps({**credentials, "region": "sg"}))
            with self.assertRaisesRegex(DeviceError, "区服不一致"):
                cloud._credentials()
            shared.write_text(json.dumps({"region": "cn"}))
            with self.assertRaisesRegex(DeviceError, "重新扫码"):
                cloud._credentials()
            shared.chmod(0o644)
            with self.assertRaisesRegex(DeviceError, "权限无效"):
                cloud._credentials()

    async def test_cloud_signed_read_and_write_with_qr_session_format(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "micloud.json"
            security = base64.b64encode(b"x" * 16).decode()
            def save_credentials(token, client_id=None):
                path.write_text(json.dumps({"serviceToken": {
                    "userId": 123, "serviceToken": token, "ssecurity": security, "clientId": client_id,
                }}))

            save_credentials("fake-session", "initial-client")
            cloud = Cloud("sg", path)
            backend = CloudDevice(cloud, "blt.sample")
            prop = Property(2, 1)
            stored = False
            sent_cookies = []
            session = miutils.get_session()

            def post(url, **kwargs):
                nonlocal stored
                self.assertNotIn("response-only", session.cookies)
                session.cookies.set("response-only", "discard-me")
                sent_cookies.append(kwargs["cookies"])
                form = kwargs["data"]
                nonce = miutils.signed_nonce(security, form["_nonce"])
                body = json.loads(miutils.decrypt_rc4(nonce, form["data"]))
                self.assertIn("https://sg.api.io.mi.com/app/miotspec/prop/", url)
                params = body["params"][0]
                self.assertEqual(params["did"], "blt.sample")
                if url.endswith("/set"):
                    stored = params["value"]
                response = Mock(status_code=200)
                response.json.side_effect = ValueError()
                response.text = miutils.encrypt_rc4(nonce, json.dumps({
                    "code": 0, "result": [{**params, "value": stored, "code": 0}],
                }))
                return response

            with (patch("mi_bridge.backends.miutils.get_session", return_value=session) as get_session,
                  patch.object(session, "post", side_effect=post),
                  patch.object(session, "close", wraps=session.close) as close):
                self.assertFalse((await backend.read([prop]))[prop])
                save_credentials("renewed-session")
                await backend.write({prop: True})
                self.assertTrue((await backend.read([prop]))[prop])
                get_session.assert_called_once()
                self.assertEqual([cookies["serviceToken"] for cookies in sent_cookies],
                                 ["fake-session", "renewed-session", "renewed-session"])
                self.assertEqual(sent_cookies[0]["deviceId"], "initial-client")
                self.assertNotIn("deviceId", sent_cookies[1])
                await cloud.close()
                close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
