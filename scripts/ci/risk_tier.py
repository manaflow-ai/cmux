#!/usr/bin/env python3
"""Grade a feat-cmux-next pull request low, normal or high risk by what it changes, and say what
it still needs before merge.

The policy, and the regression audit behind every rule, is docs/ci/risk-tiers.md. In short:

  low     docs, copy, generated files, tests, tooling. Merges on green; post-merge checks catch the rest.
  normal  everything else, which is most cmux NEXT UI and logic: agent review and the relevant
          checks, then auto-merge. Nothing here waits for a person.
  high    auth and credentials, socket and relay access policy (with peer and code-signature
          trust), stored-data migrations, release, signing, notarization and the updater, the
          pre-push hook's trust boundary, the risk gate itself, code that adds a delete of user data, and a workflow that adds a
          pull_request_target or workflow_run trigger. Read for
          a review verdict on the head: a review's `Review (<reviewer>): SHIP at <full
          head sha>` line in the description or leading a comment, an approving review on the head
          commit, or `risk:human-ok` from a maintainer. A BLOCK or FIX on the head, or no verdict yet,
          is a warning: the lander refuses a BLOCK, and risk-tier.yml stays red on an unowned takeback or an ungraded quota refusal.

Size is not a rule: in the audit, the changes that broke things were as often small as large.
Separately from the tier, a pull request that takes back what another pull request merged in the
last RECENT_DAYS (a stale-base squash) is held until it says so on a `Takes back #N: <why>` line,
or merges its base and stops taking it back. An agent clears that; no person is needed.

Usage:
  risk_tier.py classify --files FILE [--patches FILE] [--json]
  risk_tier.py evidence --tier TIER [--human-ok] [--blocked]
  risk_tier.py pr --repo OWNER/REPO --number N [--repo-dir DIR] [--github-output FILE] [--summary FILE]
"""

from __future__ import annotations
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__))))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)

import argparse
import email.utils
import fnmatch
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import time
from collections import Counter
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import quote
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
try:
    from ci_process_tree import run_bounded  # noqa: E402
except ImportError:
    # cmux main's risk-tier.yml fetches only this file (and receipt_grammar.py) from the base, so the script must run
    # with no sibling beside it (cmux tests/test_risk_tier.py StandaloneCheckoutTests). The same bound, inline: the
    # command in its own session; on a timeout its whole process group gets SIGTERM, then SIGKILL after a grace.
    def run_bounded(command, *, timeout, capture_output=False, input=None, check=False, **popen):
        if capture_output:
            popen.setdefault("stdout", subprocess.PIPE)
            popen.setdefault("stderr", subprocess.PIPE)
        if input is not None:
            popen["stdin"] = subprocess.PIPE
        process = subprocess.Popen(command, start_new_session=True, **popen)

        def stop_group():
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(process.pid, sig)
                except (ProcessLookupError, PermissionError):
                    break
                time.sleep(2 if sig == signal.SIGTERM else 0)

        try:
            out, err = process.communicate(input=input, timeout=timeout)
        except subprocess.TimeoutExpired:
            stop_group()
            try:
                out, err = process.communicate(timeout=5)
            except (subprocess.TimeoutExpired, ValueError):
                out, err = None, None
            raise subprocess.TimeoutExpired(command, timeout, output=out, stderr=err) from None
        except BaseException:
            stop_group()
            process.wait()
            raise
        done = subprocess.CompletedProcess(command, process.returncode, out, err)
        if check:
            done.check_returncode()
        return done

TIERS = ("low", "normal", "high")
LABELS = {tier: f"risk:{tier}" for tier in TIERS}
# Labels an older version of this check set; the label step removes them.
OLD_LABELS = ("risk:medium",)
HUMAN_OK_LABEL = "risk:human-ok"
# The earlier name for the same maintainer sign-off; still honored.
WAIVED_LABEL = "risk:waived"
# A review's verdict on the exact head, on a comment's first line: "Review (subagent, correctness first): SHIP at
# <full head sha>", the form next_autoland.py and merge_audit.py read. This is the one copy of the grammar and of
# when a receipt counts. It stays in this file because risk-tier.yml runs
# from main and checks out only scripts/ci/risk_tier.py from the base (#36941 split it into a module and every
# `risk evidence` run failed on the import). A SHIP from any reviewer counts, whatever its model family and
# whoever started it, the pull request's own agent included (Leo, 2026-11-14, on "need a review from a model
# family other than": "this is no longer a requirement"). The `started by` and `Author-agent:` forms below are
# still parsed, for the summary and older callers, but no longer refuse a SHIP. A BLOCK always counts. The newest
# verdict naming the head decides, so a later BLOCK beats an earlier SHIP. The same line also counts anywhere in
# the description (outside <!-- comments -->), where it ranks below every comment.
RECEIPT = re.compile(r"^\W*(?:independent\s+)?review\s*\(([^)\n]*)\)\s*:\W*(ship|block|fix|not ship|hold)(?![\w-])",
                     re.I)
# "<reviewer agent id>, started by <agent id>": the last comma-separated part of the label names the starter.
STARTED_BY = re.compile(r"^(?P<reviewer>.*\S)\s*,\s*started\s+by\s+(?P<starter>\S.*?)\s*$", re.I)
# "Author-agent: <agent id>" on a line of its own, optionally as a list item, quote or bold label.
AUTHOR_AGENT = re.compile(r"^[\s>*_`-]*author-agent[*_`]*\s*:[\s*_`]*(?P<id>[^\s*`]+)", re.I | re.M)
# The aid in the `Agent session:` footer `agent-identity footer` writes at the end of every lane PR body
# (`[...](https://cmux.com/deeplink/agent?id=aid-<20 hex>)`) names the author agent too. leo-workspace
# tools/review_model.py reads both forms; reading only Author-agent here refused #42066's review-service SHIP
# (the body carried the footer alone) after land-judge and router-review had both read it as independent.
FOOTER_AGENT = re.compile(r"^[\s>*_`-]*agent session[*_`]*\s*:[^\n]*?[?&]id=(?P<id>aid-[0-9a-f]{20})(?![0-9a-f])",
                          re.I | re.M)
HTML_COMMENT = re.compile(r"<!--.*?-->", re.S)


@dataclass(frozen=True)
class Receipt:
    verdict: str  # "ship" or "block" (BLOCK, FIX, NOT SHIP and HOLD all hold the head)
    label: str  # the text inside the parentheses
    reviewer: str | None  # the reviewer agent id, when the label says who started it
    starter: str | None  # the agent that started the reviewer

    @property
    def who(self) -> str:
        return f"review ({self.label})"


def parse(line: str, head: str) -> Receipt | None:
    """The receipt on `line` when it names the full `head` sha, else None. A self-review counts like any other."""
    match = RECEIPT.match(line or "")
    if not head or not match or head not in line:
        return None
    label = match.group(1).strip()
    started = STARTED_BY.match(label)
    return Receipt("ship" if match.group(2).lower() == "ship" else "block", label,
                   started.group("reviewer").strip() if started else None,
                   started.group("starter").strip() if started else None)


def norm(agent: str | None) -> str:
    return (agent or "").strip().strip("`*_").strip().lower()


def author_agents(body: str | None) -> set[str]:
    """Every agent the description names as its author outside <!-- comments -->, normalized: each
    `Author-agent: <id>` and each `Agent session:` footer's aid."""
    body = HTML_COMMENT.sub("", body or "")
    named = {norm(m.group("id")) for m in AUTHOR_AGENT.finditer(body)}
    named |= {m.group("id").lower() for m in FOOTER_AGENT.finditer(body)}
    return named - {""}


def same_account(login: str | None, author: str | None) -> bool:
    """Whether the receipt's account is the pull request author's. An unknown author or login is treated as
    the same account: the stricter rule applies when nobody can tell."""
    return not author or not login or login.strip().lower() == author.strip().lower()


def refusal(receipt: Receipt, same: bool, agents: set[str]) -> str | None:
    """Why `receipt` does not count, or None when it does. Always None now: a SHIP counts from any family and from
    the pull request's own agent (Leo, 2026-11-14: "this is no longer a requirement"), and a BLOCK always counted."""
    return None


def counted(line: str, head: str, *, login: str | None, author: str | None, body: str | None) -> Receipt | None:
    """The receipt on `line` if it counts for `head`: parse(), then refusal() for the author's own account.
    `login` posted it, `author` opened the pull request and `body` is its description."""
    receipt = parse(line, head)
    if receipt is None or refusal(receipt, same_account(login, author), author_agents(body)):
        return None
    return receipt


TRUSTED = ("OWNER", "MEMBER", "COLLABORATOR")
# The cmux-bot App, which posts next-review's receipts (the review service any lane can ask for: `router-review
# OWNER/REPO N --request`). A receipt line it posts counts as one from another account: no lane holds the App's key,
# so a lane can neither write its verdict nor forge one. Its login alone never counts, only with this immutable node
# id, and its APPROVED reviews never do (they mirror another account's receipt).
CMUX_BOT_LOGINS = frozenset(("cmux-bot", "cmux-bot[bot]"))
CMUX_BOT_NODE_ID = "BOT_kgDOFMYsLQ"
# A login whose author_association is not TRUSTED still counts with one of these roles on the repository.
# The workflow's GITHUB_TOKEN and App token cannot see a private organization membership, so they read a
# private member's association as CONTRIBUTOR (PR #38436, 2026-11-08: a valid SHIP read as no verdict).
WRITE_ROLES = ("admin", "maintain", "write")
NEXT = "Packages/macOS/CmuxNext/Sources/"

# Ordered: the first matching rule wins, so the high paths sit above the broad low ones.
# Each rule is (tier, reason, patterns). Patterns are fnmatch globs on the repo path.
# A pattern starting with "re:" is a regular expression searched in the path.
RELEASE_WORDS = (
    r"re:(^|/)(scripts|\.github/workflows)/(.*/)?([^/]*[-_])?"
    r"(sign(ing)?|codesign|notari[sz]\w*|appcast|sparkle|release|publish|deploy|nightly|promote|rollback)([-_.][^/]*)?$"
)
RULES: tuple[tuple[str, str, tuple[str, ...]], ...] = (
    # Prose, copy and logs stay low even inside a high directory (a relay's LICENSE, the updater's
    # strings). CODEOWNERS is not among them.
    ("low", "docs or copy", (
        "*.md", "*.mdx", "LICENSE*", "*/LICENSE*", "*.xcstrings", "*.strings", "docs/*", "release-notes/*", "*.log",
        # A plan stays low when its file name has an auth word (arch-exceptions/*-sign-in-*.json).
        "plans/*",
    )),
    # Lockfiles are the package graph: never high (an auth service's package-lock), never low (a
    # swapped dependency still gets agent review).
    ("normal", "package graph", ("*.lock", "*-lock.json")),
    ("low", "test", (
        "*/Tests/*", "*/tests/*", "tests/*", "tests_v2/*", "*/test/*", "*_test.*", "*_tests.*",
        "*/tests.rs", "*/test_*.py", "*.test.*", "*Tests.swift", "*/fixtures/*", "*/__snapshots__/*",
    )),
    # Scripts that only mention a release: notes, benchmarks, end-to-end probes, compile checks.
    ("low", "CI and tooling", (
        r"re:^scripts/.*(release[-_]notes|[-_]perf[-_]|[-_]e2e\.|release-compile|derived-data)",
    )),
    # Named like release work, but not shipping: PR media publishing, and the updater's views.
    ("normal", "app code, UI or CI", (
        "scripts/cmux-next/media/*", NEXT + "CmuxNextUpdater/*View.swift", NEXT + "CmuxNextUpdater/Share/*",
    )),
    # Named like a high path, but not one (the 2026-11-25 audit of open risk:high pull requests).
    ("normal", "app code, UI or CI", (
        # "nightly" as a schedule: measurement and test runs that sign, publish and feed nothing.
        # Named one by one: a *-nightly.yml suffix would also catch ios-internal-nightly.yml, a release.
        ".github/workflows/nightly-speed.yml", ".github/workflows/nightly-interaction-latency.yml",
        ".github/workflows/billing-nightly.yml", ".github/workflows/cmux-next-ios-energy-nightly.yml",
        ".github/workflows/webviews-sampled-nightly.yml",
        # A measure script named for the nightly it measures; any other release word there stays high.
        r"re:^scripts/measure/(?![^/]*(sign|notari|appcast|sparkle|release|publish|deploy|promote|rollback))[^/]*nightly[^/]*$",
        # Publishes the docs site or the fleet's repo mirror, not the app. Named one by one.
        "scripts/repo-archive/publish.sh",
        "scripts/repo-archive/cmux-repo-archive-publish.service", "scripts/repo-archive/cmux-repo-archive-publish.timer",
        # A star prompt and copy that live in the updater module.
        NEXT + "CmuxNextUpdater/GitHubStar/*", NEXT + "CmuxNextUpdater/UpdaterStrings.swift",
        # An auth test run and a health probe, a login(1) shell, and CLI message strings.
        ".github/workflows/auth-refresh-tests.yml", ".github/workflows/vercel-auth-health.yml",
        "*/login_shell.rs", "*/localization/*",
        # The package graph, even inside a relay or auth crate (Cargo.lock already is).
        "cmux-tui/crates/*/Cargo.toml", "cmux-tui/relays/*/Cargo.toml",
        "cmux-tui/crates/*/.gitignore", "cmux-tui/relays/*/.gitignore",
        # Moving a Chief or a setup between hosts: no stored schema is rewritten.
        "Native/OptChat/optchat-chief/src/migrate*.rs", "cmux-tui/crates/cmux-migrate/*",
        "cmux-tui/crates/cmux-tui/src/cli/migrate.rs",
    )),
    # Who may sign in, and where tokens live. A bug here leaks or loses credentials, and a revert
    # doesn't un-leak a token.
    ("high", "auth or credentials", (
        "Packages/Shared/CmuxAuthRuntime/*", "Packages/Shared/CMUXAuthCore/*", "*/WebAuth/*",
        "*/Keychain/*", "*Keychain*Store*", "*TokenStore*", "*SecureStore*", "web/services/auth/*", "workers/*/src/auth/*",
        "ios/CmuxiOS/Sources/CmuxiOSAuth/*", "*.entitlements", "web/proxy.ts", "web/middleware.ts",
        # A path segment or file-name word: dashboard-auth.ts, auth/, oauth_callback.rs, sign-in/.
        # Not an image: a 06-sign-in.png screenshot holds no credential.
        r"re:^(?!.*\.(png|jpe?g|gif|webp)$)(.*[/_.-])?(auth|oauth|sign[-_]?in|login)([-_./]|$)",
    )),
    # Who may drive the app over its socket, and what a relay may forward. The app has no relay
    # policy yet (skills/cmux-socket-policy), so every relay path must stay default-deny.
    ("high", "socket or relay access policy", (
        NEXT + "CmuxNextControl/ControlAuthorizer.swift", NEXT + "CmuxNextControl/ControlPeer*.swift",
        NEXT + "CmuxNextControl/CheckedAccess.swift", NEXT + "CmuxNextControl/ControlSocketPath.swift",
        NEXT + "CmuxNextWakeups/UnixSocketPeer.swift",
        "cmux-tui/crates/*relay*/*", "cmux-tui/relays/*", "cmux-tui/crates/cmux-tui-core/src/server/remote_relay/*",
        "services/iroh-relay-minter/*", "web/services/relay/*", "daemon/remote/cmd/cmuxd-remote/*peer*",
        r"re:(?i)relay[-_]?(command[-_]?)?polic", r"re:(?i)(socket|control)[-_]?(access|auth)",
    )),
    # Who answers or connects on a local socket or XPC service, and which code may run, decided by
    # the peer's uid, executable or code signature: the Chief's acpmux peer check and its
    # kernel-signature rule for a moved acpmux (code_signature.rs), the app's acpmux server peer
    # check, cmux-link's caller and containing-app checks, which acpmux executable the app runs and trusts (its team-signature
    # refusal, and the DEBUG override), who the Computer Use worker's agent socket admits
    # (cmux-computer-use server.rs: same uid, then the per-launch secret), the root server
    # helper's XPC requirements (its clients', and the app's of it), and the signature checks of a
    # downloaded browser runtime. A wrong time or anchor here lets another process take the socket
    # (#29072 changed which time a signing chain is valid at and graded normal).
    ("high", "peer identity or code-signature trust", (
        "Native/OptChat/optchat-chief/src/acpmux_peer.rs", NEXT + "CmuxNextAgentPane/AcpmuxServerPeer.swift",
        "cmux-tui/crates/cmux-link/src/caller.rs", "cmux-tui/crates/cmux-link/src/caller_macos.rs",
        "cmux-tui/crates/cmux-link/src/app_caller.rs",
        NEXT + "CmuxNextApp/AgentTabs+PaneSource.swift",
        NEXT + "CmuxNextAgentPane/AcpmuxEnvironment+Resolve.swift",
        NEXT + "CmuxNextAgentPane/AcpmuxEnvironment+DebugOverride.swift",
        # The Computer Use worker socket's admission (same uid, then the per-launch secret).
        "cmux-tui/crates/cmux-computer-use/src/server.rs",
        NEXT + "CmuxNextServerHelper/ServerHelperListener.swift", NEXT + "CmuxNextServerHelper/ServerHelperProtocol.swift",
        NEXT + "CmuxNextApp/Server/ServerHelperClient.swift",
        # A file named for a code-signature check: code_signature.rs, *CodeSignatureChecker.swift.
        r"re:(?i)(^|/)[^/]*(code[-_]?signature|signature[-_]?check)[^/]*\.(rs|swift|go)$",
    )),
    # What an agent pane's web page may make the host do or read: the page ops (AgentPageOps), the
    # _acpmux methods and params it may relay, the frame check, the gesture rule (the tickets, which
    # methods a click's ticket redeems, and the decision that spends one), the app actions a page may
    # run, the folder policy and the folders a person picks, the relayed-allow proof, the full-access
    # refusal, the Rust mirror, acpmux's guard on non-local connections, and host ops
    # that open their own daemon connection for a page. #22646's chat.asks.pending graded normal here
    # and reached a peer daemon until review caught it. A new op edits AgentPageProvider.swift's list.
    # Pane UI stays normal.
    ("high", "agent pane host op or allowlist", (
        NEXT + "CmuxNextAgentPane/AgentPageProvider.swift", NEXT + "CmuxNextAgentPane/AcpmuxPaneMethods*.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneEnvironmentRequest.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneReplyRequest.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneTransport+Check.swift", NEXT + "CmuxNextAgentPane/AcpmuxPathPolicy.swift",
        NEXT + "CmuxNextAgentPane/AgentPanePendingAsks.swift", NEXT + "CmuxNextAgentPane/AgentPaneTransport+Frames.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneGestureIntent.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneUserGestures.swift", NEXT + "CmuxNextAgentPane/AgentPaneModel+Actions.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneTransport+RelayedAllow.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneTransport+PickedFolder.swift",
        NEXT + "CmuxNextAgentPane/AgentPaneTransport+FullAccess.swift",
        "cmux-tui/crates/cmux-agent-pane-policy/*", "cmux-tui/crates/acpmux/src/server/remote_guard*",
    )),
    # Stored data other builds read back: a bad migration loses user data on every machine that
    # runs it, and a revert doesn't bring the data back.
    ("high", "stored-data migration", (
        "migrations/*", "*/migrations/*", "*/drizzle/*", "*/migrate/*", "*[Mm]igrat*.swift", "*[Mm]igrat*.rs",
        "*[Mm]igrat*.ts", "web/convex/schema*", "backend/db/schema*",
    )),
    # The update channel and preference values: which ring of the existing signed feeds to follow
    # (UpdateRing, the `updates.channel` setting), and when to install or notify. Picking a ring reuses
    # feeds the release pipeline already signs, and Sparkle still verifies every download, so it is
    # normal (Leo, 2026-10-21, after #22781). UpdateTrack is not here: it decides whether Sparkle runs
    # at all. Parsing, probing, installing and verifying an update stay high below.
    ("normal", "update channel or preference setting", (
        "Packages/macOS/CmuxUpdater/Sources/CmuxUpdaterCore/UpdateRing.swift",
        NEXT + "CmuxNextUpdater/UpdatePreferences.swift",
    )),
    # Shipping. A broken updater also breaks the safety net every other tier relies on: nightly
    # auto-update is how a fix forward reaches users. CmuxUpdater holds the Sparkle driver, the
    # install code, the feed resolver and the channel switch's signature check.
    ("high", "release, signing, notarization or update path", (
        ".github/workflows/nightly*.yml", RELEASE_WORDS, NEXT + "CmuxNextUpdater/*", "Packages/macOS/CmuxUpdater/*",
        "scripts/ci/lib/*",
    )),
    # The pre-push hook's trust boundary (docs/contributor-verification.md): what decides which check code the hook
    # runs on a push (web_lint_prepush.py; prepush-gate.py, which picks the reviewed copy or the pushed code for each
    # of its checks; push_range.py, which commits a push owns, and so which changes to check code the hook sees),
    # the hook itself, and how its reviewed copy is installed and refreshed (install-git-hooks.sh,
    # refresh_checks.py, and post-merge, which decides when the checkout reinstalls it). A normal change could make the
    # hook run code a push controls; #34124 finds and closes several such routes. The lint rules it runs
    # (scripts/cmux-next/check-*.py, guardrails.py, the package check scripts, run-check-pieces.py) stay normal.
    ("high", "the pre-push hook's trust boundary", (
        "scripts/web_lint_prepush.py", "scripts/cmux-next/prepush-gate.py", "scripts/cmux-next/push_range.py",
        "scripts/git-hooks/pre-push", "scripts/git-hooks/hook_python.sh",
        "scripts/git-hooks/merge_python.sh",
        "scripts/git-hooks/post-merge", "scripts/git-hooks/refresh_checks.py", "scripts/install-git-hooks.sh",
    )),
    # The gate grades every other pull request, so a change to it gets a person.
    ("high", "the risk gate itself", (
        ".github/CODEOWNERS", ".github/workflows/risk-tier.yml", ".github/workflows/risk-tier-tests.yml",
        "scripts/ci/risk_tier.py",
        # What refuses a red `risk evidence`: gh-merge-green.
        "scripts/gh-merge-green",
    )),
    ("low", "docs, plans or skills", (
        "*.md", "*.mdx", "docs/*", "skills/*", "plans/*", "LICENSE*",
    )),
    ("low", "copy or generated output", (
        "*.xcstrings", "*.strings", "*/Resources/agent-pane/*", "Resources/markdown-viewer/*",
        "*/ci-target-graph.json", "*/generated/*", "*.generated.*", "*.sha256",
        "schemas/settings-export/*", "schemas/settings/settings-schema.json",
    )),
    ("low", "CI and tooling", (
        ".claude/*", ".codex/*", ".agents/*", "tools/*", "biome.json", ".coderabbit.yaml", ".greptile/*",
        "dogfood/*", "Prototypes/*", "samples/*", "examples/*",
    )),
)

# Files that stay low under any content: tests and generated output follow their sources.
GENERATED = (
    "*.xcstrings", "*/Resources/agent-pane/*", "Resources/markdown-viewer/*", "*.lock",
    "*/ci-target-graph.json", "*.pbxproj", "*-lock.json", "*/generated/*", "*.generated.*",
    "*.sha256", "schemas/settings-export/*", "schemas/settings/settings-schema.json",
)

# A change kind, read from the lines a pull request adds: a new delete of files or rows. Only in
# product code (not tests, scripts, workflows or docs), where it can reach a user's data.
# An in-memory purge (purge_stream_locked) is not here: it loses nothing a user stored.
DELETES = re.compile(
    r"(\bremoveItem\s*\(\s*at|\bremove_dir_all\s*\(|\bfs::remove_(file|dir)\s*\(|\bshutil\.rmtree\b"
    r"|\brmSync\s*\(|\bfs\.(promises\.)?rm\s*\(|\brimraf\b|\bDROP\s+(TABLE|COLUMN)\b|\bTRUNCATE\s+TABLE\b"
    r"|\bDELETE\s+FROM\b|\.trashItem\s*\(|\bdeleteAll\w*\s*\(|\b(db|tx)\.delete\s*\("
    # A bare remove_file( after `use std::fs::remove_file` (not a method or its definition),
    # unlink(2) and rmdir(2) through libc, Node's and Python's unlink, and a keychain item delete.
    r"|(?<![\w.:])(?<!fn )remove_(file|dir)\s*\(|\blibc::(unlink|unlinkat|rmdir)\s*\("
    r"|\.unlink(Sync)?\s*\(|\bSecItemDelete\b)")
# Removing the file the same code just made: an atomic write's temp or part file on its failure
# path, or a Swift `defer` that drops a scratch copy. It trusts the variable's name, from a closed
# list, and the argument must be that bare name (`&temp`, `self.staged`), so `&path` still counts.
_TEMP_NAME = r"(temp|tmp|temporary|part|partial|staged|staging|scratch)"
OWN_TEMP = re.compile(
    r"\b(remove_file|remove_dir_all|remove_dir|rmSync)\s*\(\s*&?(self\.)?" + _TEMP_NAME + r"\s*[,)]"
    r"|^defer\s*\{\s*(try\?\s*)?FileManager\.\w+\.removeItem\(at:\s*(" + _TEMP_NAME[1:-1] + r"|copy)\s*\)\s*\}$")
DELETE_SCOPE_EXCLUDED = ("scripts/*", "*/scripts/*", ".github/*", "tools/*", "dogfood/*", "Prototypes/*",
                         "samples/*", "examples/*", ".claude/*", ".codex/*", ".agents/*", "cmux-tui/bindings/*",
                         # Benchmarks, end-to-end runs, examples, evals and simulators: harness code.
                         "*/bench/*", "*/benches/*", "*/e2e/*", "*.bench.*", "*.e2e.*", "*/examples/*",
                         "evals/*", "design/*", "*/coord-sim/*")

# A change kind, read from the lines a workflow adds: a trigger that runs with the base's secrets
# and a write token on a fork's pull request. A cache or checkout of the fork's code under one is
# how 16c570b576 opened a cache-poisoning path.
PRIVILEGED_TRIGGER = re.compile(r"\b(pull_request_target|workflow_run)\b")
WORKFLOW_FILES = (".github/workflows/*.yml", ".github/workflows/*.yaml", ".github/actions/*")

TAKES_BACK = re.compile(r"^[ \t]*[-*]?[ \t]*\**takes back\**[ \t]+#(\d+)\**[ \t]*:[ \t]*\S", re.I | re.M)


def matches(path: str, pattern: str) -> bool:
    if pattern.startswith("re:"):
        return re.search(pattern[3:], path) is not None
    return fnmatch.fnmatchcase(path, pattern) or (pattern.endswith("/*") and path == pattern[:-2])


def classify_path(path: str) -> tuple[str, str]:
    for tier, reason, patterns in RULES:
        if any(matches(path, p) for p in patterns):
            return tier, reason
    return "normal", "app code, UI or CI"


@dataclass
class Grade:
    tier: str
    reasons: dict[str, list[str]] = field(default_factory=dict)

    def as_json(self) -> dict:
        return {"tier": self.tier, "label": LABELS[self.tier], "reasons": self.reasons}


HUNK = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@")
# A Rust test module is test code, like a file under tests/: `#[cfg(test)] mod name { ... }`. Its
# attributes are read on its own line or the lines above; a multi-line attribute ends the search,
# so that module counts as product code. A file that `#[cfg(test)] mod name;` declares is not
# exempt: the same file can also be reached as product code (`#[path]`, an enclosing module).
RUST_ATTRIBUTE = re.compile(r"#\s*\[([^\[\]]*)\]\s*")
# Only these test cfgs, read with whitespace removed: cfg(test), or cfg(all(...)) with a bare `test`
# beside identifiers, not(identifier) and key="simple value". Anything else (any, comments, other
# strings, deeper nesting) counts as product code.
RUST_CFG_ARGUMENT = r'(?:[A-Za-z_]\w*|not\([A-Za-z_]\w*\)|[A-Za-z_]\w*="[\w.+-]*")'
RUST_TEST_CFG = re.compile(rf"cfg\((?:test|all\((?:{RUST_CFG_ARGUMENT},)*test(?:,{RUST_CFG_ARGUMENT})*,?\))\)")
RUST_MOD = re.compile(r"(?:pub\s*(?:\([^)]*\))?\s*)?mod\s+\w+\s*\{")
RUST_RAW_STRING = re.compile(r'(?<![A-Za-z0-9_])[bc]?r(#*)"')
# A char or byte literal: one character, or one escape (`'\''`, `'\x7f'`, `'\u{1F600}'`).
RUST_CHAR = re.compile(r"'(?:\\(?:x[0-9A-Fa-f]{2}|u\{[0-9A-Fa-f_]{1,6}\}|.)|[^\\'\n])'")


class RustBraces:
    """Brace depth over Rust lines fed in order, skipping braces in strings, chars and comments,
    with the depth of open parentheses and brackets beside it."""

    def __init__(self) -> None:
        self.depth = 0
        self.low = 0  # the lowest brace depth the last line fed reached
        self.nest = 0  # open ( and [
        self.comments = 0  # nested /* */ depth
        self.string = False  # inside an ordinary string, where a backslash escapes
        self.raw: str | None = None  # inside a raw string: the '"' plus hashes that end it

    def in_code(self) -> bool:
        return not self.comments and not self.string and self.raw is None

    def feed(self, line: str, floor: int | None = None) -> bool:
        """Read one line. True when a closing brace on it brings the depth to `floor` or below."""
        closed = False
        self.low = self.depth
        i = 0
        while i < len(line):
            if self.comments:
                if line.startswith(("*/", "/*"), i):
                    self.comments += 1 if line[i] == "/" else -1
                    i += 2
                else:
                    i += 1
            elif self.string:
                if line[i] == "\\":
                    i += 2
                    continue
                self.string = line[i] != '"'
                i += 1
            elif self.raw is not None:
                if line.startswith(self.raw, i):
                    i += len(self.raw)
                    self.raw = None
                else:
                    i += 1
            elif line.startswith("//", i):
                break
            elif line.startswith("/*", i):
                self.comments, i = 1, i + 2
            elif raw := RUST_RAW_STRING.match(line, i):
                self.raw, i = '"' + raw.group(1), raw.end()
            elif line[i] == '"':
                self.string, i = True, i + 1
            elif line[i] == "'":
                char = RUST_CHAR.match(line, i)  # else a lifetime or a label
                i = char.end() if char else i + 1
            else:
                if line[i] == "{":
                    self.depth += 1
                elif line[i] == "}":
                    self.depth -= 1
                    self.low = min(self.low, self.depth)
                    closed |= floor is not None and self.depth <= floor
                elif line[i] in "([":
                    self.nest += 1
                elif line[i] in ")]":
                    self.nest -= 1
                i += 1
        return closed


def skip_block_comment(text: str) -> str:
    """What follows the (possibly nested) block comment `text` starts with, or "" when it runs
    past the line: a comment between `#[cfg(test)]` and its `mod` keeps the attribute pending."""
    depth, i = 0, 0
    while i < len(text):
        if text.startswith("/*", i):
            depth, i = depth + 1, i + 2
        elif text.startswith("*/", i):
            depth, i = depth - 1, i + 2
            if depth == 0:
                return text[i:].lstrip()
        else:
            i += 1
    return ""


def rust_test_lines(lines: list[str], edges: set[int] | None = None) -> set[int]:
    """Of a Rust file's lines from its first line on, the indexes of those inside a
    `#[cfg(test)] mod name { ... }`. The lines that open and close the module are not inside: code
    can sit before or after the module on them, and their indexes go to `edges` when given, with
    the attribute lines above that made the module a test module. A test module counts only where
    an item can stand: outside any parenthesis or bracket, and inside no brace but module bodies. In
    a macro's tokens (`emit! { #[cfg(test)] mod m { ... } }`) the attribute may never apply."""
    braces, inside = RustBraces(), set()
    module_braces: set[int] = set()  # the brace depths, from 1, that open a plain `mod name {` body
    test_attribute = False
    attribute_lines: list[int] = []  # lines of the attributes read so far for the next item
    module_depth: int | None = None  # the depth outside the open test module
    for index, text in enumerate(lines):
        opened, module_brace = False, None
        if module_depth is None and not braces.in_code():
            # A line that starts inside a comment is read from where the comment ends; one that starts
            # inside a string ends the search.
            rest = skip_block_comment("/*" * braces.comments + text.strip()) if braces.comments else None
            if rest is None:
                test_attribute, attribute_lines = False, []
        else:
            rest = text.strip() if module_depth is None else None
        if rest is not None:
            while True:
                if attribute := RUST_ATTRIBUTE.match(rest):
                    test_attribute |= RUST_TEST_CFG.fullmatch("".join(attribute.group(1).split())) is not None
                    rest = rest[attribute.end():]
                    if not attribute_lines or attribute_lines[-1] != index:
                        attribute_lines.append(index)
                elif rest.startswith("/*"):
                    rest = skip_block_comment(rest)
                else:
                    break
            item_place = braces.nest == 0 and module_braces >= set(range(1, braces.depth + 1))
            if (mod := RUST_MOD.match(rest)) and item_place:
                if test_attribute:
                    module_depth, opened = braces.depth, True
                    if edges is not None:
                        edges.update(attribute_lines)
                elif not rest[mod.end():].strip() or rest[mod.end():].lstrip().startswith("//"):
                    module_brace = braces.depth + 1
            # Blank lines, comments and attribute-only lines keep looking for the item.
            if rest and not rest.startswith("//"):
                test_attribute, attribute_lines = False, []
        closed = braces.feed(text, module_depth)
        module_braces = {depth for depth in module_braces if depth <= braces.low} | (
            {module_brace} if module_brace is not None and braces.depth >= module_brace else set())
        if closed and module_depth is not None:
            module_depth = None
            if edges is not None:
                edges.add(index)
        elif opened and edges is not None:
            edges.add(index)
        elif module_depth is not None and not opened:
            inside.add(index)
    return inside


# Code that may be test-only although no test module above was read as one: a `test` cfg in a form
# rust_test_lines doesn't take (`cfg(all(test, any(...)))`, `cfg_attr(test, ...)`, a `#[test]` outside
# a test module), or an attribute that goes on past its line.
RUST_TEST_WORD = re.compile(r"\btest\b")
RUST_OPEN_ATTRIBUTE = re.compile(r"\s*#\s*!?\s*\[")


def rust_test_doubt(lines: list[str], tests: set[int], edges: set[int]) -> bool:
    """Whether lines outside the test modules rust_test_lines found may still be test code."""
    for index, text in enumerate(lines):
        if index in tests or index in edges:
            continue
        if RUST_TEST_WORD.search(text) or (RUST_OPEN_ATTRIBUTE.match(text) and text.count("[") > text.count("]")):
            return True
    return False


def patch_hunks(patch: str) -> list[list[tuple[str, int | None, int | None, str]]]:
    """A patch's hunks, each a list of (kind " ", "+" or "-", base line number, head line number,
    text). The numbers are None in a patch with no hunk header."""
    hunks: list[list[tuple[str, int | None, int | None, str]]] = []
    old = new = None
    for line in patch.splitlines():
        if header := HUNK.match(line):
            old, new = int(header.group(1)), int(header.group(2))
            hunks.append([])
        elif line[:1] in (" ", "+", "-"):
            if not hunks:
                hunks.append([])
            kind = line[0]
            hunks[-1].append((kind, old if kind != "+" else None, new if kind != "-" else None, line[1:]))
            if old is not None:
                old += kind != "+"
                new += kind != "-"
    return hunks


def rust_test_roles(patch: str, sign: str, source: str | None = None) -> dict[tuple[int, int], bool]:
    """For the lines on one side of a Rust patch ("+" the head, "-" the base), keyed (hunk, index):
    True in a test module, False in product code. A line is missing when that can't be known: a
    hunk shows a module only if the whole file up to it is there, so each hunk is read against
    `source` (the file on that side) when every line of it matches, else on its own only when it
    starts at line 1, else not at all. A line that opens or closes a test module is missing too: it
    can hold test code and product code at once. On the base side ("-"), where product code earns
    removal credit, no line is product code when rust_test_doubt finds possible test code the
    module reading missed."""
    whole = source.splitlines() if source else []
    whole_edges: set[int] = set()
    whole_tests = rust_test_lines(whole, whole_edges)
    whole_doubt = sign == "-" and rust_test_doubt(whole, whole_tests, whole_edges)
    roles = {}
    for h, hunk in enumerate(patch_hunks(patch)):
        side = [(i, (old if sign == "-" else new), text) for i, (kind, old, new, text) in enumerate(hunk)
                if kind in (" ", sign)]
        if whole and all(n is not None and 0 < n <= len(whole) and whole[n - 1].rstrip() == text.rstrip()
                         for _, n, text in side):
            roles |= {(h, i): n - 1 in whole_tests for i, n, _ in side
                      if n - 1 not in whole_edges and not (whole_doubt and n - 1 not in whole_tests)}
        elif side and side[0][1] == 1:
            edges: set[int] = set()
            texts = [text for _, _, text in side]
            tests = rust_test_lines(texts, edges)
            doubt = sign == "-" and rust_test_doubt(texts, tests, edges)
            roles |= {(h, i): k in tests for k, (i, _, _) in enumerate(side)
                      if k not in edges and not (doubt and k not in tests)}
    return roles


def delete_lines(patch: str, sign: str, path: str = "", source: str | None = None) -> list[str]:
    """The code lines a patch adds (sign "+") or removes ("-") that delete files or rows, with
    whitespace collapsed. Comment lines don't count. In a Rust file (`source` is the file on that
    side), an added line counts unless it is known to be in a test module, and a removed line
    counts only if it is known to be product code: a removed test cleanup must not pay for a new
    product delete."""
    roles = rust_test_roles(patch, sign, source) if path.endswith(".rs") else None
    found = []
    for h, hunk in enumerate(patch_hunks(patch)):
        for i, (kind, _, _, text) in enumerate(hunk):
            if kind != sign or text.startswith(sign * 2):
                continue
            if roles is not None and (roles.get((h, i)) is not False if sign == "-" else roles.get((h, i)) is True):
                continue
            code = " ".join(text.split())
            if code.startswith(("//", "#", "--", "*", "/*")):
                continue
            if DELETES.search(OWN_TEMP.sub(" ", code)):
                found.append(code)
    return found


def in_delete_scope(path: str) -> bool:
    """Product code, where a delete can reach a user's data: not low, a script, CI or generated."""
    return classify_path(path)[0] != "low" and not any(matches(path, p) for p in DELETE_SCOPE_EXCLUDED + GENERATED)


def new_delete_files(patches: dict[str, str], sources: dict[str, str] | None = None,
                     base_sources: dict[str, str] | None = None) -> set[str]:
    """The product-code files that gain a delete of files or rows. A delete line the pull request
    also removes, in the same file or another, was moved; a file that removes as many delete lines
    as it adds was edited. Neither is new. `sources` and `base_sources` hold Rust files at the head
    and at the merge base (keyed by the head path), which place a line in or out of a test module."""
    sources, base_sources = sources or {}, base_sources or {}
    # Only product code can be the source of a move: a cleanup line taken out of a test, a doc or a
    # script and put into product code is a new delete there.
    removed = {path: Counter(delete_lines(patch, "-", path, base_sources.get(path)) if in_delete_scope(path) else [])
               for path, patch in patches.items()}
    added = {path: delete_lines(patch, "+", path, sources.get(path)) for path, patch in patches.items()}
    unmatched: dict[str, list[str]] = {}
    # A moved line cancels one removal of the same text, in its own file first, then anywhere.
    for path in sorted(added, key=lambda p: 0 if removed[p] else 1):
        for line in added[path]:
            source = path if removed[path][line] else next((p for p in removed if removed[p][line]), None)
            if source is None:
                unmatched.setdefault(path, []).append(line)
            else:
                removed[source][line] -= 1
    flagged = set()
    for path, lines in unmatched.items():
        if not in_delete_scope(path):
            continue
        # A delete line still removed here was rewritten: each one pays for one added line.
        if len(lines) > sum(removed[path].values()):
            flagged.add(path)
    return flagged


def added_privileged_trigger(path: str, patch: str) -> bool:
    """Whether the patch adds a pull_request_target or workflow_run trigger to a workflow."""
    if not any(matches(path, p) for p in WORKFLOW_FILES):
        return False
    for line in patch.splitlines():
        if line.startswith("+") and not line.startswith("+++"):
            # The YAML before any comment: `on: [push, pull_request_target]` counts, `# ...` does not.
            code = line[1:].split("#", 1)[0]
            # A mention inside a shell step or an expression is not a trigger.
            if PRIVILEGED_TRIGGER.search(code) and not re.search(r"(\$\{\{|\b(run|echo|if)\b|github\.event_name)", code):
                return True
    return False


def classify(files: list[str], patches: dict[str, str] | None = None, sources: dict[str, str] | None = None,
             base_sources: dict[str, str] | None = None) -> Grade:
    """The highest tier of any changed path, raised to high by a new delete of user data or a new
    privileged workflow trigger. `sources` and `base_sources`: Rust files at the head and the merge
    base (see new_delete_files)."""
    patches = patches or {}
    deleting = new_delete_files(patches, sources, base_sources)
    rank = 0
    reasons: dict[str, list[str]] = {}
    for path in files:
        tier, reason = classify_path(path)
        if tier != "high" and path in deleting:
            tier, reason = "high", "adds a delete of files or stored rows"
        if tier != "high" and added_privileged_trigger(path, patches.get(path, "")):
            tier, reason = "high", "adds a pull_request_target or workflow_run trigger"
        reasons.setdefault(f"{tier}: {reason}", []).append(path)
        rank = max(rank, TIERS.index(tier))
    return Grade(TIERS[rank], reasons)


SIGN_OFF_HOW = (f"a line `Review (<reviewer>): SHIP at <full head sha>` from a review by any model family or agent, "
                f"the pull request's own included, in the description or leading a comment (`router-review OWNER/REPO N "
                f"--request` gets one, which cmux-bot posts), an approving review from someone other than the author, or "
                f"`{HUMAN_OK_LABEL}` added by a maintainer (agents never add it)")


def missing_evidence(tier: str, human_ok: bool = False, body: str = "",
                     taken_back: list[int] | None = None, blocked: bool = False,
                     unread: bool = False) -> list[str]:
    """What the summary lists as held. Empty means nothing is. A high pull request is listed only for a
    BLOCK (or FIX, or a change request) that is the newest verdict on its head, which risk-tier.yml
    only warns on (the lander refuses it); with no verdict yet it gets a warning (pending_review). A
    takeback is listed for any tier until the description owns it, and only that turns the check red
    (unowned_takebacks)."""
    missing = []
    if tier == "high" and unread and not human_ok:
        missing.append("the review verdicts on the head commit could not be read (a GitHub API error), so a "
                       "BLOCK may be hidden. Re-run this check")
    elif tier == "high" and blocked and not human_ok:
        missing.append(f"the newest review verdict on the head commit is a BLOCK, FIX or change request. "
                       f"Address it and push; a review of the new head clears it: {SIGN_OFF_HOW}")
    for number in unowned_takebacks(body, taken_back):
        missing.append(f"this takes back #{number}'s change from the last {RECENT_DAYS} days. "
                       f"{takeback_fix([number])}")
    return missing


def takeback_fix(numbers: list[int]) -> str:
    """What clears an unowned takeback of NUMBERS, the lines to paste with their numbers filled in. The summary and
    the check's error annotation (risk-tier.yml, through `takes_back_fix`) both say it: land-judge and the lander
    quote the annotation, so a refused revert names the line without anyone opening the job summary (a revert is
    the fast route; on cmux#41154 the refusal said only "the job summary says how")."""
    lines = " and ".join(f"`Takes back #{n}: <why>`" for n in numbers)
    return (f"If the base is stale, merge it and push; if it's on purpose, add "
            f"{'a line' if len(numbers) == 1 else 'the lines'} {lines}")


def unowned_takebacks(body: str = "", taken_back: list[int] | None = None) -> list[int]:
    """The pull requests this one takes back without a `Takes back #N: <why>` line owning it."""
    acknowledged = {int(n) for n in TAKES_BACK.findall(strip_comments(body or ""))}
    return [number for number in sorted(set(taken_back or [])) if number not in acknowledged]


def pending_review(tier: str, human_ok: bool = False, blocked: bool = False) -> str:
    """The warning for a high pull request with no verdict on its head yet ("" when it needs none)."""
    if tier != "high" or human_ok or blocked:
        return ""
    return f"no review verdict on the head commit yet. Land after a review passes: {SIGN_OFF_HOW}"


def strip_comments(body: str) -> str:
    return re.sub(r"<!--.*?-->", "", body, flags=re.S)


def gh_json(*args: str):
    out = gh_run(["gh", *args])
    return json.loads(out) if out.strip() else None


# A quota refusal stays red and ungraded. Its structured marker lets land-judge request a
# rerun after the provider's boundary without calling it this PR's own red.
RATE_LIMIT_WAIT_SECONDS = 90
SECONDARY_WAIT_SECONDS = 60
_rate_waited = 0.0


class RateLimited(subprocess.CalledProcessError):
    """A gh API call refused for budget, with the provider's structured retry boundary."""

    def __init__(self, *args, endpoint: str, status: int, reset: int, **kwargs):
        super().__init__(*args, **kwargs)
        self.marker = dict(endpoint=endpoint, status=status, reset=reset, graded=False)
        self.takeback_numbers: list[int] | None = None


def api_response(output: str) -> tuple[int | None, dict[str, str], str]:
    """Split gh api --include's HTTP envelope from its JSON, jq output or raw file body."""
    match = re.match(r"HTTP/\S+ (\d{3})[^\r\n]*\r?\n", output)
    if not match:
        return None, {}, output
    boundary = re.search(r"\r?\n\r?\n", output)
    if boundary is None:
        return None, {}, output
    headers = {}
    for line in output[match.end():boundary.start()].splitlines():
        key, sep, value = line.partition(":")
        if sep:
            headers[key.lower()] = value.strip()
    return int(match[1]), headers, output[boundary.end():]


def api_quota_reset(status: int | None, headers: dict[str, str]) -> int | None:
    """Only provider status/headers establish quota; stderr and response bodies never do."""
    if status not in (403, 429) or not (headers.get("x-ratelimit-remaining") == "0"
                                       or "retry-after" in headers):
        return None
    # Retry-After takes precedence over the primary quota reset for a secondary limit.
    retry = headers.get("retry-after", "")
    reset = headers.get("x-ratelimit-reset", "")
    if retry.isdigit():
        return int(time.time()) + int(retry)
    if retry:
        try:
            return max(int(time.time()), int(email.utils.parsedate_to_datetime(retry).timestamp()))
        except (AttributeError, TypeError, ValueError, OverflowError):
            pass
    if reset.isdigit():
        return int(reset)
    return int(time.time()) + SECONDARY_WAIT_SECONDS


def api_endpoint(args: list[str]) -> str:
    values = iter(args[2:])
    for value in values:
        if value in ("-H", "--header", "--jq", "-q", "--method", "-X", "-f", "-F", "--field", "--raw-field"):
            next(values, None)
        elif not value.startswith("-"):
            return value
    raise ValueError("gh api requires an endpoint")


def gh_run(args: list[str], attempts: int = 3) -> str:
    """stdout of a gh call, retried so one transient API error doesn't turn the check red. A rate limit waits for
    the budget once when it returns inside what is left of RATE_LIMIT_WAIT_SECONDS, then raises RateLimited. A
    failure that ends the retries names itself on stderr: the exception alone says only "exit status 1"."""
    global _rate_waited
    limited_once = False
    command = [*args[:2], "--include", *args[2:]]
    endpoint = api_endpoint(args)
    for attempt in range(attempts):
        done = subprocess.run(command, capture_output=True, text=True)
        status, headers, body = api_response(done.stdout)
        if done.returncode == 0:
            return body
        why = (done.stderr or done.stdout or "").strip()
        reset = api_quota_reset(status, headers)
        limited = reset is not None
        if limited and not limited_once and attempt < attempts - 1:
            limited_once = True
            wait = max(0.0, reset - time.time()) + 1
            if _rate_waited + wait <= RATE_LIMIT_WAIT_SECONDS:
                print(f"{shlex.join(args)}: GitHub rate limit; waiting {wait:.0f}s for the budget",
                      file=sys.stderr, flush=True)
                _rate_waited += wait
                job_deadline.sleep(wait, "GitHub read (rate limit)")
                continue
        if limited or attempt == attempts - 1:
            if limited:
                print(f"{shlex.join(args)} exited {done.returncode} (GitHub API quota: structured refusal; "
                      f"endpoint {endpoint}, HTTP {status})", file=sys.stderr, flush=True)
            else:
                print(f"{shlex.join(args)} exited {done.returncode}"
                      f"{chr(10) + why if why else ''}", file=sys.stderr, flush=True)
            if limited:
                raise RateLimited(done.returncode, args, output=body, stderr=done.stderr,
                                  endpoint=endpoint, status=status, reset=reset)
            raise subprocess.CalledProcessError(done.returncode, args, output=body, stderr=done.stderr)
        time.sleep(2 * (attempt + 1))
    return ""


def ungraded(args: argparse.Namespace, error: RateLimited) -> int:
    """No grade is a retryable failure, never a passing takeback check."""
    report = "\n".join([
        "## Risk tier: ungraded", "",
        f"GitHub's API budget refused `{printable(error.marker['endpoint'])}` with HTTP {error.marker['status']}; "
        "the reset boundary is in the machine-readable marker below.",
        "That is not a verdict on this pull request. The next push, edit or label regrades it, or rerun this job.",
        "", "Policy: docs/ci/risk-tiers.md"])
    takebacks = error.takeback_numbers or []
    if takebacks:
        report += "\n\n" + "\n".join(f"Takes back #{number}: unowned takeback found before the API refusal"
                                             for number in takebacks)
    print("risk-evidence.rate-limited " + json.dumps(error.marker, sort_keys=True))
    print(report)
    print("::warning::risk evidence: ungraded, GitHub rate limit (not a verdict on this pull request)")
    if args.summary:
        with Path(args.summary).open("a") as summary:
            summary.write(report + "\n")
    if args.github_output:
        with Path(args.github_output).open("a") as out:
            out.write("tier=ungraded\nlabel=\nready=false\nsignoff_unread=true\n")
    return 1


PER_PAGE = 100
MAX_PAGES = 30  # 3000 items: the most changed files GitHub's files API lists


def gh_items(endpoint: str, max_pages: int = MAX_PAGES) -> list[dict]:
    """Every item of a paginated list endpoint, one bounded `gh api` call per page. The gh quota
    wrapper refuses an unbounded paginating call, so pages are asked for one at a time (the same loop
    as scripts/ci/gh_pages.py, inlined: risk-tier.yml checks out this file alone). A list past the
    cap raises: a list cut short is never read as complete."""
    path, _, query = endpoint.partition("?")
    kept = [part for part in query.split("&") if part and not re.match(r"(per_page|page)=", part)]
    items: list[dict] = []
    for page in range(1, max_pages + 1):
        batch = json.loads(gh_run(["gh", "api", f"{path}?{'&'.join([*kept, f'per_page={PER_PAGE}', f'page={page}'])}"]))
        if not isinstance(batch, list):
            raise TypeError(f"{endpoint} page {page} is not a list")
        items.extend(batch)
        if len(batch) < PER_PAGE:
            return items
    raise ValueError(f"{endpoint} has more than {max_pages} pages of {PER_PAGE}; "
                     "refusing to read a list cut short as complete")


# A pull request that takes back another pull request's change from this recently is high: that is
# how a stale-base squash silently undoes other people's work (50a0c607aee undid #21369, #21384
# and #21199, all merged in the two days before it).
RECENT_DAYS = 7
MAX_BLAME_FILES = 60
# The whole revert check stops after this many seconds and lists what it didn't get to, so the
# job always finishes inside its own timeout (a timed-out check is red and can't be waived).
REVERT_BUDGET_SECONDS = 90
PR_SUFFIX = re.compile(r"\(#(\d+)\)\s*$")


def deleted_ranges(patch: str) -> list[tuple[int, int]]:
    """The base-side line ranges a unified diff patch deletes, merged into runs."""
    runs: list[tuple[int, int]] = []
    old = 0
    for line in patch.splitlines():
        hunk = re.match(r"^@@ -(\d+)(?:,\d+)? \+\d+(?:,\d+)? @@", line)
        if hunk:
            old = int(hunk.group(1))
            continue
        if line.startswith("-"):
            if runs and runs[-1][1] == old - 1:
                runs[-1] = (runs[-1][0], old)
            else:
                runs.append((old, old))
            old += 1
        elif line.startswith(" "):
            old += 1
    return runs


def diff_lines(patch: str) -> tuple[list[str], list[str]]:
    """The non-blank lines a patch removes and adds, stripped."""
    removed = [l[1:].strip() for l in patch.splitlines() if l.startswith("-") and not l.startswith("---")]
    added = [l[1:].strip() for l in patch.splitlines() if l.startswith("+") and not l.startswith("+++")]
    return [l for l in removed if l], [l for l in added if l]


def change_blocks(patch: str) -> list[tuple[list[str], list[str]]]:
    """(removed, added) non-blank stripped lines of each run of -/+ lines in a patch: one edit each."""
    blocks: list[tuple[list[str], list[str]]] = []
    current: tuple[list[str], list[str]] | None = None
    for line in patch.splitlines():
        if line.startswith(("---", "+++")) or not line.startswith(("-", "+")):
            current = None
            continue
        if current is None:
            current = ([], [])
            blocks.append(current)
        text = line[1:].strip()
        if text:
            current[0 if line.startswith("-") else 1].append(text)
    return blocks


WORD = re.compile(r"\w+")


def in_order(needle: list[str], haystack: list[str]) -> bool:
    """Whether every word of `needle` appears in `haystack` in the same order (other words may sit between)."""
    words = iter(haystack)
    return all(any(word == other for other in words) for word in needle)


def reflowed(pr_patch: str, keep_out: set[str]) -> set[str]:
    """The removed lines whose words all come back, in order, in the same edit's added lines: a list or
    a call rewrapped (rustfmt after one more item, PR #38436), not a line taken out. Added lines in
    `keep_out` (lines the commit replaced, now restored) do not count, so `foo(a)` turned back into
    `foo(a, b)` is still a revert of the change that shortened it."""
    kept = set()
    for removed, added in change_blocks(pr_patch):
        stream = [word for line in added if line not in keep_out for word in WORD.findall(line)]
        for line in removed:
            words = WORD.findall(line)
            if words and in_order(words, stream):
                kept.add(line)
    return kept


def lower_words(line: str) -> list[str]:
    return [word.lower() for word in WORD.findall(line)]


def close_in_length(words: list[str], other: list[str]) -> bool:
    """Whether `other` is about as long as `words`: longer or shorter by at most
    `max(2, len(words) // 2)` words (half its word count, but never less than two). A short
    removed line (`let x = 1;`) is not "still said" by a long unrelated line that happens to hold its words."""
    slack = max(2, len(words) // 2)
    return abs(len(other) - len(words)) <= slack


def reworded(pr_patch: str, keep_out: set[str]) -> set[str]:
    """The removed lines of three or more words the same edit replaces with a reworded line: one sharing its
    first three words, or at least half of the longer line's distinct words, at a close length. A skills index row rewritten in place (PR #54943 rewording #53846's
    row) is an edit of the line, not a takeback of it. Added lines in `keep_out` (lines the commit replaced,
    now restored) do not count, so putting back the old wording is still a revert."""
    kept = set()
    for removed, added in change_blocks(pr_patch):
        candidates = [lower_words(line) for line in added if line not in keep_out]
        for line in removed:
            words = lower_words(line)
            if len(words) < 3:
                continue
            for other in candidates:
                if not close_in_length(words, other):
                    continue
                shared = len(set(words) & set(other))
                if words[:3] == other[:3] or shared * 2 >= max(len(set(words)), len(set(other))):
                    kept.add(line)
                    break
    return kept


def still_said(pr_patch: str, keep_out: set[str]) -> set[str]:
    """The removed lines of three or more words whose words all still appear, in order, in a line of close
    length the file keeps or gains anywhere in the patch: a duplicate dropped beside the entry that stays, or a comment
    folded into another one (PR #50003 dropping `cmux-deadline.workspace = true` under
    `cmux-deadline = { workspace = true, features = ["tokio"] }`). Added lines in `keep_out` do not count."""
    lines = [l[1:] for l in pr_patch.splitlines()
             if (l.startswith(" ") or (l.startswith("+") and not l.startswith("+++"))) and l[1:].strip() not in keep_out]
    streams = [lower_words(line) for line in lines]
    kept = set()
    for line in diff_lines(pr_patch)[0]:
        words = lower_words(line)
        if len(words) >= 3 and any(close_in_length(words, stream) and in_order(words, stream) for stream in streams):
            kept.add(line)
    return kept


def undoes(pr_patch: str, commit_patch: str, added_elsewhere: frozenset[str] = frozenset()) -> bool:
    """Whether a pull request's change to a file takes back a commit's change to it: it deletes
    most of what the commit added, and, when the commit replaced lines, puts most of them back."""
    pr_removed, pr_added = map(set, diff_lines(pr_patch))
    commit_removed, commit_added = map(set, diff_lines(commit_patch))
    # A line the pull request removes and adds back, here or in another file, moved; a line whose words
    # come back in order in the same edit was rewrapped; a line the same edit rewords was edited; a line
    # whose words the file still says elsewhere was a duplicate or was folded in. None was taken back.
    gone = (pr_removed - pr_added - added_elsewhere - reflowed(pr_patch, commit_removed)
            - reworded(pr_patch, commit_removed) - still_said(pr_patch, commit_removed))
    back = pr_added - pr_removed
    if not commit_added:
        return False
    if len(commit_added & gone) / len(commit_added) < 0.8:
        return False
    if not commit_removed:
        return True
    return len(commit_removed & back) / len(commit_removed) >= 0.5


def prefetch_blobs(repo_dir: str, base_sha: str, paths: list[str], timeout: float) -> None:
    """In a blobless history (risk-tier.yml fetches the base with --filter=blob:none: 16 MB in 5 s instead of
    681 MB in 115 s, 11-21), fetch every version of `paths` the blame and `git show` below read, in one round
    trip. Without it each version is its own lazy fetch: 52 s to blame 40 lines of cmux-next.yml, against 2 s
    with it. Best effort: in a full history, or when the fetch fails, the blame falls back to lazy fetches."""
    try:
        promisors = run_bounded(["git", "-C", repo_dir, "config", "--get-regexp", r"^remote\..*\.promisor$"],
                                   capture_output=True, text=True, timeout=10).stdout.split()
        remote = next((key[len("remote."):-len(".promisor")] for key in promisors[::2]), None)
        if not remote or not paths:
            return
        env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
        raw = run_bounded(["git", "-C", repo_dir, "log", "--format=", "--raw", "--no-abbrev", "--no-renames",
                              base_sha, "--", *paths], capture_output=True, text=True, env=env, timeout=timeout).stdout
        oids = {field for line in raw.splitlines() if line.startswith(":") for field in line.split()[2:4]}
        oids.discard("0" * 40)
        if oids:
            run_bounded(["git", "-C", repo_dir, "-c", "fetch.negotiationAlgorithm=noop", "fetch", "-q", "--no-tags",
                            "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none", "--stdin", remote],
                           input="\n".join(sorted(oids)) + "\n", capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        pass


def relaid_out(entries: list[dict]) -> frozenset[str]:
    """Files this pull request deletes whole while it adds files in the directory that replaces them: a registry
    split into one file per entry, `schemas/settings/source/agent-policy.json` into `.../agent-policy/<key>.json`
    (scripts/ci/entry_logs.py ENTRY_DIRS) or `Localizable.xcstrings` into `Localizable.xcstrings.d/<key>.xcstrings`
    (scripts/cmux-next/string_catalogs.py). Its lines move instead of going away, so deleting them takes nothing back
    (cmux#56291 read as taking back 56 pull requests, 2026-11-25)."""
    added = [e["filename"] for e in entries if e.get("status") == "added"]
    moved = set()
    for entry in entries:
        if entry.get("status") != "removed":
            continue
        path = entry["filename"]
        stem = path.rsplit(".", 1)[0] if "." in path.rsplit("/", 1)[-1] else path
        if any(a.startswith(stem + "/") or a.startswith(path + ".d/") for a in added):
            moved.add(path)
    return frozenset(moved)


def recent_reverts(entries: list[dict], repo_dir: str, base_sha: str, own: int,
                   now: float | None = None, unread: list[str] | None = None,
                   budget: float = REVERT_BUDGET_SECONDS) -> dict[int, list[str]]:
    """Pull requests (other than `own`) merged in the last RECENT_DAYS whose change to a file this
    pull request takes back, from `git blame` of the base: {pr number: [paths]}. The base's history
    only needs to reach RECENT_DAYS back; older lines blame to the shallow boundary and are skipped.
    Editing recent lines is ordinary; deleting what a recent commit added and restoring what it
    replaced is how a stale base undoes someone's work. Files git couldn't read in time are
    appended to `unread`, so the report can say what went unchecked."""
    cutoff = (now or time.time()) - RECENT_DAYS * 86400
    found: dict[int, list[str]] = {}
    added_anywhere = frozenset(line for e in entries for line in diff_lines(e.get("patch") or "")[1])
    moved = relaid_out(entries)
    entries = [e for e in entries if e["filename"] not in moved]
    deadline = time.monotonic() + budget
    blamed = [entry.get("previous_filename") or entry["filename"] for entry in entries[:MAX_BLAME_FILES]
              if deleted_ranges(entry.get("patch") or "") and entry.get("status") != "added"
              and not any(matches(entry.get("previous_filename") or entry["filename"], g) for g in GENERATED)]
    if budget > 0:
        prefetch_blobs(repo_dir, base_sha, blamed, timeout=max(1, budget / 3))

    def check_entry(entry: dict, *, allow_inner_pool: bool) -> tuple[list[tuple[int, str]], bool]:
        path = entry.get("previous_filename") or entry["filename"]
        patch = entry.get("patch") or ""
        ranges = deleted_ranges(patch)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return [], bool(ranges)
        # Generated files follow their sources; a revert shows on the source.
        if not ranges or entry.get("status") == "added" or any(matches(path, g) for g in GENERATED):
            return [], False
        args = ["git", "-C", repo_dir, "blame", "--porcelain"]
        for start, end in ranges[:50]:
            args += ["-L", f"{start},{end}"]
        try:
            out = run_bounded([*args, base_sha, "--", path], capture_output=True, text=True, errors="replace",
                                 timeout=min(30, max(1, remaining)))
        except subprocess.TimeoutExpired:
            out = None
        if out is None or out.returncode != 0:
            return [], True
        commits: dict[str, dict[str, str]] = {}
        current = None
        for line in out.stdout.splitlines():
            head = re.match(r"^([0-9a-f]{40}) \d+ \d+", line)
            if head:
                current = commits.setdefault(head.group(1), {})
            elif current is not None and line == "boundary":
                current["boundary"] = "1"
            elif current is not None and " " in line and not line.startswith("\t"):
                key, value = line.split(" ", 1)
                current.setdefault(key, value)
        candidates: list[tuple[str, int]] = []
        for sha, info in commits.items():
            if "boundary" in info or int(info.get("committer-time", "0")) < cutoff:
                continue
            number = PR_SUFFIX.search(info.get("summary", ""))
            if not number or int(number.group(1)) == own:
                continue
            candidates.append((sha, int(number.group(1))))
        if not candidates:
            return [], False

        def show_candidate(sha: str) -> str | None:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            try:
                return run_bounded(["git", "-C", repo_dir, "show", "--format=", sha, "--", path],
                                   capture_output=True, text=True, errors="replace",
                                   timeout=max(1, rem)).stdout
            except subprocess.TimeoutExpired:
                return None

        hits: list[tuple[int, str]] = []
        entry_unread = False
        if allow_inner_pool and len(candidates) > 1 and deadline > time.monotonic():
            with ThreadPoolExecutor(max_workers=min(4, len(candidates))) as pool:
                shown_list = list(pool.map(lambda c: show_candidate(c[0]), candidates))
            for (_sha, pr_num), shown in zip(candidates, shown_list):
                if shown is None:
                    entry_unread = True
                    continue
                if undoes(patch, shown, added_anywhere):
                    hits.append((pr_num, path))
        else:
            for sha, pr_num in candidates:
                if time.monotonic() > deadline:
                    entry_unread = True
                    break
                shown = show_candidate(sha)
                if shown is None:
                    entry_unread = True
                    continue
                if undoes(patch, shown, added_anywhere):
                    hits.append((pr_num, path))
        return hits, entry_unread

    capped = entries[:MAX_BLAME_FILES]
    eligible = [e for e in capped if deleted_ranges(e.get("patch") or "") and e.get("status") != "added"
                and not any(matches(e.get("previous_filename") or e["filename"], g) for g in GENERATED)]
    can_parallel = (budget > 0 and deadline > time.monotonic()
                    and not hasattr(run_bounded, "call_args_list")
                    and not hasattr(time.monotonic, "call_args_list"))
    if can_parallel and len(eligible) > 1:
        with ThreadPoolExecutor(max_workers=min(4, len(eligible))) as pool:
            results = list(pool.map(lambda e: check_entry(e, allow_inner_pool=False), eligible))
        for entry, (hits, entry_unread) in zip(eligible, results):
            for pr_num, path in hits:
                found.setdefault(pr_num, []).append(path)
            if entry_unread and unread is not None:
                unread.append(entry.get("previous_filename") or entry["filename"])
    else:
        for entry in capped:
            hits, entry_unread = check_entry(entry, allow_inner_pool=can_parallel)
            for pr_num, path in hits:
                found.setdefault(pr_num, []).append(path)
            if entry_unread and unread is not None:
                unread.append(entry.get("previous_filename") or entry["filename"])
    return {number: sorted(set(paths)) for number, paths in found.items()}


# At most this many Rust files are read on each side per grading. A file past the cap is graded on
# its hunks alone, which errs toward high.
MAX_RUST_SOURCES = 20


def git_files(repo_dir: str, ref: str, paths: list[str], timeout: float = 60) -> dict[str, str]:
    """{path: its text at `ref`} read from the clone at `repo_dir` (risk-tier.yml's blobless base history, which
    also holds the pull request's head): the blob ids from the trees it has, the blobs it lacks in one fetch
    round trip (prefetch_blobs' way), then one `git cat-file --batch`. A path git cannot read is left out, for
    the caller to read some other way; best effort, never raises. Git's fetch is not on the REST budget that a
    contents read spends: risk evidence's reds on 2026-11-28 were that budget refused (a grade with Rust deletes
    read up to 2 x MAX_RUST_SOURCES files through it)."""
    if not repo_dir or not paths:
        return {}
    env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    try:
        listed = run_bounded(["git", "-C", repo_dir, "ls-tree", "-z", ref, "--", *paths], capture_output=True,
                                text=True, env=env, timeout=timeout)
        if listed.returncode != 0:
            return {}
        oid_of = {}
        for entry in listed.stdout.split("\0"):
            meta, _, path = entry.partition("\t")
            parts = meta.split()
            if len(parts) == 3 and parts[1] == "blob" and path in paths:
                oid_of[path] = parts[2]
        if not oid_of:
            return {}
        unique_oids = list(dict.fromkeys(oid_of.values()))
        oid_set = set(unique_oids)
        promisors = run_bounded(["git", "-C", repo_dir, "config", "--get-regexp", r"^remote\..*\.promisor$"],
                                   capture_output=True, text=True, timeout=10).stdout.split()
        remote = next((key[len("remote."):-len(".promisor")] for key in promisors[::2]), None)
        if remote:
            have_out = run_bounded(["git", "-C", repo_dir, "cat-file", "--batch-check=%(objectname)"],
                                   input="\n".join(unique_oids) + "\n", capture_output=True, text=True, env=env,
                                   timeout=timeout).stdout
            have = {line.strip() for line in have_out.splitlines() if line.strip() in oid_set}
            missing = sorted(oid_set - have)
            if missing:
                run_bounded(["git", "-C", repo_dir, "-c", "fetch.negotiationAlgorithm=noop", "fetch", "-q",
                                "--no-tags", "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none",
                                "--stdin", remote], input="\n".join(missing) + "\n", capture_output=True, text=True,
                               timeout=timeout)
        texts: dict[str, str] = {}
        seen_oids: set[str] = set()
        batch = run_bounded(["git", "-C", repo_dir, "cat-file", "--batch"],
                            input=("\n".join(unique_oids) + "\n").encode("ascii"),
                            capture_output=True, env=env, timeout=timeout)
        data = batch.stdout or b""
        at = 0
        for oid in unique_oids:
            end = data.find(b"\n", at)
            if end < 0:
                break
            header = data[at:end].split()
            at = end + 1
            if len(header) == 3 and header[1] == b"blob":
                try:
                    size = int(header[2])
                except ValueError:
                    break
                if at + size > len(data):
                    break
                seen_oids.add(oid)
                try:
                    texts[oid] = data[at:at + size].decode("utf-8")
                except UnicodeDecodeError:
                    pass
                at += size + (1 if at + size < len(data) and data[at + size:at + size + 1] == b"\n" else 0)
            elif len(header) == 2 and header[1] == b"missing":
                seen_oids.add(oid)
            else:
                break
        if batch.returncode != 0 or len(seen_oids) < len(unique_oids):
            for oid in unique_oids:
                if oid in seen_oids:
                    continue
                got = run_bounded(["git", "-C", repo_dir, "cat-file", "blob", oid], capture_output=True, env=env,
                                  timeout=timeout)
                if got.returncode == 0:
                    try:
                        texts[oid] = got.stdout.decode("utf-8")
                    except UnicodeDecodeError:
                        pass
        return {path: texts[oid] for path, oid in oid_of.items() if oid in texts}
    except (OSError, subprocess.SubprocessError):
        return {}


def rust_sources(repo: str, ref: str, paths: dict[str, str], repo_dir: str | None = None) -> dict[str, str]:
    """{key: the Rust file at `ref`} for paths given as {key: path at ref}: from git in `repo_dir` when it has
    `ref` (git_files), else one contents read each. A file that can't be read is left out, so its lines are
    graded on their hunks alone."""
    sources = {}
    wanted = sorted(paths.items())[:MAX_RUST_SOURCES]
    local = git_files(repo_dir, ref, [path for _key, path in wanted]) if repo_dir else {}
    missing = []
    for key, path in wanted:
        if path in local:
            sources[key] = local[path]
        else:
            missing.append((key, path))

    def fetch_remote(path: str) -> str | None:
        try:
            return gh_run(["gh", "api", "-H", "Accept: application/vnd.github.raw+json",
                           f"repos/{repo}/contents/{quote(path)}?ref={ref}"])
        except RateLimited:
            raise
        except (subprocess.CalledProcessError, UnicodeDecodeError):
            return None

    if len(missing) > 1 and not hasattr(gh_run, "call_args_list"):
        with ThreadPoolExecutor(max_workers=min(6, len(missing))) as pool:
            futs = [(key, path, pool.submit(fetch_remote, path)) for key, path in missing]
            fetched = [(key, path, fut.result()) for key, path, fut in futs]
    else:
        fetched = [(key, path, fetch_remote(path)) for key, path in missing]
    for key, path, text in fetched:
        if text is not None:
            sources[key] = text
        else:
            print(f"::warning::couldn't read {printable(path)} at {ref[:12]}; its hunks alone grade it")
    return sources


def merge_base_of(repo: str, pr: dict, repo_dir: str | None = None) -> str:
    """The commit the pull request's patches are relative to; the base tip if it can't be read.
    From git when `repo_dir` has both ends (risk-tier.yml fetches the head there), else `compare`."""
    if repo_dir:
        try:
            sha = run_bounded(["git", "-C", repo_dir, "merge-base", pr["base"]["sha"], pr["head"]["sha"]],
                                 check=True, capture_output=True, text=True, timeout=30).stdout.strip()
            if re.fullmatch(r"[0-9a-f]{40}", sha):
                return sha
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError):
            pass
    try:
        return gh_json("api", f"repos/{repo}/compare/{pr['base']['sha']}...{pr['head']['sha']}",
                       "--jq", "{sha: .merge_base_commit.sha}")["sha"] or pr["base"]["sha"]
    except RateLimited:
        raise
    except (subprocess.CalledProcessError, json.JSONDecodeError, KeyError, TypeError):
        return pr["base"]["sha"]


def event_pull_request(path: str | None, number: str, attempt: str | None = None) -> dict | None:
    """The pull request as the triggering event delivered it ($GITHUB_EVENT_PATH), or None when there
    is no such file or it is about another pull request. It is the same object `GET pulls/N` returns
    (body, labels, user, author_association, head and base), as of the event, and saves that REST
    call on every first attempt. A later event runs this again, and its run cancels this one.
    A re-run (GITHUB_RUN_ATTEMPT above 1) gets the original event's payload, frozen at that event,
    so it reads the pull request live instead: re-running an old run must grade today's head,
    description and labels, as it always did."""
    attempt = os.environ.get("GITHUB_RUN_ATTEMPT", "1") if attempt is None else attempt
    if not path or attempt.strip() not in ("", "1"):
        return None
    try:
        pull = json.loads(Path(path).read_text()).get("pull_request")
    except (OSError, ValueError, AttributeError):
        return None
    if not isinstance(pull, dict) or str(pull.get("number")) != str(number):
        return None
    if not ((pull.get("head") or {}).get("sha") and (pull.get("base") or {}).get("sha")):
        return None
    return pull


GIT_STATUS = {"A": "added", "D": "removed", "M": "modified", "R": "renamed", "C": "copied", "T": "changed"}
NULL_OID = "0" * 40


def git_entries(repo_dir: str | None, merge_base: str, head_sha: str, timeout: float = 60) -> list[dict] | None:
    """The pull request's changed files as `pulls/N/files` lists them ({filename, status, previous_filename,
    patch}), read from the clone at `repo_dir` (risk-tier.yml's blobless base history, which holds the head too):
    the changed paths from the trees, the blobs both sides need in one fetch round trip, then one `git diff`.
    None when git cannot answer whole (no clone, a commit it lacks, a blob the fetch did not bring, a split that
    does not line up), so the caller reads the files API as before. The files API is on the REST budget whose
    refusals were risk evidence's false reds: 7 of 22 cmux false reds in the 4 h to 2026-11-29 08Z, job
    141271406208 refused `pulls/66571/files` (HTTP 403). Git's fetch is not on that budget."""
    if not repo_dir or not re.fullmatch(r"[0-9a-f]{40}", merge_base or "") or not re.fullmatch(
            r"[0-9a-f]{40}", head_sha or ""):
        return None
    env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    spec = ["-M", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=none", merge_base, head_sha]
    try:
        def raw_entries(renames: bool) -> tuple[list[dict], set[str]] | None:
            # Rename detection (-M) reads the blobs of an inexact rename, and with one missing (a blobless clone,
            # lazy fetch off) `git diff -M` exits 128: so the pass that names the blobs to fetch reads the trees
            # alone (--no-renames), and the entries come from a -M pass once the fetch brought them.
            # Before (cmux#67674 review F1): any PR with an inexact rename fell back to the files API.
            raw = run_bounded(["git", "-C", repo_dir, "diff", "--raw", "-z", "--no-abbrev",
                                  *(spec if renames else ["--no-renames", *spec[1:]])],
                                 capture_output=True, text=True, env=env, timeout=timeout)
            if raw.returncode != 0:
                return None
            fields = raw.stdout.split("\0")
            entries: list[dict] = []
            oids: set[str] = set()
            i = 0
            while i < len(fields) and fields[i]:
                meta = fields[i].lstrip(":").split()
                if len(meta) != 5:
                    return None
                old_mode, new_mode, old_oid, new_oid, status = meta
                letter = status[:1]
                if letter in ("R", "C"):
                    if i + 2 >= len(fields):
                        return None
                    entry = {"filename": fields[i + 2], "previous_filename": fields[i + 1]}
                    i += 3
                else:
                    if i + 1 >= len(fields):
                        return None
                    entry = {"filename": fields[i + 1]}
                    i += 2
                if letter not in GIT_STATUS:
                    return None
                entry["status"] = GIT_STATUS[letter]
                entries.append(entry)
                for mode, oid in ((old_mode, old_oid), (new_mode, new_oid)):
                    if oid != NULL_OID and mode != "160000":
                        oids.add(oid)
            return entries, oids

        listed = raw_entries(False)
        if listed is None:
            return None
        entries, oids = listed
        if not entries:
            return entries
        promisors = run_bounded(["git", "-C", repo_dir, "config", "--get-regexp", r"^remote\..*\.promisor$"],
                                   capture_output=True, text=True, timeout=10).stdout.split()
        remote = next((key[len("remote."):-len(".promisor")] for key in promisors[::2]), None)
        if remote and oids:
            out = run_bounded(["git", "-C", repo_dir, "cat-file", "--batch-check=%(objectname) %(objecttype)"],
                                 input="\n".join(sorted(oids)) + "\n", capture_output=True, text=True, env=env,
                                 timeout=timeout).stdout
            # With lazy fetch off, cat-file stops at the first blob it lacks (exit 128) on older git, so every blob
            # it did not echo back is missing; git 2.56 instead answers `<oid> missing` and goes on (exit 0), so a
            # line counts only when it names a type. Before: `.split()` read `<oid> missing` as present, nothing
            # was fetched and -M failed, so every inexact-rename PR fell back to the files API.
            have = {parts[0] for parts in (line.split() for line in out.splitlines())
                    if len(parts) == 2 and parts[1] in ("blob", "tree", "commit", "tag")}
            missing = sorted(oids - have)
            if missing:
                run_bounded(["git", "-C", repo_dir, "-c", "fetch.negotiationAlgorithm=noop", "fetch", "-q",
                                "--no-tags", "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none",
                                "--stdin", remote], input="\n".join(missing) + "\n", capture_output=True, text=True,
                               timeout=timeout)
        listed = raw_entries(True)
        if listed is None:
            return None
        entries = listed[0]
        diff = run_bounded(["git", "-C", repo_dir, "-c", "core.quotePath=false", "diff", "--patch", "-U3", *spec],
                              capture_output=True, env=env, timeout=timeout)
        if diff.returncode != 0:
            return None
        text = diff.stdout.decode("utf-8", errors="replace")
        chunks = re.split(r"^diff --git ", text, flags=re.M)[1:]
        if len(chunks) != len(entries):
            return None
        for entry, chunk in zip(entries, chunks):
            lines = chunk.split("\n")
            start = next((n for n, line in enumerate(lines) if line.startswith("@@ ")), None)
            body = [] if start is None else lines[start:]
            while body and body[-1] == "":
                body.pop()
            entry["patch"] = "\n".join(body)
        return entries
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def pr_mode(args: argparse.Namespace) -> int:
    base = f"repos/{args.repo}/pulls/{args.number}"
    # With the clone, the changed files come from git (git_entries), off the REST budget; else, or when git
    # cannot answer whole, from the files API as before (and in the old order: files, then the pull request).
    pr = git_base = entries = None
    if args.repo_dir:
        pr = event_pull_request(getattr(args, "event", None), args.number) or gh_json("api", base)
        git_base = merge_base_of(args.repo, pr, args.repo_dir)
        entries = git_entries(args.repo_dir, git_base, pr["head"]["sha"])
    if entries is None:
        entries = gh_items(f"{base}/files?per_page=100")
    if pr is None:
        pr = event_pull_request(getattr(args, "event", None), args.number) or gh_json("api", base)
    files = [f["filename"] for f in entries]
    patches = {f["filename"]: f.get("patch") or "" for f in entries}
    # A rename moves the old path too: grade both ends.
    files += [f["previous_filename"] for f in entries if f.get("previous_filename")]
    # Rust product files that add or remove a delete: read on that side, they place each line in or
    # out of a test module.
    rust = {e["filename"]: e for e in entries if e["filename"].endswith(".rs") and in_delete_scope(e["filename"])}
    adds = {path: path for path in rust if delete_lines(patches[path], "+")}
    removes = {path: e.get("previous_filename") or path for path, e in rust.items()
               if e.get("status") != "added" and delete_lines(patches[path], "-")}
    # The patches' line numbers are relative to the merge base, not the base branch's tip.
    merge_base = git_base or (merge_base_of(args.repo, pr, args.repo_dir) if removes or args.repo_dir
                              else pr["base"]["sha"])
    if (adds and removes
            and not hasattr(rust_sources, "call_args_list")
            and not hasattr(gh_run, "call_args_list")
            and not hasattr(run_bounded, "call_args_list")):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_adds = pool.submit(rust_sources, args.repo, pr["head"]["sha"], adds, args.repo_dir)
            f_removes = pool.submit(rust_sources, args.repo, merge_base, removes, args.repo_dir)
            add_sources, remove_sources = f_adds.result(), f_removes.result()
    else:
        add_sources = rust_sources(args.repo, pr["head"]["sha"], adds, args.repo_dir)
        remove_sources = rust_sources(args.repo, merge_base, removes, args.repo_dir)
    grade = classify(files, patches, add_sources, remove_sources)
    undone: dict[int, list[str]] = {}
    if args.repo_dir:
        unread: list[str] = []
        try:
            undone = recent_reverts(entries, args.repo_dir, merge_base, int(args.number), unread=unread)
        except Exception as error:  # The takeback check informs the grade; it never crashes it.
            print(f"::warning::takeback check failed: {type(error).__name__}")
            unread.extend(e["filename"] for e in entries if deleted_ranges(e.get("patch") or ""))
        for number, paths in sorted(undone.items()):
            grade.reasons.setdefault(f"held: takes back #{number}'s change from the last {RECENT_DAYS} days",
                                     []).extend(paths)
        if unread:
            # Never silent: the reviewer checks these by hand.
            grade.reasons.setdefault("note: the takeback check couldn't read these in time, so check them by hand",
                                     []).extend(sorted(set(unread)))
    # Only looked up for high, so low and normal cost no extra API calls.
    signed, blocked, unread = None, False, False
    if grade.tier == "high":
        try:
            signed, blocked = human_ok_by(args.repo, args.number, pr)
        except RateLimited as error:
            error.takeback_numbers = unowned_takebacks(pr.get("body") or "", list(undone))
            raise
        except (subprocess.CalledProcessError, ValueError, TypeError):
            # An unreadable comment, review or label read (or one past the page cap) could hide a
            # BLOCK: list it as held (risk-tier.yml then warns; the lander reads the verdict itself).
            signed, blocked, unread = None, False, True
    missing = missing_evidence(grade.tier, signed is not None, pr.get("body") or "", list(undone), blocked,
                               unread)
    pending = pending_review(grade.tier, signed is not None, blocked or unread)
    report = render(grade, missing, signed, pending)
    print(report)
    if pending:
        print(f"::warning::risk:high: {pending}")
    if args.summary:
        Path(args.summary).open("a").write(report + "\n")
    if args.files_out:
        # The changed files, for the next step's UI try line (ui_review_advisory.py --add-try): no second read.
        Path(args.files_out).write_text(json.dumps([{"filename": f} for f in files]))
    if args.github_output:
        with Path(args.github_output).open("a") as out:
            out.write(f"tier={grade.tier}\nlabel={LABELS[grade.tier]}\n")
            out.write(f"ready={'false' if missing else 'true'}\n")
            # risk-tier.yml grades again on GITHUB_TOKEN only when this is true: a refused sign-off read is the one
            # held verdict another token can change (tests/test_risk_tier.py).
            out.write(f"signoff_unread={'true' if unread else 'false'}\n")
            # Only an unowned takeback keeps the check red (risk-tier.yml): it is a stale-base squash
            # quietly reverting a merged change. A BLOCK on the head is the lander's to refuse.
            unowned = unowned_takebacks(pr.get("body") or "", list(undone))
            out.write(f"takes_back={'true' if unowned else 'false'}\n")
            out.write(f"takes_back_fix={takeback_fix(unowned) if unowned else ''}\n")
    return 0


def last_labeler(events: list[dict], name: str) -> str | None:
    """Who added the label, if it is still on: the last add, cleared by a later removal."""
    actor = None
    for event in events:
        if (event.get("label") or {}).get("name") != name:
            continue
        if event.get("event") == "labeled":
            actor = (event.get("actor") or {}).get("login")
        elif event.get("event") == "unlabeled":
            actor = None
    return actor


def head_verdicts(comments: list[dict], reviews: list[dict], head_sha: str,
                  author: str, pr: dict | None = None,
                  permission: Callable[[str], str | None] | None = None) -> list[tuple[str, str, str]]:
    """(at, "ship" or "block", who) for every trusted verdict on the head, one timeline as
    next_autoland reads it: an approval (not the author's) or change request of the head commit, a
    receipt line naming the full head sha that leads a comment or a review body, and such a line
    anywhere in the description. The description has no time of its own, so its lines rank below
    every comment and review (at ""): a later BLOCK comment still beats a SHIP line in it. Its author
    must be trusted the same way a commenter must: a TRUSTED author_association, or, through
    `permission` (login -> repository role), a WRITE_ROLES role when the token reads it as less.
    The cmux-bot App's receipt lines count too (next-review's, CMUX_BOT_NODE_ID), never its approvals."""
    found = []
    body = (pr or {}).get("body")

    def verdict(text: str, at: str, login: str, where: str = "") -> None:
        got = counted(text, head_sha, login=login, author=author, body=body)
        if got:
            found.append((at, got.verdict, f"{got.who}{where}"))

    def receipt(item: dict, at: str) -> None:
        verdict(next((line for line in (item.get("body") or "").splitlines() if line.strip()), ""), at,
                (item.get("user") or {}).get("login") or "")

    def trusted(item: dict) -> bool:
        user = item.get("user") or {}
        if user.get("type") != "User":
            return False
        if item.get("author_association") in TRUSTED:
            return True
        return permission is not None and bool(user.get("login")) and permission(user["login"]) in WRITE_ROLES

    def service(item: dict) -> bool:
        user = item.get("user") or {}
        return (user.get("type") == "Bot" and user.get("login") in CMUX_BOT_LOGINS
                and user.get("node_id") == CMUX_BOT_NODE_ID)

    if pr and trusted(pr):
        for text in strip_comments(pr.get("body") or "").splitlines():
            verdict(text, "", (pr.get("user") or {}).get("login") or "", " in the description")

    for review in reviews:
        if service(review):
            # Its receipt line only, and only in a plain review: an APPROVED (or dismissed) one mirrors another
            # account's receipt, maybe a self-started one, so its body never counts either.
            if review.get("state") == "COMMENTED":
                receipt(review, review.get("submitted_at") or "")
            continue
        if not trusted(review):
            continue
        at, login = review.get("submitted_at") or "", (review.get("user") or {}).get("login") or ""
        if review.get("commit_id") == head_sha:
            if review.get("state") == "APPROVED" and login != author:
                found.append((at, "ship", f"@{login}"))
            elif review.get("state") == "CHANGES_REQUESTED":
                found.append((at, "block", f"@{login}"))
        receipt(review, at)
    for comment in comments:
        if trusted(comment) or service(comment):
            receipt(comment, comment.get("created_at") or "")
    return found


def signed_off(comments: list[dict], reviews: list[dict], head_sha: str, author: str = "",
               pr: dict | None = None, permission: Callable[[str], str | None] | None = None) -> str | None:
    """Who passed the head, or None: the newest verdict on it must be a SHIP, so a later BLOCK or
    change request beats an earlier SHIP or approval, and a BLOCK wins a tie."""
    found = head_verdicts(comments, reviews, head_sha, author, pr, permission)
    if not found:
        return None
    _, verdict, who = max(found, key=lambda f: (f[0], f[1] == "block"))
    return who if verdict == "ship" else None


def role_reader(repo: str) -> Callable[[str], str | None]:
    """login -> its role on `repo` (role_name), one read per login. A failed read raises, so
    human_ok_by's caller lists the verdict as unread rather than drop a BLOCK it could not trust."""
    roles: dict[str, str | None] = {}

    def role(login: str) -> str | None:
        if login not in roles:
            roles[login] = (gh_json("api", f"repos/{repo}/collaborators/{login}/permission") or {}).get("role_name")
        return roles[login]
    return role


def human_ok_by(repo: str, number: str, pr: dict) -> tuple[str | None, bool]:
    """(who signed off, blocked) for a high pull request. Signed off: the newest verdict on the head
    (an independent review's receipt in a comment, a review or the description, an approval or a
    change request) is a SHIP, or, with no verdict on the head, the sign-off label added by a
    maintainer (admin or maintain role). Blocked: the newest verdict on the head is not a SHIP. The
    green compile is required on every tier by the merge path, not here."""
    head_sha = pr["head"]["sha"]
    comments_ep = f"repos/{repo}/issues/{number}/comments?per_page=100"
    reviews_ep = f"repos/{repo}/pulls/{number}/reviews?per_page=100"
    if not hasattr(gh_items, "call_args_list") and not hasattr(gh_run, "call_args_list"):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_comments = pool.submit(gh_items, comments_ep)
            f_reviews = pool.submit(gh_items, reviews_ep)
            first_exc: BaseException | None = None
            rate_exc: RateLimited | None = None
            comments = reviews = None
            for idx, fut in enumerate((f_comments, f_reviews)):
                try:
                    val = fut.result()
                    if idx == 0:
                        comments = val
                    else:
                        reviews = val
                except RateLimited as exc:
                    rate_exc = rate_exc or exc
                except BaseException as exc:
                    first_exc = first_exc or exc
            if rate_exc is not None:
                raise rate_exc
            if first_exc is not None:
                raise first_exc
    else:
        comments = gh_items(comments_ep)
        reviews = gh_items(reviews_ep)
    author = (pr.get("user") or {}).get("login") or ""
    permission = role_reader(repo)
    if head_verdicts(comments, reviews, head_sha, author, pr, permission):
        who = signed_off(comments, reviews, head_sha, author, pr, permission)
        return (f"{who} shipped {head_sha[:12]}", False) if who else (None, True)
    labels = {label["name"] for label in pr.get("labels", [])}
    for name in (HUMAN_OK_LABEL, WAIVED_LABEL):
        if name not in labels:
            continue
        actor = last_labeler(gh_items(f"repos/{repo}/issues/{number}/events?per_page=100"), name)
        if actor:
            role = permission(actor)
            if role in ("admin", "maintain"):
                return f"`{name}` is set by @{actor}", False
    return None, False


def printable(path: str) -> str:
    """A changed path as it may appear in a log or summary: no control characters (a newline in a
    file name could start a `::` workflow command), no backticks to break the code span."""
    return re.sub(r"[\x00-\x1f\x7f-\x9f\u2028\u2029`]", "?", path)


ORDER = {"held": 3, "high": 2, "normal": 1, "low": 0, "note": -1}


def render(grade: Grade, missing: list[str], signed: str | None = None, pending: str = "") -> str:
    out = [f"## Risk tier: {grade.tier}", ""]
    for reason, paths in sorted(grade.reasons.items(), key=lambda kv: -ORDER.get(kv[0].split(":")[0], 0)):
        shown = ", ".join(f"`{printable(p)}`" for p in paths[:5]) + (f" and {len(paths) - 5} more" if len(paths) > 5 else "")
        out.append(f"- {reason}: {shown}")
    out.append("")
    if signed:
        out.append(f"Signed off: {signed}.")
    if missing:
        out.append("Before merge:")
        out += [f"- {item}" for item in missing]
    elif pending:
        out.append(f"Warning: {pending}")
    elif grade.tier == "high":
        out.append("Nothing holds this pull request.")
    else:
        out.append(f"Nothing holds this pull request: {grade.tier} needs no person, only the usual agent "
                   "review and the checks relevant to the change.")
    out.append("\nPolicy: docs/ci/risk-tiers.md")
    return "\n".join(out)


def split_diff(diff: str) -> dict[str, str]:
    """A `git diff` split into {new path: its hunks}."""
    out: dict[str, list[str]] = {}
    current = None
    for line in diff.splitlines():
        if line.startswith("diff --git "):
            current = None
        elif line.startswith("+++ "):
            name = line[4:].strip()
            current = name[2:] if name.startswith("b/") else None
            if current is not None:
                out.setdefault(current, [])
        elif current is not None and not line.startswith("--- "):
            out[current].append(line)
    return {path: "\n".join(lines) for path, lines in out.items()}


def read_lines(path: str | None) -> list[str]:
    if not path:
        return []
    return [line.strip() for line in Path(path).read_text().splitlines() if line.strip()]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="mode", required=True)
    c = sub.add_parser("classify")
    c.add_argument("--files", required=True, help="one changed path per line")
    c.add_argument("--patches", help="a `git diff` of the change, for the data-deletion check")
    c.add_argument("--json", action="store_true")
    e = sub.add_parser("evidence")
    e.add_argument("--tier", choices=TIERS, required=True)
    e.add_argument("--human-ok", action="store_true")
    e.add_argument("--blocked", action="store_true", help="the newest verdict on the head is a BLOCK or FIX")
    p = sub.add_parser("pr")
    p.add_argument("--repo", required=True)
    p.add_argument("--number", required=True)
    p.add_argument("--repo-dir", help="a clone holding the base commit and RECENT_DAYS of its history, "
                   "for the takeback check (skipped without it)")
    p.add_argument("--github-output")
    p.add_argument("--files-out", help="write the changed files here as JSON [{filename}]")
    p.add_argument("--summary")
    p.add_argument("--event", help="the event payload ($GITHUB_EVENT_PATH); its pull_request saves the "
                   "GET pulls/N call")
    args = parser.parse_args(argv)

    if args.mode == "classify":
        patches = split_diff(Path(args.patches).read_text()) if args.patches else {}
        grade = classify(read_lines(args.files), patches)
        print(json.dumps(grade.as_json(), indent=2) if args.json else grade.tier)
        return 0
    if args.mode == "evidence":
        missing = missing_evidence(args.tier, args.human_ok, blocked=args.blocked)
        for item in missing:
            print(f"missing: {item}")
        return 1 if missing else 0
    try:
        return pr_mode(args)
    except RateLimited as error:
        return ungraded(args, error)


if __name__ == "__main__":
    sys.exit(main())
