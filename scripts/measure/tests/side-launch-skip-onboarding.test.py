#!/usr/bin/env python3
"""Every measure script that launches a side-instance copy passes --skip-onboarding.

A side copy starts on a fresh profile, so its first launch opens Make cmux Yours over the main window. On 2026-11-28
every nightly ext-rows read-back (steps 4216d281 and abeec0d3 on cmux-austin-mini-0) failed web_pane because each
screenshot OCR read "Make cmux Yours ... Skip esc / Continue return" instead of the page's marker. tab-readback.sh and
look-keys-readback.sh already passed the flag; ext-rows-nightly, ext-reload-nightly and the rest did not. This test is
the detector for the whole class: a launch line in scripts/measure without the flag fails here.
EXEMPT lists the scripts that must see onboarding, or that take the launch arguments from their caller.
Run: python3 -I scripts/measure/tests/side-launch-skip-onboarding.test.py
"""
import re
import unittest
from pathlib import Path

MEASURE = Path(__file__).resolve().parent.parent
EXEMPT = {
    "first-run-setup-walk.sh": "walks the onboarding itself",
    "meet-browser.py": "its caller passes the launch arguments",
    "onboarding-window-ax.sh": "reads Make cmux Yours' own window on a first launch, as the onboarding walk launches it",
    "settings-switch-ax.sh": "launches as the feature-flow walk does (no flag), the launch whose Settings read it checks",
}
# `"$side" launch ...` in shell; `[SIDE, "launch", ...]` / `[str(SIDE), "launch", ...]` in Python.
LAUNCH = re.compile(r'"\$side" launch |\$side launch |SIDE\)?, "launch"')


def launch_lines():
    for path in sorted(MEASURE.glob("*.sh")) + sorted(MEASURE.glob("*.py")):
        if path.name in EXEMPT:
            continue
        for number, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
            if LAUNCH.search(line) and not line.lstrip().startswith("#"):
                yield path.name, number, line


class SideLaunchSkipsOnboarding(unittest.TestCase):
    def test_every_launch_skips_onboarding(self):
        lines = list(launch_lines())
        self.assertTrue(any(name == "ext-rows-nightly.sh" for name, _, _ in lines), "the detector found no launch")
        missing = [f"{name}:{number}: {line.strip()}" for name, number, line in lines
                   if "--skip-onboarding" not in line]
        self.assertEqual(missing, [], "a side copy launched without --skip-onboarding opens Make cmux Yours over "
                                      "its window:\n" + "\n".join(missing))

    def test_exempt_scripts_exist(self):
        for name in EXEMPT:
            self.assertTrue((MEASURE / name).is_file(), f"EXEMPT names {name}, which is gone")


if __name__ == "__main__":
    unittest.main()
