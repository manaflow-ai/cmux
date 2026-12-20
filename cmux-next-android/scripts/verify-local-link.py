#!/usr/bin/env python3
"""Check the installed debug APK against disposable Rust host processes.

Build the three binaries on an approved native build host from cmux-next-ios/rust:
    cargo build --locked -p cmux-mobile-host --features fake-backend \
        --bin cmux-mobile-host --bin cmux-mobile-fake-backend --bin cmux-mobile-stub-tui

After installing the debug and debug androidTest APKs on a dedicated emulator:
    python3 -IB verify-local-link.py --bin-dir PATH_TO_BINARIES \
        --serial emulator-5554 --avd YOUR_TEST_AVD

The default check exercises the encrypted link, echo and Android daemon RPCs.
Pass --pair to exercise production pairing against a supervised Rust host with
two disposable device identities. These checks use a loopback WebSocket relay.
They cannot establish real sign-in, WebRTC, direct-path or UI behavior.
"""
from __future__ import annotations

import argparse
import contextlib
import json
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

sys.path.insert(0, str(Path(__file__).resolve().parent))
from dev_target import NAMESPACE, package_for

APP = package_for(None)
RUNNER = f"{APP}.test/androidx.test.runner.AndroidJUnitRunner"
STAGES = ("connect", "ping", "echo", "identify", "closed")


def adb(args, *command: str, timeout: int = 30) -> str:
    result = subprocess.run(
        [args.adb, "-s", args.serial, *command],
        capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL,
    )
    if result.returncode:
        # Identity arguments and tool output may contain pairing material. Only
        # expose a fixed operation label and the exit code, even for other callers.
        labels = {
            ("shell", "getprop"): "emulator check",
            ("emu", "avd"): "AVD check",
            ("shell", "pm"): "package check",
            ("shell", "run-as"): "debug check",
            ("shell", "am"): "instrumentation",
            ("reverse", "--no-rebind"): "reverse allocation",
            ("reverse", "--remove"): "reverse cleanup",
        }
        stage = labels.get(command[:2], "operation")
        raise RuntimeError(f"ADB {stage} failed (exit {result.returncode})")
    return result.stdout.decode(errors="replace").strip()


def verify_emulator(args):
    if not re.fullmatch("emulator-[0-9]+", args.serial):
        raise RuntimeError("Supply the serial of a dedicated emulator")
    if adb(args, "shell", "getprop", "ro.kernel.qemu") != "1":
        raise RuntimeError("Expected an emulator")
    if adb(args, "emu", "avd", "name").splitlines() not in ([args.avd], [args.avd, "OK"]):
        raise RuntimeError("AVD name does not match")
    app = getattr(args, "app", APP)
    for package in (app, f"{app}.test"):
        if not adb(args, "shell", "pm", "path", package).startswith("package:"):
            raise RuntimeError("Install the matching debug and androidTest APKs first")
    adb(args, "shell", "run-as", app, "id")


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


def remove_reverse(args, value: str, port: int):
    """Reconcile a lost cleanup acknowledgement without removing another binding."""
    local, remote = f"tcp:{value}", f"tcp:{port}"
    try:
        adb(args, "reverse", "--remove", local)
    except RuntimeError:
        # The transport may have reset or removed the ephemeral listener already.
        # Query the dedicated AVD, never print its bindings or remove all of them.
        mappings = [line.split() for line in adb(args, "reverse", "--list").splitlines()]
        if any(len(row) not in (2, 3) for row in mappings):
            raise RuntimeError("Could not verify reverse cleanup") from None
        bound = [row[-1] for row in mappings if row[-2] == local]
        if not bound:
            return
        if bound != [remote]:
            raise RuntimeError("Fixture reverse mapping changed") from None
        adb(args, "reverse", "--remove", local)


def exercise(args, owner: str, mac: str, port: int):
    # tcp:0 allocates an unused port in the emulator. Never overwrite another mapping.
    value = adb(args, "reverse", "--no-rebind", "tcp:0", f"tcp:{port}")
    if not re.fullmatch(r"[0-9]{4,5}", value) or not 1024 <= int(value) <= 65535:
        raise RuntimeError("Could not allocate the fixture's reverse port")
    try:
        app = getattr(args, "app", APP)
        result = adb(
            args, "shell", "am", "instrument", "-w", "-r",
            "-e", "class", f"{NAMESPACE}.LocalMacLinkDeviceTest#packagedLinkReachesLocalHost",
            "-e", "localFixture", owner, "-e", "localPort", value, "-e", "localMac", mac,
            f"{app}.test/androidx.test.runner.AndroidJUnitRunner", timeout=180,
        )
        # Never print raw peer messages or Android logs. A skip is a failure.
        stages = re.findall(r"^INSTRUMENTATION_STATUS: linkStage=(\w+)\s*$", result, re.M)
        if (tuple(stages) != STAGES or "OK (1 test)" not in result or
                "INSTRUMENTATION_CODE: -1" not in result):
            where = stages[-1] if stages and stages[-1] in STAGES else "startup"
            raise RuntimeError(f"Local link verification failed at {where}")
    finally:
        remove_reverse(args, value, port)


@contextlib.contextmanager
def isolated_child(command, **options):
    child = subprocess.Popen(command, stderr=subprocess.DEVNULL, stdout=subprocess.PIPE, **options)
    try:
        yield child
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        child.stdout.close()
        if child.stdin is not None:
            child.stdin.close()


def pairing_identity(root):
    # OpenSSL's SEC1 P-256 form has a fixed, named curve and uncompressed point.
    # Parse only that exact layout. No private material goes to disk or argv.
    key = subprocess.run(
        ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-outform", "DER"],
        env={"HOME": str(root), "PATH": os.defpath}, stdin=subprocess.DEVNULL,
        capture_output=True, check=True, timeout=15,
    ).stdout
    if (len(key) != 121 or key[:7] != bytes.fromhex("30770201010420") or
            key[39:57] != bytes.fromhex("a00a06082a8648ce3d030107a14403420004")):
        raise RuntimeError("Unsupported OpenSSL P-256 encoding")
    return {"type": "mac_identity", "private_key": key[7:39].hex(), "public_key": key[56:].hex()}


def fixture_lines(streams, seconds):
    # Read both streams in one event loop. The phone and host must each observe
    # one step before control advances. Reject oversized lines and silent stalls.
    end = time.monotonic() + seconds
    with selectors.DefaultSelector() as poll:
        buffers = {k: bytearray() for k in streams}
        for name, stream in streams.items():
            poll.register(stream, selectors.EVENT_READ, name)
        while time.monotonic() < end:
            for key, _ in poll.select(max(0, end - time.monotonic())):
                chunk = os.read(key.fd, 8192)
                if not chunk:
                    if key.data == "android":
                        return
                    raise RuntimeError("Supervised host exited unexpectedly")
                data = buffers[key.data]
                data.extend(chunk)
                if len(data) > 1024 * 1024:
                    raise RuntimeError("Fixture line too large")
                while b"\n" in data:
                    line, _, rest = data.partition(b"\n")
                    data[:] = rest
                    yield key.data, line.decode(errors="replace").rstrip("\r")
        raise RuntimeError("Timed out waiting for supervised pairing")


def trusted_phone(event, phone):
    if (event.get("phone_device_id") != phone or event.get("kind", "phone") != "phone" or
            not all(isinstance(event.get(k), str) and re.fullmatch("04[0-9a-f]{128}", event[k])
                    for k in ("identity_key", "approval_key"))):
        raise RuntimeError("Unexpected pairing request")
    return {"id": phone, "kind": "phone", "identity_key": event["identity_key"],
            "approval_key": event["approval_key"]}


def pairing_steps(lines, send, phone, reconnect=False):
    waiting = None
    stages = []
    order = ["connect", "held", "asked", "paired", "closed"]
    if reconnect:
        order.extend(["reconnect-connect", "reconnect-paired", "reconnect-closed",
                      "wrong-connect", "wrong-refused", "wrong-closed", "removed"])
    asking = approved = passed = completed = False
    for source, line in lines:
        if source == "host":
            event = json.loads(line)
            if event.get("type") != "pair_request":
                continue
            if approved and reconnect:
                raise RuntimeError("Reconnect unexpectedly requested another approval")
            request = trusted_phone(event, phone)
            if waiting is not None and request != waiting:
                raise RuntimeError("The phone's proof keys changed during pairing")
            waiting = request
        else:
            passed |= line.strip() == "OK (1 test)"
            completed |= line.strip() == "INSTRUMENTATION_CODE: -1"
            stage = re.fullmatch(r"INSTRUMENTATION_STATUS: pairStage=([a-z-]+)\s*", line)
            if stage:
                stages.append(stage[1])
                if stages != order[:len(stages)]:
                    raise RuntimeError("Unexpected Android pairing step")
                if stage[1] == "asked":
                    if not asking:
                        raise RuntimeError("Phone reported a prompt before the host asked")
                    send({"type": "devices", "devices": [waiting], "denied": []})
                    approved = True
        if not asking and waiting is not None and stages == ["connect", "held"]:
            send({"type": "pair_asking", "requests": [waiting]})
            asking = True
    if not (approved and passed and completed and stages == order):
        where = stages[-1] if stages else "startup"
        raise RuntimeError(f"Pairing test did not pass after {where}")


def supervised(args, binary, root, env, owner, mac, port):
    phone = str(uuid.uuid4())
    host_env = {"HOME": str(root), "TMPDIR": str(root), "PATH": os.defpath,
                "TOKIO_WORKER_THREADS": "2", "NO_PROXY": "127.0.0.1", **env,
                "CMUX_MOBILE_CONTROL": "stdio"}
    identity = pairing_identity(root)
    with isolated_child([str(binary)], cwd=root, env=host_env, stdin=subprocess.PIPE) as host:
        def send(message):
            host.stdin.write(json.dumps(message, separators=(",", ":")).encode() + b"\n")
            host.stdin.flush()
        send({"type": "token", "token": f"user:{owner}"})
        send({"type": "devices", "devices": [], "denied": []})
        send(identity)
        for _, line in fixture_lines({"host": host.stdout}, 45):
            event = json.loads(line)
            if event.get("type") == "online" and event.get("device_id") == mac:
                break
        value = adb(args, "reverse", "--no-rebind", "tcp:0", f"tcp:{port}")
        if not re.fullmatch(r"[0-9]{4,5}", value) or not 1024 <= int(value) <= 65535:
            raise RuntimeError("Could not allocate the fixture's reverse port")
        try:
            app = getattr(args, "app", APP)
            runner = f"{app}.test/androidx.test.runner.AndroidJUnitRunner"
            command = [args.adb, "-s", args.serial, "shell", "am", "instrument", "-w", "-r",
                       "-e", "class", f"{NAMESPACE}.LocalMacLinkDeviceTest#packagedLinkPerformsSupervisedPairing",
                       "-e", "localPairing", owner, "-e", "localMac", mac, "-e", "localPhone", phone,
                       "-e", "localPort", value, runner]
            if args.reconnect:
                command[command.index("localPairing")] = "localReconnect"
                command[command.index("class") + 1] = (
                    f"{NAMESPACE}.LocalMacLinkDeviceTest#packagedLinkPerformsTrustedReconnectAndRejectsWrongKey"
                )
                command[-1:-1] = ["-e", "localWrongPinned", pairing_identity(root)["public_key"]]
            with isolated_child(command, stdin=subprocess.DEVNULL) as device:
                pairing_steps(fixture_lines({"host": host.stdout, "android": device.stdout}, 240),
                              send, phone, reconnect=args.reconnect)
                if device.wait(timeout=10):
                    raise RuntimeError("Pairing instrumentation failed")
        finally:
            remove_reverse(args, value, port)
    if args.reconnect:
        print("PASS  AndroidKeyStore · approved · reloaded · trusted reconnect · wrong Mac key refused · aliases removed")
        return
    print("PASS  Android PairProof ↔ supervised Rust host · held · asked · approved · echo · closed")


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
        # DEV_PROXY_ONLY blocks UDP before STUN gathering. The fake backend
        # offers no TURN servers. The APK forces the loopback relay.
        env = dict(
            CMUX_MOBILE_BASE_URL=f"http://127.0.0.1:{port}", CMUX_MOBILE_TEAM_ID="local",
            CMUX_MOBILE_DEVICE_ID=mac, CMUX_MOBILE_DEVICE_NAME="Disposable Mac",
            CMUX_MOBILE_MACHINE_ID=secrets.token_hex(16),
            CMUX_MOBILE_OWNER_USER_ID=owner, CMUX_MOBILE_STATE_DIR=str(root / "state"),
            CMUX_MOBILE_TUI_SOCKET_DIR=str(tui), CMUX_MOBILE_TUI_SOCKET=str(tui / "main.sock"),
            CMUX_MOBILE_ACPMUX_URL="ws://127.0.0.1:1/none", CMUX_MOBILE_PUSH="0",
            CMUX_MOBILE_VIDEO_LANE="0", CMUX_MOBILE_WEBRTC_MEDIA="0",
            CMUX_MOBILE_DEV_PROXY_ONLY="1",
        )
        if args.pair or args.reconnect:
            return supervised(args, bins / "cmux-mobile-host", root, env, owner, mac, port)
        stack.enter_context(service(
            bins / "cmux-mobile-host", root, b"signaling connected",
            CMUX_MOBILE_ACCESS_TOKEN=f"user:{owner}", **env,
        ))
        exercise(args, owner, mac, port)
    print("PASS  Android ↔ Rust host via local relay · ping · 100000 echoed bytes · stub identify v12 · closed")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--serial", required=True)
    parser.add_argument("--avd", required=True)
    parser.add_argument("--adb", default=os.environ.get("ADB", "adb"))
    parser.add_argument("--tag", help="Optional isolated dev-build tag")
    parser.add_argument("--bin-dir", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--reconnect", action="store_true", help="Check trusted reconnect, key mismatch and cleanup")
    mode.add_argument("--pair", action="store_true", help="Check the supervised phone pairing exchange")
    args = parser.parse_args()
    try:
        args.app = package_for(args.tag)
    except ValueError as error:
        parser.error(str(error))
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    os.umask(0o077)
    try:
        run(args)
    except RuntimeError as error:
        sys.exit(str(error))
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        sys.exit("Fixture process or ADB unavailable, interrupted or timed out")


if __name__ == "__main__":
    main()
