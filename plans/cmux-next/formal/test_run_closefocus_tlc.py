#!/usr/bin/env python3
"""Exercise the runner contract with a synthetic TLC process (no JVM needed)."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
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


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


class ClosefocusRunnerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._shared_dir = Path(tempfile.mkdtemp(prefix="tlc-closefocus-shared-"))
        cls.addClassCleanup(shutil.rmtree, cls._shared_dir, True)
        cls._bin_dir = cls._shared_dir / "bin"
        cls._bin_dir.mkdir()
        cls._cache = cls._shared_dir / "cache"
        cls._cache.mkdir()
        (cls._cache / "tla2tools-1.7.4.jar").touch()
        for name, source in {"java": JAVA, "shasum": "#!/bin/sh\ncat >/dev/null\nexit 0\n",
                             "curl": "#!/bin/sh\nexit 99\n"}.items():
            executable = cls._bin_dir / name
            executable.write_text(source, encoding="utf-8")
            executable.chmod(0o755)
        cls._runner_bytes = RUNNER.read_bytes()

    def _exec_case(self, args, mutant="", status=0, output=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script_dir = root / "formal"
            script_dir.mkdir()
            (script_dir / RUNNER.name).write_bytes(self._runner_bytes)
            for config in ("strip", "strip-recent", "list"):
                (script_dir / f"closefocus-{config}.cfg").write_text(
                    'CONSTANTS\n    MUTANT = "none"\n', encoding="utf-8")
            env = dict(os.environ, PATH=str(self._bin_dir) + os.pathsep + os.environ["PATH"],
                       CMUX_TLA_CACHE=str(self._cache), TMPDIR=str(root),
                       TLC_BAD_MUTANT=mutant, TLC_BAD_STATUS=str(status), TLC_BAD_OUTPUT=output)
            result = subprocess.run(["bash", str(script_dir / RUNNER.name), *args],
                                    env=env, capture_output=True, text=True, timeout=15)
            leaked_tmp = list(root.glob("tlc-closefocus.*"))
            leaked_cfg = list(script_dir.glob(".closefocus-*.cfg"))
            return result, leaked_tmp, leaked_cfg

    def run_case(self, args, mutant="", status=0, output=""):
        result, leaked_tmp, leaked_cfg = self._exec_case(args, mutant, status, output)
        self.assertFalse(leaked_tmp, "temporary directory leaked")
        self.assertFalse(leaked_cfg, "mutant config leaked")
        return result

    def _run_cases_parallel(self, specs):
        workers = min(len(specs), max(1, _usable_cpus()))
        if workers < 2:
            return [self._exec_case(*spec) for spec in specs]
        with ThreadPoolExecutor(max_workers=workers) as pool:
            return list(pool.map(lambda spec: self._exec_case(*spec), specs))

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
        cases = (
            (0, "No error"),
            (12, "Error: Invariant Safety is violated."),
            (13, "Error: Action property MinimalReveal is violated."),
            (13, "Error: Evaluating action property SuccessorRule failed."),
            (13, ""),
            (150, "Error: Action property SuccessorRule is violated."),
            (137, "Error: Action property SuccessorRule is violated."),
        )
        specs = [(["--mutants"], "history", status, output) for status, output in cases]
        for (status, output), (result, leaked_tmp, leaked_cfg) in zip(cases, self._run_cases_parallel(specs)):
            with self.subTest(status=status, output=output):
                self.assertFalse(leaked_tmp, "temporary directory leaked")
                self.assertFalse(leaked_cfg, "mutant config leaked")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("history did not produce its expected", result.stderr)
                self.assertEqual(result.stdout.count("caught "), 6)

    def test_positive_configs_and_bad_arguments(self):
        specs = [([], "", 0, ""), ([], "none", 150, "parse failure"), (["--mutnats"], "", 0, "")]
        (r_ok, l1, c1), (r_bad, l2, c2), (r_arg, l3, c3) = self._run_cases_parallel(specs)
        for lt, lc in ((l1, c1), (l2, c2), (l3, c3)):
            self.assertFalse(lt, "temporary directory leaked")
            self.assertFalse(lc, "mutant config leaked")
        self.assertEqual(r_ok.returncode, 0)
        self.assertNotEqual(r_bad.returncode, 0)
        self.assertEqual(r_arg.returncode, 2)


if __name__ == "__main__":
    unittest.main()
