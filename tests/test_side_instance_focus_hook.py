#!/usr/bin/env python3
"""side-instance.sh runs the caller's optional focus hook around a copy launched in front.

With CMUX_FOCUS_HOOK set (an executable), `launch --front` runs `HOOK take` before it opens the copy, refuses to open
it when the hook fails, and `stop` runs `HOOK release`, once, from any shell. Parked and shown launches never run it,
and with the hook unset nothing runs. Every measure script that launches its copy with --front (fifteen in
scripts/measure on 2026-12-02) gets this without a change of its own. The stand-ins are
test_side_instance_parked_launch's (open, ps, pgrep, PlistBuddy, codesign), so this runs anywhere with bash and python3.
"""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_side_instance_parked_launch as parked  # noqa: E402

HOOK = '#!/bin/bash\necho "$*" >>"$FAKE_HOOK_LOG"\n[[ "$1" != take || -z "${FAKE_HOOK_REFUSE:-}" ]]\n'


class SideInstanceFocusHookTests(unittest.TestCase):
    app = parked.SideInstanceParkedLaunchTests.app
    side = parked.SideInstanceParkedLaunchTests.side
    end_sleepers = parked.SideInstanceParkedLaunchTests.end_sleepers

    def setUp(self):
        parked.SideInstanceParkedLaunchTests.setUp(self)
        hook = self.tmp / "bin" / "focus-hook"
        hook.write_text(HOOK)
        hook.chmod(0o755)
        self.hook_log = self.tmp / "hook.log"
        self.env.update({"CMUX_FOCUS_HOOK": str(hook), "FAKE_HOOK_LOG": str(self.hook_log)})

    def calls(self) -> list[str]:
        return self.hook_log.read_text().splitlines() if self.hook_log.exists() else []

    def test_front_launch_takes_the_hook_and_stop_releases_it_once(self):
        result = self.side("launch", "probe", "--front")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), ["take"])
        self.assertEqual(self.side("stop", "probe").returncode, 0)
        self.assertEqual(self.side("stop", "probe").returncode, 0)
        self.assertEqual(self.calls(), ["take", "release"])

    def test_a_refused_take_opens_nothing(self):
        result = self.side("launch", "probe", "--front", FAKE_HOOK_REFUSE="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("focus hook refused", result.stderr)
        self.assertFalse(self.open_log.exists())
        self.assertEqual(self.calls(), ["take"])
        self.side("stop", "probe")
        self.assertEqual(self.calls(), ["take"], "a take that failed was released")

    def test_parked_and_shown_never_run_it(self):
        for flag in ("--parked", "--shown"):
            with self.subTest(flag=flag):
                self.assertEqual(self.side("launch", "probe", flag).returncode, 0)
                self.side("stop", "probe")
        self.assertEqual(self.calls(), [])

    def test_unset_runs_nothing(self):
        del self.env["CMUX_FOCUS_HOOK"]
        self.assertEqual(self.side("launch", "probe", "--front").returncode, 0)
        self.side("stop", "probe")
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
