"""Keep Android CI linked to the shared Rust sources and exercise its APK checks."""

from __future__ import annotations

import shlex
import sys
import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "ci"))
import verify_android_debug as check  # noqa: E402


class AndroidBuildTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)

    def write_apk(self, *, omit=None, wrong=None):
        apk = self.directory / "app-debug.apk"
        with ZipFile(apk, "w") as archive:
            for name in ("AndroidManifest.xml", "classes.dex", "assets/ghostty-vt.wasm",
                         "assets/THIRD_PARTY_LICENSES.md"):
                if name != omit:
                    archive.writestr(name, b"fixture")
            for abi, machine in (("arm64-v8a", 183), ("x86_64", 62)):
                for name in ("libcmux_mobile_ffi.so", "libcmux_mobile_link_ffi.so", "libjnidispatch.so"):
                    path = f"lib/{abi}/{name}"
                    if path != omit:
                        tag = 0 if path == wrong else machine
                        archive.writestr(path, b"\x7fELF\x02\x01" + bytes(12) + tag.to_bytes(2, "little"))
        return apk

    def test_all_native_libraries_and_terminal_assets_are_required(self):
        check.verify_apk(self.write_apk())
        for path in ("lib/arm64-v8a/libcmux_mobile_ffi.so", "lib/x86_64/libcmux_mobile_link_ffi.so",
                     "lib/arm64-v8a/libjnidispatch.so", "assets/ghostty-vt.wasm", "assets/THIRD_PARTY_LICENSES.md"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "lacks"):
                check.verify_apk(self.write_apk(omit=path))
        with self.assertRaisesRegex(ValueError, "ABI"):
            check.verify_apk(self.write_apk(wrong="lib/x86_64/libcmux_mobile_ffi.so"))

    def test_instrumentation_apk_needs_executable_code(self):
        with self.assertRaisesRegex(ValueError, "classes.dex"):
            check.verify_apk(self.write_apk(omit="classes.dex"), instrumentation=True)

    def test_jvm_runs_must_have_executed_and_passed(self):
        with self.assertRaisesRegex(ValueError, "No JVM tests"):
            check.tested_cases(self.directory)
        report = self.directory / "TEST-Suite.xml"
        report.write_text("<testsuite><testcase><skipped/></testcase></testsuite>")
        with self.assertRaisesRegex(ValueError, "No JVM tests"):
            check.tested_cases(self.directory)
        report.write_text('<testsuite failures="1"><testcase><failure/></testcase></testsuite>')
        with self.assertRaisesRegex(ValueError, "Failed JVM tests"):
            check.tested_cases(self.directory)
        report.write_text("<testsuite><testcase/><testcase><skipped/></testcase></testsuite>")
        self.assertEqual(check.tested_cases(self.directory), 1)

    def test_workflow_builds_both_ffi_libraries_and_both_apks(self):
        path = ROOT / ".github/workflows/cmux-android-parity.yml"
        workflow = yaml.safe_load(path.read_text())
        steps = workflow["jobs"]["build"]["steps"]
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        run = "\n".join(step.get("run", "") for step in steps)
        self.assertNotIn("fetch-shared-ffi.sh", run)
        for action in (step["uses"] for step in steps if "uses" in step):
            if not action.startswith("./"):
                self.assertRegex(action, r"@[0-9a-f]{40}$")
        commands = shlex.split(run.replace("\\\n", " "))
        for command in ("cmux-next-android/scripts/build-shared-ffi.sh",
                        "cmux-next-android/scripts/build-link-ffi.sh",
                        "cmux-next-android/scripts/validate-parity-matrix.py",
                        ":app:verifySharedRustFfi", ":app:testDebugUnitTest", ":app:assembleDebug",
                        ":app:assembleDebugAndroidTest", "ci/verify_android_debug.py"):
            self.assertIn(command, commands)
        self.assertLess(run.index("build-link-ffi.sh"), run.index(":app:assembleDebug"))
        self.assertLess(run.index(":app:assembleDebugAndroidTest"), run.index("ci/verify_android_debug.py"))


if __name__ == "__main__":
    unittest.main()
