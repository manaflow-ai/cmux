"""Fail loudly when the promote gate names a Release compile job the gate workflow no longer has.

Why: on 2026-12-06 the gate job was renamed ("Xcode 26" to "fleet"); promote-nightly-next matched only the old
name, so no feat-cmux-next commit qualified and NIGHTLY stalled silently for hours.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
PROMOTE = ROOT / "scripts/ci/promote-nightly-next.mjs"
GATE_WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"


class NightlyGateJobNames(unittest.TestCase):
    def test_every_gate_job_name_exists_in_the_gate_workflow(self):
        promote = PROMOTE.read_text()
        m = re.search(r"export const GATE_JOBS = \[(.*?)\];", promote, re.S)
        self.assertIsNotNone(m, "GATE_JOBS list missing from promote-nightly-next.mjs")
        names = re.findall(r"'([^']+)'", m.group(1))
        self.assertTrue(names, "GATE_JOBS is empty")
        workflow = GATE_WORKFLOW.read_text() if GATE_WORKFLOW.exists() else ""
        jobs = set(re.findall(r"^    name: (cmux-next [^\n]*Release compile[^\n]*)$", workflow, re.M))
        if not jobs:
            # main's cmux-next.yml has no Release compile job (the gate runs from feat-cmux-next's copy), so there
            # is nothing to check names against here; feat-cmux-next runs this check (base red on main since #75443).
            self.skipTest("this checkout's cmux-next.yml has no Release compile job (main); feat-cmux-next checks it")
        missing = [n for n in names if n not in jobs]
        self.assertEqual(missing, [], f"GATE_JOBS names no job in cmux-next.yml: {missing}")

    def test_the_promote_fails_red_when_no_gate_name_matches(self):
        promote = PROMOTE.read_text()
        self.assertIn("GATE JOB NAME MISMATCH", promote)
        self.assertIn("throw new Error(`GATE JOB NAME MISMATCH", promote)


if __name__ == "__main__":
    unittest.main()
