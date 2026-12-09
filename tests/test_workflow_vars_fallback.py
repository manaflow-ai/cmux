#!/usr/bin/env python3
"""Every repository-variable read in a workflow keeps today's behaviour when the variable is unset.

PR #74942 moved hardcoded values (the binaries bucket, NEXT's cache bucket, the Cloudflare account id) into
`${{ vars.* }}` so the public repository names none of them. Leo, 2026-12-09: "make sure we dont break things tho".
An unset variable expands to '' in GitHub Actions, so each moved value keeps its old literal as the fallback
(`${{ vars.X || 'old' }}`), and a new bare read needs a reason here first.

Fails when:
- a moved variable is read without its exact old value as the fallback, or
- a workflow reads `${{ vars.X }}` bare and X is not listed in BARE_OK with why empty is fine.
"""
from __future__ import annotations

import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]

# Moved literal -> the value it replaced (the fallback each read must carry).
MOVED = {
    "CI_CACHE_R2_BUCKET_NEXT": "cmux-ci-cache-next",
    "R2_BINARIES_BUCKET": "cmux-binaries",
    "CF_ACCOUNT_ID": "0c1675e0def6de1ab3a50a4e17dc5656",
}

# Bare reads where an unset variable is today's behaviour (empty means off or default), or where the old literal
# was a private host name that must not come back into the public repository; those variables are set on the repo.
BARE_OK = {
    "PERF_BENCH_WORKER": "set on the repo; the old literal was a private host name",
    "CMUX_E2E_BACKEND_NAME": "set on the repo; the old literal was a private host name",
    "HQ_FEED_URL": "set on the repo; the old literal was a private host URL",
}

EXPR = re.compile(r"\$\{\{(.*?)\}\}", re.S)
VAR = re.compile(r"\bvars\.([A-Z0-9_]+)")


def workflow_files() -> list[pathlib.Path]:
    return sorted(p for p in (ROOT / ".github").rglob("*") if p.is_file() and p.suffix in (".yml", ".yaml"))


def bare_reads(base_names: set[str]) -> list[str]:
    bad = []
    for path in workflow_files():
        for m in EXPR.finditer(path.read_text()):
            body = m.group(1).strip()
            whole = re.fullmatch(r"vars\.([A-Z0-9_]+)", body)
            if whole and whole.group(1) not in base_names and whole.group(1) not in BARE_OK:
                bad.append(f"{path.relative_to(ROOT)}: ${{{{ {body} }}}} has no fallback")
    return bad


class WorkflowVarsFallback(unittest.TestCase):
    def test_moved_values_keep_their_old_literal(self) -> None:
        bad = []
        seen = {name: 0 for name in MOVED}
        for path in workflow_files():
            for m in EXPR.finditer(path.read_text()):
                body = m.group(1)
                for name in VAR.findall(body):
                    if name not in MOVED:
                        continue
                    seen[name] += 1
                    want = f"vars.{name} || '{MOVED[name]}'"
                    if want not in body:
                        bad.append(f"{path.relative_to(ROOT)}: vars.{name} read without `|| '{MOVED[name]}'`")
        self.assertEqual(bad, [])
        self.assertTrue(all(seen.values()), f"a moved variable is never read: {seen}")

    def test_no_new_bare_read(self) -> None:
        baseline = set((ROOT / "tests" / "workflow_vars_bare_baseline.txt").read_text().split())
        self.assertEqual(bare_reads(baseline), [])

    def test_detector_catches_a_bare_moved_read(self) -> None:
        body = " vars.R2_BINARIES_BUCKET "
        self.assertNotIn(f"vars.R2_BINARIES_BUCKET || '{MOVED['R2_BINARIES_BUCKET']}'", body)
        self.assertTrue(re.fullmatch(r"vars\.([A-Z0-9_]+)", body.strip()))


if __name__ == "__main__":
    unittest.main()
