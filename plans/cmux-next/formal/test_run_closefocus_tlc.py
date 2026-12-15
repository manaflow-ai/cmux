#!/usr/bin/env python3
"""Exercise the runner contract with a synthetic TLC process (no JVM needed)."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

RUNNER = Path(__file__).with_name("run-closefocus-tlc.sh")
JAVA = r'''#!/bin/sh
if [ "$1" = -version ]; then exit 0; fi
while [ "$#" -gt 0 ]; do
    if [ "$1" = -config ]; then cfg="$2"; break; fi
    shift
done
[ -f "$cfg" ] || exit 151
mutant=$(sed -n 's/^[[:space:]]*MUTANT = "\([a-z]*\)"$/\1/p' "$cfg")
if [ "$mutant" = "$TLC_BAD_MUTANT" ]; then
    printf '%s\n' "$TLC_BAD_OUTPUT"
    exit "$TLC_BAD_STATUS"
fi
case "$mutant" in
    none) echo 'No error'; exit 0 ;;
    history) echo 'Error: Action property SuccessorRule is violated.'; exit 13 ;;
    noanchor) echo 'Error: Action property NoJump is violated.'; exit 13 ;;
    center) echo 'Error: Action property MinimalReveal is violated.'; exit 13 ;;
    noreveal) echo 'Error: Invariant Safety is violated.'; exit 12 ;;
    nudge) echo 'Error: Invariant Safety is violated.'; exit 12 ;;
    *) exit 151 ;;
esac
'''


class ClosefocusRunnerTest(unittest.TestCase):
    def run_case(self, args, mutant="", status=0, output=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script_dir = root / "formal"
            script_dir.mkdir()
            shutil.copyfile(RUNNER, script_dir / RUNNER.name)
            for config in ("strip", "strip-recent", "list"):
                (script_dir / f"closefocus-{config}.cfg").write_text(
                    'CONSTANTS\n    MUTANT = "none"\n', encoding="utf-8")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            cache = root / "cache"
            cache.mkdir()
            (cache / "tla2tools-1.7.4.jar").touch()
            for name, source in {"java": JAVA, "shasum": "#!/bin/sh\nexit 0\n",
                                 "curl": "#!/bin/sh\nexit 99\n"}.items():
                executable = bin_dir / name
                executable.write_text(source, encoding="utf-8")
                executable.chmod(0o755)
            env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                       CMUX_TLA_CACHE=str(cache), TMPDIR=str(root),
                       TLC_BAD_MUTANT=mutant, TLC_BAD_STATUS=str(status), TLC_BAD_OUTPUT=output)
            result = subprocess.run(["bash", str(script_dir / RUNNER.name), *args],
                                    env=env, capture_output=True, text=True, timeout=15)
            self.assertFalse(list(root.glob("tlc-closefocus.*")), "temporary directory leaked")
            self.assertFalse(list(script_dir.glob(".closefocus-*.cfg")), "mutant config leaked")
            return result

    def test_all_seven_expected_mutations(self):
        result = self.run_case(["--mutants"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count("caught "), 7)

    def test_nudge_alternate_named_property(self):
        result = self.run_case(["--mutants"], "nudge", 13,
                               "Error: Action property NoSecondScroll is violated.")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count("caught "), 7)

    def test_wrong_or_missing_counterexamples(self):
        for status, output in (
            (0, "No error"),
            (12, "Error: Invariant Safety is violated."),
            (13, "Error: Action property MinimalReveal is violated."),
            (13, "Error: Evaluating action property SuccessorRule failed."),
            (13, ""),
            (150, "Error: Action property SuccessorRule is violated."),
            (137, "Error: Action property SuccessorRule is violated."),
        ):
            with self.subTest(status=status, output=output):
                result = self.run_case(["--mutants"], "history", status, output)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("history did not produce its expected", result.stderr)
                self.assertEqual(result.stdout.count("caught "), 6)

    def test_positive_configs_and_bad_arguments(self):
        self.assertEqual(self.run_case([]).returncode, 0)
        self.assertNotEqual(self.run_case([], "none", 150, "parse failure").returncode, 0)
        self.assertEqual(self.run_case(["--mutnats"]).returncode, 2)


if __name__ == "__main__":
    unittest.main()
