#!/usr/bin/env python3
"""scripts/ci/lint_base_cancel.py: a base-branch build is never cancelled by a newer push; PR runs may be."""
import pathlib
import subprocess
import sys
import tempfile
import textwrap

ROOT = pathlib.Path(__file__).resolve().parents[1]
LINT = ROOT / "scripts/ci/lint_base_cancel.py"


def run(files: dict[str, str]):
    with tempfile.TemporaryDirectory() as d:
        wf = pathlib.Path(d)
        for name, body in files.items():
            (wf / name).write_text(textwrap.dedent(body))
        p = subprocess.run([sys.executable, "-I", str(LINT), str(wf)], capture_output=True, text=True)
        return p.returncode, p.stdout


def check(name, files, want_fail, want_text=""):
    rc, out = run(files)
    assert (rc == 1) == want_fail, f"{name}: rc={rc} out={out}"
    assert want_text in out, f"{name}: {want_text!r} not in {out!r}"
    print(f"ok {name}")


PUSH_MAIN = "on:\n  push:\n    branches: [main]\n  pull_request:\n"
check("literal true on a main push", {"a.yml": PUSH_MAIN + "concurrency:\n  group: a-${{ github.ref }}\n  cancel-in-progress: true\njobs: {}\n"},
      True, "push of refs/heads/main")
check("PR-only cancel", {"a.yml": PUSH_MAIN + "concurrency:\n  group: a-${{ github.ref }}\n  cancel-in-progress: ${{ github.event_name == 'pull_request' }}\njobs: {}\n"},
      False)
check("the repo's guard form", {"a.yml": PUSH_MAIN + "concurrency:\n  group: a-${{ github.ref }}\n  cancel-in-progress: ${{ (startsWith(github.event_name, 'pull_request') || !(github.ref == 'refs/heads/main' || github.ref == 'refs/heads/feat-cmux-next' || github.ref == 'refs/heads/nightly-next' || startsWith(github.ref, 'refs/tags/'))) }}\njobs: {}\n"},
      False)
check("false", {"a.yml": PUSH_MAIN + "concurrency:\n  group: a\n  cancel-in-progress: false\njobs: {}\n"}, False)
check("a group of its own run", {"a.yml": PUSH_MAIN + "concurrency:\n  group: a-${{ github.run_id }}\n  cancel-in-progress: true\njobs: {}\n"}, False)
check("run id only on PRs", {"a.yml": PUSH_MAIN + "concurrency:\n  group: a-${{ github.event_name == 'push' && github.ref || github.run_id }}\n  cancel-in-progress: true\njobs: {}\n"},
      True)
check("PR-only workflow", {"a.yml": "on: [pull_request]\nconcurrency:\n  group: a\n  cancel-in-progress: true\njobs: {}\n"}, False)
check("lane branches only", {"a.yml": "on:\n  push:\n    branches: ['lane/**']\nconcurrency:\n  group: a\n  cancel-in-progress: true\njobs: {}\n"}, False)
check("job level on schedule", {"a.yml": "on:\n  schedule:\n    - cron: '0 * * * *'\njobs:\n  b:\n    concurrency:\n      group: b\n      cancel-in-progress: true\n    runs-on: x\n"},
      True, "job b")
check("dispatch input default", {"a.yml": "on:\n  workflow_dispatch:\n    inputs:\n      suite:\n        default: stress\nconcurrency:\n  group: a\n  cancel-in-progress: ${{ inputs.suite != 'stress' }}\njobs: {}\n"}, False)
check("marked on purpose", {"a.yml": PUSH_MAIN + "concurrency:\n  group: a\n  cancel-in-progress: true # base-cancel-ok: a canceller\njobs: {}\n"}, False)
check("reusable called from a main push", {
    "caller.yml": PUSH_MAIN + "jobs:\n  c:\n    uses: ./.github/workflows/callee.yml\n",
    "callee.yml": "on:\n  workflow_call:\nconcurrency:\n  group: x-${{ github.ref }}\n  cancel-in-progress: true\njobs: {}\n"}, True, "callee.yml")
check("reusable called only from PRs", {
    "caller.yml": "on: [pull_request]\njobs:\n  c:\n    uses: ./.github/workflows/callee.yml\n",
    "callee.yml": "on:\n  workflow_call:\nconcurrency:\n  group: x-${{ github.ref }}\n  cancel-in-progress: true\njobs: {}\n"}, False)
check("tag push", {"a.yml": "on:\n  push:\n    tags: ['v*']\nconcurrency:\n  group: a\n  cancel-in-progress: ${{ github.ref_type != 'branch' }}\njobs: {}\n"}, True, "refs/tags/")

rc, out = subprocess.run([sys.executable, "-I", str(LINT), str(ROOT / ".github/workflows")], capture_output=True, text=True).returncode, ""
assert rc == 0, "the repo's own workflows must pass: python3 scripts/ci/lint_base_cancel.py"
print("ok the repo's workflows")
