"""Offline tests of the user-facing review and build workflow, without a real SDK or devices."""
import argparse
import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch, Mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import android_dev as cli
import dev_build as build
import dev_verify as verify
from dev_device import Problem
from dev_target import package_for, NAMESPACE


class CommandTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.device = Mock()
        self.device.label = "usb-redacted"
        self.device.install.return_value = {"model": "Test", "installed": True}
        self.device.check.return_value = {"model": "Test"}
        self.device.current_user.return_value = "0"
        self.device.installed_digest.return_value = "a" * 64
        self.record = {"tag": "daily", "app": {"sha256": "a" * 64, "path": str(self.base / "app.apk")},
                       "test": {"sha256": "b" * 64, "path": str(self.base / "test.apk")}}
        for target, returned in (("targets", []), ("select", [self.device]), ("build.assemble", self.record),
                                 ("build.previous", self.record)):
            mock = patch.object(build if target.startswith("build") else cli, target.split(".")[-1], return_value=returned)
            setattr(self, target.split(".")[-1], mock.start())
            self.addCleanup(mock.stop)

    def run_cli(self, *args):
        with contextlib.redirect_stderr(io.StringIO()):
            return cli.execute(cli.parse(list(args)), "adb")

    def test_package_names_roundtrip_and_reject_ambiguous_aliases(self):
        self.assertEqual(package_for(None), NAMESPACE)
        self.assertEqual(package_for("2-fast-v1"), NAMESPACE + ".t2_fast_v1")
        self.assertEqual(package_for("a" * 64), NAMESPACE + ".t" + "a" * 64)
        for name in ("a" * 65, "android-parity", "dev", "default", "demo", "prod", "", "a--a", "a_b", "A",
                     "-foo", "foo-", "a\n", "foo bar", "1;true", "../escape"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                package_for(name)

    def test_review_installs_only_pinned_phone_no_launch_or_login(self):
        receipt = self.base / "review.json"
        self.run_cli("review", "--tag", "daily", "--receipt", str(receipt))
        self.select.assert_called_once_with([], usb=True, serial=None, all_usb=False)
        self.assemble.assert_called_once_with("daily", tests=False, unit=True)
        self.device.install.assert_called_once_with(package_for("daily"), self.base / "app.apk", "a" * 64)
        self.device.launch.assert_not_called()
        status = json.loads(receipt.read_text())
        self.assertNotIn("usb-redacted", receipt.read_text())
        self.assertNotIn("session", status["targets"][0])

    def test_build_only_does_not_probe_or_deploy(self):
        self.run_cli("build", "--tag", "daily")
        self.targets.assert_not_called()
        self.device.install.assert_not_called()

    def test_multiple_explicit_phone_reviews_build_once_and_pin_all_before_launch(self):
        second = Mock()
        second.label = "usb-2222222222"
        second.current_user.return_value = "0"
        second.install.return_value = {"model": "Test B", "installed": True}
        self.device.label = "usb-1111111111"
        self.select.side_effect = [[self.device], [second]]
        with patch("dev_session.session", return_value={"status": "signed-in"}) as review:
            receipt = self.run_cli("review", "--tag", "daily", "--phones", self.device.label, second.label,
                                   "--manual-pairing")
        self.assertEqual([t["model"] for t in receipt["targets"]], ["Test", "Test B"])
        self.assertEqual([item.args[0] for item in review.call_args_list], [self.device, second])
        self.assertTrue(all(item.kwargs["login"] and item.kwargs["relaunch"] for item in review.call_args_list))
        self.targets.assert_called_once()
        self.assemble.assert_called_once()
        self.assertNotIn("usb-", json.dumps(receipt))

    def test_phone_list_rejects_invalid_duplicate_changed_and_secondary_owners(self):
        label = "usb-1111111111"
        for selectors in ([label, label], ["emulator-5562"], ["unknown"], [label, "--serial", label], [label]):
            with self.assertRaises(Problem):
                self.run_cli("review", "--phones", *selectors, "--tag", "daily", "--sign-in")
        self.device.label = label
        self.device.current_user.return_value = "1"
        with self.assertRaises(Problem):
            self.run_cli("review", "--phones", label, "--tag", "daily")
        self.assemble.assert_not_called()
        self.device.install.assert_not_called()

    def test_only_explicit_isolated_sign_out_can_clear_login(self):
        for flags in (["--clear-auth"], ["--tag", "daily", "--clear-auth", "--all-usb"],
                      ["--tag", "daily", "--clear-auth", "--pair", "--mac-app", "/tmp/daily.app"],
                      ["--tag", "daily", "--restart-mac"]):
            with self.assertRaises(Problem):
                self.run_cli("review", *flags)
        self.assemble.assert_not_called()
        with patch("dev_session.session", return_value={"status": "signed-out"}) as review:
            self.run_cli("review", "--tag", "daily", "--no-auth")
            review.assert_not_called()
            self.run_cli("review", "--tag", "daily", "--clear-auth")
            self.assertTrue(review.call_args.kwargs["clear_auth"])
            self.assertFalse(review.call_args.kwargs["login"])

    def test_run_and_test_apk_are_emulator_only(self):
        self.run_cli("build", "--run", "--tag", "daily", "--with-tests", "--scene", "workspaces",
                     "--appearance", "dark", "--serial", "emulator-5562")
        self.select.assert_called_once_with([], usb=False, serial="emulator-5562", all_usb=None)
        self.assertEqual(self.device.install.call_count, 2)
        self.device.launch.assert_called_once_with(package_for("daily"), "workspaces", "dark")

    def test_review_fails_closed_before_build_or_install(self):
        for args in (("review", "--with-tests"), ("review", "--scene", "welcome"),
                     ("review", "--all-usb", "--launch"), ("review", "--all-usb", "--serial", "usb-test"),
                     ("build", "--device", "--run"), ("review", "--sign-in"),
                     ("review", "--tag", "daily", "--all-usb", "--sign-in"),
                     ("review", "--tag", "daily", "--pair"), ("review", "--mac-app", "other.app"),
                     ("review", "--tag", "daily", "--emulator", "--sign-in", "--scene", "welcome"),
                     ("run", "--scene", "invalid"), ("run", "--appearance", "dark"),
                     ("review", "--tag", "daily", "--shot", str(self.base / "no.png"))):
            with self.subTest(args=args), self.assertRaises(Problem):
                self.run_cli(*args)
        self.assemble.assert_not_called()
        self.device.install.assert_not_called()
        self.device.launch.assert_not_called()

    def test_bad_flag_is_not_printed(self):
        error = io.StringIO()
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(error):
            cli.parse(["review", "--unexpected-account-data"])
        self.assertNotIn("unexpected-account-data", error.getvalue())

    def test_isolated_review_modes_stop_before_device_mutation(self):
        for flags in (("--relay-check",), ("--approve-first",), ("--require-relay",),
                      ("--forbid-tailnet",), ("--backend", "https://invalid.example"),
                      ("--start-stack", "--backend", "dev"), ("--all-usb", "--backend", "dev"),
                      ("--all-usb", "--relaunch"), ("--manual-pairing", "--pair", "--mac-app", "/tmp/t.app")):
            with self.subTest(flags=flags), self.assertRaises(Problem):
                self.run_cli("review", "--tag", "daily", *flags)
        self.assemble.assert_not_called()
        self.device.install.assert_not_called()
        self.device.launch.assert_not_called()

    def test_review_uses_public_stack_and_checks_matching_private_origin(self):
        with patch.object(cli.dev_backend, "resolve", side_effect=["public", "private"]) as resolve, \
                patch.object(cli.dev_backend, "configure") as configure, \
                patch("dev_session.session", return_value={"status": "linked"}) as entry:
            receipt = self.run_cli("review", "--reuse", "--tag", "daily", "--backend", "tag-stack-public",
                                   "--start-stack", "--pair", "--mac-app", "/tmp/t.app", "--relay-check")
        self.assertEqual(resolve.call_args_list[0].kwargs, {"start": True})
        self.assertEqual(resolve.call_args_list[1].args, ("tag-stack", "daily"))
        configure.assert_called_once_with(self.device, "daily", "public")
        self.device.launch.assert_called_once_with(package_for("daily"), None, None)
        self.assertTrue(receipt["targets"][0]["backendVerified"])
        self.assertTrue(entry.call_args.kwargs["relay_check"])
        self.assertEqual(entry.call_args.kwargs["mac_backend"], "private")
        self.assertFalse(entry.call_args.kwargs["login"])

    def test_session_checks_origin_without_writing_it(self):
        with patch.object(cli.dev_backend, "configure") as configure, \
                patch("dev_session.session", return_value={"status": "signed-in"}) as entry:
            self.run_cli("session", "--tag", "daily", "--manual-pairing", "--backend", "dev")
        configure.assert_not_called()
        self.device.launch.assert_not_called()
        opts = entry.call_args.kwargs
        self.assertTrue(opts["login"] and opts["relaunch"])
        self.assertFalse(opts["pair"])
        self.assertEqual(opts["backend"], cli.dev_backend.allowed("dev"))

    def test_approval_first_requires_a_prompt_without_implicitly_fetching_credentials(self):
        with patch("dev_session.session", return_value={"status": "linked"}) as entry:
            self.run_cli("session", "--tag", "daily", "--approve-first", "--mac-app", "/tmp/t.app")
        opts = entry.call_args.kwargs
        self.assertTrue(opts["approve_first"] and opts["pair"])
        self.assertFalse(opts["login"])

    def test_mismatched_package_cannot_receive_a_session(self):
        self.device.installed_digest.return_value = "b" * 64
        with self.assertRaises(Problem):
            self.run_cli("session", "--device", "--tag", "daily", "--sign-in")
        self.device.launch.assert_not_called()

    def test_mismatched_test_package_prevents_runner(self):
        with self.assertRaises(Problem):
            self.run_cli("test", "--tag", "daily", "--class", "BuildIdentityDeviceTest")
        self.device.shell.assert_not_called()

    def test_layout_mode_requires_exclusive_new_results_directory(self):
        folder = self.base / "junit"
        valid = ("--layouts", "--results-dir", str(folder))
        for opts in (("--layouts",), ("--results-dir", str(folder)), (*valid, "--junit", "TEST-suite.xml"),
                     (*valid, "--class", "BuildIdentityDeviceTest"), ("--layouts", "--results-dir", str(self.base))):
            with self.subTest(opts=opts), self.assertRaises(Problem):
                self.run_cli("test", *opts)
        self.targets.assert_not_called()
        self.assertFalse(folder.exists())

    def test_layout_mode_and_ordinary_mode_bind_installed_apks_independently(self):
        folder = self.base / "junit"
        path = self.base / "TEST-suite.xml"
        hashes = {"app_sha256": "a" * 64, "test_sha256": "b" * 64}
        self.device.installed_digest.side_effect = ["a" * 64, "b" * 64] * 2 + ["a" * 64, "c" * 64]
        with patch.object(cli, "run_layout_tests") as layouts, patch.object(cli, "run_tests") as ordinary:
            self.run_cli("test", "--tag", "daily", "--layouts", "--results-dir", str(folder))
            self.run_cli("test", "--tag", "daily", "--junit", str(path), "--class", "BuildIdentityDeviceTest")
            with self.assertRaises(Problem):
                self.run_cli("test", "--tag", "daily", "--layouts", "--results-dir", str(folder))
            layouts.assert_called_once_with(self.device, package_for("daily"), results_dir=folder, **hashes)
            ordinary.assert_called_once_with(self.device, package_for("daily"), ["BuildIdentityDeviceTest"],
                                             junit=path, **hashes)

    def test_failed_build_never_falls_back_to_an_archived_apk(self):
        self.assemble.side_effect = Problem("Build failed")
        with self.assertRaises(Problem):
            self.run_cli("review", "--tag", "daily")
        self.previous.assert_not_called()
        self.device.install.assert_not_called()

    def test_verify_compares_archived_and_installed_bytes(self):
        result = self.run_cli("verify", "--device", "--tag", "daily")
        self.assertTrue(result["targets"][0]["matchesBuild"])
        self.device.installed_digest.return_value = "0" * 64
        with self.assertRaises(Problem):
            self.run_cli("verify", "--device", "--tag", "daily")


class ArtifactTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.base = Path(directory.name)
        self.apk = self.base / "debug.apk"
        self.apk.write_bytes(b"example")
        self.signer = b"Signer #1 certificate SHA-256 digest: " + b"7" * 64 + b"\n"
        self.info = (b"package: name='dev.cmux.android.tdaily'\napplication-debuggable\n"
                     b"launchable-activity: name='dev.cmux.android.MainActivity'\n"
                     b"native-code: 'arm64-v8a' 'x86_64'\n")

    def test_signed_debug_apk_exact_id_launcher_and_architectures(self):
        with patch.object(build, "command", side_effect=[self.signer, self.info]):
            result = build.inspect_apk(self.base, self.apk, package_for("daily"))
        self.assertEqual(result["certificate"], "7" * 64)
        self.assertEqual(result["sha256"], build.dev_ffi.file_hash(self.apk))
        for bad in (self.info.replace(b".tdaily", b""), self.info.replace(b"application-debuggable", b""),
                    self.info.replace(b".MainActivity", b".Other"), self.info.replace(b"x86_64", b"x86")):
            with self.subTest(bad=bad), patch.object(build, "command", side_effect=[self.signer, bad]), self.assertRaises(Problem):
                build.inspect_apk(self.base, self.apk, package_for("daily"))

    def test_test_apk_must_target_same_variant(self):
        info = self.info.replace(b".tdaily'", b".tdaily.test'")
        xml = (b'android:targetPackage(0x0101)="dev.cmux.android.tdaily"\n'
               b'android:name(0x0101)="androidx.test.runner.AndroidJUnitRunner"\n')
        with patch.object(build, "command", side_effect=[self.signer, info, xml]):
            build.inspect_apk(self.base, self.apk, package_for("daily"), test=True)
        with patch.object(build, "command", side_effect=[self.signer, info, xml.replace(b".tdaily", b"")]), self.assertRaises(Problem):
            build.inspect_apk(self.base, self.apk, package_for("daily"), test=True)

    def test_jvm_results_must_exist_and_pass(self):
        with self.assertRaises(Problem):
            build.junit_counts(self.base)
        for failures in (0, 1):
            (self.base / "TEST-Example.xml").write_text(
                f'<testsuite tests="3" skipped="0" failures="{failures}" errors="0"/>')
            if failures:
                with self.assertRaises(Problem):
                    build.junit_counts(self.base)
            else:
                self.assertEqual(build.junit_counts(self.base)["tests"], 3)

    def test_reuse_rechecks_archive_and_does_not_follow_changed_path(self):
        with patch.object(build, "OUTPUT", self.base):
            path = build.latest("daily")
            build.write_record(path, {"tag": "daily", "app": {"path": str(self.apk)}})
            with patch.object(build, "toolchain", return_value=(self.base, self.base)), self.assertRaises(Problem):
                build.previous("daily")

    def test_instrumentation_assertions_are_parsed_even_if_adb_exits_zero(self):
        data = "INSTRUMENTATION_STATUS_CODE: 1\nINSTRUMENTATION_STATUS_CODE: 0\n\nOK (1 test)\n\nINSTRUMENTATION_CODE: -1"
        self.assertEqual(verify.instrument_result(data), {"passed": 1, "skipped": 0})
        for bad in (data.replace("OK (1", "OK (0"), data.replace("CODE: 0", "CODE: -2"),
                    data.replace("CODE: -1", "CODE: 0"), "FAILURES!!!\nTests run: 1, Failures: 1"):
            with self.assertRaises(Problem):
                verify.instrument_result(bad)

    def test_never_capture_a_usb_screen_or_a_different_foreground_window(self):
        device = Mock(emulator=False)
        path = self.base / "proof.png"
        with self.assertRaises(Problem):
            verify.screenshot(device, NAMESPACE, path)
        device.invoke.assert_not_called()
        device.shell.assert_not_called()
        device.emulator = True
        device.shell.return_value = "mCurrentFocus=Window{abc u0 dev.cmux.android.tother/dev.cmux.android.MainActivity}"
        with self.assertRaises(Problem):
            verify.screenshot(device, NAMESPACE, path)
        device.invoke.assert_not_called()
        device.shell.return_value = "mCurrentFocus=Window{abc u0 dev.cmux.android.tdaily/dev.cmux.android.MainActivity}"
        self.assertTrue(verify.verify_window(device, package_for("daily")))
        self.assertFalse(path.exists())


if __name__ == "__main__":
    unittest.main()
