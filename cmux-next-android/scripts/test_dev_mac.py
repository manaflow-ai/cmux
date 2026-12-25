"""Offline tests for tagged Mac process authentication."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import plistlib
import stat
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_android_dev_mac", SCRIPTS / "dev_mac.py")
assert spec is not None and spec.loader is not None
MODULE = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = MODULE
spec.loader.exec_module(MODULE)
Problem = MODULE.Problem

PACKAGE = "dev.cmux.android.treview_7"
TAG = "review-7"
SOCKET = f"/tmp/cmux-debug-{TAG}.sock"


class DevMacTests(unittest.TestCase):
    def setUp(self):
        process = patch.object(MODULE, "_listener_executable", side_effect=lambda pid: self.binary.resolve())
        self.pid_path = process.start()
        self.addCleanup(process.stop)

    def bundle(self, root: Path, *, bundle_id="com.cmuxterm.app.debug.review.7",
               socket=SOCKET, cmux_tag=TAG, executable="cmux") -> Path:
        app = root / f"cmux DEV {TAG}.app"
        binary = app / "Contents" / "MacOS" / executable
        binary.parent.mkdir(parents=True, exist_ok=True)
        self.binary = binary
        binary.write_bytes(b"fixture executable")
        binary.chmod(0o755)
        info = {
            "CFBundleIdentifier": bundle_id,
            "CFBundleExecutable": executable,
            "CFBundlePackageType": "APPL",
            "LSEnvironment": {"CMUX_TAG": cmux_tag, "CMUX_SOCKET_PATH": socket},
        }
        with (app / "Contents" / "Info.plist").open("wb") as stream:
            plistlib.dump(info, stream)
        return app

    @staticmethod
    def fake_stat(*, uid=501, dev=1, ino=2, mode=None):
        return SimpleNamespace(st_uid=uid, st_dev=dev, st_ino=ino,
                               st_mode=stat.S_IFSOCK | 0o600 if mode is None else mode)

    def fake_run(self, executable: Path, *, pids=(4242, 4242), socket_outputs=None):
        calls = []
        index = 0

        def run(argv, **kwargs):
            nonlocal index
            calls.append((argv, kwargs))
            if "-d" in argv:
                output = f"p{pids[0]}\nftxt\nn{executable}\n"
            else:
                value = pids[min(index, len(pids) - 1)]
                index += 1
                output = f"p{value}\nn{SOCKET}\n"
            return output

        return run, calls

    def test_success_binds_tag_bundle_socket_listener_and_stability(self):
        with tempfile.TemporaryDirectory() as directory:
            app = self.bundle(Path(directory))
            executable = app / "Contents/MacOS/cmux"
            run, calls = self.fake_run(executable)
            stats = iter((self.fake_stat(), self.fake_stat()))
            result = MODULE.verify_tagged_mac(app, PACKAGE, uid=501, lstat=lambda _: next(stats), run=run)
        self.assertEqual(result.tag, TAG)
        self.assertEqual(result.bundle_id, "com.cmuxterm.app.debug.review.7")
        self.assertEqual(result.socket, Path(SOCKET))
        self.assertEqual(result.pid, 4242)
        self.assertEqual(result.executable, executable.resolve())
        self.assertEqual(len(calls), 2)
        for argv, _ in calls:
            self.assertEqual(argv, ["/usr/sbin/lsof", "-nP", "-U", "-a", "-Fpn", "--", SOCKET])
        self.assertEqual(self.pid_path.call_count, 2)
        self.assertEqual(result.socket_identity, (1, 2))

    def test_executable_may_have_spaces_but_cannot_escape_the_bundle(self):
        with tempfile.TemporaryDirectory() as directory:
            app = self.bundle(Path(directory), executable="cmux DEV review-7")
            self.assertEqual(MODULE._read_bundle(app, TAG)[-1], self.binary.resolve())
            self.assertIsNone(MODULE.EXECUTABLE.fullmatch("../other"))

    def test_rejects_untagged_reserved_or_noncanonical_android_packages(self):
        with tempfile.TemporaryDirectory() as directory:
            app = self.bundle(Path(directory))
            for package in ("dev.cmux.android", "dev.cmux.android.tdev", "dev.cmux.android.treview__7",
                            "dev.cmux.android.tReview_7"):
                with self.subTest(package=package), self.assertRaisesRegex(Problem, "canonical"):
                    MODULE.verify_tagged_mac(app, package, uid=501, run=lambda *_args, **_kwargs: "")

    def test_rejects_bundle_tag_or_socket_mismatch_before_process_query(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cases = (
                {"bundle_id": "com.cmuxterm.app.debug.other", "message": "matching tagged"},
                {"cmux_tag": "other", "message": "different dev tag"},
                {"socket": "/tmp/cmux-debug-other.sock", "message": "matching isolated"},
            )
            for values in cases:
                with self.subTest(values=values):
                    app = self.bundle(root, **{k: v for k, v in values.items() if k != "message"})
                    run = lambda *_args, **_kwargs: self.fail("process inspection must not run")
                    with self.assertRaisesRegex(Problem, values["message"]):
                        MODULE.verify_tagged_mac(app, PACKAGE, uid=501, run=run)

    def test_rejects_non_socket_or_foreign_socket_owner(self):
        with tempfile.TemporaryDirectory() as directory:
            app = self.bundle(Path(directory))
            run = lambda *_args, **_kwargs: self.fail("lsof must not run")
            for info, message in ((self.fake_stat(mode=stat.S_IFREG | 0o600), "Unix socket"),
                                  (self.fake_stat(uid=502), "user-owned")):
                with self.subTest(message=message), self.assertRaisesRegex(Problem, message):
                    MODULE.verify_tagged_mac(app, PACKAGE, uid=501, lstat=lambda _: info, run=run)

    def test_rejects_missing_or_ambiguous_listener(self):
        with tempfile.TemporaryDirectory() as directory:
            app = self.bundle(Path(directory))
            stats = iter((self.fake_stat(), self.fake_stat()))
            for output, message in (("", "unique listener"), ("p1\nn" + SOCKET + "\np2\nn" + SOCKET, "unique listener")):
                with self.subTest(output=output):
                    calls = []

                    def run(argv, **kwargs):
                        calls.append(argv)
                        return output

                    with self.assertRaisesRegex(Problem, message):
                        MODULE.verify_tagged_mac(app, PACKAGE, uid=501,
                                                 lstat=lambda _: next(stats), run=run)
                    self.assertEqual(len(calls), 1)

    def test_rejects_executable_mismatch_and_pid_or_socket_swap(self):
        with tempfile.TemporaryDirectory() as directory:
            app = self.bundle(Path(directory))
            executable = app / "Contents/MacOS/cmux"
            stats = iter((self.fake_stat(), self.fake_stat()))
            run, _ = self.fake_run(Path(directory) / "other-cmux")
            self.binary = Path(directory) / "other-cmux"
            with self.assertRaisesRegex(Problem, "different executable"):
                MODULE.verify_tagged_mac(app, PACKAGE, uid=501, lstat=lambda _: next(stats), run=run)

            self.binary = executable
            for pids, message in (((4242, 5252), "changed"), ((4242, 4242), "changed")):
                with self.subTest(pids=pids):
                    calls = []
                    index = 0

                    def changing_run(argv, **kwargs):
                        nonlocal index
                        calls.append(argv)
                        if "-d" in argv:
                            return f"p4242\nftxt\nn{executable}\n"
                        value = pids[min(index, 1)]
                        index += 1
                        return f"p{value}\nn{SOCKET}\n"

                    stat_values = [self.fake_stat(), self.fake_stat(dev=1, ino=3)]
                    with self.assertRaisesRegex(Problem, "changed"):
                        MODULE.verify_tagged_mac(app, PACKAGE, uid=501,
                                                 lstat=lambda _: stat_values.pop(0), run=changing_run)


if __name__ == "__main__":
    unittest.main()

