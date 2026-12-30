#!/usr/bin/env python3
"""Direct NIGHTLY launchers in scripts/measure/ must set CMUX_DISABLE_AUTO_UPDATE=1.

Without CMUX_DISABLE_AUTO_UPDATE=1 (ManagedUpdatePolicy.environmentKey), a signed NIGHTLY launched directly
via `/usr/bin/open -W -g -n` starts Sparkle, which can download a newer build and quit the running app mid-run
(observed in mac-screen-replay-nightly.sh: `app_unreachable` with Sparkle Autoupdate/Updater outliving the step).

Run: python3 -I scripts/measure/tests/nightly-launch-disable-auto-update.test.py
"""
from __future__ import annotations

import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[3]
MEASURE = ROOT / "scripts/measure"


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class NightlyLaunchDisableAutoUpdateTests(unittest.TestCase):
    def test_mac_screen_replay_launch_values_disable_auto_update(self) -> None:
        mod = load_module("mac_screen_replay_nightly", MEASURE / "mac-screen-replay-nightly.py")
        values = mod.launch_values("/tmp/c.sock", Path("/tmp/state"), Path("/tmp/cmux-next.json"))
        self.assertEqual(values["CMUX_DISABLE_AUTO_UPDATE"], "1")

    def test_accounts_nightly_launch_values_disable_auto_update(self) -> None:
        mod = load_module("accounts_nightly_launch", MEASURE / "accounts-nightly-launch.py")
        values = mod.launch_values("/tmp/c.sock", Path("/tmp/state"), Path("/tmp/cmux-next.json"))
        self.assertEqual(values["CMUX_DISABLE_AUTO_UPDATE"], "1")
        self.assertNotIn("CMUX_AUTH_CREDENTIALS_FILE", values)
        with_creds = mod.launch_values("/tmp/c.sock", Path("/tmp/state"), Path("/tmp/cmux-next.json"), Path("/tmp/creds"))
        self.assertEqual(with_creds["CMUX_DISABLE_AUTO_UPDATE"], "1")
        self.assertEqual(with_creds["CMUX_AUTH_CREDENTIALS_FILE"], "/tmp/creds")

    def test_crash_notice_launch_values_disable_auto_update(self) -> None:
        mod = load_module("crash_notice_nightly", MEASURE / "crash-notice-nightly.py")
        values = mod.Launch.launch_values("/tmp/c.sock", Path("/tmp/work"))
        self.assertEqual(values["CMUX_DISABLE_AUTO_UPDATE"], "1")

    def test_every_second_instance_python_launcher_disables_auto_update(self) -> None:
        missing = []
        for path in sorted(MEASURE.glob("*.py")):
            text = path.read_text(encoding="utf-8", errors="replace")
            if "CMUX_NEXT_ALLOW_SECOND_INSTANCE" in text and "CMUX_DISABLE_AUTO_UPDATE" not in text:
                missing.append(path.name)
        self.assertEqual(
            missing,
            [],
            f"scripts/measure/*.py launching a second instance without CMUX_DISABLE_AUTO_UPDATE=1: {missing}",
        )


if __name__ == "__main__":
    unittest.main()
