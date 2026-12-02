#!/usr/bin/env python3
"""The app half of scripts/measure/accounts-signin-seeded-walk.sh: lifecycle p2 (cmux sign in) on a seeded NIGHTLY copy.

  accounts-signin-seeded-walk.py run --pass seeded|relaunch|signed-out --pid-file F --control-socket S --out DIR

Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to audit and just have down pat for
everybody". docs/lifecycle/accounts-sign-in.md has the steps. The step gets a session from the cmux-ci sign-in table
(sign_in agent), seeded into the copy's own token store before launch, so the copy starts signed in. Typing the
account's email and password on the hosted page (steps 2-4 from signed out) is accounts-cmux-signin-probe.py's, in
accounts-nightly-probe.yml; this walk never types a credential.

  seeded      4 signed in (seeded session, first launch, within the 8 s restore budget): auth.status signed in, Accounts names the account and offers Sign Out; team scope set
  relaunch    5 relaunch: signed in again from the cached user within the 8 s budget, no second sign-in
              10 sign out: Accounts back to Sign In, no account row left, auth.status signed out
  signed-out  10b relaunch after sign out: still signed out (no session comes back)
              2 Sign In opens the hosted page inside the app, at a cmux HTTPS origin (nothing typed)

Each step prints `ASW STEP pass=P name=N ok=… s=… said=…` with a shot and the AX outline it read. Exit 0 every step as
expected, 1 a product failure, 3 the rig could not read the app.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import time
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmr", HERE / "cloud-mvp-nightly-readback.py")
cmr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmr)
lkr = cmr.lkr

RESTORE_BUDGET_S = 8.0  # the flow page's relaunch budget
SIGN_IN = ("Sign In to cmux", "Sign In")
SIGN_OUT = ("Sign Out",)


def cmux_https(text: str) -> bool:
    if not text.startswith("https://"):
        return False
    url = urlsplit(text.split()[0])
    host = url.hostname or ""
    return url.port in (None, 443) and not url.username and (
        host == "cmux.com" or host.endswith(".cmux.com") or host.endswith(".cmux.dev"))


def buttons(seen: list, names: tuple) -> list:
    return [e for e in seen if cmr.clickable(e) and "button" in str(e.get("role", "")).lower()
            and any(t in names for t in cmr.texts(e))]


def auth(sock: str) -> dict:
    reply = lkr.rpc(sock, "auth.status", timeout=15)
    return {k: reply.get(k) for k in ("signed_in", "restoring", "email", "team_id", "error")}


class Walk:
    def __init__(self, out: Path, pas: str, pid: int, sock: str):
        self.out, self.pas, self.pid, self.sock = out, pas, pid, sock
        self.steps: list = []

    def record(self, name: str, ok: bool, secs, said: str, seen: list | None = None, **extra) -> None:
        shot = cmr.dump(self.pid, self.out / self.pas, f"{len(self.steps) + 1:02d}-{name}", seen)
        self.steps.append({"step": name, "ok": ok, "s": secs, "said": said, **extra,
                           "shot": shot.get("shots"), "outline": shot.get("outline")})
        print(f"ASW STEP pass={self.pas} name={name} ok={ok} s={secs} said={said}"
              + "".join(f" {k}={json.dumps(v)[:200]}" for k, v in extra.items()), flush=True)

    def accounts(self) -> list:
        lkr.rpc(self.sock, "action.run", {"action": "openSettings", "wait": True}, timeout=30)
        tab = lkr.wait_for(lambda: cmr.find(cmr.nodes(self.pid), lambda t: t == "Accounts"), 30, step=0.5)
        if not tab:
            seen = cmr.nodes(self.pid)
            cmr.require_tree(seen, "Settings")
            raise cmr.ProductFailure("Settings opened with no Accounts page")
        cmr.press(self.pid, tab)
        return lkr.wait_for(lambda: (lambda s: s if buttons(s, SIGN_IN + SIGN_OUT) else None)(cmr.nodes(self.pid)),
                            30, step=0.5) or cmr.nodes(self.pid)

    def signed_in(self, name: str, budget: float, t0: float) -> dict:
        state = lkr.wait_for(lambda: (lambda a: a if a.get("signed_in") else None)(auth(self.sock)), 30, step=0.25)
        secs = round(time.monotonic() - t0, 1)
        seen = self.accounts()
        state = state or auth(self.sock)
        email = state.get("email") or ""
        named = bool(email) and bool(cmr.has_text(seen, email))
        offers_out = bool(buttons(seen, SIGN_OUT))
        ok = bool(state.get("signed_in")) and secs <= budget and named and offers_out and bool(state.get("team_id"))
        said = (f"signed_in={state.get('signed_in')} after {secs}s (budget {budget:.0f}s); account row names it: {named}; "
                f"Sign Out offered: {offers_out}; team scope set: {bool(state.get('team_id'))}")
        self.record(name, ok, secs, said, seen, restoring=state.get("restoring"))
        return state

    def sign_out(self) -> None:
        seen = self.accounts()
        found = buttons(seen, SIGN_OUT)
        if not found:
            self.record("10-sign-out", False, None, "Accounts shows no Sign Out", seen)
            return
        t0 = time.monotonic()
        cmr.press(self.pid, found[0])
        confirmed = False
        while time.monotonic() - t0 < 6:
            if not auth(self.sock).get("signed_in"):
                break
            again = buttons(cmr.nodes(self.pid), SIGN_OUT)
            # A confirmation sheet repeats Sign Out; AX lists the sheet after the window's own controls.
            if len(again) >= 2 and not confirmed:
                cmr.press(self.pid, again[-1])
                confirmed = True
            time.sleep(0.5)
        back = lkr.wait_for(lambda: (lambda s: s if buttons(s, SIGN_IN) else None)(cmr.nodes(self.pid)), 15, step=0.5)
        secs = round(time.monotonic() - t0, 1)
        seen = back or cmr.nodes(self.pid)
        state = auth(self.sock)
        email_before = (self.out / "account-email").read_text().strip() if (self.out / "account-email").is_file() else ""
        left = bool(email_before) and bool(cmr.has_text(seen, email_before))
        ok = bool(back) and not state.get("signed_in") and not state.get("team_id") and not left
        self.record("10-sign-out", ok, secs,
                    f"Sign In back: {bool(back)}; signed_in={state.get('signed_in')}; team scope left: "
                    f"{bool(state.get('team_id'))}; account still named: {left}; confirmation sheet: {confirmed}", seen)

    def stays_out(self) -> None:
        t0 = time.monotonic()
        time.sleep(RESTORE_BUDGET_S)  # past the restore budget, a session that came back would show
        state = auth(self.sock)
        seen = self.accounts()
        ok = not state.get("signed_in") and bool(buttons(seen, SIGN_IN)) and not buttons(seen, SIGN_OUT)
        self.record("10b-relaunch-signed-out", ok, round(time.monotonic() - t0, 1),
                    f"signed_in={state.get('signed_in')} {RESTORE_BUDGET_S:.0f}s after launch; Accounts offers Sign In: "
                    f"{bool(buttons(seen, SIGN_IN))}", seen)

    def hosted_page(self) -> None:
        seen = self.accounts()
        found = buttons(seen, SIGN_IN)
        if not found:
            self.record("2-hosted-page", False, None, "Accounts shows no Sign In", seen)
            return
        t0 = time.monotonic()
        cmr.press(self.pid, found[0])
        hit = lkr.wait_for(lambda: next((t for e in cmr.nodes(self.pid) for t in cmr.texts(e) if cmux_https(t)), None),
                           30, step=0.5)
        secs = round(time.monotonic() - t0, 1)
        others = [t for e in cmr.nodes(self.pid) for t in cmr.texts(e) if t.startswith("https://") and not cmux_https(t)]
        self.record("2-hosted-page", bool(hit), secs,
                    (f"in-app browser at {urlsplit(hit).hostname} after {secs}s" if hit else
                     "no cmux HTTPS page in the app's windows within 30 s (opened outside the app, or not at all)")
                    + (f"; other origins on screen: {len(others)}" if others else ""))


def run(a) -> int:
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    pid = int(lkr.wait_for(lambda: Path(a.pid_file).is_file() and Path(a.pid_file).read_text().strip(), 60) or 0)
    sock = lkr.wait_for(lambda: lkr.control_socket(pid, a.control_socket), 120, step=0.5) if pid else None
    if not sock:
        print("ASW FAIL rig: no control socket")
        return 3
    t0 = time.monotonic()  # the app answers on its socket: from here the cached user should already show
    walk = Walk(out, a.pass_, pid, sock)
    status = 0
    try:
        if a.pass_ in ("seeded", "relaunch"):
            name = "4-signed-in" if a.pass_ == "seeded" else "5-relaunch-signed-in"
            state = walk.signed_in(name, RESTORE_BUDGET_S, t0)
            if state.get("email"):
                (out / "account-email").write_text(state["email"] + "\n")
            if a.pass_ == "relaunch":
                walk.sign_out()
        else:
            walk.stays_out()
            walk.hosted_page()
    except cmr.RigFailure as error:
        print(f"ASW FAIL rig: {error}")
        status = 3
    except cmr.ProductFailure as error:
        walk.steps.append({"step": "probe", "ok": False, "said": str(error)[:400]})
        print(f"ASW FAIL product: {error}")
    finally:
        result = out / "result.json"
        passes = json.loads(result.read_text()).get("passes", []) if result.is_file() else []
        passes.append({"pass": a.pass_, "steps": walk.steps})
        result.write_text(json.dumps({"passes": passes}, indent=2))
    if status:
        return status
    return 0 if walk.steps and all(s.get("ok") for s in walk.steps) else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--pass", dest="pass_", choices=("seeded", "relaunch", "signed-out"), required=True)
    r.add_argument("--pid-file", required=True)
    r.add_argument("--control-socket", required=True)
    r.add_argument("--out", required=True)
    a = parser.parse_args()
    return run(a)


if __name__ == "__main__":
    raise SystemExit(main())
