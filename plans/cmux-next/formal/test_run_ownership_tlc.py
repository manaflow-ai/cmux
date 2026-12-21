#!/usr/bin/env python3
"""Check ownership runner result classification with synthetic TLC processes."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

RUNNER = Path(__file__).with_name("run-ownership-tlc.sh")
PROPERTIES = {
    "NoLedger": "NoDoubleApply",
    "NoGapCheck": "MirrorIsPrefix",
    "DropAtNextDelta": "PendingVisible",
    "SettleBeforeMirror": "NoFlicker",
    "PublishBeforeCommit": "NoLostAck",
    "TrustClaimedOwner": "RecordSingleWriter",
    "NoResendOnReconnect": "Convergence",
}
# Minimal synthetic input to exercise the existing mutation generator. This is
# deliberately not a valid TLA+ model: the fixture never invokes real TLC.
MODEL = r'''MODULE OwnershipConvergence
IF m.op.id \in Decided
IF msg.version = confirmed[c].version + 1
/\ UNCHANGED <<durable, staged, toOwner, connected, pending, held, settledOk, issued, faults, retries>>
IF msg.ok => confirmed[c].version >= msg.version
/\ UNCHANGED toClient
IF op.kind = "write" THEN op.target = from ELSE
/\ toOwner' = toOwner \cup {[op |-> o, from |-> c] : o \in Range(pending[c])}
'''
JAVA = r'''#!/bin/sh
for arg do
    case "$arg" in *.tla) model=${arg%.tla} ;; esac
done
printf '%s\n' "$model" >> "$TLC_CALLS"
if [ "$model" = "$TLC_OVERRIDE_MODEL" ]; then
    printf '%s\n' "$TLC_OVERRIDE_OUTPUT"
    exit "$TLC_OVERRIDE_RC"
fi
case "$model" in
    OwnershipConvergence) echo 'Model checking completed. No error has been found.'; exit 0 ;;
    NoLedger) prop=NoDoubleApply ;;
    NoGapCheck) prop=MirrorIsPrefix ;;
    DropAtNextDelta) prop=PendingVisible ;;
    SettleBeforeMirror) prop=NoFlicker ;;
    PublishBeforeCommit) prop=NoLostAck ;;
    TrustClaimedOwner) prop=RecordSingleWriter ;;
    NoResendOnReconnect) prop=Convergence ;;
    *) exit 151 ;;
esac
printf 'Error: Invariant %s is violated.\n' "$prop"
exit 12
'''


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


class OwnershipRunnerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._shared_dir = Path(tempfile.mkdtemp(prefix="tlc-ownership-shared-"))
        cls.addClassCleanup(shutil.rmtree, cls._shared_dir, True)
        cls._scripts = cls._shared_dir / "formal"
        cls._scripts.mkdir()
        shutil.copyfile(RUNNER, cls._scripts / RUNNER.name)
        (cls._scripts / "OwnershipConvergence.tla").write_text(MODEL, encoding="utf-8")
        (cls._scripts / "OwnershipConvergence.cfg").touch()
        cls._bin_dir = cls._shared_dir / "bin"
        cls._bin_dir.mkdir()
        cls._jar = cls._shared_dir / "fixture.jar"
        cls._jar.touch()
        for name, script in {"java": JAVA, "shasum": "#!/bin/sh\ncat >/dev/null\nexit 0\n",
                             "curl": "#!/bin/sh\nexit 99\n"}.items():
            stub = cls._bin_dir / name
            stub.write_text(script, encoding="utf-8")
            stub.chmod(0o755)

    def _exec_case(self, args, model="", rc=0, output=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            temp = root / "tmp"
            temp.mkdir()
            calls = root / "calls"
            env = dict(os.environ, PATH=str(self._bin_dir) + os.pathsep + os.environ["PATH"],
                       TLA2TOOLS_JAR=str(self._jar), TMPDIR=str(temp), TLC_CALLS=str(calls),
                       TLC_OVERRIDE_MODEL=model, TLC_OVERRIDE_RC=str(rc),
                       TLC_OVERRIDE_OUTPUT=output)
            result = subprocess.run(["bash", str(self._scripts / RUNNER.name), *args],
                                    env=env, capture_output=True, text=True, timeout=10)
            leaked = list(temp.iterdir())
            recorded = calls.read_text().splitlines() if calls.exists() else []
            return result, recorded, leaked

    def run_case(self, args, model="", rc=0, output=""):
        result, calls, leaked = self._exec_case(args, model, rc, output)
        self.assertEqual(leaked, [], "temporary model directory leaked")
        return result, calls

    def _run_cases_parallel(self, specs):
        workers = min(len(specs), max(1, _usable_cpus()))
        if workers < 2:
            return [self._exec_case(*spec) for spec in specs]
        with ThreadPoolExecutor(max_workers=workers) as pool:
            return list(pool.map(lambda spec: self._exec_case(*spec), specs))

    def test_all_seven_expected_counterexamples(self):
        result, calls = self.run_case(["--mutants"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["OwnershipConvergence", *PROPERTIES])
        for model, prop in PROPERTIES.items():
            self.assertIn(f"{model}: caught {prop} (TLC exit 12)", result.stdout)

    def test_each_mutant_needs_its_own_invariant(self):
        models = list(PROPERTIES)
        specs = [(["--mutants"], model, 12, "Error: Invariant TypeOK is violated.") for model in models]
        for model, (result, calls, leaked) in zip(models, self._run_cases_parallel(specs)):
            with self.subTest(model=model):
                self.assertEqual(leaked, [], "temporary model directory leaked")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(calls, ["OwnershipConvergence", *PROPERTIES])
                self.assertIn(f"{model}: expected {PROPERTIES[model]}", result.stderr)

    def test_wrong_exit_even_with_expected_diagnostic(self):
        rcs = (0, 11, 13, 75, 76, 150, 151, 137, 143, 255)
        specs = [(["--mutants"], "NoLedger", rc, "Error: Invariant NoDoubleApply is violated.") for rc in rcs]
        for rc, (result, _, leaked) in zip(rcs, self._run_cases_parallel(specs)):
            with self.subTest(rc=rc):
                self.assertEqual(leaked, [], "temporary model directory leaked")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"got exit {rc}", result.stderr)

    def test_missing_or_evaluation_diagnostic(self):
        outputs = ("", "Error: Evaluating invariant NoDoubleApply failed.",
                   "Error: Invariant NoDoubleApply is violated in a different diagnostic.")
        specs = [(["--mutants"], "NoLedger", 12, output) for output in outputs]
        for output, (result, calls, leaked) in zip(outputs, self._run_cases_parallel(specs)):
            with self.subTest(output=output):
                self.assertEqual(leaked, [], "temporary model directory leaked")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(calls, ["OwnershipConvergence", *PROPERTIES])

    def test_positive_model_failure_prevents_mutation_run(self):
        specs = [
            (["--mutants"], "OwnershipConvergence", 150, "Error: parsing failed"),
            ([], "", 0, ""),
        ]
        (r_fail, c_fail, l_fail), (r_ok, c_ok, l_ok) = self._run_cases_parallel(specs)
        self.assertEqual(l_fail, [], "temporary model directory leaked")
        self.assertEqual(l_ok, [], "temporary model directory leaked")
        self.assertNotEqual(r_fail.returncode, 0)
        self.assertEqual(c_fail, ["OwnershipConvergence"])
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
        self.assertEqual(c_ok, ["OwnershipConvergence"])


if __name__ == "__main__":
    unittest.main()
