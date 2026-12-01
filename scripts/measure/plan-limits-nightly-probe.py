#!/usr/bin/env python3
"""Walk a dedicated NIGHTLY's plan and limits flow through its UI (lifecycle p2, step 9 of
docs/lifecycle/accounts-sign-in.md).

Leo (2026-11-30): "there's prob a lot more lifecycle flows we need to audit and just have down pat for everybody".

Each paywall the app has takes the one upgrade path (PaidPlanUpgrade): the palette's Upgrade to cmux Pro, the Cloud
create gate, the Cloud server's refusal and the model router's See plans (Add Credits). This walk opens each entry
it can reach from a fresh profile and records, with a screenshot, what the person sees: Settings > Accounts, the page
the upgrade opens (in-app browser tab, another window, or nothing), and the Cloud create gate. It never completes a
payment: the app refuses a live Stripe session itself (PaidPlanUpgrade.opens), and this walk clicks nothing on the
page it opens.

Runs from accounts-nightly-launch.py (`probe=plan-limits`), which launches an isolated signed NIGHTLY in a fresh state
root, signed in as the stack test account when CMUX_UITEST_STACK_* are set, else signed out.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent


def _accounts():
    spec = importlib.util.spec_from_file_location("accounts_nightly_probe", HERE / "accounts-nightly-probe.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


accounts = _accounts()
ProbeError = accounts.ProbeError

# Texts that tell which page the upgrade opened, read from the window's accessibility tree.
PRICING_WORDS = ("pricing", "cmux pro", "subscribe", "per month", "/mo", "plans")
CHECKOUT_WORDS = ("checkout.stripe.com", "pay with", "card information", "subscribe to")


class PlanLimitsProbe(accounts.Probe):
    """The Accounts probe's window, tree and screenshot verbs, walking plan and limits instead."""

    def note(self, name, ok, detail, screenshot=None):
        item = {"step": name, "ok": ok, "detail": detail}
        if screenshot:
            item["screenshot"] = screenshot
        self.steps.append(item)
        print("PASS" if ok else "FINDING", name, "-", detail, flush=True)

    def texts(self, window):
        out = []
        for node in self.nodes(window):
            for key in ("name", "value", "title", "description", "url"):
                value = node.get(key)
                if isinstance(value, str) and value.strip():
                    out.append(value.strip())
        return out

    def all_windows(self):
        body, _ = self.cu.call("list_windows")
        return body.get("windows", [])

    def try_action(self, action):
        try:
            self.action(action)
            return True
        except ProbeError:
            return False

    def shoot_all(self, label):
        shots = []
        for index, window in enumerate(self.windows()):
            try:
                shots.append(self.screenshot(window["window_id"], f"{label}-{index}"))
            except ProbeError as error:
                shots.append(f"(no screenshot: {error})")
        return shots

    def page_kind(self, window):
        words = " ".join(self.texts(window)).lower()
        if any(w in words for w in CHECKOUT_WORDS):
            return "checkout"
        if any(w in words for w in PRICING_WORDS):
            return "pricing"
        return "unknown"

    def run(self):
        import plistlib
        with open(Path(self.args.app) / "Contents/Info.plist", "rb") as source:
            self.meta = plistlib.load(source)
        self.cu = accounts.ComputerUse(host=getattr(self.args, "cu_host", None), app=self.args.app)
        signed_in = bool(os.environ.get("CMUX_UITEST_STACK_EMAIL"))
        self.meta["walk_profile"] = "existing (stack test account)" if signed_in else "fresh (signed out)"

        # 1. First frame of a fresh profile.
        first = self.wait(lambda: self.windows(), 60)
        self.note("launch", True, f"{len(first)} window(s) on screen, profile {self.meta['walk_profile']}",
                  self.screenshot(first[0]["window_id"], "01-launch"))

        # 2. Settings > Accounts: where a person reads their plan.
        self.action("openSettings")
        accounts_tab = self.wait(lambda: self.find(["Accounts"], {"button", "row", "tab", "tab_button", "radio", "cell"}))
        self.click(accounts_tab)
        time.sleep(1.5)
        words = self.texts(accounts_tab[0])
        plan_words = [w for w in words if any(k in w.lower() for k in ("plan", "free", "cmux pro", "upgrade", "billing", "usage", "limit"))]
        sign_in = any(w in ("Sign In", "Sign in", "Sign In…") for w in words)
        self.note("accounts page", True,
                  f"plan/limit texts: {plan_words[:12]}; Sign In offered: {sign_in}",
                  self.screenshot(accounts_tab[0], "02-accounts"))
        if not plan_words:
            self.note("accounts shows plan", False, "Settings > Accounts names no plan, usage or upgrade: the person "
                      "cannot see which plan they are on or how to upgrade from the place they manage their account")

        # 3. Palette Upgrade to cmux Pro: the one upgrade path.
        before_ours = {w["window_id"] for w in self.windows()}
        before_all = {(w.get("pid"), w["window_id"]) for w in self.all_windows()}
        started = time.monotonic()
        if not self.try_action("palette.pro.upgrade"):
            self.note("palette upgrade", False, "`cmux action run palette.pro.upgrade` failed")
        else:
            def opened():
                ours = [w for w in self.windows() if w["window_id"] not in before_ours]
                others = [w for w in self.all_windows() if (w.get("pid"), w["window_id"]) not in before_all
                          and w.get("pid") != self.args.pid]
                return (ours, others) if (ours or others) else None
            try:
                ours, others = self.wait(opened, 20)
            except ProbeError:
                ours, others = [], []
            took = time.monotonic() - started
            # The in-app browser opens a tab in an existing window, not a new one: read every window of ours.
            kinds = {}
            for window in self.windows():
                try:
                    kinds[window["window_id"]] = self.page_kind(window["window_id"])
                except ProbeError:
                    pass
            shots = self.shoot_all("03-upgrade")
            where = ("new app window" if ours else "") or (
                "another app: " + ", ".join(sorted({str(w.get("app_name") or w.get("owner") or w.get("pid")) for w in others}))
                if others else "no new window")
            found = sorted(set(kinds.values()) - {"unknown"})
            self.note("palette upgrade", bool(found) or bool(others),
                      f"opened in {where} after {took:.1f}s; pages read: {found or 'none recognized'}", shots[0] if shots else None)
            if signed_in and "checkout" not in found and not others:
                self.note("upgrade reaches checkout", False, "signed in, the upgrade showed no Checkout page")

        # 4. Cloud create gate: a new Cloud workspace from a fresh profile.
        before_ours = {w["window_id"] for w in self.windows()}
        if not self.try_action("newCloudWorkspace"):
            self.note("cloud create gate", False, "`cmux action run newCloudWorkspace` failed")
        else:
            time.sleep(4)
            texts = []
            for window in self.windows():
                try:
                    texts += self.texts(window["window_id"])
                except ProbeError:
                    pass
            gate = [t for t in texts if any(k in t.lower() for k in ("sign in", "upgrade", "plan", "pricing", "limit", "subscribe"))]
            shots = self.shoot_all("04-cloud-create")
            self.note("cloud create gate", bool(gate),
                      f"gate texts: {gate[:10] or 'none: no sign-in or upgrade prompt shown'}", shots[0] if shots else None)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("app", "socket", "out"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--pid", type=int, required=True)
    parser.add_argument("--cli")
    parser.add_argument("--cu-host", choices=["nightly"], help="preflight the installed fleet NIGHTLY host")
    args = parser.parse_args(argv)
    probe = PlanLimitsProbe(args)
    status = 1
    try:
        probe.run()
        status = 0
    except Exception as error:
        detail = str(error) if isinstance(error, ProbeError) else f"{type(error).__name__}: {error}"
        for name in accounts.SECRET_NAMES + ("CMUX_UITEST_STACK_EMAIL", "CMUX_UITEST_STACK_PASSWORD"):
            value = os.environ.get(name)
            if value:
                detail = detail.replace(value, "[redacted]")
        probe.steps.append({"step": "probe", "ok": False, "detail": detail[:500]})
    finally:
        if probe.cu:
            try:
                probe.cu.close()
            except Exception:
                status = 1
        result = {"ok": status == 0, "app": {"path": args.app, "pid": args.pid,
                  "version": probe.meta.get("CFBundleShortVersionString"), "commit": probe.meta.get("CMUXCommit")},
                  "profile": probe.meta.get("walk_profile"), "steps": probe.steps,
                  "captured_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
        (probe.out / "result.json").write_text(json.dumps(result, indent=2) + "\n")
        (probe.out / "summary.md").write_text("# Plan and limits NIGHTLY walk\n\n" + "\n".join(
            f"- {'PASS' if item['ok'] else 'FINDING'} **{item['step']}**: {item['detail']}"
            + (f" ({item['screenshot']})" if item.get("screenshot") else "") for item in probe.steps) + "\n")
        print("PLAN_LIMITS_NIGHTLY_PROBE " + json.dumps(result, separators=(",", ":")), flush=True)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
