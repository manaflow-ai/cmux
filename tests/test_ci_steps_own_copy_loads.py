"""The checkout's own scripts/ci/ci_steps.py loads the checkout's own step table.

A job whose ci-stable lay falls back (the lay action "warns and leaves the checkout's own copy"), or that has no lay
step (pr-pipeline.yml ios-macos), runs this copy. cmux#71224 added `workflow = ...` to ci/steps.d/compile-rust-changed.toml
while this copy refused the key, so every such job died in `ci/run` with
`TableError: step compile-rust-changed: unknown keys ['workflow']` (cmux#83132, base web-browser run 49304190602).
cmux#88740 did it again with `tier = "full"`: the job that runs this test lays ci-stable's scripts/ci over the checkout
first, so the newer copy would have loaded the table. The files therefore come from the commit (HEAD), never from the
worktree, and run in a subprocess. ci/steps.d/ci-steps-own-copy-loads.toml runs it on every landing that touches either.
"""
from __future__ import annotations

import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# The table, its runner, and what the runner's input builders read (ci_steps.BUILT_INPUTS_SPARSE).
COMMITTED = ("ci", "scripts", "tests", ".github")

PROBE = r"""
import sys
import tempfile
sys.path.insert(0, sys.argv[1] + "/scripts/ci")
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
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp) / "commit.tar"
            subprocess.run(["git", "-C", str(ROOT), "archive", "--output", str(tree), "HEAD", *COMMITTED],
                           check=True, timeout=300)
            with tarfile.open(tree) as archive:
                archive.extractall(tmp, filter="data")
            tree.unlink()
            # The table's derived inputs list the tree's files with git ls-files.
            for command in (["init", "-q"], ["-c", "core.autocrlf=false", "add", "-A", "-f"]):
                subprocess.run(["git", "-C", tmp, *command], check=True, timeout=300)
            proc = subprocess.run([sys.executable, "-I", "-c", PROBE, tmp], capture_output=True, text=True, timeout=300)
        self.assertEqual(proc.returncode, 0, proc.stderr[-2000:])
        lines = dict(line.split(" ", 1) if " " in line else (line, "") for line in proc.stdout.splitlines())
        self.assertEqual(lines["routed-own"], "", "a step its own workflow runs was routed into ci/run")
        self.assertEqual(lines["workflow"], ".github/workflows/other.yml")
        self.assertEqual(lines["routed"], "local")


if __name__ == "__main__":
    unittest.main()
