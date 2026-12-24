#!/usr/bin/env python3
"""Portable regression tests for the Android parity inventory and acceptance checks."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("validate-parity-matrix.py")
SPEC = importlib.util.spec_from_file_location("validate_parity_matrix", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class ParityMatrixValidatorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.matrix = MODULE.MATRIX.read_text()
        cls.gesture = next(line for line in cls.matrix.splitlines() if line.startswith("| GE-01 |"))
        cls.flow = next(line for line in cls.matrix.splitlines() if line.startswith("| `adaptive-workspaces`"))

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.path = self.root / "matrix.md"
        self.review = self.root / "review.json"
        self.roots = {name: self.root / name for name in ("ios", "android")}

    def validate(self, markdown):
        self.path.write_text(markdown)
        return MODULE.validate(self.path, review=self.review, results=[self.root], roots=self.roots)

    def test_repository_has_a_contract_for_every_flow_and_gesture(self):
        rows, flows, errors = MODULE.inventory(MODULE.MATRIX)
        self.assertEqual([], errors)
        self.assertEqual(102, len(rows))
        self.assertEqual(10, sum(key.startswith("GE-") for key in rows))
        report, errors = MODULE.validate(MODULE.MATRIX)
        self.assertEqual([], errors)
        self.assertEqual(len(rows), sum(report["status"].values()))
        self.assertEqual(len(MODULE.ios_flows()), report["iosFlows"])
        self.assertEqual(report["iosFlows"], report["mappedFlows"])
        self.assertEqual(sorted(key for key, (_, test) in flows.items() if test == "Missing"),
                         report["missingTests"])
        self.assertEqual(len(report["missingTests"]), sum(report["missingTestsByContract"].values()))
        self.assertEqual(report["green"], report["status"]["Green"] == len(rows))

    def test_device_test_launch_routes_are_in_the_capture_plan(self):
        routes = json.loads((MODULE.ANDROID / "parity/scenes.json").read_text())
        self.assertEqual(len(routes), len(set(routes)))
        for source in (MODULE.ANDROID / "app/src/androidTest").rglob("*.kt"):
            launches = re.findall(r'(?:\blaunch\(|putExtra\("screen",\s*)"([a-z][a-z0-9-]*)"', source.read_text())
            self.assertFalse(set(launches) - set(routes), f"{source.name}: {set(launches) - set(routes)}")

    def test_contract_structure_and_sources(self):
        line = self.gesture
        for old, new, expected in (
            (line, "", "missing contract GE-01"),
            (line, line + "\n" + line, "duplicate ID GE-01"),
            (line, line.replace("GE-01", "GE-99"), "unknown or misplaced ID GE-99"),
            (line, line.rstrip("|"), "expected 5 cells"),
            (line, line.replace("Edge back", ""), "empty cell in GE-01"),
            (line, line.rsplit("|", 2)[0] + "| Ready |", "invalid status for GE-01"),
            ("EdgeBackSwipe.swift", "NoSuchFile.swift", "stale source"),
            (line, line.rsplit("|", 3)[0] + "| undocumented | Open |", "expected source references"),
            ("|---|---|---|---|---|", "", "missing table separator"),
            ("small and large", "small", "missing variant"),
        ):
            with self.subTest(reason=expected):
                self.path.write_text(self.matrix.replace(old, new, 1))
                _, _, errors = MODULE.inventory(self.path)
                self.assertTrue(any(expected in error for error in errors), errors)

    def test_flow_references_must_resolve(self):
        for new, expected in (
            ("", "unmapped iOS flow adaptive-workspaces"),
            (self.flow + "\n" + self.flow, "duplicate flow adaptive-workspaces"),
            (self.flow.replace("adaptive-workspaces", "nonexistent"), "stale iOS flow nonexistent"),
            ("| `adaptive-workspaces` | WS-99 | Missing |", "unknown contract WS-99"),
            ("| `adaptive-workspaces` | WS-05 | `ShellParityTest#tabOrderMatchesShellTabs NoTest#wrong` |",
             "stale Android test NoTest#wrong"),
        ):
            with self.subTest(reason=expected):
                _, errors = self.validate(self.matrix.replace(self.flow, new, 1))
                self.assertTrue(any(expected in error for error in errors), errors)

    def test_one_green_contract_requires_review(self):
        green = self.gesture.rsplit("|", 2)[0] + "| Green |"
        markdown = self.matrix.replace(self.gesture, green, 1)
        report, errors = self.validate(markdown)
        self.assertFalse(report["green"])
        self.assertTrue(any("review.json" in error for error in errors), errors)
        self.review.write_text("{}")
        report, errors = self.validate(markdown)
        self.assertFalse(report["green"])
        self.assertIn("GE-01: missing reviewed dark and light evidence", errors)

    def test_static_comparison_consults_hashes_and_actual_junit_outcomes(self):
        # A single static comparison can be verified while the rest stays open.
        source = next(line for line in self.matrix.splitlines() if line.startswith("| SE-10 |"))
        markdown = self.matrix.replace(source, source.rsplit("|", 2)[0] + "| Green |")
        png = runpy.run_path(str(SCRIPT.with_name("test_android_parity_report.py")))["png"]
        evidence = {}
        for n, mode in enumerate(("dark", "light")):
            stem = f"settings-help-{mode}"
            hashes = {}
            for platform, folder in self.roots.items():
                destination = folder / "screens" / (stem + ".png")
                destination.parent.mkdir(parents=True, exist_ok=True)
                data = png(n * 2 + int(platform == "ios"))
                destination.write_bytes(data)
                hashes[f"{platform}.image"] = hashlib.sha256(data).hexdigest()
            evidence[stem] = {"status": "pass", "contracts": ["SE-10"], "hashes": hashes,
                              "notes": "Unit test fixture", "test": "ShellParityTest#tabOrderMatchesShellTabs"}
        self.review.write_text(json.dumps({"evidence": evidence}))
        junit = self.root / "TEST-ShellParityTest.xml"
        junit.write_text('<testsuite><testcase classname="dev.cmux.android.ShellParityTest" '
                         'name="tabOrderMatchesShellTabs"/></testsuite>')
        report, errors = self.validate(markdown)
        self.assertEqual([], errors)
        self.assertFalse(report["green"])
        junit.unlink()
        self.assertTrue(any("passing test" in error for error in self.validate(markdown)[1]))
        destination.write_bytes(png(55))
        self.assertTrue(any("hashes" in error for error in self.validate(markdown)[1]))

    def test_every_row_green_without_captures_and_tests_still_fails(self):
        self.review.write_text("{}")
        everything = re.sub(r"\| (?:Open|In progress) \|$", "| Green |", self.matrix, flags=re.M)
        report, errors = self.validate(everything)
        self.assertEqual(102, report["status"]["Green"])
        self.assertFalse(report["green"])
        self.assertTrue(any("no passing Android test" in error for error in errors))
        for variant in ("compact", "wide", "landscape", "large-text", "reduced-motion"):
            self.assertTrue(any(f"welcome-dark-{variant}:" in error for error in errors), variant)

    def test_complete_green_requires_every_expected_capture(self):
        def entry(mode):
            return dict(
                key=f"welcome-{mode}", mode=mode, variant="", contracts=["GE-01"],
                status="verified", test="A#ok", interaction=False,
                media={os: {"image": {}} for os in self.roots},
            )

        errors = MODULE.check_evidence(
            [entry("dark"), entry("light")],
            {"GE-01"}, {"A#ok"}, True,
            {"welcome-dark", "welcome-light", "setup-dark", "setup-light"},
        )
        self.assertTrue(any("setup-dark: missing reviewed evidence" in error for error in errors))
        self.assertTrue(any("setup-light: missing reviewed evidence" in error for error in errors))

    def test_require_green_reports_every_pending_contract(self):
        check = subprocess.run([sys.executable, "-IB", str(SCRIPT), "--require-green", "--json"],
                               capture_output=True, text=True)
        report = json.loads(check.stdout)
        pending = report["status"]["Open"] + report["status"]["In progress"]
        self.assertEqual(pending, len(report["errors"]))
        self.assertEqual(int(bool(pending)), check.returncode)
        self.assertEqual(not pending, report["green"])

    def test_junit_summary_requires_all_methods_per_flow_before_counting_it(self):
        source = "| `adaptive-workspaces` | WS-05 | `ShellParityTest#tabOrderMatchesShellTabs "
        other = "ShellParityTest#searchBelongsToWorkspacesAndHiddenFeedFallsBack"
        markdown = self.matrix.replace(self.flow, source + other + "` |")
        xml = self.root / "TEST-methods.xml"
        first = '<testcase classname="dev.cmux.android.ShellParityTest" name="tabOrderMatchesShellTabs"/>'
        second = ('<testcase classname="dev.cmux.android.ShellParityTest" '
                  'name="searchBelongsToWorkspacesAndHiddenFeedFallsBack"/>')
        xml.write_text(f"<testsuite>{first}</testsuite>")
        result, errors = self.validate(markdown)
        self.assertEqual([], errors)
        junit = result["junit"]
        self.assertEqual([other], junit["unconfirmedTestsByFlow"]["adaptive-workspaces"])
        self.assertEqual(1, junit["passedMethods"])
        xml.write_text(f"<testsuite>{first}{second}</testsuite>")
        result, errors = self.validate(markdown)
        self.assertEqual([], errors)
        self.assertEqual(2, result["junit"]["passedMethods"])
        self.assertNotIn("adaptive-workspaces", result["junit"]["unconfirmedTestsByFlow"])
        self.assertGreater(result["junit"]["allLinkedTestsPassed"], junit["allLinkedTestsPassed"])

    def test_junit_excludes_skipped_failed_unrelated_and_inconsistent_results(self):
        (self.root / "TEST-a.xml").write_text("""<testsuite>
          <testcase classname="dev.cmux.android.A" name="passed"/>
          <testcase classname="dev.cmux.android.A" name="flaky"/>
          <testcase classname="dev.cmux.android.A" name="error"><error/></testcase>
          <testcase classname="dev.cmux.android.A" name="skipped"><skipped/></testcase>
          <testcase classname="dev.cmux.android.A" name="ignored" status="notrun"/>
          <testcase classname="other.app.A" name="external"/>
        </testsuite>""")
        (self.root / "TEST-b.xml").write_text("""<testsuite>
          <testcase classname="dev.cmux.android.A" name="flaky"><failure/></testcase>
        </testsuite>""")
        self.assertEqual({"A#passed"}, MODULE.passed_tests([self.root]))

    def test_static_images_and_shared_recording_ranges(self):
        rows = [dict(contracts=["SE-10"], status="verified", key=f"settings-help-{mode}",
                     mode=mode, test="A#ok", media={os: {"image": {}} for os in self.roots})
                for mode in ("dark", "light")]

        def errors():
            return MODULE.check_evidence(rows, {"SE-10"}, {"A#ok"}, False)

        self.assertEqual([], errors())
        rows[0]["interaction"] = True
        self.assertTrue(any("recordings" in error for error in errors()))
        rows[0]["recording"] = {"key": "tour-dark", "ios": [0, 2.5], "android": [0.5, 3]}
        for platform in self.roots:
            rows[0]["media"][platform]["video"] = {}
        self.assertEqual([], errors())
        del rows[1]["media"]["ios"]["image"]
        self.assertTrue(any("screenshots" in error for error in errors()))

    def test_review_needs_paired_media_passing_test_and_explicit_contract_in_both_modes(self):
        def entry(mode):
            return dict(contracts=["GE-01"], status="verified", key=f"welcome-{mode}",
                        mode=mode, test="A#ok", media={os: {"image": {}, "video": {}} for os in self.roots})

        def errors(light):
            return MODULE.check_evidence([entry("dark"), light], {"GE-01"}, {"A#ok"}, False)

        self.assertEqual([], errors(entry("light")))
        for changed in ({"contracts": ["GE-02"]}, {"contracts": ["NA-00"]}, {"test": ""},
                        {"test": "A#ok A#missing"}, {"status": "flagged"}, {"variant": "wide"}):
            with self.subTest(changed=changed):
                self.assertTrue(errors({**entry("light"), **changed}))
        light = entry("light")
        del light["media"]["ios"]["video"]
        self.assertTrue(any("recordings" in error for error in errors(light)))
        del light["media"]["android"]["video"]
        light["interaction"] = False
        self.assertTrue(any("recordings" in error for error in errors(light)))


if __name__ == "__main__":
    unittest.main()
