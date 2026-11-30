#!/usr/bin/env python3
"""control_settings.py: `settings.set` retried while a new copy's settings writer is not connected yet.

Runs on any host (Linux included): no app, no fleet.

    python3 -m unittest scripts/cmux-next/tests/test_control_settings.py

RawSettingsSetIsRetried is the detector for the class (a script that sends `settings.set` right after a
launch and gives up on the first "unavailable"; the #64610 UI proof failed with 0 screens on it): a script
outside RAW_BASELINE that sends `settings.set` itself fails it. The baseline only shrinks: a script that moved
to control_settings.settings_set must leave it.
"""
from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import control_settings  # noqa: E402

ROOT = HERE.parents[2]
UNAVAILABLE = {"error": {"code": "unavailable", "message": "settings are not available"}}

# Scripts that sent `settings.set` raw when the detector came in (2026-11-30). Most set a setting on an app
# that has run for a while, where the writer is connected; move one to settings_set when it is next touched.
RAW_BASELINE = {
    "scripts/ci/frame-pacing/dark_load_flash.py",
    "scripts/cmux-next/automations-page-shots.py",
    "scripts/cmux-next/bench-command-pan.py",
    "scripts/cmux-next/bench_hibernation.py",
    "scripts/cmux-next/bench_memory.py",
    "scripts/cmux-next/bookmark-bubble-live.py",
    "scripts/cmux-next/cmd-t-focus-e2e.py",
    "scripts/cmux-next/every-action-sweep.py",
    "scripts/cmux-next/floating-pane-look.py",
    "scripts/cmux-next/hint-mode-e2e.py",
    "scripts/cmux-next/hovercard-delay-live.py",
    "scripts/cmux-next/jump-keys-e2e.py",
    "scripts/cmux-next/new-tab-omnibar-live.py",
    "scripts/cmux-next/page-hover-zoom-live.py",
    "scripts/cmux-next/perf-stress-session.py",
    "scripts/cmux-next/restart-to-update-migration.py",
    "scripts/cmux-next/restore-journey.py",
    "scripts/cmux-next/sidebar-instant-rows-live.py",
    "scripts/cmux-next/sidebar-motion-record.py",
    "scripts/cmux-next/sidebar-stress-bench.py",
    "scripts/cmux-next/split-new-tab-page-e2e.py",
    "scripts/cmux-next/tips-mute-live.py",
    "scripts/cmux-next/update-card-resize-drag.py",
    "scripts/live-code/live-mode.py",
    # Its own bounded retry with a cmux-next.json fallback (set_setting), the first fix of this class.
    "scripts/measure/look-keys-readback.py",
}
# Name the method in a list of operations, not in a request: a schema export, not a sender.
NOT_SENDERS = {"scripts/cmux-next/linux-exports/settings_schema.py", "scripts/cmux-next/control_settings.py"}
SENDS = re.compile(r"""["']settings\.set["']""")


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds


class SettingsSetTests(unittest.TestCase):
    def test_retries_while_the_writer_is_not_connected_then_returns_the_write(self):
        clock, replies, sent = Clock(), [UNAVAILABLE, UNAVAILABLE, {"ok": True}], []

        def call(method, params):
            sent.append((method, params))
            return replies.pop(0)

        got = control_settings.settings_set(call, "appearance.theme", "Dark", sleep=clock.sleep, clock=clock)
        self.assertNotIn("error", got)
        self.assertEqual(got["attempts"], 3)
        self.assertEqual(sent[0], ("settings.set", {"path": "appearance.theme", "value": "Dark"}))
        self.assertEqual(len(sent), 3)

    def test_another_error_is_returned_at_once(self):
        clock, sent = Clock(), []
        bad = {"error": {"code": "invalid_params", "message": "no such key"}}

        def call(method, params):
            sent.append(method)
            return bad

        got = control_settings.settings_set(call, "nope", 1, sleep=clock.sleep, clock=clock)
        self.assertEqual(got["error"], bad["error"])
        self.assertEqual(len(sent), 1)

    def test_gives_up_at_its_bound_and_says_how_long_it_waited(self):
        clock = Clock()
        got = control_settings.settings_set(lambda m, p: UNAVAILABLE, "appearance.theme", "Dark", seconds=5,
                                            sleep=clock.sleep, clock=clock)
        self.assertTrue(control_settings.unavailable(got["error"]))
        self.assertGreaterEqual(got["waited_s"], 5)
        self.assertLessEqual(got["attempts"], 7)

    def test_extra_params_ride_along(self):
        sent = []
        control_settings.settings_set(lambda m, p: sent.append(p) or {}, ["labs", "liveCode"], True,
                                      extra={"confirm": True})
        self.assertEqual(sent, [{"path": ["labs", "liveCode"], "value": True, "confirm": True}])


class RawSettingsSetIsRetried(unittest.TestCase):
    def senders(self) -> set[str]:
        files = subprocess.run(["git", "ls-files", "scripts/*.py"], cwd=ROOT, capture_output=True, text=True,
                               check=True).stdout.split()
        found = set()
        for name in files:
            if "/tests/" in name or Path(name).name.startswith("test_") or name in NOT_SENDERS:
                continue
            try:
                text = (ROOT / name).read_text(errors="replace")
            except OSError:
                continue
            if SENDS.search(text):
                found.add(name)
        return found

    def test_no_new_script_sends_settings_set_raw(self):
        new = sorted(self.senders() - RAW_BASELINE)
        self.assertEqual(new, [], "these scripts send settings.set raw: a new app answers before its settings "
                         "writer connects and refuses with 'unavailable'. Use control_settings.settings_set "
                         "(scripts/cmux-next/control_settings.py)")

    def test_the_baseline_only_shrinks(self):
        gone = sorted(RAW_BASELINE - self.senders())
        self.assertEqual(gone, [], "these no longer send settings.set raw: take them out of RAW_BASELINE")

    def test_hot_verify_uses_the_retry(self):
        text = (ROOT / "scripts/cmux-next/hot-verify.py").read_text()
        self.assertIn("control_settings.settings_set(", text)


if __name__ == "__main__":
    unittest.main()
