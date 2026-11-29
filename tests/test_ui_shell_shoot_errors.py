"""scripts/ci/ui-shell-shoot.sh --build-all names the compiler error when a host does not build.

2026-11-29, ui shells build run 46275212249 at 5b9ac452: the script piped `swift build` through `tail -n 5`, so the
base red showed two closing braces and "error: Build failed" and named no error. A fake `swift` on PATH fails the
build here; the script's stderr must carry the diagnostic line, not only the tail.
"""

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "scripts/ci/ui-shell-shoot.sh"

FAKE_SWIFT = """#!/bin/bash
for arg in "$@"; do
  if [ "$arg" = --show-bin-path ]; then echo /nonexistent; exit 0; fi
done
if [ "${FAKE_SWIFT_FAIL:-0}" = 1 ]; then
  echo "[1/9] Compiling UiShellShootKit UiShellShootKit.swift"
  echo "/src/Prototypes/UiLayerHost/Sources/UiShellShootKit/UiShellShootKit.swift:42:9: error: cannot find 'Missing' in scope"
  echo "  40 |"
  for i in $(seq 1 30); do echo "  noise line $i"; done
  echo "185 |     }"
  echo "186 | }"
  echo "error: Build failed"
  exit 1
fi
echo "Build complete!"
"""


class UiShellShootErrorsTest(unittest.TestCase):
    def run_script(self, fail: bool) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as tmp:
            swift = Path(tmp) / "swift"
            swift.write_text(FAKE_SWIFT)
            swift.chmod(swift.stat().st_mode | stat.S_IEXEC)
            env = {k: v for k, v in os.environ.items() if k != "CMUX_CI_STEP_KEY"}
            env["PATH"] = f"{tmp}:{env.get('PATH', '/usr/bin:/bin')}"
            env["FAKE_SWIFT_FAIL"] = "1" if fail else "0"
            env["TMPDIR"] = tmp
            return subprocess.run(
                ["bash", str(SCRIPT), "--build-all"], capture_output=True, text=True, env=env, timeout=60
            )

    def test_failed_build_names_the_compiler_error(self) -> None:
        result = self.run_script(fail=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("error: cannot find 'Missing' in scope", result.stderr)
        self.assertIn("UiShellShootKit.swift:42:9", result.stderr)
        self.assertIn("did not build (swift build exit 1)", result.stderr)

    def test_passing_build_reports_build_mode(self) -> None:
        result = self.run_script(fail=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('"mode": "build"', result.stdout)


if __name__ == "__main__":
    unittest.main()
