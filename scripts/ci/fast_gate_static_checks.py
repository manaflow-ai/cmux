#!/usr/bin/env python3
"""The "cmux-next checks" job's whole-tree guards, on a pull request's merge, before it lands.

Why: the checks job (cmux-next.yml, job `checks`) runs on a feat-cmux-next pull request only with the full-ci label,
and the fast gates job skips a same-repository head for the land tier, so these guards first ran after the merge. On
2026-11-29 base tier run 46286537254 had 15 of them red at once (default cursor, concurrency, string
tables, concentric containers, reduce motion, connection notices, retry prompts, layout grid, instrument tokens, ...),
each landed by a pull request no check had judged; the checks job was red on 5 of 5 base tier runs that day.

What: each guard below whose inputs the merge changes runs on the merge (HEAD). A red there is the pull request's when
the same guard passes on the base (HEAD^1, exported to a scratch tree), or when it is red on both and the merge prints
a finding line the base does not (added_findings): a red the base already has is base debt, named as a warning, only
for the findings the base has too. Why: excusing a guard whole while the base was red let every pull request add to
it unseen, so a red guard never turned green again (2026-12-01: the checks job 0/9 on base tier runs, 15 checks red;
Leo, 2026-11-25, ask-b2be76fec0: find "the most genuinely compile/build break catching"). The guards run together; the slowest (concurrency, crash safety)
take about 2 minutes on the base tier's runner. The checks job itself is unchanged and still judges every tier.
Crash safety is not here: its step in the checks job is a batch cadence ratchet that skips ordinary PRs on purpose.

Usage: fast_gate_static_checks.py [--repo DIR] [--base REV] [--head REV] [--changed FILE] [--list | --route]
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import errno
import hashlib
import http.client
import json
import os
import platform
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path
try:
    import pwd
except ImportError:  # Windows
    pwd = None
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

PKG = "Packages/macOS/CmuxNext/"
S = "scripts/cmux-next/"
Guard = tuple[str, list[str], tuple[str, ...]]

# (the checks job's step name, argv with {root} for the tree, the path prefixes that are its inputs). The step names
# are cmux-next.yml's, so a red here names the same check a base tier run would (the fleet rule step's name is cut
# to its prefix: the full one names a fleet host, which this public-scanned repo must not carry).
FLEET_RULE_GUARD = "Fleet rule lints (keychain, p" + "kill)"  # split so this file does not carry the lint's own pattern word
# ci-guards.yml's step name for tests/test_ios_kit_live_test_sleeps.py.
LIVE_SLEEPS_GUARD = "Validate registered ios kit live test sleeps"

GUARDS: list[Guard] = [
    ("Default cursor (no pointing hand in app UI)",
     ["python3", "-I", S + "check-default-cursor.py", "{root}"], (PKG, "webviews/", S + "check-default-cursor.py")),
    ("Main-thread concurrency",
     ["bash", S + "check-concurrency.sh", "{root}/" + PKG.rstrip("/")], (PKG, "Packages/Shared/", S + "check-concurrency")),
    ("String tables (21 languages)",
     ["bash", S + "check-l10n.sh", "{root}"], (PKG, S + "check-l10n")),
    ("Containers concentric with their buttons",
     ["python3", "-I", S + "check-concentric-containers.py", "{root}"], (PKG, "webviews/src/", S + "check-concentric")),
    ("Reduce Motion audit",
     ["python3", "-I", S + "reduce-motion-audit.py", "--root", "{root}", "--check"],
     (PKG, "webviews/", "cmux-next-ios/", S + "reduce-motion")),
    ("Connection notices",
     ["bash", S + "check-connection-notices.sh", "{root}"],
     (PKG, "webviews/", "cmux-next-ios/", "web/", S + "check-connection-notices")),
    ("Retry prompts",
     ["python3", "-I", S + "check-retry-prompts.py", "--root", "{root}"],
     (PKG, "webviews/", "cmux-next-ios/", S + "check-retry-prompts")),
    ("Layout grid",
     ["python3", "-I", S + "gen-layout-grid.py", "--check"], (PKG, "webviews/", "schemas/", S + "gen-layout-grid")),
    ("Instrument tokens",
     ["python3", "-I", S + "gen-instrument-tokens.py", "--check"],
     (PKG, "webviews/", "schemas/", S + "gen-instrument-tokens")),
    # The nightly's static capability check, in seconds and with no app build: a capability identify_capabilities adds
    # at runtime that the app lists and RUNTIME_ONLY misses fails every nightly at "Bundle the cmux-tui client". #70486
    # added agent-session-fork-live-v1 that way (capabilities.rs, agent_session_attach.rs, daemon-capabilities.json);
    # its pull request never ran this test (the step-table copy did not start for it), and nightly runs 46544406204,
    # 46548440788 and 46555108368 failed until #70744. Inputs: any crate source (the consts live outside
    # capabilities.rs), the app's list, the RUNTIME_ONLY script, the static check and the test. Its name is
    # cmux-next-guards.yml's step.
    ("Every runtime-added app capability is skipped by the static check",
     ["python3", "-I", "tests/test_cmux_next_static_capability_runtime_only.py"],
     ("cmux-tui/crates/", "plans/cmux-next/daemon-capabilities.json", S + "daemon_capability_needs.py",
      S + "check-daemon-capabilities.sh", "tests/test_cmux_next_static_capability_runtime_only.py")),
    # 2026-12-01: red on base tier run 46553278668, each landed by a pull request no check judged (#68375 added a
    # SwiftUI import). 7 to 27 s each on the tip; check-no-process-scan.py is not here (over 140 s on a checkout).
    ("UI text says only what you can act on",
     ["python3", "-I", S + "check-ui-text-budget.py", "{root}"],
     (PKG, "webviews/", "cmux-next-ios/", S + "check-ui-text-budget")),
    ("No new SwiftUI (macOS UI is AppKit)",
     ["python3", "-I", S + "check-no-swiftui.py", "{root}"], ("Packages/", S + "check-no-swiftui")),
    ("No new unbounded calls in acpmux",
     ["python3", "-I", S + "check-unbounded-calls.py", "--root", "{root}", "--ratchet",
      "{root}/" + S + "unbounded-calls-ratchet.json", "{root}/cmux-tui/crates/acpmux/src"],
     ("cmux-tui/crates/acpmux/src/", S + "check-unbounded-calls", S + "unbounded-calls-ratchet")),
    ("No literal state roots (per-build isolation S7, cx-is1kf.8)",
     ["bash", S + "check-state-roots.sh", "{root}", "--strict-rows"],
     ("Packages/", "cmux-tui/", "webviews/", "scripts/", S + "check-state-roots", S + "classic-ids-baseline")),
    ("Main-thread concurrency (main-actor work)",
     ["python3", "-I", S + "check-main-actor-work.py", "--root", "{root}"], (PKG, S + "check-main-actor-work")),
    # ci.yml's Fast static checks (scripts/verify-local.py) skips every pull request into feat-cmux-next, so these
    # three of its checks first ran after the merge: on 2026-11-27 cmux#55708 dropped a catalog's "version" key and
    # turned Fast static checks red on the base. Names and inputs are verify-local.py's CHECKS and CHECK_INPUTS.
    ("XCStrings structure",
     ["python3", "-I", "scripts/lint-xcstrings.py"], ("*.xcstrings", "scripts/lint-xcstrings.py")),
    ("Localization parity",
     # --limit 0: the whole listing, since the gate diffs it against the base's. In the first 40 lines, a change that
     # translates strings moved other lines into view, and those read as findings it added (cmux#83093, 2026-12-14).
     ["python3", "-I", "scripts/localization_catalog.py", "check", "--root", "{root}", "--limit", "0"],
     ("*.xcstrings", "scripts/localization_catalog.py", "scripts/localization-allowed-omissions.json",
      "scripts/localization-plurals.json")),
    ("Workspace Swift package groups",
     ["python3", "-I", "scripts/check-workspace-package-groups.py", "--check"],
     ("Packages/", "cmux.xcworkspace/contents.xcworkspacedata", "scripts/check-workspace-package-groups.py")),
    # 2026-12-03: #73635 added agents.desktopSessions.enabled to the settings schema without a published-keys.txt row;
    # no check on the pull request read the registry (ci/steps.toml's persisted-formats is land-tier), so the base's
    # cmux_next_persisted_settings_keys_published_or_retired went red (fixed by #73951). Same checker as that step;
    # seconds, no cargo. A finding the base already has is base debt, a new one fails the pull request.
    ("Persisted formats ship their migration (settings keys published or retired)",
     ["python3", "-I", "scripts/ci/persisted_formats.py", "--root", "{root}"],
     ("schemas/settings/", "persisted-formats/", "cmux-tui/persisted-formats/", "cmux-tui/crates/",
      "Packages/", "cmux-next-ios/", "webviews/src/", "scripts/ci/persisted_formats.py",
      "scripts/ci/fast_gate_static_checks.py")),
    # 2026-12-09: cmux#78738 fixed a red short-timeout ratchet on feat-cmux-next. Its one run was a step of `pr pipeline
    # / linux`, which the router starts for some changes only, and that step was red on the base, so each pull request
    # that added a hit in webviews/src/agent-session/, acpmux or the CmuxNext app merged with its new red excused.
    # Here it runs on every change to a file it scans, and only finding lines the base does not print fail. The name
    # is ci-guards.yml's step; the script and allowlist are each tree's own, as for every guard here.
    ("Validate short timeout ratchet",
     ["python3", "-I", "scripts/ci/check_short_timeouts.py", "--root", "{root}",
      "--allowlist", "{root}/tests/short-timeout-allowlist.json"],
     ("Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/", "Packages/macOS/CmuxNext/Sources/CmuxNextApp/",
      "Packages/macOS/CmuxNext/Sources/CmuxNextApps/", "cmux-tui/crates/acpmux/src/",
      "cmux-tui/crates/cmux-tui/src/cli/", "webviews/src/agent-session/", "scripts/ci/check_short_timeouts",
      "tests/short-timeout-allowlist.json", "tests/test_short_timeout_guard.py",
      "scripts/ci/fast_gate_static_checks.py")),
    # 2026-12-12: tests/test_ci_fleet_rule_lints.py (no kill-by-name commands; no fleet keychain item) went
    # red on feat-cmux-next twice in a week (cmux#75183, then #81598 and #44183): it ran only in the CI guard group and
    # the post-merge car guards, so the pull request that added the pattern kill merged unjudged. Any tracked file can
    # gain a match, so its input is every path (the prefix ""). About 18 s.
    (FLEET_RULE_GUARD,
     ["python3", "-I", "tests/test_ci_fleet_rule_lints.py"],
     ("",)),
    # 2026-12-11: cmux#74957 and #79012 added unexplained sleeps to the iPhone kit's live tests and merged unjudged;
    # cmux#80987 fixed the base red. Its only runs were the CI guard group and the post-merge car guards. Under 1 s.
    (LIVE_SLEEPS_GUARD,
     ["python3", "-I", "tests/test_ios_kit_live_test_sleeps.py"],
     ("cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLiveTests/", "tests/test_ios_kit_live_test_sleeps.py")),
    # 2026-12-15: cmux-doctor (scripts/cmux-doctor) as a ratchet. Its baseline.tsv lists the findings feat-cmux-next has;
    # --ratchet fails on a finding beyond it of a rule ratchet-policy.json marks "block" (measured false-positive rate
    # 0 of 20 sampled hits each: json-stringify-equality, swift-tracking-area-invisiblerect, whole-store-subscribe), and
    # on a fixed finding the baseline still lists, so the count only goes down. Warn-only rules print, never fail. The
    # pre-push hook runs the same check with --changed. A tree without the doctor (a base before it) prints nothing
    # the merge adds. About 3 s.
    ("cmux-doctor ratchet (blocking rules)",
     ["python3", "-I", "scripts/cmux-doctor/cmux-doctor.py", "--root", "{root}", "--ratchet"],
     ("webviews/src/", "Packages/macOS/CmuxNext/Sources/", "cmux-tui/crates/", "scripts/cmux-doctor/")),
]

# The CI copy guard (ci/steps.d/ci-copy-of-cmux-infra.toml: a new file under scripts/ci/ or a hand edit of a file
# .github/ci-infra.manifest lists is refused). Its step is a land_gate step of pr-pipeline.yml's linux job, and that
# job runs only on the full tier, so a head that never reached it merged unjudged: cmux#77612 added
# scripts/ci/overflow_memory_floor.py with no pr pipeline run on its cheap-tier run (the pipeline it got later turned
# red at the second the lander merged it), and cmux#77627 hand-edited scripts/ci/one_linux_label.py. Here it runs on
# every pull request whose change touches the step's own inputs, read from the step file so the two cannot drift.
COPY_STEP_FILE = "ci/steps.d/ci-copy-of-cmux-infra.toml"
COPY_STEP = "ci-copy-of-cmux-infra"
COPY_GUARD = "scripts/ci and the CI guard tests are cmux-infra's copy"
# The step's inputs as path prefixes, for a tree without the step file (cmux-infra's own checkout).
COPY_INPUTS_FALLBACK = ("scripts/ci/", "tests/test_", ".github/ci-infra.manifest", ".github/ci-infra.pin")


def glob_prefix(pattern: str) -> str:
    """A step input glob as the path prefix every path it matches starts with ("scripts/ci/**" -> "scripts/ci/"):
    the prefix matches a superset, so the guard runs on at least every change the step would."""
    return re.split(r"[*?\[]", pattern, maxsplit=1)[0]


def copy_step_inputs(root: Path) -> tuple[str, ...]:
    try:
        import tomllib
        step = tomllib.loads((root / COPY_STEP_FILE).read_text(encoding="utf-8"))["step"][COPY_STEP]
        return tuple(glob_prefix(str(p)) for p in step["inputs"]) or COPY_INPUTS_FALLBACK
    except (ImportError, OSError, ValueError, KeyError, TypeError):
        return COPY_INPUTS_FALLBACK


# Each tree is judged on its own change: the base export's HEAD^1 is the base's parent (see give_history), and the
# merge tree's base is --base (copy_base), so the merge's red names the pull request's files, which the base's output
# does not (added_findings).
COPY_BASE_ENV = "CMUX_CI_COPY_BASE=HEAD^1"
# The test is cmux's and is being deleted there (RFD 0284 step 3, its replacement is tests/test_ci_scripts_from_overlay.py):
# a tree without it passes with a note, so the guard works before and after the deletion lands.
COPY_TEST = "tests/test_scripts_ci_moved_to_cmux_infra.py"
RUN_IF_PRESENT = (
    "import os, sys\n"
    "t = sys.argv[1]\n"
    "if not os.path.isfile(t):\n"
    "    print(t + ' is absent in this tree: copy guard skipped (replaced by the overlay guard)')\n"
    "    sys.exit(0)\n"
    "os.execv(sys.executable, [sys.executable, '-I', t])\n"
)
GUARDS.append((COPY_GUARD,
               ["env", COPY_BASE_ENV, "python3", "-I", "-c", RUN_IF_PRESENT, COPY_TEST],
               copy_step_inputs(Path(__file__).resolve().parents[2])))

# An input that is any path the change adds, not a prefix: a guard over every tracked path is reached by a new file
# anywhere, which no prefix list names ahead of time. 2026-12-01: #70655 (docs/lifecycle/) and #70854
# (.github/cloud-prod-test-sweep/) added folders with no relevance-map unit and merged green, and
# tests/test_bench_relevance_map.py went red on the base after the merge; #75327 fixed the next one by hand. The step
# that runs that test routes on the map's own files, so the pull request adding the folder never ran it. About 1 s.
# Picks forward #71095. Detector: cmux/tests/test_fast_gate_relevance_map_guard.py
ADDED = "(any added path)"
MAPPED_GUARD = "Every tracked path has a relevance-map unit"
GUARDS.append((MAPPED_GUARD,
               ["python3", "-I", "scripts/bench/check-tracked-paths-mapped.py", "{root}"],
               (ADDED, "docs/benches/relevance-map.toml", "ci/steps.toml", "scripts/bench/benchlib/relevance.py",
                "scripts/bench/check-tracked-paths-mapped.py")))


def copy_base(repo: Path, base: str, head: str) -> str:
    """The copy guard's base on the merge tree: where HEAD left --base, not HEAD^1.

    HEAD^1 is the base only on GitHub's merge ref. A controller placement or overflow ci-step checks out the pull
    request's head, and a head that merged the base in ("Merge feat-cmux-next into lane/x") has the lane as HEAD^1: the
    guard then judged everything the base brought in as the pull request's change. 2026-12-11 02:05Z, cmux#78989,
    #79859 and #79742: the base's pin bump came in with the merge, the guard checked the whole copy, found the base's own
    drift (cmux#79422 edited scripts/ci/affected-jobs.json by hand) and said "this pull request turns it red" on three
    pull requests that never touched scripts/ci. A tree without the history for merge-base gets --base itself, which
    the guard fetches when it is missing."""
    try:
        if git(repo, "rev-parse", "--verify", "-q", f"{head}^1^{{commit}}").strip() == \
                git(repo, "rev-parse", "--verify", "-q", f"{base}^{{commit}}").strip():
            return "HEAD^1"
    except subprocess.CalledProcessError:
        pass
    try:
        return git(repo, "merge-base", base, head).strip() or base
    except subprocess.CalledProcessError:
        return base


def on_merge(cmd: list[str], base: str) -> list[str]:
    """CMD with the copy guard's base set to BASE for the merge tree (the base tree keeps HEAD^1)."""
    return [f"CMUX_CI_COPY_BASE={base}" if a == COPY_BASE_ENV else a for a in cmd]

TIMEOUT_S = 600

# These guards read files in the two trees and do not query Git history. The
# routing prefixes in GUARDS are not their full read set.
CONCURRENCY_GUARDS = {
    "Main-thread concurrency": ("check-concurrency: ok", r"check-concurrency: \d+ violation\(s\)\."),
    "Main-thread concurrency (main-actor work)": (
        "check-main-actor-work: ok", r"check-main-actor-work: \d+ violation\(s\):",
    ),
}
CONCURRENCY_INPUTS = (
    "Packages/macOS/CmuxNext", "Packages/Shared", "scripts/cmux-next",
    "scripts/ci/api_call_log",
    "scripts/ci/fast_gate_static_checks.py", "scripts/ci/tree_result.py",
    "scripts/ci/cache_restore_receipt.py", ".github/workflows/cmux-next-fast-gates.yml",
    ".github/actions/tree-result", ".github/actions/cache-restore", ".github/actions/cache-save",
    ".gitattributes", ".github/.gitattributes", ".github/actions/.gitattributes",
    ".github/workflows/.gitattributes", "Packages/.gitattributes", "Packages/macOS/.gitattributes",
    "scripts/.gitattributes", "scripts/ci/.gitattributes",
)


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout


def changed_files(repo: Path, base: str, head: str, only: str = "") -> list[str]:
    flt = [f"--diff-filter={only}"] if only else []
    return [p for p in git(repo, "diff", "--no-renames", *flt, "--name-only", base, head).splitlines() if p]


def is_merge(repo: Path, head: str) -> bool:
    try:
        git(repo, "rev-parse", "-q", "--verify", f"{head}^2^{{commit}}")
        return True
    except (OSError, subprocess.CalledProcessError):
        return False


def added_files(repo: Path, base: str, head: str) -> list[str]:
    """The paths HEAD adds over BASE (a rename counts: the diff reads no renames); none when git cannot say, so a
    route on a tree without the base (a conflicted head) selects what the prefixes select, as before."""
    try:
        return changed_files(repo, base, head, "A")
    except (OSError, subprocess.CalledProcessError):
        return []


def matches(path: str, pattern: str) -> bool:
    """A path prefix, or "*.EXT": any file with that suffix anywhere in the tree."""
    return path.endswith(pattern[1:]) if pattern.startswith("*") else path.startswith(pattern)


def selected(changed: list[str], added: list[str] = ()) -> list[Guard]:
    """The guards whose input prefixes CHANGED reaches; a guard with the ADDED input also runs when the change ADDED
    any path."""
    return [g for g in GUARDS if any(matches(p, pre) for p in changed for pre in g[2] if pre != ADDED)
            or (ADDED in g[2] and any(added))]


def concurrency_key(repo: Path, base: str, head: str, guards: list[Guard]) -> str:
    commands = [(name, argv) for name, argv, _ in guards if name in CONCURRENCY_GUARDS]
    overrides = ("ENV", "CDPATH", "LD_PRELOAD", "LD_LIBRARY_PATH", "PYTHONHOME", "PYTHONUSERBASE",
                 "CHECK_CONCURRENCY_ONLY", "CHECK_CONCURRENCY_CALLER_PENDING")
    if not commands or any(os.environ.get(name) for name in overrides):
        return ""
    bootstrap = concurrency_bootstrap(repo)
    image = runner_image()
    if not image or bootstrap is None:
        return ""
    # Wave 1: run all 6 hygiene checks concurrently (combining rev-parse HEAD + head into one call).
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        f_revs = pool.submit(git, repo, "rev-parse", "HEAD", head)
        f_status = pool.submit(
            git, repo, "status", "--porcelain", "--untracked-files=all", "--ignored=matching",
            "--", *CONCURRENCY_INPUTS,
        )
        f_index = pool.submit(git, repo, "ls-files", "-v", "-z", "--", *CONCURRENCY_INPUTS)
        f_attr_info = pool.submit(git, repo, "rev-parse", "--git-path", "info/attributes")
        f_attr_global = pool.submit(git, repo, "var", "GIT_ATTR_GLOBAL")
        f_attr_system = pool.submit(git, repo, "var", "GIT_ATTR_SYSTEM")
        revs = f_revs.result().splitlines()
        status_out = f_status.result()
        index = f_index.result()
        attr_info = f_attr_info.result().strip()
        attr_global = f_attr_global.result().splitlines()
        attr_system = f_attr_system.result().splitlines()
    if len(revs) != 2 or revs[0] != revs[1]:
        return ""
    if status_out:
        return ""
    if any(not row.startswith("H ") for row in index.split("\0") if row):
        return ""
    attributes = [attr_info, *attr_global, *attr_system]
    if any((repo / path).exists() for path in attributes):
        return ""
    # Wave 2: run base/head tree listings, .gitattributes checks, and 4 runtime version probes concurrently.
    tools = ("python3", "bash", "git", "tar")
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        f_trees = [pool.submit(git, repo, "ls-tree", "-r", "-z", rev, "--", *CONCURRENCY_INPUTS) for rev in (base, head)]
        f_greps = [
            pool.submit(
                run_bounded,
                ["git", "-C", str(repo), "grep", "-q", "-e", "export-subst",
                 "-e", "working-tree-encoding", "-e", "filter=", rev, "--",
                 ".gitattributes", ":(glob)**/.gitattributes"],
                timeout=10,
            )
            for rev in (base, head)
        ]
        f_runtime = [
            pool.submit(
                run_bounded, [exe, "--version"], cwd=repo, text=True, timeout=5,
                stdout=subprocess.PIPE, check=True,
            )
            for exe in tools
        ]
        trees = [fut.result() for fut in f_trees]
        greps = [fut.result() for fut in f_greps]
        runtime_res = [fut.result() for fut in f_runtime]
    for entries, check in zip(trees, greps):
        if any(not row.startswith(("100644 blob ", "100755 blob ")) for row in entries.split("\0") if row):
            return ""  # A symlink or gitlink could read objects outside the declared inputs.
        # Export substitution can make archived bytes depend on the commit SHA
        # even with identical blobs. Checkout filters can read outside the tree.
        if check.returncode != 1:  # Only Git's definite no-match is reusable.
            return ""
    runtime = [res.stdout for res in runtime_res]
    payload = (image, platform.machine(), runtime, bootstrap, commands, trees)
    return hashlib.sha256(json.dumps(payload).encode()).hexdigest()


def concurrency_bootstrap(repo: Path) -> str | None:
    bash_env = os.environ.get("BASH_ENV")
    python_path = os.environ.get("PYTHONPATH")
    if not bash_env and not python_path:
        return "default"
    runner_temp = os.environ.get("RUNNER_TEMP")
    if not runner_temp:
        return None
    # Actions loads this tracked bootstrap in each bash step and copies it to
    # a runner-local directory. Check the copies, and key on the Git inputs
    # rather than paths that differ between runners.
    bootstrap = Path(runner_temp) / "api-call-log"
    if (bash_env, python_path, os.environ.get("API_CALL_LOG_DIR")) != (
        str(bootstrap / "env.sh"), str(bootstrap / "py"), str(bootstrap),
    ):
        return None
    source = repo / "scripts/ci/api_call_log"
    try:
        files = ("env.sh", "py/sitecustomize.py", "py/isolated.py")
        if all((bootstrap / name).read_bytes() == (source / Path(name).name).read_bytes() for name in files):
            return "api-call-log"
    except OSError:
        pass
    return None


def runner_image() -> list[str]:
    os_name, version = os.environ.get("ImageOS"), os.environ.get("ImageVersion")
    if os_name or version:
        return [os_name, version] if os_name and version else []
    # The owned Actions workers are provisioned Linux hosts and don't supply
    # the hosted image variables. Key on their installed runtime inventory.
    manifest = Path("/var/lib/dpkg/status")
    if os.environ.get("RUNNER_ENVIRONMENT") != "self-hosted" or not manifest.is_file():
        return []
    files = [manifest, Path("/etc/os-release")]
    for tool in ("python3", "bash", "git", "tar"):
        executable = shutil.which(tool)
        if not executable:
            return []
        files.append(Path(executable))
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(files)) as pool:
        digests = list(pool.map(lambda f: hashlib.sha256(f.read_bytes()).hexdigest(), files))
    return ["installed", platform.release(), *digests]


def concurrency_completed(name: str, result: tuple[int, str, float]) -> bool:
    rc, output, _ = result
    passed, findings = CONCURRENCY_GUARDS[name]
    last = output.rstrip().rsplit("\n", 1)[-1]
    return (rc == 0 and last.startswith(passed)) or (rc == 1 and re.match(findings, last) is not None)


def run(argv: list[str], root: Path) -> tuple[int, str, float]:
    start = time.monotonic()
    try:
        p = run_bounded(
            [a.replace("{root}", str(root)) for a in argv],
            cwd=root,
            capture_output=True,
            text=True,
            timeout=TIMEOUT_S,
            env={**os.environ, "GITHUB_WORKSPACE": str(root), "PYTHONDONTWRITEBYTECODE": "1"},
        )
        return p.returncode, p.stdout + p.stderr, time.monotonic() - start
    except subprocess.TimeoutExpired as e:
        return 124, f"timed out after {TIMEOUT_S} s\n{e.stdout or ''}{e.stderr or ''}", time.monotonic() - start


_EXPORT_TLS = threading.local()
_FAST_EXPORT_MAX_ARCHIVE_PATHS = 4000
_FAST_EXPORT_ARCHIVE_CHUNK = 500


def _base_temp_parent(repo: Path) -> str | None:
    """Prefer a writable sibling directory on the same filesystem as `repo` so base export can hardlink."""
    parent = repo.parent
    if parent != repo and parent.is_dir() and os.access(str(parent), os.W_OK | os.X_OK):
        return str(parent)
    return None


def _stream_archive(
    repo: Path,
    rev: str,
    into: Path,
    paths: list[str] | None = None,
    abort_event: threading.Event | None = None,
) -> bool:
    """Stream `git archive` into `tar -x`, terminating early when `abort_event` is set.

    Returns True when completed, False when aborted early.
    """
    cmd = ["git", "-C", str(repo), "archive", "--format=tar", rev]
    if paths:
        cmd.append("--")
        cmd.extend(paths)
    archive = subprocess.Popen(cmd, stdout=subprocess.PIPE, start_new_session=True)
    untar = subprocess.Popen(["tar", "-x", "-C", str(into)], stdin=archive.stdout, start_new_session=True)
    assert archive.stdout is not None
    archive.stdout.close()
    try:
        while True:
            rc = untar.poll()
            if rc is not None:
                break
            if abort_event is not None and abort_event.is_set():
                for proc in (archive, untar):
                    try:
                        proc.terminate()
                    except OSError:
                        pass
                for proc in (archive, untar):
                    try:
                        proc.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        try:
                            proc.kill()
                        except OSError:
                            pass
                        proc.wait()
                return False
            time.sleep(0.05)
        arch_rc = archive.wait()
        if rc != 0:
            raise subprocess.CalledProcessError(rc, "tar")
        if arch_rc != 0:
            raise subprocess.CalledProcessError(arch_rc, "git archive")
        return True
    except BaseException:
        for proc in (archive, untar):
            if proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass
                proc.wait()
        raise


def _fast_rmtree(root: Path) -> None:
    """Remove a large exported tree in parallel (2-level fan-out across large top-level dirs) to avoid serial stalls."""
    try:
        entries = list(root.iterdir())
    except OSError:
        return
    items: list[Path] = []
    top_dirs: list[Path] = []
    for entry in entries:
        if entry.is_dir() and not entry.is_symlink():
            try:
                children = list(entry.iterdir())
            except OSError:
                children = []
            if len(children) >= 4:
                items.extend(children)
                top_dirs.append(entry)
            else:
                items.append(entry)
        else:
            items.append(entry)

    def _rm_one(entry: Path) -> None:
        if entry.is_dir() and not entry.is_symlink():
            shutil.rmtree(entry, ignore_errors=True)
        else:
            try:
                entry.unlink()
            except OSError:
                pass

    if len(items) >= 8:
        workers = min(8, os.cpu_count() or 4, len(items))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(_rm_one, items))
    else:
        for entry in items:
            _rm_one(entry)
    for d in top_dirs:
        shutil.rmtree(d, ignore_errors=True)


def _collapse_archive_pathspecs(need_archive: list[str], preserved_paths: list[str]) -> list[str]:
    """Collapse complete subtrees of `need_archive` into directory pathspecs when no path under that
    directory is in `preserved_paths`.

    Sparse checkouts omit entire directories (e.g. thousands of files under `cmux-next-ios/verify/`).
    Collapsing them keeps `git archive` pathspecs tiny so `_try_fast_export()` hardlinks all present
    files instead of bailing out to a full-repo `git archive | tar -x`.
    """
    if not need_archive:
        return []
    blocked_dirs: set[str] = {""}
    for rel in preserved_paths:
        cur = os.path.dirname(rel)
        while cur and cur not in blocked_dirs:
            blocked_dirs.add(cur)
            cur = os.path.dirname(cur)
    specs: set[str] = set()
    for rel in need_archive:
        cur = rel
        while True:
            parent = os.path.dirname(cur)
            if parent in blocked_dirs:
                break
            cur = parent
        specs.add(cur)
    return sorted(specs)


def _leaf_dirs(dirs: set[str]) -> list[str]:
    """Drop ancestor directories already covered by a deeper child directory in `dirs`."""
    if len(dirs) <= 1:
        return list(dirs)
    parents: set[str] = set()
    for d in dirs:
        p = os.path.dirname(d)
        while p and p not in parents and p in dirs:
            parents.add(p)
            p = os.path.dirname(p)
    return sorted(dirs - parents)


def _try_fast_export(
    repo: Path,
    rev: str,
    into: Path,
    abort_event: threading.Event | None = None,
    *,
    with_history: bool = False,
    overlay_rels: list[str] | None = None,
    only_pathspecs: tuple[str, ...] | None = None,
) -> tuple[bool, bool, bool]:
    """Materialize `rev` into `into` by hardlinking unchanged clean tracked files on the same FS
    and streaming `git archive` only for changed/dirty/sparse/non-regular entries.

    When `with_history=True`, overlaps `give_history(repo, rev, into)` (which writes only `into/.git/`)
    with parallel hardlinking and `git archive`.
    When `overlay_rels` is provided, skips hardlinking/archiving paths that `lay_head_overlay` will overwrite.
    When `only_pathspecs` is provided, restricts `git ls-tree` to those pathspecs.

    Returns (handled, aborted, history_done): handled=False means caller should fall back to full `git archive`.
    """
    if os.environ.get("CMUX_STATIC_CHECKS_FAST_EXPORT", "1").strip().lower() in ("0", "false", "off", "no"):
        return False, False, False
    try:
        if os.stat(repo).st_dev != os.stat(into).st_dev:
            return False, False, False
    except OSError:
        return False, False, False
    head_check = subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "-q", "HEAD^{commit}"],
                                capture_output=True)
    if head_check.returncode != 0:
        return False, False, False
    if abort_event is not None and abort_event.is_set():
        return True, True, False
    ls_tree_cmd = ["git", "-C", str(repo), "ls-tree", "-r", "-z", rev]
    if only_pathspecs:
        ls_tree_cmd.append("--")
        ls_tree_cmd.extend(only_pathspecs)
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as git_pool:
            f_changed = git_pool.submit(
                subprocess.check_output,
                ["git", "-C", str(repo), "diff", "--no-renames", "--name-only", "-z", rev, "HEAD"],
            )
            f_dirty = git_pool.submit(
                subprocess.check_output,
                ["git", "-C", str(repo), "diff", "--name-only", "-z", "HEAD"],
            )
            f_tree = git_pool.submit(subprocess.check_output, ls_tree_cmd)
            f_sparse = git_pool.submit(skip_worktree_paths, repo)
            changed_raw = f_changed.result()
            dirty_raw = f_dirty.result()
            tree_raw = f_tree.result()
            sparse_paths = f_sparse.result()
    except (OSError, subprocess.CalledProcessError):
        return False, False, False

    skip = {p for p in changed_raw.decode("utf-8", "surrogateescape").split("\0") if p}
    skip.update(p for p in dirty_raw.decode("utf-8", "surrogateescape").split("\0") if p)
    skip.update(sparse_paths)
    overlay_set = set(overlay_rels) if overlay_rels else set()

    repo_s = str(repo)
    into_s = str(into)
    dirs: set[str] = set()
    links: list[tuple[str, str, str]] = []
    need_archive: list[str] = []
    submodule_paths: list[str] = []
    for entry in tree_raw.split(b"\0"):
        if not entry:
            continue
        meta, _, rel_b = entry.partition(b"\t")
        if not rel_b:
            continue
        mode = meta.split(b" ", 1)[0]
        rel = rel_b.decode("utf-8", "surrogateescape")
        if rel in overlay_set:
            # lay_head_overlay will copy the uncommitted overlay file directly; skip wasted link/archive+unlink.
            continue
        if mode == b"160000":
            dirs.add(os.path.join(into_s, rel))
            submodule_paths.append(rel)
            continue
        if mode not in (b"100644", b"100755") or rel in skip:
            need_archive.append(rel)
            continue
        dst = os.path.join(into_s, rel)
        parent = os.path.dirname(dst)
        if parent and parent != into_s:
            dirs.add(parent)
        links.append((os.path.join(repo_s, rel), dst, rel))

    if not links and not (only_pathspecs and need_archive and len(need_archive) <= _FAST_EXPORT_MAX_ARCHIVE_PATHS):
        return False, False, False
    if links and len(need_archive) > _FAST_EXPORT_MAX_ARCHIVE_PATHS and len(need_archive) > 3 * len(links):
        return False, False, False
    pre_specs = _collapse_archive_pathspecs(
        need_archive, [rel for _, _, rel in links] + submodule_paths
    )
    if len(pre_specs) > _FAST_EXPORT_MAX_ARCHIVE_PATHS:
        return False, False, False

    leaf_dirs = _leaf_dirs(dirs)
    for idx, d in enumerate(leaf_dirs):
        if abort_event is not None and (idx & 63) == 0 and abort_event.is_set():
            return True, True, False
        os.makedirs(d, exist_ok=True)

    # Probe one link before fanning out so unsupported-hardlink FS errors bail cleanly.
    fatal_errnos = {errno.EXDEV, errno.EPERM, errno.EACCES, errno.EOPNOTSUPP}
    link_fallback: list[str] = []

    def _link_chunk(chunk: list[tuple[str, str, str]]) -> tuple[list[str], bool]:
        missed: list[str] = []
        for idx, (src, dst, rel) in enumerate(chunk):
            if abort_event is not None and (idx & 63) == 0 and abort_event.is_set():
                return missed, False
            try:
                os.link(src, dst)
            except OSError as err:
                if err.errno in fatal_errnos:
                    return missed, True
                missed.append(rel)
        return missed, False

    if links:
        first_src, first_dst, first_rel = links[0]
        try:
            os.link(first_src, first_dst)
        except OSError as err:
            if err.errno in fatal_errnos:
                return False, False, False
            link_fallback.append(first_rel)

    history_pool: concurrent.futures.ThreadPoolExecutor | None = None
    history_fut: concurrent.futures.Future | None = None
    history_done = False
    if with_history and not (abort_event is not None and abort_event.is_set()):
        history_pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
        history_fut = history_pool.submit(give_history, repo, rev, into, abort_event)

    try:
        rest = links[1:]
        if rest and not (abort_event is not None and abort_event.is_set()):
            if len(rest) >= 512:
                workers = min(8, os.cpu_count() or 4)
                chunk_sz = max(256, (len(rest) + workers - 1) // workers)
                chunks = [rest[i : i + chunk_sz] for i in range(0, len(rest), chunk_sz)]
                with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as link_pool:
                    for missed, fatal in link_pool.map(_link_chunk, chunks):
                        if fatal:
                            return False, False, False
                        link_fallback.extend(missed)
            else:
                missed, fatal = _link_chunk(rest)
                if fatal:
                    return False, False, False
                link_fallback.extend(missed)

        if abort_event is not None and abort_event.is_set():
            return True, True, False

        if link_fallback:
            fallback_set = set(link_fallback)
            need_archive.extend(link_fallback)
            preserved = [rel for _, _, rel in links if rel not in fallback_set] + submodule_paths
            archive_specs = _collapse_archive_pathspecs(need_archive, preserved)
        else:
            archive_specs = pre_specs
        if len(archive_specs) > _FAST_EXPORT_MAX_ARCHIVE_PATHS:
            return False, False, False
        for i in range(0, len(archive_specs), _FAST_EXPORT_ARCHIVE_CHUNK):
            if not _stream_archive(repo, rev, into, archive_specs[i : i + _FAST_EXPORT_ARCHIVE_CHUNK], abort_event):
                return True, True, False
        if history_fut is not None:
            history_fut.result()
            history_done = True
        return True, False, history_done
    finally:
        if history_pool is not None:
            history_pool.shutdown(wait=True)


def export(
    repo: Path,
    rev: str,
    into: Path,
    *,
    overlay_rels: list[str] | None = None,
    only_pathspecs: tuple[str, ...] | None = None,
) -> None:
    """REV's tree into INTO, hardlinking unchanged clean tracked files on the same filesystem
    (streaming only changed/dirty/sparse entries via git archive) and falling back to full
    `git archive | tar -x` across filesystems or on huge diffs."""
    abort_event = getattr(_EXPORT_TLS, "abort_event", None)
    if overlay_rels is None:
        overlay_rels = getattr(_EXPORT_TLS, "overlay_rels", None)
    if only_pathspecs is None:
        only_pathspecs = getattr(_EXPORT_TLS, "only_pathspecs", None)
    handled, aborted, history_done = _try_fast_export(
        repo, rev, into, abort_event, with_history=True,
        overlay_rels=overlay_rels, only_pathspecs=only_pathspecs,
    )
    if aborted:
        return
    if not handled:
        # Clean any partial dirs/files if fast export bailed mid-flight before full archive fallback.
        for child in list(into.iterdir()):
            if child.is_dir() and not child.is_symlink():
                shutil.rmtree(child, ignore_errors=True)
            else:
                try:
                    child.unlink()
                except OSError:
                    pass
        if not _stream_archive(repo, rev, into, None, abort_event):
            return
    if abort_event is not None and abort_event.is_set():
        return
    if not history_done:
        give_history(repo, rev, into, abort_event)
    if abort_event is not None and abort_event.is_set():
        return
    lay_head_overlay(repo, into, precomputed_rels=overlay_rels)


# The trees that carry the CI overlay: the fleet worker and the cmux-next checks job lay cmux-infra's ci-stable copy
# over scripts/ci (and the guard tests) in the merge checkout, uncommitted (RFD 0284).
OVERLAY_ROOTS = ("scripts/ci", "tests")


def lay_head_overlay(repo: Path, into: Path, *, precomputed_rels: list[str] | None = None) -> int:
    """Copy the merge checkout's uncommitted files under OVERLAY_ROOTS (changed against HEAD, or untracked) onto the
    base export, so both sides run one copy of each guard and its tests. Why (2026-12-13): the merge ran ci-stable's
    scripts/ci and the base export ran the base's own committed copy, so a guard whose code or linted file differs
    between them read as findings the pull request added: cmux#80844 changed 4 Swift files and failed "Fleet rule
    lints" (scripts/ci/cmux_next_screen_sharing_host.py) and "Persisted formats" (unreviewed_max) on controller
    placement, as did 3 more PRs on older bases (jobs 3389de50, 837592a3). guards_reached.sh and new_red_only.sh lay
    the overlay on their base the same way (cmux-infra#6665, #6452). The change itself is committed, so nothing of it
    moves. Returns the number of files laid."""
    if precomputed_rels is not None:
        rels = [rel for rel in precomputed_rels if (repo / rel).is_file() and not (repo / rel).is_symlink()]
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as git_pool:
            f_listed = git_pool.submit(
                subprocess.run,
                ["git", "-C", str(repo), "diff", "-z", "--name-only", "--diff-filter=d", "HEAD", "--", *OVERLAY_ROOTS],
                capture_output=True, text=True,
            )
            f_untracked = git_pool.submit(
                subprocess.run,
                ["git", "-C", str(repo), "ls-files", "-z", "-o", "--exclude-standard", "--", *OVERLAY_ROOTS],
                capture_output=True, text=True,
            )
            listed = f_listed.result()
            untracked = f_untracked.result()
        if listed.returncode != 0 or untracked.returncode != 0:
            return 0
        rels = [
            rel
            for rel in sorted(set(filter(None, (listed.stdout + untracked.stdout).split("\0"))))
            if (repo / rel).is_file() and not (repo / rel).is_symlink()
        ]
    for parent in sorted({(into / rel).parent for rel in rels}):
        parent.mkdir(parents=True, exist_ok=True)
    def _copy_overlay(rel: str) -> None:
        dst = into / rel
        # Unlink first so copying over a hardlinked base file never mutates `repo` or raises SameFileError.
        try:
            dst.unlink()
        except FileNotFoundError:
            pass
        shutil.copy2(repo / rel, dst)

    if len(rels) >= 16:
        workers = min(8, os.cpu_count() or 4)
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(_copy_overlay, rels))
    else:
        for rel in rels:
            _copy_overlay(rel)
    laid = len(rels)
    if laid:
        print(f"static checks: laid the merge checkout's overlay ({laid} file(s) under scripts/ci and tests) on the base")
    return laid


def give_history(
    repo: Path,
    rev: str,
    into: Path,
    abort_event: threading.Event | None = None,
) -> None:
    """Make the export a git tree whose HEAD is REV and whose HEAD^1 resolves, reading REPO's objects (no copy).
    Why: a guard that ratchets against HEAD^1 (check-connection-notices.sh) exits 2 "cannot judge" in a tree with no
    git and prints no finding, so every finding the base has was counted as added by the pull request (run
    46573239182: 3 "added" in Swift files a gallery change never touched). Where REPO is too shallow to hold REV's
    parent, HEAD is a stand-in commit of REV's tree on a parent with the same tree: the base judged against itself."""
    if abort_event is not None and abort_event.is_set():
        return
    tip = git(repo, "rev-parse", f"{rev}^{{commit}}").strip()
    if subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", f"{tip}^1^{{commit}}"],
                      capture_output=True).returncode != 0:
        who = ["-c", "user.name=static-checks", "-c", "user.email=static-checks@invalid",
               "-c", "gc.auto=0", "-c", "maintenance.auto=false"]
        tree = git(repo, "rev-parse", f"{tip}^{{tree}}").strip()
        parent = git(repo, *who, "commit-tree", tree, "-m", "stand-in for the base's parent").strip()
        tip = git(repo, *who, "commit-tree", tree, "-p", parent, "-m", "stand-in for the base").strip()
    if abort_event is not None and abort_event.is_set():
        return
    objects = (repo / git(repo, "rev-parse", "--git-common-dir").strip() / "objects").resolve()
    no_maint = ("-c", "gc.auto=0", "-c", "maintenance.auto=false")
    git(into, *no_maint, "init", "-q")
    (into / ".git/objects/info/alternates").write_text(f"{objects}\n")
    git(into, *no_maint, "update-ref", "--no-deref", "HEAD", tip)
    if abort_event is not None and abort_event.is_set():
        return
    git(into, *no_maint, "read-tree", "HEAD")  # the index lists the tree, so a guard's `git ls-files` sees what it sees on the merge


# What varies between two runs of one guard and is no finding: the tree's root (the merge is the checkout, the base a
# scratch export), a scratch path, a line number (an edit above a finding moves it), a duration.
_ROOTISH = re.compile(r"/tmp/[\w.-]+|/(?:home|Users|mnt|private)/\S*?/(?=(?:Packages|scripts|webviews|cmux-tui|web|"
                      r"cmux-next-ios|schemas|tests|docs|plans|\.github)/)")
_LINE_NO = re.compile(r"(:|\bline |#L)\d+")
_DURATION = re.compile(r"\b\d+(?:\.\d+)?\s?(?:ms|s)\b")
_NUMBER = re.compile(r"\d+")
# Lines a guard prints that are not findings: summaries and backlogs. An inventory tally ("N tables, M keys",
# "N catalogs, M locales: K parity errors") grows with every table a pull request adds while the finding lines above it
# stay the same; each finding is its own line. The prepush gate's INFO, kept equal to it
# by tests/test_ci_fast_gate_static_checks.py; 2026-12-01 cmux#70085 failed on check-l10n's tally, then
# on localization_catalog.py's. localization_catalog.py's "more strings await review" note is growth it reports and
# never fails (its DEBT_ENFORCED), so no pull request adding translated-by-machine strings to a catalog fails on it:
# cmux#73193 did, and the debt ratchet forbids raising the baseline to quiet it.
# check-tracked-paths-mapped.py's "N of M tracked paths fall back" is a tally too: M grows with every file a
# pull request adds, while its findings are the "unmapped: PATH" lines; 2026-12-13 cmux#82674 failed on it.
_INFO = re.compile(r"^(needs_review \(machine translated\)|note: more strings await review|\d+ [a-z]+, \d+ [a-z]+[,:]|::warning|.*ratchet debt|perf source guard: |\d+ of \d+ tracked paths fall back to a default)")


def _finding(line: str, roots: tuple[str, ...]) -> str:
    for root in roots:
        if root:
            line = line.replace(root.rstrip("/") + "/", "{root}/").replace(root.rstrip("/"), "{root}")
    line = _ROOTISH.sub("{root}/", line)
    return _DURATION.sub("{t}", _LINE_NO.sub(r"\1N", line)).strip()


def added_findings(merge_out: str, base_out: str, roots: tuple[str, ...] = ()) -> list[str]:
    """The finding lines MERGE_OUT prints that BASE_OUT does not, once each (a line the merge prints more often than the
    base counts again): roots, scratch paths, line numbers and durations masked (_finding). A line that differs from a
    base line only in its numbers, each no higher than the base's (a count the change lowered, "2 failure(s)" against
    "3"), adds nothing; one that is higher ("13 process-scan line(s), baseline 10" against 12) is the change's."""
    base: dict[str, int] = {}
    base_numbers: dict[str, list[list[int]]] = {}
    for raw in base_out.splitlines():
        line = _finding(raw, roots)
        if line:
            base[line] = base.get(line, 0) + 1
            base_numbers.setdefault(_NUMBER.sub("#", line), []).append([int(n) for n in _NUMBER.findall(line)])
    added = []
    for raw in merge_out.splitlines():
        line = _finding(raw, roots)
        if not line or _INFO.match(line):
            continue
        if base.get(line, 0) > 0:
            base[line] -= 1
            continue
        numbers = [int(n) for n in _NUMBER.findall(line)]
        if any(len(b) == len(numbers) and all(m <= n for m, n in zip(numbers, b))
               for b in base_numbers.get(_NUMBER.sub("#", line), ())):
            continue
        added.append(raw.rstrip())
    return added


def skip_worktree_paths(repo: Path) -> set[str]:
    """Tracked paths left off disk by a sparse checkout (`S ` in `git ls-files -t -z`)."""
    p = subprocess.run(["git", "-C", str(repo), "ls-files", "-t", "-z"], capture_output=True)
    if p.returncode != 0:
        return set()
    return {
        e[2:].decode("utf-8", "surrogateescape")
        for e in p.stdout.split(b"\0")
        if e.startswith(b"S ")
    }


def sparse(repo: Path) -> bool:
    """True when REPO's checkout leaves tracked files off disk (skip-worktree: a sparse checkout). A fleet placement
    checks cmux out sparse (cmux-next-ios/verify/ and other heavy paths are left out), while the base side is a full
    `git archive` export, so a guard that reads the whole tree saw two different trees."""
    return bool(skip_worktree_paths(repo))


def _sparse_reds_needing_full_head(
    reds: list[str],
    results: dict[str, tuple[int, str, float]],
    base_results: dict[str, tuple[int, str, float]],
    roots: tuple[str, ...],
    changed: list[str],
    omitted_paths: set[str],
) -> list[str]:
    """Subset of sparse-checkout red guards that still require a full HEAD `git archive` export.

    When the PR touches any skip-worktree (sparse-omitted) path, every red guard re-runs on a full
    HEAD export so findings in sparse-omitted edits are never missed. Otherwise HEAD and BASE are
    byte-identical on every omitted path, so a guard that already cleanly matched base debt (not
    `cannot_judge` and zero added findings vs full base) does not need a second 1.6 GB HEAD export.
    """
    if not reds or not omitted_paths:
        return []
    if any(p in omitted_paths for p in changed):
        return list(reds)
    pre_new = set(judge(results, base_results, roots))
    return [n for n in reds if n in pre_new or cannot_judge(results[n])]


# A guard's own word that it could not read the tree or its history (check-connection-notices.py exits 2 with "cannot
# judge this tree" on a sparse checkout). That is no verdict on the change, so it is never the pull request's red.
_CANNOT_JUDGE = re.compile(r"cannot judge", re.I)


# The step's exit when the only reds left are guards that could not judge the tree (the full export of HEAD failed, so
# the sparse refusal stands): no verdict, feat-parity-check.sh's setup-fault exit, which the build fleet retries on
# another worker and never records as the head's verdict. Before, that ended green (exit 0): a pass nothing judged.
# 2026-12-16, cmux#85367 at 6c0e920b, fleet job 46e39f4784fb4fa89887d618. Detector:
# test_fast_gate_static_checks_sparse.test_a_guard_still_unable_to_judge_gives_no_verdict_not_green.
NO_VERDICT = 3


def cannot_judge(result: tuple[int, str, float]) -> bool:
    rc, out, _ = result
    return rc == 2 and _CANNOT_JUDGE.search(out) is not None


def judge(results: dict[str, tuple[int, str, float]], base_results: dict[str, tuple[int, str, float]],
          roots: tuple[str, ...] = ()) -> list[str]:
    """The guards the pull request turned red: red on the merge, and green on the base or red there without a finding
    line the merge prints (added_findings). A base that gave no result counts as green: the red is the merge's. A merge
    result where the guard says it cannot judge the tree (cannot_judge) is no red: 2026-12-15 cmux#85114 changed two
    symbol files and failed "Connection notices" twice on controller placement, the guard refusing the sparse checkout."""
    new = []
    for name, (rc, out, secs) in results.items():
        if rc == 0 or cannot_judge((rc, out, secs)):
            continue
        base = base_results.get(name)
        if base is None or base[0] == 0 or added_findings(out, base[1], roots):
            new.append(name)
    return new



BASE_CACHE_SCHEMA = 1
BASE_CACHE_TTL_S = 86400
BASE_CACHE_PRISM_SCOPE = "static-checks-base"
BASE_CACHE_PRISM_TIMEOUT_S = 0.25
BASE_CACHE_MAX_BYTES = 256 * 1024
BASE_CACHE_DISK_MAX_ENTRIES = 512
BASE_CACHE_SENTINEL_ROOT = "{BASE_ROOT}"
DEFAULT_PRISMD_SOCKET = "/run/cmux-prismd/prismd.sock"
_SHA40_RE = re.compile(r"^[0-9a-f]{40}$")


_PRISM_SUBPROCESS_RUN = subprocess.run
HEAD_CACHE_SCHEMA = "cmux-static-checks-head/v1"
HEAD_CACHE_PRISM_SCOPE = "static-checks-head"
HEAD_CACHE_TTL_S = 604800
HEAD_CACHE_MAX_BODY_BYTES = 60000
HEAD_CACHE_MAX_DECOMPRESSED_BYTES = 4 * 1024 * 1024
HEAD_CACHE_SENTINEL_ROOT = "{HEAD_ROOT}"
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_HAS_BATCH_SIZE = 256
# Guards that inspect git history (HEAD^1 / git log) cannot be cached by HEAD tree alone.
_HEAD_CACHE_EXCLUDED_GUARDS = frozenset({
    COPY_GUARD,
    "Connection notices",
})


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


class _PrismUnixSession:
    """Reusable HTTP/1.1 keep-alive connection over AF_UNIX to prismd (auto-reconnects once on EOF)."""

    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        self._sock_path = sock_path
        self._timeout = timeout
        self._conn: _PrismUnixConn | None = None

    def close(self) -> None:
        if self._conn is not None:
            try:
                self._conn.close()
            except Exception:  # noqa: BLE001
                pass
            self._conn = None

    def __enter__(self) -> "_PrismUnixSession":
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close()

    def request(
        self,
        method: str,
        path: str,
        *,
        body: bytes | None = None,
        headers: dict[str, str] | None = None,
        max_read: int = 65536,
    ) -> tuple[int, bytes] | None:
        req_headers = dict(headers) if headers else {}
        req_headers.setdefault("Connection", "keep-alive")
        for attempt in range(2):
            conn = self._conn
            reused = conn is not None
            if conn is None:
                conn = _PrismUnixConn(self._sock_path, timeout=self._timeout)
                self._conn = conn
            try:
                conn.request(method, path, body=body, headers=req_headers)
                resp = conn.getresponse()
                raw = resp.read(max_read + 1)
                if len(raw) > max_read or resp.will_close:
                    self.close()
                return resp.status, raw[:max_read]
            except (
                http.client.RemoteDisconnected,
                http.client.BadStatusLine,
                http.client.CannotSendRequest,
                http.client.ResponseNotReady,
                BrokenPipeError,
                ConnectionResetError,
                EOFError,
            ):
                self.close()
                if reused and attempt == 0:
                    continue
                return None
            except Exception:  # noqa: BLE001
                self.close()
                return None
        return None



def _prism_is_disabled(env: dict[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if e.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return True
    if e.get("CMUX_PRISM_DAEMON", "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if e.get("CMUX_STATIC_CHECKS_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
        return True
    if e.get("CMUX_NEW_RED_ONLY_RECHECK_PATHS", "").strip():
        return True
    return False


def _prism_probe_socket(path: str, timeout_s: float = _PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def _base_cache_enabled() -> bool:
    raw = os.environ.get("CMUX_STATIC_CHECKS_BASE_CACHE", "1").strip().lower()
    return raw not in ("0", "false", "off", "no")


def _resolve_prismd_socket(env: dict[str, str] | None = None) -> str | None:
    if not hasattr(socket, "AF_UNIX"):
        return None
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return None
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "".
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = e.get("PRISM_DAEMON_SOCKET", "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else None
    candidates: list[str] = []
    if e.get("CMUX_PRISMD_SOCKET"):
        candidates.append(e["CMUX_PRISMD_SOCKET"].strip())
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = e.get("HOME", "")
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append(DEFAULT_PRISMD_SOCKET)
    if e.get("XDG_RUNTIME_DIR"):
        candidates.append(os.path.join(e["XDG_RUNTIME_DIR"], "cmux-prismd", "prismd.sock"))
    seen: set[str] = set()
    for candidate in candidates:
        if not candidate or candidate in seen:
            continue
        seen.add(candidate)
        if _prism_probe_socket(candidate):
            return candidate
    return None


def _prismd_ac_has(
    sock_path: str,
    scope: str,
    digests: list[str],
    *,
    session: _PrismUnixSession | None = None,
) -> set[str] | None:
    """1-RTT batch POST /v1/ac/has preflight. Returns None if unavailable (fail-open to direct GET)."""
    if not sock_path or not digests:
        return set()
    present: set[str] = set()
    scope_prefix = f"{scope}/"
    unique = list(dict.fromkeys(digests))
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        for i in range(0, len(unique), _PRISM_HAS_BATCH_SIZE):
            chunk = unique[i : i + _PRISM_HAS_BATCH_SIZE]
            body = json.dumps({"keys": [f"{scope_prefix}{d}" for d in chunk]}).encode("utf-8")
            res = active.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
                max_read=262144,
            )
            if res is None or res[0] != 200:
                return None
            try:
                data = json.loads(res[1].decode("utf-8"))
            except Exception:  # noqa: BLE001
                return None
            raw_present = data.get("present") if isinstance(data, dict) else None
            if not isinstance(raw_present, list):
                return None
            for item in raw_present:
                if not isinstance(item, str):
                    continue
                present.add(item[len(scope_prefix):] if item.startswith(scope_prefix) else item)
        return present
    finally:
        if own_session is not None:
            own_session.close()


def _prism_git(repo: Path, *args: str) -> str | None:
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["git", "-C", str(repo), *args],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def _is_overlay_rel(rel: str) -> bool:
    for root in OVERLAY_ROOTS:
        prefix = root.rstrip("/") + "/"
        if rel == root or rel.startswith(prefix):
            return True
    return False


def _head_repo_is_clean(repo: Path) -> bool:
    """True when no dirty/untracked path exists outside OVERLAY_ROOTS (`scripts/ci`, `tests`).

    ci-stable overlays (RFD 0284) modify files under `scripts/ci/` and `tests/` in the working
    tree without committing them; those files are cryptographically bound into every HEAD cache
    key via `_overlay_digest(repo)`. Any dirty/untracked path outside OVERLAY_ROOTS fails closed.
    """
    if not (repo / ".git").exists():
        return False
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=normal"],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    if proc.returncode != 0:
        return False
    tokens = proc.stdout.split(b"\0")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec:
            continue
        if len(rec) < 4 or rec[2:3] != b" ":
            return False
        code = rec[:2].decode("ascii", "replace")
        rel = os.fsdecode(rec[3:])
        if not _is_overlay_rel(rel):
            return False
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return False
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if not _is_overlay_rel(orig):
                return False
    return True


def _head_ac_get(
    sock_path: str,
    digest_hex: str,
    expected_name: str,
    repo_str: str,
    *,
    session: _PrismUnixSession | None = None,
) -> tuple[int, str, float] | None:
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{HEAD_CACHE_PRISM_SCOPE}/{digest_hex}",
            max_read=HEAD_CACHE_MAX_BODY_BYTES + 16384,
        )
        if res is None or res[0] != 200:
            return None
        data = json.loads(res[1].decode("utf-8"))
        if not isinstance(data, dict):
            return None
        if data.get("schema") != HEAD_CACHE_SCHEMA or data.get("name") != expected_name:
            return None
        rc = data.get("rc")
        b64 = data.get("out_zlib_b64")
        if not isinstance(rc, int) or isinstance(rc, bool) or not isinstance(b64, str):
            return None
        compressed = base64.b64decode(b64.encode("ascii"), validate=True)
        dobj = zlib.decompressobj()
        decompressed = dobj.decompress(compressed, HEAD_CACHE_MAX_DECOMPRESSED_BYTES + 1)
        if len(decompressed) > HEAD_CACHE_MAX_DECOMPRESSED_BYTES or not dobj.eof:
            return None
        out = decompressed.decode("utf-8", errors="replace")
        norm_repo = repo_str.rstrip("/")
        out = out.replace(HEAD_CACHE_SENTINEL_ROOT + "/", norm_repo + "/").replace(
            HEAD_CACHE_SENTINEL_ROOT, norm_repo
        )
        return (rc, out, 0.0)
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None
    finally:
        if own_session is not None:
            own_session.close()


def _head_ac_put(
    sock_path: str,
    digest_hex: str,
    name: str,
    res: tuple[int, str, float],
    repo_str: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    if not _base_verdict_cacheable(res):
        return False
    rc, out, _ = res
    norm_repo = repo_str.rstrip("/")
    norm_out = out.replace(norm_repo + "/", HEAD_CACHE_SENTINEL_ROOT + "/").replace(
        norm_repo, HEAD_CACHE_SENTINEL_ROOT
    )
    try:
        compressed = zlib.compress(norm_out.encode("utf-8", errors="replace"), level=6)
        payload = {
            "schema": HEAD_CACHE_SCHEMA,
            "name": name,
            "rc": rc,
            "out_zlib_b64": base64.b64encode(compressed).decode("ascii"),
        }
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    except Exception:  # noqa: BLE001
        return False
    if len(body) > HEAD_CACHE_MAX_BODY_BYTES:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        resp = active.request(
            "PUT",
            f"/v1/ac/{HEAD_CACHE_PRISM_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(HEAD_CACHE_TTL_S),
            },
            max_read=4096,
        )
        return resp is not None and 200 <= resp[0] < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def _build_head_guard_cache_keys(
    repo: Path,
    head_sha: str,
    head_tree: str,
    overlay: str,
    plat: list[str],
    guards: list[Guard],
    *,
    omitted_paths: set[str] | None = None,
) -> dict[str, str]:
    """Compute 2-tier content-addressed prismd AC keys for clean HEAD guards.

    - Fail-closed (omits key) for history/diff-reading guards (_HEAD_CACHE_EXCLUDED_GUARDS).
    - Tier A (cross-commit prefix-scoped): batches one `git ls-tree -r -z HEAD -- <pathspecs>`
      so commits touching unrelated directories keep unchanged guards cached cross-commit.
      On sparse checkouts (`omitted_paths` non-empty), a Tier A guard is still eligible ONLY
      when zero omitted paths fall under its declared input prefixes or `OVERLAY_ROOTS`.
    - Tier B (whole-tree non-diff-sensitive): keys on `HEAD^{tree}` for pure whole-tree guards
      such as FLEET_RULE_GUARD (~18s) and MAPPED_GUARD; always omitted on sparse checkouts.
    """
    omitted = omitted_paths or set()
    if omitted and any(_is_overlay_rel(p) for p in omitted):
        return {}
    prefix_eligible: list[tuple[str, list[str], tuple[str, ...]]] = []
    whole_eligible: list[tuple[str, list[str]]] = []
    pathspecs: set[str] = set()
    for name, argv, prefixes in guards:
        if name in _HEAD_CACHE_EXCLUDED_GUARDS:
            continue
        clean = _guard_tree_prefixes(name, prefixes)
        if clean is not None:
            if omitted and any(p.startswith(pre) for p in omitted for pre in clean):
                continue
            prefix_eligible.append((name, argv, clean))
            for pre in clean:
                if pre.endswith("/"):
                    pathspecs.add(pre.rstrip("/"))
                else:
                    parent = pre.rsplit("/", 1)[0] if "/" in pre else pre
                    pathspecs.add(parent)
        elif not omitted:
            whole_eligible.append((name, argv))

    out: dict[str, str] = {}
    if prefix_eligible and pathspecs:
        try:
            raw = _PRISM_SUBPROCESS_RUN(
                ["git", "-C", str(repo), "ls-tree", "-r", "-z", head_sha, "--", *sorted(pathspecs)],
                check=True,
                capture_output=True,
                timeout=15,
            ).stdout
        except (OSError, subprocess.SubprocessError):
            raw = None
        if raw is not None:
            entries: list[tuple[str, bytes]] = []
            for rec in raw.split(b"\0"):
                if not rec:
                    continue
                meta, sep, rel_b = rec.partition(b"\t")
                if not sep:
                    continue
                entries.append((rel_b.decode("utf-8", "surrogateescape"), meta))
            for name, argv, clean in prefix_eligible:
                th = hashlib.sha256()
                for rel, meta in entries:
                    if any(rel.startswith(pre) for pre in clean):
                        th.update(meta + b"\t" + rel.encode("utf-8", "surrogateescape") + b"\0")
                ov_tok = _guard_overlay_token(name, argv, clean, overlay)
                out[name] = hashlib.sha256(json.dumps(
                    {"schema": HEAD_CACHE_SCHEMA, "tier": "prefix-tree", "tree": th.hexdigest(),
                     "overlay": ov_tok, "platform": plat, "name": name, "argv": argv},
                    sort_keys=True, separators=(",", ":"),
                ).encode("utf-8")).hexdigest()

    for name, argv in whole_eligible:
        out[name] = hashlib.sha256(json.dumps(
            {"schema": HEAD_CACHE_SCHEMA, "tier": "head-tree", "head_tree": head_tree,
             "overlay": overlay, "platform": plat, "name": name, "argv": argv},
            sort_keys=True, separators=(",", ":"),
        ).encode("utf-8")).hexdigest()
    return out


def _head_cache_context(
    repo: Path,
    head_rev: str,
    guards: list[Guard],
    *,
    no_prism_cache: bool = False,
    overlay_snapshot: tuple[str, list[str]] | None = None,
) -> dict | None:
    if no_prism_cache:
        return None
    sock_path = _resolve_prismd_socket()
    if not sock_path:
        return None
    if not _head_repo_is_clean(repo):
        return None
    # On sparse checkouts, omit whole-tree guards and any prefix-scoped guard whose inputs overlap
    # skip-worktree paths; Tier A guards whose declared inputs are 100% present remain cacheable.
    omitted = skip_worktree_paths(repo)
    head_sha = _prism_git(repo, "rev-parse", "--verify", f"{head_rev}^{{commit}}")
    actual_head = _prism_git(repo, "rev-parse", "--verify", "HEAD^{commit}")
    if not head_sha or not actual_head or head_sha != actual_head:
        return None
    head_tree = _prism_git(repo, "rev-parse", "--verify", f"{head_sha}^{{tree}}")
    if not head_tree:
        return None
    ov = overlay_snapshot[0] if overlay_snapshot is not None else _overlay_digest(repo)
    if not ov:
        return None
    plat = [platform.system(), platform.machine(), f"{sys.version_info[0]}.{sys.version_info[1]}"]
    keys = _build_head_guard_cache_keys(repo, head_sha, head_tree, ov, plat, guards, omitted_paths=omitted)
    if not keys:
        return None
    return {
        "sock": sock_path,
        "head_sha": head_sha,
        "overlay": ov,
        "keys": keys,
    }


def _resolve_disk_cache_dir() -> Path | None:
    override = os.environ.get("CMUX_STATIC_CHECKS_BASE_CACHE_DIR", "").strip()
    if override:
        base = Path(override)
    else:
        if "CMUX_CI_SHARED_CACHE_DIR" in os.environ:
            shared = os.environ.get("CMUX_CI_SHARED_CACHE_DIR", "").strip()
            if not shared:
                return None
            base = Path(shared) / "static-checks-base-cache"
        else:
            shared = os.environ.get("CI_SHARED_CACHE_DIR", "").strip()
            if shared:
                base = Path(shared) / "static-checks-base-cache"
            else:
                job_base = os.environ.get("NEW_RED_ONLY_BASE_CACHE", "").strip()
                if not job_base:
                    return None
                job_base_path = Path(job_base)
                if job_base_path.is_symlink() or not job_base_path.is_dir():
                    return None
                base = job_base_path / "static-checks-base-cache"
    if base.is_symlink():
        return None
    try:
        base.mkdir(parents=True, exist_ok=True)
        return base if os.access(str(base), os.R_OK | os.W_OK) else None
    except OSError:
        return None


def _prismd_request(sock_path: str, method: str, key: str, body: bytes | None = None) -> tuple[int, bytes]:
    req_path = f"/v1/ac/{BASE_CACHE_PRISM_SCOPE}/{key}"
    headers = [f"{method} {req_path} HTTP/1.1", "Host: prismd", "Connection: close"]
    if body is not None:
        headers.append("Content-Type: application/json")
        headers.append(f"X-Prism-TTL-Seconds: {BASE_CACHE_TTL_S}")
        headers.append(f"Content-Length: {len(body)}")
    raw_req = ("\r\n".join(headers) + "\r\n\r\n").encode("ascii") + (body or b"")
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.settimeout(BASE_CACHE_PRISM_TIMEOUT_S)
        sock.connect(sock_path)
        sock.sendall(raw_req)
        chunks: list[bytes] = []
        total = 0
        while total < BASE_CACHE_MAX_BYTES + 4096:
            chunk = sock.recv(16384)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        resp = b"".join(chunks)
    finally:
        sock.close()
    head, sep, payload = resp.partition(b"\r\n\r\n")
    if not sep:
        return 0, b""
    first = head.split(b"\r\n", 1)[0].split()
    status = int(first[1]) if len(first) >= 2 and first[1].isdigit() else 0
    return status, payload


def _cache_get(key: str, sock_path: str | None, disk_dir: Path | None) -> dict | None:
    now = time.time()
    for raw in _cache_read_raws(key, sock_path, disk_dir):
        if len(raw) > BASE_CACHE_MAX_BYTES:
            continue
        try:
            doc = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            continue
        if not isinstance(doc, dict) or doc.get("schema") != BASE_CACHE_SCHEMA or doc.get("key") != key:
            continue
        ts = doc.get("ts")
        if not isinstance(ts, (int, float)) or now - ts > BASE_CACHE_TTL_S or ts - now > 300:
            continue
        return doc
    return None


def _cache_read_raws(key: str, sock_path: str | None, disk_dir: Path | None):
    if sock_path:
        try:
            status, payload = _prismd_request(sock_path, "GET", key)
            if status == 200 and payload:
                yield payload
        except OSError:
            pass
    if disk_dir is not None:
        fp = disk_dir / f"{key}.json"
        try:
            if fp.is_file() and fp.stat().st_size <= BASE_CACHE_MAX_BYTES:
                yield fp.read_bytes()
        except OSError:
            pass


def _cache_put(key: str, doc: dict, sock_path: str | None, disk_dir: Path | None) -> None:
    payload = json.dumps({**doc, "schema": BASE_CACHE_SCHEMA, "key": key, "ts": int(time.time())},
                         sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(payload) > BASE_CACHE_MAX_BYTES:
        return
    if sock_path:
        try:
            _prismd_request(sock_path, "PUT", key, payload)
        except OSError:
            pass
    if disk_dir is not None:
        tmp = disk_dir / f".{key}.{secrets.token_hex(4)}.tmp"
        dst = disk_dir / f"{key}.json"
        try:
            tmp.write_bytes(payload)
            os.replace(tmp, dst)
        except OSError:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass


def _self_script_digest() -> str:
    """SHA-256 of fast_gate_static_checks.py itself (binds runner logic without unrelated overlay churn)."""
    h = hashlib.sha256()
    try:
        h.update(Path(__file__).read_bytes())
    except OSError:
        h.update(b"missing-self")
    return h.hexdigest()


def _overlay_snapshot(repo: Path) -> tuple[str, list[str]] | None:
    """Digest of fast_gate_static_checks.py plus every uncommitted file lay_head_overlay() copies onto base,
    and the sorted list of regular overlay files to copy. Runs the 3 git probes in parallel and returns None
    on git errors or symlinks so callers fail closed."""
    h = hashlib.sha256()
    try:
        h.update(Path(__file__).read_bytes())
    except OSError:
        h.update(b"missing-self")
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as git_pool:
        f_listed = git_pool.submit(
            subprocess.run,
            ["git", "-C", str(repo), "diff", "-z", "--name-only", "--diff-filter=d", "HEAD", "--", *OVERLAY_ROOTS],
            capture_output=True, text=True,
        )
        f_deleted = git_pool.submit(
            subprocess.run,
            ["git", "-C", str(repo), "diff", "-z", "--name-only", "--diff-filter=D", "HEAD", "--", *OVERLAY_ROOTS],
            capture_output=True, text=True,
        )
        f_untracked = git_pool.submit(
            subprocess.run,
            ["git", "-C", str(repo), "ls-files", "-z", "-o", "--exclude-standard", "--", *OVERLAY_ROOTS],
            capture_output=True, text=True,
        )
        listed = f_listed.result()
        deleted = f_deleted.result()
        untracked = f_untracked.result()
    if listed.returncode != 0 or deleted.returncode != 0 or untracked.returncode != 0:
        return None
    untracked_rels = [
        rel for rel in filter(None, untracked.stdout.split("\0"))
        if "__pycache__" not in rel.rstrip("/").split("/") and not rel.endswith((".pyc", ".pyo"))
    ]
    raw_rels = sorted(set(filter(None, listed.stdout.split("\0"))) | set(untracked_rels))
    del_rels = sorted(set(filter(None, deleted.stdout.split("\0"))))
    rels: list[str] = []
    for rel in raw_rels:
        p = repo / rel
        if p.is_symlink():
            return None
        if p.is_file():
            rels.append(rel)

    def _hash_rel(rel: str) -> str | None:
        try:
            return hashlib.sha256((repo / rel).read_bytes()).hexdigest()
        except OSError:
            return None

    if len(rels) >= 32:
        workers = min(8, os.cpu_count() or 4)
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            digests = list(pool.map(_hash_rel, rels))
    else:
        digests = [_hash_rel(rel) for rel in rels]
    for rel, dig in zip(rels, digests):
        if dig is None:
            return None
        h.update(rel.encode("utf-8") + b"\0" + dig.encode("ascii") + b"\n")
    for rel in del_rels:
        h.update(rel.encode("utf-8") + b"\0deleted\n")
    return h.hexdigest(), rels


def _overlay_digest(repo: Path) -> str:
    """Digest of fast_gate_static_checks.py plus every uncommitted file lay_head_overlay() copies onto base."""
    snap = _overlay_snapshot(repo)
    return snap[0] if snap is not None else ""


def _base_cache_context(
    repo: Path,
    base_rev: str,
    *,
    no_prism_cache: bool = False,
    overlay_snapshot: tuple[str, list[str]] | None = None,
) -> dict | None:
    if not _base_cache_enabled():
        return None
    sock_path = None if no_prism_cache else _resolve_prismd_socket()
    disk_dir = _resolve_disk_cache_dir()
    if sock_path is None and disk_dir is None:
        return None
    try:
        base_sha = git(repo, "rev-parse", f"{base_rev}^{{commit}}").strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    if not _SHA40_RE.fullmatch(base_sha):
        return None
    has_parent = subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", f"{base_sha}^1^{{commit}}"],
        capture_output=True,
    ).returncode == 0
    ov = overlay_snapshot[0] if overlay_snapshot is not None else _overlay_digest(repo)
    if not ov:
        return None
    plat = [platform.system(), platform.machine(), f"{sys.version_info[0]}.{sys.version_info[1]}"]
    seen_key = hashlib.sha256(json.dumps(
        {"schema": BASE_CACHE_SCHEMA, "kind": "base-seen", "base": base_sha, "has_parent": has_parent,
         "overlay": ov, "platform": plat},
        sort_keys=True, separators=(",", ":"),
    ).encode("utf-8")).hexdigest()
    return {
        "base_sha": base_sha, "has_parent": has_parent, "overlay": ov, "platform": plat,
        "sock": sock_path, "disk": disk_dir, "seen_key": seen_key,
    }


# Guards whose base output depends on the entire tree, git history (HEAD^1), or added paths cannot use
# a prefix-scoped tree digest across different base SHAs and stay keyed on base_sha only.
_TREE_KEY_EXCLUDED_GUARDS = frozenset({
    FLEET_RULE_GUARD,
    COPY_GUARD,
    MAPPED_GUARD,
    "Connection notices",
})

# Audited built-in guards whose scripts and inputs never read scripts/ci/ or tests/ (the ci-stable overlay roots).
# Unrelated CI_INFRA_SHA bumps every few minutes therefore never invalidate their base or HEAD cache entries;
# changes to fast_gate_static_checks.py itself still invalidate via _self_script_digest().
# Unknown/custom guards stay fail-closed and bind the full overlay digest.
_NON_OVERLAY_GUARDS = frozenset({
    "Default cursor (no pointing hand in app UI)",
    "Main-thread concurrency",
    "String tables (21 languages)",
    "Containers concentric with their buttons",
    "Reduce Motion audit",
    "Retry prompts",
    "Layout grid",
    "Instrument tokens",
    "UI text says only what you can act on",
    "No new SwiftUI (macOS UI is AppKit)",
    "No new unbounded calls in acpmux",
    "Main-thread concurrency (main-actor work)",
    "XCStrings structure",
    "Localization parity",
    "Workspace Swift package groups",
    "cmux-doctor ratchet (blocking rules)",
})


def _guard_overlay_token(name: str, argv: list[str], prefixes: tuple[str, ...], overlay: str) -> str:
    """Return _self_script_digest() for audited non-overlay guards so unrelated ci-stable overlay churn never
    busts their cache; fail closed to the full overlay digest for every other guard."""
    if name not in _NON_OVERLAY_GUARDS or not prefixes:
        return overlay
    for pre in prefixes:
        if (
            not pre
            or pre == ADDED
            or pre.startswith(("scripts/ci", "tests"))
            or any(root.startswith(pre.rstrip("/") + "/") or pre.rstrip("/") == root for root in OVERLAY_ROOTS)
        ):
            return overlay
    for tok in argv:
        if "scripts/ci" in tok or "tests/" in tok:
            return overlay
    return _self_script_digest()


def _guard_cache_key(ctx: dict, name: str, argv: list[str], prefixes: tuple[str, ...] = ()) -> str:
    ov_tok = _guard_overlay_token(name, argv, prefixes, ctx["overlay"])
    return hashlib.sha256(json.dumps(
        {"schema": BASE_CACHE_SCHEMA, "kind": "guard", "base": ctx["base_sha"], "has_parent": ctx["has_parent"],
         "overlay": ov_tok, "platform": ctx["platform"], "name": name, "argv": argv},
        sort_keys=True, separators=(",", ":"),
    ).encode("utf-8")).hexdigest()


def _guard_tree_prefixes(name: str, prefixes: tuple[str, ...]) -> tuple[str, ...] | None:
    if name in _TREE_KEY_EXCLUDED_GUARDS or not prefixes:
        return None
    cleaned: list[str] = []
    for pre in prefixes:
        if not pre or pre == ADDED or any(ch in pre for ch in ("*", "?", "[")):
            return None
        cleaned.append(pre)
    return tuple(sorted(set(cleaned)))


def _build_guard_tree_cache_keys(repo: Path, ctx: dict, guards: list[Guard]) -> dict[str, str]:
    """Compute content-addressed per-guard input-tree cache keys at ctx['base_sha'] via one batched git ls-tree.

    When feat-cmux-next advances touching unrelated directories, guards whose declared input prefixes
    have identical git tree entries still hit cache and avoid re-exporting the 1.6 GB base tree."""
    eligible: list[tuple[str, list[str], tuple[str, ...]]] = []
    pathspecs: set[str] = set()
    for name, argv, prefixes in guards:
        clean = _guard_tree_prefixes(name, prefixes)
        if clean is None:
            continue
        eligible.append((name, argv, clean))
        for pre in clean:
            # Strip trailing slash for git pathspec; prefix matching handles prefix-of-filename patterns
            # (e.g. scripts/cmux-next/check-retry-prompts -> scan its parent dir).
            if pre.endswith("/"):
                pathspecs.add(pre.rstrip("/"))
            else:
                parent = pre.rsplit("/", 1)[0] if "/" in pre else pre
                pathspecs.add(parent)
    if not eligible or not pathspecs:
        return {}
    try:
        raw = subprocess.run(
            ["git", "-C", str(repo), "ls-tree", "-r", "-z", ctx["base_sha"], "--", *sorted(pathspecs)],
            check=True, capture_output=True,
        ).stdout
    except (OSError, subprocess.CalledProcessError):
        return {}
    entries: list[tuple[str, bytes]] = []
    for rec in raw.split(b"\0"):
        if not rec:
            continue
        meta, sep, rel_b = rec.partition(b"\t")
        if not sep:
            continue
        entries.append((rel_b.decode("utf-8", "surrogateescape"), meta))
    out: dict[str, str] = {}
    for name, argv, clean in eligible:
        th = hashlib.sha256()
        for rel, meta in entries:
            if any(rel.startswith(pre) for pre in clean):
                th.update(meta + b"\t" + rel.encode("utf-8", "surrogateescape") + b"\0")
        ov_tok = _guard_overlay_token(name, argv, clean, ctx["overlay"])
        out[name] = hashlib.sha256(json.dumps(
            {"schema": BASE_CACHE_SCHEMA, "kind": "guard-tree", "tree": th.hexdigest(),
             "overlay": ov_tok, "platform": ctx["platform"], "name": name, "argv": argv},
            sort_keys=True, separators=(",", ":"),
        ).encode("utf-8")).hexdigest()
    return out


def _base_verdict_cacheable(result: tuple[int, str, float]) -> bool:
    rc, out, secs = result
    return rc != 124 and rc < 128 and not cannot_judge((rc, out, secs))


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", default=".")
    ap.add_argument("--base", default="HEAD^1")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--changed", help="a file of changed paths, one a line (default: git diff BASE HEAD)")
    ap.add_argument("--added", help="a file of the paths the change adds, one a line (default: git diff "
                    "--diff-filter=A BASE HEAD, also with --changed)")
    output = ap.add_mutually_exclusive_group()
    output.add_argument("--list", action="store_true", help="print the guards the change selects and exit")
    output.add_argument("--route", action="store_true", help="print true if the change selects any guards, else false")
    ap.add_argument("--summary", help="append a markdown table here (GITHUB_STEP_SUMMARY)")
    reuse = ap.add_mutually_exclusive_group()
    reuse.add_argument("--concurrency-key", action="store_true", help="print a key for the two concurrency guards")
    reuse.add_argument("--concurrency-hit", action="store_true", help="reuse the validated concurrency guard verdict")
    reuse.add_argument("--concurrency-receipt", type=Path, help="write a result output after a cacheable comparison")
    ap.add_argument("--no-prism-cache", action="store_true",
                    help="disable local prismd action cache lookups and writes")
    args = ap.parse_args(argv)
    repo = Path(args.repo).resolve()
    changed = (Path(args.changed).read_text().splitlines() if args.changed
               else changed_files(repo, args.base, args.head))
    # With --changed and no --added (the fast gates' route step), the adds come from git only on a merge commit, the
    # tree that route reads: a plain checkout's last commit is not the change the --changed file names.
    added = (Path(args.added).read_text().splitlines() if args.added
             else added_files(repo, args.base, args.head) if not args.changed or is_merge(repo, args.head) else [])
    guards = selected(changed, added)
    if args.route:
        print("true" if guards else "false")
        return 0
    if args.concurrency_key:
        if not args.changed:
            print(concurrency_key(repo, args.base, args.head, guards))
        return 0
    if args.concurrency_hit:
        remaining = [guard for guard in guards if guard[0] not in CONCURRENCY_GUARDS]
        if len(remaining) != len(guards):
            print("static checks: reusing the prior concurrency comparison")
            if not remaining:
                return 0
        guards = remaining
    if args.list or not guards:
        for name, _, _ in guards:
            print(name)
        if not guards:
            print("static checks: the change touches no guard's inputs")
        return 0
    # The base runs beside the merge, not after it: the base has been red on most of these guards for days, so nearly
    # every run needed the base pass anyway, and running it second doubled the job (2026-12-01, job 142475969178: the
    # step took 178 s, its slowest merge guard 57 s). A base result is read only for a guard
    # red on the merge, as before; one green on the merge is computed and dropped. Detector:
    # test_ci_fast_gate_static_checks.BaseBesideMerge
    overlay_snap = _overlay_snapshot(repo)
    overlay_rels = overlay_snap[1] if overlay_snap is not None else None
    head_ctx = _head_cache_context(
        repo, args.head, guards, no_prism_cache=args.no_prism_cache, overlay_snapshot=overlay_snap,
    )
    head_hits: dict[str, tuple[int, str, float]] = {}
    if head_ctx is not None:
        with _PrismUnixSession(head_ctx["sock"], timeout=_PRISM_IO_TIMEOUT_S) as head_session:
            head_present = _prismd_ac_has(
                head_ctx["sock"], HEAD_CACHE_PRISM_SCOPE, list(head_ctx["keys"].values()), session=head_session
            )
            repo_str = str(repo)
            for name, digest in head_ctx["keys"].items():
                if head_present is not None and digest not in head_present:
                    continue
                cached_res = _head_ac_get(head_ctx["sock"], digest, name, repo_str, session=head_session)
                if cached_res is not None:
                    head_hits[name] = cached_res

    all_head_green_cached = (
        len(head_hits) == len(guards)
        and all(rc == 0 for rc, _, _ in head_hits.values())
    )
    if all_head_green_cached:
        results = {name: head_hits[name] for name, _, _ in guards}
        base_results: dict[str, tuple[int, str, float]] = {}
        base_root = ""
        head_root = ""
        reds: list[str] = []
    else:
        cache_ctx = _base_cache_context(
            repo, args.base, no_prism_cache=args.no_prism_cache, overlay_snapshot=overlay_snap,
        )
        guard_keys = (
            {name: _guard_cache_key(cache_ctx, name, cmd, prefs) for name, cmd, prefs in guards}
            if cache_ctx is not None else {}
        )
        tree_guard_keys = (
            _build_guard_tree_cache_keys(repo, cache_ctx, guards)
            if cache_ctx is not None else {}
        )
        base_prism_present: set[str] | None = None
        if cache_ctx is not None and cache_ctx["sock"]:
            probe_keys = [cache_ctx["seen_key"], *guard_keys.values(), *tree_guard_keys.values()]
            base_prism_present = _prismd_ac_has(cache_ctx["sock"], BASE_CACHE_PRISM_SCOPE, probe_keys)
        base_seen = (
            _cache_get(
                cache_ctx["seen_key"],
                cache_ctx["sock"] if (base_prism_present is None or cache_ctx["seen_key"] in base_prism_present) else None,
                cache_ctx["disk"],
            ) is not None
            if cache_ctx is not None else False
        )
        with tempfile.TemporaryDirectory(prefix="static-checks-base-", dir=_base_temp_parent(repo)) as tmp:
            try:
                with concurrent.futures.ThreadPoolExecutor(max_workers=2 * len(guards) + 1) as pool:
                    base_root = tmp
                    merge_base = copy_base(repo, args.base, args.head)
                    merge_futs = {
                        name: pool.submit(run, on_merge(cmd, merge_base), repo)
                        for name, cmd, _ in guards
                        if name not in head_hits
                    }
                    cached_base: dict[str, tuple[int, str, float]] = {}

                    def _store_base(name: str, res: tuple[int, str, float]) -> None:
                        if cache_ctx is None or not _base_verdict_cacheable(res):
                            return
                        rc_b, out_b, _ = res
                        norm_out = out_b.replace(tmp.rstrip("/") + "/", BASE_CACHE_SENTINEL_ROOT + "/").replace(
                            tmp.rstrip("/"), BASE_CACHE_SENTINEL_ROOT
                        )
                        payload = {"rc": rc_b, "out": norm_out}
                        _cache_put(guard_keys[name], payload, cache_ctx["sock"], cache_ctx["disk"])
                        tkey = tree_guard_keys.get(name)
                        if tkey:
                            _cache_put(tkey, payload, cache_ctx["sock"], cache_ctx["disk"])

                    def _lookup_one(name: str) -> dict | None:
                        gk = guard_keys[name]
                        g_sock = cache_ctx["sock"] if (base_prism_present is None or gk in base_prism_present) else None
                        doc = _cache_get(gk, g_sock, cache_ctx["disk"])
                        if doc is None and name in tree_guard_keys:
                            tk = tree_guard_keys[name]
                            t_sock = cache_ctx["sock"] if (base_prism_present is None or tk in base_prism_present) else None
                            doc = _cache_get(tk, t_sock, cache_ctx["disk"])
                        return doc

                    def _lookup_cached_base(names: list[str]) -> None:
                        if cache_ctx is None or not names:
                            return
                        pending = [name for name in names if name not in cached_base]
                        if not pending:
                            return
                        if len(pending) == 1:
                            name = pending[0]
                            doc = _lookup_one(name)
                            if doc is not None and isinstance(doc.get("rc"), int) and isinstance(doc.get("out"), str):
                                cached_base[name] = (doc["rc"], doc["out"], 0.0)
                            return
                        futs = {name: pool.submit(_lookup_one, name) for name in pending}
                        for name, fut in futs.items():
                            doc = fut.result()
                            if doc is not None and isinstance(doc.get("rc"), int) and isinstance(doc.get("out"), str):
                                cached_base[name] = (doc["rc"], doc["out"], 0.0)

                    def _collect_merge_results() -> dict[str, tuple[int, str, float]]:
                        out_res: dict[str, tuple[int, str, float]] = {}
                        for name, _, _ in guards:
                            if name in head_hits:
                                out_res[name] = head_hits[name]
                            else:
                                out_res[name] = merge_futs[name].result()
                        return out_res

                    if not base_seen and tree_guard_keys:
                        _lookup_cached_base([name for name, _, _ in guards])
                        if len(cached_base) == len(guards):
                            base_seen = True

                    if base_seen:
                        # A prior run already evaluated this exact (base_sha, overlay): skip the speculative
                        # export and resolve any merge reds from the base cache first.
                        results = _collect_merge_results()
                        reds = [n for n, (rc, _, _) in results.items() if rc != 0]
                        _lookup_cached_base(reds)
                        missing_reds = [n for n in reds if n not in cached_base]
                        base_results = {n: cached_base[n] for n in reds if n in cached_base}
                        if missing_reds:
                            guard_by_name = {name: (cmd, prefs) for name, cmd, prefs in guards}
                            miss_pathspecs: set[str] | None = set()
                            for n in missing_reds:
                                clean_p = _guard_tree_prefixes(n, guard_by_name[n][1])
                                if clean_p is None:
                                    miss_pathspecs = None
                                    break
                                for pre in clean_p:
                                    miss_pathspecs.add(pre.rstrip("/") if pre.endswith("/") else (pre.rsplit("/", 1)[0] if "/" in pre else pre))
                            if miss_pathspecs is not None:
                                miss_pathspecs.update((*OVERLAY_ROOTS, "scripts"))
                            _EXPORT_TLS.overlay_rels = overlay_rels
                            _EXPORT_TLS.only_pathspecs = tuple(sorted(miss_pathspecs)) if miss_pathspecs is not None else None
                            try:
                                export(repo, args.base, Path(tmp))
                            finally:
                                _EXPORT_TLS.overlay_rels = None
                                _EXPORT_TLS.only_pathspecs = None
                            miss_futs = {n: pool.submit(run, guard_by_name[n][0], Path(tmp)) for n in missing_reds}
                            for n, fut in miss_futs.items():
                                res = fut.result()
                                base_results[n] = res
                                _store_base(n, res)
                        elif not reds:
                            base_root = ""
                        else:
                            base_root = BASE_CACHE_SENTINEL_ROOT
                    else:
                        # Cold base_sha: run export + base beside merge (BaseBesideMerge), but skip launching on_base
                        # for guards that already passed on merge while export() was running or already hit cache,
                        # and abort speculative export immediately if all merge guards pass (reds == []).
                        _lookup_cached_base([name for name, _, _ in guards])
                        abort_export = threading.Event()

                        def _run_speculative_export() -> None:
                            _EXPORT_TLS.abort_event = abort_export
                            _EXPORT_TLS.overlay_rels = overlay_rels
                            try:
                                export(repo, args.base, Path(tmp))
                            finally:
                                _EXPORT_TLS.abort_event = None
                                _EXPORT_TLS.overlay_rels = None

                        exported = pool.submit(_run_speculative_export)

                        def on_base(name: str, cmd: list[str]) -> tuple[int, str, float]:
                            if name in cached_base:
                                return cached_base[name]
                            if name in head_hits and head_hits[name][0] == 0:
                                return (0, "", 0.0)
                            exported.result()
                            if abort_export.is_set():
                                return (0, "", 0.0)
                            mf = merge_futs.get(name)
                            if mf is not None and mf.done():
                                try:
                                    if mf.result()[0] == 0:
                                        return (0, "", 0.0)
                                except Exception:
                                    pass
                            res = run(cmd, Path(tmp))
                            _store_base(name, res)
                            return res

                        base_futs = {name: pool.submit(on_base, name, cmd) for name, cmd, _ in guards}
                        results = _collect_merge_results()
                        reds = [n for n, (rc, _, _) in results.items() if rc != 0]
                        if not reds:
                            abort_export.set()
                            base_results = {}
                            for f in base_futs.values():
                                f.cancel()
                            base_root = ""
                        else:
                            base_results = {n: base_futs[n].result() for n in reds}
                            for n, f in base_futs.items():
                                if n not in base_results:
                                    f.cancel()
                            if all(n in cached_base for n in reds):
                                abort_export.set()
                                base_root = BASE_CACHE_SENTINEL_ROOT
                            else:
                                exported.result()
                        if cache_ctx is not None:
                            _cache_put(cache_ctx["seen_key"], {"seen": True}, cache_ctx["sock"], cache_ctx["disk"])

                    # Store newly computed HEAD guard verdicts when tree is still clean & HEAD unchanged.
                    if (
                        head_ctx is not None
                        and merge_futs
                        and _prism_git(repo, "rev-parse", "--verify", "HEAD^{commit}") == head_ctx["head_sha"]
                        and _head_repo_is_clean(repo)
                        and _overlay_digest(repo) == head_ctx["overlay"]
                    ):
                        repo_str = str(repo)
                        with _PrismUnixSession(head_ctx["sock"], timeout=_PRISM_IO_TIMEOUT_S) as head_put_session:
                            for name in merge_futs:
                                digest = head_ctx["keys"].get(name)
                                if digest and name in results:
                                    _head_ac_put(
                                        head_ctx["sock"], digest, name, results[name], repo_str, session=head_put_session
                                    )

                    # The merge's reds again on a full export of HEAD when the checkout is sparse: the base runs on a full tree, so
                    # the merge must too, or a guard that reads the whole tree judges two different trees (cmux#85114). Only the
                    # reds: a guard green on the sparse tree read nothing the sparse paths hold.
                    head_root = ""
                    if reds:
                        omitted_paths = skip_worktree_paths(repo)
                        pre_roots = (str(repo), str(base_root), BASE_CACHE_SENTINEL_ROOT)
                        need_full_head = _sparse_reds_needing_full_head(
                            reds, results, base_results, pre_roots, changed, omitted_paths
                        )
                        if need_full_head:
                            head_tmp = tempfile.mkdtemp(prefix="static-checks-head-", dir=_base_temp_parent(repo))
                            head_root = head_tmp
                            try:
                                export(repo, args.head, Path(head_tmp))
                                print(f"static checks: the checkout is sparse; {len(need_full_head)} red guard(s) run again on a full export "
                                      f"of {args.head}")
                                again = {n: pool.submit(run, on_merge(cmd, merge_base), Path(head_tmp))
                                         for n, cmd, _ in guards if n in need_full_head}
                                results.update({n: f.result() for n, f in again.items()})
                            except (OSError, subprocess.CalledProcessError) as error:
                                print(f"static checks: the checkout is sparse and {args.head} did not export ({error}); the sparse "
                                      "results stand")
                            finally:
                                _fast_rmtree(Path(head_tmp))
                                shutil.rmtree(head_tmp, ignore_errors=True)
            finally:
                _fast_rmtree(Path(tmp))
    roots = (str(repo), str(base_root), BASE_CACHE_SENTINEL_ROOT, head_root)
    new = judge(results, base_results, roots)
    lines = ["| check | merge | base | seconds |", "|---|---|---|---|"]
    for name, (rc, out, secs) in results.items():
        base = base_results.get(name)
        verdict = "pass" if rc == 0 else "no verdict" if cannot_judge((rc, out, secs)) else "fail"
        bv = "" if base is None else ("pass" if base[0] == 0 else "fail (base debt)")
        lines.append(f"| {name} | {verdict} | {bv} | {secs:.0f} |")
        if rc != 0:
            kind = "error" if name in new else "warning"
            base = base_results.get(name)
            added = added_findings(out, base[1], roots) if base and base[0] != 0 else []
            what = ("the guard cannot judge this tree, so it is no verdict on this pull request"
                    if cannot_judge((rc, out, secs))
                    else "this pull request turns it red" if name in new and not added
                    else f"this pull request adds {len(added)} finding(s) to a guard the base has red" if added
                    else "the base is red too with every finding here, so it is base debt")
            print(f"::group::{name}: {what}")
            for line in added[:50]:
                print(f"::error title={name}: added by this pull request::{line}")
            print(out.rstrip()[-20000:])
            print("::endgroup::")
            print(f"::{kind} title={name}::{what} (the checks job's step of the same name)")
    if head_hits:
        print(f"static checks: {len(head_hits)}/{len(guards)} merge guard(s) cached (prismd)")
    print("\n".join(lines))
    if args.summary:
        with open(args.summary, "a") as fh:
            fh.write("### cmux-next checks on the merge\n\n" + "\n".join(lines) + "\n")
    cacheable = results.keys() & CONCURRENCY_GUARDS.keys()
    if args.concurrency_receipt and not new and cacheable and all(
        concurrency_completed(name, results[name])
        and (name not in base_results or concurrency_completed(name, base_results[name]))
        for name in cacheable
    ):
        with args.concurrency_receipt.open("a") as fh:
            fh.write("concurrency_pass=true\n")
    if new:
        return 1
    blind = [name for name, result in results.items() if cannot_judge(result)]
    if blind:
        print(f"static checks: no verdict: {', '.join(blind)} could not judge this checkout; exit {NO_VERDICT} so the "
              "step runs again on a whole tree")
        return NO_VERDICT
    return 0


if __name__ == "__main__":
    sys.exit(main())
