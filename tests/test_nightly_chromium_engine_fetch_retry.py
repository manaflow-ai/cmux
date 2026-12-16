#!/usr/bin/env python3
"""app-fetch-chromium-engine.sh retries a CEF slice and fails at the fetch, not at the notices check.

Run 48419910609: the arm64 CEF download failed (R2 curl 28/56, then the GitHub fallback), `ensure-cef.sh --optional`
printed nothing and exited 0, the app embedded no engine, and the notices gate failed 20 minutes later.
The fixture tree stubs ensure-cef.sh at the boundary where curl fails (it prints nothing and exits 0, as the real
--optional does) and background_build.py (runs the command inline).
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/app-fetch-chromium-engine.sh"

ENSURE_STUB = """#!/usr/bin/env bash
slice=arm64
[[ "$*" == *"--arch x86_64"* ]] && slice=x86_64
count_file="$FIXTURE_COUNTS/$slice"
n=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$count_file"
if [[ "$slice" == "$FAIL_SLICE" && "$n" -lt "${SUCCEED_ON:-999}" ]]; then
  echo "curl: (28) SSL connection timeout" >&2
  exit 0
fi
echo "/cache/cef-$slice"
"""

BACKGROUND_STUB = """#!/usr/bin/env python3
import subprocess, sys
sys.exit(subprocess.call(sys.argv[sys.argv.index("--") + 1:]))
"""


class ChromiumEngineFetchRetry(unittest.TestCase):
    def run_step(self, *, source: bool, succeed_on: int | None) -> tuple[subprocess.CompletedProcess, int, int]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "ws"
            counts = Path(tmp) / "counts"
            counts.mkdir()
            (root / "scripts/ci/nightly-steps").mkdir(parents=True)
            (root / "scripts/cmux-next").mkdir(parents=True)
            (root / "scripts/ci/nightly-steps/app-fetch-chromium-engine.sh").write_text(SCRIPT.read_text())
            (root / "scripts/ci/background_build.py").write_text(BACKGROUND_STUB)
            cache_root = root / "scripts/cmux-next/cef-cache-root.sh"
            cache_root.write_text(f'#!/usr/bin/env bash\necho "{tmp}/host-cache"\n')
            ensure = root / "scripts/cmux-next/ensure-cef.sh"
            ensure.write_text(ENSURE_STUB)
            for f in (cache_root, ensure):
                f.chmod(0o755)
            env = {k: v for k, v in os.environ.items()
                   if k not in ("GH_TOKEN", "CMUX_CEF_R2_ACCESS_KEY_ID", "GITHUB_ENV", "CMUX_CEF_CACHE_DIR")}
            env.update(RUNNER_TEMP=tmp, GITHUB_ENV=str(Path(tmp) / "env"), FIXTURE_COUNTS=str(counts),
                       FAIL_SLICE="arm64", CMUX_CEF_RETRY_UNIT="0")
            if source:
                env["CMUX_CEF_R2_ACCESS_KEY_ID"] = "key"
            if succeed_on:
                env["SUCCEED_ON"] = str(succeed_on)
            proc = subprocess.run(["bash", "scripts/ci/nightly-steps/app-fetch-chromium-engine.sh"],
                                  cwd=root, env=env, capture_output=True, text=True, timeout=60)
            arm = int((counts / "arm64").read_text()) if (counts / "arm64").exists() else 0
            x86 = int((counts / "x86_64").read_text()) if (counts / "x86_64").exists() else 0
            return proc, arm, x86

    def test_missing_slice_with_a_source_fails_at_the_fetch_after_four_tries(self) -> None:
        proc, arm, _ = self.run_step(source=True, succeed_on=None)
        self.assertEqual(arm, 4, proc.stderr)
        self.assertNotEqual(proc.returncode, 0, "step exited 0 and left no arm64 slice")
        self.assertIn("CEF slice arm64 is unavailable", proc.stderr)

    def test_slice_that_succeeds_on_the_second_try_passes(self) -> None:
        proc, arm, x86 = self.run_step(source=True, succeed_on=2)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual((arm, x86), (2, 1))

    def test_no_source_keeps_the_optional_build_without_engine(self) -> None:
        proc, arm, _ = self.run_step(source=False, succeed_on=None)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(arm, 4)


if __name__ == "__main__":
    unittest.main()
