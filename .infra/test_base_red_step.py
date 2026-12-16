#!/usr/bin/env python3
"""cmux/base_red_step.py: a check step red on the base too passes as base red; red only here fails."""
from __future__ import annotations

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import base_red_step  # noqa: E402


class BaseRedStep(unittest.TestCase):
    def go(self, verdicts: dict[str, int], base_exists: bool = True) -> tuple[int, list[list[str]], str]:
        calls: list[list[str]] = []

        def run(cmd):
            calls.append(cmd)
            return verdicts[cmd[2].split("/")[0]]

        with tempfile.TemporaryDirectory() as d:
            base = str(Path(d) / "base" / "cmux") if base_exists else str(Path(d) / "absent")
            if base_exists:
                Path(base).mkdir(parents=True)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = base_red_step.main(["--infra", "infra/cmux", "--base", base, "--",
                                           "python3", "-IB", "infra/cmux/scripts/ci/check.py", "--check", "cmux/x.yml"],
                                          run=lambda c: run([c[0], c[1], c[2].replace(base, "base/cmux")] + c[3:]))
        return code, calls, out.getvalue()

    def test_green_runs_once(self):
        code, calls, _ = self.go({"infra": 0})
        self.assertEqual(code, 0)
        self.assertEqual(len(calls), 1)

    def test_red_on_base_too_is_base_red(self):
        code, calls, out = self.go({"infra": 1, "base": 1})
        self.assertEqual(code, 0)
        self.assertEqual(calls[1][2], "base/cmux/scripts/ci/check.py")
        self.assertEqual(calls[1][4], "cmux/x.yml", "only the --infra path is rewritten, cmux's tree stays")
        self.assertIn("::warning::base red", out)

    def test_red_only_here_fails(self):
        code, _, out = self.go({"infra": 1, "base": 0})
        self.assertEqual(code, 1)
        self.assertIn("this commit broke it", out)

    def test_no_base_copy_fails(self):
        code, calls, _ = self.go({"infra": 1}, base_exists=False)
        self.assertEqual(code, 1)
        self.assertEqual(len(calls), 1)

    def test_rewrite_prefix_only(self):
        self.assertEqual(base_red_step.rewrite(["infra/cmux/a.py", "cmux/infra/cmux"], "infra/cmux", "base/cmux"),
                         ["base/cmux/a.py", "cmux/infra/cmux"])


if __name__ == "__main__":
    unittest.main()
