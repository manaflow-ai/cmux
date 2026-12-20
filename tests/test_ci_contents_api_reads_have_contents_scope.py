#!/usr/bin/env python3
"""A job that reads repository files through the contents API holds `contents: read`.

A job-level `permissions:` block replaces the whole token grant, so a block
that names only `actions: read` leaves the job's GITHUB_TOKEN with no contents
scope. A `curl .../repos/$GITHUB_REPOSITORY/contents/...` from that job then
gets HTTP 403. cmux run 48285757473 (2026-12-09): nightly runner-preflight
fell back to the contents API when its host mirror lacked the commit, got 403,
fell back again to a sparse actions/checkout over the runner's previous full
checkout, and exited 56 on the tracked files that checkout left dirty.

Scope: every job whose steps call the contents API (`/contents/` under
`repos/`) and declare their own or inherit a workflow-level `permissions:`
must grant `contents: read` or `contents: write` (or read-all/write-all).
A job with no block anywhere gets the repository default and passes.
Detector for docs/handbook pattern "contents API 403 under a job-scoped token".

Run with workflow files as arguments to check only those files.
"""

from __future__ import annotations

import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
CONTENTS_API = re.compile(r"repos/[^\s'\"]+/contents/")
UNSET = object()


def grants_contents(permissions: object) -> bool:
    if permissions is UNSET or permissions in ("read-all", "write-all"):
        return True
    return isinstance(permissions, dict) and permissions.get("contents") in ("read", "write")


def violations(paths: list[Path]) -> list[str]:
    failures: list[str] = []
    for path in paths:
        document = _safe_load_yaml(path.read_text(encoding="utf-8"))
        if not isinstance(document, dict):
            continue
        top = document.get("permissions", UNSET)
        for name, job in (document.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            steps = job.get("steps") or []
            if not any(CONTENTS_API.search(str(step.get("run", ""))) for step in steps if isinstance(step, dict)):
                continue
            permissions = job.get("permissions", top)
            if not grants_contents(permissions):
                failures.append(
                    f"{path.name} job {name} calls the contents API but its token lacks `contents: read` "
                    f"(permissions: {permissions!r}); add `contents: read` to the job's block"
                )
    return failures


def main(argv: list[str]) -> int:
    paths = [Path(arg) for arg in argv] or sorted(WORKFLOWS.glob("*.y*ml"))
    failures = violations(paths)
    if failures:
        print("contents API reads without contents scope:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    print(f"{len(paths)} workflows: every contents API read holds contents scope")
    return 0


class ContentsScopeTests(unittest.TestCase):
    def check(self, job_permissions: object = UNSET, top: object = UNSET, run: str = "") -> list[str]:
        job: dict = {"runs-on": "ubuntu-24.04", "steps": [{"run": run}]}
        if job_permissions is not UNSET:
            job["permissions"] = job_permissions
        document: dict = {"name": "x", "on": "push", "jobs": {"a": job}}
        if top is not UNSET:
            document["permissions"] = top
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "x.yml"
            path.write_text(yaml.safe_dump(document), encoding="utf-8")
            return violations([path])

    READ = 'curl -fsS "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/contents/$f?ref=$GITHUB_SHA"'

    def test_current_tree_passes(self) -> None:
        self.assertEqual(violations(sorted(WORKFLOWS.glob("*.y*ml"))), [])

    def test_job_block_without_contents_is_rejected(self) -> None:
        self.assertEqual(len(self.check({"actions": "read"}, run=self.READ)), 1)
        self.assertEqual(len(self.check({}, run=self.READ)), 1)

    def test_inherited_empty_top_level_is_rejected(self) -> None:
        self.assertEqual(len(self.check(top={}, run=self.READ)), 1)

    def test_contents_read_or_default_passes(self) -> None:
        for permissions in ({"contents": "read"}, {"contents": "write"}, "read-all", UNSET):
            self.assertEqual(self.check(permissions, run=self.READ), [], permissions)
        self.assertEqual(self.check(top={"contents": "read"}, run=self.READ), [])

    def test_jobs_that_never_call_the_api_pass(self) -> None:
        self.assertEqual(self.check({}, run="echo hi"), [])


if __name__ == "__main__":
    if len(sys.argv) == 1:
        if not unittest.main(argv=sys.argv[:1], exit=False).result.wasSuccessful():
            sys.exit(1)
    sys.exit(main(sys.argv[1:]))
