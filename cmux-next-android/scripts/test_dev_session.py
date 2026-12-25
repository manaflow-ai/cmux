"""Offline protocol tests for dev_session.py. No adb, network, or credential files are used."""
from __future__ import annotations

import hashlib
from dataclasses import replace
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

MODULE_SPEC = importlib.util.spec_from_file_location(
    "cmux_android_dev_session", Path(__file__).with_name("dev_session.py"))
assert MODULE_SPEC is not None and MODULE_SPEC.loader is not None
MODULE = importlib.util.module_from_spec(MODULE_SPEC)
MODULE_SPEC.loader.exec_module(MODULE)
DRIVER = MODULE.__dict__
Problem = DRIVER["Problem"]
APP = "dev.cmux.android.treview_7"


class FakeDevice:
    def __init__(self, *, emulator=True, user="0"):
        self.emulator = emulator
        self.user = user
        self.shell_calls = []
        self.invoke_calls = []
        self.responses = {}
        self.checked = 0
        self.fail_fifo = False
        self.launched = []

    def installed_digest(self, package, user):
        return "b" * 64

    def launch(self, package):
        self.launched.append(package)

    def check(self):
        self.checked += 1
        return {"kind": "emulator" if self.emulator else "USB"}

    def current_user(self):
        return self.user

    def shell(self, *args, **options):
        self.shell_calls.append((args, options))
        if args[:2] == ("am", "broadcast"):
            command = args[args.index("command") + 1]
            values = self.responses.setdefault(command, [])
            if not values:
                raise AssertionError(f"no fake response for {command}")
            value = values.pop(0)
            return f'Broadcast completed: result=-1, data="cmux.review.v1:{value}"'
        if self.fail_fifo and args[:3] == ("run-as", APP, "test"):
            raise RuntimeError("fixture fifo failure")
        return "uid=fixture"

    def invoke(self, *args, timeout=45, stdin=None):
        self.invoke_calls.append((args, timeout, stdin))
        return b""


class DevSessionTests(unittest.TestCase):
    def setUp(self):
        self.mac = MODULE.VerifiedMac(
            Path("/tmp/review-7.app"), "com.cmuxterm.app.debug.review.7", "review-7",
            Path("/tmp/cmux-debug-review-7.sock"), 42, Path("/tmp/review-7.app/Contents/MacOS/cmux"),
            (1, 2))
        verifier = patch.object(MODULE, "verify_tagged_mac", return_value=self.mac)
        self.verify = verifier.start()
        self.addCleanup(verifier.stop)

    def device(self, *, emulator=True, user="0"):
        return FakeDevice(emulator=emulator, user=user)

    def test_status_preflight_uses_primary_user_and_returns_only_public_enum(self):
        device = self.device()
        device.responses["status"] = ["loading"]
        result = DRIVER["session"](device, APP)
        self.assertEqual(result, {"status": "loading"})
        self.assertEqual(device.checked, 1)
        self.assertIn(("run-as", APP, "id"), [args for args, _ in device.shell_calls])
        self.assertFalse(device.invoke_calls)

    def test_noncanonical_package_and_secondary_user_are_refused(self):
        with self.assertRaisesRegex(Problem, "canonical"):
            DRIVER["session"](self.device(), "dev.cmux.android")
        with self.assertRaisesRegex(Problem, "primary user"):
            DRIVER["session"](self.device(user="10"), APP)

    def test_login_does_not_fetch_credentials_when_already_signed_in(self):
        device = self.device()
        device.responses["status"] = ["signed-in"]
        with patch.object(MODULE, "_sign_in", side_effect=AssertionError("must not sign in")):
            self.assertEqual(DRIVER["session"](device, APP, login=True), {"status": "signed-in"})

    def test_login_on_emulator_uses_agent_profile_and_fifo_payload(self):
        device = self.device(emulator=True)
        device.responses["status"] = ["signed-out"]
        device.responses["login"] = ["ready"]
        device.responses["result"] = ["signed-in"]
        session = {"accessToken": "access-secret", "refreshToken": "refresh-secret"}
        with patch.object(DRIVER["secrets"], "token_hex", return_value="a" * 32), \
                patch.object(MODULE, "_sign_in", return_value=session.copy()) as sign_in:
            result = DRIVER["session"](device, APP, login=True)
        self.assertEqual(result, {"status": "signed-in"})
        sign_in.assert_called_once_with("agent")
        args, timeout, payload = device.invoke_calls[0]
        self.assertEqual(args[:6], ("shell", "-T", "run-as", APP, "sh", "-c"))
        self.assertIn('exec 3<"$1"', args[6])
        self.assertIn('test -p /proc/self/fd/3', args[6])
        self.assertIn('test "$1" -ef /proc/self/fd/3', args[6])
        self.assertIn("cat >/proc/self/fd/3", args[6])
        self.assertEqual(args[7:], ("cmux-review", "cache/cmux-review-" + "a" * 32))
        self.assertEqual(timeout, 15)
        size = int.from_bytes(payload[:4], "big")
        self.assertEqual(json.loads(payload[4:]), session)
        self.assertEqual(size, len(payload[4:]))
        self.assertNotIn("access-secret", args)
        self.assertNotIn("refresh-secret", args)

    def test_login_on_usb_uses_personal_profile_and_never_uses_network_target(self):
        device = self.device(emulator=False)
        device.responses["status"] = ["signed-out"]
        device.responses["login"] = ["refused"]
        with patch.object(MODULE, "_sign_in", return_value={"accessToken": "a", "refreshToken": "r"}) as sign_in:
            with self.assertRaises(Problem):
                DRIVER["session"](device, APP, login=True)
        sign_in.assert_called_once_with("personal")
        self.assertFalse(device.invoke_calls)

    def test_busy_or_refused_review_never_writes_a_fifo(self):
        for value in ("busy", "refused"):
            with self.subTest(value=value):
                device = self.device()
                device.responses["status"] = ["signed-out"]
                device.responses["login"] = [value]
                with patch.object(MODULE, "_sign_in", return_value={"accessToken": "a", "refreshToken": "r"}):
                    with self.assertRaises(Problem):
                        DRIVER["session"](device, APP, login=True)
                self.assertFalse(device.invoke_calls)

    def test_pair_requires_explicit_mac_and_signed_in_phone(self):
        device = self.device()
        device.responses["status"] = ["signed-in"]
        with self.assertRaisesRegex(Problem, "explicit tagged Mac"):
            DRIVER["session"](device, APP, pair=True)
        device = self.device()
        device.responses["status"] = ["signed-out"]
        with tempfile.TemporaryDirectory() as root:
            with self.assertRaisesRegex(Problem, "Sign in"):
                DRIVER["session"](device, APP, pair=True, mac_app=Path(root).resolve())

    def test_pair_checks_same_tag_backend_account_and_phone_match(self):
        device = self.device()
        device.responses["status"] = ["signed-in"]
        device.responses["pair"] = ["ready"]
        device.responses["result"] = ["linked-" + hashlib.sha256(b"phone-1").hexdigest()]
        expected_account = hashlib.sha256(b"user@example.com").hexdigest()
        values = {
            "bundle": "com.cmuxterm.app.debug.review.7",
            "space": "dev:review-7",
            "socket": "/tmp/cmux-debug-review-7.sock",
            "backend": json.dumps({"backend": DRIVER["DEV_BACKEND"]}),
            "account": " User@Example.com ", "mac-id": "mac-1",
            "phones": json.dumps({"paired_connected": 1,
                                   "phones": [{"id": "phone-1", "paired": True, "connected": True}]}),
        }
        with tempfile.TemporaryDirectory() as root, patch.object(MODULE, "_review",
                side_effect=lambda _app, operation, *_args, **_kwargs: values[operation]):
            result = DRIVER["session"](device, APP, pair=True, mac_app=Path(root).resolve())
        self.assertEqual(result, {"status": "linked", "matched": True})
        payload = device.invoke_calls[0][2]
        size = int.from_bytes(payload[:4], "big")
        self.assertEqual(json.loads(payload[4:]), {"macId": "mac-1", "accountSha256": expected_account})
        self.assertEqual(size, len(payload[4:]))

    def test_pair_mismatched_phone_hash_is_refused_without_exposing_identifier(self):
        device = self.device()
        device.responses["status"] = ["signed-in"]
        device.responses["pair"] = ["ready"]
        device.responses["result"] = ["linked-" + hashlib.sha256(b"other-phone").hexdigest()]
        values = {
            "bundle": "com.cmuxterm.app.debug.review.7", "space": "dev:review-7",
            "socket": "/tmp/cmux-debug-review-7.sock",
            "backend": json.dumps({"backend": DRIVER["DEV_BACKEND"]}), "account": "user@example.com",
            "mac-id": "mac-1", "phones": json.dumps({"paired_connected": 1,
                "phones": [{"id": "phone-1", "paired": True, "connected": True}]}),
        }
        with tempfile.TemporaryDirectory() as root, patch.object(MODULE, "_review",
                side_effect=lambda _app, operation, *_args, **_kwargs: values[operation]), \
                patch.object(MODULE.time, "monotonic", side_effect=[0, 0, 0, 26]), self.assertRaisesRegex(Problem, "did not match") as caught:
            DRIVER["session"](device, APP, pair=True, mac_app=Path(root).resolve())
        self.assertNotIn("other-phone", str(caught.exception))

    def test_invalid_broadcast_and_fifo_failures_are_sanitized(self):
        device = self.device()
        device.responses["status"] = ["secret-token"]
        with self.assertRaisesRegex(Problem, "response was invalid") as caught:
            DRIVER["session"](device, APP)
        self.assertNotIn("secret-token", str(caught.exception))
        device.fail_fifo = True
        with self.assertRaisesRegex(Problem, "payload pipe"):
            DRIVER["_payload"](device, APP, "b" * 32, {"accessToken": "a", "refreshToken": "r"})

    def test_payload_size_is_bounded(self):
        with self.assertRaisesRegex(Problem, "too large"):
            DRIVER["_payload"](self.device(), APP, "c" * 32, {"accessToken": "x" * 70000})

    def test_failed_backend_verification_precedes_any_credential_lookup(self):
        device = self.device()
        device.responses = {"status": ["signed-out"], "backend": ["backend-" + "f" * 64]}
        with patch.object(MODULE, "_sign_in", side_effect=AssertionError()), self.assertRaisesRegex(Problem, "backend"):
            MODULE.session(device, APP, login=True, backend="")
        self.assertFalse(device.invoke_calls)

    def test_signed_out_cold_launch_never_touches_credentials(self):
        device = self.device()
        device.responses = {"status": ["signed-out"] * 2, "dial-mode": ["normal"],
                            "backend": ["backend-" + hashlib.sha256(b"").hexdigest()] * 2}
        with patch.object(MODULE, "_sign_in", side_effect=AssertionError()):
            receipt = MODULE.session(device, APP, relaunch=True, backend="", expected_apk="b" * 64)
        self.assertEqual(receipt, {"status": "signed-out", "relaunch": "verified"})
        self.assertEqual(device.launched, [APP])
        self.assertFalse(device.invoke_calls)
        self.assertIn(("am", "force-stop", "--user", "0", APP), [c[0] for c in device.shell_calls])

    def test_signed_in_relaunch_requires_same_challenge_bound_session(self):
        for same in (True, False):
            with self.subTest(same=same):
                device = self.device()
                device.responses = {"status": ["signed-in"] * 2, "proof": ["ready"] * 2, "dial-mode": ["normal"],
                                    "result": ["proof-" + k * 64 + "-none-none-none"
                                               for k in ("c", "c" if same else "d")]}
                with patch.object(MODULE, "_sign_in", side_effect=AssertionError()):
                    if same:
                        receipt = MODULE.session(device, APP, relaunch=True, expected_apk="b" * 64)
                        self.assertEqual(receipt, {"status": "signed-in", "relaunch": "verified"})
                    else:
                        with self.assertRaisesRegex(Problem, "same login"):
                            MODULE.session(device, APP, relaunch=True, expected_apk="b" * 64)
                calls = device.invoke_calls
                self.assertEqual(len(calls), 2)
                self.assertEqual(calls[0][2], calls[1][2])
                challenge = json.loads(calls[0][2][4:])
                self.assertEqual(set(challenge), {"challenge"})
                self.assertEqual(len(challenge["challenge"]), 64)
                self.assertNotIn(challenge["challenge"], str([x[0] for x in calls] + device.shell_calls))

    def test_unknown_routes_wrong_device_and_unproved_scope_fail_closed(self):
        for route, scope, enforce, relay, expected, ok in (
            ("direct", "lan", True, False, "b", True), ("direct", "tailnet", True, False, "b", False),
            ("direct", "unknown", True, False, "b", False), ("direct", "wan", False, True, "b", False),
            ("turntls", "wan", True, True, "b", True), ("turn", "unknown", False, True, "b", True),
            ("httpsrelay", "lan", True, True, "b", True), ("unknown", "lan", False, False, "b", False),
            ("direct", "wan", False, False, "c", False),
        ):
            with self.subTest(route=route, scope=scope):
                device = self.device()
                candidate = "proof-" + "a" * 64 + "-" + "b" * 64 + f"-{route}-{scope}"
                device.responses = {"proof": ["ready"], "result": [candidate]}
                def prove():
                    return MODULE._proof(device, APP, {}, expected * 64, forbid_tailnet=enforce, require_relay=relay)
                if ok:
                    _, safe = prove()
                    self.assertEqual(set(safe), {"route", "scope"})
                    self.assertEqual(safe["scope"], scope)
                else:
                    with self.assertRaises(Problem) as error:
                        prove()
                    self.assertNotIn(candidate, str(error.exception))

    def test_untrusted_fifo_name_cannot_reach_the_shell(self):
        device = self.device()
        for value in ("../x", "-x", "x;id", "d" * 31, "e" * 33):
            with self.assertRaises(Problem):
                MODULE._payload(device, APP, value, {})
        self.assertFalse(device.shell_calls)

    def test_clear_auth_signs_out_through_private_pipe_and_proves_normal_cold_launch(self):
        for current in ("signed-in", "signed-out"):
            device = self.device()
            device.responses = {"status": [current, "signed-out"], "dial-mode": ["normal"],
                                "clear-auth": ["ready"], "result": ["signed-out"]}
            with patch.object(MODULE, "_sign_in", side_effect=AssertionError):
                report = MODULE.session(device, APP, clear_auth=True, expected_apk="b" * 64)
            self.assertEqual(report, {"status": "signed-out", "relaunch": "verified"})
            self.assertEqual(device.launched, [APP])
            self.assertEqual(len(device.invoke_calls), int(current == "signed-in"))
            if device.invoke_calls:
                self.assertEqual(json.loads(device.invoke_calls[0][2][4:]), {"signOutPackage": APP})

    def test_clear_auth_refuses_another_build_or_incompatible_action(self):
        for options in ({"pair": True}, {"login": True}, {"expected_apk": "a" * 64}):
            device = self.device()
            device.responses = {"status": ["signed-in"]}
            with self.assertRaises(Problem):
                MODULE.session(device, APP, clear_auth=True, **options)
            self.assertFalse(device.invoke_calls)
            self.assertFalse(device.launched)

    def test_mac_restart_quits_exact_tag_once_and_uses_background_launch(self):
        new = replace(self.mac, pid=123, socket_identity=(1, 5))
        self.verify.side_effect = [self.mac, new]
        checks = []
        with patch.object(MODULE, "_review") as query, \
                patch.object(MODULE, "_bundle_files", return_value=("unchanged",)), \
                patch.object(MODULE.os, "kill", side_effect=ProcessLookupError) as probe, \
                patch.object(MODULE.subprocess, "run") as launch:
            MODULE.restart_and_verify(APP, [(self.mac, checks.append), (self.mac, checks.append)])
        self.assertEqual(checks, [new, new])
        query.assert_called_once_with(self.mac.app, "quit", str(self.mac.socket))
        probe.assert_called_once_with(self.mac.pid, 0)
        self.assertEqual(launch.call_args.args[0],
                         ["/usr/bin/open", "-g", "--env", "CMUX_NEXT_NO_ACTIVATE=1", str(self.mac.app)])

    def test_changed_mac_or_missing_targets_cannot_be_restarted(self):
        other = replace(self.mac, pid=123)
        with patch.object(MODULE, "_review") as query, patch.object(MODULE.subprocess, "run") as launch:
            for checks in ([], [(self.mac, None), (other, None)], [(other, None)]):
                with self.assertRaises(Problem):
                    MODULE.restart_and_verify(APP, checks)
            query.assert_not_called()
            launch.assert_not_called()

    def test_restart_checks_observe_restored_link_instead_of_pairing_again(self):
        new = replace(self.mac, pid=123)
        phone = "e" * 64
        proof = "proof-" + "d" * 64 + "-" + phone + "-direct-lan"
        device = self.device()
        device.responses = {"status": ["signed-in"] * 2, "pair": ["ready"], "proof": ["ready"] * 3,
                            "dial-mode": ["normal"], "result": ["linked-" + phone, proof, proof, proof]}
        checks = []
        with patch.object(MODULE, "_pairing", side_effect=[
                ("mac", "account", self.mac), ("mac", "account", self.mac), ("mac", "account", new),
        ]), patch.object(MODULE, "_confirmed", return_value=True):
            report = MODULE.session(device, APP, pair=True, mac_app=self.mac.app, restart_checks=checks,
                                    expected_apk="b" * 64)
            self.assertNotIn("afterMacRestart", report)
            checks[0][1](new)
        self.assertEqual(report["afterMacRestart"], {"route": "DIRECT", "scope": "lan"})
        self.assertEqual(len(device.invoke_calls), 4)
        self.assertNotIn(phone, str(report))

    def test_approval_must_show_the_matching_request_before_linking(self):
        phone = "e" * 64
        for reports, matches, allowed in (
            (["waiting-" + phone, "linked-" + phone], True, True),
            (["linked-" + phone], True, False),
            (["waiting-" + phone, "linked-" + "a" * 64], True, False),
            (["waiting-" + phone, "linked-" + phone], False, False),
        ):
            device = self.device()
            device.responses = {"pair-first": ["ready"], "result": reports.copy()}
            with patch.object(MODULE, "_allow_prompt", return_value=matches), patch.object(MODULE.time, "sleep"), \
                    patch("builtins.print") as report:
                def exchange():
                    return MODULE._exchange(device, APP, "pair-first", {}, approval_mac=self.mac)
                if allowed:
                    self.assertEqual(exchange(), "linked-" + phone)
                else:
                    with self.assertRaises(Problem):
                        exchange()
                self.assertNotIn(phone, str(report.call_args_list))

    def test_relay_proof_and_restore_observe_same_device_and_login(self):
        phone = "e" * 64
        proof = "proof-" + "d" * 64 + "-" + phone + "-"
        for relay, passes in (("turn-wan", True), ("direct-lan", False)):
            device = self.device()
            device.responses = {"status": ["signed-in"] * 3, "pair": ["ready"], "proof": ["ready"] * 3,
                                "dial-mode": ["relay", "normal"],
                                "result": ["linked-" + phone, proof + "direct-lan", proof + relay, proof + "direct-wan"]}
            with patch.object(MODULE, "_pairing", return_value=("mac", "f" * 64, self.mac)), \
                    patch.object(MODULE, "_confirmed", return_value=True):
                def attempt():
                    return MODULE.session(device, APP, pair=True, mac_app=self.mac.app,
                                          relay_check=True, expected_apk="b" * 64)
                if passes:
                    receipt = attempt()
                    self.assertEqual(receipt["relayLink"], {"route": "TURN", "scope": "wan"})
                    self.assertEqual(receipt["restoredLink"], {"route": "DIRECT", "scope": "wan"})
                    self.assertNotIn(phone, str(receipt))
                else:
                    with self.assertRaisesRegex(Problem, "relayed"):
                        attempt()
                self.assertEqual(device.launched, [APP, APP])
                self.assertEqual(device.responses["dial-mode"], [])
                ops = [args for args, _ in device.shell_calls]
                self.assertEqual(ops.count(("run-as", APP, "touch", "files/cmux-review-relay-once")), 1)
                self.assertIn(("run-as", APP, "rm", "-f", "files/cmux-review-relay-once"), ops)

    def test_pair_and_login_pin_mac_before_auth_and_both_sides_of_confirmation(self):
        values = {"backend": json.dumps({"backend": MODULE.DEV_BACKEND}), "account": "fixture",
                  "mac-id": "fixture-mac", "phones": json.dumps({"phones": [
                      {"paired": True, "connected": True, "id": "fixture-phone"}]})}
        for phase in (2, 3, 4, 5, 6):
            with self.subTest(check=phase):
                device = self.device()
                device.responses = {"status": ["signed-out"], "login": ["ready"], "pair": ["ready"],
                                    "result": ["signed-in", "linked-" + hashlib.sha256(b"fixture-phone").hexdigest()]}
                changed = replace(self.mac, pid=64) if phase % 2 else replace(self.mac, socket_identity=(1, 123))
                self.verify.side_effect = [self.mac] * (phase - 1) + [changed]
                with patch.object(MODULE, "_review", side_effect=lambda _, op, socket: values[op]), \
                        patch.object(MODULE, "_sign_in", return_value={"accessToken": "a", "refreshToken": "b"}) as sign_in:
                    if phase <= 5:
                        with self.assertRaisesRegex(Problem, "changed"):
                            MODULE.session(device, APP, pair=True, login=True, mac_app=self.mac.app)
                    else:
                        self.assertEqual(MODULE.session(device, APP, pair=True, login=True, mac_app=self.mac.app),
                                         {"status": "linked", "matched": True})
                self.assertEqual(len(device.invoke_calls), min(phase - 2, 2))
                if phase == 2:
                    sign_in.assert_not_called()

    def test_user_switch_between_fifo_check_and_write_cancels_handoff(self):
        device = self.device()
        with patch.object(device, "current_user", side_effect=["0", "10"]), self.assertRaisesRegex(Problem, "user changed"):
            MODULE._payload(device, APP, "a" * 32, {"accessToken": "a"})
        self.assertFalse(device.invoke_calls)

    def test_resolver_profile_must_match_requested_target(self):
        with tempfile.TemporaryDirectory() as directory:
            resolver = Path(directory, "resolver.sh")
            resolver.write_text("cmux_dev_secrets_load() { CMUX_DEV_AUTH_PROFILE=agent; "
                                "CMUX_UITEST_STACK_EMAIL=fixture; CMUX_UITEST_STACK_PASSWORD=fixture; }\n")
            with patch.object(MODULE, "SECRETS", resolver), patch.object(MODULE, "SIGNIN", resolver):
                with self.assertRaisesRegex(Problem, "unavailable"):
                    MODULE._credentials("personal")
                self.assertEqual(MODULE._credentials("agent"), ("fixture", "fixture"))


if __name__ == "__main__":
    unittest.main()
