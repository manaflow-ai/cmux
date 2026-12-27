"""Keep Android CI linked to the shared Rust sources and exercise its APK checks."""

from __future__ import annotations

import os
import shlex
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import Mock, patch
import xml.etree.ElementTree as ET
from pathlib import Path
from zipfile import ZipFile

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "ci"))
import android_route  # noqa: E402
import android_emulator as emulator  # noqa: E402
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
                     "cmux-next-ios/Symbols/Symbols.xcassets/cmux.workspaces.panes.fill.symbolset/cmux.workspaces.panes.fill.svg",
                     "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileMarkdown/Resources/web/temml.min.js",
                     "cmux-tui/crates/cmux-mobile-ffi/src/lib.rs", "cmux-tui/crates/cmux-mobile-core/src/lib.rs",
                     "cmux-tui/crates/cmux-rd-core/src/lib.rs", "cmux-tui/crates/cmux-cloud-wire/Cargo.toml",
                     "schemas/deeplinks/fixtures.json", "web/public/ghostty-vt.wasm", "ci/android_route.py",
                     "ci/android_emulator.py", "ci/verify_android_debug.py",
                     "cmux-next-android/app/src/release/java/dev/cmux/android/DeveloperReviewCommands.kt"):
            self.assertTrue(android_route.reaches_android([path]), path)
        self.assertTrue(android_route.reaches_android(None))
        self.assertTrue(android_route.reaches_android(["cmux-tui/crates/example/src/lib.rs"], ROOT / "absent"))
        for path in ("cmux-next-android/README.md", "docs/android-parity/ios-parity-matrix.md",
                     "cmux-tui/crates/cmux-tui/src/main.rs", "web/index.html"):
            self.assertFalse(android_route.reaches_android([path]), path)

    def test_android_joins_routed_jobs_once_and_preserves_other_jobs(self):
        include = android_route.include_route
        self.assertEqual(include("[]", "pr-pipeline.yml"), '["pr-pipeline.yml"]')
        self.assertEqual(include("[]", "android"), '["android"]')
        self.assertEqual(include('["linux","web-browser"]', "android"), '["linux","web-browser","android"]')
        self.assertEqual(include('["linux","android"]', "android"), '["linux","android"]')
        for bad in ("", "null", "{}", "[0]"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                include(bad, "android")

    def test_router_reaches_native_job_without_starting_it_twice(self):
        router = yaml.safe_load((ROOT / ".github/workflows/pr-router.yml").read_text())["jobs"]
        route = router["route"]
        selector = next(step for step in route["steps"] if step.get("id") == "android")
        self.assertIn("ci/android_route.py", selector["run"])
        checkout = next(step["with"] for step in route["steps"] if "sparse-checkout" in step.get("with", {}))
        self.assertEqual(selector["working-directory"], checkout["path"])
        for path in ("ci/android_route.py", *android_route.WORKSPACES):
            self.assertIn(path, checkout["sparse-checkout"].splitlines())
        steps = [step.get("id") for step in route["steps"]]
        self.assertLess(steps.index("route"), steps.index("android"))
        self.assertEqual(selector["env"], {"ROUTED_WORKFLOWS": "${{ steps.route.outputs.start }}",
                                           "ROUTED_JOBS": "${{ steps.route.outputs.table }}"})
        self.assertEqual(route["outputs"]["start"], "${{ steps.android.outputs.start || steps.route.outputs.start }}")
        self.assertEqual(route["outputs"]["pipeline_jobs"], "${{ steps.android.outputs.jobs || steps.route.outputs.table }}")
        self.assertIn("&& contains(fromJSON(needs.route.outputs.start || '[]'), 'pr-pipeline.yml')", router["pipeline"]["if"])
        self.assertEqual(router["pipeline"]["with"]["jobs"], "${{ needs.route.outputs.pipeline_jobs || '' }}")
        self.assertTrue(router["web-pipeline"]["with"]["web_browser_only"])
        pipeline = yaml.safe_load((ROOT / router["pipeline"]["uses"]).read_text())
        native = pipeline["jobs"]["android"]
        self.assertEqual(native["uses"], "./.github/workflows/cmux-android-parity.yml")
        self.assertEqual(native["if"], "${{ !inputs.web_browser_only && contains(fromJSON(inputs.jobs || '[]'), 'android') }}")
        self.assertEqual(native["permissions"], {"contents": "read"})
        self.assertNotIn("secrets", native)


    def test_pr_runs_the_full_ios_flow_checker(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/cmux-android-parity.yml").read_text())
        checks = [step.get("run", "") for step in workflow["jobs"]["build"]["steps"]]
        self.assertTrue(any("VERIFY_IOS_FLOWSUITE=1" in check and "verify-ios-static.sh" in check for check in checks))

    def test_inventory_lane_covers_offline_tools_and_importer(self):
        lane = tomllib.loads((ROOT / "ci/steps.d/android-parity.toml").read_text())["step"]["android-parity"]
        self.assertIn("cmux-next-android/scripts/**", lane["inputs"])
        self.assertIn("cmux-next-android/app/src/debug/**", lane["inputs"])
        self.assertIn("cmux-next-android/app/src/release/**", lane["inputs"])
        self.assertIn("python3 -IB -m unittest discover -s cmux-next-android/scripts -p 'test_*.py'", lane["run"])
        self.assertIn("cmux-next-android/scripts/resources/test_import_ios_strings.py", lane["run"])
        self.assertIn("cmux-next-android/scripts/validate-parity-matrix.py", lane["run"])


class DeveloperIsolationTests(unittest.TestCase):
    launcher = """<intent-filter>
        <action android:name="android.intent.action.MAIN"/>
        <category android:name="android.intent.category.LAUNCHER"/>
    </intent-filter>"""
    alias = """<activity-alias android:name="dev.cmux.android.LauncherAutomatic"
        android:targetActivity="dev.cmux.android.MainActivity" android:enabled="true" android:exported="true">
        """ + launcher + "</activity-alias>"
    release = """<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="dev.cmux.android">
        <application android:allowBackup="false" android:usesCleartextTraffic="false"
                     android:networkSecurityConfig="@ref/0x123456">
        <activity android:name="dev.cmux.android.MainActivity" android:exported="true"/>
        <receiver android:name="androidx.profileinstaller.ProfileInstallReceiver"
                  android:permission="android.permission.DUMP" android:exported="true"/>
        """ + alias + "</application></manifest>"

    def test_app_receivers_live_only_in_guarded_debug_source(self):
        app = ROOT / "cmux-next-android/app/src"
        for feature in ("Switch", "Review"):
            file = f"java/dev/cmux/android/Developer{feature}Commands.kt"
            self.assertFalse((app / "main" / file).exists())
            source = (app / "debug" / file).read_text()
            for guard in ("Manifest.permission.DUMP", "isOrderedBroadcast", "isDeviceLocked",
                          "Lifecycle.State.RESUMED", ".DEBUG_" + feature.upper()):
                self.assertIn(guard, source)
            stub = (app / "release" / file).read_text()
            self.assertNotIn("registerReceiver", stub)
            self.assertNotIn("BroadcastReceiver", stub)
            self.assertRegex(stub, r"\)\s*=\s*Unit\s*$")

    def test_every_icon_maps_to_the_cmux_activity(self):
        manifest = ROOT / "cmux-next-android/app/src/main/AndroidManifest.xml"
        root = ET.parse(manifest).getroot()
        aliases = root.findall("application/activity-alias")
        names = {node.get(check.ANDROID + "name") for node in aliases}
        self.assertEqual(names, check.LAUNCHERS - {check.PACKAGE + ".MainActivity"})
        self.assertEqual(len(aliases), len(names))
        for node in aliases:
            self.assertIn(node.get(check.ANDROID + "targetActivity"), (".MainActivity", check.PACKAGE + ".MainActivity"))
            self.assertEqual(node.get(check.ANDROID + "enabled"), "true" if
                             node.get(check.ANDROID + "name").endswith(".LauncherAutomatic") else "false")

    def test_packaged_manifest_security_and_all_alias_targets(self):
        more = self.alias.replace("LauncherAutomatic", "LauncherLight").replace('enabled="true"', 'enabled="false"')
        check.verify_manifest(self.release.replace(self.alias, self.alias + more), release=True)
        debug = self.release.replace("<application ", '<application android:debuggable="true" ')
        check.verify_manifest(debug.replace('package="dev.cmux.android"', 'package="dev.cmux.android.tdemo_1"'),
                              release=False)
        for bad in (debug, self.release.replace("allowBackup=\"false\"", "allowBackup=\"true\""),
                    self.release.replace("usesCleartextTraffic", "other"),
                    self.release.replace("android.permission.DUMP", ""),
                    self.release.replace("androidx.profileinstaller.", "dev.cmux.android."),
                    self.release.replace("android.intent.action.MAIN", "dev.cmux.android.DEBUG_REVIEW"),
                    self.release.replace(self.alias, self.alias * 2),
                    self.release.replace(self.alias, ""),
                    self.release.replace(self.alias, self.alias + more.replace("LauncherLight", "Unexpected")),
                    self.release.replace(self.alias, self.alias + more.replace("MainActivity", "OtherActivity"))):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                check.verify_manifest(bad, release=True)

    def test_dex_secondary_classes_and_demo_assets_do_not_escape(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "app.apk"

            def apk(extra=b"", demo=False):
                with ZipFile(path, "w") as archive:
                    archive.writestr("classes.dex", b"release")
                    archive.writestr("classes12.dex", extra)
                    if demo:
                        for asset in check.DEMO_ASSETS:
                            archive.writestr(asset, b"fixture")
                return path

            check.verify_variant(apk(), release=True)
            check.verify_variant(apk(b"\x00".join(check.DEBUG_COMMANDS), demo=True), release=False)
            for marker in (*check.DEBUG_COMMANDS, b"dev:android-parity", b"cmux-mobile-api-dev."):
                with self.subTest(marker=marker), self.assertRaises(ValueError):
                    check.verify_variant(apk(marker), release=True)
            with self.assertRaises(ValueError):
                check.verify_variant(apk(demo=True), release=True)
            with self.assertRaises(ValueError):
                check.verify_variant(apk(demo=True), release=False)

    def test_release_build_config_has_no_tag_or_debug_credential_override(self):
        config = 'DEBUG = false; BUILD_TYPE = "release"; IDENTITY_PUBLIC_KEY = ""; CMUX_BUILD_SPACE = null;'
        check.verify_release_config(config)
        for key in ("DEBUG", "BUILD_TYPE", "IDENTITY_PUBLIC_KEY", "CMUX_BUILD_SPACE"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                check.verify_release_config(config.replace(key + " =", key + " = override;"))


class EmulatorGateTests(unittest.TestCase):
    def test_unavailable_acceleration_or_image_reports_a_skip_without_an_adb_query(self):
        with patch.object(emulator.platform, "system", return_value="Linux"), \
                patch.object(emulator.os, "access", side_effect=[False, True, False, True, True]), \
                patch.object(emulator.dev_device, "targets", side_effect=AssertionError("unexpected adb")):
            self.assertIn("KVM", emulator.unavailable(ROOT))
            self.assertIn("emulator", emulator.unavailable(ROOT))
            self.assertIn("system image", emulator.unavailable(ROOT))

    def test_random_avd_identity_is_required_before_installation(self):
        serial = "emulator-5558"
        device = Mock(emulator=True, serial=serial)
        device.check.return_value = {"api": 35, "abi": "x86_64"}
        record = {"certificate": "a" * 64, "sha256": "b" * 64}
        args = (Path("/unused/adb"), serial, "cmux-ci-abc", ROOT, ROOT, {"HOME": "/private-avd"})
        with patch.object(emulator.dev_device, "targets", return_value=[device]), \
                patch.object(emulator.dev_emulator, "run", return_value=["other", "OK"]) as name, \
                patch.object(emulator.dev_build, "inspect_apk", return_value=record) as inspect, \
                patch.object(emulator.dev_verify, "run_layout_tests", return_value={"passed": 4}) as run:
            with self.assertRaisesRegex(emulator.dev_device.Problem, "AVD"):
                emulator.exercise(*args)
            device.install.assert_not_called()
            name.return_value = ["cmux-ci-abc", "OK"]
            inspect.side_effect = [record, dict(record, certificate="different")]
            with self.assertRaisesRegex(emulator.dev_device.Problem, "certificate"):
                emulator.exercise(*args)
            device.install.assert_not_called()
            inspect.side_effect = None
            self.assertEqual(emulator.exercise(*args)["passed"], 4)
            run.assert_called_once_with(device, check.PACKAGE,
                                        results_dir=ROOT.parent / "androidTest-results" / "cmux-ci-abc",
                                        app_sha256=record["sha256"], test_sha256=record["sha256"])
            self.assertEqual(device.install.call_count, 2)
            self.assertTrue(device.install.call_args.kwargs["test"])

    def test_boot_failure_and_suite_failure_stop_only_the_owned_launcher(self):
        for ready in (False, True):
            with self.subTest(ready=ready), tempfile.TemporaryDirectory() as folder, \
                    patch.object(emulator.subprocess, "Popen") as popen, \
                    patch.object(emulator.selectors, "DefaultSelector") as selector, \
                    patch.object(emulator.secrets, "token_hex", return_value="abc"), \
                    patch.object(emulator, "exercise", side_effect=emulator.dev_device.Problem("test failed")) as run:
                process = popen.return_value
                selector.return_value.__enter__.return_value.select.return_value = ready
                process.stdout.readline.return_value = "Ready: cmux-ci-abc. Use --serial emulator-5554"
                with self.assertRaises(emulator.dev_device.Problem):
                    emulator.run(ROOT, ROOT, Path(folder))
                process.terminate.assert_called_once_with()
                process.wait.assert_called_once_with(timeout=30)
                self.assertEqual(run.call_count, int(ready))
                env = popen.call_args.kwargs["env"]
                self.assertEqual(env["HOME"], folder)
                self.assertTrue(Path(env["ANDROID_AVD_HOME"]).is_relative_to(folder))
                if ready:
                    self.assertEqual(run.call_args.args[-1], env)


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

    def test_tour_requires_android_captures_in_both_themes(self):
        android = ROOT / "cmux-next-android/app/src/main/res/drawable-nodpi"
        ios = ROOT / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/Resources/Assets.xcassets"
        ios_images = {p.read_bytes() for p in ios.glob("OnboardingTour*.imageset/*.jpg")}
        ios_images.add((ios / "OnboardingPushes.imageset/pushes.png").read_bytes())
        shots = {p.name: p.read_bytes() for p in android.glob("onboarding_*.jpg")}
        self.assertEqual(10, len(set(shots.values())))
        self.assertTrue(ios_images.isdisjoint(shots.values()))
        apk = self.directory / "tour.apk"

        def package(images):
            with ZipFile(apk, "w") as archive:
                for name, data in images.items():
                    archive.writestr("res/drawable-nodpi-v4/" + name, data)

        package(shots)
        check.verify_tour_images(apk)
        package({**shots, "onboarding_agent_dark.jpg": next(iter(ios_images))})
        with self.assertRaisesRegex(ValueError, "differs from the Android capture"):
            check.verify_tour_images(apk)
        del shots["onboarding_pushes_dark.jpg"]
        package(shots)
        with self.assertRaisesRegex(ValueError, "Missing"):
            check.verify_tour_images(apk)

    def test_release_tour_checks_the_image_bound_to_each_drawable_after_path_shortening(self):
        android = ROOT / "cmux-next-android/app/src/main/res/drawable-nodpi"
        apk = self.directory / "app-release-unsigned.apk"
        table = ""
        with ZipFile(apk, "w") as archive:
            for index, source in enumerate(sorted(android.glob("onboarding_*.jpg"))):
                path = f"res/{index}N.jpg"
                archive.write(source, path)
                table += (f"    resource 0x7f0600{index:02x} drawable/{source.stem}\n"
                          f"      (nodpi) (file) {path}\n")
        with patch.dict(os.environ, ANDROID_HOME=str(self.directory)), patch.object(subprocess, "run") as run:
            run.return_value.stdout = table
            check.verify_tour_images(apk, release=True)
            run.return_value.stdout = table.replace("(nodpi)", "(nodpi-v4)")
            check.verify_tour_images(apk, release=True)
            # Both captures are still present, but light and dark point to each other's files.
            run.return_value.stdout = (table.replace("0N.jpg", "X.jpg").replace("1N.jpg", "0N.jpg")
                                       .replace("X.jpg", "1N.jpg"))
            with self.assertRaisesRegex(ValueError, "differs from the Android capture"):
                check.verify_tour_images(apk, release=True)
            run.return_value.stdout = table + "      (night-nodpi) (file) res/extra.jpg\n"
            with self.assertRaisesRegex(ValueError, "Unexpected Android screenshot configurations"):
                check.verify_tour_images(apk, release=True)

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
                        ":app:assembleDebugAndroidTest", ":app:assembleRelease", "ci/verify_android_debug.py",
                        "--require-release", "ci/android_emulator.py"):
            self.assertIn(command, commands)
        self.assertLess(run.index("build-link-ffi.sh"), run.index(":app:assembleDebug"))
        self.assertLess(run.index(":app:assembleDebugAndroidTest"), run.index("ci/verify_android_debug.py"))
        self.assertLess(run.index(":app:assembleRelease"), run.index("ci/verify_android_debug.py"))
        self.assertLess(run.index("ci/verify_android_debug.py"), run.index("ci/android_emulator.py"))
        self.assertNotIn("connectedDebugAndroidTest", run)
        self.assertNotIn("sudo ", run)


if __name__ == "__main__":
    unittest.main()
