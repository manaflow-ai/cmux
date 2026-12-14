#!/usr/bin/env python3
"""The cmux sign-in walk (accounts probe flow=cmux-sign-in): the launcher's arguments reach the probe, and a secret
is typed only on a cmux HTTPS origin."""
from __future__ import annotations

import argparse
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


PROBE = load("accounts_cmux_signin_probe", "scripts/measure/accounts-cmux-signin-probe.py")
LAUNCH = load("accounts_nightly_launch_signin", "scripts/measure/accounts-nightly-launch.py")


def omnibar(url):
    return [{"role": "group", "id": "bar", "identifier": PROBE.base.OMNIBAR,
             "children": [{"role": "text_field", "id": "f", "value": url}]}]


class CmuxSignInProbeTests(unittest.TestCase):
    def test_each_phase_command_is_accepted_and_runs_its_phase(self):
        for phase in ("first", "relaunch"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as folder:
                command = LAUNCH.probe_command(Path(folder), 123, "/tmp/private.sock", folder, None, phase)
                self.assertTrue(command[1].endswith("accounts-cmux-signin-probe.py"))
                ran = []
                def first(self):
                    ran.append("first"); self.record("first", "ok")
                def relaunch(self):
                    ran.append("relaunch"); self.record("relaunch", "ok")
                with mock.patch.object(PROBE.SignInProbe, "first", first), \
                        mock.patch.object(PROBE.SignInProbe, "relaunch", relaunch), \
                        mock.patch.object(PROBE.base, "ComputerUse"), \
                        mock.patch("plistlib.load", return_value={}), \
                        mock.patch("builtins.open", mock.mock_open()), mock.patch("builtins.print"):
                    PROBE.main(command[2:])
                self.assertEqual(ran, [phase])

    def test_github_flow_command_is_unchanged(self):
        command = LAUNCH.probe_command(Path("/a"), 1, "/s", "/o", "nightly")
        self.assertTrue(command[1].endswith("accounts-nightly-probe.py"))
        self.assertNotIn("--phase", command)

    def test_secret_goes_only_to_a_cmux_https_origin(self):
        for url in ("https://cmux.com/handler/sign-in", "https://www.cmux.com/x", "https://auth.cmux.dev/sign-in"):
            with self.subTest(url=url):
                self.assertIsNotNone(PROBE.cmux_origin(list(PROBE.base.flatten(omnibar(url)[0]))))
        for url in ("https://cmux.com.evil.example/", "https://evilcmux.com/", "https://user@cmux.com/",
                    "https://cmux.com:8443/"):
            with self.subTest(url=url), self.assertRaises(PROBE.ProbeError):
                PROBE.cmux_origin(list(PROBE.base.flatten(omnibar(url)[0])))


FRAME = {"x": 0, "y": 0, "width": 10, "height": 10}


def node(role, nid, **extra):
    return dict({"role": role, "id": nid, "frame": FRAME}, **extra)


class FakeWorld:
    """Windows of the probe PID as accessibility trees; clicks move the walk on. Secrets land in `typed`."""

    def __init__(self, email="walker@example.com"):
        self.email = email
        self.windows = {}
        self.clicks = []
        self.typed = []
        self.omnibar_focused = False
        self.on_click = {}

    def call(self, tool, **kw):
        if tool == "list_windows":
            return {"windows": [{"window_id": w, "pid": 7, "on_screen": True} for w in self.windows]}, []
        if tool == "get_ui_tree":
            return {"root": node("window", "root", children=self.windows[kw["window_id"]]())}, []
        if tool == "click":
            self.clicks.append((kw["window_id"], kw["element_id"]))
            action = self.on_click.get(kw["element_id"])
            if action:
                action()
            return {}, []
        if tool == "set_value":
            self.typed.append((kw["window_id"], kw["element_id"], kw["value"]))
            return {}, []
        raise AssertionError("unexpected CU tool " + tool)


def omnibar_tree(url):
    return node("group", "bar", identifier=PROBE.base.OMNIBAR, children=[node("text_field", "omni", value=url)])


class FakeProbe(PROBE.SignInProbe):
    def screenshot(self, window, name):
        if window in self.sensitive:
            raise PROBE.ProbeError("Refusing capture of populated authentication form")
        return name


class SignInWalkTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        for target in (PROBE.time, PROBE.base.time):
            patcher = mock.patch.object(target, "sleep", lambda _s: None)
            patcher.start()
            self.addCleanup(patcher.stop)
        env = mock.patch.dict(PROBE.os.environ, {"CMUX_UITEST_STACK_EMAIL": "walker@example.com",
                                                 "CMUX_UITEST_STACK_PASSWORD": "pw-secret"})
        env.start()
        self.addCleanup(env.stop)
        self.world = FakeWorld()
        self.probe = FakeProbe(argparse.Namespace(out=self.folder.name, pid=7))
        self.probe.cu = self.world
        self.probe.sensitive = set()
        self.signed_in = False

    def accounts(self):
        if self.signed_in:
            return [node("button", "out", name="Sign Out", identifier=PROBE.SIGN_OUT_ID),
                    node("static_text", "who", name="walker@example.com")]
        return [node("button", "in", name="Sign In to cmux", identifier=PROBE.SIGN_IN_ID)]

    def hosted(self, elided=True, origin="cmux.com/handler/sign-in"):
        def tree():
            shown = origin if elided and not self.world.omnibar_focused else "https://" + origin
            return [omnibar_tree(shown), node("text_field", "email", name="Email"),
                    node("secure_text_field", "pw", name="Password"), node("button", "submit", name="Sign In")]
        return tree

    def open_hosted(self, **kw):
        def opened():
            self.world.windows[2] = self.hosted(**kw)
        return opened

    def submit(self):
        self.signed_in = True
        self.world.windows.pop(2, None)

    def wire(self, **kw):
        self.world.windows = {1: self.accounts}
        self.world.on_click = {"in": self.open_hosted(**kw), "submit": self.submit,
                               "omni": lambda: setattr(self.world, "omnibar_focused", True)}

    def test_elided_omnibar_is_focused_then_secrets_go_to_the_cmux_page_and_submit(self):
        self.wire()
        self.probe.sign_in("2-3")
        self.assertIn((2, "omni"), self.world.clicks, "the elided omnibar must be focused to read its scheme")
        self.assertEqual(self.world.typed, [(2, "email", "walker@example.com"), (2, "pw", "pw-secret")])
        self.assertEqual(self.world.clicks[-1], (2, "submit"))
        self.assertTrue(self.signed_in)
        self.assertEqual(self.probe.steps[0]["screenshot"], "2-3-hosted-sign-in")

    def test_another_https_window_is_skipped_not_fatal(self):
        self.wire()
        self.world.windows[3] = lambda: [omnibar_tree("https://docs.example.com/")]
        self.probe.sign_in("2-3")
        self.assertEqual([t[0] for t in self.world.typed], [2, 2])

    def test_no_secret_is_typed_when_the_page_leaves_the_cmux_origin(self):
        self.wire(elided=False, origin="cmux.com.evil.example/sign-in")
        ticks = iter(range(0, 10**6, 5))
        clock = lambda: float(next(ticks))  # each read moves 5 s on, so the 30 s wait ends at once
        with mock.patch.object(PROBE.time, "monotonic", clock), mock.patch.object(PROBE.base.time, "monotonic", clock), \
                self.assertRaisesRegex(PROBE.ProbeError, "did not open the hosted page"):
            self.probe.sign_in("2-3")
        self.assertEqual(self.world.typed, [])

    def test_signed_in_inside_budget_names_the_account(self):
        self.signed_in = True
        self.world.windows = {1: self.accounts}
        self.probe.signed_in("4", PROBE.time.monotonic())
        self.assertTrue(all(step["ok"] for step in self.probe.steps), self.probe.steps)

    def test_signed_in_past_budget_or_without_account_row_fails_its_step(self):
        self.signed_in = True
        self.world.windows = {1: lambda: [node("button", "out", name="Sign Out", identifier=PROBE.SIGN_OUT_ID)]}
        self.probe.signed_in("4", PROBE.time.monotonic() - PROBE.SIGNED_IN_BUDGET_S - 3)
        failed = {step["step"] for step in self.probe.steps if not step["ok"]}
        self.assertEqual(failed, {"4: signed-in budget", "4: account row"})

    def test_relaunch_confirms_the_sign_out_sheet_then_signs_back_in(self):
        self.signed_in = True
        self.world.windows = {1: self.accounts}
        def sheet():
            self.world.windows[9] = lambda: [node("button", "confirm", name="Sign Out")]
        def confirm():
            self.signed_in = False
            self.world.windows.pop(9)
        self.world.on_click = {"out": sheet, "confirm": confirm}
        with mock.patch.object(FakeProbe, "open_accounts", lambda self: None), \
                mock.patch.object(FakeProbe, "sign_in", return_value=0.0) as sign_in, \
                mock.patch.object(FakeProbe, "signed_in") as signed_in:
            self.probe.relaunch()
        self.assertEqual(self.world.clicks, [(1, "out"), (9, "confirm")])
        names = [step["step"] for step in self.probe.steps]
        self.assertEqual(names, ["5 relaunch: still signed in", "10 sign out"])
        sign_in.assert_called_once_with("11")
        signed_in.assert_called_once_with("11", 0.0)

    def test_relaunch_that_comes_up_signed_out_fails_step_5(self):
        self.world.windows = {1: self.accounts}
        with mock.patch.object(FakeProbe, "open_accounts", lambda self: None), \
                mock.patch.object(PROBE.base.Probe, "wait", side_effect=[
                    (1, self.accounts()[0]), PROBE.ProbeError("timed out")]):
            with self.assertRaisesRegex(PROBE.ProbeError, "came up signed out"):
                self.probe.relaunch()


if __name__ == "__main__":
    unittest.main()
