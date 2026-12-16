"""Keep Android CI linked to the shared Rust sources and exercise its APK checks."""

from __future__ import annotations

import os
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "ci"))
import android_route  # noqa: E402
import verify_android_debug as check  # noqa: E402


class MobileBindingsTests(unittest.TestCase):
    swift = """let bindings_contract_version = 30
        if (uniffi_cmux_mobile_link_ffi_checksum_func_connect() != 54962) {}"""
    kotlin = """val bindings_contract_version = 30
        if (lib.uniffi_cmux_mobile_link_ffi_checksum_func_connect() != 54962.toShort()) {}"""

    def test_same_unsigned_checksum(self):
        self.assertEqual(check.verify_link_contract(self.swift, self.kotlin), 1)

    def test_missing_extra_renamed_or_changed_api_fails(self):
        extra = "\n" + self.kotlin.splitlines()[-1].replace("connect", "subscribe")
        for bad in ("", self.kotlin.replace("30", "29"), self.kotlin.replace("54962", "54961"),
                    self.kotlin.replace("connect", "listen"), self.kotlin + extra,
                    self.kotlin + extra + extra):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                check.verify_link_contract(self.swift, bad)
            with self.assertRaises(ValueError):
                check.verify_link_contract(bad, self.swift)


class AndroidRouteTests(unittest.TestCase):
    def test_native_inputs_reach_the_build(self):
        for path in ("cmux-next-android/app/src/main/MainActivity.kt",
                     "cmux-next-android/app/src/androidTest/java/dev/cmux/android/Capture.kt",
                     "cmux-next-android/gradle/wrapper/gradle-wrapper.properties",
                     "cmux-next-android/scripts/build-link-ffi.sh", "cmux-next-ios/rust/Cargo.lock",
                     "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift",
                     "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileChief/Resources/Localizable.xcstrings",
                     "cmux-next-ios/Symbols/Symbols.xcassets/cmux.agent.codex.symbolset/cmux.agent.codex.svg",
                     "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileMarkdown/Resources/web/temml.min.js",
                     "cmux-tui/crates/cmux-mobile-ffi/src/lib.rs", "cmux-tui/crates/cmux-mobile-core/src/lib.rs",
                     "cmux-tui/crates/cmux-rd-core/src/lib.rs", "cmux-tui/crates/cmux-cloud-wire/Cargo.toml",
                     "schemas/deeplinks/fixtures.json", "web/public/ghostty-vt.wasm", "ci/android_route.py"):
            self.assertTrue(android_route.reaches_android([path]), path)
        self.assertTrue(android_route.reaches_android(None))
        self.assertTrue(android_route.reaches_android(["cmux-tui/crates/example/src/lib.rs"], ROOT / "absent"))
        for path in ("cmux-next-android/README.md", "docs/android-parity/ios-parity-matrix.md",
                     "cmux-tui/crates/cmux-tui/src/main.rs", "web/index.html"):
            self.assertFalse(android_route.reaches_android([path]), path)

    def test_router_reaches_native_job_without_starting_it_twice(self):
        router = yaml.safe_load((ROOT / ".github/workflows/pr-router.yml").read_text())["jobs"]
        route = router["route"]
        selector = next(step for step in route["steps"] if step.get("id") == "android")
        self.assertIn("ci/android_route.py", selector["run"])
        checkout = next(step["with"] for step in route["steps"] if "sparse-checkout" in step.get("with", {}))
        self.assertEqual(selector["working-directory"], checkout["path"])
        for path in ("ci/android_route.py", *android_route.WORKSPACES):
            self.assertIn(path, checkout["sparse-checkout"].splitlines())
        self.assertEqual(route["outputs"]["android"], "${{ steps.android.outputs.android }}")
        self.assertIn("|| needs.route.outputs.android == 'true'", router["pipeline"]["if"])
        self.assertEqual(router["pipeline"]["with"]["android"], "${{ needs.route.outputs.android == 'true' }}")
        self.assertNotIn("android", router["web-pipeline"]["with"])
        pipeline = yaml.safe_load((ROOT / router["pipeline"]["uses"]).read_text())
        native = pipeline["jobs"]["android"]
        self.assertEqual(native["uses"], "./.github/workflows/cmux-android-parity.yml")
        self.assertEqual(native["if"], "${{ inputs.android && !inputs.web_browser_only }}")
        self.assertEqual(native["permissions"], {"contents": "read"})
        self.assertNotIn("secrets", native)


    def test_pr_runs_the_full_ios_flow_checker(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/cmux-android-parity.yml").read_text())
        checks = [step.get("run", "") for step in workflow["jobs"]["build"]["steps"]]
        self.assertTrue(any("VERIFY_IOS_FLOWSUITE=1" in check and "verify-ios-static.sh" in check for check in checks))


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
        for status in ("notrun", "skipped", "ignored", "disabled"):
            report.write_text(f'<testsuite><testcase status="{status}"/></testsuite>')
            with self.assertRaisesRegex(ValueError, "No JVM tests"):
                check.tested_cases(self.directory)

    def test_signature_and_alignment_guard_rejects_bad_packages(self):
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-android-parity.yml").read_text())
        script = next(s["run"] for s in wf["jobs"]["build"]["steps"] if "zipalign" in s.get("run", ""))
        tools = self.directory / "build-tools/35.0.0"
        tools.mkdir(parents=True)
        for name, body in {
            "zipalign": '[[ "$*" == "-c -P 16 4 "* && "$5" != "$BAD_ALIGN" ]]',
            "apksigner": """
                [[ "$1" == verify && "$6" != "$BAD_APK" ]] || exit 1
                echo "Verified using v2 scheme (APK Signature Scheme v2): $SIGNATURE"
                digest=A
                if [[ "$6" == "$DIFFERENT_CERT" ]]; then digest=B; fi
                printf 'Signer #1 certificate SHA-256 digest: %s\n' "$(printf '%064d' 0 | tr 0 "$digest")"
            """,
        }.items():
            path = tools / name
            path.write_text("#!/bin/bash\n" + body)
            path.chmod(0o755)
        env = dict(os.environ, ANDROID_HOME=str(self.directory), SIGNATURE="true",
                   BAD_APK="", BAD_ALIGN="", DIFFERENT_CERT="")
        test_apk = "androidTest/debug/app-debug-androidTest.apk"
        for changes in ({}, {"BAD_ALIGN": "debug/app-debug.apk"}, {"BAD_APK": test_apk},
                        {"DIFFERENT_CERT": test_apk}, {"SIGNATURE": "false"}):
            with self.subTest(changes=changes):
                run = subprocess.run(["bash", "-c", script], cwd=self.directory, env={**env, **changes},
                                     capture_output=True, text=True)
                self.assertEqual(run.returncode == 0, not changes, run.stderr)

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
