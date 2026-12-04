#!/usr/bin/env python3
"""A diagnostic upload-artifact step on the failure path never fails its job.

A step that runs on the failure path (`if:` with always(), !cancelled() or failure()) and uploads
a report, log, receipt or evidence is there for a person to read. On 2026-11-29 one of them turned
the advisory "cmux-next tab switch / frames" check red with `CreateArtifact ETIMEDOUT` (run
46316755388). The measurement had been skipped (queue full) and nothing had failed, but the upload's
transport did. A storage or network hiccup in an optional upload says nothing about the change,
so such a step sets `continue-on-error: true` and keeps running.

Every failure-path upload sets it, unless tests/diagnostic_upload_allowlist.json lists the step
(`<workflow>::<job>::<artifact name as written>`, "#2"... for a repeat in one job) with a reason.
A listed step's artifact is consumed: a later job in the run downloads it, or another workflow,
script or release reads it by name, so a missing upload must fail where it happens. An entry that
no longer matches a step lacking continue-on-error fails too, so the list only shrinks.
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
ALLOWLIST = ROOT / "tests/diagnostic_upload_allowlist.json"
UPLOAD_USES = re.compile(r"actions/upload-artifact(/merge)?@")
FAILURE_PATH = re.compile(r"always\(\)|!\s*cancelled\(\)|failure\(\)")


def workflow_files(root: Path = ROOT) -> list[Path]:
    files = sorted((root / ".github/workflows").glob("*.yml"))
    files += sorted((root / ".github/workflows").glob("*.yaml"))
    files += sorted((root / ".github/actions").rglob("action.yml"))
    files += sorted((root / ".github/actions").rglob("action.yaml"))
    return files


def unguarded(doc: dict, rel: str) -> list[str]:
    """Keys of failure-path upload steps in one parsed file that lack continue-on-error."""
    if "runs" in doc:
        jobs = {"(composite)": {"steps": (doc.get("runs") or {}).get("steps") or []}}
    else:
        jobs = doc.get("jobs") or {}
    out: list[str] = []
    seen: dict[str, int] = {}
    for job_id, job in jobs.items():
        for step in (job or {}).get("steps") or []:
            if not UPLOAD_USES.match(str(step.get("uses", "")).strip()):
                continue
            key = f"{rel}::{job_id}::{(step.get('with') or {}).get('name', '')}"
            seen[key] = seen.get(key, 0) + 1
            key = key if seen[key] == 1 else f"{key}#{seen[key]}"
            if not FAILURE_PATH.search(str(step.get("if", ""))):
                continue
            if step.get("continue-on-error") in (True, "true"):
                continue
            out.append(key)
    return out


def findings(root: Path = ROOT) -> list[str]:
    keys: list[str] = []
    for path in workflow_files(root):
        doc = yaml.safe_load(path.read_text()) or {}
        keys += unguarded(doc, path.relative_to(root).as_posix())
    return keys


def load_allowlist(path: Path = ALLOWLIST) -> dict[str, str]:
    return {e["step"]: e.get("reason", "") for e in json.loads(path.read_text())["allow"]}


class RuleTests(unittest.TestCase):
    def doc(self, text: str) -> dict:
        return yaml.safe_load(text)

    def test_a_failure_path_upload_without_continue_on_error_is_found(self):
        doc = self.doc("""
jobs:
  frames:
    steps:
      - if: always()
        uses: actions/upload-artifact@abc
        with: {name: report}
      - if: ${{ !cancelled() }}
        uses: actions/upload-artifact@abc
        continue-on-error: true
        with: {name: report}
      - uses: actions/upload-artifact@abc
        with: {name: handoff}
""")
        self.assertEqual(unguarded(doc, "w.yml"), ["w.yml::frames::report"])

    def test_composite_actions_and_failure_only_steps_count(self):
        doc = self.doc("""
runs:
  steps:
    - if: failure()
      uses: actions/upload-artifact/merge@abc
      with: {name: logs}
""")
        self.assertEqual(unguarded(doc, "a/action.yml"), ["a/action.yml::(composite)::logs"])


class WorkflowTests(unittest.TestCase):
    def test_every_failure_path_upload_continues_on_error_or_is_listed(self):
        allow = load_allowlist()
        missing = [k for k in findings() if k not in allow]
        self.assertEqual(missing, [], "a failure-path upload that a transport error would turn red; set "
                         "`continue-on-error: true` if it is diagnostic, or list it in "
                         f"{ALLOWLIST.relative_to(ROOT)} with what consumes it")

    def test_the_allowlist_has_reasons_and_no_stale_entries(self):
        allow = load_allowlist()
        self.assertEqual([k for k, why in allow.items() if not why.strip()], [])
        current = set(findings())
        self.assertEqual(sorted(k for k in allow if k not in current), [],
                         "these entries match no unguarded step; delete them")


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
