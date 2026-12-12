#!/usr/bin/env python3
"""No workflow or script calls the retired Auto store.

cmux#76577 (2026-12-07) removed the v1 Auto store under Leo's "we dont need to serve autocloud": the
AUTO_SESSION_DO and AUTO_SESSION_INDEX_DO bindings are gone, /v1/auto-sessions is deleted and AutoSessionDO answers
410. Three journeys kept calling it (auto-journey.ts, auto-journal-nightly-recovery.ts, autocloud-sync-probe.ts) and
sat red on feat-cmux-next for days with HTTP 404, read as an outage. This fails when a file under .github/, scripts/ or
tests/ names a /v1/auto-sessions route or the AUTO_SESSION_DO / AUTO_SESSION_INDEX_DO binding again.

A record that only cites the route (a past approval, not a caller) goes in ALLOWED with its reason.
Run: python3 tests/test_retired_auto_store_callers.py
"""

from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCAN = (".github", "scripts", "tests")
RETIRED = re.compile(r"/v1/auto-sessions\b|\bAUTO_SESSION(?:_INDEX)?_DO\b")
ALLOWED = {
    # This detector names what it looks for.
    "tests/test_retired_auto_store_callers.py": "the detector itself",
    # The 2026-11-27 approval of migration v22 quotes the routes it approved; a record, never called.
    "scripts/cmux-next/release/production-approvals.json": "past production approval text",
}


def tracked_files() -> list[str]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", *SCAN], check=True, capture_output=True).stdout
    return [p for p in out.decode().split("\0") if p]


def offenders(files: list[str]) -> list[str]:
    found = []
    for rel in files:
        if rel in ALLOWED:
            continue
        path = ROOT / rel
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        for n, line in enumerate(text.splitlines(), 1):
            if RETIRED.search(line):
                found.append(f"{rel}:{n}: {line.strip()[:160]}")
    return found


class RetiredAutoStoreCallers(unittest.TestCase):
    def test_no_workflow_or_script_calls_the_retired_auto_store(self):
        bad = offenders(tracked_files())
        self.assertEqual(bad, [], "these call the Auto store cmux#76577 removed (/v1/auto-sessions answers 404, "
                         "AutoSessionDO 410); delete the caller or move it to a live route:\n" + "\n".join(bad))

    def test_allowed_entries_still_exist(self):
        for rel in ALLOWED:
            self.assertTrue((ROOT / rel).is_file(), f"{rel} is gone: drop it from ALLOWED")

    def test_the_pattern_catches_the_shapes_the_journeys_used(self):
        for line in ('`${api}/v1/auto-sessions${route}`', 'api.raw("PUT", "/v1/auto-sessions/machine")',
                     "a stack with no AUTO_SESSION_DO bound", "env.AUTO_SESSION_INDEX_DO.get(id)"):
            self.assertRegex(line, RETIRED)
        for line in ("/v1/auto-sessionsx", "/v1/handoffs", "AUTO_SESSION_DONE", "auto_session/set"):
            self.assertNotRegex(line, RETIRED)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
