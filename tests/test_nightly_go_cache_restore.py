#!/usr/bin/env python3
"""Nightly's pinned SSH daemon Go setup can reuse the verified CI cache."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
SCRIPT = ROOT / ".github/scripts/nightly/restore-daemon-go.sh"


class NightlyGoCacheRestore(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]

    def restore_step(self):
        for job in self.jobs.values():
            for step in job.get("steps", []):
                if step.get("name") == "Restore pinned Go for the SSH daemon assets":
                    return step
        self.fail("missing verified Go restore")

    def test_each_pinned_daemon_setup_has_the_same_guarded_restore(self):
        seen = 0
        for name, job in self.jobs.items():
            steps = job.get("steps", [])
            for index, step in enumerate(steps):
                if step.get("name") != "Set up Go for the SSH daemon assets":
                    continue
                seen += 1
                prev = steps[index - 1]
                self.assertEqual(prev.get("name"), "Restore pinned Go for the SSH daemon assets", name)
                self.assertEqual(prev.get("if"), step.get("if"), name)
                self.assertEqual(step["with"]["go-version-file"], "daemon/remote/go.mod")
                self.assertEqual(prev["run"], "bash .github/scripts/nightly/restore-daemon-go.sh || true")
                self.assertIn("export TOOLCHAIN_R2_ALL=1", SCRIPT.read_text())
        self.assertEqual(seen, 2)

    def run_restore(self, pin, supported=True, fail=False):
        body = self.restore_step()["run"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "daemon/remote").mkdir(parents=True)
            (root / "daemon/remote/go.mod").write_text(pin)
            ci = root / "scripts/ci"
            ci.mkdir(parents=True)
            (root / ".github/scripts/nightly").mkdir(parents=True)
            (root / ".github/scripts/nightly/restore-daemon-go.sh").write_text(SCRIPT.read_text())
            (ci / "toolchain-r2.sh").write_text(
                ("restore_go() { :; }\n" if supported else "") +
                'printf "%s\\n" "$@" > calls\n' + ("exit 1\n" if fail else "")
            )
            (ci / "timeout.sh").write_text('printf "%s %s\\n" "$1" "$2" > budget\nshift 2\nexec "$@"\n')
            result = subprocess.run(["bash", "-eo", "pipefail", "-c", body], cwd=root,
                                    env=dict(os.environ, GITHUB_WORKSPACE=tmp), capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            return ((root / "calls").read_text().splitlines() if (root / "calls").exists() else [],
                    (root / "budget").read_text().strip() if (root / "budget").exists() else None)

    def test_exact_go_mod_pin_and_bounded_fallback(self):
        for fail in (False, True):
            with self.subTest(fail=fail):
                calls, budget = self.run_restore("go 1.25.0\ntoolchain go1.26.10\n", fail=fail)
                self.assertEqual(calls, ["restore", "go", "1.26.10"])
                self.assertEqual(budget, "--kill-after=2s 60s")

    def test_old_cache_script_or_missing_exact_toolchain_preserves_setup_go(self):
        self.assertEqual(self.run_restore("toolchain go1.26.10\n", supported=False), ([], None))
        self.assertEqual(self.run_restore("go 1.25.0\n"), ([], None))


if __name__ == "__main__":
    unittest.main()
