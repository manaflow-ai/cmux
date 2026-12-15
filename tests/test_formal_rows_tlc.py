#!/usr/bin/env python3
"""Check the LayoutRows wrapper with synthetic TLC outcomes, without Java or downloads."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


RUNNER = Path(__file__).resolve().parents[1] / "plans/cmux-next/formal/run-rows-tlc.sh"
MAIN = ["LayoutRows.cfg", "LayoutRows_2clients.cfg", "LayoutRows_dock3.cfg", "LayoutRows_frame.cfg"]
MUTANTS = {
    "keepEmptyRow": (12, "Invariant R2_NoEmptyContainer"),
    "dock3_noDockNormalize": (12, "Invariant R5_DockConsistent"),
    "ownPlaceRowOnly": (13, "Action property R6_OwnPlaceComplete"),
    "noDedup": (12, "Invariant ExactlyOnce"),
    "noFocusRepair": (12, "Invariant ViewValid"),
    "focusColumnFirst": (12, "Invariant FocusStaysLocal"),
    "respawnDropsTab": (12, "Invariant R3_TabConservation"),
    "frame_dockAllowsRows": (12, "Invariant E3_BandOneRow"),
    "frame_pinRowNoCascade": (12, "Invariant R2_NoEmptyContainer"),
    "frame_orientTouchesPins": (13, "Action property E7_OrientationOnly"),
}
OUTCOMES = {name: (0, "Model checking completed. No error has been found.") for name in MAIN}
OUTCOMES.update({f"LayoutRows_{name}.cfg": (rc, f"Error: {prop} is violated.")
                 for name, (rc, prop) in MUTANTS.items()})
JAVA = r'''#!/bin/sh
if [ "$1" = -version ]; then exit 0; fi
while [ "$#" -gt 0 ]; do
    if [ "$1" = -config ]; then config="$2"; break; fi
    shift
done
printf '%s\n' "$config" >> "$TLC_LOG"
if [ "$config" = "$TLC_OVERRIDE_CONFIG" ]; then
    printf '%s\n' "$TLC_OVERRIDE_OUTPUT"
    exit "$TLC_OVERRIDE_STATUS"
fi
case "$config" in
    LayoutRows.cfg|LayoutRows_2clients.cfg|LayoutRows_dock3.cfg|LayoutRows_frame.cfg)
        echo 'No error'; exit 0 ;;
    LayoutRows_keepEmptyRow.cfg|LayoutRows_frame_pinRowNoCascade.cfg)
        echo 'Error: Invariant R2_NoEmptyContainer is violated.'; exit 12 ;;
    LayoutRows_dock3_noDockNormalize.cfg)
        echo 'Error: Invariant R5_DockConsistent is violated.'; exit 12 ;;
    LayoutRows_ownPlaceRowOnly.cfg)
        echo 'Error: Action property R6_OwnPlaceComplete is violated.'; exit 13 ;;
    LayoutRows_noDedup.cfg)
        echo 'Error: Invariant ExactlyOnce is violated.'; exit 12 ;;
    LayoutRows_noFocusRepair.cfg)
        echo 'Error: Invariant ViewValid is violated.'; exit 12 ;;
    LayoutRows_focusColumnFirst.cfg)
        echo 'Error: Invariant FocusStaysLocal is violated.'; exit 12 ;;
    LayoutRows_respawnDropsTab.cfg)
        echo 'Error: Invariant R3_TabConservation is violated.'; exit 12 ;;
    LayoutRows_frame_dockAllowsRows.cfg)
        echo 'Error: Invariant E3_BandOneRow is violated.'; exit 12 ;;
    LayoutRows_frame_orientTouchesPins.cfg)
        echo 'Error: Action property E7_OrientationOnly is violated.'; exit 13 ;;
    *) exit 151 ;;
esac
'''


class RowsRunnerTest(unittest.TestCase):
    def run_case(self, args, overrides=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            cache = root / "cache"
            cache.mkdir()
            (cache / "tla2tools-1.7.4.jar").touch()
            for name, script in {"java": JAVA, "shasum": "#!/bin/sh\nexit 0\n",
                                 "curl": "#!/bin/sh\nexit 99\n"}.items():
                stub = bin_dir / name
                stub.write_text(script, encoding="utf-8")
                stub.chmod(0o755)
            log = root / "calls"
            config, (status, output) = next(iter((overrides or {"": (0, "")}).items()))
            env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                       TMPDIR=str(root), CMUX_TLA_CACHE=str(cache), TLC_LOG=str(log),
                       TLC_OVERRIDE_CONFIG=config, TLC_OVERRIDE_STATUS=str(status),
                       TLC_OVERRIDE_OUTPUT=output)
            result = subprocess.run(["bash", str(RUNNER), *args], env=env,
                                    capture_output=True, text=True, timeout=30)
            self.assertFalse(list(root.glob("tlc-rows.*")), "temporary directory leaked")
            return result, log.read_text().splitlines() if log.exists() else []

    def test_expected_named_counterexamples(self):
        result, calls = self.run_case(["mutants"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, list(OUTCOMES)[len(MAIN):])
        self.assertEqual(result.stdout.count("OK:"), len(MUTANTS))

    def test_every_mutant_requires_its_own_property(self):
        for name, (status, _) in MUTANTS.items():
            with self.subTest(mutant=name):
                config = f"LayoutRows_{name}.cfg"
                wrong = "Invariant TypeOK" if status == 12 else "Action property Unrelated"
                result, calls = self.run_case(["mutants"], {config: (status, f"Error: {wrong} is violated.")})
                self.assertEqual(calls, list(OUTCOMES)[len(MAIN):])
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"FAIL: {config}", result.stderr)

    def test_wrong_exit_or_missing_violation_fails(self):
        config = "LayoutRows_ownPlaceRowOnly.cfg"
        expected = OUTCOMES[config][1]
        for status, output in [(0, expected), (12, expected), (13, ""),
                               (13, "Error: Evaluating action property R6_OwnPlaceComplete failed."),
                               (75, expected), (150, expected), (137, expected)]:
            with self.subTest(status=status, output=output):
                result, _ = self.run_case(["mutants"], {config: (status, output)})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"FAIL: {config}", result.stderr)

    def test_main_and_all_modes(self):
        result, calls = self.run_case(["main"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, MAIN)
        result, calls = self.run_case([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, list(OUTCOMES))
        result, calls = self.run_case(["all"], {MAIN[0]: (150, "parser error")})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, list(OUTCOMES))

    def test_invalid_arguments_do_not_run_verifier(self):
        for args in (["mutnats"], ["main", "mutants"]):
            with self.subTest(args=args):
                result, calls = self.run_case(args)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
