#!/usr/bin/env python3
"""Accounts lifecycle steps 6-8 (docs/lifecycle/accounts-sign-in.md) walked on the real signed NIGHTLY.

Leo: "there's prob a lot more lifecycle flows we need to audit and just have down pat for everybody".

The app is the published NIGHTLY DMG, launched by scripts/ci/fresh_home_launch_smoke.py (Home must render,
no crash), twice:

  fresh     an empty home, as a first install
  existing  the home the fresh launch left (it quits keeping its sessions), launched again

In each launch this drives the release control socket (action.run, palette.query, settings.open,
snapshot.get) and the app's bundled CLI, and screenshots every step (shot-<arm>-<n>-<step>.png):

  accounts   Settings > Accounts opens (where the team menu and invitations live)
  invite     6: the palette finds Invite to Team, and home.inviteToTeam either opens its dialog (signed in:
             the seat cost line shows; the walk never sends an invite) or refuses with the sign-in answer
  join       7: cmux.com/join/<token> opens in the in-app browser (a made-up token: the page's own answer
             for an unknown invite), then the app is brought back to the front, as a person returning
  switch     8: the palette finds Switch Active Team, openTeamPicker through the socket and through the CLI
             either switches (signed in) or both refuse with the same sign-in answer

Signed in only with CMUX_AUTH_CREDENTIALS_FILE (the NIGHTLY's memory-only CI sign-in, cmux-cloud-config
auth::launch_sign_in). Without it every signed-in step is walked up to its sign-in refusal and marked
`needs_sign_in` in report.json, never a pass of the signed-in path. Exit 0: every step answered as the
account state says; 1: a step did not; 3: it could not run.

Usage: accounts_team_walk.py --dmg DMG|--app APP --out DIR
"""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("stable_next_ui_journey", HERE / "stable_next_ui_journey.py")
ui = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ui)
smoke = ui.smoke

JOIN_URL = "https://cmux.com/join/agent-walk-unknown-token"
SIGN_IN_WORDS = ("sign in", "signed out", "signed_out")


def refused_for_sign_in(reply) -> bool:
    text = json.dumps(reply, default=str).lower()
    return any(word in text for word in SIGN_IN_WORDS)


class Walk(ui.Journey):
    arm = "fresh"
    carry: Path | None = None

    def shot(self, name: str) -> None:
        if self.out is None or shutil.which("screencapture") is None:
            return
        path = self.out / f"shot-{self.arm}-{len(self.steps):02d}-{name}.png"
        try:
            subprocess.run(["screencapture", "-x", str(path)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=20)
        except (OSError, subprocess.SubprocessError):
            pass

    def palette_titles(self, query: str) -> list[str]:
        found = self.call("palette.query", {"scope": "root", "query": query, "limit": 8})
        return [str(i.get("title") or "") for i in found.get("items") or [] if isinstance(i, dict)]

    def signed_in(self) -> bool:
        return self.call("auth.status").get("signed_in") is True

    def session(self) -> None:
        signed = self.signed_in()
        self.report.setdefault("walk", {})[self.arm] = {"signed_in": signed}

        opened = self.call("settings.open", {"section": "accounts", "focus": True})
        if "error" in opened:  # the error names the sections this build has
            opened = {"accounts_section": opened, **self.call("settings.open", {"focus": True})}
        self.step("accounts", opened.get("opened") is True, {"run": opened, "signed_in": signed})

        titles = self.palette_titles("Invite to Team")
        invite = self.run_action("home.inviteToTeam")
        answered = ("error" not in invite) if signed else refused_for_sign_in(invite)
        self.step("invite", any("Invite" in t for t in titles) and answered,
                  {"palette": titles, "run": invite, "needs_sign_in": not signed})
        if signed:
            self.run_action("closeDialog")

        page = self.run_action("openBrowser", {"url": JOIN_URL, "engine": "cef"}, timeout=90)
        state = self.wait(lambda: (s := self.call("browser.page.state")) and "cmux.com" in str(s.get("url", "")) and s, 60)
        self.step("join", bool(state) and "error" not in page,
                  {"run": page, "state": state, "needs_sign_in": not signed,
                   "note": "a made-up token: the page's answer for an unknown invite; a real join needs a sent invite"})
        back = self.run_action("home.show")
        self.step("join-return", "error" not in back, {"run": back})

        titles = self.palette_titles("Switch Active Team")
        by_socket = self.run_action("openTeamPicker")
        code, by_cli = self.cmux("action", "run", "openTeamPicker")
        same = (refused_for_sign_in(by_socket) and refused_for_sign_in(by_cli)) if not signed else ("error" not in by_socket and code == 0)
        self.step("switch", any("Team" in t for t in titles) and same,
                  {"palette": titles, "socket": by_socket, "cli": [code, by_cli[-300:]], "needs_sign_in": not signed})

    def quit(self) -> None:
        if self.arm != "fresh" or self.carry is None:
            return super().quit()
        reply = self.call("action.run", {"action": "quitKeepSessions"}, timeout=20)
        try:
            status = self.process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            status = None
        copied = carry_home(Path(self.env["HOME"]), self.carry)
        self.step("quit", status == 0, {"run": reply, "exit_status": status, "home_carried": copied})


def carry_home(home: Path, to: Path) -> int:
    """Copies the launch's home (no sockets, no dangling links) for the existing-profile launch."""
    def skip(folder, names):
        out = []
        for name in names:
            try:
                if stat.S_ISSOCK(os.lstat(os.path.join(folder, name)).st_mode):
                    out.append(name)
            except OSError:
                out.append(name)
        return out
    if to.exists():
        shutil.rmtree(to)
    shutil.copytree(home, to, symlinks=True, ignore=skip, ignore_dangling_symlinks=True)
    return sum(1 for _ in to.rglob("*"))


def main() -> int:
    argv = sys.argv[1:]
    out = Path(argv[argv.index("--out") + 1]) if "--out" in argv else None
    carry = Path(tempfile.mkdtemp(prefix="cmux-walk-home-"))
    reports, codes = {}, {}
    try:
        for arm in ("fresh", "existing"):
            Walk.arm, Walk.carry = arm, carry
            arm_out = (out / arm) if out else None
            if arm_out:
                arm_out.mkdir(parents=True, exist_ok=True)

            def prepare(env, arm=arm):
                ui.login_keychain(env)
                if arm == "existing":
                    shutil.copytree(carry, env["HOME"], symlinks=True, dirs_exist_ok=True)

            smoke.AFTER_RENDER = lambda p, s, e, a, o, r: Walk(p, Path(s), e, Path(a), Path(o) if o else None, r).run()
            smoke.PREPARE_HOME = prepare
            args = [a for a in argv]
            if arm_out:
                args[args.index("--out") + 1] = str(arm_out)
            codes[arm] = smoke.main([*args, "--seconds", "5", "--startup-timeout", "120"])
            if arm_out and (arm_out / "report.json").exists():
                reports[arm] = json.loads((arm_out / "report.json").read_text()).get("journey")
            if arm == "fresh" and not any(carry.iterdir()):
                codes["existing"] = 3
                break
    finally:
        shutil.rmtree(carry, ignore_errors=True)
    if out:
        (out / "walk.json").write_text(json.dumps({"codes": codes, "steps": reports}, indent=2, default=str))
    print(json.dumps({"codes": codes}))
    return max(codes.values()) if codes else 3


if __name__ == "__main__":
    sys.exit(main())
