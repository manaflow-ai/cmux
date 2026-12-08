"""The cmux-tui build job's first-attempt cap on a feat-cmux-next push fits the slowest measured fat musl leg.

2026-11-29 04:00Z (run 46222825383): a 40-minute cap killed both fat-LTO musl legs mid heavy group 5 on
8-core runners, so the window published no cmux-tui tree and the nightly could not ship. The slowest
measured leg that day took 82 minutes (job 141193164034). The cap must stay above that and below the
120-minute cap every other run keeps, so a hung runner still frees the slot sooner.
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-build-package.yml"
SLOWEST_MEASURED_LEG_MIN = 82
FIRST_ATTEMPT = re.compile(
    r"timeout-minutes: \$\{\{ \(github\.event_name == 'push' && github\.ref == 'refs/heads/feat-cmux-next' "
    r"&& github\.run_attempt == 1\) && (\d+) \|\| (\d+) \}\}"
)


def test_first_attempt_cap_fits_the_slowest_fat_musl_leg() -> None:
    matches = FIRST_ATTEMPT.findall(WORKFLOW.read_text(encoding="utf-8"))
    assert len(matches) == 1, matches
    first, other = (int(n) for n in matches[0])
    assert first > SLOWEST_MEASURED_LEG_MIN, first
    assert first < other, (first, other)


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    unittest.main()
