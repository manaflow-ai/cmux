#!/usr/bin/env python3
"""ios_sim_test_filter.py: a filter that selects no test fails the run.

Run: python3 scripts/ci/tests/test_ios_sim_test_filter.py
"""

import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/ci/ios_sim_test_filter.py"
if str(SCRIPT.parent) not in sys.path:
    sys.path.insert(0, str(SCRIPT.parent))
import ios_sim_test_filter  # noqa: E402


def case(name, result="Passed", skip=None):
    node = {"nodeType": "Test Case", "name": name, "result": result}
    if skip is not None:  # xcresulttool's child of a case that threw XCTSkip
        node["children"] = [{"nodeType": "Skip Message", "name": "Test skipped - " + skip}]
    return node


def node_id(node, ident):
    node["nodeIdentifier"] = ident
    return node


def tree(*bundles):
    return {"testNodes": [{"nodeType": "Test Plan", "name": "CmuxMobileKit", "children": list(bundles)}]}


def bundle(name, *suites, kind="Unit test bundle"):
    return {"nodeType": kind, "name": name, "children": list(suites)}


def suite(name, *children):
    return {"nodeType": "Test Suite", "name": name, "children": list(children)}


LIVE = bundle(
    "CmuxMobileLiveTests",
    suite("LinkRecoveryTests", case("testRedial()"), case("testRoam()")),
    suite("DaemonTerminalSessionTests", case("testAttach()", "Skipped")),
)


def run(test_tree, *items):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "kit-tests.json"
        if test_tree is not None:
            path.write_text(json.dumps(test_tree), encoding="utf-8")
        out = io.StringIO()
        err = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = ios_sim_test_filter.main([str(SCRIPT), str(path), *items])
    return code, out.getvalue() + err.getvalue()


class FilterTests(unittest.TestCase):
    def test_a_filter_that_ran_tests_passes(self):
        for item in (
            "CmuxMobileLiveTests",
            "CmuxMobileLiveTests/LinkRecoveryTests",
            "-only-testing:CmuxMobileLiveTests/LinkRecoveryTests/testRoam",
            "CmuxMobileLiveTests/LinkRecoveryTests/testRoam()",
        ):
            code, out = run(tree(LIVE), item)
            self.assertEqual(code, 0, (item, out))

    def test_a_display_named_nested_suite_matches_by_its_type_path(self):
        # Swift Testing names a suite by its display name in the tree; -only-testing: takes the type path, nested
        # suites and all. WorkspaceCacheSaveBurstPerfTests ran and passed, and the step failed "matched no test".
        perf = bundle("CmuxMobileInstantPerfTests", node_id(suite(
            "Instant list perf: small vs god",
            node_id(suite("DSA bench: snapshot save gate",
                          node_id(case("snapshot_save_gate"), "InstantPerfTests/SnapshotSaveGatePerfTests/gate()")),
                    "InstantPerfTests/SnapshotSaveGatePerfTests"),
        ), "InstantPerfTests"))
        for item in ("CmuxMobileInstantPerfTests",
                     "CmuxMobileInstantPerfTests/InstantPerfTests",
                     "CmuxMobileInstantPerfTests/InstantPerfTests/SnapshotSaveGatePerfTests"):
            self.assertEqual(run(tree(perf), item)[0], 0, item)
        for item in ("CmuxMobileInstantPerfTests/InstantPerfTests/WorkspaceCacheSaveBurstPerfTests",
                     "CmuxMobileInstantPerfTests/SnapshotSaveGatePerfTests"):
            code, out = run(tree(perf), item)
            self.assertEqual(code, 1, (item, out))
            self.assertIn("matched no test", out)

    def test_a_suite_named_under_the_wrong_target_fails_naming_it(self):
        # The measured miss: the suite lives in CmuxMobileLiveTests, so xcodebuild ran nothing and exited 0.
        code, out = run(tree(), "CmuxMobileTerminalTests/DaemonTerminalSessionTests")
        self.assertEqual(code, 1, out)
        self.assertIn("CmuxMobileTerminalTests/DaemonTerminalSessionTests", out)

    def test_one_dead_item_among_live_ones_fails_naming_only_it(self):
        code, out = run(tree(LIVE), "CmuxMobileLiveTests/LinkRecoveryTests", "CmuxMobileLiveTests/NoSuchTests")
        self.assertEqual(code, 1, out)
        self.assertIn("CmuxMobileLiveTests/NoSuchTests matched no test", out)
        self.assertNotIn("LinkRecoveryTests matched", out)

    def test_an_unknown_test_method_fails(self):
        code, out = run(tree(LIVE), "CmuxMobileLiveTests/LinkRecoveryTests/testNope")
        self.assertEqual(code, 1, out)

    def test_a_filter_whose_tests_were_all_skipped_fails_as_nothing_ran(self):
        # Every selected test skipped itself: the run proves nothing, but it is not a filter miss either.
        code, out = run(tree(LIVE), "CmuxMobileLiveTests/DaemonTerminalSessionTests")
        self.assertEqual(code, 1, out)
        self.assertIn("nothing ran: every selected test skipped itself", out)
        self.assertNotIn("matched no test", out)

    def test_a_test_that_skips_itself_beside_ones_that_ran_is_a_skip_not_a_miss(self):
        # ovn-75476 (2026-12-06): HomeNewMessageUITests/testTheMainChiefSendsToTheChiefRoot throws XCTSkip in setUp
        # ("Cloud is removed from the iPhone app (CloudGate)"); a walk of 19 passed, 0 failed, 1 skipped exited 1.
        ui = bundle("CmuxMobileAppUITests",
                    suite("ChiefTabUITests", case("testOpens()"), case("testSends()")),
                    suite("HomeNewMessageUITests", node_id(case(
                        "testTheMainChiefSendsToTheChiefRoot()", "Skipped",
                        skip="Cloud is removed from the iPhone app (CloudGate)"),
                        "HomeNewMessageUITests/testTheMainChiefSendsToTheChiefRoot()")),
                    kind="UI test bundle")
        code, out = run(tree(ui), "-only-testing:CmuxMobileAppUITests/ChiefTabUITests",
                        "-only-testing:CmuxMobileAppUITests/HomeNewMessageUITests/testTheMainChiefSendsToTheChiefRoot")
        self.assertEqual(code, 0, out)
        self.assertIn("test filter: skipped: CmuxMobileAppUITests/HomeNewMessageUITests/testTheMainChiefSendsToTheChiefRoot: "
                      "1 test(s) skipped themselves (Cloud is removed from the iPhone app (CloudGate))", out)
        self.assertNotIn("FAIL", out)
        # A miss beside it still fails, naming only the miss.
        code, out = run(tree(ui), "CmuxMobileAppUITests/ChiefTabUITests", "CmuxMobileAppUITests/HomeNewMessageUITests",
                        "CmuxMobileAppUITests/NoSuchUITests")
        self.assertEqual(code, 1, out)
        self.assertIn("FAIL: CmuxMobileAppUITests/NoSuchUITests matched no test", out)
        self.assertIn("skipped: CmuxMobileAppUITests/HomeNewMessageUITests", out)

    def test_a_missing_result_tree_fails(self):
        code, out = run(None, "CmuxMobileLiveTests/LinkRecoveryTests")
        self.assertEqual(code, 1, out)
        self.assertIn("no test case ran", out)

    def test_ui_bundles_match_too(self):
        ui = bundle("CmuxMobileAppUITests", suite("LaunchTTIUITests", case("testLaunch()")), kind="UI test bundle")
        self.assertEqual(run(tree(ui), "CmuxMobileAppUITests/LaunchTTIUITests")[0], 0)
        self.assertEqual(run(tree(ui), "CmuxMobileAppUITests/LaunchTTIUITestz")[0], 1)

    def test_a_test_skipped_in_the_main_run_counts_when_its_measured_pass_ran_it(self):
        # T43: a test gated on CMUX_KIT_MEASURED_ALONE is skipped in the main run and runs in its own pass
        # (ios_kit_measured_alone.py); only= naming it alone ran it, and must not fail as "none ran".
        measured = bundle("CmuxMobileLiveTests", suite("DaemonTerminalSessionTests", case("testAttach()")))
        with tempfile.TemporaryDirectory() as tmp:
            main, alone = Path(tmp) / "kit-tests.json", Path(tmp) / "kit-measured-tests.json"
            main.write_text(json.dumps(tree(LIVE)))
            alone.write_text(json.dumps(tree(measured)))
            item = "CmuxMobileLiveTests/DaemonTerminalSessionTests"
            both = subprocess.run([sys.executable, "-I", str(SCRIPT), str(main), "--also", str(alone), item],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL)
            only_main = subprocess.run([sys.executable, "-I", str(SCRIPT), str(main), item], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(both.returncode, 0, both.stdout + both.stderr)
        self.assertEqual(only_main.returncode, 1, only_main.stdout)

    def test_the_sim_script_checks_kit_and_ui_filters(self):
        text = (ROOT / "scripts/ci/cmux-next-ios-sim.sh").read_text()
        self.assertIn('kit_trees=("$out/kit-tests.json")', text)
        self.assertIn('kit_trees+=(--also "$out/kit-measured-tests.json")', text)
        self.assertIn('ios_sim_test_filter.py "${kit_trees[@]}" "${kit_only[@]}"', text)
        self.assertIn('ios_sim_test_filter.py "$out/ui-tests.json" "${ui_suites[@]}"', text)
        # A skip is said in SUMMARY.md as a skip, for kit and UI filters alike.
        self.assertIn("s/^test filter: skipped: /- UI filter: skipped, not missing: /p", text)
        self.assertIn("s/^test filter: skipped: /- kit filter: skipped, not missing: /p", text)


if __name__ == "__main__":
    unittest.main()
