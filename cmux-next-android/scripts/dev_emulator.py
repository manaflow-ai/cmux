#!/usr/bin/env python3
"""Start a dedicated headless Android emulator and keep it running in this terminal.

    android-live emulator --name cmux-postios --port 5562
    android-live emulator --name cmux-new --port 5564 --create

--create uses an installed phone image for this host, preferring API 35 with
Google APIs. It never downloads an image or replaces an AVD. Each launch cold
boots with existing data and no snapshots. Ctrl+C stops only this launch.
"""
from __future__ import annotations

import argparse
import contextlib
import fcntl
import os
from pathlib import Path
import platform
import re
import signal
import socket
import subprocess
import sys
import threading
import time


class Problem(RuntimeError):
    """A diagnostic safe to print without device identifiers or SDK logs."""


def sdk_environment() -> tuple[Path, dict[str, str]]:
    roots = {Path(os.environ[key]).expanduser().resolve()
             for key in ("ANDROID_HOME", "ANDROID_SDK_ROOT") if os.environ.get(key)}
    if len(roots) != 1:
        raise Problem("Set ANDROID_HOME and ANDROID_SDK_ROOT to the same Android SDK.")
    sdk = roots.pop()
    for tool in ("emulator/emulator", "platform-tools/adb"):
        if not (sdk / tool).is_file() or not os.access(sdk / tool, os.X_OK):
            raise Problem(f"Install {tool} in the selected Android SDK.")
    # Use the local ADB server only. Do not forward an inherited serial, remote
    # ADB socket, unrelated credentials or emulator command-line overrides.
    keep = ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "JAVA_HOME", "LANG", "LC_ALL",
            "ANDROID_USER_HOME", "ANDROID_EMULATOR_HOME", "ANDROID_SDK_HOME", "ANDROID_AVD_HOME",
            "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "XDG_CACHE_HOME")
    env = {key: os.environ[key] for key in keep if os.environ.get(key)}
    env.update(ANDROID_HOME=str(sdk), ANDROID_SDK_ROOT=str(sdk), QT_QPA_PLATFORM="offscreen")
    return sdk, env


def image_package(sdk: Path) -> str:
    abi = {"arm64": "arm64-v8a", "aarch64": "arm64-v8a",
           "x86_64": "x86_64", "amd64": "x86_64"}.get(platform.machine().lower())
    if not abi:
        raise Problem("Use an arm64 or x86_64 host for AVD creation.")
    tags = ("google_apis", "google_apis_playstore", "default")
    choices = []
    images = sdk / "system-images"
    for path in images.glob(f"android-*/*/{abi}"):
        level, tag, _ = path.relative_to(images).parts
        if tag not in tags or not re.fullmatch(r"android-[0-9]{2,3}", level):
            continue
        api = int(level.split("-")[1])
        if api < 28 or not (path / "package.xml").is_file() or not (path / "system.img").is_file():
            continue
        package = f"system-images;{level};{tag};{abi}"
        choices.append((api != 35, -api, tags.index(tag), package))
    if not choices:
        raise Problem(f"Install system-images;android-35;google_apis;{abi} in the SDK before using --create.")
    return min(choices)[-1]


def run(tool: Path, *args: str, env: dict, timeout=15, stdin=None, probe=False) -> list[str]:
    try:
        result = subprocess.run(
            [str(tool), *args], env=env, timeout=timeout, input=stdin,
            stdin=subprocess.DEVNULL if stdin is None else None,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
    except subprocess.TimeoutExpired:
        if probe:
            return []
        raise Problem(f"{tool.name} timed out. Check the Android SDK.") from None
    if result.returncode:
        if probe:
            return []
        raise Problem(f"{tool.name} failed. Check the SDK, AVD name and available disk space.")
    return result.stdout.decode(errors="replace").strip().splitlines()


def ensure_avd(sdk: Path, env: dict, name: str, create: bool) -> None:
    emulator = sdk / "emulator/emulator"
    if name in run(emulator, "-list-avds", env=env):
        return
    if not create:
        raise Problem("No such dedicated AVD. Choose an existing cmux-* name or add --create.")
    image = image_package(sdk)
    tools = sdk / "cmdline-tools"
    candidates = [tools / "latest"] + sorted(
        (path for path in tools.glob("*") if re.fullmatch(r"\d+(?:\.\d+)*", path.name)),
        key=lambda path: tuple(map(int, path.name.split("."))), reverse=True,
    )
    manager = next((p / "bin/avdmanager" for p in candidates if os.access(p / "bin/avdmanager", os.X_OK)), None)
    if manager is None:
        raise Problem("Install Android SDK Command-line Tools and set JAVA_HOME before using --create.")
    # No --force. A stale directory or an existing but unlisted AVD is not ours to overwrite.
    run(manager, "create", "avd", "--name", name, "--package", image, "--device", "pixel_6",
        env=env, stdin=b"no\n", timeout=90)
    if name not in run(emulator, "-list-avds", env=env):
        raise Problem("The new AVD is unavailable. Check ANDROID_AVD_HOME and the installed image.")


@contextlib.contextmanager
def claim(name: str, port: int, env: dict):
    root = Path(env.get("ANDROID_USER_HOME", Path.home() / ".android")) / "cmux-emulator-locks"
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with contextlib.ExitStack() as locks:
        for key in (name.lower(), f"port-{port}"):
            # Leave empty lock files in place so a waiter never locks a second inode.
            file = locks.enter_context((root / key).open("ab"))
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Problem("A launcher already holds this AVD or port. Select a different name and port.") from None
        yield


def check_port(adb: Path, port: int, env: dict) -> None:
    serial = f"emulator-{port}"
    if any(row.split()[:1] == [serial] for row in run(adb, "devices", env=env)):
        raise Problem(f"{serial} is already registered. Choose a different even port.")
    # Check both console and ADB without connecting to or sending data to a listener.
    for number in (port, port + 1):
        with socket.socket() as sock:
            try:
                sock.bind(("127.0.0.1", number))
            except OSError:
                raise Problem("The console or adjacent ADB port is unavailable. Choose another even port.") from None


def booted(adb: Path, env: dict, serial: str, name: str, deadline: float) -> bool:
    def probe(*args):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise Problem("Boot timed out. Check the AVD or increase --timeout.")
        return run(adb, "-s", serial, *args, env=env, timeout=min(3, remaining), probe=True)

    avd = probe("emu", "avd", "name")
    if not avd:
        return False
    if avd not in ([name], [name, "OK"]):
        raise Problem("The emulator serial does not match the requested AVD. Choose a different port.")
    return probe("shell", "getprop", "sys.boot_completed") == ["1"]


def serve(args, sdk: Path, env: dict, wake: threading.Event) -> None:
    serial = f"emulator-{args.port}"
    emulator = sdk / "emulator/emulator"
    adb = sdk / "platform-tools/adb"
    check_port(adb, args.port, env)
    ensure_avd(sdk, env, args.name, args.create)
    if wake.is_set():
        return
    print(f"Starting {args.name} headless on {serial}.", file=sys.stderr, flush=True)
    child = subprocess.Popen(
        [str(emulator), "-avd", args.name, "-port", str(args.port), "-no-window", "-no-audio",
         "-no-snapshot", "-no-boot-anim", "-no-metrics", "-gpu", "swiftshader"],
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        start_new_session=True,
    )

    def reap():
        child.wait()
        wake.set()

    waiter = threading.Thread(target=reap)
    waiter.start()
    try:
        deadline = time.monotonic() + args.timeout
        while not wake.is_set():
            if booted(adb, env, serial, args.name, deadline):
                if wake.is_set():
                    break
                print(f"Ready: {args.name}. Use --serial {serial} in another terminal. Ctrl+C stops this emulator.",
                      flush=True)
                wake.wait()
                if child.returncode:
                    raise Problem("The emulator stopped unexpectedly. Check the AVD and available disk space.")
                return
            wake.wait(min(1, max(0, deadline - time.monotonic())))
        if child.returncode is not None:
            raise Problem("Emulator exited before boot. Check the AVD, hardware acceleration and free ports.")
    finally:
        # Never ask adb to kill a serial. It may now refer to a different process.
        if child.returncode is None:
            child.terminate()
            waiter.join(timeout=10)
            if waiter.is_alive():
                child.kill()
        waiter.join()


def main() -> int:
    parser = argparse.ArgumentParser(prog="android-live emulator", description=__doc__, allow_abbrev=False,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--name", required=True, help="dedicated cmux-* AVD")
    parser.add_argument("--port", required=True, type=int, help="even console port from 5554 to 5682")
    parser.add_argument("--create", action="store_true", help="create this AVD only when missing")
    parser.add_argument("--timeout", type=int, default=180, help="boot timeout in seconds (default 180)")
    args = parser.parse_args()
    if not re.fullmatch(r"cmux-[A-Za-z0-9][A-Za-z0-9_.-]{0,58}", args.name):
        parser.error("--name must identify a dedicated cmux-* AVD (up to 64 characters)")
    if args.port % 2 or not 5554 <= args.port <= 5682:
        parser.error("--port must be even and between 5554 and 5682")
    if not 1 <= args.timeout <= 1800:
        parser.error("--timeout must be between 1 and 1800 seconds")
    wake = threading.Event()
    interrupted = 0

    def stop(number, _frame):
        nonlocal interrupted
        interrupted = number
        wake.set()

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        sdk, env = sdk_environment()
        with claim(args.name, args.port, env):
            serve(args, sdk, env, wake)
    except (Problem, OSError) as error:
        if not interrupted:
            detail = str(error) if isinstance(error, Problem) else "Check the Android SDK and AVD directory permissions."
            print(f"android-live emulator: {detail}", file=sys.stderr)
            return 1
    return 128 + interrupted if interrupted else 0


if __name__ == "__main__":
    sys.exit(main())
