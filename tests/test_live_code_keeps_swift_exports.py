#!/usr/bin/env python3
"""A live code build turns off Xcode's post-link strip, which would remove the exported Swift names.

The NIGHTLY live code variant (run 46306227313, 8c7a42b9) linked CmuxNextApp into cmux-next-exe with
-export_dynamic, then Xcode's Strip step (STRIP_SWIFT_SYMBOLS: `strip -D -S -T`) left 14 exports and
no CmuxNext symbol, and swap-binary.sh stopped: "exports no CmuxNext symbol". This reads the shared
live_code_xcodebuild_args (scripts/live-code/lib/xcodebuild-args.sh) and checks it turns every strip
off, for both configurations. No build.
"""

import shlex
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "scripts/live-code/lib/xcodebuild-args.sh"


def settings(config):
    script = f'source {shlex.quote(str(LIB))}\nlive_code_xcodebuild_args "$1" ""\n'
    out = subprocess.run(["bash", "-c", script, "args", config], cwd=ROOT,
                         env={"PATH": "/usr/bin:/bin"}, capture_output=True, text=True, check=True)
    return dict(line.split("=", 1) for line in out.stdout.splitlines() if "=" in line)


class LiveCodeKeepsSwiftExportsTests(unittest.TestCase):
    def test_every_xcode_strip_is_off(self):
        for config in ("Release", "Debug"):
            s = settings(config)
            for key in ("STRIP_INSTALLED_PRODUCT", "STRIP_SWIFT_SYMBOLS", "COPY_PHASE_STRIP"):
                self.assertEqual(s.get(key), "NO", f"{config} {key}")

    def test_exports_stay_on(self):
        s = settings("Release")
        self.assertEqual(s.get("LD_EXPORT_SYMBOLS"), "YES")
        self.assertIn("-export_dynamic", s.get("OTHER_LDFLAGS", ""))


if __name__ == "__main__":
    unittest.main()
