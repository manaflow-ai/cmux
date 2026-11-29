"""No workflow reads a gh answer with `read ... < <(gh ...)`.

A process substitution's exit status is never seen by `read` (or by `|| { ...; exit 1; }` after it), so a failed gh
puts its error body in the variables. cmux ios verify (auto) run 46223434825 (#63835, 2026-11-29 04:08Z) read
"API rate limit exceeded for installation" that way, took "{" for the PR's state, printed "skip: #63835 is {" and
ended green with nothing verified, so cmux/ios-fast waited for a proof forever. Capture gh's output in a variable
with its status checked, validate it, then split it (see cmux-next-ios-verify-auto.yml "Check the pull request").
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BAD = re.compile(r"\bread\b[^\n]*<\s*<\(\s*(?:\w+=\S+\s+)*(?:gh|cmux-gh|lane-gh)\b")
SCAN = [*sorted((ROOT / ".github/workflows").glob("*.y*ml")), *sorted((ROOT / ".github/actions").glob("**/*.y*ml")),
        *sorted((ROOT / "scripts/ci").glob("*.sh"))]


class NoReadFromGhSubstitutionTest(unittest.TestCase):
    def test_pattern_matches_the_old_step(self):
        old = '''read -r state head base from < <(gh api "repos/$REPO/pulls/$PR" --jq '.state') || { exit 1; }'''
        self.assertRegex(old, BAD)
        self.assertNotRegex('IFS=$\'\\t\' read -r a b <<< "$line"', BAD)

    def test_no_workflow_reads_gh_through_process_substitution(self):
        hits = [f"{p.relative_to(ROOT)}:{n}" for p in SCAN for n, line in enumerate(p.read_text().splitlines(), 1)
                if BAD.search(line)]
        self.assertEqual(hits, [], "capture gh in a variable and check its status instead")


if __name__ == "__main__":
    unittest.main()
