"""The nightly-next promotion's bash 3.2 parse gate (scripts/cmux-next/request-nightly-next.sh scripts_parse_bash32) and
the bash 3.2 it parses with (scripts/ci/bash32-path.sh).

2026-12-06 ("HALP NIGHTLY"): the 19:21Z tick promoted aeeaaea978, whose resolve-leave-build-slot.sh (cmux#75676) did
not parse under macOS /bin/bash 3.2, and nightly-next run 47690952596 failed on it; the feed sat about 9 h behind.
A candidate whose scripts do not parse is now passed over, and a runner with no bash 3.2 never stops the feed.
"""
from __future__ import annotations

import os
import re
import shutil
import stat
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/cmux-next/request-nightly-next.sh"
CHECKER = ROOT / "scripts/ci/check-bash32-parse.sh"
BASH32_PATH = ROOT / "scripts/ci/bash32-path.sh"

# A stand-in for bash 3.2.57: reports the version, and fails `-n` on a file that says BROKEN.
STUB_BASH = """#!/bin/sh
if [ "$1" = -c ]; then echo 3.2.57-stub; exit 0; fi
if [ "$1" = -n ]; then
  if grep -q BROKEN "$2"; then echo "$2: line 1: syntax error: unexpected end of file" >&2; exit 2; fi
  exit 0
fi
exit 0
"""


def write_exec(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class Bash32GateTests(unittest.TestCase):
    def setUp(self) -> None:
        text = SCRIPT.read_text(encoding="utf-8")
        body = re.search(r'^bash32_parse_reason="" bash32_parse_bin=""\nscripts_parse_bash32\(\) \{.*?^\}\n', text, re.S | re.M)
        self.assertIsNotNone(body, "scripts_parse_bash32() moved")
        self.body = body.group(0)
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        write_exec(self.tmp / "bin/bash32", STUB_BASH)
        # The promoting commit's helper: prints the stub, or fails when FAKE_NO_BASH32 is set.
        write_exec(self.tmp / "repo/scripts/ci/bash32-path.sh",
                   f'#!/bin/sh\n[ -z "$FAKE_NO_BASH32" ] || exit 1\necho "{self.tmp}/bin/bash32"\n')
        cand = self.tmp / "cand"
        (cand / "scripts/ci").mkdir(parents=True)
        shutil.copy(CHECKER, cand / "scripts/ci/check-bash32-parse.sh")
        (cand / "scripts/ci/fine.sh").write_text("#!/usr/bin/env bash\necho fine\n", encoding="utf-8")
        self.cand = cand

    def run_gate(self, root: Path | None = None, **env: str) -> subprocess.CompletedProcess:
        script = f'set -euo pipefail\nrepo_root="{self.tmp}/repo"\n{self.body}\nrc=0\nscripts_parse_bash32 abcdef0123456789 "$1" || rc=$?\necho "rc=$rc reason=$bash32_parse_reason"\n'
        full_env = {k: v for k, v in os.environ.items() if k not in ("NIGHTLY_NEXT_BASH32_PARSE", "CMUX_PARSE_BASH")}
        full_env.update(env)
        return subprocess.run(["bash", "-c", script, "_", str(root or self.cand)], env=full_env,
                              capture_output=True, text=True, check=True)

    def test_scripts_that_parse_pass(self) -> None:
        self.assertIn("rc=0 ", self.run_gate().stdout)

    def test_a_script_that_does_not_parse_refuses_and_names_it(self) -> None:
        (self.cand / "scripts/ci/nightly-steps").mkdir()
        (self.cand / "scripts/ci/nightly-steps/leave.sh").write_text("echo \"BROKEN\"\n", encoding="utf-8")
        out = self.run_gate().stdout
        self.assertIn("rc=1 reason=scripts/ci/nightly-steps/leave.sh", out)

    def test_no_bash32_here_does_not_stop_the_feed(self) -> None:
        (self.cand / "scripts/ci/broken.sh").write_text("BROKEN\n", encoding="utf-8")
        done = self.run_gate(FAKE_NO_BASH32="1")
        self.assertIn("rc=0 ", done.stdout)
        self.assertIn("no bash 3.2 on this runner", done.stderr)

    def test_off_and_a_tree_without_the_checker_pass(self) -> None:
        (self.cand / "scripts/ci/broken.sh").write_text("BROKEN\n", encoding="utf-8")
        self.assertIn("rc=0 ", self.run_gate(NIGHTLY_NEXT_BASH32_PARSE="0").stdout)
        old = self.tmp / "old"
        (old / "scripts/ci").mkdir(parents=True)
        (old / "scripts/ci/broken.sh").write_text("BROKEN\n", encoding="utf-8")
        self.assertIn("rc=0 ", self.run_gate(old).stdout)

    def test_request_runs_the_gate_after_the_strings_check_and_its_refusal_is_a_gate(self) -> None:
        text = SCRIPT.read_text(encoding="utf-8")
        request = text[text.index("\nrequest() {"):]
        self.assertLess(request.index("strings_fresh \"$1\""), request.index("scripts_parse_bash32 \"$1\" \"$candidate_root\""))
        self.assertLess(request.index("scripts_parse_bash32 \"$1\""), request.index("web_bundles_green \"$1\""))
        gates = tomllib.loads((ROOT / ".github/nightly-next-gates.toml").read_text(encoding="utf-8"))["gate"]
        gate = next(g for g in gates if g["id"] == "bash32-parse")
        self.assertIn(f'echo "not promoting ${{1:0:12}}: {gate["refusals"][0]} (', text)


class Bash32PathTests(unittest.TestCase):
    def test_a_given_bash32_is_used_as_is(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stub = Path(tmp) / "bash"
            write_exec(stub, STUB_BASH)
            out = subprocess.run(["bash", str(BASH32_PATH)], env={**os.environ, "CMUX_PARSE_BASH": str(stub),
                                 "CMUX_BASH32_CACHE": str(Path(tmp) / "cache")},
                                 capture_output=True, text=True, check=True).stdout.strip()
            self.assertEqual(out, str(stub))

    def test_the_step_table_parses_with_it(self) -> None:
        step = tomllib.loads((ROOT / "ci/steps.d/bash32-scripts.toml").read_text(encoding="utf-8"))["step"]["bash32-scripts"]
        self.assertIn("scripts/ci/bash32-path.sh", step["run"])
        self.assertIn('CMUX_PARSE_BASH="$parse_bash" bash scripts/ci/check-bash32-parse.sh --every\n', step["run"])


if __name__ == "__main__":
    unittest.main()
