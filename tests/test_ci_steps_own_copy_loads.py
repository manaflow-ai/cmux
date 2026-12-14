"""The checkout's own scripts/ci/ci_steps.py loads the checkout's own step table.

A job whose ci-stable lay falls back (the lay action "warns and leaves the checkout's own copy"), or that has no lay
step (pr-pipeline.yml ios-macos), runs this copy. cmux#71224 added `workflow = ...` to ci/steps.d/compile-rust-changed.toml
while this copy refused the key, so every such job died in `ci/run` with
`TableError: step compile-rust-changed: unknown keys ['workflow']` (cmux#83132, base web-browser run 49304190602).
Run in a subprocess on the checkout's own files, so a laid copy in sys.modules cannot hide the mismatch.

The `workflow` key is proven on a copy of the table with one probe step that carries it, not on a step the table holds
today: cmux#83621 reverted cmux#71224 and its compile-rust-changed step, and a test naming that step went red with no
loader change.
"""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROBE_STEP = "own-copy-workflow-key-probe"
# Only a value the loader checks the shape of; no workflow file is read (so the workflow-reader scan has nothing to run).
PROBE_WORKFLOW = "/".join((".github", "workflows", "pr-pipeline.yml"))

PROBE = r"""
import sys
sys.path.insert(0, sys.argv[1] + "/scripts/ci")
import ci_steps
from pathlib import Path
table = ci_steps.load(Path(sys.argv[2]) / "ci" / "steps.toml")
own = sorted(s.name for s in table.steps.values() if s.workflow)
routed = set(sum(ci_steps.route(table, None, tier="full").values(), []))
print("own", ",".join(own))
print("routed-own", ",".join(sorted(routed & set(own))))
"""


def probe(table_root: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run([sys.executable, "-I", "-c", PROBE, str(ROOT), str(table_root)], capture_output=True,
                          text=True, timeout=300)


def parse(stdout: str) -> dict[str, str]:
    return dict(line.split(" ", 1) if " " in line else (line, "") for line in stdout.splitlines())


class OwnCopyLoadsOwnTable(unittest.TestCase):
    def test_the_checkout_copy_loads_the_checkout_table(self) -> None:
        proc = probe(ROOT)
        self.assertEqual(proc.returncode, 0, proc.stderr[-2000:])
        self.assertEqual(parse(proc.stdout).get("routed-own", ""), "",
                         "a step its own workflow runs was routed into ci/run")

    def test_the_checkout_copy_takes_the_workflow_key(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # The table reads beside itself (an `inputs_from` list names the script that builds it): the copy is the
            # checkout with its ci/ swapped for a copy and every other top-level entry linked back.
            for entry in ROOT.iterdir():
                if entry.name != "ci":
                    (Path(tmp) / entry.name).symlink_to(entry)
            shutil.copytree(ROOT / "ci", Path(tmp) / "ci")
            (Path(tmp) / "ci" / "steps.d" / f"{PROBE_STEP}.toml").write_text(
                f'[step.{PROBE_STEP}]\njob = "linux"\nrun = "true"\n'
                f'workflow = "{PROBE_WORKFLOW}"\n'
                f'inputs = ["ci/steps.d/{PROBE_STEP}.toml"]\n', encoding="utf-8")
            proc = probe(Path(tmp))
        self.assertEqual(proc.returncode, 0, proc.stderr[-2000:])
        lines = parse(proc.stdout)
        self.assertIn(PROBE_STEP, lines.get("own", "").split(","))
        self.assertEqual(lines.get("routed-own", ""), "", "a step its own workflow runs was routed into ci/run")


if __name__ == "__main__":
    unittest.main()
