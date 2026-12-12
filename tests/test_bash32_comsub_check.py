#!/usr/bin/env python3
"""scripts/ci/bash32_comsub_check.py: the scanner finds each $( ... ) body whole (no bash needed), and, where a
bash 3 is at hand (macOS /bin/bash or CMUX_PARSE_BASH), the check names cmux#78446's case and passes its fix."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("comsub", ROOT / "scripts/ci/bash32_comsub_check.py")
comsub = importlib.util.module_from_spec(spec)
spec.loader.exec_module(comsub)

BARE = """f() {
  archs="$(
    for arch in $1; do
      case "$arch" in
        arm64|aarch64) printf 'arm64\\n' ;;
        *) echo other ;;
      esac
    done
  )" || return 2
}
"""


def bash3() -> str:
    for cand in (os.environ.get("CMUX_PARSE_BASH", ""), "/bin/bash"):
        if cand and os.path.exists(cand):
            v = subprocess.run([cand, "-c", "echo ${BASH_VERSINFO[0]}"], capture_output=True, text=True).stdout.strip()
            if v == "3":
                return cand
    return ""


class Scanner(unittest.TestCase):
    def test_case_patterns_do_not_end_the_substitution(self):
        (line, body), = comsub.bodies(BARE)
        self.assertEqual(line, 2)
        self.assertIn("esac", body)
        self.assertTrue(body.rstrip().endswith("done"))

    def test_nested_quoted_and_arithmetic(self):
        text = 'a="$(dirname "$(pwd)")"; b=$(( 1 + (2) )); c=$(echo ")" \'(\' `echo )`)\n'
        got = [b for _, b in comsub.bodies(text)]
        self.assertIn("pwd", got)
        self.assertIn('dirname "$(pwd)"', got)
        self.assertIn("echo \")\" '(' `echo )`", got)
        self.assertEqual(len(got), 3)  # $(( )) is arithmetic, not a substitution

    def test_heredoc_body_and_comments_are_skipped(self):
        text = "x=$(python3 - <<'PY'\nprint(')')  # it's data\nPY\n)\n# $(not code)\necho done\n"
        (line, body), = comsub.bodies(text)
        self.assertEqual(line, 1)
        self.assertIn("print(')')", body)

    def test_leading_paren_patterns(self):
        text = "y=$(case $1 in (a|b) echo ab ;; (*) echo no ;; esac)\n"
        (_, body), = comsub.bodies(text)
        self.assertTrue(body.endswith("esac"))


@unittest.skipUnless(bash3(), "needs a bash 3 (macOS /bin/bash or CMUX_PARSE_BASH)")
class UnderBash3(unittest.TestCase):
    def run_check(self, text: str) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / "s.sh"
            f.write_text("#!/usr/bin/env bash\n" + text)
            return subprocess.run([sys.executable, str(ROOT / "scripts/ci/bash32_comsub_check.py"), "--bash", bash3(),
                                   str(f)], capture_output=True, text=True)

    def test_bare_case_is_named(self):
        r = self.run_check(BARE)
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("line=3::", r.stderr)

    def test_leading_paren_fix_passes(self):
        fixed = BARE.replace("arm64|aarch64)", "(arm64|aarch64)").replace("*) echo", "(*) echo")
        r = self.run_check(fixed)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_heredoc_apostrophe_is_named(self):
        r = self.run_check("v=$(python3 - <<'PY'\n# it's here\nprint(1)\nPY\n)\n")
        self.assertEqual(r.returncode, 1, r.stderr)

    def test_check_syntax_and_parallel_ordering(self):
        with tempfile.TemporaryDirectory() as d:
            p1 = Path(d) / "a_bad_syntax.sh"
            p2 = Path(d) / "b_ok.sh"
            p3 = Path(d) / "c_bad_comsub.sh"
            p1.write_text("#!/usr/bin/env bash\nif then fi\n")
            p2.write_text("#!/usr/bin/env bash\nx=$(echo ok)\n")
            p3.write_text("#!/usr/bin/env bash\n" + BARE)
            r = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/bash32_comsub_check.py"),
                 "--bash", bash3(), "--check-syntax", "--jobs", "4", str(p1), str(p2), str(p3)],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 1, r.stderr)
            self.assertIn(f"::error file={p1}::does not parse under", r.stderr)
            self.assertIn(f"::error file={p3},line=3::", r.stderr)
            self.assertNotIn(str(p2), r.stderr)


if __name__ == "__main__":
    unittest.main()
