"""The checkout's own scripts/ci/ci_steps.py loads the checkout's own step table.

A job whose ci-stable lay falls back (the lay action "warns and leaves the checkout's own copy"), or that has no lay
step (pr-pipeline.yml ios-macos), runs this copy. cmux#71224 added `workflow = ...` to ci/steps.d/compile-rust-changed.toml
while this copy refused the key, so every such job died in `ci/run` with
`TableError: step compile-rust-changed: unknown keys ['workflow']` (cmux#83132, base web-browser run 49304190602).
Run in a subprocess on the checkout's own files, so a laid copy in sys.modules cannot hide the mismatch.

A job that lays ci-stable has replaced scripts/ci in the working tree by the time this test runs, so the working tree
only proves the laid copy. The commit still holds the checkout's own: the second test loads that one (a lay never
replaces the table). cmux#88740 (2026-12-26) gave five steps `tier = "full"`, which ci-stable's copy knows and this
repository's did not; every check laid first, and the fleet steps that keep the checkout's copy died with TableError
after the merge.
"""
from __future__ import annotations

import io
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

PROBE = r"""
import sys
import tempfile
sys.path.insert(0, sys.argv[2])
import ci_steps
from pathlib import Path
table = ci_steps.load(Path(sys.argv[1]) / "ci" / "steps.toml")
own = sorted(s.name for s in table.steps.values() if s.workflow)
routed = set(sum(ci_steps.route(table, None, tier="full").values(), []))
print("routed-own", ",".join(sorted(routed & set(own))))

# The real table can have zero workflow steps (cmux#83621). Exercise the key even then.
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "steps.toml"
    path.write_text('''[jobs]
linux = "Linux"
[step.local]
job = "linux"
run = "true"
[step.external]
job = "linux"
run = "true"
workflow = ".github/workflows/other.yml"
''', encoding="utf-8")
    fixture = ci_steps.load(path)
    print("workflow", fixture.steps["external"].workflow)
    print("routed", ",".join(ci_steps.route(fixture, None, tier="full")["linux"]))
"""


class OwnCopyLoadsOwnTable(unittest.TestCase):
    def test_the_checkout_copy_loads_the_checkout_table(self) -> None:
        self.assert_loads(ROOT / "scripts" / "ci")

    def test_the_committed_copy_loads_the_checkout_table(self) -> None:
        if not (ROOT / ".git").exists():
            self.skipTest("no git commit here: this tree is an export, and the test above read it")
        got = subprocess.run(["git", "-C", str(ROOT), "archive", "HEAD", "scripts/ci"], capture_output=True,
                             timeout=300)
        self.assertEqual(got.returncode, 0, got.stderr.decode("utf-8", "replace")[-2000:])
        with tempfile.TemporaryDirectory() as tmp:
            with tarfile.open(fileobj=io.BytesIO(got.stdout)) as tar:
                tar.extractall(tmp, filter="data")
            self.assert_loads(Path(tmp) / "scripts" / "ci")

    def assert_loads(self, scripts: Path) -> None:
        proc = subprocess.run([sys.executable, "-I", "-c", PROBE, str(ROOT), str(scripts)], capture_output=True,
                              text=True, timeout=300)
        self.assertEqual(proc.returncode, 0, proc.stderr[-2000:])
        lines = dict(line.split(" ", 1) if " " in line else (line, "") for line in proc.stdout.splitlines())
        self.assertEqual(lines["routed-own"], "", "a step its own workflow runs was routed into ci/run")
        self.assertEqual(lines["workflow"], ".github/workflows/other.yml")
        self.assertEqual(lines["routed"], "local")


if __name__ == "__main__":
    unittest.main()
