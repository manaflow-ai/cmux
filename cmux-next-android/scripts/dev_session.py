#!/usr/bin/env python3
"""Securely sign in or pair a tagged Android debug build through its review FIFO.

This module deliberately has no CLI and never writes a credential or pairing
file. ``session`` expects a ``dev_device.Target`` that the caller selected and
verified, plus the canonical tagged application id. Status is read with a
registered broadcast. Login and pairing hand a length-prefixed JSON payload to
the app over a FIFO in its ``run-as`` sandbox. Credentials are loaded through
the repository's shell resolver and the staging sign-in helper using captured
Python pipes. No secret is placed in an adb argument, environment, exception,
or return value.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import subprocess
import sys
import time
from collections.abc import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
from dev_device import Problem, Target, tool_environment
from dev_mac import VerifiedMac, verify_tagged_mac
from dev_target import NAMESPACE, package_for

ROOT = Path(__file__).resolve().parents[2]
SECRETS = ROOT / "scripts/lib/dev-secrets.sh"
SIGNIN = ROOT / "scripts/cmux-next/dev-signin-token.py"
REVIEW_MAC = ROOT / "cmux-next-ios/scripts/review_mac.py"
DEV_BACKEND = "https://cmux-api-development.debussy.workers.dev"
REVIEW_ACTION = re.compile(r"^dev\.cmux\.android\.t[a-z0-9_]+$")
REVIEW_DATA = re.compile(r'^cmux\.review\.v1:([a-z0-9-]+)$')
PHONE_HASH = re.compile(r"^[0-9a-f]{64}$")
PROOF = re.compile(r"proof-([0-9a-f]{64})-(?:none-none-none|([0-9a-f]{64})-"
                   r"(direct|turn|turntls|httpsrelay)-(lan|wan|tailnet|unknown))")
MAX_PAYLOAD = 65536
TIMEOUT = 120.0
POLL = 1.0


def _package(package: str) -> str:
    if not isinstance(package, str) or not REVIEW_ACTION.fullmatch(package):
        raise Problem("Use the canonical tagged Android debug package.")
    try:
        if package != package_for(package.removeprefix(NAMESPACE + ".t").replace("_", "-")):
            raise ValueError()
    except ValueError:
        raise Problem("Use the canonical tagged Android debug package.") from None
    return package


def _response(raw: str, expected: set[str]) -> str:
    # adb's broadcast output is intentionally treated as an opaque protocol.
    # Never include it in an exception because it can contain intent data.
    result = re.search(r"(?:^|\s)result=(-?\d+)(?:,|\s|$)", raw)
    data = re.search(r'data="([^"]*)"', raw)
    if not result or result.group(1) != "-1" or not data:
        raise Problem("Android review response was invalid.")
    match = REVIEW_DATA.fullmatch(data.group(1))
    value = match.group(1) if match else ""
    prefix, _, suffix = value.partition("-")
    accepted = (value in expected - {"proof", "linked", "waiting"} or
                ("proof" in expected and PROOF.fullmatch(value)) or
                (prefix in expected & {"linked", "waiting"} and PHONE_HASH.fullmatch(suffix)))
    if not match or not accepted:
        raise Problem("Android review response was invalid.")
    return value


def _broadcast(device: Target, package: str, command_name: str, nonce: str | None = None,
               expected: set[str] | None = None) -> str:
    args = ["am", "broadcast", "--user", "current", "--receiver-registered-only",
            "-a", f"{package}.DEBUG_REVIEW", "-p", package, "--es", "command", command_name]
    if nonce is not None:
        args.extend(["--es", "nonce", nonce])
    try:
        raw = device.shell(*args, timeout=15)
    except Exception:
        raise Problem("Android review request failed.") from None
    return _response(raw, expected or {"loading", "signed-in", "signed-out", "demo"})


def _preflight(device: Target, package: str) -> None:
    _package(package)
    try:
        device.check()
        if device.current_user() != "0":
            raise Problem("Android review requires the primary user.")
        device.shell("run-as", package, "id", timeout=15)
    except Problem:
        raise
    except Exception:
        raise Problem("Android review preflight failed.") from None


def _credentials(profile: str) -> tuple[str, str]:
    if profile not in ("personal", "agent"):
        raise Problem("Android review auth profile is invalid.")
    if not SECRETS.is_file() or not SIGNIN.is_file():
        raise Problem("Android review sign-in helpers are unavailable.")
    # Let the repository helper resolve the profile from its configured secret
    # store.  Do not copy credential-shaped environment variables into the
    # child process even when a caller happens to have them exported.
    env = {"HOME": os.environ.get("HOME", ""), "PATH": os.environ.get("PATH", os.defpath)}
    # The resolver returns either profile in the same pair of shell variables.
    # Its original source variables may have been unset after resolution.
    script = (
        f"set -e; source {shlex.quote(str(SECRETS))}; "
        f"cmux_dev_secrets_load --profile {profile} >/dev/null; "
        f"test \"$CMUX_DEV_AUTH_PROFILE\" = {profile}; "
        "printf '%s\\0%s\\0' \"$CMUX_UITEST_STACK_EMAIL\" \"$CMUX_UITEST_STACK_PASSWORD\""
    )
    try:
        result = subprocess.run(["bash", "-c", script], env=env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        raise Problem("Android review credentials are unavailable.") from None
    if result.returncode:
        raise Problem("Android review credentials are unavailable.")
    fields = result.stdout.split(b"\0")
    if len(fields) != 3 or not fields[0] or not fields[1]:
        raise Problem("Android review credentials are unavailable.")
    try:
        return fields[0].decode(), fields[1].decode()
    except UnicodeDecodeError:
        raise Problem("Android review credentials are unavailable.") from None


def _sign_in(profile: str) -> dict[str, str]:
    email, password = _credentials(profile)
    try:
        spec = importlib.util.spec_from_file_location("cmux_dev_signin_token", SIGNIN)
        if spec is None or spec.loader is None:
            raise RuntimeError()
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        result = module.sign_in(email, password, backend="staging")
    except (Exception, SystemExit):
        raise Problem("Android review sign-in failed.") from None
    if not isinstance(result, dict) or set(result) != {"accessToken", "refreshToken"} or any(
            not isinstance(result[key], str) or not result[key] for key in result):
        raise Problem("Android review sign-in failed.")
    return result


def _payload(device: Target, package: str, nonce: str, values: dict[str, str]) -> None:
    _package(package)
    if not re.fullmatch(r"[a-f0-9]{32}", nonce):
        raise Problem("Invalid Android review request.")
    encoded = json.dumps(values, separators=(",", ":"), sort_keys=True).encode()
    if len(encoded) > MAX_PAYLOAD:
        raise Problem("Android review payload is too large.")
    if device.current_user() != "0":
        raise Problem("Android user changed before the handoff.")
    device.check()
    fifo = f"cache/cmux-review-{nonce}"
    try:
        device.shell("run-as", package, "test", "-p", fifo, timeout=15)
        body = len(encoded).to_bytes(4, "big") + encoded
        if device.current_user() != "0":
            raise Problem("Android user changed before the handoff.")
        # Android's toybox advertises conv=nocreat but rejects it on some
        # releases. Pin the existing pipe read-only, verify the open inode
        # and redirect to that descriptor. A timeout/unlink cannot turn the
        # handoff into a regular file, even between the test and the write.
        writer = ('test ! -L "$1" && exec 3<"$1" && test -p /proc/self/fd/3 && '
                  'test "$1" -ef /proc/self/fd/3 && cat >/proc/self/fd/3')
        device.invoke("shell", "-T", "run-as", package, "sh", "-c", shlex.quote(writer),
                      "cmux-review", fifo, stdin=body, timeout=15)
    except Problem:
        raise
    except Exception:
        raise Problem("Android review payload pipe is unavailable.") from None


def _review(mac_app: Path, operation: str, socket: str | None = None) -> str:
    if (not isinstance(mac_app, Path) or not mac_app.is_absolute() or not mac_app.is_dir()
            or not REVIEW_MAC.is_file()):
        raise Problem("Tagged Mac review tooling is unavailable.")
    target = socket or str(mac_app)
    try:
        result = subprocess.run([sys.executable, "-IB", str(REVIEW_MAC), operation, target, "--timeout", "12"],
                                capture_output=True, text=True, stdin=subprocess.DEVNULL,
                                env=tool_environment(), timeout=25)
    except (OSError, UnicodeError, subprocess.SubprocessError):
        raise Problem("Tagged Mac review query failed.") from None
    if result.returncode:
        raise Problem("Tagged Mac review query failed. Check its sign-in and Mobile settings.")
    return result.stdout.strip()


def _recheck(mac: VerifiedMac, package: str) -> None:
    if verify_tagged_mac(mac.app, package) != mac:
        raise Problem("The selected Mac app or its control socket changed. Retry the review.")


def _pairing(mac_app: Path, package: str, origin: str = DEV_BACKEND) -> tuple[str, str, VerifiedMac]:
    mac = verify_tagged_mac(mac_app, package)
    socket = str(mac.socket)
    try:
        backend = json.loads(_review(mac_app, "backend", socket))
    except (json.JSONDecodeError, TypeError):
        raise Problem("The selected Mac app backend is invalid.") from None
    if not isinstance(backend, dict) or backend.get("backend") != origin or backend.get("cloud_unavailable"):
        raise Problem("The selected Mac app must use the matching development backend.")
    account = _review(mac_app, "account", socket).strip().lower()
    if not account:
        raise Problem("The selected Mac app is not signed in.")
    mac_id = _review(mac_app, "mac-id", socket)
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,128}", mac_id):
        raise Problem("The selected Mac app has no Mac identity.")
    _recheck(mac, package)
    return mac_id, hashlib.sha256(account.encode()).hexdigest(), mac


def _confirmed(mac: VerifiedMac, package: str, phone_hash: str) -> bool:
    # Do this after the real pairing handshake. The phone list before Allow
    # cannot prove a first-time connection.
    try:
        _recheck(mac, package)
        rows = json.loads(_review(mac.app, "phones", str(mac.socket)))["phones"]
        _recheck(mac, package)
        if not isinstance(rows, list):
            raise Problem("The selected Mac app phone list is invalid.")
        return any(isinstance(row, dict) and row.get("paired") is True and row.get("connected") is True
                   and isinstance(row.get("id"), str) and row["id"]
                   and hashlib.sha256(row["id"].encode()).hexdigest() == phone_hash for row in rows)
    except (json.JSONDecodeError, KeyError, TypeError):
        raise Problem("The selected Mac app phone list is invalid.") from None


def _allow_prompt(mac: VerifiedMac, package: str, phone_hash: str) -> bool:
    """Observe the selected Mac's matching prompt. Never approve or emit phone identifiers."""
    _recheck(mac, package)
    try:
        spec = importlib.util.spec_from_file_location("cmux_review_prompt", REVIEW_MAC)
        if not spec or not spec.loader:
            raise ValueError()
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        sock = str(mac.socket)
        rows = module.status(sock).get("pending") or []
        ids = {item["id"].lower() for item in rows
               if isinstance(item, dict) and isinstance(item.get("id"), str) and item["id"]
               and hashlib.sha256(item["id"].encode()).hexdigest() == phone_hash}
        state = module.allow_state(sock, ids) if ids else {}
        prompt, request = state.get("prompt"), state.get("request")
        name = re.search(r"“[^”]+”", request) if isinstance(request, str) else None
        matched = (state.get("state") == "waiting" and isinstance(prompt, str)
                   and name is not None and name.group(0) in prompt)
    except (Exception, SystemExit):
        raise Problem("Could not inspect the selected Mac's pairing prompt.") from None
    _recheck(mac, package)
    return matched


def _exchange(device: Target, package: str, action: str, values: dict[str, str],
              *, approval_mac: VerifiedMac | None = None) -> str:
    expected = {"login": "signed-in", "clear-auth": "signed-out",
                "pair": "linked", "pair-first": "linked", "proof": "proof"}[action]
    if (action == "pair-first") != bool(approval_mac):
        raise Problem("Approval verification needs the matching Mac.")
    nonce = secrets.token_hex(16)
    if not re.fullmatch(r"[a-f0-9]{32}", nonce):
        raise Problem("Android review nonce generation failed.")
    ready = _broadcast(device, package, action, nonce, {"ready", "refused", "busy"})
    if ready != "ready":
        raise Problem("The selected app is busy or refused this action. Check its active account and lock.")
    _payload(device, package, nonce, values)
    deadline = time.monotonic() + (610 if approval_mac else TIMEOUT)
    observed = None
    while True:
        replies = {"pending", expected, "failed", "refused"}
        if approval_mac:
            replies.add("waiting")
        result = _broadcast(device, package, "result", nonce, replies)
        if result in ("failed", "refused"):
            raise Problem("Android review did not complete. Verify the active account, selected team and connectivity.")
        if result.startswith("waiting-"):
            phone = result.removeprefix("waiting-")
            if observed and observed != phone:
                raise Problem("The device changed during approval.")
            if not observed and _allow_prompt(approval_mac, package, phone):
                observed = phone
                print("The tagged Mac is showing this phone's pairing prompt. Choose Allow there to continue.",
                      file=sys.stderr, flush=True)
        elif result != "pending":
            if approval_mac and (not observed or result != "linked-" + observed):
                raise Problem("No matching Allow prompt was verified. Use an unpaired device and an approval-first Mac.")
            return result
        if time.monotonic() >= deadline:
            raise Problem("Timed out waiting for the app's review receipt.")
        time.sleep(POLL)


def _ready(device: Target, package: str) -> str:
    """A cold launch may return before Compose has registered the receiver."""
    deadline = time.monotonic() + 35
    while True:
        try:
            status = _broadcast(device, package, "status")
            if status in ("signed-in", "signed-out"):
                return status
        except Problem:
            pass
        if time.monotonic() >= deadline:
            raise Problem("Unlock the selected device and wait for the regular tagged app to load.")
        time.sleep(.5)


def _verify_backend(device: Target, package: str, origin: str) -> None:
    expected = "backend-" + hashlib.sha256(origin.encode()).hexdigest()
    try:
        _broadcast(device, package, "backend", expected={expected})
    except Problem:
        raise Problem("The running app did not confirm the selected development backend.") from None


def _proof(device: Target, package: str, values: dict[str, str], phone: str | None,
           *, forbid_tailnet: bool, require_relay: bool) -> tuple[str, dict[str, str]]:
    receipt = PROOF.fullmatch(_exchange(device, package, "proof", values))
    if not receipt or receipt[2] != phone:
        raise Problem("The app could not prove the same login and device.")
    if phone is None:
        return receipt[1], {}
    path, scope = receipt[3], receipt[4]
    if forbid_tailnet and scope not in ("lan", "wan"):
        raise Problem("Could not prove a link outside the tailnet.")
    if require_relay and path not in ("turn", "turntls", "httpsrelay"):
        raise Problem("A relayed connection was required.")
    routes = {"direct": "DIRECT", "turn": "TURN", "turntls": "TURN_TLS", "httpsrelay": "HTTPS_RELAY"}
    return receipt[1], {"route": routes[path], "scope": scope}


def _cold_launch(device: Target, package: str, apk: str, status: str,
                 backend: str | None, *, relay=False) -> None:
    """A one-launch relay override is consumed by the tagged debug build only."""
    _preflight(device, package)
    if device.installed_digest(package, "0") != apk:
        raise Problem("Installed app changed before the cold launch.")
    marker = "files/cmux-review-relay-once"
    device.shell("am", "force-stop", "--user", "0", package, timeout=30)
    _preflight(device, package)
    if relay:
        device.shell("run-as", package, "mkdir", "-p", "files")
        device.shell("run-as", package, "touch", marker)
    try:
        device.launch(package)
        if _ready(device, package) != status or device.installed_digest(package, "0") != apk:
            raise Problem("The same app and session did not return on a normal cold launch.")
        if backend is not None:
            _verify_backend(device, package, backend)
        _broadcast(device, package, "dial-mode", expected={"relay" if relay else "normal"})
    finally:
        if relay and device.current_user() == "0" and device.installed_digest(package, "0") == apk:
            device.shell("run-as", package, "rm", "-f", marker)


RestartCheck = tuple[VerifiedMac, Callable[[VerifiedMac], None]]


def _bundle_files(mac: VerifiedMac) -> tuple:
    """Pin the known executable and Info.plist across a requested app restart."""
    try:
        files = (mac.app, mac.app / "Contents/Info.plist", mac.executable)
        if any(item.is_symlink() for item in files):
            raise Problem("The tagged Mac app changed before its restart.")
        return tuple((s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns) for s in map(Path.stat, files))
    except OSError:
        raise Problem("The tagged Mac build is unavailable.") from None


def restart_and_verify(package: str, checks: list[RestartCheck]) -> None:
    """Opt-in restart of the verified dev build, once for all chosen phones."""
    if not checks or any(mac != checks[0][0] for mac, _ in checks):
        raise Problem("All phones must be linked to the same running tagged Mac build.")
    mac = checks[0][0]
    _package(package)
    _recheck(mac, package)
    original = _bundle_files(mac)
    _review(mac.app, "quit", str(mac.socket))  # quitKeepSessions, never force quit
    deadline = time.monotonic() + 60
    while True:
        try:
            os.kill(mac.pid, 0)  # existence check, no signal
        except ProcessLookupError:
            break
        except OSError:
            raise Problem("Could not verify the tagged Mac app exited.") from None
        if time.monotonic() >= deadline:
            raise Problem("The tagged app has not finished quitting. No launch attempted.")
        time.sleep(.5)
    if _bundle_files(mac) != original:
        raise Problem("The tagged Mac app changed while quitting. No launch attempted.")
    try:
        subprocess.run(["/usr/bin/open", "-g", "--env", "CMUX_NEXT_NO_ACTIVATE=1", str(mac.app)],
                       check=True, timeout=30, stdin=subprocess.DEVNULL, capture_output=True, env=tool_environment())
    except (OSError, subprocess.SubprocessError):
        raise Problem("Could not restart the selected tagged Mac build in the background.") from None
    deadline = time.monotonic() + 120
    while True:
        try:
            new = verify_tagged_mac(mac.app, package)
        except Problem:
            if time.monotonic() < deadline:
                time.sleep(POLL)
                continue
            raise Problem("The tagged Mac control socket did not return after restart.") from None
        if (new.pid == mac.pid or new.executable != mac.executable or new.app != mac.app
                or new.bundle_id != mac.bundle_id or _bundle_files(new) != original):
            raise Problem("The restarted Mac build identity does not match.")
        break
    for _, verify in checks:
        verify(new)


def session(device: Target, package: str, *, login: bool = False, pair: bool = False,
            mac_app: Path | None = None, backend: str | None = None, mac_backend: str = DEV_BACKEND,
            relaunch: bool = False, forbid_tailnet: bool = False, require_relay: bool = False,
            relay_check: bool = False, approve_first: bool = False,
            expected_apk: str | None = None, clear_auth: bool = False,
            restart_checks: list[RestartCheck] | None = None) -> dict[str, object]:
    """Read the foreground app's public state or request a staging session or a verified connection."""
    _preflight(device, package)
    if clear_auth and (login or pair):
        raise Problem("Sign-out cannot be combined with sign-in or pairing.")
    if restart_checks is not None and not pair:
        raise Problem("Verify pairing before restarting a Mac.")
    if pair and mac_app is None:
        raise Problem("Pairing requires an explicit tagged Mac app.")
    if (forbid_tailnet or require_relay or relay_check) and not pair:
        raise Problem("A route check requires pairing.")
    if approve_first and not pair:
        raise Problem("First-pair verification requires an explicit tagged Mac.")
    relaunch = relaunch or relay_check or approve_first or clear_auth or restart_checks is not None
    if relaunch and not PHONE_HASH.fullmatch(expected_apk or ""):
        raise Problem("A cold relaunch requires a verified APK.")
    status = _ready(device, package) if backend is not None or relaunch else _broadcast(device, package, "status")
    if backend is not None:
        _verify_backend(device, package, backend)
    if not login and not pair and not relaunch:
        return {"status": status}
    deadline = time.monotonic() + 20
    while status == "loading" and time.monotonic() < deadline:
        time.sleep(POLL)
        status = _broadcast(device, package, "status")
    if status not in ("signed-out", "signed-in"):
        raise Problem("Open the normal app and wait until it finishes loading.")
    if clear_auth and status == "signed-in":
        if device.installed_digest(package, "0") != expected_apk:
            raise Problem("The tagged app changed. No sign-out attempted.")
        status = _exchange(device, package, "clear-auth", {"signOutPackage": package})
        if status != "signed-out":
            raise Problem("The tagged app did not confirm sign-out.")
    if pair and not login and status != "signed-in":
        raise Problem("Sign in to the tagged app before pairing.")
    # Check the intended Mac before touching the phone's session or the credential resolver.
    if pair:
        mac_id, account, mac = _pairing(mac_app, package, mac_backend)
    if login and status == "signed-out":
        values = _sign_in("agent" if device.emulator else "personal")
        try:
            status = _exchange(device, package, "login", values)
        finally:
            values.clear()
    receipt: dict[str, object] = {"status": status}
    expected = None
    proof_values = {"challenge": secrets.token_hex(32)}
    if pair:
        _recheck(mac, package)
        pairing = {"macId": mac_id, "accountSha256": account}
        if approve_first:
            result = _exchange(device, package, "pair-first", pairing, approval_mac=mac)
            receipt["approvalPrompt"] = "verified"
        else:
            result = _exchange(device, package, "pair", pairing)
        expected = result.removeprefix("linked-")
        if not PHONE_HASH.fullmatch(expected):
            raise Problem("Android review pairing response was invalid.")
        deadline = time.monotonic() + 25
        while not _confirmed(mac, package, expected):
            if time.monotonic() >= deadline:
                raise Problem("Android review pairing did not match a connected paired phone.")
            time.sleep(POLL)
        proof_values.update(macId=mac_id, accountSha256=account)
        receipt.update(status="linked", matched=True)
    if status == "signed-in" and (relaunch or forbid_tailnet or require_relay or (pair and backend is not None)):
        before, route = _proof(device, package, proof_values, expected,
                               forbid_tailnet=forbid_tailnet, require_relay=require_relay)
        receipt.update(route)
    if relaunch:
        try:
            if relay_check:
                _cold_launch(device, package, expected_apk, status, backend, relay=True)
                again, route = _proof(device, package, proof_values, expected,
                                      forbid_tailnet=forbid_tailnet, require_relay=True)
                if not secrets.compare_digest(before, again) or not _confirmed(mac, package, expected):
                    raise Problem("The relay-only launch did not restore the same paired session.")
                receipt["relayLink"] = route
        finally:
            # Restore ordinary routing even when the relay-only proof failed.
            _cold_launch(device, package, expected_apk, status, backend)
        if status == "signed-in":
            after, route = _proof(device, package, proof_values, expected,
                                  forbid_tailnet=forbid_tailnet, require_relay=require_relay)
            if not secrets.compare_digest(before, after):
                raise Problem("The app did not restore the same login and team.")
            if pair:
                if (_pairing(mac_app, package, mac_backend) != (mac_id, account, mac)
                        or not _confirmed(mac, package, expected)):
                    raise Problem("The same tagged Mac did not confirm the restored link.")
                receipt["restoredLink"] = route
        receipt["relaunch"] = "verified"
    if restart_checks is not None:
        def restored(restarted: VerifiedMac):
            _preflight(device, package)
            if device.installed_digest(package, "0") != expected_apk:
                raise Problem("The Android app changed during the Mac restart.")
            # Only observe the normal reconnect. Never call connect or send a
            # second pairing request to make a restart appear successful.
            deadline = time.monotonic() + 120
            while not _confirmed(restarted, package, expected):
                if time.monotonic() >= deadline:
                    raise Problem("This phone did not reconnect after the tagged Mac restart.")
                time.sleep(POLL)
            if _pairing(mac_app, package, mac_backend) != (mac_id, account, restarted):
                raise Problem("The Mac, account or backend changed when the app restarted.")
            after, route = _proof(device, package, proof_values, expected,
                                  forbid_tailnet=forbid_tailnet, require_relay=require_relay)
            if not secrets.compare_digest(before, after) or not _confirmed(restarted, package, expected):
                raise Problem("The phone did not restore its original session after the Mac restart.")
            receipt["afterMacRestart"] = route

        restart_checks.append((mac, restored))
    return receipt
