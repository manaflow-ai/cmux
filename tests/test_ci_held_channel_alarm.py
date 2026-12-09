#!/usr/bin/env python3
"""Detector: a channel heal tick held by the GITHUB_TOKEN floor is never green and silent while a channel stalls.

2026-12-09: the pool sat at 0 from about 17:27Z, every cmux-tui-channel-heal.yml tick skipped both heal steps with
a ::notice and ended green, and the Cloud machine channel stalled about 2 h unseen (scripts/ci/held_channel_alarm.py).
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import held_channel_alarm  # noqa: E402


def run(lags: dict[str, float | None], env: dict[str, str] | None = None, fail: set[str] = frozenset()):
    lines: list[str] = []

    def read(url: str) -> str:
        if any(url.endswith(name) for name in fail):
            raise OSError("HTTP 503")
        return "abcdef1234567890"

    # Channels are read in order (acpmux, Mac live, Cloud); an unread one never reaches lag().
    order = [k for k, f in (("acpmux", "feat-cmux-next.json"), ("mac", "mac-live.json"),
                            ("cloud", "cloud-machine.json")) if f not in fail]

    def lag(_commit, _branch, _now, paths=()):
        key = order.pop(0)
        assert bool(paths) == (key == "cloud"), "only the Cloud channel's lag counts cmux-tui/ changes"
        return lags[key]

    code = held_channel_alarm.check(env or {}, read=read, lag=lag, now=lambda: 0, out=lines.append)
    return code, lines


class HeldChannelAlarm(unittest.TestCase):
    def test_the_cloud_stall_of_2026_12_09_turns_a_held_tick_red(self):
        code, lines = run({"acpmux": 30, "mac": 40, "cloud": 125})
        self.assertEqual(code, 1)
        self.assertTrue(any(l.startswith("::error title=Cloud machine channel stalled under the GITHUB_TOKEN floor::")
                            for l in lines))

    def test_a_held_tick_with_fresh_channels_warns_and_stays_green(self):
        code, lines = run({"acpmux": 10, "mac": 10, "cloud": 10})
        self.assertEqual(code, 0)
        self.assertEqual(sum(l.startswith("::warning title=channel heal held by the GITHUB_TOKEN floor::")
                             for l in lines), 1)
        self.assertFalse(any(l.startswith("::error") for l in lines))

    def test_every_channel_alarms_at_its_own_bound(self):
        self.assertEqual(run({"acpmux": 180, "mac": 0, "cloud": 0})[0], 1)
        self.assertEqual(run({"acpmux": 0, "mac": 180, "cloud": 0})[0], 1)
        self.assertEqual(run({"acpmux": 179, "mac": 179, "cloud": 119})[0], 0)
        self.assertEqual(run({"acpmux": 0, "mac": 0, "cloud": 500}, env={"CLOUD_ALARM_MIN": "0"})[0], 0)

    def test_an_unread_channel_warns_and_the_others_still_alarm(self):
        code, lines = run({"acpmux": 0, "cloud": 200}, fail={"mac-live.json"})
        self.assertEqual(code, 1)
        self.assertTrue(any(l.startswith("::warning title=Mac live channel unread::") for l in lines))

    def test_the_workflow_runs_the_alarm_on_every_held_tick(self):
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-channel-heal.yml").read_text(encoding="utf-8"))
        steps = wf["jobs"]["heal"]["steps"]
        alarm = [s for s in steps if "held_channel_alarm.py" in str(s.get("run", ""))]
        self.assertEqual(len(alarm), 1, "cmux-tui-channel-heal.yml must run held_channel_alarm.py")
        self.assertEqual(alarm[0].get("if"), "steps.job-floor.outputs.held == 'true'")
        self.assertNotIn("continue-on-error", alarm[0])
        self.assertIn(".job-floor/scripts/ci/held_channel_alarm.py", alarm[0]["run"])
        floor = next(s for s in steps if (s.get("with") or {}).get("path") == ".job-floor")
        self.assertIn("scripts/ci/held_channel_alarm.py", floor["with"]["sparse-checkout"])


if __name__ == "__main__":
    unittest.main()
