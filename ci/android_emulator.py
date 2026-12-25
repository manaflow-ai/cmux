#!/usr/bin/env python3
"""Run the ordinary device suite on an isolated, disposable Linux CI AVD."""
from __future__ import annotations

import os
import platform
from pathlib import Path
import secrets
import selectors
import subprocess
import sys
import tempfile

SCRIPTS = Path(__file__).resolve().parents[1] / "cmux-next-android/scripts"
sys.path.insert(0, str(SCRIPTS))
import dev_build  # noqa: E402
import dev_device  # noqa: E402
import dev_emulator  # noqa: E402
import dev_verify  # noqa: E402
from dev_target import NAMESPACE  # noqa: E402


def unavailable(sdk: Path) -> str | None:
    if platform.system() != "Linux" or not os.access("/dev/kvm", os.R_OK | os.W_OK):
        return "no accessible Linux KVM accelerator"
    if not os.access(sdk / "emulator/emulator", os.X_OK):
        return "the runner has no Android emulator"
    try:
        dev_emulator.image_package(sdk)
    except dev_emulator.Problem:
        return "no compatible Android system image installed"
    return None


def exercise(adb: Path, serial: str, name: str, tools: Path, apks: Path, env: dict) -> dict:
    device, = dev_device.select(dev_device.targets(str(adb)), serial=serial)
    if not device.emulator or device.serial != serial:
        raise dev_device.Problem("The CI emulator transport changed.")
    # Match the fresh random AVD name as well as the console port. Every
    # installation and instrumentation command then uses the pinned transport.
    # The console's authentication token belongs to the launcher's private HOME.
    actual = dev_emulator.run(adb, "-s", serial, "emu", "avd", "name", env=env)
    if actual not in ([name], [name, "OK"]):
        raise dev_device.Problem("Unexpected CI AVD. No APK was installed.")
    info = device.check()
    app = apks / "debug/app-debug.apk"
    test = apks / "androidTest/debug/app-debug-androidTest.apk"
    build = dev_build.inspect_apk(tools, app, NAMESPACE)
    runner = dev_build.inspect_apk(tools, test, NAMESPACE, test=True)
    if build["certificate"] != runner["certificate"]:
        raise dev_device.Problem("Mismatched signing certificates.")
    device.install(NAMESPACE, app, build["sha256"])
    device.install(NAMESPACE + ".test", test, runner["sha256"], test=True)
    result = dev_verify.run_layout_tests(
        device, NAMESPACE, results_dir=apks.parent / "androidTest-results" / name,
        app_sha256=build["sha256"], test_sha256=runner["sha256"],
    )
    return dict(result, api=info["api"], abi=info["abi"])


def run(sdk: Path, tools: Path, home: Path) -> dict:
    name = "cmux-ci-" + secrets.token_hex(8)
    port = 5554 + 2 * secrets.randbelow(16)
    serial = f"emulator-{port}"
    env = dev_device.tool_environment()
    env.update(HOME=str(home), ANDROID_USER_HOME=str(home / ".android"),
               ANDROID_AVD_HOME=str(home / ".android/avd"), ANDROID_EMULATOR_HOME=str(home / ".android"))
    (home / ".android/avd").mkdir(parents=True)
    # The launcher rejects an occupied console/ADB port and owns its child.
    # Never kill a device by name or stop a shared ADB server on the worker.
    launcher = subprocess.Popen(
        [sys.executable, "-IB", SCRIPTS / "dev_emulator.py", "--name", name, "--port", str(port),
         "--create", "--timeout", "240"],
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True,
    )
    try:
        with selectors.DefaultSelector() as ready:
            ready.register(launcher.stdout, selectors.EVENT_READ)
            if not ready.select(360) or not launcher.stdout.readline().startswith(f"Ready: {name}. "):
                raise dev_device.Problem("CI emulator failed to boot.")
        return exercise(sdk / "platform-tools/adb", serial, name, tools, dev_build.ANDROID / "app/build/outputs/apk", env)
    finally:
        launcher.terminate()
        launcher.wait(timeout=30)
        launcher.stdout.close()


def main() -> None:
    sdk, tools = dev_build.toolchain()
    reason = unavailable(sdk)
    if reason:
        print(f"Android device tests **skipped** — {reason}. No instrumentation result.")
        return
    with tempfile.TemporaryDirectory(prefix="cmux-ci-android-") as home:
        result = run(sdk, tools, Path(home))
    print("Android phone and tablet layouts on emulator API {api} ({abi}): "
          "{passed} passed, {skipped} skipped in {elapsedSeconds}s.".format(**result))


if __name__ == "__main__":
    try:
        main()
    except (dev_device.Problem, dev_emulator.Problem) as exc:
        sys.exit(str(exc))
