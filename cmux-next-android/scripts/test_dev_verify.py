"""Device report protocol tests with synthetic bundles in disposable directories only."""
from __future__ import annotations

import hashlib
from pathlib import Path
import runpy
import stat
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import dev_verify as verify

passed_tests = runpy.run_path(str(HERE / "validate-parity-matrix.py"))["passed_tests"]
OWNER = "dev.cmux.android.FixtureTest"
PACKAGE = "dev.cmux.android.tfixture"
CANARY = "private_canary_138"


def bundle(method: str, code: int, n: int = 1) -> str:
    return (
        f"INSTRUMENTATION_STATUS: class={OWNER}\n"
        "INSTRUMENTATION_STATUS: id=AndroidJUnitRunner\n"
        f"INSTRUMENTATION_STATUS: numtests={n}\n"
        f"INSTRUMENTATION_STATUS: stream={CANARY}\n"
        f"INSTRUMENTATION_STATUS: test={method}\n"
        f"INSTRUMENTATION_STATUS_CODE: {code}\n"
    )


def case(method: str, code: int = 0, n: int = 1) -> str:
    return bundle(method, 1, n) + bundle(method, code, n)


def end(ran: int = 1, failed: int = 0) -> str:
    summary = (f"FAILURES!!!\nTests run: {ran},  Failures: {failed}" if failed else
               f"OK ({ran} test{'s' if ran != 1 else ''})")
    return f"INSTRUMENTATION_RESULT: stream=\nTime: 0.44\n{summary}\n\nINSTRUMENTATION_CODE: -1\n"


class DeviceReportTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        source = self.root / "app/src/androidTest/java/dev/cmux/android/FixtureTest.kt"
        source.parent.mkdir(parents=True)
        source.write_text(
            "class FixtureTest {\n    @Test fun first() {}\n    @Test\n    fun second() {}\n"
            "    @Test fun third() {}\n    fun helper() {}\n}\n")
        android = patch.object(verify, "ANDROID", self.root)
        android.start()
        self.addCleanup(android.stop)
        self.path = self.root / "reports/TEST-fixture.xml"
        self.device = Mock(emulator=True, serial=CANARY)
        self.device.check.return_value = {"kind": "emulator", "api": 35, "abi": "arm64-v8a", "model": CANARY}
        self.device.current_user.return_value = "0"

    def exercise(self, output: str, methods=("first",)):
        self.device.shell.return_value = output
        return verify.run_tests(self.device, PACKAGE, ["FixtureTest#" + m for m in methods],
                                junit=self.path, app_sha256="a" * 64, test_sha256="b" * 64)

    def assert_private(self):
        self.assertNotIn(CANARY, self.path.read_text())
        self.assertNotIn(PACKAGE, self.path.read_text())
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.assertFalse(list(self.path.parent.glob("tmp*")))

    def test_raw_bundles_create_private_method_level_report_and_receipt(self):
        result = self.exercise((case("first") + end()).replace("\n", "\r\n"))
        self.assertEqual(result["passed"], 1)
        self.assertEqual(result["junitSha256"], hashlib.sha256(self.path.read_bytes()).hexdigest())
        self.assertNotIn(CANARY, str(result))
        self.assert_private()
        self.assertEqual(passed_tests([self.path.parent]), {"FixtureTest#first"})
        root = ET.parse(self.path).getroot()
        self.assertEqual(root.get("tests"), "1")
        self.assertEqual(root.find("testcase").attrib, {"classname": OWNER, "name": "first"})
        self.assertEqual({item.get("name"): item.get("value") for item in root.iter("property")}, {
            "android.api": "35", "android.abi": "arm64-v8a", "app.sha256": "a" * 64, "test.sha256": "b" * 64,
        })
        self.assertIn(OWNER + "#first", self.device.shell.call_args.args)

    def test_whole_class_keeps_pass_ignored_and_assumption_separate(self):
        self.device.shell.return_value = case("second", -4, 3) + case("first", 0, 3) + bundle("third", -3, 3) + end(2)
        result = verify.run_tests(self.device, PACKAGE, ["FixtureTest"], junit=self.path)
        self.assertEqual((result["passed"], result["skipped"]), (1, 2))
        suite = ET.parse(self.path).getroot()
        self.assertEqual(suite.get("skipped"), "2")
        self.assertEqual([s.get("message") for s in suite.iter("skipped")], ["assumption", "ignored"])
        self.assertEqual(passed_tests([self.path.parent]), {"FixtureTest#first"})

    def test_completed_failures_are_written_before_throwing_without_exception_text(self):
        output = (case("first", n=3) + case("second", -2, 3) + case("third", -1, 3) +
                  "1) " + CANARY + "(" + OWNER + ")\njava.lang.Exception: " + CANARY + "\n" + end(3, 2))
        with self.assertRaises(verify.Problem) as caught:
            self.exercise(output, ("first", "second", "third"))
        self.assertIn("FixtureTest#second", str(caught.exception))
        self.assertNotIn(CANARY, str(caught.exception))
        self.assert_private()
        suite = ET.parse(self.path).getroot()
        self.assertEqual((suite.get("errors"), suite.get("failures")), ("1", "1"))
        self.assertIsNotNone(suite.find("testcase[@name='second']/failure"))
        self.assertIsNotNone(suite.find("testcase[@name='third']/error"))
        self.assertEqual(passed_tests([self.path.parent]), {"FixtureTest#first"})

    def test_missing_or_interrupted_methods_invalidate_earlier_passes(self):
        for index, output in enumerate((case("first", n=2) + end(), case("first", n=2) + bundle("second", 1, 2),
                                        case("first", n=2) + case("second", n=2) + end(2).replace("-1", "0"))):
            self.path = self.path.with_name(f"TEST-incomplete-{index}.xml")
            with self.subTest(output=index), self.assertRaises(verify.Problem):
                self.exercise(output, ("first", "second"))
            self.assertEqual(len(ET.parse(self.path).findall("testcase/error")), 2)
            self.assertEqual(passed_tests([self.path.parent]), set())

    def test_malformed_contradictory_or_out_of_selection_never_count_as_passed(self):
        complete = case("first") + end()
        bad = (case("first") + complete, bundle("first", 0) + end(), case("second") + end(),
               case(CANARY) + end(), complete.replace(OWNER, CANARY), case("first", n=2) + end(),
               bundle("first", 1) + bundle("second", 0) + end(), complete + end(),
               complete.replace("OK (1 test)", "OK (2 tests)"), complete.replace("test=first", "test=first\n"
                                "INSTRUMENTATION_STATUS: test=first"), complete + "INSTRUMENTATION_ABORTED",
               complete.replace("Time: ", "INSTRUMENTATION_RESULT: shortMsg="), complete.replace(": 0\n", ": 2\n"))
        for index, output in enumerate(bad):
            self.path = self.path.with_name(f"TEST-malformed-{index}.xml")
            with self.subTest(output=index), self.assertRaises(verify.Problem) as caught:
                self.exercise(output)
            self.assertNotIn(CANARY, str(caught.exception))
            self.assert_private()
            self.assertEqual(ET.parse(self.path).getroot().get("errors"), "1")
        self.assertEqual(passed_tests([self.path.parent]), set())

    def test_lost_transport_writes_an_incomplete_error_without_device_diagnostic(self):
        self.device.shell.side_effect = verify.Problem(CANARY)
        with self.assertRaises(verify.Problem) as caught:
            self.exercise("")
        self.assertNotIn(CANARY, str(caught.exception))
        self.assertEqual(ET.parse(self.path).find("testcase/error").get("message"), "incomplete")
        self.assert_private()

    def test_existing_report_bad_destination_or_usb_fail_before_instrumentation(self):
        self.path.parent.mkdir()
        self.path.write_text("prior")
        symlink = self.path.with_name("TEST-symlink.xml")
        symlink.symlink_to(self.path)
        for path in (self.path, symlink, self.path.with_name("result.xml")):
            with self.assertRaises(verify.Problem):
                verify.run_tests(self.device, PACKAGE, [], junit=path)
        self.assertEqual(self.path.read_text(), "prior")
        self.device.emulator = False
        with self.assertRaises(verify.Problem):
            verify.run_tests(self.device, PACKAGE, [], junit=self.path.with_name("TEST-usb.xml"))
        self.device.shell.assert_not_called()

    def test_invalid_credential_shaped_metadata_and_non_tests_are_refused(self):
        with self.assertRaises(verify.Problem) as caught:
            verify.run_tests(self.device, PACKAGE, [], junit=self.path, app_sha256=CANARY)
        self.assertNotIn(CANARY, str(caught.exception))
        with self.assertRaises(verify.Problem):
            self.exercise("", ("helper",))
        self.device.shell.assert_not_called()
        self.assertFalse(self.path.exists())

    def test_atomic_link_does_not_replace_a_report_created_while_running(self):
        def concurrent_writer(*_args, **_kwargs):
            self.path.parent.mkdir()
            self.path.write_text("prior")
            return case("first") + end()

        self.device.shell.side_effect = concurrent_writer
        with self.assertRaises(verify.Problem):
            self.exercise("")
        self.assertEqual(self.path.read_text(), "prior")
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])


if __name__ == "__main__":
    unittest.main()
