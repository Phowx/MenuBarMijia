import ipaddress
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts import install_macos


CONFIG = """[bridge]
name = "Test Bridge"
state_dir = "state/production"
address = "192.0.2.1"

[cloud]
region = "cn"
session_file = "cloud-session.json"

[[devices]]
aid = 5
name = "Test Light"
kind = "light"
backend = "cloud"
did = "blt.test"
properties = { on = [2, 1] }
"""


class MacInstallTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.library = self.home / "Library"
        self.runtime = self.library / "Application Support" / "MiHomeKitBridge"
        self.bundle = self.home / "prepared"
        self.bundle.mkdir()
        (self.bundle / "config.toml").write_text(CONFIG)
        (self.bundle / "cloud-session.json").write_text("{}")
        (self.bundle / "tokens.env").write_text("")
        self.plist = self.library / "LaunchAgents" / f"{install_macos.LABEL}.plist"
        self.run = self.enterContext(patch.object(install_macos.subprocess, "run"))
        self.launchctl = self.enterContext(patch.object(install_macos, "launchctl"))
        self.launchctl.side_effect = self.inactive_agent

    @staticmethod
    def inactive_agent(command, *args, **kwargs):
        return subprocess.CompletedProcess(command, 1 if command == "print" else 0)

    def install(self):
        return install_macos.install(self.library, self.bundle, ipaddress.IPv4Address("192.0.2.2"))

    def test_fresh_install_and_explicit_upgrade(self):
        self.assertEqual(self.install(), (1, True))
        self.assertIn('address = "192.0.2.2"', (self.runtime / "config.toml").read_text())
        arguments = plistlib.loads(self.plist.read_bytes())["ProgramArguments"]
        self.assertEqual(arguments[-1], str(self.runtime / "run_bridge.py"))
        self.assertEqual([call.args[0] for call in self.launchctl.call_args_list],
                         ["print", "enable", "bootstrap"])
        with self.assertRaisesRegex(ValueError, "--upgrade"):
            self.install()

    def test_reject_mock_before_loading_agent(self):
        (self.bundle / "config.toml").write_text(CONFIG.replace('backend = "cloud"', 'backend = "mock"'))
        with self.assertRaisesRegex(ValueError, "模拟设备"):
            self.install()
        self.launchctl.assert_not_called()

    def test_install_without_independent_cloud_session(self):
        (self.bundle / "cloud-session.json").unlink()
        self.assertEqual(self.install(), (1, True))
        self.assertFalse((self.runtime / "cloud-session.json").exists())

    def test_upgrade_keeps_stopped_agent_and_private_state(self):
        self.install()
        state = self.runtime / "state/production/homekit.state"
        state.parent.mkdir(parents=True)
        state.write_bytes(b"paired")
        data = [self.runtime / name for name in install_macos.DATA_PATHS] + [state, self.plist]
        before = [file.read_bytes() for file in data]
        old_runner = self.runtime / "run_bridge.py"
        old_runner.write_text("# Old version")
        self.launchctl.reset_mock()
        self.assertEqual(install_macos.install(self.library), (1, False))
        self.assertEqual([file.read_bytes() for file in data], before)
        self.assertNotEqual(old_runner.read_text(), "# Old version")
        self.assertEqual([call.args[0] for call in self.launchctl.call_args_list], ["print"])

    def test_failed_restart_restores_original_runtime(self):
        self.install()
        runner = self.runtime / "run_bridge.py"
        runner.write_text("# Old version")
        before = self.plist.read_bytes()
        self.launchctl.side_effect = None
        self.launchctl.return_value = subprocess.CompletedProcess("launchctl", 0)
        failure = subprocess.CalledProcessError(5, "bootstrap")
        with patch.object(install_macos, "bootstrap", side_effect=[failure, None]) as bootstrap:
            with self.assertRaises(subprocess.CalledProcessError):
                install_macos.install(self.library)
        self.assertEqual(bootstrap.call_count, 2)
        self.assertEqual(runner.read_text(), "# Old version")
        self.assertEqual(self.plist.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
