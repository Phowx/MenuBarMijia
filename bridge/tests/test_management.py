import json
import tempfile
import unittest
from pathlib import Path

from mi_bridge.__main__ import make_driver
from mi_bridge.config import load_config
from mi_bridge.management import catalog, configure_pairing, draft_mapping, merge_switch_mappings, pairing_info, save_mapping


class MappingTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "config.toml"
        self.original = b'''# bridge notes
[bridge]
name = "Untouched Bridge"
state_dir = "homekit-state"

[cloud]
region = "cn"
session_file = "cloud-session.json"

[[devices]]
aid = 6
name = "Left"
kind = "switch"
backend = "cloud"
did = "100"
properties = { on = [2, 1] }
'''
        self.path.write_bytes(self.original)

    def test_add_and_edit_preserve_other_mappings_and_allocate_ids(self):
        before = catalog(self.path)
        left, = before["mappings"]
        source = draft_mapping({"name": "Right", "model": "xiaomi.switch.w3", "did": "100"})["source"]
        source = source.replace("[2, 1]", "[4, 1]")
        self.assertTrue(save_mapping(self.path, {"revision": before["revision"], "source": source})["changed"])
        after = catalog(self.path)
        self.assertEqual(after["mappings"][0], left)
        self.assertEqual(after["mappings"][1]["aid"], 8)
        self.assertTrue(self.path.read_bytes().startswith(b"# bridge notes\n[bridge]"))
        self.assertEqual(self.path.with_suffix(".previous.toml").read_bytes(), self.original)
        self.assertTrue(save_mapping(self.path, {
            "revision": after["revision"], "aid": 6, "source": left["source"].replace('"Left"', '"First"'),
        })["changed"])
        edited = catalog(self.path)["mappings"]
        self.assertEqual(edited[0]["aid"], 6)
        self.assertEqual(edited[0]["name"], "First")
        self.assertEqual(edited[1], after["mappings"][1])

    def test_conflict_and_duplicate_do_not_modify_config(self):
        data = catalog(self.path)
        source = draft_mapping({"name": "Duplicate", "model": "xiaomi.switch.w1", "did": "100"})["source"]
        with self.assertRaisesRegex(ValueError, "相同"):
            save_mapping(self.path, {"revision": data["revision"], "source": source})
        with self.assertRaisesRegex(ValueError, "其他操作"):
            save_mapping(self.path, {"revision": "stale", "source": source})
        self.assertEqual(self.path.read_bytes(), self.original)

    def test_merge_two_pairs_preserves_the_open_ids_and_reserves_removed_ids(self):
        config = self.original.decode()
        for aid, command in ((25, 11), (26, 12), (27, 13), (28, 14)):
            config += f'''
[[devices]]
aid = {aid}
name = "Button {command}"
kind = "momentary_switch"
backend = "cloud"
did = "remote"
properties = {{ command = [3, 12], status = [2, 2] }}
command_value = {command}
'''
        self.path.write_text(config)
        before = catalog(self.path)
        pairs = [{"on_aid": 25, "off_aid": 26, "name": "主卧窗帘"},
                 {"on_aid": 27, "off_aid": 28, "name": "客厅窗帘"}]
        with self.assertRaises(ValueError):
            merge_switch_mappings(self.path, {"revision": before["revision"],
                                             "pairs": [pairs[0], {**pairs[1], "off_aid": 6}]})
        self.assertEqual(self.path.read_text(), config)
        merge_switch_mappings(self.path, {"revision": before["revision"], "pairs": pairs})
        self.assertEqual(self.path.with_suffix(".previous.toml").read_text(), config)
        after = catalog(self.path)
        self.assertEqual(after["mappings"][0], before["mappings"][0])
        self.assertEqual([(d.aid, d.name, d.command_values) for d in load_config(self.path).devices[1:]], [
            (25, "主卧窗帘", {"on": 11, "off": 12}), (27, "客厅窗帘", {"on": 13, "off": 14}),
        ])
        source = before["mappings"][2]["source"].replace("aid = 26\n", "")
        with self.assertRaisesRegex(ValueError, "相同"):
            save_mapping(self.path, {"revision": after["revision"], "source": source})
        source = source.replace("command_value = 12", "command_value = 15")
        save_mapping(self.path, {"revision": after["revision"], "source": source})
        self.assertEqual(catalog(self.path)["mappings"][-1]["aid"], 29)


class PairingTest(unittest.IsolatedAsyncioTestCase):
    async def test_setup_info_is_available_only_while_unpaired(self):
        config = load_config(Path(__file__).resolve().parents[1] / "config.mock.toml")
        config.address = "127.0.0.1"
        with tempfile.TemporaryDirectory() as directory:
            config.state_dir = Path(directory)
            driver = make_driver(config, advertise=False)
            configure_pairing(config, driver)
            setup = pairing_info(config)
            self.assertEqual(setup["pin"], driver.state.pincode.decode())
            self.assertTrue(setup["uri"].startswith("X-HM://"))
            (config.state_dir / "homekit.state").write_text(json.dumps({"paired_clients": {"client": "key"}}))
            self.assertEqual(pairing_info(config), {"name": config.name, "paired": True})
