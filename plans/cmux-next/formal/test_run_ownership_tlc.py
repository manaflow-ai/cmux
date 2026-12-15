#!/usr/bin/env python3
"""Check ownership runner result classification with synthetic TLC processes."""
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


class OwnershipRunnerTest(unittest.TestCase):
    def run_case(self, args, model="", rc=0, output=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "formal"
            scripts.mkdir()
            shutil.copyfile(RUNNER, scripts / RUNNER.name)
            (scripts / "OwnershipConvergence.tla").write_text(MODEL, encoding="utf-8")
            (scripts / "OwnershipConvergence.cfg").touch()
            bin_dir = root / "bin"
            bin_dir.mkdir()
            jar = root / "fixture.jar"
            jar.touch()
            for name, script in {"java": JAVA, "shasum": "#!/bin/sh\nexit 0\n",
                                 "curl": "#!/bin/sh\nexit 99\n"}.items():
                stub = bin_dir / name
                stub.write_text(script, encoding="utf-8")
                stub.chmod(0o755)
            temp = root / "tmp"
            temp.mkdir()
            calls = root / "calls"
            env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                       TLA2TOOLS_JAR=str(jar), TMPDIR=str(temp), TLC_CALLS=str(calls),
                       TLC_OVERRIDE_MODEL=model, TLC_OVERRIDE_RC=str(rc),
                       TLC_OVERRIDE_OUTPUT=output)
            result = subprocess.run(["bash", str(scripts / RUNNER.name), *args],
                                    env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(list(temp.iterdir()), [], "temporary model directory leaked")
            return result, calls.read_text().splitlines()

    def test_all_seven_expected_counterexamples(self):
        result, calls = self.run_case(["--mutants"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["OwnershipConvergence", *PROPERTIES])
        for model, prop in PROPERTIES.items():
            self.assertIn(f"{model}: caught {prop} (TLC exit 12)", result.stdout)

    def test_each_mutant_needs_its_own_invariant(self):
        for model in PROPERTIES:
            with self.subTest(model=model):
                result, calls = self.run_case(["--mutants"], model, 12,
                                              "Error: Invariant TypeOK is violated.")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(calls, ["OwnershipConvergence", *PROPERTIES])
                self.assertIn(f"{model}: expected {PROPERTIES[model]}", result.stderr)

    def test_wrong_exit_even_with_expected_diagnostic(self):
        for rc in (0, 11, 13, 75, 76, 150, 151, 137, 143, 255):
            with self.subTest(rc=rc):
                result, _ = self.run_case(["--mutants"], "NoLedger", rc,
                                          "Error: Invariant NoDoubleApply is violated.")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"got exit {rc}", result.stderr)

    def test_missing_or_evaluation_diagnostic(self):
        for output in ("", "Error: Evaluating invariant NoDoubleApply failed.",
                       "Error: Invariant NoDoubleApply is violated in a different diagnostic."):
            with self.subTest(output=output):
                result, calls = self.run_case(["--mutants"], "NoLedger", 12, output)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(calls, ["OwnershipConvergence", *PROPERTIES])

    def test_positive_model_failure_prevents_mutation_run(self):
        result, calls = self.run_case(["--mutants"], "OwnershipConvergence", 150,
                                      "Error: parsing failed")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["OwnershipConvergence"])
        result, calls = self.run_case([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["OwnershipConvergence"])


if __name__ == "__main__":
    unittest.main()
