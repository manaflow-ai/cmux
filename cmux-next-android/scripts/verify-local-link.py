#!/usr/bin/env python3
"""Check the installed debug APK against disposable Rust host processes.

Build the three binaries on an approved native build host from cmux-next-ios/rust:
    cargo build --locked -p cmux-mobile-host --features fake-backend \
        --bin cmux-mobile-host --bin cmux-mobile-fake-backend --bin cmux-mobile-stub-tui

After installing the debug and debug androidTest APKs on a dedicated emulator:
    python3 -IB verify-local-link.py --bin-dir PATH_TO_BINARIES \
        --serial emulator-5554 --avd YOUR_TEST_AVD

The fixture only verifies the encrypted WireGuard link, echo and Android daemon
RPC stack over a loopback WebSocket relay. It cannot establish production TLS,
account, pairing, WebRTC, direct-path or UI behavior. No device data is erased.
"""
from __future__ import annotations

import argparse
import contextlib
import os
from pathlib import Path
import re
import secrets
import selectors
import signal
import subprocess
import sys
import tempfile
import time
import uuid


APP = "dev.cmux.android"
RUNNER = f"{APP}.test/androidx.test.runner.AndroidJUnitRunner"
STAGES = ("connect", "ping", "echo", "identify", "closed")


def adb(args, *command: str, timeout: int = 30) -> str:
    result = subprocess.run(
        [args.adb, "-s", args.serial, *command],
        capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL,
    )
    if result.returncode:
        raise RuntimeError("ADB operation failed")
    return result.stdout.decode(errors="replace").strip()


def verify_emulator(args):
    if not re.fullmatch("emulator-[0-9]+", args.serial):
        raise RuntimeError("Supply the serial of a dedicated emulator")
    if adb(args, "shell", "getprop", "ro.kernel.qemu") != "1":
        raise RuntimeError("Expected an emulator")
    if adb(args, "emu", "avd", "name").splitlines() not in ([args.avd], [args.avd, "OK"]):
        raise RuntimeError("AVD name does not match")
    for package in (APP, f"{APP}.test"):
        if not adb(args, "shell", "pm", "path", package).startswith("package:"):
            raise RuntimeError("Install the matching debug and androidTest APKs first")
    adb(args, "shell", "run-as", APP, "id")


@contextlib.contextmanager
def service(binary: Path, root: Path, marker: bytes, *argv: str, **env: str):
    # Do not inherit credentials, the user's home, active daemon sockets, or proxy variables.
    child = subprocess.Popen(
        [str(binary), *argv], cwd=root,
        env={"HOME": str(root), "TMPDIR": str(root), "PATH": os.defpath,
             "TOKIO_WORKER_THREADS": "2", "NO_PROXY": "127.0.0.1", **env},
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL,
    )
    try:
        output = bytearray()
        end = time.monotonic() + 45
        with selectors.DefaultSelector() as events:
            events.register(child.stderr, selectors.EVENT_READ)
            while not (matched := re.search(marker, output)):
                if not events.select(max(0, end - time.monotonic())):
                    raise RuntimeError(f"{binary.name} did not become ready")
                chunk = os.read(child.stderr.fileno(), 8192)
                if not chunk or len(output) > 65536:
                    raise RuntimeError(f"{binary.name} failed before readiness")
                output.extend(chunk)
        yield matched
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        child.stderr.close()


def exercise(args, owner: str, mac: str, port: int):
    # tcp:0 allocates an unused port in the emulator. Never overwrite another mapping.
    value = adb(args, "reverse", "--no-rebind", "tcp:0", f"tcp:{port}")
    if not re.fullmatch(r"[0-9]{4,5}", value) or not 1024 <= int(value) <= 65535:
        raise RuntimeError("Could not allocate the fixture's reverse port")
    try:
        result = adb(
            args, "shell", "am", "instrument", "-w", "-r",
            "-e", "class", f"{APP}.LocalMacLinkDeviceTest#packagedLinkReachesLocalHost",
            "-e", "localFixture", owner, "-e", "localPort", value, "-e", "localMac", mac,
            RUNNER, timeout=180,
        )
        # Never print raw peer messages or Android logs. A skip is a failure.
        stages = re.findall(r"^INSTRUMENTATION_STATUS: linkStage=(\w+)\s*$", result, re.M)
        if (tuple(stages) != STAGES or "OK (1 test)" not in result or
                "INSTRUMENTATION_CODE: -1" not in result):
            where = stages[-1] if stages and stages[-1] in STAGES else "startup"
            raise RuntimeError(f"Local link verification failed at {where}")
    finally:
        adb(args, "reverse", "--remove", f"tcp:{value}")


def run(args):
    verify_emulator(args)
    bins = args.bin_dir.resolve(strict=True)
    owner = secrets.token_hex(16)  # one synthetic user known only to this fixture
    mac = str(uuid.uuid4())
    with tempfile.TemporaryDirectory(prefix="cmux-link-", dir="/tmp") as tmp, contextlib.ExitStack() as stack:
        root = Path(tmp)
        tui = root / "tui"
        (root / "state").mkdir()
        match = stack.enter_context(service(
            bins / "cmux-mobile-fake-backend", root,
            rb"on http://127\.0\.0\.1:([0-9]+)\r?\n", "127.0.0.1:0",
        ))
        port = int(match.group(1))
        stack.enter_context(service(
            bins / "cmux-mobile-stub-tui", root, b"stub-tui listening on ", str(tui), "main",
        ))
        if not (tui / "main.sock").is_socket():
            raise RuntimeError("Stub socket unavailable")
        # As in scripts/ci/mobile-pair-skew.sh, only the unsupervised test daemon
        # is used. DEV_PROXY_ONLY blocks UDP on the host before STUN gathering.
        # The fake backend offers no TURN servers. The APK forces the relay.
        stack.enter_context(service(
            bins / "cmux-mobile-host", root, b"signaling connected",
            CMUX_MOBILE_BASE_URL=f"http://127.0.0.1:{port}", CMUX_MOBILE_TEAM_ID="local",
            CMUX_MOBILE_DEVICE_ID=mac, CMUX_MOBILE_DEVICE_NAME="Disposable Mac",
            CMUX_MOBILE_MACHINE_ID=secrets.token_hex(16), CMUX_MOBILE_ACCESS_TOKEN=f"user:{owner}",
            CMUX_MOBILE_OWNER_USER_ID=owner, CMUX_MOBILE_STATE_DIR=str(root / "state"),
            CMUX_MOBILE_TUI_SOCKET_DIR=str(tui), CMUX_MOBILE_TUI_SOCKET=str(tui / "main.sock"),
            CMUX_MOBILE_ACPMUX_URL="ws://127.0.0.1:1/none", CMUX_MOBILE_PUSH="0",
            CMUX_MOBILE_VIDEO_LANE="0", CMUX_MOBILE_WEBRTC_MEDIA="0",
            CMUX_MOBILE_DEV_PROXY_ONLY="1",
        ))
        exercise(args, owner, mac, port)
    print("PASS  Android ↔ Rust host via local relay · ping · 100000 echoed bytes · stub identify v12 · closed")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--serial", required=True)
    parser.add_argument("--avd", required=True)
    parser.add_argument("--adb", default=os.environ.get("ADB", "adb"))
    parser.add_argument("--bin-dir", type=Path, required=True)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    os.umask(0o077)
    try:
        run(args)
    except RuntimeError as error:
        sys.exit(str(error))
    except (OSError, subprocess.SubprocessError):
        sys.exit("Fixture process or ADB unavailable, interrupted or timed out")


if __name__ == "__main__":
    main()
