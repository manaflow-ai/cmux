#!/usr/bin/env python3
"""Walk cmux account sign in and sign out on a fresh, isolated signed NIGHTLY through its UI.

Lifecycle audit part 2 (docs/lifecycle/accounts-sign-in.md). Leo (2026-11-30): "there's prob a lot more lifecycle
flows we need to audit and just have down pat for everybody".

Phase `first` (fresh state root, launched signed out): 1 signed-out Accounts offers Sign In, 2 Sign In opens the
hosted page inside the app, 3 hosted sign-in with the dedicated CMUX_UITEST_STACK_ account, 4 signed in (seconds from
submit to the Sign Out control). Phase `relaunch` (same state root, app relaunched by the launcher): 5 signed in
without a second sign-in, 10 sign out returns Accounts to Sign In with no account row left, 11 sign back in.

The harness (official cmux Computer Use, PID-scoped windows, exact accessible names) is the GitHub probe's
(accounts-nightly-probe.py). Secrets travel on CU stdin; a window that has held a typed secret is never captured.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import time
from pathlib import Path
from urllib.parse import urlsplit

_spec = importlib.util.spec_from_file_location("accounts_nightly_probe", Path(__file__).with_name("accounts-nightly-probe.py"))
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)

ProbeError = base.ProbeError
SIGN_IN_ID, SIGN_OUT_ID = "cmux.signIn", "cmux.signOut"
SIGN_IN_NAMES = ["Sign In to cmux", "Sign In"]
SIGN_OUT_NAMES = ["Sign Out"]
FIELD_ROLES = {"text_field", "secure_text_field", "text_entry"}
EMAIL_NAMES = ["Email", "Email address", "Email Address"]
PASSWORD_NAMES = ["Password"]
SUBMIT_NAMES = ["Sign In", "Sign in", "Continue", "Log In", "Log in"]
PASSWORD_MODE_NAMES = ["Password", "Sign in with password", "Use password", "Continue with password"]
SIGNED_IN_BUDGET_S = 2.0  # The flow page's "within 2 s of the callback".


def cmux_origin(nodes):
    """The in-app browser's location when it is on a cmux hosted sign-in origin, else None; any other HTTPS origin
    refuses (a secret is never typed there)."""
    bars = [n for n in nodes if n.get("identifier") == base.OMNIBAR]
    if len(bars) != 1:
        return None
    urls = {n.get("value", "") for n in base.flatten(bars[0]) if n.get("value", "").startswith("https://")}
    if len(urls) != 1:
        return None
    url = urlsplit(urls.pop())
    host = url.hostname or ""
    if url.scheme != "https" or url.username or url.port not in (None, 443) or not (
            host == "cmux.com" or host.endswith(".cmux.com") or host.endswith(".cmux.dev")):
        raise ProbeError("Hosted sign-in is not at a cmux HTTPS origin")
    return url


class SignInProbe(base.Probe):
    def by_id(self, identifier, window=None):
        hits = []
        for wid in ([window] if window else [w["window_id"] for w in self.windows()]):
            hits += [(wid, n) for n in self.nodes(wid)
                     if n.get("identifier") == identifier and n.get("_visible", True) and not n.get("disabled")]
        if len(hits) > 1:
            raise ProbeError("Control appears more than once: " + identifier)
        return hits[0] if hits else None

    def control(self, identifier, names):
        return self.by_id(identifier) or self.find(names, {"button"})

    def open_accounts(self):
        self.action("openSettings")
        self.click(self.wait(lambda: self.find(["Accounts"], {"button", "row", "tab", "tab_button", "radio"})))

    def text_anywhere(self, value):
        needle = value.casefold()
        return any(needle in (n.get("name", "") + " " + str(n.get("value", ""))).casefold()
                   for w in self.windows() for n in self.nodes(w["window_id"]))

    def origin(self, window):
        """The window's cmux sign-in origin, else None. The native read-only omnibar elides the scheme until it is
        focused (accounts-nightly-probe.py location()), so an omnibar showing a value with no https:// is clicked
        once and read again. Another HTTPS origin raises."""
        nodes = self.nodes(window)
        found = cmux_origin(nodes)
        if found:
            return found
        bars = [n for n in nodes if n.get("identifier") == base.OMNIBAR]
        if len(bars) != 1:
            return None
        fields = [n for n in base.flatten(bars[0]) if n.get("role") == "text_field"]
        if len(fields) != 1 or not str(fields[0].get("value", "")).strip():
            return None
        self.click((window, fields[0]))
        return cmux_origin(self.nodes(window))

    def hosted_window(self):
        """The one window on the cmux hosted sign-in. A window on another HTTPS origin (a docs page, a link the app
        opened) is not the sign-in and is skipped here; fill() still refuses to type a secret into one."""
        found = []
        for w in self.windows():
            try:
                if self.origin(w["window_id"]):
                    found.append(w["window_id"])
            except ProbeError:
                continue
        if len(found) > 1:
            raise ProbeError("Hosted sign-in open in more than one window")
        return found[0] if found else None

    def fill(self, window, node, value):
        if not self.origin(window):
            raise ProbeError("Hosted sign-in origin changed before secret input")
        current = self.nodes(window)
        if not cmux_origin(current):
            raise ProbeError("Hosted sign-in origin changed before secret input")
        fresh = base.one(current, [node["name"]], {node["role"]})
        if not fresh:
            raise ProbeError("Sign-in field changed before input")
        self.sensitive.add(window)
        self.scoped(window)
        self.cu.call("set_value", window_id=window, element_id=fresh["id"], value=value, observe=False)

    def sign_in(self, label):
        """Steps 2 and 3: Sign In opens the hosted page in the app; the dedicated account signs in there. Returns the
        monotonic time of the submit click."""
        email, password = os.environ.get("CMUX_UITEST_STACK_EMAIL", ""), os.environ.get("CMUX_UITEST_STACK_PASSWORD", "")
        if not (email and password):
            raise ProbeError("Dedicated CMUX_UITEST_STACK_ credentials are absent")
        started = time.monotonic()
        self.click(self.wait(lambda: self.control(SIGN_IN_ID, SIGN_IN_NAMES)))
        try:
            window = self.wait(self.hosted_window, 30)
        except ProbeError:
            raise ProbeError("Sign In did not open the hosted page inside the app within 30 s "
                             "(outside the app, an agent cannot continue; a person would see the default browser)")
        self.record(f"{label}: hosted page", f"In-app browser at the cmux origin {time.monotonic() - started:.1f} s after Sign In",
                    self.screenshot(window, f"{label}-hosted-sign-in"))
        submitted, deadline = None, time.monotonic() + 180
        while time.monotonic() < deadline:
            if self.by_id(SIGN_OUT_ID) or self.find(SIGN_OUT_NAMES, {"button"}):
                return submitted or time.monotonic()
            if window not in {w["window_id"] for w in self.windows()}:
                time.sleep(0.5)
                continue
            nodes = self.nodes(window)
            secret = base.one(nodes, PASSWORD_NAMES, {"secure_text_field"}) or base.one(nodes, PASSWORD_NAMES, FIELD_ROLES)
            field = base.one(nodes, EMAIL_NAMES, FIELD_ROLES)
            if secret and submitted is None:
                if field:
                    self.fill(window, field, email)
                self.fill(window, secret, password)
                submit = base.one(self.nodes(window), SUBMIT_NAMES, {"button"})
                if not submit:
                    raise ProbeError("Hosted page has a password field and no Sign In button")
                self.click((window, submit))
                submitted = time.monotonic()
            elif field and submitted is None:
                mode = base.one(nodes, PASSWORD_MODE_NAMES, {"button", "tab", "tab_button", "link", "radio"})
                if not mode:
                    raise ProbeError("Hosted page offers no password sign-in for the dedicated account")
                self.click((window, mode))
            time.sleep(0.5)
        raise ProbeError("Sign-in did not finish within 180 s of the hosted page")

    def signed_in(self, label, submitted):
        sign_out = self.wait(lambda: self.control(SIGN_OUT_ID, SIGN_OUT_NAMES), 60)
        seconds = time.monotonic() - submitted
        email = os.environ.get("CMUX_UITEST_STACK_EMAIL", "")
        shown = self.text_anywhere(email) if email else False
        detail = f"Sign Out shown {seconds:.1f} s after submit (budget {SIGNED_IN_BUDGET_S:.0f} s); account email shown: {shown}"
        self.record(f"{label}: signed in", detail, self.screenshot(sign_out[0], f"{label}-signed-in"))
        if seconds > SIGNED_IN_BUDGET_S:
            self.steps.append({"step": f"{label}: signed-in budget", "ok": False, "detail": detail})
        if not shown:
            self.steps.append({"step": f"{label}: account row", "ok": False, "detail": "No row names the signed-in account"})
        return sign_out

    def first(self):
        self.open_accounts()
        sign_in = self.wait(lambda: self.control(SIGN_IN_ID, SIGN_IN_NAMES), 30)
        self.record("1 signed out: Accounts offers Sign In", "Fresh state root; no sign-in wall",
                    self.screenshot(sign_in[0], "1-signed-out"))
        submitted = self.sign_in("2-3")
        self.signed_in("4", submitted)

    def relaunch(self):
        launched = time.monotonic()
        self.open_accounts()
        found = self.wait(lambda: self.control(SIGN_OUT_ID, SIGN_OUT_NAMES) or self.control(SIGN_IN_ID, SIGN_IN_NAMES), 30)
        if found[1].get("identifier") == SIGN_IN_ID or found[1].get("name", "").strip() in SIGN_IN_NAMES:
            # The cached user may still be restoring (8 s budget on the flow page).
            try:
                found = self.wait(lambda: self.control(SIGN_OUT_ID, SIGN_OUT_NAMES), 8)
            except ProbeError:
                raise ProbeError("5: relaunch came up signed out")
        self.record("5 relaunch: still signed in", f"Sign Out shown {time.monotonic() - launched:.1f} s after Accounts opened",
                    self.screenshot(found[0], "5-relaunch-signed-in"))
        self.click(found)
        confirm_deadline = time.monotonic() + 5
        while time.monotonic() < confirm_deadline:
            # A confirmation sheet, if any, repeats Sign Out as its destructive button. The Accounts button just
            # clicked may still be on screen (a sheet can share its window), so it is never the confirmation.
            if self.control(SIGN_IN_ID, SIGN_IN_NAMES):
                break
            confirms = [(w["window_id"], n) for w in self.windows() for n in self.nodes(w["window_id"])
                        if n.get("role") == "button" and n.get("name", "").strip() in SIGN_OUT_NAMES
                        and n.get("identifier") != SIGN_OUT_ID and (w["window_id"], n.get("id")) != (found[0], found[1].get("id"))
                        and n.get("_visible", True) and not n.get("disabled")]
            if len(confirms) > 1:
                raise ProbeError("10: more than one Sign Out confirmation on screen")
            if confirms:
                self.click(confirms[0])
            time.sleep(0.5)
        out_started = time.monotonic()
        sign_in = self.wait(lambda: self.control(SIGN_IN_ID, SIGN_IN_NAMES), 15)
        email = os.environ.get("CMUX_UITEST_STACK_EMAIL", "")
        left = self.text_anywhere(email) if email else False
        self.record("10 sign out", f"Sign In back {time.monotonic() - out_started:.1f} s after Sign Out; account email still shown: {left}",
                    self.screenshot(sign_in[0], "10-signed-out"))
        if left:
            self.steps.append({"step": "10 sign out: stale account row", "ok": False, "detail": "The signed-out account is still named"})
        submitted = self.sign_in("11")
        self.signed_in("11", submitted)

    def run(self):
        with open(Path(self.args.app) / "Contents/Info.plist", "rb") as source:
            import plistlib
            self.meta = plistlib.load(source)
        self.cu = base.ComputerUse(host=getattr(self.args, "cu_host", None))
        (self.first if self.args.phase == "first" else self.relaunch)()


def main(argv=None):
    parser = argparse.ArgumentParser()
    for name in ("--app", "--socket", "--out"):
        parser.add_argument(name, required=True)
    parser.add_argument("--pid", type=int, required=True)
    parser.add_argument("--phase", choices=("first", "relaunch"), required=True)
    parser.add_argument("--cu-host")
    parser.add_argument("--cli")
    args = parser.parse_args(argv)
    probe = SignInProbe(args)
    try:
        probe.run()
    except Exception as error:
        detail = str(error) if isinstance(error, ProbeError) else type(error).__name__
        probe.steps.append({"step": f"{args.phase}: probe", "ok": False, "detail": detail[:500]})
        print("FAIL", detail, flush=True)
    finally:
        if probe.cu:
            try:
                probe.cu.close()
            except Exception:
                pass
    out = Path(args.out)
    with (out / f"steps-{args.phase}.json").open("w") as handle:
        json.dump({"phase": args.phase, "build": probe.meta.get("CFBundleVersion"), "steps": probe.steps}, handle, indent=2)
    with (out / "summary.md").open("a") as handle:
        handle.write("".join(f"- {'PASS' if s['ok'] else 'FAIL'} **{s['step']}**: {s['detail']}"
                             + (f" ([shot]({s['screenshot']}))" if s.get("screenshot") else "") + "\n" for s in probe.steps))
    return 0 if probe.steps and all(s["ok"] for s in probe.steps) else 1


if __name__ == "__main__":
    raise SystemExit(main())
