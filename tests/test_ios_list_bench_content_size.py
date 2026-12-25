#!/usr/bin/env python3
"""The iPhone list bench runs at the text size it asks for.

The slot's simulator keeps its text size across runs. A stills run at an accessibility size left one slot there, and
a day of the Workspaces list bench (old and Metal alike) measured a list that fit two rows on the screen, with the pin
phase failing at n50 for want of a row in view. cmux-next-ios/scripts/list-bench-ios.sh now sets the size before each
launch (`--content-size`, default `large`), reads it back, refuses a run whose simulator reads another size, and records
the size in the run's host.json.
"""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/list-bench-ios.sh"


class ListBenchContentSizeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.source = SCRIPT.read_text()

    def test_a_bad_size_is_refused_before_any_host_is_touched(self) -> None:
        run = subprocess.run(["bash", str(SCRIPT), "--content-size", "huge"], capture_output=True, text=True, timeout=30)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("bad --content-size huge", run.stderr)

    def test_the_default_is_the_systems_default_size(self) -> None:
        self.assertRegex(self.source, r"(?m)^video=0;.*\bcontent_size=large;")

    def test_the_size_is_set_and_read_back_before_the_launch(self) -> None:
        set_at = self.source.index("content_size $content_size\"")
        check_at = self.source.index('[[ "$content_size_read" == "$content_size" ]] || die')
        relaunch_at = self.source.index('hostsh "relaunch ')
        self.assertLess(set_at, check_at)
        self.assertLess(check_at, relaunch_at)

    def test_a_size_simctl_reads_back_in_another_case_is_the_size_asked_for(self) -> None:
        # simctl read extra-small back as 'extra-Small', and every extra-small still was refused (2026-12-25).
        line = next(l for l in self.source.splitlines() if l.startswith('content_size_read="$(on_host '))
        pipeline = line.split(" 2>/dev/null | ", 1)[1].removesuffix(' || true)"')
        for read, want in [("extra-Small\n", "extra-small"), ("accessibility-Large\n", "accessibility-large"),
                           ("large\n", "large")]:
            run = subprocess.run(["bash", "-c", pipeline], input=read, capture_output=True, text=True, timeout=30)
            self.assertEqual(run.stdout, want)

    def test_host_json_names_the_size_read(self) -> None:
        line = next(l for l in self.source.splitlines() if "host.json" in l and l.startswith("printf"))
        self.assertIn('"contentSize": "%s"', line)
        self.assertIn('"$content_size_read"', line)

    def test_every_size_simctl_takes_is_accepted(self) -> None:
        pattern = re.search(r'\[\[ "\$content_size" =~ (\^.*\$) \]\]', self.source)
        self.assertIsNotNone(pattern)
        accepted = re.compile(pattern.group(1))
        for size in ["extra-small", "large", "extra-extra-extra-large", "accessibility-large",
                     "accessibility-extra-extra-extra-large"]:
            self.assertTrue(accepted.fullmatch(size), size)
        self.assertFalse(accepted.fullmatch("accessibility-small"))

    def test_reduce_motion_is_pinned_read_back_and_checked_against_the_app(self) -> None:
        # A slot left with Reduce Motion on: the Metal list drew no animation while the UIKit list did.
        run = subprocess.run(["bash", str(SCRIPT), "--reduce-motion", "maybe"], capture_output=True, text=True, timeout=30)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("bad --reduce-motion maybe", run.stderr)
        self.assertRegex(self.source, r"(?m)^video=0;.*\breduce_motion=off;")
        write_at = self.source.index("defaults write com.apple.Accessibility ReduceMotionEnabled -bool $rm_bool")
        check_at = self.source.index('[[ "${reduce_motion_read:-0}" == "$rm_want" ]] || die')
        self.assertLess(write_at, check_at)
        self.assertLess(check_at, self.source.index('hostsh "relaunch '))
        self.assertIn('[[ "$app_reduce_motion" == "$reduce_motion" ]] || die', self.source)
        self.assertIn('[[ "$app_content_size" == "$app_size" ]] || die', self.source)
        line = next(l for l in self.source.splitlines() if "host.json" in l and l.startswith("printf"))
        for field in ('"reduceMotion"', '"appReduceMotion"', '"appContentSize"', '"displayHz"'):
            self.assertIn(field, line)


if __name__ == "__main__":
    unittest.main()
