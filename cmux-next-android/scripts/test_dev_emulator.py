"""Exercise a headless emulator launch against a disposable fake SDK. No ports or devices are used."""
from __future__ import annotations

import json
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
import tempfile
import unittest

CLI = Path(__file__).with_name("dev_emulator.py").resolve()
NAME = "cmux-probe"
TARGET = ["--name", NAME, "--port", "5562"]

# Run the actual CLI and signal handlers, but never bind a real console port.
DRIVER = """
import os, platform, runpy, socket, sys
def bind(sock, addr):
    if addr[1] == int(os.environ.get("TEST_BUSY", "0")):
        raise OSError("sensitive-test-canary")
socket.socket.bind = bind
platform.machine = lambda: os.environ.get("TEST_ARCH", "arm64")
sys.argv.pop(0)
runpy.run_path(sys.argv[0], run_name="__main__")
"""

TOOL = r'''#!/usr/bin/env python3
import json, os, signal, sys
from pathlib import Path
args = sys.argv[1:]
tool = Path(sys.argv[0]).name
with open("calls", "a") as out:
    out.write(json.dumps([tool] + args) + "\n")
print("sensitive-test-canary", file=sys.stderr)
assert "ADB_SERVER_SOCKET" not in os.environ
assert "SECRET_CANARY" not in os.environ
mode = Path("mode").read_text()
avd = Path("registered")
if tool == "avdmanager":
    assert args[:2] == ["create", "avd"] and "--force" not in args
    assert sys.stdin.readline() == "no\n"
    if mode == "create-fail":
        print("sensitive-test-canary")
        sys.exit(17)
    avd.write_text(args[args.index("--name") + 1])
elif tool == "emulator" and args == ["-list-avds"]:
    if avd.exists():
        print(avd.read_text())
elif tool == "emulator":
    print("sensitive-test-canary")
    if mode == "exit":
        sys.exit(4)
    def stop(sig, frame):
        Path("stopped").write_text(str(os.getpid()))
        sys.exit(0)
    signal.signal(signal.SIGTERM, stop)
    Path("launched").write_text(str(os.getpid()))
    signal.pause()
else:
    assert tool == "adb"
    if args == ["devices"]:
        print("List of devices attached")
        print("sensitive-test-canary\tdevice")
        if mode == "occupied":
            print("emulator-5562\toffline")
        sys.exit(0)
    assert args[:2] == ["-s", "emulator-5562"]
    if not Path("launched").exists():
        sys.exit(1)
    if args[2:] == ["emu", "avd", "name"]:
        print("sensitive-test-canary" if mode == "wrong" else avd.read_text())
        print("OK")
    elif args[2:] == ["shell", "getprop", "sys.boot_completed"]:
        print("0" if mode == "slow" else "1")
    else:
        sys.exit(99)
'''


class EmulatorTest(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.work = Path(root.name)
        self.sdk = self.work / "Fake Android SDK"
        self.env = dict(HOME=str(self.work), PATH=str(self.work), ANDROID_HOME=str(self.sdk),
                        ANDROID_SDK_ROOT=str(self.sdk), ADB_SERVER_SOCKET="sensitive-test-canary",
                        SECRET_CANARY="sensitive-test-canary")
        (self.work / "python3").symlink_to(sys.executable)
        for path in ("emulator/emulator", "platform-tools/adb", "cmdline-tools/latest/bin/avdmanager"):
            tool = self.sdk / path
            tool.parent.mkdir(parents=True)
            tool.write_text(TOOL)
            tool.chmod(0o700)
        (self.work / "registered").write_text(NAME)
        (self.work / "mode").write_text("normal")

    def image(self, abi, api=35, tag="google_apis"):
        directory = self.sdk / f"system-images/android-{api}/{tag}/{abi}"
        directory.mkdir(parents=True)
        for file in ("package.xml", "system.img"):
            (directory / file).touch()

    def calls(self, tool):
        path = self.work / "calls"
        if not path.exists():
            return []
        return [args for name, *args in map(json.loads, path.read_text().splitlines()) if name == tool]

    def start(self, *args):
        process = subprocess.Popen(
            [sys.executable, "-IB", "-c", DRIVER, str(CLI), *args], env=self.env, cwd=self.work,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        def cleanup():
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=15)
            process.stdout.close()
            process.stderr.close()
        self.addCleanup(cleanup)
        return process

    def ready(self, *args):
        process = self.start(*args)
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            self.assertTrue(selector.select(timeout=12), "No readiness response")
        line = process.stdout.readline()
        self.assertIn("--serial emulator-5562", line)
        self.assertIn(NAME, line)
        self.assertIsNone(process.poll())
        return process

    def finish(self, process, expected, sig=None):
        if sig:
            process.send_signal(sig)
        out, err = process.communicate(timeout=15)
        self.assertNotIn("sensitive-test-canary", out + err)
        self.assertNotIn("Traceback", err)
        self.assertEqual(expected, process.returncode, err)
        return err

    def assert_stopped(self):
        self.assertEqual((self.work / "launched").read_text(), (self.work / "stopped").read_text())
        self.assertFalse(any("kill" in args for args in self.calls("adb")))

    def test_existing_avd_is_never_reset_and_term_reaps_only_the_child(self):
        process = self.ready(*TARGET, "--create")
        self.assertFalse(self.calls("avdmanager"))
        command = self.calls("emulator")[-1]
        self.assertEqual(["-avd", NAME, "-port", "5562"], command[:4])
        self.assertTrue({"-no-snapshot", "-no-audio", "-no-window"} <= set(command))
        self.assertNotIn("-wipe-data", command)
        for args in (["--name", NAME, "--port", "5564"], ["--name", "cmux-other", "--port", "5562"]):
            self.assertIn("holds", self.finish(self.start(*args), 1))
            self.assertIsNone(process.poll())
        self.finish(process, 143, signal.SIGTERM)
        self.assert_stopped()

    def test_opt_in_creation_prefers_installed_phone_image_for_host_and_ctrl_c_reaps(self):
        (self.work / "registered").unlink()
        self.image("arm64-v8a")
        self.image("arm64-v8a", 36)
        self.image("arm64-v8a", tag="default")
        self.image("x86_64")
        self.assertIn("--create", self.finish(self.start(*TARGET), 1))
        self.assertFalse(self.calls("avdmanager"))
        process = self.ready(*TARGET, "--create")
        self.assertEqual(["create", "avd", "--name", NAME, "--package",
                          "system-images;android-35;google_apis;arm64-v8a", "--device", "pixel_6"],
                         self.calls("avdmanager")[0])
        self.finish(process, 130, signal.SIGINT)
        self.assert_stopped()

    def test_missing_wrong_abi_or_incomplete_image_never_downloads(self):
        (self.work / "registered").unlink()
        self.env["TEST_ARCH"] = "x86_64"
        self.image("arm64-v8a")
        self.image("x86_64", 27)
        self.image("x86_64", tag="android-tv")
        self.assertIn("x86_64", self.finish(self.start(*TARGET, "--create"), 1))
        self.assertFalse(self.calls("avdmanager"))
        self.image("x86_64", 34)
        (self.work / "mode").write_text("create-fail")
        self.assertIn("avdmanager", self.finish(self.start(*TARGET, "--create"), 1))
        self.assertIn("system-images;android-34;google_apis;x86_64", self.calls("avdmanager")[0])

    def test_invalid_targets_and_conflicting_sdk_never_invoke_tools(self):
        for name, port in (("other", "5562"), ("cmux-../x", "5562"), (NAME, "5553"),
                           (NAME, "5563"), (NAME, "5684")):
            self.finish(self.start("--name", name, "--port", port), 2)
        self.env["ANDROID_SDK_ROOT"] = str(self.work)
        self.finish(self.start(*TARGET), 1)
        self.assertFalse(self.calls("adb"))
        self.assertFalse(self.calls("emulator"))

    def test_busy_ports_and_registered_serial_block_creation_or_launch(self):
        for port in ("5562", "5563"):
            self.env["TEST_BUSY"] = port
            self.assertIn("unavailable", self.finish(self.start(*TARGET, "--create"), 1))
        del self.env["TEST_BUSY"]
        (self.work / "mode").write_text("occupied")
        self.assertIn("registered", self.finish(self.start(*TARGET), 1))
        self.assertFalse(self.calls("emulator"))
        self.assertFalse(self.calls("avdmanager"))

    def test_mismatched_name_or_timeout_stops_owned_child_and_never_issues_kill(self):
        for mode, message in (("wrong", "match"), ("slow", "timed out")):
            (self.work / "mode").write_text(mode)
            self.assertIn(message, self.finish(self.start(*TARGET, "--timeout", "2"), 1))
            self.assert_stopped()
        # Clear the fake emulator sentinel from the previous loop iterations so fake adb
        # never reports a stale boot before the mode="exit" child finishes exiting under CI load.
        (self.work / "launched").unlink(missing_ok=True)
        (self.work / "mode").write_text("exit")
        self.assertIn("exited", self.finish(self.start(*TARGET), 1))


if __name__ == "__main__":
    unittest.main()
