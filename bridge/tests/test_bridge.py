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

from micloud import miutils

from mi_bridge.__main__ import make_driver
from mi_bridge.backends import Cloud, CloudDevice, DeviceError, LanDevice, Property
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
                  patch("mi_bridge.accessories.POWER_READBACK_DELAYS", (0, 0, 0))):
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
            name = data["name"]
            order.append(name)
            if name == "active poll":
                reading.set()
                await release.wait()
            return name

        with patch("mi_bridge.backends.asyncio.to_thread", side_effect=request):
            active = asyncio.create_task(cloud.request("miotspec/prop/get", {"name": "active poll"}))
            await reading.wait()
            queued = asyncio.create_task(cloud.request("miotspec/prop/get", {"name": "queued poll"}))
            await asyncio.sleep(0)
            write = asyncio.create_task(cloud.request("miotspec/prop/set", {"name": "control"}))
            await asyncio.sleep(0)
            confirmation = asyncio.create_task(cloud.request("miotspec/prop/get", {"name": "confirmation"}, priority=True))
            await asyncio.sleep(0)
            self.assertEqual(order, ["active poll"])
            release.set()
            await asyncio.wait_for(asyncio.gather(active, queued, write, confirmation), 1)
        self.assertEqual(order, ["active poll", "control", "confirmation", "queued poll"])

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
            path.write_text(json.dumps({"serviceToken": {
                "userId": 123, "serviceToken": "fake-session", "ssecurity": security,
            }}))
            backend = CloudDevice(Cloud("sg", path), "blt.sample")
            prop = Property(2, 1)
            stored = False

            def post(url, **kwargs):
                nonlocal stored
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

            context = Mock()
            context.__enter__ = Mock(return_value=Mock(post=post))
            context.__exit__ = Mock()
            with patch("mi_bridge.backends.miutils.get_session", return_value=context):
                self.assertFalse((await backend.read([prop]))[prop])
                await backend.write({prop: True})
                self.assertTrue((await backend.read([prop]))[prop])


if __name__ == "__main__":
    unittest.main()
