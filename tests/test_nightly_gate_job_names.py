"""Fail loudly when the promote gate names a Release compile job the gate workflow no longer has.

Why: on 2026-12-06 the gate job was renamed ("Xcode 26" to "fleet"); promote-nightly-next matched only the old
name, so no feat-cmux-next commit qualified and NIGHTLY stalled silently for hours.

The gate runs are feat-cmux-next pushes, so the job names that count are feat-cmux-next's cmux-next.yml, not this
tree's: on main that file is a stub with no jobs (2026-12-06, this test failed main's fast guards for that reason).
The test reads the gate branch's copy (the local origin ref, else one shallow fetch of that file's branch).
"""
import os
import pathlib
import re
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
PROMOTE = ROOT / "scripts/ci/promote-nightly-next.mjs"
GATE_WORKFLOW = ".github/workflows/cmux-next.yml"
GATE_JOB_NAME = re.compile(r"^    name: (cmux-next [^\n]*Release compile[^\n]*)$", re.M)


def gate_branch() -> str:
    m = re.search(r"export const SOURCE = '([^']+)';", PROMOTE.read_text())
    assert m, "SOURCE missing from promote-nightly-next.mjs"
    return m.group(1)


def gate_workflow_text() -> tuple[str | None, str]:
    """The gate workflow as the gate runs see it, and where it was read from (or why it could not be)."""
    local_path = ROOT / GATE_WORKFLOW
    local = local_path.read_text() if local_path.exists() else ""
    if GATE_JOB_NAME.search(local):
        return local, f"this tree's {GATE_WORKFLOW}"
    branch = gate_branch()
    ref = f"refs/remotes/origin/{branch}"

    def show() -> str | None:
        out = subprocess.run(["git", "-C", str(ROOT), "show", f"{ref}:{GATE_WORKFLOW}"],
                             capture_output=True, text=True, timeout=60)
        return out.stdout if out.returncode == 0 else None

    text = show()
    if text is None:
        fetch = subprocess.run(["git", "-C", str(ROOT), "fetch", "--quiet", "--no-tags", "--depth=1",
                                "--no-recurse-submodules", "origin", f"+refs/heads/{branch}:{ref}"],
                               capture_output=True, text=True, timeout=120)
        if fetch.returncode != 0:
            return None, f"git fetch origin {branch} failed: {fetch.stderr.strip()[-300:]}"
        text = show()
    return text, f"origin/{branch}'s {GATE_WORKFLOW}"


def gate_job_names() -> list[str]:
    m = re.search(r"export const GATE_JOBS = \[(.*?)\];", PROMOTE.read_text(), re.S)
    assert m, "GATE_JOBS list missing from promote-nightly-next.mjs"
    return re.findall(r"'([^']+)'", m.group(1))


class NightlyGateJobNames(unittest.TestCase):
    def test_missing_local_workflow_reads_the_gate_branch(self):
        workflow = "    name: cmux-next fleet Release compile\n"
        shown = subprocess.CompletedProcess([], 0, stdout=workflow, stderr="")
        with tempfile.TemporaryDirectory() as directory:
            with mock.patch(f"{__name__}.ROOT", pathlib.Path(directory)), \
                 mock.patch(f"{__name__}.gate_branch", return_value="feat-cmux-next"), \
                 mock.patch(f"{__name__}.subprocess.run", return_value=shown):
                text, source = gate_workflow_text()
        self.assertEqual(text, workflow)
        self.assertEqual(source, f"origin/feat-cmux-next's {GATE_WORKFLOW}")

    def test_every_gate_job_name_exists_in_the_gate_workflow(self):
        names = gate_job_names()
        self.assertTrue(names, "GATE_JOBS is empty")
        workflow, source = gate_workflow_text()
        if workflow is None:
            if os.environ.get("CI"):
                self.fail(f"cannot read the gate workflow: {source}")
            self.skipTest(f"offline, cannot read the gate workflow: {source}")
        jobs = set(GATE_JOB_NAME.findall(workflow))
        self.assertTrue(jobs, f"{source} defines no Release compile job")
        missing = [n for n in names if n not in jobs]
        self.assertEqual(missing, [], f"GATE_JOBS names no job in {source}: {missing}")

    def test_a_stub_workflow_is_not_the_gate(self):
        # main's cmux-next.yml has no jobs; reading it would call every gate name missing.
        stub = "name: cmux-next\non:\n  workflow_dispatch:\njobs:\n  noop:\n    runs-on: ubuntu-latest\n"
        self.assertIsNone(GATE_JOB_NAME.search(stub))
        self.assertEqual(GATE_JOB_NAME.findall("    name: cmux-next fleet Release compile\n"),
                         ["cmux-next fleet Release compile"])

    def test_the_promote_fails_red_when_no_gate_name_matches(self):
        promote = PROMOTE.read_text()
        self.assertIn("GATE JOB NAME MISMATCH", promote)
        self.assertIn("throw new Error(`GATE JOB NAME MISMATCH", promote)


if __name__ == "__main__":
    unittest.main()
