#!/usr/bin/env python3
"""The Cloud start journey a person takes: the new-chat composer of the real app, Cloud picked.

Leo, 2026-11-10: "how did NONE of these work/get tested?", "i already told you to test these", "did you
guys not test these". Every other Cloud journey (cloud-journey.ts, cloud-chat-proof.py,
cloud-chat-matrix.py) drives the CLI or the API with one small repo, so nothing exercised the composer
the way a person does. This one drives the composer's own actions in a launched app and runs a matrix:

  folder:  small-repo, parent (a folder holding several repos), plain (no Git), over-limit (past the
           20 GB copy cap, sparse), none (no folder: Cloud's fresh home)
  account: personal, team (a team the account is in), removed (a team the account is not in, left in the
           app's saved selection the way a removal leaves it)
  mode:    default, bypass (Bypass permissions)

Each cell asserts:
  * says-matches-does: what the composer says (its Cloud refusal "Cloud isn't available for this chat",
    the team it names, the Mode chip) matches what happens;
  * outcome: the start succeeds and the agent replies, or it is refused BEFORE a machine is leased, with
    an actionable message (not a bare Retry);
  * no machine is left behind: every machine this run made is deleted, and a refused start made none.
    Only a machine with positive evidence that this run made it is ever deleted: the app's own creation
    record (composer) or the start's answer (CLI). Any other machine that appears meanwhile (the person's
    own, another run's) is reported and never touched; a cancelled or crashed run deletes what it made too;
  * the chips name what they show: the Mode chip never reads a bare "Mode", the team tag never names a
    team the account is not in. (Truncation of the chips is the gallery's check,
    webviews/src/agent-session/acpmux/cloudComposerChips.gallery.ts, where widths are measured.)

Two drivers, one matrix:

  --app APP   (by hand) launches a tagged DEV build signed in as the agent test account from
              --credentials-file and drives its composer through `debug.agent_pane` (new tab, folder pick,
              run place, Mode menu, Return), the verbs a click or key runs, in a window that never
              activates. No workflow runs it: its cells chat with a real model (no LLM in CI/CD).
  --cli CLI   (live) a running app's own CLI, such as "/Applications/cmux NIGHTLY.app/Contents/Resources/
              bin/cmux" with CMUX_BUNDLE_ID=com.cmuxterm.app.nightly. A Release build answers no `app call`,
              so the composer verbs are out of reach there: each cell starts through `cmux chat --on vm:new
              --from-folder`, the start the composer's Cloud send shares, and the composer-only columns say
              "not readable (Release build)". It never switches the person's team or mode (those cells are
              skipped), never steals focus, and holds /tmp/cmux-live-driver.lock so only one driver works in
              a person's app at a time.

The race (--only raceN, with --app): N composer starts and N `cmux chat --on vm:new` starts begun together in one
app, so the two entry points are timed on the same backend in the same minute (Leo, 2026-12-01, on a CLI chat that
took minutes where New Cloud Chat took 32 s: "creating a machine in gui is not that slow? i think? so what's
happening?"). Each start's row: when its machine was first listed, when it first answered an exec (connected), and
when its agent's transcript held the reply. No folder, the personal account, the default mode.

Output: journey.json and journey.md (one row per cell) in --out; exit 1 when a cell fails or a machine is
left. It never runs in CI (no LLM is called in CI/CD, Lawrence 2026-12-03).
Live, in a person's NIGHTLY after a fix (one command; CMUX_BUNDLE_ID is read from the bundle):
  python3 scripts/cmux-next/cloud-composer-journey.py \
    --cli "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux" --out /tmp/composer-journey
"""

from __future__ import annotations

import argparse
import base64
import fcntl
import hashlib
import importlib.util
import json
import os
import plistlib
import random
import secrets
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '.'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("cloud_chat_matrix", HERE / "cloud-chat-matrix.py")
matrix_mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(matrix_mod)  # type: ignore[union-attr]
Matrix = matrix_mod.Matrix
clean = matrix_mod.clean
small_repo = matrix_mod.small_repo
EVIDENCE_SCAN = matrix_mod.EVIDENCE_SCAN
HUGE_PLAIN_BYTES = matrix_mod.HUGE_PLAIN_BYTES

FOLDERS = ("small-repo", "parent", "plain", "over-limit", "none")
# Opt-in (--untrusted-cell, or --only untrusted): a small repo this Mac does not trust, never trusted first.
# It runs once (personal, default) and must be refused before any lease, naming this Mac as where to trust it.
UNTRUSTED = "untrusted"
UNTRUSTED_WORDS = "this Mac"
ACCOUNTS = ("personal", "team", "removed")
MODES = ("default", "bypass")
# A refusal of a folder past the cap must come before a machine, and fast (size_cap.rs checks first).
OVER_LIMIT_MUST_REFUSE = True
# Words that alone tell a person nothing they can act on.
UNACTIONABLE = re.compile(r"^\s*(retry|try again|something went wrong|error|failed|cloud start failed)\.?\s*$", re.I)
# The agent's own subscription limit (Claude's "You've hit your weekly limit"), said only after a machine is up.
USAGE_LIMIT = re.compile(r"hit your (weekly|daily|usage|session) limit|usage limit", re.I)
UNAVAILABLE = "isn't available for this chat"
LIVE_LOCK = "/tmp/cmux-live-driver.lock"
# Machines other runs name (cloud-chat-matrix cwm-, cloud-chat-proof ccp-, cloud-journey jr-): never ours.
OTHER_RUNS = re.compile(r"^(cwm-|ccp-|jr-|cloud journey)")
STALE_TEAM_DEFAULT = "team_cmuxjourneyremoved0000"
TEAM_KEY = "cmux.auth.selectedTeamID"


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    where = parser.add_mutually_exclusive_group(required=True)
    where.add_argument("--app", help="a tagged DEV app bundle to launch, signed in from --credentials-file (CI)")
    where.add_argument("--cli", help="the CLI of a running app (live: the person's own app)")
    parser.add_argument("--tag", default=f"ccj-{secrets.token_hex(4)}", help="names this run")
    parser.add_argument("--cloud-backend", choices=("staging", "prod"))
    parser.add_argument("--expected-api-origin")
    parser.add_argument("--credentials-file")
    parser.add_argument("--grant-claude-login", action="store_true",
                        help="with --app: the launched app's scratch cmux.json says yes to the Claude login copy")
    parser.add_argument("--seed-claude-login", action="store_true",
                        help="with --app: put $CLAUDE_CODE_OAUTH_TOKEN where a person's Claude sign-in in the app puts it "
                             "(the cmux-cloud-secret Keychain entry the app's Cloud start copies to the machine), for "
                             "the account and each team the run uses; removed when the run ends")
    parser.add_argument("--sweep-vm-ids", default="",
                        help="comma list of machine ids an earlier run left on this account: delete them (signed in "
                             "as the run's agent account) and run no cells")
    parser.add_argument("--untrusted-cell", action="store_true",
                        help="also run one cell (untrusted/personal/default) on a small repo this Mac does not trust, "
                             "skipping the trust step; it passes on a refusal before any lease that names this Mac "
                             "(also chosen by --only untrusted)")
    parser.add_argument("--harness", default="",
                        help="with --cli: the agent each start runs (cmux chat --harness), e.g. codex when the "
                             "default agent's own usage limit is spent")
    parser.add_argument("--team", default=os.environ.get("CMUX_JOURNEY_PRODUCT_TEAM", ""),
                        help="the team cells' team id (a team the account is in)")
    parser.add_argument("--removed-team", default=STALE_TEAM_DEFAULT,
                        help="a team id the account is not in, seeded as the app's saved selection")
    parser.add_argument("--only", default="", help="comma list of cell filters: folder, account or mode names, "
                                                     "or full ids like small-repo/personal/default")
    parser.add_argument("--timeout", type=int, default=600, help="seconds one start may take to reply")
    parser.add_argument("--out", required=True)
    parser.add_argument("--nightly", default="", help="the nightly build this app is (for the report)")
    parser.add_argument("--keep-fixtures", action="store_true")
    args = parser.parse_args(argv)
    if args.app and not (args.cloud_backend and args.expected_api_origin and args.credentials_file):
        parser.error("--app needs --cloud-backend, --expected-api-origin and --credentials-file")
    if args.grant_claude_login and not args.app:
        parser.error("--grant-claude-login works only with --app, the app this run launches")
    # Matrix (cloud-chat-matrix.py) reads these. tests/test_cloud_composer_journey.py fails when Matrix reads one more
    # (run 46487330322: `'Namespace' object has no attribute 'cache_claude_login'` in Matrix.__init__).
    args.login = ""
    args.parallel = 1
    args.cache_claude_login = False  # the composer's Claude sign-in is --grant-/--seed-claude-login
    args.projection_kinds = False
    # Matrix.launch reads these since the matrix took --model-stub and --agents: the composer signs in
    # for real (no stub), and its chats' agent is its own --harness, not Matrix's codex import.
    args.model_stub = False
    args.agents = "claude"
    return args


def selected(only: str, folder: str, account: str, mode: str) -> bool:
    words = [w for w in only.split(",") if w]
    if not words:
        return True
    cell = f"{folder}/{account}/{mode}"
    return any(w == cell or w in (folder, account, mode) for w in words)


# Fixtures ------------------------------------------------------------------------------------------------

def fixture(kind: str, root: Path) -> Path | None:
    path = root / kind
    if kind == "none":
        return None
    if kind in ("small-repo", UNTRUSTED):
        small_repo(path)
    elif kind == "parent":
        # Leo's ~/Projects: a parent of many repos. Small here; what matters is that it is a parent.
        path.mkdir(parents=True)
        for name in ("api", "web", "tools"):
            small_repo(path / name)
        (path / "notes.txt").write_text("a parent folder of several repositories\n")
    elif kind == "plain":
        path.mkdir(parents=True)
        (path / "README.txt").write_text("a plain folder, no Git\n")
        (path / "data.csv").write_text("a,b\n1,2\n")
    elif kind == "over-limit":
        path.mkdir(parents=True)
        (path / "README.txt").write_text("past the 20 GB copy cap (a sparse file)\n")
        with open(path / "disk.img", "wb") as sparse:
            sparse.truncate(HUGE_PLAIN_BYTES)
    return path


# The app ---------------------------------------------------------------------------------------------------

class Journey(Matrix):
    """cloud-chat-matrix's Matrix (launch, sign-in wait, CLI calls, kill) plus the composer verbs."""

    def __init__(self, args):
        super().__init__(args)
        self.composer = False  # set once `debug.agent_pane` answers
        # Machines this run made and has not deleted yet: a cancel, a crashed cell or the end deletes them.
        self.owned: set[str] = set()
        self.cell_creations_before: set[str] | None = None
        self.home_pane: str | None = None  # the pane the cells open their new chat tabs in
        # The first cell's chat pane, in the launch window's own (local) workspace: later cells open their new
        # chat there by target, so a start that focused its machine's workspace never decides where it opens.
        self.launch_pane: str | None = None
        self.seeded_logins: list[str] = []  # the Claude sign-in entries --seed-claude-login stored (removed at the end)

    # -- app calls
    def call(self, method: str, params: dict | None = None, timeout: int = 90) -> dict:
        code, out, err = self.cmux("app", "call", method, json.dumps(params or {}), "--json", timeout=timeout)
        value = self.parsed(out) if code == 0 else {}
        if code != 0:
            problem = self.error(out, err)
            return {"error": problem.get("message") or clean(err or out, 300), "code": problem.get("code")}
        return value

    def pane(self, action: str, pane: str | None = None, timeout: int = 90, **params) -> dict:
        body = {"action": action, **params}
        if pane:
            body["pane"] = pane
        return self.call("debug.agent_pane", body, timeout=timeout)

    def page_text(self, selector: str) -> list[str]:
        value = self.call("debug.page", {"page": "cmux.agent", "action": "query", "selector": selector})
        return [str(e.get("text", "")) for e in (value.get("elements") or []) if isinstance(e, dict)]

    def machine_rows(self) -> dict[str, dict]:
        code, out, _ = self.cmux("cloud", "list-machines", "--json", timeout=60)
        rows = (self.parsed(out).get("machines") or []) if code == 0 else []
        return {r["machine_id"]: r for r in rows if isinstance(r, dict) and r.get("machine_id")}

    def creations(self) -> list[dict]:
        value = self.call("cloud.machines", {}) if self.composer else {}
        return [r for r in (value.get("creations") or []) if isinstance(r, dict)]

    def claude_login_names(self, teams: list[str]) -> list[str]:
        """The Keychain names the app reads a cached Claude login under (CloudCredentialLogin.name): one per scope,
        `personal` and each team id, for the signed-in user."""
        user = str(self.call("auth.status").get("user_id") or "") if self.composer else ""
        if not user:
            return []
        names = []
        for team in ["personal", *[t for t in teams if t]]:
            scope = hashlib.sha256(f"{user}:{team}:".encode()).digest()[:12].hex()
            name = f"CLAUDE_TRANSFER_{scope}"
            if name not in names:
                names.append(name)
        return names

    def seed_claude_login(self, token: str, teams: list[str]) -> str:
        """Store `token` as a person's Claude sign-in in the app stores it (`cmux cloud secret set`, the envelope
        CloudCredentialLogin.store writes), so a Cloud start copies it to the machine. Answers a problem, or ''."""
        if not re.fullmatch(r"sk-ant-oat01-[A-Za-z0-9_-]{20,}", token or ""):
            return "CLAUDE_CODE_OAUTH_TOKEN is unset or not a Claude login token"
        names = self.claude_login_names(teams)
        if not names:
            return "the app names no signed-in user"
        envelope = json.dumps({"created": time.time(), "credential": base64.b64encode(token.encode()).decode()})
        for name in names:
            done = subprocess.run([self.cli, "cloud", "secret", "set", name], env=self.env, input=envelope,
                                  capture_output=True, text=True, timeout=70)
            if done.returncode != 0:
                return f"cloud secret set {name}: {clean(done.stderr or done.stdout, 200)}"
            self.seeded_logins.append(name)
        return ""

    def unseed_claude_login(self) -> None:
        for name in self.seeded_logins:
            subprocess.run([self.cli, "cloud", "secret", "rm", name], env=self.env, capture_output=True, timeout=70)
        self.seeded_logins = []

    def team_id(self) -> str:
        return str(self.call("auth.status").get("team_id") or "") if self.composer else ""

    def switch_team(self, team: str) -> str:
        """The palette's Switch Active Team (openTeamPicker), as a person picks it."""
        value = self.call("action.run", {"action": "openTeamPicker", "args": {"team": team}})
        if value.get("error"):
            return f"switch to {team}: {value['error']}"
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if self.team_id() == team:
                return ""
            time.sleep(1)
        return f"switch to {team}: the app still works in {self.team_id() or 'no team'}"

    def bundle_id(self) -> str:
        with open(Path(self.args.app) / "Contents/Info.plist", "rb") as handle:
            return plistlib.load(handle).get("CFBundleIdentifier", "")

    def seed_stale_team(self, team: str) -> str:
        """Quit, write `team` into every saved team selection key the app has, relaunch: what a removal from
        a team leaves on a person's Mac. Answers a problem, or ''."""
        bundle = self.bundle_id()
        self.cmux("app", "quit", "--json", timeout=30)
        if self.launcher is not None:
            try:
                self.launcher.wait(timeout=60)
            except subprocess.TimeoutExpired:
                return "the app did not quit to seed the stale team"
            self.launcher = None
        exported = subprocess.run(["defaults", "export", bundle, "-"], capture_output=True)
        keys = []
        if exported.returncode == 0:
            keys = [k for k in plistlib.loads(exported.stdout) if k.startswith(TEAM_KEY)]
        for key in keys or [TEAM_KEY]:
            subprocess.run(["defaults", "write", bundle, key, "-string", team], check=False)
        problem = self.launch()
        if problem:
            return problem
        self.composer = "error" not in self.call("debug.agent_pane", {"action": "engine"})
        return ""


# One cell --------------------------------------------------------------------------------------------------

def actionable(message: str) -> bool:
    message = (message or "").strip()
    return len(message) >= 20 and not UNACTIONABLE.match(message)


def answer_prompt(word: str) -> tuple[str, str]:
    """A prompt whose answer holds a token the prompt does not: the reply proves the agent answered."""
    a, b = random.randint(11, 49), random.randint(11, 49)
    return (f"What is {a} plus {b}? Answer with only the number, then a space, then the word {word}. "
            "Do not run any command."), f"{a + b} {word}"


def guest_has(journey: Journey, machine: str, needle: str) -> bool:
    """Whether the agent's transcript on the machine holds `needle` (the reply's token)."""
    command = ('for d in "$HOME/.claude/projects" /home/cmux/.claude/projects /root/.claude/projects '
               '"$HOME/.codex/sessions" /home/cmux/.codex/sessions; do [ -d "$d" ] && grep -rlF -- '
               f'{json.dumps(needle)} "$d" 2>/dev/null; done | head -n 1')
    code, out, _ = journey.cmux("cloud", "exec", "--target", f"machine:{machine}", "--command", command, "--json",
                                timeout=120)
    answer = journey.parsed(out) if code == 0 else {}
    return bool(str(answer.get("stdout") or "").strip())


def guest_peek(journey: Journey, machine: str) -> str:
    """What the machine shows when the reply never came: its agents' transcript folders and the newest
    transcript's last lines (no reply token: did the agent start, ask for a sign-in, or fail?)."""
    command = ('for d in "$HOME/.claude/projects" /home/cmux/.claude/projects /root/.claude/projects '
               '"$HOME/.codex/sessions" /home/cmux/.codex/sessions; do [ -d "$d" ] && echo "dir $d"; done; '
               'f=$(ls -t $(find "$HOME" /home/cmux /root -path "*/.claude/projects/*.jsonl" -o '
               '-path "*/.codex/sessions/*.jsonl" 2>/dev/null) 2>/dev/null | head -n 1); '
               '[ -n "$f" ] && echo "newest $f" && tail -c 1500 "$f"; '
               'pgrep -fl "claude|codex|acpmux" 2>/dev/null | head -n 5')
    code, out, err = journey.cmux("cloud", "exec", "--target", f"machine:{machine}", "--command", command, "--json",
                                  timeout=120)
    answer = journey.parsed(out) if code == 0 else {}
    return clean(str(answer.get("stdout") or err or out), 1800)


def creation_ids(journey: Journey) -> set[str]:
    """The machines the app's own creation record names (`cloud.machines` creations)."""
    return {str(r.get("machine_id") or r.get("id") or "") for r in journey.creations()} - {""}


def machine_name(row: dict) -> str:
    """A `cloud list-machines` row's name, as the app's start card names the machine."""
    for key in ("name", "title", "display_name", "displayName"):
        value = row.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ""


def owned_and_seen(made_by_us: set[str], before: set[str], now: set[str]) -> tuple[list[str], list[str]]:
    """Which machines are this cell's to delete, and which only appeared. Ours: positive evidence only
    (`made_by_us`: the app's creations new since the cell began, or the start's answered machine). A new
    id with no such evidence (the person started a machine meanwhile, or another run did) is seen, never
    deleted: the account is the person's, and a machine of theirs holds their work."""
    owned = sorted(made_by_us - before)
    seen = sorted((now - before) - set(owned))
    return owned, seen


def new_machines(journey: Journey, before: set[str], creations_before: set[str]) -> tuple[list[str], list[str]]:
    """The machines this app made since the cell began (its creation record), and the other new ones."""
    rows = journey.machine_rows()
    seen_ids = {m for m, row in rows.items() if not OTHER_RUNS.match(str(row.get("title") or ""))}
    return owned_and_seen(creation_ids(journey) - creations_before, before, seen_ids)


def sweep(journey: Journey) -> list[str]:
    """Deletes every machine this run made and still holds (`owned`); returns those that would not go."""
    left = [m for m in sorted(journey.owned) if not journey.kill(m)]
    journey.owned = set(left)
    return left


def pane_mode_chip(journey, pane):
    """The cell's own pane's Mode chip as drawn (chat_state's composer chips, keyed by their menu label),
    never a page-wide query that also reads other panes' chips."""
    chips = journey.pane("chat_state", pane).get("composer") or {}
    value = chips.get("Mode") if isinstance(chips, dict) else None
    return str(value).strip() if value is not None else ""


def composer_snapshot(journey, pane, chip):
    """The chip text next to what the composer decided it from (the debug chat_state verb's
    composerInputs and runPlace) and the Cloud start it sent, for a red that reads a bare "Mode"."""
    state = journey.pane("chat_state", pane)
    return {
        "chip": chip,
        "inputs": state.get("composerInputs"),
        "run_place": state.get("runPlace"),
        "chips": state.get("composer"),
        "session_id": state.get("sessionId"),
        "error": state.get("error"),
    }


def cell_composer(journey: Journey, folder_kind: str, folder: Path | None, account: str, mode: str,
                  team_for_account: str, timeout: int) -> dict:
    cell = {"folder": folder_kind, "account": account, "mode": mode, "driver": "composer", "problems": []}
    problems = cell["problems"]
    before = set(journey.machine_rows())
    creations_before = creation_ids(journey)
    journey.cell_creations_before = creations_before  # a crash in this cell still finds what it made
    started = time.monotonic()

    # A new agent chat, as New Agent Chat makes it (no focus), then the composer's own picks. Untargeted
    # palette.newAgentChat is the open frame-pacing's transcript run uses on the same runners; after
    # new.agentChat.tab there, no pane showed an agent tab in any cell (run 42941064792).
    # A start opens its chat in the machine's own workspace and focus follows it; the next chat then opened
    # beside it on a New Tab page with no composer (run 43021965230's removed cells). Back to the first
    # workspace, then open, then take the pane the open added.
    # Run 43071400243: after the first start, every later chat opened in the machine's workspace, a chat on
    # that machine ("Cloud isn't available for this chat", code unsupported). So later cells open by target
    # in the first cell's pane, in the launch window's local workspace.
    # action.run answers within the control plane's 2 s deadline; on a busy runner the open can miss it and
    # still apply (code `timeout`: ControlError+ActionRun.swift), so a timeout waits for the pane, never fails
    # the cell or opens a second chat (run 43079388412: "action.run did not finish within 1999 ms").
    def still_opening(answer: dict) -> bool:
        return answer.get("code") == "timeout"

    # Run 43127241675: a Cloud start closes its New Tab, and with it the launch pane when that was its only tab
    # ("No pane matches pane_…"), so a later cell's open by that pane found nothing. A person's New Agent Chat then
    # opens where focus is, the machine's workspace. The harness opens each later chat on this Mac by name
    # (`host: local`, New Agent Chat On… > this Mac, AgentChatDestinations.local), which makes a local workspace
    # when none is left, and takes the pane the open answers with.
    opened: dict = {}
    if journey.launch_pane:
        journey.home_pane = None  # the launch pane may be gone; the open's answer, else the untargeted read, names it
        opened = journey.call("action.run", {"action": "palette.newAgentChat", "args": {"host": "local"}, "wait": True})
        cell["targeted_open"] = {"host": "local", "answer": opened}
        answered = opened.get("result") if isinstance(opened.get("result"), dict) else opened
        if isinstance(answered.get("pane"), str) and answered["pane"]:
            journey.home_pane = answered["pane"]
    targeted = bool(journey.launch_pane) and (not opened.get("error") or still_opening(opened))
    if not targeted:
        journey.call("action.run", {"action": "selectWorkspaceByNumber", "index": 1})
    # The panes showing an agent tab now (untargeted: the focused one, or every one when none is focused).
    shown = journey.pane("chat_state", journey.home_pane) if journey.home_pane else journey.pane("chat_state")
    listed_before = set(shown.get("agent_panes") or ([shown["pane"]] if shown.get("pane") else []))
    if not targeted:
        opened = journey.call("action.run", {"action": "palette.newAgentChat"})
    cell["open_answer"] = opened
    if opened.get("error") and not still_opening(opened):
        cell["result"] = f"fail: new chat tab: {opened['error']}"
        return cell
    state, pane = {}, None
    for attempt in range(30):
        state = journey.pane("chat_state", journey.home_pane)
        if state.get("pane") and not state.get("error"):
            pane = state["pane"]
            # The pane can still show the last cell's tab while the new one opens (a timed-out open above):
            # wait for a new chat's composer (runPlace.freshChat) before taking it, up to the loop's end.
            fresh = (state.get("runPlace") or {}).get("freshChat")
            if fresh is not False or attempt >= 20:
                break
            time.sleep(1)
            continue
        # Several panes show a chat (an earlier cell's Cloud chat opened in its machine's workspace): the one
        # the open added, else the pane the first cell used while it still shows an agent tab, else the newest.
        listed = [p for p in (state.get("agent_panes") or []) if isinstance(p, str)]
        added = [p for p in listed if p not in listed_before]
        if added:
            journey.home_pane = added[-1]
        elif listed and (not journey.home_pane or journey.home_pane not in listed):
            journey.home_pane = listed[-1]
        time.sleep(1)
    journey.home_pane = journey.home_pane or pane
    journey.launch_pane = journey.launch_pane or pane
    if not pane:
        cell["result"] = (f"fail: no new chat pane ({clean(str(state.get('error')), 200)}; "
                          f"the open said {clean(json.dumps(opened), 160)})")
        return cell
    if folder is not None:
        picked = journey.pane("pick_folder", pane, cwd=str(folder))
        if picked.get("error"):
            problems.append(f"folder pick: {picked['error']}")
        # A folder the person has not trusted asks first; the composer's own button answers. The untrusted
        # cell leaves the question unanswered: the start must refuse it before a lease.
        if folder_kind != UNTRUSTED:
            journey.pane("click", pane, text="Trust")  # trust.trust
    run = journey.pane("run_mode", pane, mode="cloud")
    cell["run_mode"] = run.get("runMode")
    if run.get("error") or run.get("runMode") != "cloud":
        problems.append(f"Cloud pick: {run.get('error') or run.get('runMode')}")
        cell["run_place_at_pick"] = journey.pane("chat_state", pane).get("runPlace")

    # What the composer says before Return: the team it names, the Mode chip, any Cloud refusal.
    cell["team_tag"] = " ".join(journey.page_text(".acpmux-team-tag-name")).strip()
    if account == "removed" and journey.args.removed_team and journey.args.removed_team in cell["team_tag"]:
        problems.append("the team tag names a team the account is not in")
    mode_chip = pane_mode_chip(journey, pane)
    cell["mode_chip"] = mode_chip
    # The page-wide read the cell used before (debug.page query: every agent pane's chips, not this one's):
    # run 43098103951 read "Mode" there while this pane's own chip read "Manual". Kept for comparison.
    cell["mode_chip_page_wide"] = " ".join(journey.page_text(".acpmux-access-trigger .acpmux-mode-text")).strip()
    cell["composer_before_mode"] = composer_snapshot(journey, pane, mode_chip)
    if mode_chip == "Mode":
        problems.append('the Mode chip reads a bare "Mode"')
    if mode == "bypass":
        menu = journey.pane("open_menu", pane, label="Mode")  # the Mode picker's own label (PICKER_LABELS.mode)
        if menu.get("error"):
            problems.append(f"no Mode menu with Cloud picked ({clean(str(menu['error']), 120)})")
        clicked = journey.pane("click", pane, text="Bypass permissions")
        if clicked.get("error"):
            problems.append(f"Mode menu offers no Bypass permissions with Cloud picked ({clean(clicked['error'], 120)})")
        journey.pane("close_menus", pane)
        cell["mode_chip_after"] = pane_mode_chip(journey, pane)
        cell["composer_after_mode"] = composer_snapshot(journey, pane, cell["mode_chip_after"])
        if cell["mode_chip_after"] and "Bypass" not in cell["mode_chip_after"]:
            problems.append(f"the Mode chip reads {cell['mode_chip_after']!r} after picking Bypass permissions")
    said_unavailable_before = any(UNAVAILABLE in t for t in journey.page_text(".acpmux-composer, .acpmux-composer-strip"))

    # Return.
    word = f"cj{secrets.token_hex(4)}"
    prompt, reply_token = answer_prompt(word)
    sent = journey.pane("compose_send", pane, text=prompt, timeout=60)
    cell["sent"] = sent.get("sent")
    if sent.get("error"):
        # No composer took the prompt (the pane shows a New Tab page): nothing can start, so no 600 s wait.
        cell["after_send"] = {"compose_send": sent, "composer": journey.pane("chat_state", pane).get("composer")}
        problems.append(f"compose_send: {clean(str(sent['error']), 160)}")
        journey.call("action.run", {"action": "closeTab", "target": pane})
        cell["outcome"] = "not sent"
        cell["seconds"] = round(time.monotonic() - started, 1)
        cell["result"] = "fail: " + "; ".join(problems)
        return cell
    if sent.get("sent") is not True:
        # Why the composer kept the draft, read right after Send: its own answer (`blocked`: the send's
        # gate, when the app says), the chips and Cloud state as drawn, and every notice on the page.
        after = journey.pane("chat_state", pane)
        cell["after_send"] = {
            "compose_send": {k: v for k, v in sent.items() if k != "sent"},
            "composer": after.get("composer"),
            "cloudSignedIn": after.get("cloudSignedIn"),
            "notices": [clean(t, 200) for t in journey.page_text(
                "[role='alert'], [role='status'], .acpmux-composer-notice, .acpmux-composer-strip")][:8],
        }
    said_unavailable = said_unavailable_before or any(UNAVAILABLE in t for t in journey.page_text("body"))
    cell["said_unavailable"] = said_unavailable

    # Follow the start: the card fails (it stays), or the tab closes into the machine's chat.
    outcome, message, deadline = "", "", time.monotonic() + timeout
    recorded: set[str] = set()  # this cell's machines, from the app's creation record while it still lists them
    start_names: set[str] = set()  # the machine names this cell's start card showed (CloudStartProgress.machine)
    while time.monotonic() < deadline:
        # The record drops a creation once its workspace opens, so read it on every pass and own it at once
        # (also for a cancel mid-start): read only after the loop, a started cell's machine could be missed.
        fresh = (creation_ids(journey) - creations_before) - before
        recorded |= fresh
        journey.owned |= fresh
        if cell.get("run_mode") != "cloud" and sent.get("sent") is True:
            outcome, message = "not cloud", f"the run row read {cell.get('run_mode')!r}, so the send stayed local"
            break
        progress = journey.pane("run_mode", pane)
        if progress.get("error"):
            outcome = "started"  # the start closed this tab: the chat is the machine's
            break
        start = progress.get("cloudStart") or {}
        if isinstance(start, dict) and isinstance(start.get("machine"), str) and start["machine"].strip():
            start_names.add(start["machine"].strip())  # the start's own card names its machine
        if isinstance(start, dict) and start.get("state") == "failed":
            outcome, message = "refused", str(start.get("message") or "")
            cell["refused_here"] = bool(start.get("refusedHere"))
            cell["retryable"] = bool(start.get("retryable"))
            cell["code"] = start.get("code")
            break
        if isinstance(start, dict) and start.get("ask"):
            outcome, message = "asked", str((start.get("ask") or {}).get("title") or "")
            break
        if sent.get("sent") is not True and not start:
            outcome = "kept"
            message = str(sent.get("blocked") or "") or " ".join(
                journey.page_text("[role='alert'], .acpmux-composer-notice")).strip()
            break
        time.sleep(3)
    cell["outcome"] = outcome or "timeout"
    if outcome == "started":
        # This tab closed into the machine's chat (and its pane, when that was its only tab): the next cell opens
        # its chat on this Mac by name.
        journey.home_pane = None
    cell["message"] = clean(message, 300)
    made, seen = new_machines(journey, before, creations_before)
    made = sorted(set(made) | recorded)
    seen = [m for m in seen if m not in recorded]
    journey.owned.update(made)
    cell["machines_made"] = made
    if seen:
        cell["machines_seen_not_ours"] = seen

    # Says vs does.
    if said_unavailable and (outcome == "started" or made):
        problems.append("the composer said Cloud isn't available, yet a start ran")
    # Outcome rules.
    untrusted_rules(folder_kind, outcome, message, problems)
    if outcome == "started":
        if folder_kind == "over-limit" and OVER_LIMIT_MUST_REFUSE:
            problems.append("a folder past the copy cap was started instead of refused")
        if account == "removed":
            current = journey.team_id()
            if current == team_for_account:
                problems.append("started in a team the account is not in")
        # The reply is read from the machine the app's record names; one only seen is read too (reading
        # deletes nothing), but it is not ours to delete, so the cell says so.
        if not made:
            # Positive evidence for a machine the record no longer names: its agent's transcript holds this
            # cell's own prompt word (cj + 8 random hex), which no other run or person sends (run 43071400243
            # left vm_9f340437d7c0cbb6d188 because the record had dropped it).
            # Or its row's name is the one this cell's own start card showed (run 43098103951 left
            # vm_442dc624e8cf21b72077: the record had dropped it and its signed-out agent never saw the prompt).
            rows = journey.machine_rows() if start_names else {}
            by_name = [m for m in seen if start_names and machine_name(rows.get(m) or {}) in start_names]
            ours = by_name or [m for m in seen if guest_has(journey, m, word)]
            if by_name:
                cell["owned_by_start_card"] = sorted(by_name)
            if ours:
                made = sorted(ours)
                seen = [m for m in seen if m not in ours]
                journey.owned.update(made)
                cell["machines_made"] = made
                cell["machines_seen_not_ours"] = seen
                cell["owned_by_prompt_word"] = made
        machine = made[0] if made else (seen[0] if seen else "")
        if machine and not made:
            problems.append(f"started {machine}, which the app's creation record does not name: not deleted")
        replied = False
        reply_deadline = time.monotonic() + timeout
        while machine and time.monotonic() < reply_deadline:
            if guest_has(journey, machine, reply_token):
                replied = True
                break
            time.sleep(10)
        cell["replied"] = replied
        if not replied:
            if machine:
                cell["guest_peek"] = guest_peek(journey, machine)
            problems.append("started, but no reply from the agent" if machine else "started, but no machine to read")
    elif outcome in ("refused", "kept"):
        if made:
            why = " by the agent's own usage limit on that machine" if USAGE_LIMIT.search(message) else ""
            problems.append(f"refused AFTER leasing a machine ({', '.join(made)}){why}")
        if not actionable(message):
            problems.append(f"the refusal is not actionable: {clean(message, 120)!r}")
        if folder_kind in ("small-repo", "plain", "none") and account != "removed":
            problems.append("a start that should run was refused")
    elif outcome == "asked":
        problems.append(f"the start waits on a question CI cannot answer: {clean(message, 120)}")
    else:
        problems.append(f"no outcome within {timeout} s")

    # Leave nothing behind.
    left = [m for m in cell["machines_made"] if not journey.kill(m)]
    journey.owned.difference_update(set(cell["machines_made"]) - set(left))
    cell["machines_left"] = left
    if left:
        problems.append(f"machines left: {', '.join(left)}")
    journey.call("action.run", {"action": "closeTab", "target": pane})
    cell["seconds"] = round(time.monotonic() - started, 1)
    cell["result"] = "pass" if not problems else "fail: " + "; ".join(problems)
    return cell


def cell_cli(journey: Journey, folder_kind: str, folder: Path | None, account: str, mode: str,
             timeout: int) -> dict:
    """Live: the start the composer shares, through the person's app's CLI. Composer columns unreadable."""
    cell = {"folder": folder_kind, "account": account, "mode": mode, "driver": "cli", "problems": [],
            "team_tag": "not readable (Release build)", "mode_chip": "not readable (Release build)"}
    if account != "personal" or mode != "default":
        cell["result"] = "skipped: live mode never switches the person's team or mode"
        return cell
    problems = cell["problems"]
    before = set(journey.machine_rows())
    started = time.monotonic()
    word = f"cj{secrets.token_hex(4)}"
    prompt, reply_token = answer_prompt(word)
    words = ["chat", "--on", "vm:new", "--prompt", prompt, "--wait", "--timeout", f"{timeout}s", "--json"]
    if folder is not None:
        words[3:3] = ["--from-folder", str(folder)]
    if journey.args.harness:
        words[3:3] = ["--harness", journey.args.harness]
    # The composer cell clicks Trust on its folder; a Cloud copy is trusted on the machine only when this Mac
    # trusts the source, so the CLI cell trusts it the same way first and puts it back to unknown after.
    trusted = folder is not None and folder_kind not in ("over-limit", UNTRUSTED) and \
        journey.cmux("setup", "trust", str(folder), "--level", "trusted", timeout=60)[0] == 0
    try:
        code, out, err = journey.cmux(*words, timeout=timeout + 120)
    finally:
        if trusted:
            journey.cmux("setup", "trust", str(folder), "--level", "unknown", timeout=60)
    answer = journey.parsed(out) if code == 0 else {}
    # Ours only by the start's own answer; a refused start answers no machine, so any new one is only seen
    # (a lease after a refusal shows as seen, and fails the cell below without deleting it).
    made, seen = owned_and_seen({str(answer["machine_id"])} if answer.get("machine_id") else set(), before,
                                set(journey.machine_rows()))
    journey.owned.update(made)
    cell["machines_made"] = made
    if seen:
        cell["machines_seen_not_ours"] = seen
    untrusted_rules(folder_kind, "started" if code == 0 else "refused",
                    "" if code == 0 else (journey.error(out, err).get("message") or clean(err or out, 300)), problems)
    if code == 0:
        cell["outcome"] = "started"
        cell["replied"] = reply_token in str(answer.get("reply") or "")
        if folder_kind == "over-limit":
            problems.append("a folder past the copy cap was started instead of refused")
        if not cell["replied"]:
            problems.append("started, but no reply from the agent")
    else:
        message = journey.error(out, err).get("message") or clean(err or out, 300)
        cell["outcome"], cell["message"] = "refused", clean(message, 300)
        if made or seen:
            made = made or seen
            why = " by the agent's own usage limit on that machine" if USAGE_LIMIT.search(message) else ""
            problems.append(f"refused AFTER leasing a machine ({', '.join(made)}){why}")
        if not actionable(message):
            problems.append(f"the refusal is not actionable: {clean(message, 120)!r}")
        if folder_kind in ("small-repo", "plain", "none"):
            problems.append("a start that should run was refused")
    left = [m for m in cell["machines_made"] if not journey.kill(m)]
    journey.owned.difference_update(set(cell["machines_made"]) - set(left))
    cell["machines_left"] = left
    if left:
        problems.append(f"machines left: {', '.join(left)}")
    cell["seconds"] = round(time.monotonic() - started, 1)
    cell["result"] = "pass" if not problems else "fail: " + "; ".join(problems)
    return cell


# The race: N composer starts against N CLI starts ----------------------------------------------------

RACE = re.compile(r"race(\d+)")


def race_count(only: str) -> int:
    """`--only raceN`: N starts by each entry point (1 to 10); 0 for any other filter."""
    found = RACE.fullmatch(only.strip())
    return min(max(int(found.group(1)), 1), 10) if found else 0


def race_token_command(tokens: dict[str, str]) -> str:
    """One exec that says which driver's reply the machine's transcripts hold: `composer`, `cli`, or nothing."""
    dirs = ('"$HOME/.claude/projects" /home/cmux/.claude/projects /root/.claude/projects '
            '"$HOME/.codex/sessions" /home/cmux/.codex/sessions')
    checks = "; ".join(f'grep -rqsF -- {json.dumps(token)} $d 2>/dev/null && echo {driver}'
                       for driver, token in sorted(tokens.items()))
    return f"d='{dirs}'; d=$(eval echo $d); {checks}; echo up"


def race_rows(sends: list[dict], machines: dict[str, dict]) -> list[dict]:
    """One row per start. A CLI start names its machine in its answer. A composer start is paired with the
    machine its start card named, else with the composer machines left, in the order they were first listed
    (`paired: "order"`: an estimate, said so in the row)."""
    rows, taken = [], set()
    by_name = {m.get("title"): mid for mid, m in machines.items() if m.get("title")}
    for send in sends:
        mid = send.get("machine") or by_name.get(send.get("card_machine") or "")
        if mid and mid in machines and mid not in taken:
            taken.add(mid)
            send = {**send, "machine": mid, "paired": "answer" if send["driver"] == "cli" else "card"}
        else:
            send = {**send, "machine": ""}
        rows.append(send)
    for driver in ("composer", "cli"):
        free = sorted((mid for mid, m in machines.items() if mid not in taken and m.get("driver") == driver),
                      key=lambda mid: machines[mid].get("listed", 0))
        for row in rows:
            if row["driver"] == driver and not row["machine"] and free:
                row["machine"], row["paired"] = free.pop(0), "order"
                taken.add(row["machine"])
    for row in rows:
        seen = machines.get(row["machine"]) or {}
        for key in ("listed", "connected", "replied"):
            at = seen.get(key)
            row[f"{key}_s"] = round(at - row["began"], 1) if at is not None else None
        row["status"] = seen.get("status", "")
    return rows


def race_table(rows: list[dict]) -> str:
    def cell(value):
        return "-" if value is None else str(value)
    lines = ["| Entry point | # | Machine listed (s) | Connected (s) | Reply (s) | Paired by | Note |",
             "|---|---|---|---|---|---|---|"]
    for row in rows:
        note = clean(str(row.get("message") or ""), 140).replace("|", "/")
        lines.append(f"| {row['driver']} | {row['index']} | {cell(row.get('listed_s'))} | {cell(row.get('connected_s'))} "
                     f"| {cell(row.get('replied_s'))} | {row.get('paired', '')} | {note} |")
    for driver in ("composer", "cli"):
        mine = [r for r in rows if r["driver"] == driver]
        done = sorted(r["replied_s"] for r in mine if r.get("replied_s") is not None)
        middle = done[len(done) // 2] if done else None
        lines.append(f"| **{driver}** | {len(done)} of {len(mine)} replied | | | median {cell(middle)} | | |")
    return "\n".join(lines) + "\n"


def race(journey: Journey, count: int, timeout: int) -> dict:
    """`count` composer starts and `count` CLI starts, each pair begun together; every new machine is followed
    until its agent replied or `timeout` passed. Deletes the machines it has evidence it made."""
    before = set(journey.machine_rows())
    creations_before = creation_ids(journey)
    journey.cell_creations_before = creations_before
    word = {driver: f"rc{secrets.token_hex(4)}" for driver in ("composer", "cli")}
    asked = {driver: answer_prompt(word[driver]) for driver in word}  # (prompt, reply token)
    tokens = {driver: asked[driver][1] for driver in asked}
    command = race_token_command(tokens)
    clock = time.monotonic()
    sends: list[dict] = []
    lock = threading.Lock()

    def now() -> float:
        return round(time.monotonic() - clock, 1)

    def cli_start(row: dict) -> None:
        words = ["chat", "--on", "vm:new", "--prompt", asked["cli"][0], "--wait", "--timeout", f"{timeout}s", "--json"]
        if journey.args.harness:
            words[3:3] = ["--harness", journey.args.harness]
        code, out, err = journey.cmux(*words, timeout=timeout + 120)
        answer = journey.parsed(out)
        problem = journey.error(out, err) if code != 0 else {}
        details = problem.get("details") if isinstance(problem.get("details"), dict) else {}
        with lock:
            row["answered"] = now()
            row["exit"] = code
            row["machine"] = str(answer.get("machine_id") or details.get("machine_id") or "")
            row["stages_ms"] = answer.get("stages_ms")
            if code != 0:
                row["message"] = clean(str(problem.get("message") or err or out), 300)
                row["code"] = problem.get("code")

    threads = []
    for index in range(1, count + 1):
        # The composer's start: a new chat on this Mac, Cloud picked, Return.
        opened = journey.call("action.run", {"action": "palette.newAgentChat", "args": {"host": "local"}, "wait": True})
        answered = opened.get("result") if isinstance(opened.get("result"), dict) else opened
        pane = answered.get("pane") if isinstance(answered.get("pane"), str) and answered.get("pane") else None
        for _ in range(30):
            state = journey.pane("chat_state", pane)
            if state.get("pane") and not state.get("error") and (state.get("runPlace") or {}).get("freshChat") is not False:
                pane = state["pane"]
                break
            time.sleep(1)
        row = {"driver": "composer", "index": index, "pane": pane}
        picked = journey.pane("run_mode", pane, mode="cloud")
        if picked.get("error") or picked.get("runMode") != "cloud":
            row.update(began=now(), message=f"Cloud pick: {picked.get('error') or picked.get('runMode')}")
        else:
            sent = journey.pane("compose_send", pane, text=asked["composer"][0], timeout=60)
            row["began"] = now()
            if sent.get("error") or sent.get("sent") is not True:
                row["message"] = f"compose_send: {clean(str(sent.get('error') or sent.get('blocked') or sent), 200)}"
        with lock:
            sends.append(row)
        # The CLI's start, begun beside it.
        mine = {"driver": "cli", "index": index, "began": now()}
        with lock:
            sends.append(mine)
        thread = threading.Thread(target=cli_start, args=(mine,), daemon=True)
        thread.start()
        threads.append(thread)
        # The composer start's card names its machine a moment after Return, while its tab is still the pane's.
        for _ in range(4):
            card = journey.pane("run_mode", pane).get("cloudStart") if pane and "message" not in row else None
            if isinstance(card, dict) and isinstance(card.get("machine"), str) and card["machine"].strip():
                row["card_machine"] = card["machine"].strip()
                break
            if isinstance(card, dict) and card.get("state") == "failed":
                row["message"] = clean(str(card.get("message") or "the start failed"), 300)
                break
            time.sleep(1)

    machines: dict[str, dict] = {}

    def probe(mid: str) -> None:
        code, out, _ = journey.cmux("cloud", "exec", "--target", f"machine:{mid}", "--command", command, "--json", timeout=60)
        said = str((journey.parsed(out) if code == 0 else {}).get("stdout") or "").split()
        at = now()
        with lock:
            seen = machines[mid]
            if "up" in said:
                seen.setdefault("connected", at)
            for driver in tokens:
                if driver in said:
                    seen["driver"] = driver
                    seen.setdefault("replied", at)

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        rows = journey.machine_rows()
        made = creation_ids(journey) - creations_before
        at = now()
        with lock:
            answered_ids = {s["machine"] for s in sends if s.get("machine")}
            for mid, row in rows.items():
                if mid in before or OTHER_RUNS.match(str(row.get("title") or "")):
                    continue
                seen = machines.setdefault(mid, {"listed": at, "title": machine_name(row)})
                seen["status"] = str(row.get("status") or "")
                if mid in answered_ids:
                    seen["driver"] = "cli"
                elif mid in made or seen["title"] in {s.get("card_machine") for s in sends}:
                    seen.setdefault("driver", "composer")
            waiting = [mid for mid, seen in machines.items() if mid in rows and "replied" not in seen]
            finished = all("answered" in s for s in sends if s["driver"] == "cli")
            expected = sum(1 for s in sends if "message" not in s or s.get("machine"))
        if finished and not waiting and len(machines) >= expected:
            break
        probes = [threading.Thread(target=probe, args=(mid,), daemon=True) for mid in waiting]
        for thread in probes:
            thread.start()
        for thread in probes:
            thread.join(90)
        time.sleep(2)
    for thread in threads:
        thread.join(5)
    with lock:
        table = race_rows([dict(s) for s in sends], {mid: dict(seen) for mid, seen in machines.items()})
        # Ours to delete: a machine a CLI answer named, one the app's creation record or a start card names, or one
        # whose transcript holds this race's own reply token. Any other new machine is reported, never deleted.
        ours = {mid for mid, seen in machines.items() if seen.get("driver")}
    journey.owned |= ours
    left = [mid for mid in sorted(ours) if not journey.kill(mid)]
    journey.owned.difference_update(ours - set(left))
    return {"count": count, "rows": table, "machines_made": sorted(ours), "machines_left": left,
            "machines_seen_not_ours": sorted(set(machines) - ours)}


def untrusted_rules(folder_kind: str, outcome: str, message: str, problems: list[str]) -> None:
    """The untrusted cell: refused before any lease (the shared rules catch a lease), naming this Mac."""
    if folder_kind != UNTRUSTED:
        return
    if outcome == "started":
        problems.append("a folder this Mac does not trust was started instead of refused")
    elif outcome in ("refused", "kept") and UNTRUSTED_WORDS not in message:
        problems.append(f"the untrusted-folder refusal does not name {UNTRUSTED_WORDS}: {clean(message, 120)!r}")


# Report ----------------------------------------------------------------------------------------------------

def grid(cells: list[dict]) -> str:
    rows = ["| Folder | Account | Mode | Result | Outcome | Composer said | Mode chip | Machines made / left | s |",
            "|---|---|---|---|---|---|---|---|---|"]
    for c in cells:
        result = c.get("result", "")
        mark = "pass" if result == "pass" else ("skip" if result.startswith("skipped") else "**RED**")
        if mark == "skip":
            result = result.removeprefix("skipped: ")
        said = "Cloud unavailable" if c.get("said_unavailable") else (
            c.get("message") if c.get("outcome") == "kept" else (c.get("team_tag") or ""))
        detail = result if mark != "pass" else ""
        rows.append("| {f} | {a} | {m} | {mark}{d} | {o} | {s} | {chip} | {made} / {left} | {sec} |".format(
            f=c.get("folder"), a=c.get("account"), m=c.get("mode"), mark=mark,
            d=(": " + clean(detail.removeprefix("fail: "), 220).replace("|", "/")) if detail else "",
            o=c.get("outcome", ""), s=clean(said, 60).replace("|", "/"),
            chip=clean(str(c.get("mode_chip_after") or c.get("mode_chip") or ""), 40).replace("|", "/"),
            made=len(c.get("machines_made") or []), left=len(c.get("machines_left") or []), sec=c.get("seconds", "")))
    return "\n".join(rows) + "\n"


def finish(report: dict, out: Path, code: int, quiet: bool = False) -> int:
    """Writes journey.json and journey.md; also after every cell (`quiet`), so a step timeout keeps them."""
    text = json.dumps(report, indent=2)
    if EVIDENCE_SCAN.search(text):
        text = json.dumps({"tag": report.get("tag"), "result": report.get("result"),
                           "note": "the full report held a secret-shaped value and was not written"})
    (out / "journey.json").write_text(text + "\n")
    head = f"## Cloud composer journey ({report.get('tag')}{', nightly ' + report['nightly'] if report.get('nightly') else ''})\n\n"
    body = race_table(report["race"]["rows"]) if report.get("race") else grid(report.get("cells") or [])
    (out / "journey.md").write_text(head + f"{report.get('result', '')}\n\n" + body)
    if not quiet:
        print((out / "journey.md").read_text(), flush=True)
    return code


def main(argv=None) -> int:
    args = parse_args(argv)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    lock = None
    if args.cli:
        # One live driver in a person's app at a time (another helper may be driving it).
        lock = open(LIVE_LOCK, "w")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            safe_print(f"another driver holds {LIVE_LOCK}; run again when it is done", file=sys.stderr)
            return 75
    if args.cli and not os.environ.get("CMUX_BUNDLE_ID"):
        # The CLI inside an app bundle talks to that app: name it, so a NIGHTLY's CLI never reaches another cmux.
        plist = Path(args.cli).resolve().parents[2] / "Info.plist"
        if plist.is_file():
            with open(plist, "rb") as handle:
                os.environ["CMUX_BUNDLE_ID"] = plistlib.load(handle).get("CFBundleIdentifier", "")
    journey = Journey(args)
    root = Path(tempfile.mkdtemp(prefix="cmux-composer-journey-"))
    report = {"tag": args.tag, "nightly": args.nightly, "driver": "composer" if args.app else "cli", "cells": [],
              "started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}

    def cancelled(signum, frame):
        # A cancelled run (a superseded PR run, a timeout) deletes what it made before it stops.
        try:
            sweep(journey)
        finally:
            journey.stop()
        sys.exit(128 + signum)
    signal.signal(signal.SIGTERM, cancelled)
    try:
        problem = journey.launch()
        if problem:
            report["result"] = f"fail: {problem}"
            return finish(report, out, 1)
        if args.app:
            probe = journey.call("debug.agent_pane", {"action": "engine"})
            # "no pane shows an agent tab" still proves the verb exists.
            journey.composer = "app.call_debug_only" not in str(probe.get("code")) and "unknown method" not in str(probe.get("error"))
            if not journey.composer:
                report["result"] = f"fail: the app has no debug.agent_pane ({probe.get('error')})"
                return finish(report, out, 1)
        untrusted = args.untrusted_cell or UNTRUSTED in [w for w in args.only.split(",") if w]
        if args.sweep_vm_ids.strip() == "list":
            # List every machine on the signed-in account (id, name, status), deleting nothing: what a sweep then
            # names by id (a team at its machine limit: run 43103895699).
            code, out_, err_ = journey.cmux("cloud", "list-machines", "--json", timeout=60)
            rows = journey.parsed(out_).get("machines") or [] if code == 0 else []
            report["team"] = journey.team_id()
            report["listed"] = [{k: r.get(k) for k in ("machine_id", "id", "title", "name", "status", "created_at",
                                                          "createdAt", "team_id", "slug") if r.get(k) is not None}
                                for r in rows if isinstance(r, dict)]
            report["machines_left"] = []
            report["result"] = (f"pass: listed {len(report['listed'])} machines" if code == 0
                                else f"fail: list-machines: {clean(err_ or out_, 300)}")
            return finish(report, out, 0 if code == 0 else 1)
        named = [m.strip() for m in args.sweep_vm_ids.split(",") if m.strip()]
        if named:
            # Only ids named here: machines an earlier run of this journey left (its report's machines_left).
            bad = [m for m in named if not re.fullmatch(r"vm_[0-9a-f]{20}", m)]
            if bad:
                report["result"] = f"fail: not machine ids: {', '.join(bad)}"
                return finish(report, out, 1)
            gone = [m for m in named if journey.kill(m)]
            # Why one would not go: the CLI's own answer (already gone, another team, not signed in).
            report["kill_answers"] = {}
            for m in named:
                if m in gone:
                    continue
                code, out_, err_ = journey.cmux("cloud", "kill-machine", "--target", f"machine:{m}", "--confirm",
                                                "--json", timeout=120)
                report["kill_answers"][m] = {"code": code, "said": clean(err_ or out_, 400)}
            code, out_, err_ = journey.cmux("cloud", "list-machines", "--json", timeout=60)
            listed = {str(r.get("machine_id") or "") for r in (journey.parsed(out_).get("machines") or [])}
            report["listed_here"] = sorted(set(named) & listed)
            report["team"] = journey.team_id()
            report["swept"] = gone
            report["machines_left"] = [m for m in named if m not in gone]
            report["result"] = "pass: swept" if not report["machines_left"] else (
                f"fail: could not delete {', '.join(report['machines_left'])}")
            return finish(report, out, 0 if not report["machines_left"] else 1)
        fixtures = {kind: fixture(kind, root) for kind in FOLDERS + ((UNTRUSTED,) if untrusted else ())}
        personal = journey.team_id()
        report["teams"] = {"personal": personal, "team": args.team, "removed": args.removed_team}
        if args.seed_claude_login and args.app:
            problem = journey.seed_claude_login(os.environ.get("CLAUDE_CODE_OAUTH_TOKEN", ""),
                                                [personal, args.team, args.removed_team])
            report["claude_login"] = problem or f"seeded {len(journey.seeded_logins)} scopes"
        racers = race_count(args.only) if args.app else 0
        if racers:
            report["race"] = race(journey, racers, args.timeout)
            report["cells"] = [{"folder": "none", "account": "personal", "mode": "default", "result": "pass",
                                "machines_made": report["race"]["machines_made"], "machines_left": report["race"]["machines_left"]}]
            report["machines_left"] = sorted(set(sweep(journey)) | set(report["race"]["machines_left"]))
            replied = [r for r in report["race"]["rows"] if r.get("replied_s") is not None]
            report["result"] = (f"race: {len(replied)} of {len(report['race']['rows'])} starts replied"
                                + (f", {len(report['machines_left'])} machines left" if report["machines_left"] else ""))
            return finish(report, out, 0 if not report["machines_left"] else 1)
        order = [a for a in ("personal", "team", "removed") if a in ACCOUNTS]
        for account in order:
            team = {"personal": personal, "team": args.team, "removed": args.removed_team}[account]
            wanted = [(f, m) for f in FOLDERS for m in MODES if selected(args.only, f, account, m)]
            if untrusted and account == "personal":
                wanted.append((UNTRUSTED, "default"))
            if not wanted:
                continue
            setup = ""
            if args.app and account == "team":
                setup = "no --team (CMUX_JOURNEY_PRODUCT_TEAM) given" if not team else journey.switch_team(team)
            elif args.app and account == "removed":
                setup = journey.seed_stale_team(team)
                report["removed_team_after_launch"] = journey.team_id()
            for folder_kind, mode in wanted:
                if setup.startswith("no --team"):
                    # Not a product red: the account has no team to test in. The table says so, and so does the run.
                    cell = {"folder": folder_kind, "account": account, "mode": mode,
                            "result": "skipped: not run: the agent account has no team (set CMUX_JOURNEY_PRODUCT_TEAM)"}
                elif setup:
                    cell = {"folder": folder_kind, "account": account, "mode": mode, "result": f"fail: setup: {setup}"}
                elif args.app:
                    try:
                        cell = cell_composer(journey, folder_kind, fixtures[folder_kind], account, mode, team, args.timeout)
                    except Exception as error:  # one cell's crash is its own row
                        cell = {"folder": folder_kind, "account": account, "mode": mode,
                                "result": f"fail: harness: {clean(repr(error), 300)}"}
                        # What the app made before the crash is still ours: the sweep below deletes it.
                        if journey.cell_creations_before is not None:
                            try:
                                journey.owned |= creation_ids(journey) - journey.cell_creations_before
                            except Exception:
                                pass
                else:
                    cell = cell_cli(journey, folder_kind, fixtures[folder_kind], account, mode, args.timeout)
                report["cells"].append(cell)
                safe_print(f"{folder_kind}/{account}/{mode} outcome={cell.get('outcome', '')} "
                           f"made={len(cell.get('machines_made') or [])} message={clean(str(cell.get('message') or ''), 160)!r} "
                           f"[{cell['result'][:400]}]", flush=True)
                report["result"] = f"running: {len(report['cells'])} cells so far"
                finish(report, out, 0, quiet=True)
        left = sweep(journey)
        # What is still up after the last sweep (a cell's own `machines_left` the sweep retried, and any other).
        report["machines_left"] = sorted(set(left))
        failed = [c for c in report["cells"] if not c["result"].startswith(("pass", "skipped"))]
        report["result"] = "pass" if not failed and not report["machines_left"] else (
            f"fail: {len(failed)} of {len(report['cells'])} cells red"
            + (f", {len(report['machines_left'])} machines left" if report["machines_left"] else ""))
        return finish(report, out, 0 if report["result"] == "pass" else 1)
    finally:
        if journey.owned:  # a run that ended early (an exception) still deletes what it made
            try:
                sweep(journey)
            except Exception:
                pass
        if journey.seeded_logins:
            try:
                journey.unseed_claude_login()
            except Exception:
                pass
        if args.app:
            journey.quit()
        if not args.keep_fixtures:
            shutil.rmtree(root, ignore_errors=True)
        if lock is not None:
            lock.close()


if __name__ == "__main__":
    sys.exit(main())
