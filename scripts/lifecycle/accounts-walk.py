#!/usr/bin/env python3
"""The app half of scripts/lifecycle/accounts-walk.sh: one walk of the signed-out cmux account steps in a NIGHTLY copy.

  accounts-walk.py --profile fresh|existing --app APP --pid-file F --control-socket S --launched-at EPOCH --out DIR

Steps (docs/lifecycle/accounts-sign-in.md numbering), each with a window shot, a desktop shot and the AX outline:
  1a first frame       seconds from launch to the copy's first window; any sign-in wall or onboarding on it
  1b sign-in entry     a Sign In / Sign In to cmux control reachable on the main window (the profile menu's row)
  1c settings          Settings opened (action.run openSettings), then its Accounts page; the cmux row it shows
  2  sign in clicked   Sign In pressed; which window opened (the copy's own new window or tab, another app's), seconds
  3  hosted sign-in    what the hosted page offers (email, password, Google, GitHub) and its address; never filled in
Every step runs even when an earlier one missed; result.json lists each with ok, seconds and what it saw.
Exit 0 when each step found what it looked for, 1 when one did not, 3 when the copy never showed a window.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmr", HERE.parent / "measure" / "cloud-mvp-nightly-readback.py")
cmr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmr)
lkr = cmr.lkr

WALL_TEXT = ("Sign in to continue", "Sign in to use cmux", "Create an account")
ONBOARDING_TEXT = ("Get Started", "Welcome to cmux", "Continue", "Skip")
HOSTED_TEXT = ("Email", "Password", "Continue with Google", "Continue with GitHub", "Sign in with", "GitHub", "Google")


def pid_of(pid_file: Path, seconds: float = 30) -> int | None:
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            return int(pid_file.read_text().strip())
        except (OSError, ValueError):
            time.sleep(0.2)
    return None


def poll(probe, seconds: float, step: float = 0.5):
    end = time.monotonic() + seconds
    while True:
        value = probe()
        if value or time.monotonic() >= end:
            return value
        time.sleep(step)


def seen_texts(seen: list, needles) -> list:
    return sorted({n for n in needles if cmr.has_text(seen, n)})


def all_windows() -> list:
    """Every on-screen window of every app (owner and title), to tell where Sign In opened."""
    listed = lkr.cua("list_windows", {})
    if isinstance(listed.get("structuredContent"), dict):
        listed = listed["structuredContent"]
    rows = []
    for w in listed.get("windows") or []:
        if isinstance(w, dict) and w.get("is_on_screen") is not False:
            rows.append({k: w.get(k) for k in ("pid", "app_name", "owner_name", "title", "window_id", "bounds")
                         if w.get(k) is not None})
    return rows


class Walk:
    def __init__(self, args):
        self.args = args
        self.out = Path(args.out)
        self.out.mkdir(parents=True, exist_ok=True)
        self.steps: list = []
        self.pid: int | None = None

    def record(self, step: str, ok: bool, seconds: float | None, saw: str, shot: str, extra: dict | None = None):
        row = {"step": step, "profile": self.args.profile, "ok": ok, "seconds": seconds, "saw": saw, "shot": shot}
        row.update(extra or {})
        self.steps.append(row)
        secs = "-" if seconds is None else f"{seconds:.2f}s"
        print(f"AW {'PASS' if ok else 'MISS'} {self.args.profile} {step} {secs}: {saw}", flush=True)

    def shot(self, name: str, seen: list | None = None) -> tuple[list, str]:
        seen = cmr.nodes(self.pid) if seen is None else seen
        try:
            info = cmr.dump(self.pid, self.out, name, seen)
        except Exception as error:  # noqa: BLE001 - a shot that fails must not stop the walk
            return seen, f"(shot failed: {error})"
        return seen, (info.get("shots") or {}).get("window") or (info.get("shots") or {}).get("desktop") or ""

    def first_frame(self) -> bool:
        self.pid = pid_of(Path(self.args.pid_file))
        if not self.pid:
            self.record("1a first frame", False, None, "no pid file", "")
            return False
        wid = poll(lambda: lkr.window_of(self.pid), 60, 0.1)
        seconds = time.time() - self.args.launched_at
        if not wid:
            self.record("1a first frame", False, seconds, "no window in 60 s", "")
            return False
        time.sleep(2)  # the first frame settles (restored layout, onboarding sheet)
        seen, shot = self.shot("01-first-frame")
        wall = seen_texts(seen, WALL_TEXT)
        onboarding = seen_texts(seen, ONBOARDING_TEXT)
        self.record("1a first frame", not wall, round(seconds, 2),
                    f"window {wid}; sign-in wall {wall or 'none'}; onboarding {onboarding or 'none'}; "
                    f"{cmr.read_note()}", shot, {"wall": wall, "onboarding": onboarding})
        if onboarding:
            skip = cmr.find(seen, lambda t: t in ("Skip", "Not Now", "Get Started", "Continue"))
            if skip:
                cmr.press(self.pid, skip)
                time.sleep(1.5)
                _, shot = self.shot("01b-after-onboarding")
                self.record("1a onboarding dismissed", True, None, f"pressed {cmr.text_of(skip)!r}", shot)
        return True

    def sign_in_entry(self):
        seen, shot = self.shot("02-main-window")
        entry = cmr.find(seen, lambda t: t.startswith("Sign In") or t.startswith("Sign in"))
        self.record("1b sign-in entry on main window", bool(entry),
                    None, f"control {cmr.text_of(entry)!r}" if entry else "no Sign In control in the main window tree",
                    shot)

    def settings(self) -> list:
        t0 = time.monotonic()
        try:
            # openSettings takes a section id (AccountTunables.section: "accounts"), the profile menu's Accounts… row.
            answer = lkr.rpc(self.args.control_socket, "action.run",
                             {"action": "openSettings", "args": {"section": "accounts"}}, timeout=20)
        except Exception as error:  # noqa: BLE001
            answer = {"error": str(error)}
        page = poll(lambda: (lambda s: s if cmr.has_text(s, "Accounts") or cmr.has_text(s, "Sign In to cmux")
                             else None)(cmr.nodes(self.pid)), 15)
        seconds = round(time.monotonic() - t0, 2)
        seen, shot = self.shot("03-settings", page or None)
        self.record("1c settings open", bool(page), seconds,
                    f"action.run answered {json.dumps(answer)[:160]}; Accounts in tree: {bool(page)}", shot)
        accounts = cmr.find(seen, lambda t: t == "Accounts" or t.startswith("Accounts"))
        if accounts:
            t0 = time.monotonic()
            cmr.press(self.pid, accounts)
            got = poll(lambda: (lambda s: s if cmr.has_text(s, "Sign In to cmux") or cmr.has_text(s, "cmux")
                                and cmr.has_text(s, "Sign In") else None)(cmr.nodes(self.pid)), 8)
            seconds = round(time.monotonic() - t0, 2)
            seen, shot = self.shot("04-settings-accounts", got or None)
            row = [cmr.text_of(e) for e in seen if "cmux" in cmr.text_of(e)][:6]
            self.record("1c accounts page", bool(got), seconds, f"cmux rows {row}", shot)
        else:
            self.record("1c accounts page", False, None, "no Accounts entry in Settings", shot)
        return seen

    def sign_in(self, seen: list):
        button = cmr.find(seen, lambda t: t == "Sign In to cmux") or cmr.find(seen, lambda t: t == "Sign In")
        if not button:
            seen, _ = self.shot("05-before-sign-in")
            button = cmr.find(seen, lambda t: t.startswith("Sign In"))
        if not button:
            self.record("2 sign in clicked", False, None, "no Sign In button found", "")
            return
        before = {(w.get("pid"), w.get("window_id")) for w in all_windows()}
        own_before = {w.get("window_id") for w in lkr.windows_of(self.pid)}
        t0 = time.monotonic()
        cmr.press(self.pid, button)

        def opened():
            now = all_windows()
            fresh = [w for w in now if (w.get("pid"), w.get("window_id")) not in before]
            if fresh:
                return fresh
            seen_now = cmr.nodes(self.pid)
            return [{"in_app": cmr.has_text(seen_now, "cmux.com")}] if cmr.has_text(seen_now, "cmux.com") else None
        fresh = poll(opened, 15)
        seconds = round(time.monotonic() - t0, 2)
        time.sleep(1)
        own_after = {w.get("window_id") for w in lkr.windows_of(self.pid)}
        seen, shot = self.shot("05-after-sign-in-click")
        self.record("2 sign in clicked", bool(fresh), seconds,
                    f"pressed {cmr.text_of(button)!r}; new windows {json.dumps(fresh)[:400] if fresh else 'none'}; "
                    f"copy windows {len(own_before)} -> {len(own_after)}", shot, {"opened": fresh})
        time.sleep(5)  # the hosted page loads
        seen, shot = self.shot("06-hosted-sign-in")
        offers = seen_texts(seen, HOSTED_TEXT)
        address = [cmr.text_of(e) for e in seen if "cmux.com" in cmr.text_of(e) or "stack-auth" in cmr.text_of(e)][:4]
        self.record("3 hosted sign-in", bool(offers), round(time.monotonic() - t0, 2),
                    f"offers {offers or 'nothing read'}; address {address or 'not read'}", shot)

    def run(self) -> int:
        if not self.first_frame():
            self.finish()
            return 3
        self.sign_in_entry()
        seen = self.settings()
        self.sign_in(seen)
        self.finish()
        return 0 if all(s["ok"] for s in self.steps) else 1

    def finish(self):
        (self.out / "result.json").write_text(json.dumps({"profile": self.args.profile, "steps": self.steps,
                                                          "windows_at_end": all_windows()}, indent=2))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["fresh", "existing"], required=True)
    parser.add_argument("--app", required=True)
    parser.add_argument("--pid-file", required=True)
    parser.add_argument("--control-socket", required=True)
    parser.add_argument("--launched-at", type=float, required=True)
    parser.add_argument("--out", required=True)
    return Walk(parser.parse_args()).run()


if __name__ == "__main__":
    raise SystemExit(main())
