#!/usr/bin/env python3
"""Look at a cmux NEXT change in a running app first, with no build; test it after.

    hot-verify.py plan --source dir:PATH|pr:N|sha:SHA [--repo CMUX_CLONE] [--app APP | --base COMMIT] [--json]
    hot-verify.py look --source dir:PATH|pr:N|sha:SHA --app APP --out DIR [--repo CMUX_CLONE] [--side NAME]
                       [--kit DIR] [--state STEPS.json] [--no-video] [--watch] [--pr N --record [--no-post]]
                       [--head-app APP | --prebuilt-fleet-app APP] [--readback]
    hot-verify.py run --source dir:PATH|pr:N|sha:SHA --app APP --side NAME [--repo CMUX_CLONE] [--label TEXT]
    hot-verify.py inspect --side NAME
    hot-verify.py extract --side NAME [--out FILE.patch]
    hot-verify.py stop --side NAME [--remove]

Leo, 2026-11-15: "Just screenshot it, take a video, touch it, interact with it, click around with it, and then
push it through the various testing instead of the other way around." And: "I mean, the point is sometimes like
maybe the code doesn't even need to be compiled, right?"

`plan` says whether a change needs an app build, and if not, which live layers carry it. The change is HEAD of
the source (a checkout's working tree, a pull request's head fetched with git, or a commit) against the app it
would go into: APP's CMUXCommit, else --base, else (no app, or --app /nonexistent/hot-verify-no-app) the
source's merge base with origin/feat-cmux-next. The paths are sorted by hot-apply.py's own rules
(hot-apply.py _plan, which reads live_apply.py) on the change's own commits, from where it forked off the
app's commit:

  web    webviews/ changed and the change's web ABI (webviews/src/web-abi.json) is the app's
  rust   the cmux-tui tree build changes and none of it is Rust the app links (its FFI crates). A change
         that forked before the app's commit needs the app's cmux-tui tree to be the fork's: else the app
         has Rust the change lacks, and it needs a rebase or a build

Swift, resources, manifests, the web ABI file, and Rust the app links need a build (`needs_build: true`, with
`build` naming why and which paths). Docs, CI, tests and scripts have no layer: `layers: none`, no build.
The text form prints `layers: web,rust|none`, `needs_build: true|false`, `build: WHY: paths` and `note:` lines;
--json prints {layers, needs_build, build, notes, head, base, fork, marker_sha, source}. Exit 0 on a plan, 2 on
a usage or git error. A plan never runs the change's own code: only these scripts and git.

`look` plans, then puts the change into a copy of APP running beside everything else (side-instance.sh NAME,
default hot-verify, under $CMUX_SIDE_ROOT), and writes into --out:

  before/light.png, before/dark.png   the copy's main window before the change, on the screen the change shows: with
                                      no flow and no --state, the `cmux ui goto` route its paths pick (ui_routes.py)
                                      is opened first (receipt.route; ui_shot_check.py fails a look left on Chief Home)
  after/light.png, after/dark.png     the same window with the change in
  steps/NAME.png                      the click-through after the change: --state (cmuxterm-hq
                                      build-fleet/pr_capture/nightly_steps.py's steps file), else a default
                                      walk (Home, a New Tab, Settings)
  video.mp4                           the copy's window from the change going in to the last step, unless
                                      --no-video: with --kit, CuaDriver's recording of the display (its
                                      Screen Recording grant) cut to the window (ffmpeg, else AVFoundation);
                                      else media/record-window.swift
  flow/before.mp4, flow/after.mp4     with --kit and no --state, when the change touches a look-flows/*.json flow's
  flow/before.gif, flow/after.gif     paths (look_flow.py): the flow's steps on NIGHTLY's copy and on the copy with the
  flow/before-NAME.png, after-NAME.png  change in, each as window-cut video, a GIF and its shots; receipt.flow says
                                      which flow, which paths matched, and what failed (receipt.errors too)
  steps.json, receipt.json
  proof-record.md                     with --pr N --record: the proof record posted on the PR (every after and
                                      step shot with its sha256 and its pixel diff against the before shot of
                                      NIGHTLY), which the `cmux/ui-proof` status reads (scripts/ci/ui_proof_verdict.py)

The web layer comes from the bundles CI published for the head (a pull request's own layer,
files.cmux.com/cmux-next-web/pr/N for a pr:N source or `look --pr N`, whose latest.json must name the head, else
the head's web source key) installed as the copy's web overlay, else
from the head's webviews served live by a dev server (web-overlay.sh server --local), so later edits of a
dir: source hot-reload. The rust layer is hot-apply.py apply --branch --parts rust on the copy: the cmux CI
published for the head's cmux-tui tree, else (a dir: source with cmux-tui and cargo here) a local cargo
build. When the head's daemon would differ from the app's Rust in commits that are not the change's (it branched
before the app's commit, or the app lags its fork with FFI changes between), the plan applies the change's own
commits onto the app's commit (git merge-tree, daemon_from) and the look swaps in that commit's daemon: its
published build, else --rust-binary; a change that does not apply cleanly still needs a build. Light and dark are the copy's own terminal theme (settings.set appearance.theme), never the Mac's
appearance. With --kit (cmuxterm-hq build-fleet/pr_capture) its window shot and its steps runner are used;
without it the engine shoots with screencapture and runs the steps a release socket serves (action, rpc,
cmux, wait, shot, waitFor), naming the others as needing the kit.

receipt.json: {schema 1, marker, plan, app {commit, version}, steps, errors, phases {name: seconds},
edit_to_visible_s (the change handed to the copy until its first after shot), push_to_first_shot_s (the head
commit's time until that shot)}. The marker is the line cmuxterm-hq's hot-verify comment and NOW metric read:

    <!-- cmux-hot-verify sha=<40-hex head> app=<CMUXCommit> layers=<web,rust> source=<worktree|pr> -->

--head-app APP is the head's Swift already swapped into a copy of --app (scripts/measure/ui-proof-look.sh, a fleet
Mac: swap-binary.sh): a plan whose build is only Swift, manifests, resources and strings shows that copy after, with
its web and rust layers put in as onto NIGHTLY's, instead of a fleet app build. --no-post writes proof-record.md and
posts nothing.

Exit 0 looked (or nothing in the app changes), 1 the look failed, 2 usage, 3 the change needs a build (no look).
The copy is stopped at the end; --watch leaves it and its dev server running (edits to a dir: source then show
live) until `hot-verify.py stop --side NAME`, which stops the copy and everything the look started.

`run` is `cmux app try .`: the same plan and the same side copy, cloned from APP (the golden copy), with the
change's web and Rust put in and left running, and no screenshots, video or steps. A later run reuses the kept copy
when it came from the same APP and no layer of the last run would stay (reusable_copy); else it clones afresh. Its
last stdout line is JSON {side, from, copy, copy_reused, socket, pid, plan, applied, errors, edit_to_live_s,
run_to_socket_s, run_to_apply_complete_s, phases}; exit 0 running, 1 failed (the copy stopped), 3 needs a build
(no copy made). The two run_to times start on entry to run (after any CLI-side revision resolution): the first
ends at the child's validated control socket, the second when its planned layer application finishes. Unreached
milestones are null. Neither measures first visible paint or input readiness; a background dev-server start can
still be pending. edit_to_live_s keeps its earlier, narrower timing. `extract --side NAME`
keeps the code a run swapped in: the branch cmux-try/NAME at the commit it ran and a patch of the change (JSON
{branch, patch, files, ...}).
`stop --remove` also deletes the copy.
"""
from __future__ import annotations

import ast
import base64
import argparse
import concurrent.futures
import contextlib
import fcntl
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import urllib.error
import urllib.request
from pathlib import Path
from xml.etree import ElementTree

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from state_wait import StateWaitTimeout, wait_stable, wait_until  # noqa: E402
import look_flow  # noqa: E402
import look_page_log  # noqa: E402
import ui_routes  # noqa: E402
import control_settings  # noqa: E402
import hot_verify_baseline_cache as baseline_cache  # noqa: E402
from bench_launch import control_socket_for_pid  # noqa: E402
ROOT = HERE.parents[1]
BASE_BRANCH = "feat-cmux-next"
NO_APP = "/nonexistent/hot-verify-no-app"
SHA = re.compile(r"[0-9a-f]{40}")
SHORT_SHA = re.compile(r"[0-9a-f]{7,40}")
MARKER = re.compile(r"<!-- cmux-hot-verify sha=([0-9a-f]{40}) app=(\S+) layers=([a-z,]+) source=(worktree|pr) -->")
LAYERS = ("web", "rust", "customize")
WEB_ABI = "webviews/src/web-abi.json"
ROUTE = "scripts/ci/cmux_next_route.py"
WEB_BASE = os.environ.get("CMUX_WEB_BUNDLES_BASE") or "https://files.cmux.com/cmux-next-web"
EXIT_LOOKED, EXIT_FAILED, EXIT_USAGE, EXIT_NEEDS_BUILD = 0, 1, 2, 3
# The golden copy `run --pick` takes when the installed NIGHTLY needs a build for the tree: the NIGHTLY feed's builds,
# the tip feed's signed DEV builds of recent feat-cmux-next commits, and the nearest finished fleet app build.
NIGHTLY_FEED = (os.environ.get("CMUX_HOT_VERIFY_NIGHTLY_FEED")
                or "https://files-next.cmux.com/nightly-next/appcast-arm64.xml")
TIP_FEED = os.environ.get("CMUX_HOT_VERIFY_TIP_FEED") or "https://files.cmux.com/nightly-next/tip/appcast-arm64.xml"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
CMUX_XML = "https://cmux.com/xml-namespaces/cmux"
# Each kind's app identity, in the order a tie prefers them: a nightly first (its copy is a nightly).
IDENTITY = {"nightly": "nightly", "tip": "dev", "fleet": "dev"}
GOLDEN_FLEET_DEPTH = 8  # first-parent commits from the merge base asked for a fleet build
GOLDEN_KEEP = 3  # downloaded golden apps kept (250 MB to 1.1 GB each)
GOLDEN_SECONDS = 1800
GOLDEN_READY = "golden.json"
GOLDEN_FIELDS = ("kind", "commit", "label", "url", "job", "identity")
DEFAULT_SIDE = "hot-verify"
SIDE_LABEL = "cmux hot-verify"
STATE_FILE = "hot-verify.json"
# hot-apply.py _plan's `left` keys this engine reads, and the build reasons it names for the others.
LEFT_WEB = "web (not published for a branch)"
LEFT_HELPERS = "bundled helpers (cmux-mobile-host, ...)"
HELPERS_REASON = "Rust only bundled helpers use"
REASONS = {"swift-live": "Swift", "rebuild": "Swift, resources or manifests", "unrelated": "unrelated history"}
# The files the rules read from a checkout (cmux_next_route.py's FFI and scheme inputs, the tree key script),
# when this engine is an export of scripts/cmux-next or the clone has no working tree: a sparse worktree of
# the clone at origin/feat-cmux-next, the same commit the engine comes from.
RULES_SPARSE = ["/scripts/ci/", "/scripts/cmux-next/", "/cmux-tui/Cargo.toml", "/cmux-tui/**/Cargo.toml",
                "/cmux-tui/**/build.rs", "/cmux-tui/rust-toolchain.toml", "/cmux.xcodeproj/project.pbxproj"]
RULES_KEEP = 2
RULES_TREE_NAME = re.compile(r"[0-9a-f]{40}(?:-[0-9a-f]{16})?")
# A head's webviews checkout for a dev server: an explicit allowlist of root files and the paths
# webviews' install, generators, Vite dev server, gallery host, and seed_github_refs_wasm read,
# plus any extra inputs web-bundle-key.py --inputs discovers at the head.
# Previously ["/*", "!/cmux-next-ios/", "!/web/", "!/ghostty/", "!/ghostty-next/"] checked out
# ~81,873 blobs (Packages/, cmux-tui/, scripts/, tests/, docs/, backend/, ...), causing cold
# cold blobless clones to spend 11+ minutes fetching 72,877 missing blobs on a web look.
# gen-github-refs-wasm.mjs builds cmux-github-refs standalone (cmux#79487), and seed_github_refs_wasm
# builds it standalone for pre-#79487 commits, so only cmux-tui's manifest/toolchain, cmux-github-refs,
# and the protocol specs are needed (12 files instead of ~19,377).
WEB_SPARSE = [
    "/*",
    "!/*/",
    "/webviews/",
    "!/webviews/test/",
    "!/webviews/bench/",
    "!/webviews/shots/",
    "!/webviews/src/**/*.test.*",
    "!/webviews/src/**/*.spec.*",
    "!/webviews/src/**/*.bench.*",
    "/schemas/",
    "/config/",
    "/clients/",
    "/Resources/markdown-viewer/",
    "/Resources/cmux-themes/",
    "/Resources/ghostty/themes/",
    "/Resources/theme-files/",
    "/examples/",
    "/release-notes/next/highlights/",
    "/first-party-apps/*/preview/",
    "/design/icons/",
    "/scripts/lib/",
    "/scripts/build-webviews-app.sh",
    "/scripts/check-webviews-bun-version.sh",
    "/scripts/webviews_bun_version.py",
    "/scripts/cmux-next/build-agent-pane-web.sh",
    "/scripts/cmux-next/build-agent-activity-web.sh",
    "/scripts/cmux-next/build-pages-web.sh",
    "/scripts/cmux-next/build-optchat-inspector-web.sh",
    "/scripts/cmux-next/build-web-bundles.sh",
    "/scripts/cmux-next/web-bundle-key.py",
    "/cmux-tui/Cargo.toml",
    "/cmux-tui/rust-toolchain.toml",
    "/cmux-tui/crates/cmux-github-refs/",
    "/cmux-tui/crates/acpmux/spec/",
    "/cmux-tui/crates/cmux-pane-protocol/spec/",
    "/Packages/macOS/CmuxNext/Sources/CmuxNextDesign/",
    "/Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift",
    "/Packages/macOS/CmuxNext/Sources/**/*.xcstrings",
    "/Packages/macOS/CmuxNext/Sources/**/*.xcstrings.d/",
    "/Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/",
    "/web/data/model-catalog/",
    "/web/services/upstreamError.ts",
]
# Bounds, in seconds.
GIT_SECONDS = 600
LAUNCH_SECONDS = 120
# side-instance.sh launch first waits for room in the Mac's memory budget for agents' apps (mac-budget admit,
# SIDE_INSTANCE_BUDGET_WAIT_S, default 1800) and only then opens the copy, so its bound is that wait plus
# LAUNCH_SECONDS. A bound under the wait killed the launcher mid-wait: a bare TimeoutExpired, no copy, and none of
# the launcher's own "the memory budget stayed full" message naming who holds it (Air Blue, 2026-11-23).
WINDOW_SECONDS = 60
STEP_SECONDS = 45
APPLY_SECONDS = 900
# How long a Swift look waits for its fleet app build (build_swift_app), from the submit to the build's end: the
# Linux pool's cmux builds as the controller measured them over the last 24 h (GET /v1/linux-pool, metrics_24h
# queue_p90 + run_p90), times APP_BUILD_MARGIN for the builds past p90, between APP_BUILD_FLOOR and APP_BUILD_CAP.
# It was APPLY_SECONDS, shorter than the build itself: the pool's cmux builds of 2026-11-27 from 12Z ran 2017 s at
# p50, 2672 s at p90 and 3331 s at most, after a 593 s p90 queue, so a Swift look stopped waiting with its build
# still running and no look (cmux#44800, #62151). When the controller gives no reading: APP_BUILD_UNREAD, that
# day's queue_p90 + run_p90 (3265 s) with the margin. The fleet look's own run bound (cmuxterm-hq
# build-fleet/pr_capture/hot_verify_run.py APP_RUN_SECONDS, inside the controller's 120 min look-step bound) leaves
# room for APP_BUILD_CAP after a daemon build.
APP_BUILD_MARGIN = 1.25
APP_BUILD_FLOOR, APP_BUILD_CAP = APPLY_SECONDS, 4500
APP_BUILD_UNREAD = 4080
DEFAULT_CONTROLLER = "http://100.89.225.106:18765"
FLEET_CLIENT_CONFIG = Path.home() / ".local/share/cmux-fleet-client/client.json"
# The most a look waits for the copy's window to repaint (the release socket says nothing about paint, so the
# window's own pixels are read: Repaint): after launch, a theme change, and an overlay reload.
REPAINT_LAUNCH = 20.0
REPAINT_THEME = 10.0
REPAINT_WEB = 20.0
REPAINT_FLOW_WEB = 3.0
REPAINT_DEV_SERVER = 30.0
MAX_STEPS = 60
ENGINES = ("webkit", "chromium")
DEFAULT_ENGINE = "webkit"
MAX_WAIT = 30.0
STEP_KINDS = ("action", "rpc", "cmux", "wait", "shot", "waitFor", "chat", "move", "hover", "type", "key",
              "recording")
SHOT_NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,47}")
THEMES = {"light": "Apple System Colors Light", "dark": "Apple System Colors"}
DEFAULT_WALK = [
    {"action": "newTab.default", "name": "New Tab"},
    {"wait": 2},
    {"shot": "new-tab"},
    {"action": "openSettings", "name": "Settings"},
    {"wait": 2},
    {"shot": "settings"},
]


class Usage(Exception):
    """A source, app or argument this engine cannot take (exit 2)."""


class LookError(RuntimeError):
    """A look that could not go on: the message says why."""


def log(message: str) -> None:
    print(f"hot-verify: {message}", file=sys.stderr, flush=True)


# A line where a tool says why it failed: cargo's and git's `error:`/`fatal:`, rustc's `error[E0425]:`, and a
# compiler's `path:line:col: error: ...` (Zig, Swift, clang).
# Also a script's thrown error (`TypeError: ...`, Node's `ENOENT: no such file or directory, scandir ...`): bun's
# "error: postinstall script ... exited with 1" alone hid that a sparse checkout lacked release-notes/ (2026-11-22).
ERROR_LINE = re.compile(r"(?:error(?:\[\w+\])?|fatal):\s|:\d+:\d+: error: |(?:^|\s)(?:[A-Z]\w*Error|E[A-Z]{2,}):\s")


def why_failed(output: str, most: int = 300) -> str:
    """Why a tool failed, in at most MOST characters: its error lines, the last ones that fit, else the end of its
    output. A failed cargo build ends with the build script's panic and "waiting for other jobs to finish",
    so its last 300 characters hid the cause: `cmux app try .` on cmux17 (2026-11-19) said only "zig build of
    libghostty-vt failed with exit status: 2", while the line before said "Your Zig version v0.16.0 does not meet
    the required build version of v0.17.0"."""
    text = (output or "").strip()
    lines = [line.strip() for line in text.splitlines()]
    # A panic's message is the line after `thread 'main' panicked at FILE:LINE:COL:` (a build script's own why).
    said = [line for i, line in enumerate(lines)
            if ERROR_LINE.search(line) or (i and line and "panicked at" in lines[i - 1])]
    kept, size = [], 0
    for line in reversed(said):
        if line in kept:
            continue
        if kept and size + len(line) + 3 > most:
            break
        kept.append(line)
        size += len(line) + 3
    return " | ".join(reversed(kept))[:most] if kept else text[-most:]


def hot_apply_why(done: subprocess.CompletedProcess, most: int = 400) -> str:
    """Why a hot-apply.py run failed: the `error` of the receipt it prints as stdout's last line (with any part
    its rollback could not put back), else why_failed of its output. hot-apply prints only its phase timings on
    stderr, so `why_failed(stderr or stdout)` kept just "hot-apply: apply 39.8 s: fetch 32.2, ..." and hid the
    reason: cmux#77484's two looks (2026-12-09) failed on the rust part with nothing else said."""
    receipt: dict = {}
    with contextlib.suppress(ValueError, IndexError):
        receipt = json.loads((done.stdout or "").strip().splitlines()[-1])
    said = str(receipt.get("error") or "").strip() if isinstance(receipt, dict) else ""
    if said:
        stuck = [part for part, step in (receipt.get("rollback") or {}).items()
                 if isinstance(step, dict) and not step.get("ok")]
        if stuck:
            said += f" (rollback left {', '.join(stuck)} not put back)"
        return said[:most]
    return why_failed(done.stderr or done.stdout, most) or f"exited {done.returncode} and printed nothing"


def why_exited(done: subprocess.CompletedProcess, most: int = 300) -> str:
    """Why a step failed, never empty: its own words (why_failed of stderr, else stdout), else its exit status and
    that it printed nothing (an empty "web-overlay.sh server --local:" said nothing at all, 2026-11-22)."""
    said = why_failed(done.stderr or done.stdout, most)
    return said or f"exited {done.returncode} and printed nothing"


def command_summarize_error(args) -> int:
    """Print the bounded actionable lines from a saved tool error log."""
    path = Path(args.path)
    try:
        output = path.read_text(errors="replace")
    except OSError as error:
        raise Usage(f"cannot read {path}: {error}") from error
    print(why_failed(output, args.max_chars))
    return EXIT_LOOKED


# A git call that the network cut short says one of these. A partial clone's checkout fetches its blobs then, so
# one dropped transfer failed the whole look. cmux#72362's ui-proof at d1a7d874 (2026-12-02 12:41Z) ended with
# 0 screens: "git checkout -q d1a7d874...: error: RPC failed; curl 18 Transferred a partial file | fatal: early EOF".
TRANSIENT_GIT = re.compile(r"RPC failed|curl \d+|early EOF|unexpected disconnect|the remote end hung up|"
                           r"Connection (?:reset|timed out|refused)|Could not resolve host|SSL_read|"
                           r"index-pack failed|could not fetch .* from promisor remote", re.IGNORECASE)
# How many times a git call the network cut short runs in all, and the wait before each retry (seconds, doubled).
GIT_TRIES = 3
GIT_RETRY_WAIT = 2.0


def git(repo: Path, *args: str, check: bool = True, env: dict | None = None, timeout: float = GIT_SECONDS) -> str:
    """git ARGS in REPO, its stdout stripped. A run the network cut short (TRANSIENT_GIT) runs again, GIT_TRIES in
    all; any other failure is final at once."""
    for attempt in range(GIT_TRIES):
        done = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, errors="replace",
                              env={**os.environ, "GIT_TERMINAL_PROMPT": "0", **(env or {})}, timeout=timeout)
        if done.returncode == 0 or attempt == GIT_TRIES - 1 or not TRANSIENT_GIT.search(done.stderr or ""):
            break
        log(f"git {' '.join(args[:2])}: the network cut it short ({why_failed(done.stderr, 120)}); "
            f"try {attempt + 2} of {GIT_TRIES}")
        time.sleep(GIT_RETRY_WAIT * (2 ** attempt))
    if check and done.returncode != 0:
        raise Usage(f"git {' '.join(args[:3])}: {why_failed(done.stderr, 300)}")
    return done.stdout.strip() if done.returncode == 0 else ""


PUBLIC_URL = os.environ.get("CMUX_MEASURE_FETCH_URL") or "https://github.com/manaflow-ai/cmux.git"


def upstream(repo: Path) -> str:
    """The remote a fetch of the upstream repository goes to: origin, else the public repository. A fleet step's
    source is a shallow clone of a bundle with no origin, so `git fetch origin` there dies ("'origin' does not
    appear to be a git repository", step 1ffb1b8f, 2026-11-29); measure/fetch-commit.sh falls back the same way."""
    return "origin" if git(repo, "remote", "get-url", "origin", check=False) else PUBLIC_URL


# One remote's fetch ends when it moves no byte for this long, so the next remote gets its turn (fetch-commit.sh's
# CMUX_MEASURE_FETCH_STALL_S), and an attempt never runs past FETCH_SECONDS.
FETCH_STALL_S = os.environ.get("CMUX_MEASURE_FETCH_STALL_S") or "60"
FETCH_SECONDS = 300


def fetch_remotes(repo: Path) -> list[str]:
    """Where a fetch of the upstream repository goes, in order: origin when REPO has one, else the fleet's git cache
    when the worker names it (CMUX_CI_GIT_PROXY, as measure/fetch-commit.sh and ui-proof-look.sh read it), then the
    public repository as the bounded fallback. 2026-12-02: the NIGHTLY read-back on cmux-austin-mini-0 (step
    36a14415) fetched afaeee23 straight from GitHub, which stalled 600 s, and the look ended with 0 shots while the
    same run's step source came through the cache."""
    if git(repo, "remote", "get-url", "origin", check=False):
        return ["origin"]
    proxy = os.environ.get("CMUX_CI_GIT_PROXY", "").rstrip("/")
    return ([f"{proxy}/manaflow-ai/cmux.git"] if proxy else []) + [PUBLIC_URL]


# A person's own Mac, as the host registry names it (a PERSON_MAC_ROLES role in `roles` or `role_holders`; any of
# its names, hostnames or aliases), never a list of host names here. A `--source pr:N` fetch of refs/pull/N/head into
# a person's checkout ran for minutes at GBs of RSS on an already loaded laptop. There the fetch still runs (a
# warning, never a refusal) but light: one pack thread, negotiation from feat-cmux-next's tip alone, no
# auto-maintenance, no FETCH_HEAD, no submodules; `cmux-ci hot-verify N` plans it on a CI Mac instead.
# CMUX_PERSON_MAC_ROLES (comma-separated) replaces the roles.
PERSON_MAC_ROLES = tuple(r.strip() for r in (os.environ.get("CMUX_PERSON_MAC_ROLES") or "leo-mac,attended,leo-apps")
                         .split(",") if r.strip())
_PERSON_MAC: dict = {}


def fleet_registry_paths() -> list[Path]:
    """The host registry copies this host may have, first readable wins: $FLEET_REGISTRY, then ssh's copy."""
    return [Path(p) for p in (os.environ.get("FLEET_REGISTRY"),
                              Path.home() / ".ssh/config.d/fleet-registry.json") if p]


def person_mac(host: str | None = None) -> str | None:
    """Why HOST (default this one) is a person's own Mac (PERSON_MAC_ROLES in the first readable registry), else
    None, also when no registry reads. Read once per process."""
    short = (host or socket.gethostname()).split(".")[0].lower()
    if "macs" not in _PERSON_MAC:
        macs: dict[str, str] = {}
        for path in fleet_registry_paths():
            try:
                reg = json.loads(path.read_text())
            except (OSError, ValueError):
                continue
            machines = reg.get("machines") if isinstance(reg, dict) else None
            if not isinstance(machines, dict):
                continue
            roles = {name: set(entry.get("roles") or []) for name, entry in machines.items() if isinstance(entry, dict)}
            for role, holders in (reg.get("role_holders") or {}).items():
                for name in holders or []:
                    roles.setdefault(name, set()).add(role)
            for name, held in roles.items():
                hit = sorted(held & set(PERSON_MAC_ROLES))
                if hit:
                    entry = machines.get(name) if isinstance(machines.get(name), dict) else {}
                    for alias in [name, *(entry.get("hostnames") or []), *(entry.get("aliases") or [])]:
                        macs[str(alias).split(".")[0].lower()] = f"{name}, registry role {'/'.join(hit)}"
            break
        _PERSON_MAC["macs"] = macs
    return _PERSON_MAC["macs"].get(short)


def light_fetch(repo: Path) -> tuple[list[str], list[str]]:
    """(git options, fetch options) for a fetch into REPO: on a person's Mac (person_mac) the light ones, with one
    warning line the first time; elsewhere none."""
    why = person_mac()
    if not why:
        return [], []
    if not _PERSON_MAC.get("warned"):
        _PERSON_MAC["warned"] = True
        log(f"warning: this is a person's Mac ({why}): fetching into {repo} light (one pack thread, negotiation "
            f"from {BASE_BRANCH} alone); `cmux-ci hot-verify N` plans on a CI Mac and fetches nothing here")
    tip = f"refs/remotes/origin/{BASE_BRANCH}"
    has_tip = bool(git(repo, "rev-parse", "--verify", "-q", tip, check=False))
    return (["-c", "pack.threads=1", "-c", "index.threads=1", "-c", "fetch.writeCommitGraph=false"],
            ["--no-auto-maintenance", "--no-write-fetch-head", "--recurse-submodules=no",
             *([f"--negotiation-tip={tip}"] if has_tip else [])])


def fetch_upstream(repo: Path, *refspecs: str, check: bool = True, one_commit: bool = False) -> None:
    """`git fetch -q --no-tags REMOTE REFSPECS` from each of fetch_remotes until one answers; each attempt is bounded
    (FETCH_STALL_S with no byte moved, FETCH_SECONDS in all). When every remote failed: Usage naming each one's
    error, or nothing when not CHECK.

    ONE_COMMIT (a look at one commit, `--source sha:`) in a shallow clone fetches that commit alone (--depth=1):
    2026-12-02 a NIGHTLY look on cmux26 fetched def23940 into a step's shallow source with no depth, git negotiated
    the history behind it, and the fetch ran out its 600 s with no shot. A look reads that commit's tree, not its
    history."""
    depth = ["--depth=1"] if one_commit and git(repo, "rev-parse", "--is-shallow-repository",
                                                check=False) == "true" else []
    errors = []
    light_git, light_opts = light_fetch(repo)
    for remote in fetch_remotes(repo):
        try:
            git(repo, *light_git, "fetch", "-q", "--no-tags", *light_opts, *depth, remote, *refspecs,
                timeout=FETCH_SECONDS,
                env={"GIT_HTTP_LOW_SPEED_LIMIT": "1", "GIT_HTTP_LOW_SPEED_TIME": FETCH_STALL_S})
            return
        except (Usage, subprocess.TimeoutExpired) as error:
            errors.append(f"{remote}: {str(error)[-200:]}")
            log(f"fetch {' '.join(refspecs)[:60]} from {remote} failed ({len(errors)} remote(s) tried)")
    if check:
        raise Usage(f"git fetch {' '.join(refspecs)[:80]}: every remote failed: {' || '.join(errors)}")


def has_commit(repo: Path, sha: str) -> bool:
    return subprocess.run(["git", "-C", str(repo), "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True,
                          env={**os.environ, "GIT_NO_LAZY_FETCH": "1"}).returncode == 0


def cache_dir() -> Path:
    if os.environ.get("CMUX_HOT_VERIFY_CACHE"):
        return Path(os.environ["CMUX_HOT_VERIFY_CACHE"])
    if sys.platform == "darwin":
        return Path.home() / "Library/Caches/cmux-next/hot-verify"
    return Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "cmux-next/hot-verify"


# Flocks this process keeps until it ends: a rules tree's in-use lock (rules_root) and a side's web pool lock
# (web_checkout). Another process's recycle, prune or look leaves alone what one of them holds.
HELD = contextlib.ExitStack()
_HELD_PATHS: set[Path] = set()


def hold_lock(path: Path, shared: bool = False) -> bool:
    """PATH's flock, taken without waiting and kept until this process ends (HELD); False when another holds it."""
    if path in _HELD_PATHS:
        return True
    path.parent.mkdir(parents=True, exist_ok=True)
    held = open(path, "a")
    try:
        fcntl.flock(held, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
    except BlockingIOError:
        held.close()
        return False
    _HELD_PATHS.add(path)
    HELD.callback(held.close)
    HELD.callback(_HELD_PATHS.discard, path)
    return True


def lock_held(path: Path) -> bool:
    """Whether this process or another holds PATH's flock (hold_lock)."""
    if path in _HELD_PATHS:
        return True
    try:
        probe = open(path, "r")
    except FileNotFoundError:
        return False
    with probe:
        try:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        fcntl.flock(probe, fcntl.LOCK_UN)
    return False


_HOT = None


def hot():
    """hot-apply.py beside this file, loaded once: its plan rules, phases, app readers and keys."""
    global _HOT
    if _HOT is None:
        spec = importlib.util.spec_from_file_location("hot_apply", HERE / "hot-apply.py")
        module = importlib.util.module_from_spec(spec)
        sys.modules["hot_apply"] = module
        spec.loader.exec_module(module)
        _HOT = module
    return _HOT


# ---------------------------------------------------------------- the source


def base_tip(repo: Path) -> str:
    """origin/feat-cmux-next in REPO, fetched when the clone has none."""
    ref = f"refs/remotes/origin/{BASE_BRANCH}"
    tip = git(repo, "rev-parse", "--verify", "-q", f"{ref}^{{commit}}", check=False)
    if not SHA.fullmatch(tip):
        fetch_upstream(repo, f"+refs/heads/{BASE_BRANCH}:{ref}")
        tip = git(repo, "rev-parse", "--verify", f"{ref}^{{commit}}")
    return tip


def index_stamp(index: Path, head: str) -> str:
    """What the kept copy of INDEX was made from: the real index's identity and HEAD. Any change (a commit, a
    checkout, a stage, git rewriting its stat data) gives a new stamp, and the copy is made again."""
    if not index.is_file():
        return f"none {head}"
    st = index.stat()
    return f"{st.st_ino} {st.st_size} {st.st_mtime_ns} {head}"


@contextlib.contextmanager
def kept_index(index: Path, head: str):
    """A copy of INDEX to snapshot through, kept between runs (cache_dir()/index/<path hash>/index) while the real
    index and HEAD stay as they were, so it carries what the last snapshot learned: the files' refreshed stat data
    (nothing unchanged is hashed again), git's untracked cache, and a whole cache-tree (write-tree reuses every
    unchanged tree). A throwaway copy lost all three: `cmux app try` of an unchanged tree spent its plan phase
    re-hashing and rebuilding every tree (team-dev-build-swap's 18:50Z 2026-11-28 row: plan 4.0 s of a 7.6 s swap
    past its 5 s bound). Yields (path, fresh). A held lock (another snapshot of this checkout) falls back to a
    throwaway copy, as does CMUX_HOT_VERIFY_KEEP_INDEX=0 (the before arm of scripts/measure/app-try-plan.sh)."""
    slot = cache_dir() / "index" / hashlib.sha256(str(index).encode()).hexdigest()[:16]
    lock = None
    if os.environ.get("CMUX_HOT_VERIFY_KEEP_INDEX", "1") != "0":
        try:
            slot.mkdir(parents=True, exist_ok=True)
            lock = open(slot / "lock", "w")
        except OSError:
            lock = None
    if lock is not None:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            lock.close()
            lock = None
    if lock is None:
        with tempfile.TemporaryDirectory(prefix="hot-verify-index-") as scratch:
            yield Path(scratch) / "index", True
        return
    try:
        copy, stamp_file = slot / "index", slot / "stamp"
        stamp = index_stamp(index, head)
        try:
            kept = copy.is_file() and stamp_file.read_text() == stamp
        except OSError:
            kept = False
        if not kept:
            copy.unlink(missing_ok=True)
            stamp_file.unlink(missing_ok=True)
        try:
            yield copy, not kept
        except BaseException:
            copy.unlink(missing_ok=True)
            stamp_file.unlink(missing_ok=True)
            raise
        # The real index may have moved while this ran: its stamp now names a copy made from an older one.
        if index_stamp(index, head) == stamp:
            stamp_file.write_text(stamp)
        else:
            copy.unlink(missing_ok=True)
            stamp_file.unlink(missing_ok=True)
    finally:
        lock.close()


def drop_ignored_additions(top: Path, copy: Path, added: Path) -> None:
    """Takes out of the kept COPY each path an earlier snapshot added beyond HEAD (ADDED, NUL-separated) that TOP's
    ignore rules now ignore and the real index does not track: `add -A` never removes a tracked path for being
    ignored, so a fresh copy would lack it and the kept one would not. Only those paths are checked, not the
    tree (`ls-files -ci` over the whole index took 48 s on a lane VM's checkout)."""
    try:
        paths = [p for p in added.read_text().split("\0") if p]
    except OSError:
        paths = []
    if not paths:
        return
    done = subprocess.run(["git", "-C", str(top), "check-ignore", "--no-index", "-z", "--stdin"],
                          input="\0".join(paths) + "\0", capture_output=True, text=True, errors="replace")
    ignored = [p for p in done.stdout.split("\0") if p]
    if not ignored:
        return
    tracked = subprocess.run(["git", "--literal-pathspecs", "-C", str(top), "ls-files", "-z", "--", *ignored],
                             capture_output=True, text=True, errors="replace").stdout.split("\0")
    gone = [p for p in ignored if p not in tracked]
    if gone:
        git(top, "--literal-pathspecs", "rm", "-q", "--cached", "--ignore-unmatch", "--", *gone,
            env={"GIT_INDEX_FILE": str(copy)})


def add_changed(top: Path, env: dict) -> None:
    """`git add -A` into the index ENV names, through the paths `git status` finds changed. A bare `add -A` walks
    the whole working tree for untracked files every time: git's untracked cache serves only status's directory
    walk, never add's, so the kept index's cache went unread (team-dev-build-swap's 01:20Z 2026-11-29 row: a
    repeat try's plan 2.6 s of a 5.5 s swap; on a lane VM's 79k-file checkout add's walk visited 82,908 paths in
    11 s where status's, through the cache, visited 6,381 directories and opened none in 1.0 s). Status writes the
    cache into the kept copy; `add -A -- PATHS` stages the same changes, its walk only under those paths, and
    nothing changed skips it. CMUX_HOT_VERIFY_STATUS_ADD=0 is the bare `add -A` (the before arm of
    scripts/measure/app-try-plan.py)."""
    if os.environ.get("CMUX_HOT_VERIFY_STATUS_ADD", "1") == "0":
        git(top, "-c", "core.untrackedCache=true", "add", "-A", env=env)
        return
    def run(*args: str, stdin: str | None = None) -> str:
        done = subprocess.run(["git", "--literal-pathspecs", "-C", str(top), "-c", "core.untrackedCache=true", *args],
                              input=stdin, capture_output=True, text=True, errors="replace", timeout=GIT_SECONDS,
                              env={**os.environ, "GIT_TERMINAL_PROMPT": "0", **env})
        if done.returncode != 0:
            raise Usage(f"git {' '.join(args[:2])}: {why_failed(done.stderr, 300)}")
        return done.stdout  # not stripped: the first status entry may start with a space

    out = run("status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=normal", "--ignore-submodules=none")
    # Each entry is "XY PATH" (--no-renames: never a second path); an untracked directory is one "DIR/" entry. Y is
    # the working tree against the index: a blank Y is already staged in the copy (an earlier run's add), and a
    # staged deletion named again would match nothing and fail the add.
    paths = [entry[3:] for entry in out.split("\0") if len(entry) > 3 and entry[1] != " "]
    if paths:
        run("add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul", stdin="\0".join(paths) + "\0")


def lean() -> bool:
    """Whether plan spawns only the git it needs (cmux#66409's follow-up: a repeat `app try` of an unchanged tree at
    the app's commit ran 17 git processes in its plan, 11 of them repeats or answers known already, at 0.1-0.3 s a
    spawn on a loaded lane VM). CMUX_HOT_VERIFY_LEAN_PLAN=0 is the one-call-per-question plan (the before arm)."""
    return os.environ.get("CMUX_HOT_VERIFY_LEAN_PLAN", "1") != "0"


def snapshot(top: Path) -> str:
    """A commit of TOP's working tree (tracked changes and new files, not ignored ones) on its HEAD, through a
    copy of its index (kept_index), so a sparse checkout's absent files stay as they are. Nothing in TOP changes."""
    return snapshot_on_head(top)[0]


def snapshot_on_head(top: Path) -> tuple[str, str]:
    """snapshot's commit and TOP's HEAD, which it read (resolve_source asks whether the two differ)."""
    if lean():
        # One rev-parse for the three: it prints each answer on its own line, in the order asked.
        head, head_tree, index = git(top, "rev-parse", "HEAD", "HEAD^{tree}", "--path-format=absolute",
                                     "--git-path", "index").splitlines()
        index = Path(index)
    else:
        head = git(top, "rev-parse", "HEAD")
        index = Path(git(top, "rev-parse", "--path-format=absolute", "--git-path", "index"))
        head_tree = git(top, "rev-parse", "HEAD^{tree}")
    with kept_index(index, head) as (copy, fresh):
        env = {"GIT_INDEX_FILE": str(copy)}
        added = copy.with_name("added")
        if fresh:
            added.unlink(missing_ok=True)
            if index.is_file():
                shutil.copyfile(index, copy)
            else:
                git(top, "read-tree", "HEAD", env=env)
        else:
            drop_ignored_additions(top, copy, added)
        # `add -A` on a kept copy brings it to the working tree as on a fresh one: the copy differs from the real
        # index only by earlier `add -A`s of this same HEAD and index. Those cover every path but one case, a file
        # an earlier run added that a .gitignore now ignores, which drop_ignored_additions took out.
        add_changed(top, env)
        tree = git(top, "write-tree", env=env)
        new = git(top, "diff-tree", "-r", "-z", "--no-renames", "--name-only", "--diff-filter=A", head_tree, tree,
                  check=False) if tree != head_tree else ""
        if not fresh or new:
            added.write_text(new)
    if tree == head_tree:
        return head, head
    who = {"GIT_AUTHOR_NAME": "hot-verify", "GIT_AUTHOR_EMAIL": "hot-verify@localhost",
           "GIT_COMMITTER_NAME": "hot-verify", "GIT_COMMITTER_EMAIL": "hot-verify@localhost"}
    return git(top, "commit-tree", tree, "-p", head, "-m", "hot-verify: the working tree", env=who), head


def git_common_dir(repo: Path, *, check: bool = True) -> str:
    common = git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir", check=check)
    return os.path.realpath(common) if common else ""


def same_store(a: Path, b: Path) -> bool:
    return git_common_dir(a) == git_common_dir(b)


def resolve_source(repo: Path, spec: str) -> dict:
    """SPEC's head commit in REPO: {kind, head, marker_source, tree (a dir: source's checkout), notes}."""
    kind, _, value = spec.partition(":")
    notes: list[str] = []
    if kind == "pr":
        if not value.isdigit() or int(value) <= 0:
            raise Usage(f"--source pr:N takes a pull request number, not {value!r}")
        ref = f"refs/hot-verify/pr-{int(value)}"
        fetch_upstream(repo, f"+refs/pull/{int(value)}/head:{ref}")
        return {"kind": "pr", "pr": int(value), "head": git(repo, "rev-parse", f"{ref}^{{commit}}"),
                "marker_source": "pr", "tree": None, "notes": notes}
    if kind == "sha":
        if not SHORT_SHA.fullmatch(value):
            raise Usage(f"--source sha:SHA takes a commit id, not {value!r}")
        if not has_commit(repo, value):
            if not SHA.fullmatch(value):
                raise Usage(f"{value} is not in {repo}: give the full 40-hex commit so it can be fetched")
            fetch_upstream(repo, value, one_commit=True)
        return {"kind": "sha", "head": git(repo, "rev-parse", f"{value}^{{commit}}"), "marker_source": "pr",
                "tree": None, "notes": notes}
    if kind == "dir":
        top = Path(git(Path(value or "."), "rev-parse", "--show-toplevel"))
        head, top_head = snapshot_on_head(top)
        if head != (top_head if lean() else git(top, "rev-parse", "HEAD")):
            notes.append(f"the working tree has changes: looked at as commit {head[:12]} on HEAD")
        # The checkout planned is the clone itself (`app try dir:.`): one store, without asking git twice.
        if not (lean() and top.resolve() == repo.resolve()) and not same_store(top, repo):
            ref = "refs/hot-verify/worktree"
            git(top, "update-ref", ref, head)
            git(repo, "fetch", "-q", "--no-tags", str(top), f"+{ref}:{ref}")
        return {"kind": "dir", "head": head, "marker_source": "worktree", "tree": top, "notes": notes}
    raise Usage(f"--source takes dir:PATH, pr:N or sha:SHA, not {spec!r}")


# ---------------------------------------------------------------- the rules root


def needs_rules_root(repo: Path) -> bool:
    """The rules read scripts/ci from this engine's checkout and Cargo manifests from the clone's working tree:
    an exported engine (no scripts/ci) or a clone with no working tree has neither. A sparse checkout with the Cargo
    manifests but no Xcode project counts as neither too: the bundled helpers' inputs come from the project's build
    phases, and without it every cmux-tui path reads as a helper's (cmux_next_route.py _scheme_phase_rust_inputs), so
    every daemon change planned as a build (2026-11-18: 28-36% of sampled PR heads, 2-5% with the project)."""
    return not ((ROOT / ROUTE).is_file() and (repo / "cmux-tui/Cargo.toml").is_file()
                and (repo / "cmux.xcodeproj/project.pbxproj").is_file())


def rules_use(cache: Path, name: str) -> Path:
    """The in-use lock of rules tree NAME: a process reading it holds this shared (rules_root) until it ends, so no
    other caller moves or removes the tree under it. Beside the tree, not in it, so a move takes nothing along."""
    return cache / f".{name}.use"


def drop_rules_tree(cache: Path, old: Path) -> None:
    git(old, "worktree", "remove", "--force", str(old), check=False)
    shutil.rmtree(old, ignore_errors=True)
    rules_use(cache, old.name).unlink(missing_ok=True)


def recycle_rules_root(repo: Path, cache: Path, dest: Path, tip: str, store_key: str) -> bool:
    """Moves the oldest kept rules worktree no process reads (rules_use) to DEST and checks TIP out there, once
    RULES_KEEP of them exist: git rewrites only the files that differ between the two tips (tens), not the ~3.9k a
    fresh checkout writes, which fseventsd counts one by one (2026-12-01: this cache's trees were ~7k new paths in a
    32k-event minute). RULES_SPARSE is set again first, so a tree made under older patterns takes today's.
    False when there is nothing to reuse or git refused: the caller makes a fresh one."""
    trees = sorted((p for p in cache.iterdir() if RULES_TREE_NAME.fullmatch(p.name) and (p / ROUTE).is_file()),
                   key=lambda p: p.stat().st_mtime)
    free = [p for p in trees if p.name.endswith(f"-{store_key}") and not lock_held(rules_use(cache, p.name))]
    if len(trees) < RULES_KEEP or not free:
        return False
    try:
        git(repo, "worktree", "move", str(free[0]), str(dest))
        rules_use(cache, free[0].name).unlink(missing_ok=True)
        git(dest, "sparse-checkout", "set", "--no-cone", *RULES_SPARSE)
        git(dest, "checkout", "-q", "-f", "--detach", tip)
    except (Usage, RuntimeError, OSError, subprocess.SubprocessError):
        git(repo, "worktree", "remove", "--force", str(dest), check=False)
        shutil.rmtree(dest, ignore_errors=True)
        return False
    return (dest / ROUTE).is_file()


def rules_root(repo: Path) -> Path:
    """A sparse worktree of REPO at origin/feat-cmux-next, keyed by tip and Git common directory. Separate clones
    can have the same tip and different PR objects. The newest RULES_KEEP are kept, plus any with active readers."""
    tip = base_tip(repo)
    store = git_common_dir(repo)
    store_key = hashlib.sha256(os.fsencode(store)).hexdigest()[:16]
    cache = cache_dir() / "rules"
    cache.mkdir(parents=True, exist_ok=True)
    dest = cache / f"{tip}-{store_key}"
    with open(cache / ".lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        # A persistent runner can replace .git in place between jobs, leaving the old rules files behind.
        if not (dest / ROUTE).is_file() or git_common_dir(dest, check=False) != store:
            git(repo, "worktree", "remove", "--force", str(dest), check=False)
            shutil.rmtree(dest, ignore_errors=True)
            if not recycle_rules_root(repo, cache, dest, tip, store_key):
                git(repo, "worktree", "add", "-q", "--detach", "--no-checkout", str(dest), tip)
                git(dest, "sparse-checkout", "set", "--no-cone", *RULES_SPARSE)
                git(dest, "checkout", "-q", tip)
        os.utime(dest)
        hold_lock(rules_use(cache, dest.name), shared=True)
        kept = sorted((p for p in cache.iterdir() if RULES_TREE_NAME.fullmatch(p.name)), key=lambda p: p.stat().st_mtime,
                      reverse=True)
        for old in kept[RULES_KEEP:]:
            if old != dest and not lock_held(rules_use(cache, old.name)):
                drop_rules_tree(cache, old)
    return dest


def rules_for(repo: Path) -> Path:
    """The checkout the rules read (REPO itself, or rules_root), with hot-apply.py pointed at its scripts."""
    h = hot()
    if not needs_rules_root(repo):
        return repo
    root = rules_root(repo)
    h.ROOT = root
    ci = str(root / "scripts/ci")
    if ci not in sys.path:
        sys.path.insert(0, ci)
    return root


# ---------------------------------------------------------------- plan


def app_info(app: Path | None) -> dict:
    """APP's Info.plist: {commit (CMUXCommit as stamped), version}; {} for no app."""
    if app is None:
        return {}
    try:
        with open(app / "Contents/Info.plist", "rb") as handle:
            info = plistlib.load(handle)
    except (OSError, ValueError, plistlib.InvalidFileException):
        return {}
    version = " ".join(str(info.get(k) or "") for k in ("CFBundleShortVersionString", "CFBundleVersion")).strip()
    return {"commit": str(info.get("CMUXCommit") or ""), "version": version}


def real_app(app: str | None) -> Path | None:
    if not app or app == NO_APP:
        return None
    path = Path(app)
    if not (path / "Contents/Info.plist").is_file():
        raise Usage(f"no app at {app} (--app {NO_APP} plans against the merge base)")
    return path


def changed_paths(repo: Path, base: str, head: str) -> list[str]:
    """The paths BASE..HEAD changes (no renames: a moved file is its old path and its new one)."""
    out = git(repo, "diff", "--no-renames", "--name-only", base, head, check=False)
    return [line for line in out.splitlines() if line]


def webview_routed(rules: Path, paths: list[str]) -> list[str]:
    """The PATHS cmux's webview router routes the web checks on: scripts/ci/web_subareas.py classify_paths's
    react_apps, the one classifier CI and land-judge's webview_routes read (web-bundle-key.py's routed inputs
    among them), so the look's web layer and the web checks never keep two lists. Rules' own copy of the router
    is read (the base branch's, as for every other rule). On cmux#56364 at 40124f05 the look took only rust while
    the router routed schemas/settings/source/machines.json to the webviews: live_apply files schemas/ as no-app."""
    script = rules / "scripts/ci/web_subareas.py"
    if not paths or not script.is_file():
        return []
    router = sys.modules.get("hot_verify_web_subareas")
    if router is None or Path(getattr(router, "__file__", "")) != script:
        spec = importlib.util.spec_from_file_location("hot_verify_web_subareas", script)
        router = importlib.util.module_from_spec(spec)
        sys.modules["hot_verify_web_subareas"] = router
        spec.loader.exec_module(router)
    return [path for path in paths if router.classify_paths([path], rules).react_apps]


def plan(repo: Path, source: str, app: str | None = None, base: str | None = None) -> dict:
    """The plan of SOURCE against APP's commit, BASE, or the merge base with origin/feat-cmux-next."""
    h = hot()
    src = resolve_source(repo, source)
    head = src["head"]
    the_app = real_app(app)
    if base:
        base = git(repo, "rev-parse", "--verify", f"{base}^{{commit}}")
    elif the_app is not None:
        base = h.app_commit(the_app, repo)
    else:
        base = git(repo, "merge-base", head, base_tip(repo))
        parent = git(repo, "rev-parse", "--verify", "-q", f"{head}^1", check=False) if base == head else ""
        if parent and on_first_parent_line(repo, head, parent):
            # A merged PR's commit, planned with no app (the workflow's merged half): its merge base is itself, so
            # head..head was empty and every landed PR planned as "nothing in the app changes" (cmux#44971's
            # Rust, 2026-11-17). Its change is its own first-parent diff.
            base = parent
    if head == base and lean():
        # The head is the app's own commit (a repeat `app try` of a clean checkout at the nightly's commit, as
        # team-dev-build-swap's probe runs it): nothing in the app changes, as hot-apply's _plan says after its two
        # cat-files and is-ancestor, with no merge base, lag, gap or diff to ask git about.
        out = {"source": src["marker_source"], "head": head, "marker_sha": head, "base": base, "fork": head,
               "layers": [], "needs_build": False, "build": {}, "changed": [], "flow": planned_flow([]), "flow_steps": [],
               "notes": src["notes"] + ["the app already contains SHA"]}
        if src.get("pr"):
            out["pr"] = src["pr"]
        out["fleet_app"] = can_build_swift_app(out)
        return out
    rules = rules_for(repo)
    fork = git(repo, "merge-base", base, head, check=False)
    if not SHA.fullmatch(fork):
        raise Usage(f"{head[:12]} shares no history with {base[:12]}")
    # An app older than the change's own fork (a nightly lags feat-cmux-next): fork..head would count everything
    # merged since the nightly as the change, so a 4-file Rust PR "needed a build" for 33 Swift files that were
    # not its own. The change is what it adds to feat-cmux-next (own fork..head); the commits between the app and
    # that fork are noted, and the web ABI check still compares the head with the app.
    own = git(repo, "merge-base", head, base_tip(repo), check=False)
    if own == head and head != base and on_first_parent_line(repo, head, base):
        # HEAD is itself on feat-cmux-next (a PR's merge commit, looked at after it landed): its change is its own
        # first-parent diff, and everything between the app and that parent is lag, as for a PR branched later.
        # Without this, own == head made `behind` false and every commit merged since the nightly counted as the
        # change. A root commit keeps own == head.
        own = git(repo, "rev-parse", "--verify", "-q", f"{head}^1", check=False) or head
    # fork == base: the app's commit is an ancestor of the head; own != base: the change forked later.
    behind = (fork == base and SHA.fullmatch(own or "") is not None and own not in (base, head)
              and subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", base, own],
                                 capture_output=True).returncode == 0)
    if behind:
        lag = git(repo, "rev-list", "--count", f"{base}..{own}", check=False) or "?"
        fork = own
    # hot-apply's own rules over the change's own commits (fork..head), as a branch: its web is not published
    # per merge, so it comes back under LEFT_WEB, and its FFI is never swapped.
    planned = h._plan(rules, Path(NO_APP), head, True, fork)
    out = {"source": src["marker_source"], "head": head, "marker_sha": head, "base": base, "fork": fork,
           "layers": [], "needs_build": False, "build": {}, "notes": src["notes"] + list(planned.get("notes") or [])}
    if src.get("pr"):
        out["pr"] = src["pr"]
    if behind:
        out["notes"].append(f"the app's commit {base[:12]} is {lag} commits behind the change's fork {fork[:12]} "
                            "on feat-cmux-next: those commits are not the change, and a look does not show them")
    elif fork not in (base, head):
        # An app newer than the change's fork (a nightly cut after the PR branched, cmux#64758): the look puts the
        # change's whole web bundle, built at its head, over the app, so web commits merged between the fork and
        # the app are not in the look, and the app's native side may expect web it no longer gets. The notes were
        # empty here, and a blank New Tab on such a look read as the change's own regression.
        # A head the app already contains (fork == head) is not this: hot-apply notes that, and nothing is looked at.
        ahead = git(repo, "rev-list", "--count", f"{fork}..{base}", check=False) or "?"
        web_ahead = git(repo, "rev-list", "--count", f"{fork}..{base}", "--", "webviews", check=False) or "?"
        out["notes"].append(f"the app's commit {base[:12]} is {ahead} commits ahead of the change's fork "
                            f"{fork[:12]} ({web_ahead} of them in webviews/): a look shows the "
                            "change's own web bundle over the app, without the web merged after the fork, so a "
                            "difference there may be that gap and not the change")
    left = dict(planned.get("left") or {})
    web = left.pop(LEFT_WEB, [])
    # The web checks' router decides the web layer too: a change it routes the webview suite on (land-judge's
    # webview_routes) is a change to what the web bundles show, wherever its path lies (the settings schema,
    # the model catalog, the acpmux protocol IR ...).
    changed = changed_paths(repo, fork, head)
    # The change's own paths, for the look's flow (look_flow.select): what the PR touches picks what the look drives.
    out["changed"] = list(changed)
    # The flow the look will run (None: the generic walk): the hot-verify client refuses a recorded flow look
    # without --video before it queues one (video_refusal).
    out["flow"] = planned_flow(changed)
    # Its steps, so the client asks for a worker that can deliver them (cmuxterm-hq build-fleet/hot-verify
    # look_where: a type or key step needs the console session, gui-console-input-v1). cmux#82919's
    # chat-picture-rail look (2026-12-14) typed into the composer from an off-console session and ran 1 of 36 steps.
    out["flow_steps"] = planned_flow_steps(out["flow"])
    galleries = planned_galleries(repo, changed)
    if galleries:
        out["galleries"] = galleries
    web += [path for path in webview_routed(rules, changed) if path not in web]
    helpers = left.pop(LEFT_HELPERS, [])
    for kind, paths in left.items():
        out["build"][REASONS.get(kind, kind)] = list(paths)
    if web:
        want, have = h.abi_at(repo, head), (h.app_abi(the_app) if the_app is not None else h.abi_at(repo, base))
        if WEB_ABI in web:
            out["build"]["web ABI"] = [WEB_ABI]
        elif want != have:
            out["build"]["web ABI"] = [f"the change's web needs ABI {want}, the app has {have}"]
        else:
            out["layers"].append("web")
    if "rust" in planned.get("parts", []):
        baseline = None
        skew: tuple[str, list[str]] | None = None
        if not behind and fork != base and h.tree_key(rules, fork) != h.tree_key(rules, base):
            skew = ("Rust the app has and the change lacks", [
                f"the app's commit {base[:12]} has cmux-tui changes the change (branched at {fork[:12]}) lacks: "
                "rebase it onto the app's commit, or build it"])
        elif behind and (pinned := lag_pins_daemon(h, repo, base, fork)) and not (
                not h.swift_read_rust(repo, [p for p in pinned if p != FFI_PIN_FILE])
                and (baseline := lag_ffi_baseline(h, rules, the_app, head, base, out))):
            # The head's daemon carries the lagging commits' FFI changes, which the app does not link. The fork's
            # release brings the library up; Rust the Swift build reads itself still needs a new app.
            skew = ("Rust the app links (FFI), in the commits the app lacks", pinned)
        elif not behind and pins_differ(h, repo, base, head) and not (
                baseline := lag_ffi_baseline(h, rules, the_app, head, base, out)):
            # A change branched before the app's commit on another app FFI release: hot-apply holds its daemon back
            # (cmux#44876's look, 2026-11-18: the NIGHTLY was a repin ahead, and that release does not go back).
            skew = ("Rust the app links (FFI): the app's release is not the change's", [FFI_PIN_FILE])
        onto, why = onto_app(repo, base, fork, head) if skew else (None, "")
        if onto:
            # cmuxterm-hq#13435: every one of a week's 132 needs-build looks was this skew, none the PR's own
            # paths. The daemon of the change's own commits on the app's commit has the app's Rust and FFI and
            # only the change's diff over them: what a person trying the PR on that nightly would run. It needs no
            # FFI release of its own: it links the one the app's commit pins.
            out["layers"].append("rust")
            out["daemon_from"] = onto
            out["tree_key"] = h.tree_key(rules, onto)
            out["notes"].append(f"the daemon is the change's own commits ({fork[:12]}..{head[:12]}) applied onto "
                                f"the app's commit {base[:12]} ({onto[:12]}), not the head's tree: {skew[0]}")
            if not h.published(out["tree_key"]):
                out["notes"].append("no CI build of that daemon is published: a look has CI publish it from a "
                                    "scratch/ branch first (about 25 min), or takes one built (look --rust-binary)")
        elif skew:
            out["build"][skew[0]] = skew[1]
            out["notes"].append(why)
        else:
            out["layers"].append("rust")
            out["tree_key"] = planned.get("tree_key")
            if baseline:
                out["ffi_baseline"] = baseline
            # A worker reads it to build the head's daemon and pass it as look --rust-binary-head (no tree is
            # ever published for a lane head).
            out["tree_published"] = bool(planned.get("published"))
            if not planned.get("published"):
                out["notes"].append("the head's cmux-tui tree is not published yet (CI publishes it after the "
                                    "push); a look waits for it or builds it locally")
    elif planned.get("tree_key") and planned.get("tree_key") == planned.get("base_tree_key"):
        out["notes"].append("Rust changed outside the cmux-tui tree build's inputs: no daemon to swap")
    if helpers:
        # hot-apply leaves these for a new app (`left`): the bundled helpers (the diff sidecar, transport, ...) keep
        # the app's build, so a look that swaps only the daemon would show the change without them.
        out["build"][HELPERS_REASON] = list(helpers)
    out["needs_build"] = bool(out["build"])
    # Whether a look builds the head's complete app on the fleet: the client (cmuxterm-hq build-fleet/ci-client.py
    # hot_verify_swift_look) and the display worker read this field, so the rule lives here once.
    out["fleet_app"] = can_build_swift_app(out)
    return out


FFI_PIN_FILE = "Packages/macOS/CmuxNext/app-ffi-pin.json"


def on_first_parent_line(repo: Path, head: str, base: str) -> bool:
    """HEAD is one of feat-cmux-next's own first-parent commits after BASE (a landed PR's merge commit), not a commit
    of a branch a merge brought in as its second parent: for that one head^1..head is only its last commit, and the
    branch's earlier commits (its Swift too) would pass as lag."""
    line = git(repo, "rev-list", "--first-parent", f"^{base}", base_tip(repo), check=False)
    return head in line.split()


def onto_app(repo: Path, base: str, fork: str, head: str) -> tuple[str | None, str]:
    """The change's own commits (FORK..HEAD) applied onto the app's commit BASE, as a commit of the merged tree
    whose parent is BASE, and an empty reason; or None and why not (a conflict, a git too old for merge-tree).
    The commit's names and dates are fixed and its date is HEAD's, so one change on one app is always the same
    commit (and tree key). It is written to REPO's objects and never to a ref."""
    try:
        done = subprocess.run(["git", "-C", str(repo), "merge-tree", "--write-tree", "--no-messages",
                               f"--merge-base={fork}", base, head], capture_output=True, text=True,
                              timeout=GIT_SECONDS)
    except subprocess.TimeoutExpired:
        return None, f"git merge-tree ran past {GIT_SECONDS}s applying the change onto the app's commit"
    tree = (done.stdout.split() or [""])[0]
    if done.returncode == 1:
        return None, (f"the change's own commits ({fork[:12]}..{head[:12]}) do not apply cleanly onto the app's "
                      f"commit {base[:12]}: no daemon of the change on the app's Rust")
    if done.returncode != 0 or not SHA.fullmatch(tree):
        return None, f"git merge-tree could not apply the change onto the app's commit: {done.stderr.strip()[-200:]}"
    stamp = git(repo, "show", "-s", "--format=%ct", head)
    who = {"GIT_AUTHOR_NAME": "hot-verify", "GIT_AUTHOR_EMAIL": "hot-verify@cmux.invalid",
           "GIT_COMMITTER_NAME": "hot-verify", "GIT_COMMITTER_EMAIL": "hot-verify@cmux.invalid",
           "GIT_AUTHOR_DATE": f"@{stamp} +0000", "GIT_COMMITTER_DATE": f"@{stamp} +0000"}
    message = f"hot-verify: {fork} .. {head} onto {base}"
    return git(repo, "commit-tree", "--no-gpg-sign", tree, "-p", base, "-m", message, env=who), ""


def lag_pins_daemon(h, repo: Path, base: str, fork: str) -> list[str]:
    """The Rust the app links through FFI that changed between the app's commit and the change's fork
    (hot-apply's pins_daemon over that range): a daemon built at the head speaks those changes and the app does
    not.

    None when both commits pin the same app FFI release (app-ffi-pin.json, the same blob): an app links the
    release its commit pins, not the FFI sources at its commit, so an app built at the fork would link the very
    library this app has, beside a daemon built from the fork's sources. A look then shows what a NIGHTLY at the
    fork plus the change would; 3 of the first 38 automatic looks (2026-11-16) were refused on FFI sources that
    the pin had not taken yet. With no pin file at either end, the sources decide, as before.

    Two different pins name the pin file too, as pins_daemon does: hot-apply holds the head's daemon back from an
    app on another release (#44525), so a look that planned it anyway ended `hot-apply.py apply --parts rust exited
    3` (7 of 8 failed Rust looks, 2026-11-17). lag_ffi_baseline then puts the fork's release into the copy."""
    pins = [pin_source(h, repo, c) for c in (base, fork)]
    if all(pins) and pins[0] == pins[1]:
        return []
    files = h.live_apply.classify_range(str(repo), base, fork)["files"]
    # As pins_daemon: since #43797 classify puts cmux-tui's own C, Objective-C and Zig in "daemon" too.
    moved = [FFI_PIN_FILE] if any(pins) and pins[0] != pins[1] else []
    return moved + h.linked_rust(repo, sorted(set(files.get("daemon", []))))


def pin_source(h, repo: Path, sha: str) -> str | None:
    """The source commit of the app FFI release SHA pins (hot-apply's pinned_ffi_source); None with no pin or an
    unreadable one. The release, not the file: a repin that only rewrites checksums names the same library."""
    try:
        return h.pinned_ffi_source(repo, sha)
    except (RuntimeError, ValueError, KeyError):
        return None


def pins_differ(h, repo: Path, base: str, head: str) -> bool:
    """The app's commit BASE and HEAD pin different app FFI releases (their source commits, as hot-apply reads)."""
    pins = [pin_source(h, repo, c) for c in (base, head)]
    return all(pins) and pins[0] != pins[1]


def lag_ffi_baseline(h, rules: Path, the_app: Path | None, head: str, base: str, out: dict) -> dict | None:
    """The app FFI release the copy takes before its first launch so the head's daemon fits it, when the app lags a
    repin on feat-cmux-next that the change forked after: hot-apply's ffi part (the release the head pins, which is
    feat-cmux-next's, published by app-ffi-release.yml), checked as hot-apply checks it (additive to the app's).
    None, with a note, when the app cannot take it: the change then needs a newer NIGHTLY or a build."""
    if not h.pin_on_base(rules, head):
        return None
    try:
        moved = h.ffi_part.pin_plan(rules, the_app, head, base)
    except (h.ffi_part.Left, RuntimeError) as why:
        out["notes"].append(f"ffi: the app cannot take the change's app FFI release: {why}")
        return None
    if moved:
        out["notes"].append(f"the app's FFI release ({moved['app_pin_source'][:12]}) is older than the one the "
                            f"change forked on ({moved['source'][:12]}): the copy takes that release before it opens")
    return moved


def plan_text(planned: dict) -> str:
    lines = [f"layers: {','.join(planned['layers']) or 'none'}",
             f"needs_build: {'true' if planned['needs_build'] else 'false'}"]
    for why, paths in planned["build"].items():
        lines.append(f"build: {why}: {', '.join(paths[:5])}{' ...' if len(paths) > 5 else ''}")
    lines += [f"note: {note}" for note in planned["notes"]]
    lines += [f"head: {planned['head']}", f"base: {planned['base']}"]
    if planned.get("daemon_from"):
        lines.append(f"daemon_from: {planned['daemon_from']}")
    if planned.get("galleries"):
        lines.append("galleries: " + ", ".join(planned["galleries"][:5]))
    return "\n".join(lines) + "\n"


def marker(head: str, app: str, layers: list[str], source: str) -> str:
    """The look's marker line (cmuxterm-hq build-fleet/hot-verify MARKER): checked before it is written."""
    app = re.sub(r"\s+", "-", app.strip()) or "unknown"
    # No layers is "none", as plan_text says it: a look at the NIGHTLY's own commit (scripts/measure/nightly-look.sh)
    # has none, and 2026-12-03 its read-back on cmux31 stopped at "not a hot-verify marker: ... layers= ..." with 0 shots.
    line = f"<!-- cmux-hot-verify sha={head} app={app} layers={','.join(layers) or 'none'} source={source} -->"
    if not MARKER.fullmatch(line):
        raise ValueError(f"not a hot-verify marker: {line}")
    return line


def command_plan(args) -> int:
    planned = plan(Path(args.repo), args.source, args.app, args.base)
    print(json.dumps(planned, indent=2) if args.json else plan_text(planned), end="\n" if args.json else "")
    return EXIT_LOOKED


# ---------------------------------------------------------------- the side instance


class Side:
    """side-instance.sh NAME: a copy of an app beside everything else, and what the look started for it."""

    def __init__(self, name: str):
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,39}", name):
            raise Usage("--side takes lower case letters, digits and dashes")
        self.name = name
        self.script = HERE / "side-instance.sh"

    def run(self, *args: str, timeout: float = 300) -> str:
        done = subprocess.run([str(self.script), args[0], self.name, *args[1:]], capture_output=True, text=True,
                              errors="replace", timeout=timeout)
        if done.returncode != 0:
            raise LookError(f"side-instance.sh {args[0]} {self.name}: {why_failed(done.stderr or done.stdout, 300)}")
        return done.stdout.strip()

    def exists(self) -> bool:
        return subprocess.run([str(self.script), "path", self.name], capture_output=True).returncode == 0

    def app(self) -> Path:
        return Path(self.run("path"))

    def socket(self) -> str | None:
        """The control socket side-instance.sh named for the copy (CMUX_NEXT_SOCKET_PATH), or None for a copy
        made before it named one."""
        try:
            return self.run("socket", timeout=30) or None
        except LookError:
            return None

    def logs(self) -> list[str]:
        """The files launch sent the copy's stdout and stderr to (side-instance.sh logs); none for an older script."""
        try:
            return [line for line in self.run("logs", timeout=30).splitlines() if line]
        except LookError:
            return []

    def dir(self) -> Path:
        return self.app().parent

    def running_pid(self) -> int | None:
        """The copy's pid while the process side-instance.sh launch recorded still runs from the copy (its
        `running`: the pid file, then that pid's executable under the copy); else None."""
        try:
            app = self.app()
            pid = int((app.parent / "pid").read_text().strip())
        except (OSError, ValueError, LookError):
            return None
        if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
            exe = _linux_pid_comm(pid)
        else:
            done = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True, timeout=10)
            exe = done.stdout.strip()
        return pid if exe.startswith(f"{app}/Contents/MacOS/") else None

    def env(self) -> dict:
        """The copy's web overlay environment (side-instance.sh env)."""
        found = {}
        for word in shlex.split(self.run("env")):
            key, eq, value = word.partition("=")
            if eq and re.fullmatch(r"[A-Z_]+", key):
                found[key] = value
        return found

    def state(self) -> dict:
        try:
            data = json.loads((self.dir() / STATE_FILE).read_text())
        except (OSError, ValueError, LookError):
            return {}
        return data if isinstance(data, dict) else {}

    def remember(self, **fields) -> None:
        data = {**self.state(), **fields}
        target = self.dir() / STATE_FILE
        # The lifecycle reader can run while a try changes its record. Publish the
        # complete JSON in one rename so a reader never sees a truncated record.
        partial = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", dir=target.parent,
                prefix=f".{STATE_FILE}.", delete=False,
            ) as out:
                partial = Path(out.name)
                out.write(json.dumps(data, indent=2) + "\n")
            os.replace(partial, target)
        finally:
            if partial is not None:
                partial.unlink(missing_ok=True)

    def stop(self, keep_dev_server_of: Path | None = None) -> list[str]:
        """Stops the copy and what the look started for it (its dev server, the head's checkout, the recorder);
        the errors, if any. KEEP_DEV_SERVER_OF (a run reusing its copy for the same checkout): the dev server a
        last run started for that checkout and that still answers stays up, so the next apply points the copy at
        it again instead of starting a cold one (apply_web)."""
        errors = []
        if not self.exists():
            return errors
        state = self.state()
        keep_server = kept_dev_server(state, keep_dev_server_of) is not None
        # A dev server still starting behind a run (start_dev_server_behind) would point the copy at it after the
        # `server off` below: its starting script, in its own process group, goes first.
        starter = state.get("dev_server_starter_pid")
        if isinstance(starter, int) and starting_dev_server(starter) and not keep_server:
            with contextlib.suppress(OSError):
                os.killpg(starter, 15)
        if state.get("dev_server") and not keep_server:
            with contextlib.suppress(LookError, OSError, subprocess.SubprocessError):
                env = {**os.environ, **self.env()}
                subprocess.run(["bash", str(HERE / "web-overlay.sh"), "server", "off"], env=env, capture_output=True,
                               timeout=60)
        recorder = state.get("recorder_pid")
        # Only the recorder this look started, by its pid and name: record-window, or the kit's own
        # `cua-driver mcp` session (never CuaDriver's daemon, whose pid is never recorded).
        if isinstance(recorder, int) and process_runs(recorder, state.get("recorder_name") or "record-window"):
            with contextlib.suppress(OSError):
                os.kill(recorder, 15)
        try:
            self.run("stop", timeout=120)
        except (LookError, subprocess.SubprocessError) as error:
            # The copy may still be running. Keep its checkout and cleanup record for a retry.
            return [str(error)]
        if not errors and state.get("capture_kit"):
            try:
                finish_kit_home(self, state["capture_kit"])
                self.remember(capture_kit=None)
            except (RuntimeError, OSError, ValueError, ImportError) as error:
                errors.append(f"capture home cleanup: {error}")
        tree, repo = state.get("worktree"), state.get("repo")
        if tree and repo and not pooled_web_tree(Path(tree)):
            # A pooled tree (web_checkout) stays for the side's next look to move; a scratch one goes.
            git(Path(repo), "worktree", "remove", "--force", tree, check=False)
        with contextlib.suppress(LookError):
            self.remember(recorder_pid=None, recorder_name=None, worktree=None,
                          **({} if keep_server else {"dev_server": False, "dev_server_starter_pid": None,
                                                     "dev_server_tree": None, "dev_server_port": None,
                                                     "dev_server_head": None}))
        return errors


def dev_server_answers(port: int) -> bool:
    """Whether a webviews dev server answers the agent pane on 127.0.0.1:PORT."""
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/agent-pane/index.html", timeout=2) as answer:  # user-agent: a local dev server, never a CDN host
            return answer.status == 200
    except (urllib.error.URLError, OSError, ValueError):
        return False


def pooled_web_tree(tree: Path) -> bool:
    """Whether TREE is a side's pooled web tree (web_checkout): one path for every head it is moved to."""
    return (cache_dir() / "web-trees") in Path(tree).parents


def pool_serving(state: dict, tree: Path) -> bool:
    """Whether the side's dev server (a run's kept one, a --watch look's) still answers from TREE: moving TREE to
    another head would change the files under it."""
    port = state.get("dev_server_port")
    return state.get("dev_server_tree") == str(tree) and isinstance(port, int) and dev_server_answers(port)


def kept_dev_server(state: dict, tree: Path | None, head: str | None = None) -> int | None:
    """The port of the dev server a last run started for checkout TREE (side state `dev_server_tree`, `dev_server_port`)
    when it still answers, else None. It serves the checkout's files as they are, so a repeat try of the same
    checkout, edited or not, needs no new server (goal team-dev-build-is-swap, probe run 46229652160: the first
    run after a Nightly update has no published bundles for its head, its web went in by a dev server, and the
    repeat try started that server again: apply 9.3 s of 19.3 s)."""
    port = state.get("dev_server_port")
    if tree is None or not isinstance(port, int) or state.get("dev_server_tree") != str(tree):
        return None
    # A pooled tree's path is the same for every head: its server is kept only for the head it was started on
    # (side state `dev_server_head`), never one checked out there since. A person's own checkout keeps its path as
    # its identity: its server serves its files live, edited or not.
    if pooled_web_tree(tree) and (head is None or state.get("dev_server_head") != head):
        return None
    return port if dev_server_answers(port) else None


_DEFAULT_SUBPROCESS_RUN = subprocess.run


def _linux_pid_comm(pid: int, proc: str = "/proc") -> str:
    try:
        return os.readlink(f"{proc}/{pid}/exe").removesuffix(" (deleted)")
    except OSError:
        pass
    try:
        with open(f"{proc}/{pid}/comm", "r", encoding="utf-8", errors="replace") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def _linux_pid_command(pid: int, proc: str = "/proc") -> str:
    try:
        with open(f"{proc}/{pid}/cmdline", "rb") as fh:
            raw = fh.read()
    except OSError:
        return ""
    return raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")


def starting_dev_server(pid: int) -> bool:
    """PID is still the web-overlay.sh a run started, the leader of its own process group, so killing that group
    stops nothing else."""
    try:
        if os.getpgid(pid) != pid:
            return False
    except OSError:
        return False
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return "web-overlay.sh" in _linux_pid_command(pid)
    done = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True, timeout=10)
    return "web-overlay.sh" in done.stdout


def process_runs(pid: int, name: str) -> bool:
    """PID is still a process whose command is NAME (a recorded pid never names another program)."""
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        comm = _linux_pid_comm(pid)
        if not comm:
            return False
        if Path(comm).name == name:
            return True
        try:
            with open(f"/proc/{pid}/comm", "r", encoding="utf-8", errors="replace") as fh:
                return fh.read().strip() == name
        except OSError:
            return False
    done = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True, timeout=10)
    return Path(done.stdout.strip()).name == name


def control_socket(pid: int, named: str | None = None) -> str | None:
    """Find the side copy's socket and validate its app PID."""
    return control_socket_for_pid(pid, named, named_authoritative=True)


def rpc(path: str, method: str, params: dict | None = None, timeout: float = STEP_SECONDS) -> dict:
    """One request on the app's control socket (newline-delimited JSON); {"error": ...} when it fails."""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(path)
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = conn.recv(1 << 20)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    if not isinstance(reply, dict):
        return {"error": "not a JSON object"}
    if reply.get("ok") is False or reply.get("error"):
        return {"error": reply.get("error")}
    result = reply.get("result")
    return result if isinstance(result, dict) else {"value": result}



def launch_seconds(env=None) -> float:
    """The bound for `side-instance.sh launch`: the launcher's memory-budget wait, then LAUNCH_SECONDS to open."""
    raw = (os.environ if env is None else env).get("SIDE_INSTANCE_BUDGET_WAIT_S", "1800")
    try:
        wait = max(0.0, float(raw))
    except ValueError:
        wait = 1800.0
    return wait + LAUNCH_SECONDS


LAUNCH_LOG_LINES = 80
LAUNCH_LINE_CHARS = 240
# The line of a copy's own output that says why it ended: a Swift trap, an assertion, dyld, an uncaught
# exception or a signal.
CRASH_LINE = re.compile(r"Fatal error:|Assertion failed|Precondition failed|dyld(?:\[\d+\])?:|Terminating app due to|"
                        r"uncaught exception|EXC_[A-Z_]+|SIG(?:ABRT|SEGV|BUS|ILL|TRAP|KILL)\b")


def error_chars(error: object) -> int:
    """How much of ERROR a receipt keeps: 500 characters, and the whole of a launch failure's output (its 80
    lines are the why; cut to 500 they were the first two)."""
    return 500 if "app launch: running" not in str(error) else 500 + LAUNCH_LOG_LINES * (LAUNCH_LINE_CHARS + 1) * 2
# A token, a key or a bearer header in the copy's own output never reaches a receipt or a PR comment.
SECRET_TEXT = re.compile(r"(?i)((?:token|secret|password|api[_-]?key|authorization|bearer|cookie)[\"']?\s*[:=]?\s*[\"']?)"
                         r"[A-Za-z0-9._~+/=-]{8,}")


def redact_log(text: str) -> str:
    """TEXT with every secret-shaped value after a token, secret, key, password, cookie or bearer word cut."""
    return SECRET_TEXT.sub(r"\1<redacted>", text)


def launch_failure(pid: int, logs: list[str], most: int = LAUNCH_LOG_LINES) -> str:
    """Why a copy whose control socket never answered: `running True` (alive but slow: look at the Mac's load
    before a rerun) or `running False` (it ended: a crash at launch, a dyld or signing refusal; `open` starts it,
    so its exit status is not ours to read), then the redacted last MOST lines of its stdout and stderr
    (side-instance.sh logs). Before, the look said only "nothing within 120 s" and a dead copy looked like a slow
    one (cmuxterm-hq docs/handbook/failure-drops-its-reason.md)."""
    try:
        os.kill(pid, 0)
        alive = True
    except ProcessLookupError:
        alive = False
    except OSError:
        alive = True
    said = [f"app launch: running {alive}"]
    crash = None
    for path in logs:
        try:
            lines = Path(path).read_text(errors="replace").splitlines()
        except OSError:
            continue
        lines = [line[:LAUNCH_LINE_CHARS] for line in lines if line.strip()][-most:]
        crash = next((line for line in reversed(lines) if CRASH_LINE.search(line)), crash)
        if lines:
            said.append(f"{Path(path).name} (last {len(lines)} lines):\n" + redact_log("\n".join(lines)))
    if crash:
        # First, so the console line and the proof record's note (both cut near 500 characters) keep the why:
        # cmux#64397's look said only "running False" and the head of a 2 KB ignored-env line, while its
        # stderr ended "HostedChiefRules.swift:15: Fatal error: ... unknownOp".
        said.insert(1, "crash: " + redact_log(crash.strip()))
    if len(said) == 1:
        said.append("no output from the copy")
    return "\n".join(said)


def copy_socket(side, pid: int, named: str | None) -> str:
    """The copy's control socket within LAUNCH_SECONDS; else a LookError that says why (launch_failure)."""
    try:
        return until("the copy's control socket", LAUNCH_SECONDS, lambda: control_socket(pid, named))
    except LookError as error:
        raise LookError(f"{error}; {launch_failure(pid, side.logs())}") from None


def until(what: str, seconds: float, probe):
    """PROBE's first truthy answer within SECONDS (a bounded wait on a local process, every 0.25 s)."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        found = probe()
        if found:
            return found
        time.sleep(0.25)
    raise LookError(f"{what}: nothing within {seconds:g} s")


# ---------------------------------------------------------------- shots and video


def window_id(pid: int) -> int | None:
    """PID's largest on-screen layer-0 window, from the window list (ids and bounds need no grant)."""
    script = ('ObjC.import("CoreGraphics");'
              'var list = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo('
              '$.kCGWindowListOptionOnScreenOnly | $.kCGWindowListExcludeDesktopElements, 0))) || [];'
              f'var mine = list.filter(function (w) {{ return w.kCGWindowOwnerPID === {int(pid)}'
              ' && w.kCGWindowLayer === 0 && w.kCGWindowBounds.Width >= 100 && w.kCGWindowBounds.Height >= 60'
              ' && Math.abs(w.kCGWindowBounds.X) < 20000 && Math.abs(w.kCGWindowBounds.Y) < 20000; });'
              'mine.sort(function (a, b) { return b.kCGWindowBounds.Width * b.kCGWindowBounds.Height'
              ' - a.kCGWindowBounds.Width * a.kCGWindowBounds.Height; });'
              'mine.length ? String(mine[0].kCGWindowNumber) : ""')
    try:
        done = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True, text=True,
                              timeout=15)
    except (OSError, subprocess.SubprocessError):
        return None
    text = done.stdout.strip()
    return int(text) if text.isdigit() else None


class Shooter:
    """The copy's main window into a PNG: the kit's window shot (screencapture, else CuaDriver) when there is a
    kit, else screencapture of the window by its id. Never the display.

    A fleet Mac whose step user has no Screen Recording grant fails every `screencapture -l` ("could not create
    image from window"): cmux#78469's look (2026-12-10) recorded its drag frames in-app but took no still, so its
    proof had no after/light.png. A copy whose socket is known (`sockets`, filled by the look's copy_of) is then
    asked for its own window image, `debug.window_snapshot`, which a bench or DEV build serves without the grant; a
    release build has no such method and the shot fails with both reasons."""

    def __init__(self, kit_steps=None):
        self.kit_steps = kit_steps
        self.sockets: dict[int, str] = {}
        self._window_ids: dict[int, int] = {}

    def _resolve_window(self, pid: int, *, fresh: bool = False) -> int | None:
        if not fresh and pid in self._window_ids:
            return self._window_ids[pid]
        wid = window_id(pid)
        if wid is not None:
            self._window_ids[pid] = wid
        else:
            self._window_ids.pop(pid, None)
        return wid

    def __call__(self, pid: int, path: Path) -> str:
        path.parent.mkdir(parents=True, exist_ok=True)
        # Every capture must produce a new file, including a retry into an existing output path.
        path.unlink(missing_ok=True)
        if self.kit_steps is not None:
            method = self.kit_steps.window_shot([pid], path)
            if not path.is_file() or path.stat().st_size == 0:
                raise LookError("the kit's window shot wrote no image")
            return method
        cached = pid in self._window_ids
        wid = self._resolve_window(pid)
        if wid is None:
            raise LookError("the copy has no on-screen window")
        done = subprocess.run(["screencapture", "-x", "-o", f"-l{wid}", str(path)], capture_output=True, text=True,
                              timeout=30)
        if done.returncode == 0 and path.is_file() and path.stat().st_size > 0:
            return "screencapture"
        if cached:
            # Window ID may have changed (e.g. window reopened); refresh once before failing/falling back.
            fresh_wid = self._resolve_window(pid, fresh=True)
            if fresh_wid is not None and fresh_wid != wid:
                wid = fresh_wid
                path.unlink(missing_ok=True)
                done = subprocess.run(["screencapture", "-x", "-o", f"-l{wid}", str(path)], capture_output=True,
                                      text=True, timeout=30)
                if done.returncode == 0 and path.is_file() and path.stat().st_size > 0:
                    return "screencapture"
        why = f"screencapture -l{wid}: {why_failed(done.stderr or done.stdout, 200)}"
        try:
            _script_dir = str(Path(__file__).resolve().parent)
            if _script_dir not in sys.path:
                sys.path.insert(0, _script_dir)
            import cmux_cu_capture as _cu
            cu_cli = _cu.find_cmux_cli()
            if cu_cli and _cu.is_available(cu_cli):
                _cu.screenshot_window(cu_cli, wid, path)
                return "cmux-computer-use"
        except Exception as cu_err:
            why += f"; cmux-computer-use: {str(cu_err)[:200]}"
        sock = self.sockets.get(pid)
        if sock:
            # A stale file (the repaint watch's scratch shot) must never pass for this shot.
            path.unlink(missing_ok=True)
            answer = rpc(sock, "debug.window_snapshot", {"path": str(path)}, timeout=40)
            if "error" not in answer and path.is_file() and path.stat().st_size > 0:
                return "debug.window_snapshot"
            why += f"; debug.window_snapshot: {str(answer.get('error') or 'wrote no file')[:200]}"
        raise LookError(why)


# The clip name the look's own recording takes in the kit's Recorder: an underscore, which a steps file's clip name
# (SHOT_NAME) never has, so it never meets a clip the steps record.
LOOK_CLIP = "hot_verify_look"
# The most a look's video.mp4 may be: a fleet look's out.tar keeps a file of at most 32 MiB (cmuxterm-hq pr-capture
# RESULT_MAX_BYTES), so a bigger video is shrunk (fit_video) rather than dropped on the way back.
LOOK_VIDEO_MAX_BYTES = 30 << 20
# The most the kit's Recorder may hand over before the cut and the fit: the display for a look's whole length.
RAW_VIDEO_MAX_BYTES = 2 << 30
# The copy's own recording (Video.start_self): its control method, its clock, its bound and its HEVC rate (a look's
# minutes of a mostly still window fit LOOK_VIDEO_MAX_BYTES at it; fit_video shrinks one that does not).
SELF_RECORD = "window.record"
SELF_RECORD_BUSY_ERRORS = ("recording is running", "still being written")
SELF_RECORD_START_RETRIES = 2
SELF_RECORD_RETRY_WAIT = 0.25


def is_self_record_busy(error: object) -> bool:
    low = str(error).lower()
    return any(token in low for token in SELF_RECORD_BUSY_ERRORS)


def should_stop_video_before_steps(video, flow, steps) -> bool:
    """Whether the look video must stop before the steps/flow-after phase starts.

    `flow_pass("after")` starts its own `Video` (using `window.record` when available, else CuaDriver), and each
    backend runs one recording at a time. For non-flow steps, `window.record` can keep running beside CuaDriver
    step clips, while a CuaDriver look video must end first."""
    if video is None:
        return False
    if flow is not None:
        return bool(video.self_recording or video.recorder is not None)
    return bool(video.recorder is not None and not video.self_recording and any("recording" in s for s in steps))
SELF_FPS = 120
SELF_SECONDS = 600
SELF_MBPS = 4


class Video:
    """The copy on video from the change going in to the last step, as video.mp4.

    With the kit (a fleet display worker) CuaDriver records it: the kit's Recorder (nightly_steps.Recorder, one
    `cua-driver mcp` session's start_recording) records the main display under CuaDriver's own Screen Recording
    grant, cut to the copy's window (ffmpeg, else media/crop-video.swift). media/record-window.swift cannot record
    there: it is a new ad-hoc binary per source digest, started under the root worker daemon (launchctl asuser), and TCC
    asks for the grant of a process that has none and cannot be given one (a PPPC payload never allows
    ScreenCapture). Every look on a fleet worker on 2026-11-15/16 said "no Screen Recording grant" while CuaDriver
    held the grant on the same minis. Without a kit (a person's Mac, whose terminal holds the grant),
    media/record-window.swift records the window alone (ScreenCaptureKit), remuxed to video.mp4.

    First of all, when SOCK is given and the copy answers `window.record` (every build that has it, release NIGHTLY
    included): the copy films its own windows and menus (WindowRecordControl.swift, ScreenCaptureKit's
    currentProcess content, no Screen Recording grant) at SELF_FPS, every frame the window server composites, on a
    1/SELF_FPS clock, so the movie reads SELF_FPS (ffprobe r_frame_rate). CuaDriver's recording and record-window
    stay for a copy without it. Leo, 2026-12-14: 120 Hz videos on every UI PR."""

    def __init__(self, out: Path, kit=None, stem: str = "video", sock: str | None = None):
        self.out = out
        self.stem = stem
        self.clip = LOOK_CLIP if stem == "video" else f"{LOOK_CLIP}_{stem}"
        self.mov = out / f".{stem}.mov"
        self.timestamps = out / f".{stem}-timestamps.json"
        self.process = None
        self.kit = kit if kit is not None and hasattr(kit, "Recorder") else None
        self.recorder = self.kit.Recorder() if self.kit is not None else None
        self.pid = None
        self.sock = sock
        self.self_recording = False
        self.facts = {"by": "cua-driver" if self.recorder is not None else "record-window"}

    @property
    def name(self) -> str:
        """The recorder's process name (side state's recorder_name: a stop kills that pid only by this name)."""
        return self.facts["by"]

    def binary(self) -> Path:
        return swift_tool(HERE / "media/record-window.swift", "-parse-as-library")

    def start(self, pid: int) -> int | None:
        self.pid = pid
        why = self.start_self()
        if why is None:
            return None  # no recorder process: the copy films itself, and its stop ends that
        if why:
            self.facts["self_record"] = why
        if self.recorder is not None:
            try:
                self.recorder.start(self.out, self.clip)
            except (OSError, ValueError, RuntimeError) as error:
                raise LookError(f"CuaDriver's recording did not start: {str(error)[:300]}") from error
            return self.recorder.process.pid
        self.mov.unlink(missing_ok=True)
        self.timestamps.unlink(missing_ok=True)
        self.process = subprocess.Popen(
            [str(self.binary()), str(pid), str(self.mov), "--timestamps", str(self.timestamps)],
            stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        import selectors
        with selectors.DefaultSelector() as ready:
            ready.register(self.process.stdout, selectors.EVENT_READ)
            if ready.select(timeout=30) and self.process.stdout.readline().strip() == "READY":
                return self.process.pid
        said = self.stop_process()
        raise LookError(f"the window recording did not start: {said}")

    def start_self(self) -> str | None:
        """The copy's own `window.record` started into self.mov: None once it captures, "" when the copy has no
        such method (an older NIGHTLY), else why it did not start."""
        if not self.sock:
            return ""
        probe = rpc(self.sock, SELF_RECORD, {"action": "read"})
        if "error" in probe:
            return ""
        start_params = {"action": "start", "path": str(self.mov), "fps": SELF_FPS,
                        "seconds": SELF_SECONDS, "mbps": SELF_MBPS, "rows": [], "columns": []}
        self.mov.unlink(missing_ok=True)
        started = rpc(self.sock, SELF_RECORD, start_params)
        for _ in range(SELF_RECORD_START_RETRIES):
            if "error" not in started or not is_self_record_busy(started["error"]):
                break
            # A prior recording (e.g. `flow before` or a timed-out look) is still active or finishing its write:
            # stop it best-effort, wait briefly for it to drain, and retry before falling back to cua-driver.
            drained = self.stop_self()
            if not drained.get("written"):
                time.sleep(SELF_RECORD_RETRY_WAIT)
            self.mov.unlink(missing_ok=True)
            started = rpc(self.sock, SELF_RECORD, start_params)
        if "error" in started:
            return f"{SELF_RECORD} start: {str(started['error'])[:200]}"
        self.self_recording = True
        self.facts = {"by": SELF_RECORD, "fps": SELF_FPS, "windows": started.get("windows"),
                      "size": [started.get("width"), started.get("height")]}
        deadline, read = time.monotonic() + 15, {}
        while time.monotonic() < deadline:
            read = rpc(self.sock, SELF_RECORD, {"action": "read"})
            if read.get("capturing"):
                return None
            if read.get("error") or read.get("written"):
                break
            time.sleep(0.2)
        self.stop_self()
        self.self_recording = False
        self.facts = {"by": "cua-driver" if self.recorder is not None else "record-window"}
        return f"{SELF_RECORD} did not capture within 15 s: {json.dumps(read, default=str)[:300]}"

    def stop_self(self) -> dict:
        """Ends the copy's own recording and waits (up to 60 s) for its movie to be written; its last counts."""
        rpc(self.sock, SELF_RECORD, {"action": "stop"})
        read: dict = {}
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            read = rpc(self.sock, SELF_RECORD, {"action": "read"})
            if read.get("written") or "error" in read or (not read.get("capturing") and "written" not in read):
                break
            time.sleep(0.25)
        return read

    @property
    def running(self) -> bool:
        return self.self_recording or self.process is not None or (self.recorder is not None and self.recorder.running)

    def abandon(self) -> None:
        """End a recording a failed look left running, keeping nothing."""
        if self.self_recording:
            self.self_recording = False
            self.stop_self()
        if self.recorder is not None and self.recorder.running:
            self.recorder.close()
        self.stop_process()

    def stop_process(self) -> str:
        process, self.process = self.process, None
        if process is None:
            return ""
        try:
            _, err = process.communicate(input="\n", timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            process.kill()
            _, err = process.communicate()
        return why_failed(err, 300)

    def stop(self) -> Path:
        if self.self_recording:
            return self.stop_own()
        if self.recorder is not None:
            return self.stop_cua()
        said = self.stop_process()
        if not self.mov.is_file() or self.mov.stat().st_size == 0:
            raise LookError(f"the window recording wrote nothing: {said}")
        mp4 = self.out / f"{self.stem}.mp4"
        ffmpeg = shutil.which("ffmpeg")
        tries = []
        if ffmpeg:
            # record-window's frames come on a 120 Hz clock (its --fps default): a 1/120 s track timescale keeps
            # each one and makes the file read 120 fps (r_frame_rate 120/1) instead of the movie's 1/19200 ticks.
            tries.append([ffmpeg, "-y", "-v", "error", "-i", str(self.mov), "-c", "copy", "-video_track_timescale",
                          "120", "-movflags", "+faststart", str(mp4)])
        if shutil.which("avconvert"):
            tries.append(["avconvert", "--source", str(self.mov), "--output", str(mp4), "--preset",
                          "PresetPassthrough", "--replace"])
        for argv in tries:
            done = subprocess.run(argv, capture_output=True, text=True, timeout=300)
            if done.returncode == 0 and mp4.is_file() and mp4.stat().st_size > 0:
                self.mov.unlink(missing_ok=True)
                self.facts["window"] = True
                if self.timestamps.is_file():
                    self.facts["timestamps"] = str(self.timestamps)
                    try:
                        import ui_proof_clip  # noqa: E402
                        self.facts["frame_budget"] = ui_proof_clip.analyze_timestamps_file(self.timestamps)
                    except Exception:
                        pass
                return mp4
        raise LookError("no ffmpeg or avconvert here turned the recording into video.mp4")

    def stop_own(self) -> Path:
        """The copy's own recording ended into video.mp4 (its 1/SELF_FPS clock kept), with its counts in facts."""
        self.self_recording = False
        read = self.stop_self()
        for side_file in (self.mov.with_name(self.mov.name + ".scan"),):
            side_file.unlink(missing_ok=True)
        frames = self.mov.with_name(self.mov.name + ".frames.json")
        with contextlib.suppress(OSError, ValueError):
            listed = json.loads(frames.read_text()).get("frames") or []
            shown = [f[0] for f in listed if isinstance(f, list) and len(f) == 3 and f[2]]
            if len(shown) > 1 and shown[-1] > shown[0]:
                self.facts["frames"] = len(shown)
                self.facts["frames_per_s"] = round((len(shown) - 1) / (shown[-1] - shown[0]), 1)
        frames.unlink(missing_ok=True)
        self.facts.update({k: read.get(k) for k in ("complete", "idle", "same_tick", "encoder_not_ready",
                                                     "movie_status") if k in read})
        if not self.mov.is_file() or self.mov.stat().st_size == 0:
            raise LookError(f"{SELF_RECORD} wrote nothing: {json.dumps(read, default=str)[:300]}")
        mp4 = self.out / f"{self.stem}.mp4"
        ffmpeg = shutil.which("ffmpeg")
        tries = []
        if ffmpeg:
            tries.append([ffmpeg, "-y", "-v", "error", "-i", str(self.mov), "-c", "copy", "-movflags", "+faststart",
                          str(mp4)])
        if shutil.which("avconvert"):
            tries.append(["avconvert", "--source", str(self.mov), "--output", str(mp4), "--preset",
                          "PresetPassthrough", "--replace"])
        for argv in tries:
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                done = subprocess.run(argv, capture_output=True, text=True, timeout=300)
                if done.returncode == 0 and mp4.is_file() and mp4.stat().st_size > 0:
                    break
        else:
            # A QuickTime movie of one HEVC track plays under the .mp4 name too.
            os.replace(self.mov, mp4)
        self.mov.unlink(missing_ok=True)
        # The copy's own windows only (ScreenCaptureKit's currentProcess content): never another app or the desktop.
        self.facts["window"] = True
        try:
            fit_video(mp4)
        except OSError as error:
            raise LookError(f"the recording did not become video.mp4: {error}") from error
        return mp4

    def stop_cua(self) -> Path:
        frame = window_frame(self.pid) if self.pid is not None else None
        # The kit's clip cap (MAX_CLIP_BYTES) is sized for a steps clip, and its stop deletes a clip over it. A look
        # records the whole display from the change going in, often for minutes: its cap is lifted for this stop,
        # and the window cut, then LOOK_VIDEO_MAX_BYTES, bound what comes back.
        kit = self.kit
        capped = getattr(kit, "MAX_CLIP_BYTES", None)
        try:
            if capped is not None:
                kit.MAX_CLIP_BYTES = RAW_VIDEO_MAX_BYTES
            made = self.recorder.stop(self.out)
        except (OSError, RuntimeError) as error:
            raise LookError(f"CuaDriver's recording: {str(error)[:300]}") from error
        finally:
            if capped is not None:
                kit.MAX_CLIP_BYTES = capped
        clip = self.out / made["clip"]
        mp4 = self.out / f"{self.stem}.mp4"
        try:
            os.replace(clip, mp4)
            with contextlib.suppress(OSError):
                clip.parent.rmdir()  # clips/ only when the steps recorded none of their own
            why = cut_to_window(mp4, frame, main_display_points())
            self.facts["window"] = why is None
            if why is not None:
                self.facts["display"] = why
            fit_video(mp4)
        except OSError as error:
            raise LookError(f"the recording did not become video.mp4: {error}") from error
        return mp4


def window_frame(pid: int) -> dict | None:
    """PID's largest on-screen layer-0 window's bounds in points ({X, Y, Width, Height}), or None."""
    script = ('ObjC.import("CoreGraphics");'
              'var list = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo('
              '$.kCGWindowListOptionOnScreenOnly | $.kCGWindowListExcludeDesktopElements, 0))) || [];'
              f'var mine = list.filter(function (w) {{ return w.kCGWindowOwnerPID === {int(pid)}'
              ' && w.kCGWindowLayer === 0 && w.kCGWindowBounds.Width >= 100 && w.kCGWindowBounds.Height >= 60; });'
              'mine.sort(function (a, b) { return b.kCGWindowBounds.Width * b.kCGWindowBounds.Height'
              ' - a.kCGWindowBounds.Width * a.kCGWindowBounds.Height; });'
              'mine.length ? JSON.stringify(mine[0].kCGWindowBounds) : ""')
    try:
        done = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True, text=True,
                              timeout=15)
        frame = json.loads(done.stdout.strip() or "null")
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    keys = ("X", "Y", "Width", "Height")
    if not isinstance(frame, dict) or not all(isinstance(frame.get(k), (int, float)) for k in keys):
        return None
    return {k: float(frame[k]) for k in keys}


def main_display_points() -> tuple[float, float] | None:
    """The main display's size in points (CGDisplayBounds, no grant), or None off macOS."""
    import ctypes
    import ctypes.util

    class Rect(ctypes.Structure):
        _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double), ("w", ctypes.c_double), ("h", ctypes.c_double)]

    found = ctypes.util.find_library("CoreGraphics")
    if not found:
        return None
    try:
        cg = ctypes.CDLL(found)
        cg.CGMainDisplayID.restype = ctypes.c_uint32
        cg.CGDisplayBounds.argtypes = [ctypes.c_uint32]
        cg.CGDisplayBounds.restype = Rect
        rect = cg.CGDisplayBounds(cg.CGMainDisplayID())
    except (OSError, AttributeError):
        return None
    return (rect.w, rect.h) if rect.w > 0 and rect.h > 0 else None


_SWIFT_TOOL_LOCK = threading.Lock()


def swift_tool(source: Path, *flags: str) -> Path:
    """SOURCE (a Swift file beside the engine) compiled once per source digest into the cache (a LookError when it
    does not compile). Callers name SOURCE as a literal join to HERE, quoted path and all: a fleet worker gets only the
    files the engine's text joins to its folder (cmuxterm-hq ci-client.py hot_verify_refs), and a path built from a
    name is not one (2026-11-16: crop-video.swift was left out, and the look's video stayed the whole display)."""
    name = source.stem
    digest = hashlib.sha256(source.read_bytes()).hexdigest()[:16]
    binary = cache_dir() / f"{name}-{digest}"
    if binary.is_file():
        return binary
    with _SWIFT_TOOL_LOCK:
        if binary.is_file():
            return binary
        binary.parent.mkdir(parents=True, exist_ok=True)
        part = binary.with_name(f".{binary.name}.{os.getpid()}.{threading.get_ident()}")
        try:
            done = subprocess.run(["xcrun", "swiftc", "-O", *flags, str(source), "-o", str(part)],
                                  capture_output=True, text=True, timeout=300)
            if done.returncode != 0:
                raise LookError(f"{name} did not compile: {why_failed(done.stderr, 300)}")
            os.replace(part, binary)
        finally:
            part.unlink(missing_ok=True)
    return binary


def window_box(frame: dict | None, display: tuple[float, float] | None) -> tuple[float, float, float, float] | None:
    """FRAME (points) on a main-display video of DISPLAY points as fractions of the video (x, y, width, height from
    the top left), so no probe of its pixels is needed; None when the window is not wholly on the main display."""
    if frame is None or display is None:
        return None
    dw, dh = display
    x, y, w, h = frame["X"], frame["Y"], frame["Width"], frame["Height"]
    if x < 0 or y < 0 or w <= 0 or h <= 0 or x + w > dw + 0.5 or y + h > dh + 0.5:
        return None
    fx, fy = round(x / dw, 6), round(y / dh, 6)
    # A window flush with the right or bottom edge stays inside the video after rounding.
    return fx, fy, round(min(w / dw, 1.0 - fx), 6), round(min(h / dh, 1.0 - fy), 6)


def window_crop(frame: dict | None, display: tuple[float, float] | None) -> str | None:
    """ffmpeg's crop filter for window_box, in the video's own pixels (iw, ih), even sizes for H.264."""
    box = window_box(frame, display)
    if box is None:
        return None
    fx, fy, fw, fh = box
    return (f"crop=trunc(iw*{fw}/2)*2:trunc(ih*{fh}/2)*2:trunc(iw*{fx}/2)*2:trunc(ih*{fy}/2)*2")


def crop_video(mp4: Path, box: tuple[float, float, float, float], scale: float, dest: Path) -> str | None:
    """MP4's BOX (window_box's fractions) at SCALE into DEST through media/crop-video.swift (AVFoundation, on every
    Mac: no display worker has ffmpeg). None when DEST was written; else why not."""
    try:
        tool = swift_tool(HERE / "media/crop-video.swift")
        done = subprocess.run([str(tool), str(mp4), str(dest), *(f"{v:.6f}" for v in box), f"{scale:g}"],
                              capture_output=True, text=True, timeout=660)
    except LookError as error:
        return str(error)
    except (OSError, subprocess.SubprocessError) as error:
        return f"crop-video: {error}"
    if done.returncode == 0 and dest.is_file() and dest.stat().st_size > 0:
        return None
    dest.unlink(missing_ok=True)
    return why_failed(done.stderr or done.stdout, 300) or f"crop-video exited {done.returncode}"


def cut_to_window(mp4: Path, frame: dict | None, display: tuple[float, float] | None) -> str | None:
    """MP4 (the main display) cut to the copy's window in place: ffmpeg when it is here, else AVFoundation
    (crop_video). The rest of the display shows what else runs there (another step's system dialogs), which the
    privacy check withholds the video for. None when cut; else why it stays the display."""
    box = window_box(frame, display)
    if box is None:
        return "the copy's window was not wholly on the main display"
    cut = mp4.with_name(".video-window.mp4")
    ffmpeg = shutil.which("ffmpeg")
    for codec in (["-c:v", "libx264", "-preset", "veryfast", "-crf", "23"], ["-c:v", "h264_videotoolbox", "-b:v", "6M"]) \
            if ffmpeg else ():
        try:
            done = subprocess.run([ffmpeg, "-y", "-v", "error", "-i", str(mp4), "-vf", window_crop(frame, display),
                                   *codec, "-an", "-movflags", "+faststart", str(cut)], capture_output=True, text=True,
                                  timeout=300)
        except (OSError, subprocess.SubprocessError):
            continue
        if done.returncode == 0 and cut.is_file() and cut.stat().st_size > 0:
            os.replace(cut, mp4)
            return None
    why = crop_video(mp4, box, 1.0, cut)
    if why is None:
        os.replace(cut, mp4)
        return None
    cut.unlink(missing_ok=True)
    return f"{'ffmpeg and ' if ffmpeg else ''}AVFoundation could not cut the window out: {why}"


def fit_video(mp4: Path, most: int = LOOK_VIDEO_MAX_BYTES) -> None:
    """MP4 shrunk in place until it is at most MOST bytes (half the size, then a quarter, each at a lower quality);
    a video that still does not fit (ffmpeg, else media/crop-video.swift) is removed with a LookError naming its
    size."""
    size = mp4.stat().st_size
    if size <= most:
        return
    ffmpeg = shutil.which("ffmpeg")
    small = mp4.with_name(".video-small.mp4")
    for scale, crf in ((2, 28), (4, 32)):
        if ffmpeg:
            try:
                done = subprocess.run([ffmpeg, "-y", "-v", "error", "-i", str(mp4), "-vf",
                                       f"scale=trunc(iw/{scale * 2})*2:trunc(ih/{scale * 2})*2", "-c:v", "libx264",
                                       "-preset", "veryfast", "-crf", str(crf), "-an", "-movflags", "+faststart",
                                       str(small)], capture_output=True, text=True, timeout=600)
                made = done.returncode == 0
            except (OSError, subprocess.SubprocessError):
                made = False
        else:
            why = crop_video(mp4, (0.0, 0.0, 1.0, 1.0), 1 / scale, small)
            if why is not None and "did not compile" in why:
                break  # the next pass would only wait on the same compile again
            made = why is None
        if made and small.is_file() and 0 < small.stat().st_size <= most:
            os.replace(small, mp4)
            return
    small.unlink(missing_ok=True)
    mp4.unlink(missing_ok=True)
    raise LookError(f"the video was {size >> 20} MiB, over the {most >> 20} MiB a look brings back, and did not "
                    f"shrink to fit ({'ffmpeg' if ffmpeg else 'AVFoundation'})")


# ---------------------------------------------------------------- the steps


def load_steps(path: str | None, kit) -> list:
    """The click-through: --state's steps (checked by the kit's validator when there is a kit), else the walk."""
    if not path:
        return [dict(step) for step in DEFAULT_WALK]
    data = json.loads(Path(path).read_text())
    if kit is not None:
        return kit.validate(data)
    if isinstance(data, dict) and data.get("fakeHarness"):
        raise Usage("fakeHarness needs the capture kit (--kit)")
    steps = data.get("steps") if isinstance(data, dict) else None
    if not isinstance(steps, list) or not 0 < len(steps) <= MAX_STEPS:
        raise Usage(f"--state {path}: a steps file is {{\"steps\": [...]}} with 1 to {MAX_STEPS} steps")
    for index, step in enumerate(steps):
        kinds = [k for k in STEP_KINDS if isinstance(step, dict) and k in step]
        if len(kinds) != 1:
            raise Usage(f"--state {path}: step {index} needs exactly one of {', '.join(STEP_KINDS)}")
        if kinds[0] == "shot" and not SHOT_NAME.fullmatch(str(step["shot"])):
            raise Usage(f"--state {path}: step {index}'s shot name must match {SHOT_NAME.pattern}")
    return steps


def steps_engine(path: str | None) -> str:
    """The copy's browser.defaultEngine: the steps file's "engine", else webkit. The pr_capture kit's stopgap
    (nightly_steps.py CHROMIUM_UNCAPTURABLE): since cmux#34904 a Chromium-default NEXT nightly turns uncapturable
    10-25 s after launch (`screencapture -l`: "could not create image from window"), so every shot fails."""
    if not path:
        return DEFAULT_ENGINE
    data = json.loads(Path(path).read_text())
    engine = data.get("engine", DEFAULT_ENGINE) if isinstance(data, dict) else DEFAULT_ENGINE
    if engine not in ENGINES:
        raise Usage(f"--state {path}: a steps file's engine is one of {', '.join(ENGINES)}")
    return engine


def set_browser_engine(config: Path, engine: str) -> None:
    """Set browser.defaultEngine in the copy's own settings file (CMUX_NEXT_CONFIG_FILE), keeping the rest. A file
    this cannot read as JSON is left alone and the look stops: overwriting it would drop the copy's settings."""
    data = {}
    if config.exists():
        try:
            data = json.loads(config.read_text())
        except ValueError as error:
            raise LookError(f"the copy's settings file {config} is not plain JSON ({error}); "
                            "not overwriting it to set browser.defaultEngine") from error
        if not isinstance(data, dict):
            raise LookError(f"the copy's settings file {config} is not a JSON object")
    browser = data.get("browser") if isinstance(data.get("browser"), dict) else {}
    data["browser"] = {**browser, "defaultEngine": engine}
    config.parent.mkdir(parents=True, exist_ok=True)
    config.write_text(json.dumps(data, indent=2) + "\n")


def selected_kinds(sock: str) -> list[str]:
    """The kind of each pane's selected tab in the workspaces a visible window shows (snapshot.get)."""
    topology = rpc(sock, "snapshot.get", timeout=10).get("topology") or {}
    shown = {w.get("workspace") for w in topology.get("windows") or [] if isinstance(w, dict) and w.get("visible")}
    kinds = []
    for workspace in topology.get("workspaces") or []:
        if not isinstance(workspace, dict) or workspace.get("id") not in shown:
            continue
        for screen in workspace.get("screens") or []:
            for pane in (screen or {}).get("panes") or []:
                for tab in (pane or {}).get("tabs") or []:
                    if isinstance(tab, dict) and tab.get("id") == (pane or {}).get("selected_tab"):
                        kinds.append(str(tab.get("kind")))
    return kinds


def run_steps(steps: list, pid: int, sock: str, app: Path, out: Path, shoot: Shooter) -> list[dict]:
    """STEPS on the copy, each recorded ({index, kind, name, ok, ms, shot?, answer?}); a failing step is
    recorded and the next one runs (later shots still show what is there)."""
    results = []
    cli = app / "Contents/Resources/bin/cmux"
    for index, step in enumerate(steps):
        kind = next(k for k in STEP_KINDS if k in step)
        entry = {"index": index, "kind": kind, "name": step.get("name") or str(step[kind])[:80]}
        started = time.monotonic()
        answer, ok = None, True
        try:
            if kind == "action":
                params = {"action": step["action"], "focus": True, **({"args": step["args"]} if step.get("args") else {})}
                answer = rpc(sock, "action.run", params)
                ok = "error" not in answer
            elif kind == "rpc":
                answer = control_settings.send(lambda m, p: rpc(sock, m, p), step["rpc"], step.get("params") or {})
                ok = "error" not in answer
            elif kind == "cmux":
                done = subprocess.run([str(cli), "--socket", sock, *map(str, step["cmux"])], capture_output=True,
                                      text=True, timeout=STEP_SECONDS)
                ok, answer = done.returncode == 0, (done.stdout or done.stderr)[-2000:]
            elif kind == "wait":
                time.sleep(min(float(step["wait"]), MAX_WAIT))
            elif kind == "shot":
                path = out / "steps" / f"{step['shot']}.png"
                entry["how"] = shoot(pid, path)
                entry["shot"] = f"steps/{path.name}"
            elif kind == "waitFor":
                want = step["waitFor"]
                limit = min(float(want.get("timeout", 20)), MAX_WAIT)
                until(f"a selected {want.get('selectedTabKind')} tab", limit,
                      lambda: want.get("selectedTabKind") in selected_kinds(sock))
            else:
                ok, answer = False, {"error": f"a {kind} step needs the capture kit (--kit)"}
        except (OSError, ValueError, KeyError, LookError, subprocess.SubprocessError) as error:
            ok, answer = False, {"error": str(error)[:500]}
        if not ok and kind in ("action", "rpc") and still_running(json.dumps(answer, default=str)):
            # The app took the step and is still doing it (action.run answers in_progress after about 2 s), as
            # arrive() already reads it: wait it out and go on. cmux#85486's look (2026-12-16) counted the default
            # walk's Settings this way as failed, and captures-identical threw away the whole look.
            ok, entry["in_progress"] = True, True
            time.sleep(IN_PROGRESS_SETTLE)
        entry["ok"] = ok
        entry["ms"] = round((time.monotonic() - started) * 1000)
        if answer is not None and (step.get("record") or not ok or entry.get("in_progress")):
            entry["answer"] = json.dumps(answer, default=str)[:4000]
        results.append(entry)
    return results


# A kit with no text reader: a shot's "with"/"without" check then fails on its own, naming this path.
NO_OCR = "/nonexistent/ocr"


def kit_ocr(kit, run=subprocess.run) -> str:
    """The kit's text reader (KIT/ocr.swift) compiled once per source version into the cache, as pr-capture's
    ocr_tool does on a mini. A look passed NO_OCR here, so every shot with a "with"/"without" check failed "the
    shot's text was not read: /nonexistent/ocr" (cmux#79121's look, 2026-12-10). NO_OCR when there is no source
    or it does not compile."""
    source = Path(kit.__file__).with_name("ocr.swift")
    if not source.is_file():
        return NO_OCR
    reader = cache_dir() / f"ocr-{hashlib.sha256(source.read_bytes()).hexdigest()[:16]}"
    if os.access(reader, os.X_OK):
        return str(reader)
    reader.parent.mkdir(parents=True, exist_ok=True)
    # Compiled to a private name, then moved: two looks on one worker never run a half-written binary.
    partial = reader.with_name(f"{reader.name}.{os.getpid()}")
    try:
        done = run(["swiftc", "-O", str(source), "-o", str(partial)], capture_output=True, text=True, timeout=600)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"hot-verify: the kit's text reader did not compile: {str(error)[:200]}", file=sys.stderr)
        return NO_OCR
    if done.returncode != 0 or not partial.is_file():
        print(f"hot-verify: the kit's text reader did not compile: exit {done.returncode}: "
              f"{(done.stderr or '').strip()[-300:]}", file=sys.stderr)
        return NO_OCR
    os.replace(partial, reader)
    return str(reader)


CHAT_SEND_RATE_LIMIT = re.compile(r"\brate_limited\b|at most \d+ messages in \d+ seconds", re.I)
CHAT_SEND_RETRY_MAX = 6
CHAT_SEND_RETRY_SLEEP_S = 2.5


def wrap_kit_cli(base_cli, *, sleep=time.sleep, max_retries: int = CHAT_SEND_RETRY_MAX,
                 wait_s: float = CHAT_SEND_RETRY_SLEEP_S):
    """Retry `agents chat send` when the daemon's 10 s burst limit (5 sends / 10 s) refuses a fast history loop.

    agent_message_policy rejects rate-limited sends before storing or delivering anything, so waiting for the
    sliding burst window and retrying is idempotent and prevents multi-turn look flows (e.g. transcript-streaming
    with history: 12) from flaking on fast Macs.
    """
    def wrapped(cli, socket_path, env, args):
        is_chat_send = len(args) >= 3 and list(args[:3]) == ["agents", "chat", "send"]
        for attempt in range(max_retries + 1):
            done = base_cli(cli, socket_path, env, args)
            if not is_chat_send or done.returncode == 0 or attempt >= max_retries:
                return done
            combined = f"{done.stdout or ''}\n{done.stderr or ''}"
            if not CHAT_SEND_RATE_LIMIT.search(combined):
                return done
            sleep(wait_s)
        return done
    return wrapped


def step_failure_note(answer, limit: int = 200) -> str:
    """Concise error summary for a failed flow step, keeping chat turn/show/read errors ahead of long replies."""
    if isinstance(answer, dict):
        diag = []
        for key in ("turn", "turns", "turn_error", "turn_expect", "show_error", "read_error"):
            if key in answer and answer[key] not in (None, ""):
                diag.append(f"{key}={answer[key]}")
        if diag:
            return "; ".join(diag)[:limit]
    return str(answer or "failed")[:limit]


def run_kit_steps(kit, steps: list, pid: int, sock: str, app: Path, out: Path,
                  env: dict | None = None, prepared=None) -> list[dict]:
    """STEPS through the kit's runner (nightly_steps.Steps: pointer, keyboard, chat and recording steps too);
    its shots/ become steps/."""

    class Process:
        def __init__(self, pid: int):
            self.pid = pid

        def poll(self):
            return None if process_runs_any(self.pid) else 0

    # A missing --harness lets the CLI choose a real provider. Check the prepared profile before
    # dispatch, including cleanup steps revalidated separately after each comparison pass.
    for step in steps:
        if "chat" in step:
            profile = prepared.notes.get("fake_harness") if prepared is not None else None
            requested = step["chat"].get("harness")
            if not requested or not isinstance(profile, dict) or profile.get("id") != requested:
                raise LookError("fakeHarness: no matching test agent for chat step")

    runner = kit.Steps(steps, out, kit_ocr(kit), str(Path(kit.__file__).with_name("private-terms.json")))
    if callable(getattr(runner, "cli", None)):
        runner.cli = wrap_kit_cli(runner.cli)
    runner.prepared = prepared
    runner(Process(pid), sock, dict(os.environ) if env is None else env, app, out, {"rendered_at": 0})
    results = json.loads((out / kit.RESULT).read_text()).get("steps") or []
    shots = out / "shots"
    if shots.is_dir():
        (out / "steps").mkdir(exist_ok=True)
        for png in shots.glob("*.png"):
            os.replace(png, out / "steps" / png.name)
        shutil.rmtree(shots, ignore_errors=True)
    for entry in results:
        if str(entry.get("shot", "")).startswith("shots/"):
            entry["shot"] = "steps/" + entry["shot"][len("shots/"):]
    return results


def prepare_kit_home(kit, state: str | None, repo: Path, head: str, side: Side, engine: str,
                     flow_fake=None):
    """Use the capture kit's preflight inside this copy, never the worker account's home.

    Launch Services does not inherit the caller's HOME. Return the exact environment to give both `open --env`
    and Steps, so harness profiles, folder trust and the composer socket name all refer to the same app.
    """
    data = json.loads(Path(state).read_text()) if state else {}
    root = side.dir() / "capture"
    home = root / "home"
    home.mkdir(parents=True, exist_ok=True)
    kit_path = Path(kit.__file__).parent
    files = root / "kit"
    files.mkdir(exist_ok=True)
    fake = kit._load("hot_verify_fake_harness", kit_path / "fake_harness.py")
    # The steps file's fakeHarness, else the look flow's (look_flow.py: a flow's chat runs on the test agent).
    wanted = data.get("fakeHarness") if isinstance(data, dict) and data.get("fakeHarness") else flow_fake
    spec = fake.normalize(wanted)
    if spec is not None:
        # The fake agent also supports HTTP integration tests. A visual scenario must stay offline.
        if spec.get("env", {}).get("FAKE_UPSTREAM_URL") or os.environ.get("FAKE_UPSTREAM_URL"):
            raise LookError("fakeHarness: hot-verify does not allow FAKE_UPSTREAM_URL")
        # The head's test agent speaks the same protocol as the daemon under test. Its data files are versioned
        # alongside it; fake.prepare rejects missing required siblings rather than running a real harness.
        (files / "fake_harness.json").write_text(json.dumps(spec))
        agent_source = git(repo, "show", f"{head}:{fake.AGENT_PATH}")
        (files / "fake_agent.py").write_text(agent_source + "\n")
        folder = fake.AGENT_PATH.rsplit("/", 1)[0]
        # The names come from the agent's own source (the kit's siblings_of), so a data file the head's agent starts
        # reading is carried without a list to keep; an older kit without siblings_of still has its SIBLINGS list.
        # Reading only SIBLINGS failed every chat look once hq#59733 dropped the list (cmux#80864, 2026-12-16).
        siblings_of = getattr(fake, "siblings_of", None)
        for name in siblings_of(agent_source) if callable(siblings_of) else fake.SIBLINGS:
            if git(repo, "cat-file", "-t", f"{head}:{folder}/{name}", check=False) == "blob":
                (files / name).write_text(git(repo, "show", f"{head}:{folder}/{name}") + "\n")
    env = {**os.environ, **side.env(), "HOME": str(home), "CFFIXED_USER_HOME": str(home)}
    # An inherited daemon/socket/config must never point this isolated copy at the caller's session.
    for key in ("ACPMUX_HOME", "ACPMUX_SOCKET", "XDG_CONFIG_HOME"):
        env.pop(key, None)
    # The steps file's "tunables" (Debug Settings values, nightly_steps.check_tunables): the kit writes them into the
    # copy's own override file. Not passed, a look of a Debug Settings look shot the default: cmux#79251's
    # {"sidebar.bottomControls": "accountRow"} look showed the standard corner (2026-12-12).
    tunables = data.get("tunables") if isinstance(data, dict) and isinstance(data.get("tunables"), dict) else None
    prepared = kit.prepare_home(env, "", root, account_home=str(home), kit=kit_path,
                                engine=engine, fake_dir=files, tunables=tunables)
    try:
        if spec is not None and not isinstance(prepared.notes.get("fake_harness"), dict):
            raise LookError(f"fakeHarness: {prepared.notes.get('fake_harness', 'preparation failed')}")
        # Keep the side copy's config path: web-overlay and the app must continue to edit/read one file.
        config = side.env()["CMUX_NEXT_CONFIG_FILE"]
        shutil.copyfile(env["CMUX_NEXT_CONFIG_FILE"], config)
        env["CMUX_NEXT_CONFIG_FILE"] = config
        env["ACPMUX_HOME"] = kit.acpmux_home(env, side.app())[0]
        env["ACPMUX_SOCKET"] = kit.acpmux_socket(env, side.app())
        env["XDG_CONFIG_HOME"] = str(home / ".config")
    except BaseException:
        prepared.finish()
        raise
    return env, prepared


# The app's own arguments for a kit look's copy. A kit look launches the copy shown on a fresh defaults domain, so
# cmux 2.0's first-launch walk opened full screen over the app and every click of the look landed on it (cmux#79121's
# look, 2026-12-10: "Load video" never clicked, every step ok). --skip-onboarding is the app's switch that shows no
# first-run walk (AppEnvironment.launchSteps); a look of the onboarding itself opens it from the palette
# (Immersive Onboarding).
KIT_APP_ARGS = ("--skip-onboarding",)


def kit_launch_args(env: dict) -> list[str]:
    """Only the isolated runtime's explicit settings cross Launch Services, never arbitrary worker variables."""
    keys = ["HOME", "CFFIXED_USER_HOME", "PATH", "CMUX_NEXT_CONFIG_FILE", "ACPMUX_HOME", "ACPMUX_SOCKET",
            "XDG_CONFIG_HOME"]
    if env.get("CMUX_NEXT_DEBUG_TUNABLES_FILE"):  # the steps file's tunables (prepare_kit_home), read at launch
        keys.append("CMUX_NEXT_DEBUG_TUNABLES_FILE")
    return [part for key in keys for part in ("--env", f"{key}={env[key]}")]


def host_world_launch_args(state_path: str | None = None, host_world_env: dict | None = None) -> list[str]:
    """Extract allowlisted Host-World env vars (`CMUX_HOST_WORLD_*`, `CMUX_UI_PROOF_*`) from a `--state` flow JSON
    or a compiled Host-World flow's `host_world_env` mapping."""
    merged: dict[str, object] = {}
    if state_path:
        try:
            data = json.loads(Path(state_path).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            data = None
        raw = data.get("host_world_env") if isinstance(data, dict) else None
        if isinstance(raw, dict):
            merged.update(raw)
    if isinstance(host_world_env, dict):
        merged.update(host_world_env)
    out: list[str] = []
    for key in sorted(merged):
        if isinstance(key, str) and key.startswith(("CMUX_HOST_WORLD_", "CMUX_UI_PROOF_")):
            val = merged[key]
            if isinstance(val, (str, int, float, bool)):
                out.extend(["--env", f"{key}={val}"])
    return out


def finish_kit_home(side: Side, kit_path: str) -> None:
    """A watched copy can outlive this process; stop/remake restores its isolated keychain before removing it."""
    root = side.dir() / "capture"
    if not (root / "keychain/state.json").exists():
        return
    kit = load_kit(kit_path)
    prepared = kit.Prepared()
    prepared.home = str(root / "home")
    prepared.keychain = kit.rig_keychain(Path(kit_path), "", root)
    if prepared.keychain is None:
        raise LookError("the capture kit cannot restore its keychain; keep the copy and restore its kit")
    prepared.finish()
    if not prepared.notes.get("keychain_restored"):
        raise LookError("the capture keychain was not restored; keep the copy and retry stop")


def process_runs_any(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def load_kit(kit: str | None):
    if not kit:
        return None
    path = Path(kit) / "nightly_steps.py"
    if not path.is_file():
        raise Usage(f"--kit {kit} has no nightly_steps.py (cmuxterm-hq build-fleet/pr_capture)")
    spec = importlib.util.spec_from_file_location("pr_capture_nightly_steps", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules["pr_capture_nightly_steps"] = module
    spec.loader.exec_module(module)
    return module


# ---------------------------------------------------------------- the layers


def free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def fetch_json(url: str, timeout: float = 60) -> dict | None:
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "cmux-hot-verify"}),
                                    timeout=timeout) as answer:
            data = json.loads(answer.read())
    except (urllib.error.URLError, OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def fetch_text(url: str) -> str | None:
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "cmux-hot-verify"}),
                                    timeout=30) as answer:
            return answer.read().decode("utf-8", "replace")
    except (urllib.error.URLError, OSError, ValueError):
        return None


_DEFAULT_FETCH_JSON = fetch_json
PUBLISHED_POINTER_SECONDS = 10


def _fetch_pointer_json(url: str) -> dict | None:
    """Fetch a small R2 pointer JSON with a bounded timeout while keeping 1-arg test mocks compatible."""
    if fetch_json is _DEFAULT_FETCH_JSON:
        return fetch_json(url, timeout=PUBLISHED_POINTER_SECONDS)
    return fetch_json(url)


def published_web_pointer_urls(planned: dict) -> list[str]:
    """R2 pointer URLs CI publishes for PLANNED's head, in priority order: PR layer, push head pointer, ref layer."""
    head = planned["head"]
    urls: list[str] = []
    if planned.get("pr"):
        urls.append(f"{WEB_BASE}/pr/{planned['pr']}/latest.json")
    urls.append(f"{WEB_BASE}/head/{head}.json")
    urls.append(f"{WEB_BASE}/ref/{head}/latest.json")
    return urls


def _pointer_abi_ok(pointer: dict | None, app_abi: int | None) -> bool:
    """Whether a published web pointer/manifest's declared ABI fits APP_ABI (None: unchecked)."""
    if app_abi is None or not isinstance(pointer, dict):
        return True
    abi = pointer.get("abi")
    return not (type(abi) is int and abi != app_abi)


def _bundles_abi(bundles: Path) -> int | None:
    """The web ABI declared inside an unpacked published bundles root, or None when absent."""
    for rel in (f"{BUNDLE_PAGES}/web-abi.json", "pages/web-abi.json"):
        try:
            data = json.loads((bundles / rel).read_text())
        except (OSError, ValueError):
            continue
        abi = data.get("abi") if isinstance(data, dict) else None
        if type(abi) is int:
            return abi
    return None


def _side_app_abi(side: "Side") -> int | None:
    """The side copy's web ABI, or None when SIDE has no real app path (e.g. unit-test mocks)."""
    app_fn = getattr(side, "app", None)
    if not callable(app_fn):
        return None
    app_path = app_fn()
    if not isinstance(app_path, (Path, str)):
        return None
    return hot().app_abi(Path(app_path))


def fetch_published_web_pointer(planned: dict, app_abi: int | None = None) -> str | None:
    """The published web key from CI's HTTP pointers alone (no git worktree or blob fetch), checked concurrently.
    When APP_ABI is given, skips any pointer whose declared ABI differs (e.g. a PR merge-commit bundle built after
    feat-cmux-next bumped web-abi.json while the PR head and nightly app are still on the prior ABI)."""
    head = planned["head"]
    urls = published_web_pointer_urls(planned)
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(urls)) as pool:
        answers = list(pool.map(_fetch_pointer_json, urls))
    for url, pointer in zip(urls, answers):
        if not (pointer and pointer.get("head") == head and re.fullmatch(r"[0-9a-f]{64}", str(pointer.get("key")))):
            continue
        if not _pointer_abi_ok(pointer, app_abi):
            log(f"skipping published web pointer {url} for {head[:12]}: bundle ABI {pointer.get('abi')} != app ABI {app_abi}")
            continue
        return pointer["key"]
    return None


def published_web_key(repo: Path, planned: dict, app_abi: int | None = None) -> str | None:
    """The web bundles CI published for exactly the head: a pull request's own layer or CI head/ref pointer
    naming this head, else the head's web source key when that key is published. None when neither is."""
    head = planned["head"]
    pointed = fetch_published_web_pointer(planned, app_abi=app_abi)
    if pointed:
        return pointed
    try:
        key = hot().web_key(repo, head)
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        log(f"no web source key for {head[:12]}: {error}")
        return None
    manifest = _fetch_pointer_json(f"{WEB_BASE}/{key}/manifest.json")
    if not manifest or not _pointer_abi_ok(manifest, app_abi):
        return None
    return key


# What webviews' packages come from: a head whose copy differs needs them installed again (refresh_packages).
WEB_PACKAGES = ["webviews/bun.lock", "webviews/package.json"]


def refresh_packages(tree: Path, before: str, head: str) -> None:
    """web-overlay.sh's start installs webviews' packages only when node_modules is missing, so a pooled tree moved
    from BEFORE to a HEAD whose lockfile differs gets them installed here, or loses node_modules for that start."""
    modules = tree / "webviews/node_modules"
    if not before or before == head or not modules.is_dir():
        return
    if not git(tree, "diff", "--name-only", before, head, "--", *WEB_PACKAGES, check=False):
        return
    if shutil.which("bun"):
        try:
            done = subprocess.run(["bun", "install", "--frozen-lockfile"], cwd=tree / "webviews", capture_output=True,
                                  text=True, timeout=APPLY_SECONDS)
            if done.returncode == 0:
                return
            log(f"bun install for {head[:12]}'s lockfile: {why_exited(done)}; the dev server's start installs anew")
        except (OSError, subprocess.SubprocessError) as error:
            log(f"bun install for {head[:12]}'s lockfile: {error}; the dev server's start installs anew")
    shutil.rmtree(modules, ignore_errors=True)


# How long `git ls-remote` may ask origin for its heads before the local refs answer instead: a loaded machine or
# a slow link held `cmux app try` for GIT_SECONDS (600 s) on this one check.
LS_REMOTE_SECONDS = 20


def pr_commit_on_origin(head: str, pr: object) -> bool:
    """Whether GitHub confirms PR is a same-repository pull request (not a fork) containing HEAD as its head
    or one of its commits. Survives a PR squash-merging (branch deleted) or receiving a follow-up push during
    flow-before without ever trusting a fork commit."""
    if not head or not isinstance(pr, int) or pr <= 0 or not shutil.which("gh"):
        return False
    try:
        done = subprocess.run(
            ["gh", "pr", "view", str(pr), "--repo", "manaflow-ai/cmux", "--json",
             "isCrossRepository,headRefOid,commits"],
            capture_output=True, text=True, timeout=LS_REMOTE_SECONDS,
        )
        view = json.loads(done.stdout) if done.returncode == 0 and done.stdout else {}
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return False
    if view.get("isCrossRepository") is not False:
        return False
    if view.get("headRefOid") == head:
        return True
    commits = view.get("commits")
    if isinstance(commits, list):
        return any(isinstance(c, dict) and c.get("oid") == head for c in commits)
    return False


def origin_heads(repo: Path, head: str, pr: int | None = None) -> list[str]:
    """The commits origin's branches point at. Checks local `refs/remotes/origin/*` first (instant, fork-safe
    because only origin refs and same-repo verified branches live there). Otherwise queries
    `git ls-remote --heads origin` (nonzero exit raises Usage), and when HEAD is still absent (e.g. its PR
    merged and deleted its branch, received a follow-up push during flow-before, or ls-remote timed out),
    checks GitHub PR metadata via pr_commit_on_origin."""
    local_tips = git(repo, "for-each-ref", "--format=%(objectname)", "refs/remotes/origin", check=False).split()
    if head and head in local_tips:
        return local_tips
    remote_tips: list[str] = []
    try:
        remote_tips = git(repo, "ls-remote", "--heads", "origin", timeout=LS_REMOTE_SECONDS).split()
    except subprocess.TimeoutExpired:
        pass
    tips = remote_tips + [t for t in local_tips if t not in remote_tips]
    if head and head not in tips and pr_commit_on_origin(head, pr):
        tips.append(head)
    return tips


def inputs_script(tree: Path) -> Path:
    """The web-bundle-key.py that names TREE's web inputs for its sparse patterns: this engine's own (the base
    branch's, which resolves an import a sparse tree leaves off the disk), else the tree's. A head branched before
    that fix named `web/services/upstreamError` with no .ts, so its look's tree had no such file (cmux#72893)."""
    mine = HERE / "web-bundle-key.py"
    return mine if mine.is_file() else tree / "scripts/cmux-next/web-bundle-key.py"


# What gen-github-refs-wasm.mjs hashes into its `source` key besides the files (its PROFILE, as JSON.stringify writes it).
GITHUB_REFS_PROFILE = {"CARGO_PROFILE_RELEASE_STRIP": "true", "CARGO_PROFILE_RELEASE_OPT_LEVEL": "3"}
# A generator that builds through the cmux-tui workspace, which a look's sparse tree cannot load (cmux#79487 fixed it).
WORKSPACE_BUILD = re.compile(r"""["']--manifest-path["']\s*,\s*join\(\s*tui\s*,\s*["']Cargo\.toml["']\s*\)""")


def github_refs_key(tui: Path) -> str:
    """gen-github-refs-wasm.mjs's sources(): the key its postinstall compares with the file's `source` line."""
    crate = tui / "crates/cmux-github-refs"
    files = [crate / "Cargo.toml", tui / "rust-toolchain.toml"]

    def walk(folder: Path) -> None:
        for entry in sorted(folder.iterdir(), key=lambda e: (e.name.lower(), e.name)):
            if entry.is_dir():
                walk(entry)
            elif entry.name.endswith(".rs"):
                files.append(entry)

    walk(crate / "src")
    digest = hashlib.sha256(json.dumps(GITHUB_REFS_PROFILE, separators=(",", ":")).encode())
    for path in files:
        digest.update(("/" + path.relative_to(tui).as_posix()).encode() + b"\0")
        digest.update(path.read_bytes() + b"\0")
    return digest.hexdigest()[:16]


def seed_github_refs_wasm(tree: Path, run=subprocess.run) -> None:
    """githubRefs.wasm.ts (gitignored, generated) for a head whose generator builds through the cmux-tui workspace:
    in a look's sparse tree cargo cannot load the ~240 member manifests, the --best-effort postinstall only warns, and
    Vite fails on githubRefsStore.ts's import, so the look shot the launch screen (cmux#77990, 2026-12-10). The crate
    has no dependencies: it builds alone from a standalone manifest, and the file gets the key the head's generator
    checks, so its postinstall skips. Best effort: a failure logs and leaves the head's own generator to try."""
    gen = tree / "webviews/scripts/gen-github-refs-wasm.mjs"
    out = tree / "webviews/src/githubRefs.wasm.ts"
    tui = tree / "cmux-tui"
    crate = tui / "crates/cmux-github-refs"
    scratch = None
    try:
        if not gen.is_file() or not WORKSPACE_BUILD.search(gen.read_text()):
            return
        if not (crate / "Cargo.toml").is_file() or not (crate / "src").is_dir():
            return
        key = github_refs_key(tui)
        if out.is_file() and out.read_text().split("\n")[1:2] == [f"// source {key}"]:
            return
        # A regex, not tomllib: a fleet Mac's python3 may predate 3.11.
        root = (tui / "Cargo.toml").read_text() if (tui / "Cargo.toml").is_file() else ""
        edition = (re.search(r'(?m)^edition\s*=\s*"([^"]+)"', root) or [None, "2024"])[1]
        rust = (re.search(r'(?m)^rust-version\s*=\s*"([^"]+)"', root) or [None, "1.91"])[1]
        # Its own folder per look: two looks at once must not wipe or overwrite each other's.
        cache_dir().mkdir(parents=True, exist_ok=True)
        scratch = Path(tempfile.mkdtemp(prefix="github-refs-", dir=cache_dir()))
        shutil.copytree(crate / "src", scratch / "src")
        if (tui / "rust-toolchain.toml").is_file():
            shutil.copy2(tui / "rust-toolchain.toml", scratch / "rust-toolchain.toml")
        (scratch / "Cargo.toml").write_text(
            f'[package]\nname = "cmux-github-refs"\nversion = "0.1.0"\nedition = "{edition}"\n'
            f'rust-version = "{rust}"\npublish = false\n\n[lib]\ncrate-type = ["rlib", "cdylib"]\n\n[workspace]\n')
        # Its own target as well: in a shared one, another look's build of another head could replace the wasm
        # between this build and its read (a no-dependency crate: a fresh build takes seconds).
        target = scratch / "target"
        env = {**os.environ, **GITHUB_REFS_PROFILE, "CARGO_TARGET_DIR": str(target)}
        triple = "wasm32-unknown-unknown"
        if shutil.which("rustup"):
            # The helper reads the installed list first: a target already there reaches no network.
            helper = Path(__file__).resolve().parents[2] / "scripts/lib/rust-targets.sh"
            run(["bash", "-c", 'source "$1" && ensure_rust_targets "$2"', "_", str(helper), triple],
                cwd=scratch, env=env, capture_output=True, text=True, timeout=APPLY_SECONDS)
        done = run(["cargo", "build", "--manifest-path", str(scratch / "Cargo.toml"), "--release", "--target", triple],
                   cwd=scratch, env=env, capture_output=True, text=True, timeout=APPLY_SECONDS)
        if done.returncode != 0:
            log(f"cmux-github-refs on its own: {why_exited(done)}; the head's generator tries its own build")
            return
        wasm = (target / triple / "release/cmux_github_refs.wasm").read_bytes()
        text = ("// Generated by webviews/scripts/gen-github-refs-wasm.mjs from cmux-tui crate cmux-github-refs: "
                "do not edit.\n" + f"// source {key}\n" +
                f'export const GITHUB_REFS_WASM =\n  "{base64.b64encode(wasm).decode()}";\n')
        out.parent.mkdir(parents=True, exist_ok=True)
        (out.parent / f"{out.name}.tmp").write_text(text)
        (out.parent / f"{out.name}.tmp").replace(out)
        log(f"built cmux-github-refs on its own for {out.relative_to(tree)}")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        log(f"cmux-github-refs on its own: {error}; the head's generator tries its own build")
    finally:
        if scratch is not None:
            shutil.rmtree(scratch, ignore_errors=True)


def web_checkout(repo: Path, head: str, scratch: Path, pool: Path | None = None, state: dict | None = None) -> Path:
    """A sparse checkout of HEAD with its webviews and every input its bundles import. POOL (a side's): the tree
    there, moved to HEAD, unless STATE (the side's) says its dev server still serves from it (a run's kept one, a
    --watch look's) or another look of the side holds the pool's lock: then a scratch tree, as before the pool."""
    tree = scratch / "web-tree"
    if pool is not None:
        pooled = pool / "web-tree"
        if pool_serving(state or {}, pooled):
            log(f"the side's dev server still serves {pooled}: {head[:12]} goes to a scratch tree")
        elif not hold_lock(pool / ".lock"):
            log(f"another look of this side holds {pool}: {head[:12]} goes to a scratch tree")
        else:
            tree = pooled
    if tree != scratch / "web-tree" and (tree / ".git").exists():
        # The side's last tree, moved to HEAD: git rewrites only the files that differ, where a new worktree wrote
        # every one of them (a fresh tree per look was the /var/folders churn fseventsd counted, 2026-12-01). -f and
        # clean: the last head's edits to tracked files and its untracked files do not carry over; ignored files
        # stay (node_modules, refreshed below when the lockfile differs; gen-strings' tables, each start rewrites).
        try:
            before = git(tree, "rev-parse", "HEAD", check=False)
            git(tree, "checkout", "-q", "-f", "--detach", head)
            git(tree, "clean", "-q", "-fd")
            refresh_packages(tree, before, head)
        except (Usage, RuntimeError, OSError, subprocess.SubprocessError):
            git(repo, "worktree", "remove", "--force", str(tree), check=False)
            shutil.rmtree(tree, ignore_errors=True)
    if not (tree / ".git").exists():
        tree.parent.mkdir(parents=True, exist_ok=True)
        # A pooled tree whose folder went away (a cache sweep, a killed look) stays registered in REPO, and
        # `worktree add` then refuses it: "is a missing but already registered worktree" (cmux#75271's look on
        # a gui-01 Mac mini, 2026-12-08). Prune the stale record first.
        git(repo, "worktree", "prune", check=False)
        git(repo, "worktree", "add", "-q", "--detach", "--no-checkout", str(tree), head)
        git(tree, "sparse-checkout", "set", "--no-cone", *WEB_SPARSE)
        git(tree, "checkout", "-q", head)
    done = subprocess.run([sys.executable, str(inputs_script(tree)), str(tree), "--inputs"],
                          capture_output=True, text=True, timeout=120)
    if done.returncode != 0:
        raise LookError(f"web-bundle-key.py --inputs: {why_exited(done)}")
    named = done.stdout.split()
    extra = web_sparse_extra(named)
    # Skip rewriting the sparse-checkout index when the worktree's existing patterns already match
    # (git sparse-checkout list takes ~25 ms vs ~2.2 s for a no-op non-cone sparse-checkout set).
    sync_web_sparse(tree, [*WEB_SPARSE, *extra])
    missing_inputs(tree, named)
    seed_github_refs_wasm(tree)
    return tree


def sync_web_sparse(tree: Path, patterns: list[str]) -> bool:
    """Ensure TREE's non-cone sparse-checkout patterns equal PATTERNS. Returns True if git sparse-checkout set ran,
    False if the worktree already held the exact same patterns (skipping a ~2.2s full-index non-cone rescan)."""
    current = git(tree, "sparse-checkout", "list", check=False).splitlines()
    if current == patterns:
        return False
    git(tree, "sparse-checkout", "set", "--no-cone", *patterns)
    return True


def web_sparse_extra(named: list[str]) -> list[str]:
    """Extra non-cone sparse patterns from web-bundle-key.py --inputs not already in WEB_SPARSE.
    Skips bare `webviews` so appending it never undoes WEB_SPARSE's !/webviews/test/ exclusions,
    and keeps `:(glob)...` patterns so globbed inputs outside WEB_SPARSE are checked out too."""
    existing = set(WEB_SPARSE)
    extra: list[str] = []
    for raw in named:
        if raw.startswith(":(glob)"):
            path = raw.removeprefix(":(glob)").strip("/")
        elif raw.startswith(":"):
            continue
        else:
            path = raw.strip("/")
        if not path or path == "webviews":
            continue
        pattern = f"/{path}"
        if pattern in existing or f"{pattern}/" in existing or pattern in extra:
            continue
        extra.append(pattern)
    return extra


def missing_inputs(tree: Path, named: list[str]) -> None:
    """A LookError when an input web-bundle-key.py names is on no disk path of TREE after its sparse patterns: the
    head's dev server would draw Vite's "Failed to resolve import" overlay, and the look shot it as the after
    (cmux#72893, 2026-12-02: `web/services/upstreamError` named without its .ts matched no file, and the PR's
    before/after showed a build error instead of the change). Globs (":(glob)...") and paths git does not track at
    HEAD (a path the key names that no commit has: nothing a sparse pattern could add) are skipped."""
    off_disk = [p for p in (p.rstrip("/") for p in named if not p.startswith(":")) if not (tree / p).exists()]
    if not off_disk:
        return
    tracked = git(tree, "ls-files", "--cached", "--", *off_disk, check=False).splitlines()
    absent = [p for p in off_disk if any(t == p or t.startswith(p + "/") for t in tracked)]
    if absent:
        raise LookError(f"the look's web tree lacks {len(absent)} input(s) its webviews import "
                        f"({', '.join(absent[:4])}): its dev server would show a build error, not the change")


# Besides the bundles' inputs, what webviews/dev-server and vite.config.ts read at start: the markdown viewer's
# shell (plugins.ts), the gallery's fixtures and themes (galleryHost.ts), the looks, and the Swift design tunables.
DEV_SERVER_READS = ["schemas", "Resources/markdown-viewer", "Resources/cmux-themes", "Resources/ghostty/themes",
                    "examples", "Packages/macOS/CmuxNext/Sources/CmuxNextDesign"]


def widen_sparse(tree: Path) -> None:
    """A sparse checkout (wt's default) gets the files its webviews read (web-bundle-key.py --inputs: the string
    catalogs, release-notes highlights, schemas), so its dev server's install and string tables find them: from
    a wt checkout with only /scripts/ and /webviews/, `cmux app try .` stopped at bun's postinstall
    (gen-strings.mjs: ENOENT release-notes/next/highlights, 2026-11-22). Adding is all it does; nothing leaves."""
    if git(tree, "config", "--bool", "core.sparseCheckout", check=False).strip() != "true":
        return
    done = subprocess.run([sys.executable, str(tree / "scripts/cmux-next/web-bundle-key.py"), str(tree), "--inputs"],
                          capture_output=True, text=True, timeout=120)
    if done.returncode != 0:
        raise LookError(f"web-bundle-key.py --inputs: {why_exited(done)}")
    cone = git(tree, "config", "--bool", "core.sparseCheckoutCone", check=False).strip() == "true"
    patterns = []
    for name in [*done.stdout.split(), *DEV_SERVER_READS]:
        name = name.removeprefix(":(glob)").strip("/")
        if cone:  # cone mode takes directories only: the part before the first wildcard, else the file's folder
            glob = re.search(r"[*?\[]", name)
            name = name[:glob.start()].rstrip("/") if glob else (name if (tree / name).is_dir() else str(Path(name).parent))
            if name in ("", "."):
                continue
        entry = name if cone else f"/{name}"
        if name and entry not in patterns:
            patterns.append(entry)
    if not patterns:
        return
    listed = set(git(tree, "sparse-checkout", "list", check=False).split())
    missing = [p for p in patterns if p not in listed]
    if missing:
        log(f"sparse checkout: adding the files its web UI reads ({len(missing)} paths: {' '.join(missing[:4])}...)")
        git(tree, "sparse-checkout", "add", *missing)


def clean_tree_identity(tree: Path) -> str | None:
    """A name for what TREE's web source key reads when TREE is a git checkout with no edit and no untracked file:
    its HEAD, its sparse patterns (a file outside them is not on disk, so not hashed) and the toolchain the key
    names. Two trees with one identity have one key. None when anything is edited or git cannot say."""
    if not (tree / ".git").exists():
        return None
    try:
        head = git(tree, "rev-parse", "--verify", "HEAD^{commit}")
        dirty = git(tree, "status", "--porcelain", "-z", "--untracked-files=normal", "--ignore-submodules=all")
    except (Usage, OSError, subprocess.SubprocessError):
        return None
    if not SHA.fullmatch(head) or dirty:
        return None
    sparse = git(tree, "sparse-checkout", "list", check=False) if git(
        tree, "config", "--bool", "core.sparseCheckout", check=False) == "true" else ""
    named = "\0".join([head, sparse, os.environ.get("CMUX_WEB_BUN_VERSION", ""),
                       os.environ.get("CMUX_WEB_NODE_VERSION", "")])
    return hashlib.sha256(named.encode()).hexdigest()


def tree_source_key(tree: Path, script: Path) -> str | None:
    """TREE's web source key, kept by clean_tree_identity: web-bundle-key.py reads every webviews file to find
    its inputs and hashes them all (about 7-9 s on a loaded fleet Mac, 26 s warm on a lane VM's disk), and a
    repeat `cmux app try dir:` of an unchanged checkout paid that again in its plan and again in its apply
    (team-dev-build-swap 2026-11-28 22:01Z: retry plan 7.3 s, apply 9.1 s against a 5 s budget)."""
    identity = clean_tree_identity(tree)
    kept = cache_dir() / "web-tree-keys" / identity if identity else None
    if kept is not None:
        try:
            value = kept.read_text().strip()
            if re.fullmatch(r"[0-9a-f]{64}", value):
                return value
        except OSError:
            pass
    try:
        done = subprocess.run([sys.executable, str(script), str(tree), "--source"], capture_output=True, text=True,
                              timeout=120)
    except (OSError, subprocess.SubprocessError) as error:
        log(f"no web source key for {tree}: {error}")
        return None
    key = (done.stdout or "").strip()
    if done.returncode != 0 or not re.fullmatch(r"[0-9a-f]{64}", key):
        return None
    if kept is not None:
        try:
            kept.parent.mkdir(parents=True, exist_ok=True)
            fd, tmp = tempfile.mkstemp(dir=kept.parent, prefix=".key.")
            with os.fdopen(fd, "w") as out:
                out.write(key + "\n")
            os.replace(tmp, kept)
        except OSError as error:
            log(f"web source key of {tree} not kept: {error}")
    return key


# How long the head's published key may take to answer before the tree is hashed instead.
HEAD_KEY_SECONDS = 3


def head_web_key(tree: Path) -> str | None:
    """The web source key CI published for TREE's HEAD commit (cmux-next-web-bundle-publish.yml writes
    head/<sha>.json after it publishes a pushed commit's bundles; for a squash merge, its PR's merged layer
    pr/<N>/latest.json too), in one bounded round of fetches, when TREE is that commit
    with no edit (clean_tree_identity) and no toolchain override; else None. web-bundle-key.py --source took 6 s
    and 11 s for two landed feat-cmux-next commits on a Mac (2026-12-07), against the 5 s a dev build has
    end to end (goal team-dev-build-is-swap)."""
    if os.environ.get("CMUX_WEB_BUN_VERSION") or os.environ.get("CMUX_WEB_NODE_VERSION"):
        return None
    if clean_tree_identity(tree) is None:
        return None
    try:
        head = git(tree, "rev-parse", "--verify", "HEAD^{commit}")
    except (Usage, LookError, OSError, subprocess.SubprocessError):
        return None
    if not SHA.fullmatch(head):
        return None
    return pointed_web_key(tree, head)


def pointed_web_key(tree: Path, commit: str) -> str | None:
    """The key CI published for COMMIT: head/COMMIT.json, or for a squash-merged "... (#N)" commit its PR's merged
    layer pr/N/latest.json naming COMMIT as head; both read at once, each bounded. None when CI wrote neither."""
    urls = [f"{WEB_BASE}/head/{commit}.json"]
    # A squash-merged commit ("... (#N)") whose push predates head/<sha>.json (cmux#76849, 2026-12-09 20:34Z), or
    # whose push publish failed, still has its PR's merged layer: the publish workflow writes pr/N/latest.json with
    # head = merge = that commit. team-dev-build-swap 23:40Z 2026-12-09: commit 0a84d075c9db (#78374) had no head
    # pointer, so its re-try hashed the tree (about 5 s) inside an apply of 7.2 s.
    try:
        subject = git(tree, "log", "-1", "--format=%s", commit, check=False).strip()
    except (Usage, LookError, OSError, subprocess.SubprocessError):
        subject = ""
    squashed = re.search(r"\(#(\d+)\)$", subject)
    if squashed:
        urls.append(f"{WEB_BASE}/pr/{squashed.group(1)}/latest.json")
    with concurrent.futures.ThreadPoolExecutor(len(urls)) as pool:
        answers = list(pool.map(lambda url: fetch_json(url, timeout=HEAD_KEY_SECONDS), urls))
    for value in answers:
        key = str((value or {}).get("key"))
        if (value or {}).get("head") == commit and re.fullmatch(r"[0-9a-f]{64}", key):
            return key
    return None


# The web publish workflow, whose push paths name every file a web bundle builds from (web-bundle-key.py INPUTS and
# what webviews sources import outside webviews/; tests/test_web_bundle_key_inputs.sh keeps the list complete).
WEB_PUBLISH_WORKFLOW = ".github/workflows/cmux-next-web-bundle-publish.yml"
# Files under webviews/ that the bundles hash but never ship: no Vite entry imports a test, a benchmark or their
# fixtures, so the bundles built with or without an edit to one are the same files.
UNSHIPPED_WEB = re.compile(r"^webviews/(?:test|tests|bench)/|^webviews/.+\.(?:test|spec|bench)\.[cm]?[jt]sx?$")


def bundle_pathspecs(tree: Path, commit: str) -> list[str]:
    """COMMIT's web publish push paths as git pathspecs (`webviews/**` is `:(glob)webviews/**`), read from git, so
    a sparse TREE without the workflow file reads them too; empty when the workflow is not there or not parsed."""
    text = git(tree, "show", f"{commit}:{WEB_PUBLISH_WORKFLOW}", check=False)
    block = re.search(r"^  push:\n(?:    .*\n)*?    paths:\n((?:      .*\n|[ \t]*\n)+)", text or "", re.M)
    if block is None:
        return []
    paths = []
    for line in block.group(1).splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        listed = re.fullmatch(r'- "([^"!]+)"', line)
        if listed is None:
            return []  # a form this reader does not know (a negation, an unquoted entry): trust nothing
        paths.append(f":(glob){listed.group(1)}")
    return paths


def unshipped_edit_key(tree: Path) -> str | None:
    """The published key of the newest first-parent ancestor of TREE's HEAD that changed a bundle input, when TREE
    differs from it in no bundle input but tests, benchmarks and their fixtures (UNSHIPPED_WEB), edits and
    untracked files included: its bundles are byte for byte the ones TREE builds. Else None. CI writes head/<sha>.json
    only for a push that changes a bundle input, so the Nightly's own commit has none; and an edit to a webviews
    benchmark fixture changes the source key though no bundle changes. Both took the cold path: hash the tree
    (about 5 s), find no manifest, start a dev server and wait for it to serve the agent pane (team-dev-build-swap
    probe run 48491866490, 2026-12-10: apply 18.5 s of its 19.3 s for a fixture edit on the Nightly's commit)."""
    if os.environ.get("CMUX_WEB_BUN_VERSION") or os.environ.get("CMUX_WEB_NODE_VERSION"):
        return None
    if not (tree / ".git").exists():
        return None
    try:
        head = git(tree, "rev-parse", "--verify", "HEAD^{commit}")
        if not SHA.fullmatch(head):
            return None
        specs = bundle_pathspecs(tree, head)
        if not specs:
            return None
        base = git(tree, "log", "--first-parent", "-1", "--format=%H", head, "--", *specs)
        if not SHA.fullmatch(base):
            return None
        changed = git(tree, "diff", "--name-only", "-z", base, "--", *specs).split("\0")
        untracked = git(tree, "ls-files", "-z", "--others", "--exclude-standard", "--", *specs).split("\0")
    except (Usage, LookError, OSError, subprocess.SubprocessError):
        return None
    if any(path and not UNSHIPPED_WEB.search(path) for path in changed + untracked):
        return None
    return pointed_web_key(tree, base)


CHEAP_UNREAD = object()


def published_tree_key(tree: Path) -> str | None:
    """TREE's published key from CI's pointers alone (head_web_key, then unshipped_edit_key): a few git reads and
    one bounded round of fetches, never a hash of the tree. None when neither pointer names it."""
    return head_web_key(tree) or unshipped_edit_key(tree)


def tree_web_key(tree: Path, cheap: object = CHEAP_UNREAD) -> str | None:
    """TREE's web source key as it is on disk, edits and untracked files included (web-bundle-key.py hashes
    every file git sees under the bundle inputs), when CI published bundles for exactly that key; else None.
    A clean checkout of a commit CI published reads its key from head/<sha>.json instead (head_web_key): that
    pointer is written only after the bundles are. A tree that differs from its last published bundle-input commit
    only in tests, benchmarks and fixtures reads that commit's (unshipped_edit_key). CHEAP: what
    published_tree_key already read for TREE (WebPrefetch), so it is not read twice."""
    script = tree / "scripts/cmux-next/web-bundle-key.py"
    if not script.is_file():
        return None
    published = published_tree_key(tree) if cheap is CHEAP_UNREAD else cheap
    if published:
        return published
    key = tree_source_key(tree, script)
    if key is None:
        return None
    return key if fetch_json(f"{WEB_BASE}/{key}/manifest.json") else None


WEB_KEY = re.compile(r"[0-9a-f]{64}")
WEB_ARCHIVE = re.compile(r"web-bundles-[0-9a-f]{64}\.tar\.gz")
FETCH_TRIES = 3


def bundle_archive_module():
    """web-bundle-archive.py, loaded once: its unpack refuses a member outside the destination or not a file."""
    spec = importlib.util.spec_from_file_location("web_bundle_archive", HERE / "web-bundle-archive.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def fetch_bundles(key: str) -> Path:
    """The published bundles of KEY, unpacked once into the cache: a key names its inputs' content, so a later
    try of the same web takes them with no download. Fetched in this process, as fetch-web-bundles.sh does
    (manifest, archive checked against its sha256, web-bundle-archive.py unpack), with no bash, curl, shasum or
    python started: those spawns were about 1 s of the 1.85-5.1 s fetch-web-bundles.sh took for one 22 MB key on
    a Mac (2026-12-13), whose archive itself downloads in 0.3-0.7 s (team-dev-build-swap row of probe run
    49038764636: apply 3.4 s)."""
    bundles = cache_dir() / "web-bundles" / key
    if (bundles / ".manifest.json").is_file():
        return bundles
    if not WEB_KEY.fullmatch(key):
        raise LookError(f"fetch bundles: bad key {key[:80]!r}")
    if bundles.exists():
        raise LookError(f"fetch bundles: refusing to replace {bundles} (not a directory a fetch wrote)")
    bundles.parent.mkdir(parents=True, exist_ok=True)
    base = f"{WEB_BASE}/{key}"
    manifest_bytes = fetch_bytes(f"{base}/manifest.json", key, timeout=60)
    try:
        manifest = json.loads(manifest_bytes)
    except ValueError as error:
        raise LookError(f"fetch bundles {key[:12]}: manifest is not JSON: {error}") from None
    if not isinstance(manifest, dict) or manifest.get("schema") != 1:
        raise LookError(f"fetch bundles {key[:12]}: manifest schema is not 1")
    archive, sha = manifest.get("archive"), manifest.get("sha256")
    if manifest.get("key") != key:
        raise LookError(f"fetch bundles: manifest names key {str(manifest.get('key'))[:80]}, not {key}")
    if not (isinstance(archive, str) and WEB_ARCHIVE.fullmatch(archive) and isinstance(sha, str)
            and WEB_KEY.fullmatch(sha)):
        raise LookError(f"fetch bundles {key[:12]}: bad manifest entry {str(archive)[:100]} {str(sha)[:80]}")
    stage = Path(tempfile.mkdtemp(prefix=".web-bundles.", dir=bundles.parent))
    try:
        packed = stage.parent / f"{stage.name}.tar.gz"
        try:
            actual = download_hashed(f"{base}/{archive}", packed)
            if actual != sha:
                raise LookError(f"fetch bundles: {archive} has sha256 {actual}, the manifest says {sha}")
            try:
                bundle_archive_module().unpack(str(packed), str(stage))
            except SystemExit as refused:
                raise LookError(f"fetch bundles {key[:12]}: {refused}") from None
        finally:
            packed.unlink(missing_ok=True)
        (stage / ".manifest.json").write_bytes(manifest_bytes)
        try:
            stage.rename(bundles)
        except OSError:
            # Another try fetched the same key first: its bundles are these bytes (a key names its content).
            if not (bundles / ".manifest.json").is_file():
                raise
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    return bundles


def fetch_bytes(url: str, key: str, timeout: float) -> bytes:
    """URL's body, tried FETCH_TRIES times; a 404 says CI published no bundles for KEY."""
    last = None
    for attempt in range(FETCH_TRIES):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "cmux-hot-verify"}),
                                        timeout=timeout) as answer:
                return answer.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                raise LookError(f"fetch bundles: no bundle published for key {key} ({url}: HTTP 404)") from None
            last = f"HTTP {error.code}"
        except (urllib.error.URLError, OSError) as error:
            last = str(error)[:200]
        if attempt + 1 < FETCH_TRIES:
            time.sleep(0.5 * (attempt + 1))
    raise LookError(f"fetch bundles: {url} failed: {last}")


def download_hashed(url: str, out: Path) -> str:
    """URL streamed into OUT, hashed as it arrives (no second read of the archive): its sha256."""
    last = None
    for attempt in range(FETCH_TRIES):
        digest = hashlib.sha256()
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "cmux-hot-verify"}),
                                        timeout=60) as answer, open(out, "wb") as sink:
                for chunk in iter(lambda: answer.read(1 << 20), b""):
                    digest.update(chunk)
                    sink.write(chunk)
            return digest.hexdigest()
        except urllib.error.HTTPError as error:
            last = f"HTTP {error.code}"
        except (urllib.error.URLError, OSError) as error:
            last = str(error)[:200]
        if attempt + 1 < FETCH_TRIES:
            time.sleep(0.5 * (attempt + 1))
    raise LookError(f"fetch bundles: archive download failed: {last}")


class WebPrefetch:
    """A run's web, looked up and fetched beside its plan and side phases: the checkout's published key from CI's
    pointers (published_tree_key) and that key's bundles (fetch_bundles), in a thread started before the plan. The
    apply then waits only for what is left. In the team-dev-build-swap row of probe run 49038764636 the apply
    of a landed web-only commit took 3.4 s, the key and the fetch in turn after a 0.7 s plan (2026-12-12)."""

    def __init__(self, tree: Path | None):
        self.tree = tree
        self.key: str | None = None
        self.bundles: Path | None = None
        self.error: BaseException | None = None
        self.steps_ms: dict[str, int] = {}
        self.thread = None
        if tree is not None:
            self.thread = threading.Thread(target=self._run, name="web-prefetch", daemon=True)
            self.thread.start()

    def _run(self) -> None:
        began = time.monotonic()
        try:
            self.key = published_tree_key(self.tree)
            self.steps_ms["key"] = round((time.monotonic() - began) * 1000)
            if self.key:
                fetched = time.monotonic()
                self.bundles = fetch_bundles(self.key)
                self.steps_ms["fetch"] = round((time.monotonic() - fetched) * 1000)
        except BaseException as error:  # noqa: BLE001 - kept for the apply, which fetches again
            self.error = error

    def take(self, tree: Path | None) -> "WebPrefetch | None":
        """This prefetch, once done, when it read TREE; else None (the apply reads the key itself)."""
        if self.thread is None or tree is None or Path(tree).resolve() != Path(self.tree).resolve():
            return None
        waited = time.monotonic()
        self.thread.join(APPLY_SECONDS)
        self.steps_ms["waited"] = round((time.monotonic() - waited) * 1000)
        return None if self.thread.is_alive() else self


class LookWebPrefetch:
    """For a non-checkout look (pr:N, sha:SHA), resolve CI's published web pointer and unpack its bundle tarball in
    a background thread while `side`, `before`, and `flow-before` run. Uses HTTP pointers + bundle cache only (zero
    git calls on REPO), so it never contends with the look's checkout or app window."""

    def __init__(self, planned: dict | None, app_abi: int | None = None):
        self.planned = dict(planned) if isinstance(planned, dict) else None
        self.head = (self.planned or {}).get("head")
        self.app_abi = app_abi
        self.key: str | None = None
        self.bundles: Path | None = None
        self.steps_ms: dict[str, int] = {}
        self.error: str | None = None
        self.thread: threading.Thread | None = None
        if self.planned and self.head:
            self.thread = threading.Thread(target=self._run, name="look-web-prefetch", daemon=True)
            self.thread.start()

    def _run(self) -> None:
        try:
            clock = time.monotonic()
            self.key = fetch_published_web_pointer(self.planned, app_abi=self.app_abi)
            self.steps_ms["key"] = round((time.monotonic() - clock) * 1000)
            if self.key:
                clock = time.monotonic()
                self.bundles = fetch_bundles(self.key)
                self.steps_ms["fetch"] = round((time.monotonic() - clock) * 1000)
        except BaseException as error:
            self.error = str(error)

    def take(self, head: str | None) -> "LookWebPrefetch | None":
        """Wait for this prefetch and return it when it matches HEAD; else None."""
        if self.thread is None or head is None or self.head != head:
            return None
        clock = time.monotonic()
        self.thread.join()
        self.steps_ms["waited"] = round((time.monotonic() - clock) * 1000)
        return self


def prefetch_source_tree(source: str) -> Path | None:
    """The checkout a `dir:` source names, for WebPrefetch; None for any other source or a path git can't place."""
    try:
        return resolve_tree({}, source)
    except (Usage, LookError, OSError, subprocess.SubprocessError):
        return None


def start_dev_server_behind(tree: Path, side: Side, env: dict) -> int | None:
    """A dev server of TREE, started without waiting for it: the copy already shows TREE's web from its
    published bundles, and once the server answers it wins over them (web-overlay.sh), so later edits under
    webviews/ hot reload as before. Its pid of the starting script, or None with no bun here."""
    if not shutil.which("bun"):
        return None
    side.remember(dev_server=True)
    logged = cache_dir() / f"dev-server-start-{side.name}.log"
    logged.parent.mkdir(parents=True, exist_ok=True)
    with open(logged, "w") as out:
        started = subprocess.Popen(["bash", str(HERE / "web-overlay.sh"), "server", "--local", "--worktree", str(tree),
                                    "--port", str(free_port())], env=env, stdin=subprocess.DEVNULL, stdout=out,
                                   stderr=subprocess.STDOUT, start_new_session=True)
    side.remember(dev_server_starter_pid=started.pid)
    return started.pid


def squash_landed(repo: Path, pr: object, *, refresh: bool = False) -> bool:
    """Whether pull request PR is on feat-cmux-next as a squash merge: a first-parent commit whose subject ends
    "(#PR)", which only cmux's writers can put there. A squash-merged head is an ancestor of nothing and its
    branch is deleted, yet refs/pull/PR/head (what the look fetched) keeps it: it is landed code, not a fork's
    (cmux#62289, 2026-11-27: "19e26fb953a4 is on no branch of origin", the look kept only the default scene).
    When REFRESH is true and the local base tip predates a merge that happened during flow-before, fetch the
    base branch tip once and re-check recent first-parent commits on FETCH_HEAD."""
    if not isinstance(pr, int) or pr <= 0:
        return False
    suffix = f"(#{pr})"
    tip = base_tip(repo)
    listed = subprocess.run(["git", "-C", str(repo), "log", "--first-parent", "--format=%s", "-F",
                             f"--grep={suffix}", tip], capture_output=True, text=True)
    if listed.returncode == 0 and any(line.rstrip().endswith(suffix) for line in listed.stdout.splitlines()):
        return True
    if refresh and tip.startswith("origin/"):
        branch = tip[len("origin/"):]
        try:
            fetched = subprocess.run(["git", "-C", str(repo), "fetch", "--no-tags", "origin", branch],
                                     capture_output=True, text=True, timeout=LS_REMOTE_SECONDS)
            if fetched.returncode == 0:
                fresh = subprocess.run(["git", "-C", str(repo), "log", "--first-parent", "-n", "200",
                                        "--format=%s", "-F", f"--grep={suffix}", "FETCH_HEAD"],
                                       capture_output=True, text=True)
                return fresh.returncode == 0 and any(
                    line.rstrip().endswith(suffix) for line in fresh.stdout.splitlines()
                )
        except (OSError, subprocess.TimeoutExpired):
            pass
    return False


def kept_web(tree_dir: Path, planned: dict, kept: dict | None) -> tuple[str | None, dict | None]:
    """The head's tree id, and KEPT (the reused copy's last web apply, side state `web_applied`) when it put in
    published bundles of this same tree: the copy already serves them, so a repeat try of an unchanged checkout
    neither hashes the tree for its key again nor copies the bundles in again (goal team-dev-build-is-swap:
    probe run 46182881121's repeat try read apply 9.1 s of its 19.3 s, for the bundles phase A put in)."""
    try:
        tree = git(tree_dir, "rev-parse", f"{planned['head']}^{{tree}}", check=False).strip() or None
    except (LookError, OSError, subprocess.SubprocessError):
        tree = None
    if tree and isinstance(kept, dict) and kept.get("how") == "published bundles" and kept.get("tree") == tree \
            and isinstance(kept.get("key"), str):
        return tree, kept
    return tree, None


def apply_web(repo: Path, planned: dict, src_tree: Path | None, side: Side, scratch: Path,
              settle: bool = True, page_log: look_page_log.Sink | None = None, kept: dict | None = None,
              prefetch: WebPrefetch | None = None) -> dict:
    """The head's web into the copy: published bundles as its overlay, else a dev server of the head. web-overlay.sh
    server returns once the server answers the agent pane. A look (SETTLE, whose after shot follows) then waits for
    the copy's window to repaint (Repaint, in look); a run takes no shot, so it waits for nothing more (cmux app
    try .: about 10 of its 11.7-14.9 s edit_to_live were a fixed wait here, 2026-11-18)."""
    env = {**os.environ, **side.env()}
    head = planned["head"]
    # A run (no settle) of a checkout whose web, as it is on disk, CI already published (a pushed branch, an
    # unedited clone) takes those bundles: no cold dev server stands between the command and a live copy. Its
    # dev server still starts, behind them. A look of a checkout keeps its dev server first, as before.
    # KEPT (a run's reused copy only): the copy's overlay already holds this tree's bundles, so only the dev server
    # behind them starts again (Side.stop turned the last one off, which left the overlay in place).
    tree, same = (None, None) if settle or src_tree is None else kept_web(src_tree, planned, kept)
    if same is not None:
        applied = {"how": "published bundles", "key": same["key"], "reused": "the copy holds this tree's bundles"}
        applied["dev_server_starter_pid"] = start_dev_server_behind(src_tree, side, env)
        return applied
    # PREFETCH (a run's): the key and bundles a thread read beside the plan (WebPrefetch); steps_ms says where the
    # apply's time went (key, fetch, install; waited: for the prefetch).
    steps: dict[str, int] = {}
    ready = None
    if prefetch is not None:
        if src_tree is None and isinstance(prefetch, LookWebPrefetch):
            ready = prefetch.take(head)
        elif not settle:
            ready = prefetch.take(src_tree)
    if ready is not None:
        steps.update(ready.steps_ms)
    app_abi = _side_app_abi(side)
    clock = time.monotonic()
    if src_tree is None:
        if ready is not None and ready.error is None and ready.key and (app_abi is None or ready.app_abi == app_abi):
            key = ready.key
        else:
            key = published_web_key(repo, planned, app_abi=app_abi) if app_abi is not None else published_web_key(repo, planned)
    elif settle:
        key = None
    elif ready is not None and ready.error is None:
        key = tree_web_key(src_tree, cheap=ready.key)
    else:
        key = tree_web_key(src_tree)
    if ready is None or ready.error is not None or key != ready.key:
        steps["key"] = round((time.monotonic() - clock) * 1000)
    if not settle and src_tree is not None:
        side.remember(web_applied=None)  # until this apply finishes, the copy holds no known tree's bundles
    bundles = None
    if key:
        clock = time.monotonic()
        if ready is not None and ready.key == key and ready.bundles is not None:
            bundles = ready.bundles
        else:
            bundles = fetch_bundles(key)
            steps["fetch"] = round((time.monotonic() - clock) * 1000)
        bundle_abi = _bundles_abi(bundles) if app_abi is not None and isinstance(bundles, Path) else None
        if app_abi is not None and bundle_abi is not None and bundle_abi != app_abi:
            log(f"published web bundles {key[:12]} have web ABI {bundle_abi}, app has {app_abi}; "
                "falling back to local dev server")
            key = None
            bundles = None
    if key and bundles is not None:
        if page_log is not None:
            # PAGE_LOG (a look's): its sink is the copy's server before the bundles go in, and the bundles carry its
            # probe, so the first load of the head's pane already reports (look_page_log.py).
            page_log.start()
            served = subprocess.run(["bash", str(HERE / "web-overlay.sh"), "server", page_log.url], env=env,
                                    capture_output=True, text=True, timeout=60)
            if served.returncode != 0:
                raise LookError(f"web-overlay.sh server {page_log.url}: {why_exited(served)}")
            bundles = look_page_log.stage(bundles, scratch / "page-log-bundles")
        clock = time.monotonic()
        done = subprocess.run(["bash", str(HERE / "web-overlay.sh"), "install", str(bundles), "--commit", head], env=env,
                              capture_output=True, text=True, timeout=300)
        if done.returncode != 0:
            raise LookError(f"web-overlay.sh install: {why_exited(done)}")
        steps["install"] = round((time.monotonic() - clock) * 1000)
        applied = {"how": "published bundles", "key": key, "steps_ms": steps}
        if page_log is not None:
            applied["page_log"] = page_log.url
        if not settle and src_tree is not None and tree:
            side.remember(web_applied={"how": "published bundles", "key": key, "tree": tree})
        if src_tree is not None:
            applied["dev_server_starter_pid"] = start_dev_server_behind(src_tree, side, env)
        return applied
    if not shutil.which("bun"):
        raise LookError("no web bundles are published for the head and no bun here serves its webviews")
    tree = src_tree
    if tree is not None:
        widen_sparse(tree)
    if tree is None:
        # A dev server runs the head's own code here: only a head on a branch of origin or already merged.
        if planned.get("origin_verified") is not True:
            origin_query_failed = False
            try:
                tips = origin_heads(repo, head, planned.get("pr"))
            except Usage:
                origin_query_failed = True
                tips = []
            merged = subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", head, base_tip(repo)],
                                    capture_output=True).returncode == 0
            if head not in tips and not merged:
                merged = squash_landed(repo, planned.get("pr"), refresh=not origin_query_failed)
            if head not in tips and not merged:
                if origin_query_failed:
                    raise LookError(f"could not list origin branches to verify {head[:12]} for local dev server execution")
                raise LookError(f"{head[:12]} is on no branch of origin (a fork?): its dev server would run its code here")
        tree = web_checkout(repo, head, scratch, cache_dir() / "web-trees" / side.name, side.state())
        side.remember(worktree=str(tree), repo=str(repo))
    # A run's reused copy: the dev server the last run started for this checkout is still up (Side.stop kept it),
    # so web-overlay.sh finds it already running and only points the copy at it again.
    port = None if settle or src_tree is None else kept_dev_server(side.state(), tree, head)
    reused = port is not None
    if port is None:
        port = free_port()
    side.remember(dev_server=True)
    done = subprocess.run(["bash", str(HERE / "web-overlay.sh"), "server", "--local", "--worktree", str(tree), "--port",
                           str(port)], env=env, capture_output=True, text=True, timeout=APPLY_SECONDS)
    if done.returncode != 0:
        raise LookError(f"web-overlay.sh server --local: {why_exited(done)}")
    # Every server, a look's too: a --watch look's server outlives it, and the next look of this side must see that
    # it still serves the pooled tree (web_checkout) and which head it serves (kept_dev_server).
    side.remember(dev_server_tree=str(tree), dev_server_port=port, dev_server_head=head)
    return {"how": "dev server", "port": port, **({"reused": "the last run's dev server of this checkout"} if reused else {})}


def apply_ffi_baseline(rules: Path, planned: dict, side: Side) -> dict:
    """The app FFI release the change forked on, into the copy before it first opens (hot-apply.py apply --branch
    --parts ffi on a copy that is not running: the library is swapped and the copy is not opened). The before shots
    then show the app on that release, and the head's daemon fits it."""
    argv = [sys.executable, str(rules / "scripts/cmux-next/hot-apply.py"), "apply", planned["head"], "--branch",
            "--parts", "ffi", "--app", str(side.app()), "--repo", str(rules)]
    env = {**os.environ, "CMUX_HOT_APPLY_STATE_DIR": str(side.dir() / "hot-apply")}
    done = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=APPLY_SECONDS)
    if done.returncode != 0:
        raise LookError(f"hot-apply.py apply --parts ffi exited {done.returncode}: {hot_apply_why(done)}")
    receipt = {}
    with contextlib.suppress(ValueError, IndexError):
        receipt = json.loads(done.stdout.strip().splitlines()[-1])
    return {"release": planned["ffi_baseline"].get("release"), "phases": receipt.get("phases"),
            "applied": receipt.get("applied")}


# A local `cargo build --release -p cmux-tui` on an M-series mini (2026-11-18): cold (no target/release) and warm.
CARGO_COLD_S, CARGO_WARM_S = 628, 261


def cargo_note(key: str | None, src_tree: Path) -> str:
    """What a run says before a local cargo build of the tree's daemon starts: that it builds, about how long, and
    the fleet route instead."""
    warm = (src_tree / "cmux-tui/target/release/cmux-tui").is_file()
    seconds = CARGO_WARM_S if warm else CARGO_COLD_S
    tree = f"cmux-tui tree {key[:12]}" if key else "the cmux-tui tree"
    return (f"no published build of {tree}: building the daemon here with cargo, about {round(seconds / 60)} min "
            f"({'warm' if warm else 'cold: no cmux-tui/target/release yet'}). Instead of waiting: commit and push, "
            "and CI publishes the tree's daemon for the next run to take; or build the app with it on the fleet, "
            "`cmux-ci build cmux --ref SHA`")


# What ghostty-vt-sys's build script prints when no Zig of the pinned series is on this Mac (build_support.rs
# pin_unmet_message), and the bound on installing one. The team-dev-build-swap probe's 2026-11-29 01:37Z row died
# on it: the head's cmux-tui tree was not published yet, app try built it here, and the probe Mac had no Zig 0.17.
ZIG_PIN_UNMET = ("no zig of that series was found", "Install it with `ZIG_FORCE_LOCAL_INSTALL=1")
ZIG_PROVISION_S = 900


def zig_pin_unmet(stderr: str) -> bool:
    return any(marker in (stderr or "") for marker in ZIG_PIN_UNMET)


def provision_zig(src_tree: Path, run=None) -> float:
    """The tree's pinned Zig installed under ~/.local/zig-ci, the command ghostty-vt-sys's error names (build.rs
    looks there itself, so the retried build finds it with no env). Kept between runs: a second call answers
    "already installed". Returns the seconds it took; raises LookError when it fails or passes its bound."""
    run = run or subprocess.run
    script = src_tree / "scripts/install-zig-ci.sh"
    if not script.is_file():
        raise LookError(f"no Zig of the pinned series on this Mac, and {script} is missing to install one")
    env = {key: value for key, value in os.environ.items() if key not in ("GITHUB_ENV", "GITHUB_PATH")}
    env.update(ZIG_FORCE_LOCAL_INSTALL="1", ZIG_INSTALL_ROOT=str(Path.home() / ".local/zig-ci"),
               GHOSTTY_ZIG_SOURCE="ghostty-next")
    log("no Zig of the pinned series here: installing it under ~/.local/zig-ci (scripts/install-zig-ci.sh), once")
    started = time.monotonic()
    try:
        done = run(["bash", str(script)], cwd=str(src_tree), env=env, capture_output=True, text=True,
                   timeout=ZIG_PROVISION_S)
    except subprocess.TimeoutExpired:
        raise LookError(f"installing the pinned Zig ran past {ZIG_PROVISION_S} s (scripts/install-zig-ci.sh)")
    if done.returncode != 0:
        raise LookError(f"scripts/install-zig-ci.sh exited {done.returncode}: "
                        f"{why_failed(done.stderr or done.stdout, 300)}")
    return round(time.monotonic() - started, 3)


def _cargo_build_env() -> dict[str, str]:
    lib_dir = str(Path(__file__).resolve().parents[1] / "lib")
    if lib_dir not in sys.path:
        sys.path.insert(0, lib_dir)
    try:
        import rust_cache_env
        return rust_cache_env.apply_rust_cache_env(os.environ)
    except Exception:
        return dict(os.environ)


def cargo_build_daemon(src_tree: Path, run=None) -> tuple[Path, float | None]:
    """cmux-tui built here with cargo. A build that stops for want of the pinned Zig installs it (provision_zig) and
    builds once more, so a person's first rust app try on a fresh Mac does not end at "install Zig". Returns the
    binary and the seconds the Zig install took (None when none was needed)."""
    run = run or subprocess.run
    argv = ["cargo", "build", "--release", "-p", "cmux-tui", "--bin", "cmux-tui"]
    env = _cargo_build_env()
    done = run(argv, cwd=src_tree / "cmux-tui", env=env, capture_output=True, text=True, timeout=3600)
    zig_s = None
    if done.returncode != 0 and zig_pin_unmet(done.stderr):
        zig_s = provision_zig(src_tree, run=run)
        done = run(argv, cwd=src_tree / "cmux-tui", env=env, capture_output=True, text=True, timeout=3600)
    if done.returncode != 0:
        raise LookError(f"cargo build cmux-tui: {why_failed(done.stderr, 300)}")
    return src_tree / "cmux-tui/target/release/cmux-tui", zig_s


# The copy's acpmux daemons take the change too. bin/acpmux is the same file as bin/cmux, but a running daemon keeps
# the build it mapped until it restarts: without this, a look at an acpmux change showed the old daemon (the
# hot-swap end to end test, 2026-11-21). hot-apply restarts only a daemon whose chats resume and whose launch
# environment it can read, and names every other one in its receipt (acpmux_left_on_old_build).
RESTART_ACPMUX = ("--restart-acpmux",)


# The change applied onto the app's commit (plan daemon_from) is a commit made here, which CI never saw, so no
# daemon was ever published for its tree: every `cmux app try .` of a PR whose fork is behind the NIGHTLY ended at
# "is not published: build that commit's cmux-tui and pass it as --rust-binary", and an agent host, which may not
# build, had no way on (#81136 on an agent Mac, 2026-12-12). The tree goes to CI's own publisher instead: the same
# tree under a commit with the caller's git identity (the plan's commit carries a placeholder one that push guards
# refuse), pushed to a scratch/ branch (no push build runs there), the cmux-tui artifacts workflow dispatched on it,
# and the run waits for the tree's completion.json, after which the published path below takes it as for any tree.
# The tree key is of the tree, not the commit, so the key the plan named is the key that gets published.
ONTO_PUBLISH_WORKFLOW = "cmux-tui-artifacts.yml"
ONTO_PUBLISH_REPO = "manaflow-ai/cmux"
ONTO_PUBLISH_WAIT_S = int(os.environ.get("CMUX_APP_TRY_ONTO_PUBLISH_S") or 3600)
ONTO_PUBLISH_POLL_S = 30


def publish_onto_tree(rules: Path, onto: str, key: str, run=None, published=None, sleep=time.sleep,
                      clock=time.monotonic) -> str:
    """Have CI publish the daemon of tree KEY (ONTO's tree) and wait until it is published. Returns the scratch
    branch it pushed. Raises LookError, naming what failed, when a step fails or the wait passes its bound."""
    run = run or subprocess.run
    published = published or (lambda k: hot().published(k))
    def step(argv: list[str], what: str, env: dict | None = None) -> str:
        try:
            done = run(argv, cwd=str(rules), capture_output=True, text=True, timeout=300, env=env)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise LookError(f"the daemon of the change applied onto the app's commit ({onto[:12]}) is not "
                            f"published, and {what} failed: {error}")
        if done.returncode != 0:
            raise LookError(f"the daemon of the change applied onto the app's commit ({onto[:12]}) is not "
                            f"published, and {what} failed: {why_failed(done.stderr or done.stdout, 300)}")
        return (done.stdout or "").strip()

    # The plan's own dates: the same caller's rerun makes the same commit, so its branch is already there.
    when = step(["git", "log", "-1", "--format=%cI", onto], "reading its date")
    env = {**os.environ, "GIT_AUTHOR_DATE": when, "GIT_COMMITTER_DATE": when}
    commit = step(["git", "commit-tree", f"{onto}^{{tree}}", "-p", f"{onto}^", "-m",
                   f"hot-verify: daemon tree {key[:12]} for app try (scratch, not for merge)"],
                  "making its commit with your git identity", env=env)
    branch = f"scratch/hot-verify-{commit[:12]}"
    log(f"no published daemon for the change applied onto the app's commit: CI publishes tree {key[:12]} from "
        f"{branch} ({ONTO_PUBLISH_WORKFLOW}), about 25 min; the copy opens when it is there")
    step(["git", "push", f"https://github.com/{ONTO_PUBLISH_REPO}.git",
          f"{commit}:refs/heads/{branch}"], f"pushing it to {branch}")
    if not published(key):
        step(["gh", "workflow", "run", ONTO_PUBLISH_WORKFLOW, "-R", ONTO_PUBLISH_REPO, "--ref", branch],
             f"dispatching {ONTO_PUBLISH_WORKFLOW} on {branch}")
    end = clock() + ONTO_PUBLISH_WAIT_S
    while not published(key):
        if clock() >= end:
            raise LookError(f"tree {key[:12]} was not published within {ONTO_PUBLISH_WAIT_S} s of dispatching "
                            f"{ONTO_PUBLISH_WORKFLOW} on {branch}: see that workflow's run for the branch")
        sleep(ONTO_PUBLISH_POLL_S)
    return branch


def apply_rust(rules: Path, planned: dict, src_tree: Path | None, side: Side, scratch: Path,
               given: Path | None = None, head_binary: Path | None = None,
               restart_acpmux: bool = True) -> dict:
    """The change's daemon into the copy (hot-apply.py apply --branch --parts rust): the published build of the
    head's cmux-tui tree, else a local cargo build of a dir: source. A plan with daemon_from (the change applied
    onto the app's commit) takes that commit's published build, else GIVEN (look --rust-binary), never the
    head's: the head's daemon is the skew the plan stepped around. HEAD_BINARY (look --rust-binary-head) is a cmux-tui
    the caller built from the head itself: it goes in only when the head's tree has no published build (a sha:
    source of a lane head, whose tree CI never publishes), the published build otherwise."""
    restart = RESTART_ACPMUX if restart_acpmux else ()
    onto = planned.get("daemon_from")
    if onto:
        argv = [sys.executable, str(rules / "scripts/cmux-next/hot-apply.py"), "apply", onto, "--branch",
                "--parts", "rust", "--app", str(side.app()), "--repo", str(rules), *restart]
        if given is None and not hot().published(planned["tree_key"]):
            publish_onto_tree(rules, onto, planned["tree_key"])
        if given is not None:
            argv += ["--binary", str(given)]
        how = ("given binary of the change applied onto the app's commit" if given is not None
               else "published tree build of the change applied onto the app's commit")
        return run_hot_apply_rust(argv, side, how)
    argv = [sys.executable, str(rules / "scripts/cmux-next/hot-apply.py"), "apply", planned["head"], "--branch",
            "--parts", "rust", "--app", str(side.app()), "--repo", str(rules), *restart]
    if given is not None:
        # The look's own plan has no daemon_from, so a binary built for one (the worker's plan) is not this change's
        # daemon: swapping it in would label another daemon as the head's.
        raise LookError("--rust-binary is the daemon of a plan's daemon_from, and this plan has none: its daemon "
                        "is the head's")
    if planned.get("ffi_baseline"):
        argv.append("--ffi-in")  # apply_ffi_baseline put the release in before the copy opened
    binary = None
    zig_s = None
    if head_binary is not None:
        # Hot-verify of a lane head (2026-11-23): CI publishes no cmux-tui tree for lane/** heads, so every rust
        # look of one failed on hot-apply's fetch (8 of 63 looks done in a day). The worker builds the head's
        # daemon with its warm Cargo home and passes it; a published build of the same tree still wins.
        if not (planned.get("tree_key") and hot().published(planned["tree_key"])):
            binary = head_binary
    elif src_tree is not None and (src_tree / "cmux-tui/Cargo.toml").is_file() and shutil.which("cargo"):
        published = hot().published(planned["tree_key"]) if planned.get("tree_key") else False
        if not published:
            log(cargo_note(planned.get("tree_key"), src_tree))
            binary, zig_s = cargo_build_daemon(src_tree)
    elif (src_tree is not None and not shutil.which("cargo") and planned.get("tree_key")
          and not hot().published(planned["tree_key"])):
        # No cargo here and nothing published for the tree: hot-apply would only say its fetch failed.
        raise LookError(f"no published build of cmux-tui tree {planned['tree_key'][:12]} and no cargo on this Mac to "
                        "build the daemon: commit and push (CI publishes the tree's daemon for the next run), or "
                        "build the app with it on the fleet, `cmux-ci build cmux --ref SHA`")
    if binary is not None:
        argv += ["--binary", str(binary)]
    how = ("given binary built from the head" if binary is not None and binary == head_binary
           else "local cargo build" if binary is not None else "published tree build")
    applied = run_hot_apply_rust(argv, side, how)
    if zig_s is not None:
        applied["phases"] = {**(applied.get("phases") or {}), "zig_provision": zig_s}
    return applied


def run_hot_apply_rust(argv: list[str], side: Side, how: str) -> dict:
    env = {**os.environ, "CMUX_HOT_APPLY_STATE_DIR": str(side.dir() / "hot-apply")}
    done = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=APPLY_SECONDS)
    if done.returncode != 0:
        raise LookError(f"hot-apply.py apply --parts rust exited {done.returncode}: {hot_apply_why(done)}")
    receipt = {}
    with contextlib.suppress(ValueError, IndexError):
        receipt = json.loads(done.stdout.strip().splitlines()[-1])
    steps = receipt.get("steps") if isinstance(receipt.get("steps"), dict) else {}
    rust = steps.get("rust") if isinstance(steps.get("rust"), dict) else {}
    # What the look's receipt says about the copy's acpmux: each daemon restarted onto the change, and each left on
    # the build it had, with why (hot-apply's own receipt, which the look used to drop).
    return {"how": how, "phases": receipt.get("phases"), "acpmux": steps.get("acpmux"),
            "acpmux_left_on_old_build": rust.get("acpmux_left_on_old_build") or []}


# ---------------------------------------------------------------- look


DAEMON_LOG_FILES = 3


def daemon_logs(side) -> list[str]:
    """The copy's own daemon logs: the newest DAEMON_LOG_FILES `*daemon*.log` files under its folder (its homes'
    daemon.log, which the app and its daemons write), outside the app bundle; none when the folder is unknown."""
    try:
        root = Path(side.dir())
    except Exception:  # noqa: BLE001 - a diagnostic: a side that cannot say its folder adds no logs
        return []
    found = []
    with contextlib.suppress(OSError):
        for path in root.rglob("*daemon*.log"):
            if any(part.endswith(".app") for part in path.relative_to(root).parts):
                continue
            with contextlib.suppress(OSError):
                found.append((path.stat().st_mtime, str(path)))
    return [path for _, path in sorted(found, reverse=True)[:DAEMON_LOG_FILES]]


def set_theme(sock: str, mode: str, side=None, pid: int | None = None) -> list[str]:
    """The copy in light or dark: its own appearance where the build serves debug.appearance, MODE's terminal theme
    in appearance.theme's MODE slot, and appearance.mode pinned to MODE, which picks the slot the window shows.
    Never the Mac's appearance. Returns the read-backs it could not make (the caller records them in the receipt).

    appearance.theme alone is not a switch: cmux-config's theme_sides.rs stores `light:<Light>,dark:<Dark>` and a
    write of one name fills only its own slot, so with appearance.mode at system the window kept the Mac's side
    (#82172's capture d70b8ac6 on NIGHTLY 4905109571701, 2026-12-13: three repaint timeouts, light and dark the
    same pixels)."""
    appearance = rpc(sock, "debug.appearance", {"mode": mode}, timeout=10)
    call = lambda method, params: rpc(sock, method, params, timeout=25)  # noqa: E731
    # A new copy answers before its settings writer (its daemon) connects, or its first RPC times out under load:
    # retried while "unavailable" (#64610) or timed out (25 s per try -> up to 3 tries within READY_SECONDS).
    answer = control_settings.settings_set(call, "appearance.theme", THEMES[mode])
    if "error" in answer and control_settings.unavailable(answer["error"]) and isinstance(appearance, dict) \
            and "error" not in appearance:
        # A bench or DEBUG build took debug.appearance: the copy is in MODE already, and only its terminal theme
        # stays as it was. Its settings writer never connected (cmux#78469's gesture look, 2026-12-10: every copy
        # of scripts/measure/ui-proof-look.sh answered "settings are not available" with daemon_state=connected),
        # which must not cost the look its shots.
        said = control_settings.failure("settings.set appearance.theme", answer)
        log(f"theme {mode}: by debug.appearance only; {said}")
        return [f"by debug.appearance only, no settings read-back: {said}"]
    if "error" in answer:
        said = control_settings.failure("settings.set appearance.theme", answer)
        # A writer that never connected: the published NIGHTLY has no debug.daemon, so the daemon's account
        # above is "method_not_found" and the look named no cause (cmux#68907's look, 2026-12-01, twice on two
        # Macs). The copy's own output and its daemon logs carry it.
        if side is not None and pid is not None:
            said += "; " + launch_failure(pid, side.logs() + daemon_logs(side))
        raise LookError(said)
    pinned = control_settings.settings_set(call, "appearance.mode", mode)
    if "error" in pinned:
        # The writer took appearance.theme a moment ago, so this is the setting itself: a build from before
        # appearance.mode (schemas/settings/source/appearance.json), whose bare theme name may still switch the
        # window. Recorded, and the read-back and theme_frames_differ judge the shots.
        said = control_settings.failure(f"settings.set appearance.mode {mode!r}", pinned)
        log(f"theme {mode}: {said}")
        return [f"appearance.mode not pinned: {said}"] + verify_theme(sock, mode, paths=("appearance.theme",))
    return verify_theme(sock, mode)


def theme_slots(stored) -> dict | None:
    """appearance.theme as stored, as {"light": name, "dark": name}: a pair `light:<Light>,dark:<Dark>` (either
    order, cmux-config theme_sides.rs Slots::spec) by its slots, a bare name in both; None for a non-string."""
    if not isinstance(stored, str):
        return None
    parts = {}
    for part in stored.split(","):
        side, colon, name = part.partition(":")
        if not colon or side.strip() not in ("light", "dark"):
            return {"light": stored.strip(), "dark": stored.strip()}
        parts[side.strip()] = name.strip()
    if set(parts) != {"light", "dark"}:
        return {"light": stored.strip(), "dark": stored.strip()}
    return parts


def verify_theme(sock: str, mode: str, paths=("appearance.mode", "appearance.theme")) -> list[str]:
    """LookError theme-not-applied when the copy does not read back as MODE after set_theme: appearance.mode is not
    MODE, or appearance.theme's MODE slot (a bare name: the name) is not MODE's theme. cmux#81349's look (2026-12-13)
    posted after/dark.png and after/light.png as the same bytes, dark rendered light, and nothing checked
    (docs/handbook/look-shows-nothing-new.md in cmuxterm-hq). Returns a note per read-back the copy could not
    answer (an error or a reply with no value); theme_frames_differ still checks those shots' pixels."""
    skipped = []
    for path, want, read in (("appearance.mode", mode, lambda value: value),
                             ("appearance.theme", THEMES[mode], lambda value: (theme_slots(value) or {}).get(mode))):
        if path not in paths:
            continue
        got = rpc(sock, "settings.get", {"path": path}, timeout=10)
        if not isinstance(got, dict) or "error" in got or "value" not in got:
            note = f"{path} read-back skipped: settings.get answered {str(got)[:200]}"
            log(f"theme {mode}: {note}; the light/dark pixel check still runs")
            skipped.append(note)
            continue
        if read(got["value"]) != want:
            raise LookError(f"theme-not-applied: set {path} for {mode} to {want!r}, but settings.get reads "
                            f"{got['value']!r}")
    return skipped


def theme_pair(stage: str, out: Path, sock: str, pid: int, repaint, shoot, receipt: dict, *, side=None,
               first_changed: bool = False, tolerate: bool = False, on_first=None) -> bool:
    """STAGE's light and dark shots, out/STAGE/{light,dark}.png, each after set_theme and its repaint, then
    theme_frames_differ. A read-back the copy could not make goes in receipt["theme_readback_skipped"]. With
    TOLERATE a theme-not-applied refusal removes both shots, goes in receipt["errors"] and returns False, so the
    stage has no pair to post and the look goes on (the after stage: its steps still run); otherwise it raises."""
    # Invalidate the previous pair before any theme command can fail. A fresh light shot may survive
    # a later failure, but it must never form a pair with a dark shot from an earlier run.
    for mode in ("light", "dark"):
        (out / stage / f"{mode}.png").unlink(missing_ok=True)
    try:
        for index, mode in enumerate(("light", "dark")):
            for note in set_theme(sock, mode, side, pid) or ():
                receipt.setdefault("theme_readback_skipped", []).append(f"{stage} {mode}: {note}")
            # The first theme may be the one the copy has: only a later switch must show a change.
            repaint.wait(f"the {mode} theme", REPAINT_THEME, changed=index > 0 or first_changed)
            shot = out / stage / f"{mode}.png"
            take = getattr(repaint, "take", None)
            if not (isinstance(take, types.MethodType) and take(shot)):
                shoot(pid, shot)
            repaint.saw(shot)
            if index == 0 and on_first is not None:
                on_first()
        theme_frames_differ(stage, out / stage / "light.png", out / stage / "dark.png")
        return True
    except LookError as error:
        if not str(error).startswith("theme-not-applied"):
            raise
        # A pair showing one theme twice is never posted, whichever check found it.
        for mode in ("light", "dark"):
            (out / stage / f"{mode}.png").unlink(missing_ok=True)
        if not tolerate:
            raise
        receipt["errors"].append(f"LookError: {error}")
        return False


def theme_frames_differ(stage: str, light: Path, dark: Path) -> None:
    """LookError theme-not-applied when STAGE's light and dark shots are the same pixels (png_pixels): the theme
    switch never reached the window, so the pair shows one theme twice (cmux#81349, 2026-12-13). Both shots are
    removed first: a pair that shows one theme twice is never posted, and the look never counts as looked."""
    digest = png_pixels(dark)
    if png_pixels(light) == digest:
        light.unlink(missing_ok=True)
        dark.unlink(missing_ok=True)
        raise LookError(f"theme-not-applied: the {stage} light and dark shots are the same pixels "
                        f"({digest[:12]}); the copy did not switch theme")


def png_pixels(path: Path) -> str:
    """A digest of a PNG's image data (its IDAT chunks, not its metadata), or of the whole file if it is no PNG."""
    data = path.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return hashlib.sha256(data).hexdigest()
    digest, at = hashlib.sha256(), 8
    while at + 8 <= len(data):
        size = int.from_bytes(data[at:at + 4], "big")
        if data[at + 4:at + 8] == b"IDAT":
            digest.update(data[at + 8:at + 8 + size])
        at += 12 + size
    return digest.hexdigest()


class Repaint:
    """Waits for the copy's window to finish repainting, by its own pixels: shots into a scratch file until they
    stop changing (and, after a change the window must show, until they first differ from the last shot). Best
    effort: past the bound the look goes on and logs it, as the fixed delays this replaces did. A shot that fails
    ends the wait at once; the look's own shot then says why."""

    def __init__(self, shoot: Shooter, pid: int, scratch: Path):
        self.shoot, self.pid, self.path = shoot, pid, scratch / "repaint.png"
        self.last = None
        self.settled = False

    def pixels(self):
        try:
            self.shoot(self.pid, self.path)
            return png_pixels(self.path)
        except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as error:
            return ("no shot", str(error)[:200])

    def saw(self, path: Path) -> None:
        """PATH is the look's latest shot of the window: a later wait(changed=True) waits to differ from it."""
        self.settled = False
        with contextlib.suppress(OSError):
            self.last = png_pixels(path)

    def take(self, dest: Path) -> bool:
        """Reuse the settled frame already captured by wait() when valid, saving a redundant window shot."""
        if not self.settled or not isinstance(self.last, str) or not self.path.is_file():
            return False
        try:
            if self.path.stat().st_size <= 0:
                return False
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(self.path, dest)
            self.settled = False
            return True
        except OSError:
            return False

    def wait(self, what: str, seconds: float, changed: bool = False) -> None:
        self.settled = False
        began = time.monotonic()
        if changed and self.last is not None:
            last = self.last
            if not wait_until(lambda: self.pixels() != last, f"the window to change after {what}", seconds,
                              interval=0.2, raise_on_timeout=False):
                log(f"the window did not change within {seconds:g} s after {what}; shooting it as it is")
                # Pixels stayed identical for the full wait window; skip a redundant extra wait_stable pass.
                self.settled = isinstance(self.last, str) and self.path.is_file()
                return
        left = max(5.0, seconds - (time.monotonic() - began))
        try:
            self.last = wait_stable(self.pixels, f"the window after {what}", left, interval=0.2, reads=3)
            self.settled = isinstance(self.last, str) and self.path.is_file()
        except StateWaitTimeout as error:
            log(f"{error}; shooting it as it is")


def commit_time(repo: Path, sha: str) -> float | None:
    stamp = git(repo, "show", "-s", "--format=%ct", sha, check=False)
    return float(stamp) if stamp.isdigit() else None


def write_receipt(out: Path, receipt: dict) -> None:
    out.mkdir(parents=True, exist_ok=True)
    (out / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    (out / "steps.json").write_text(json.dumps({"steps": receipt.get("steps") or []}, indent=2) + "\n")


def command_look(args) -> int:
    began = time.monotonic()
    h = hot()
    phases = h.Phases()
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    repo = Path(args.repo).resolve()
    receipt = {"schema": 1, "marker": None, "plan": None, "app": {}, "steps": [], "errors": [], "phases": {},
               "edit_to_visible_s": None, "push_to_first_shot_s": None}
    side = Side(args.side)
    the_app = real_app(args.app)
    if the_app is None:
        raise Usage("look needs --app APP: the app the change goes into")
    receipt["app"] = app_info(the_app)
    try:
        with phases("plan"):
            planned = plan(repo, args.source, str(the_app), None)
        if getattr(args, "pr", None) and not planned.get("pr"):
            # A sha: source (the fleet step's) of pull request N: its web layer is the bundles CI published for it
            # (pr/N/latest.json, used only while it names this head), not a dev server (61 of 82 web looks
            # started one on 2026-11-17: the head's own source key is not the one the PR's layer publishes).
            planned["pr"] = args.pr
        receipt["plan"] = planned
        # A Swift-only change (strings beside it) gets the head's complete app from the fleet: NIGHTLY's copy is
        # shot first, then the copy is made again from that app and shot after (look(), built). Without this no
        # Swift PR could get a look, and cmux/ui-proof held every one pending (cmux#62345, cmux#61438, 2026-11-27).
        swapped = getattr(args, "head_app", None)
        built = planned["needs_build"] and (swap_carries(planned) if swapped else can_build_swift_app(planned))
        if planned["needs_build"] and not built:
            receipt["errors"].append("the change needs a build: " + "; ".join(planned["build"]))
            return finish(out, receipt, phases, began, EXIT_NEEDS_BUILD)
        if not planned["layers"] and not built and not getattr(args, "readback", False):
            receipt["plan"]["notes"].append("nothing in the app changes: nothing to look at")
            return finish(out, receipt, phases, began, EXIT_LOOKED)
        if getattr(args, "readback", False) and (planned["layers"] or built):
            raise Usage("--readback looks at --app as it ships: give the app's own commit as the source")
        unsupported = [layer for layer in planned["layers"] if layer not in ("web", "rust")]
        if unsupported:
            raise LookError(f"this engine applies no {', '.join(unsupported)} layer yet")
        if sys.platform != "darwin":
            raise LookError("a look runs the app: it needs macOS with a display")
        receipt["marker"] = marker(planned["head"], receipt["app"].get("commit") or receipt["app"].get("version")
                                   or "unknown", sorted({*planned["layers"], *(["app"] if built else [])}),
                                   planned["source"])
        return look(args, repo, planned, side, the_app, out, receipt, phases, began, built=built)
    except (RuntimeError, Usage, OSError, ValueError, subprocess.SubprocessError) as error:
        receipt["errors"].append(f"{type(error).__name__}: {str(error)[:error_chars(error)]}")
        if not args.watch:
            with phases("stop"):
                receipt["errors"] += side.stop()
        return finish(out, receipt, phases, began, EXIT_FAILED)


CONTROL_SOCKET_TIMEOUT_INFRA = re.compile(
    r"(?!.*(?:\bapp launch: running False\b|\bcrash:))"
    r"(?:LookError: )?(?:settings\.set appearance\.(?:theme|mode)\b[^:\n]{0,40}: timed out\b|"
    r"the copy's control socket: nothing within [0-9.]+ s\b)",
    re.I | re.S,
)


def is_control_socket_timeout_infra(ui_proof_verdict, text: str | None) -> bool:
    """Whether TEXT is a non-crashed startup control-socket/theme timeout (never inside an app RPC answer)."""
    text, answered = (text or "").strip(), False
    wrap_re = getattr(ui_proof_verdict, "INFRA_WRAP", None)
    if wrap_re is not None:
        for _ in range(4):
            wrap = wrap_re.match(text)
            if not wrap:
                break
            answered = answered or wrap.group().startswith('{"error": "')
            text = text[wrap.end():]
    return (not answered) and bool(CONTROL_SOCKET_TIMEOUT_INFRA.match(text))


def build_proof_record(ui_proof_verdict, out: Path, *, repo: str, pr: int, head: str,
                       pushed_at: float | None = None, now: float | None = None) -> dict:
    """Build a look's proof record, preserving flow/after-*.png captures and startup timeout infra labels.

    `hot-verify.py --record` imports `scripts/ci/ui_proof_verdict.py` from this checkout (outside Actions'
    ci-infra/stable overlay). When that copy predates flow-capture collection, backfill every missing
    `flow/after-*.png` diffed against `flow/before-<stem>.png` (zero double-counting when already present),
    backfill flow/clip videos if `video.mp4` is absent, and classify non-crashed control-socket/theme startup
    timeouts as `infra: control socket timeout`.
    """
    kwargs = {"repo": repo, "pr": pr, "head": head, "pushed_at": pushed_at}
    if now is not None:
        kwargs["now"] = now
    record = ui_proof_verdict.build_record(out, **kwargs)
    captures = list(record.get("captures") or [])
    seen = {c.get("name") for c in captures if isinstance(c, dict)}
    added = []
    for shot in sorted((out / "flow").glob("after-*.png")):
        name = f"flow/{shot.name}"
        if name in seen:
            continue
        data = shot.read_bytes()
        before = shot.with_name("before-" + shot.name.removeprefix("after-"))
        cap = {"name": name, "sha256": hashlib.sha256(data).hexdigest(), "verdict": "new", "diff_ratio": None}
        if before.is_file():
            baseline = before.read_bytes()
            ratio = ui_proof_verdict.diff_ratio(baseline, data)
            same = (ratio == 0.0) if ratio is not None else (baseline == data)
            cap["diff_ratio"] = ratio
            cap["verdict"] = "same" if same else "changed"
        added.append(cap)
        seen.add(name)
    if added:
        captures.extend(added)
        record["captures"] = captures
        selection = dict(record.get("selection") or {})
        selection["flows"] = [c["name"] for c in captures]
        record["selection"] = selection
        visual = dict(record.get("visual") or {})
        baselined = sum(1 for c in captures if c.get("verdict") in ("same", "changed"))
        changed = sum(1 for c in captures if c.get("verdict") == "changed")
        visual.update({"screens": len(captures), "baselined": baselined, "changed": changed, "diffed": baselined > 0})
        record["visual"] = visual
    if not record.get("video"):
        films = [p for p in [out / "video.mp4", *sorted((out / "flow").glob("*.mp4")), *sorted((out / "clips").glob("*.mp4"))]
                 if p.is_file() and p.stat().st_size > 0]
        if films:
            record["video"] = str(films[0].relative_to(out))
            visual = dict(record.get("visual") or {})
            visual["video"] = True
            record["visual"] = visual
    runs = record.get("runs") or []
    if runs and isinstance(runs[0], dict) and runs[0].get("result") == "fail":
        receipt_path = out / "receipt.json"
        receipt = json.loads(receipt_path.read_text()) if receipt_path.is_file() else {}
        errors = [str(e) for e in (receipt.get("errors") or [])]
        follows = getattr(ui_proof_verdict, "INFRA_FOLLOWS", None)
        primary = [e for e in errors if not (follows is not None and follows.search(e))]
        broken = ui_proof_verdict.load_check(out)[0] if hasattr(ui_proof_verdict, "load_check") else []
        if primary and not broken and all(
            ui_proof_verdict.infra_reason(e) or is_control_socket_timeout_infra(ui_proof_verdict, e)
            for e in primary
        ):
            label = next(
                (ui_proof_verdict.infra_reason(e) or "control socket timeout" for e in primary),
                "control socket timeout",
            )
            runs[0] = {**runs[0], "result": "error", "reason": f"infra: {label}"}
            record["runs"] = runs
    return record


def command_look_recorded(args) -> int:
    """command_look, then with --record the proof record of the look at the PR's head posted on the PR: the
    screens diffed against the copied NIGHTLY's before shots (ci/proof-record/README.md, suite gui-flows, web-flows
    or mac-flows). A look that failed posts a failing record, so the gate says why; one that needed a build or
    changed nothing in the app posts none."""
    code = command_look(args)
    if not getattr(args, "record", False):
        return code
    if not args.pr:
        log("--record needs --pr N")
        return EXIT_USAGE
    out = Path(args.out).resolve()
    try:
        receipt = json.loads((out / "receipt.json").read_text())
    except (OSError, ValueError) as error:
        log(f"no record: the look wrote no receipt ({error})")
        return code
    head = ((receipt.get("plan") or {}).get("head")) or ""
    layers = (receipt.get("plan") or {}).get("layers")
    built = "app" in (receipt.get("applied") or {})
    if code == EXIT_NEEDS_BUILD or not SHA.fullmatch(head) or not (layers or built):
        log("no record: the look needed a build or changed nothing in the app")
        return code
    sys.path.insert(0, str(HERE.parent / "ci"))
    import ui_proof_verdict  # noqa: E402 - scripts/ci, beside the router that reads it
    record = build_proof_record(ui_proof_verdict, out, repo=args.repo_slug, pr=args.pr, head=head,
                                pushed_at=commit_time(Path(args.repo).resolve(), head))
    from proof_record import render  # noqa: E402 - ui_proof_verdict put scripts/ci on the path
    body = out / "proof-record.md"
    body.write_text(render(record, ui_proof_verdict.summary(record)))
    if getattr(args, "no_post", False):
        log(f"proof record {record['verdict']}: written to {body}, not posted (--no-post)")
        return code
    done = subprocess.run(["gh", "pr", "comment", str(args.pr), "--repo", args.repo_slug, "--body-file", str(body)],
                          capture_output=True, text=True)
    log(f"proof record {record['verdict']}: " + (why_exited(done) if done.returncode else "posted")
        + "; " + ui_proof_verdict.rerun_gate(args.repo_slug, head))
    return code


def finish(out: Path, receipt: dict, phases, began: float, code: int) -> int:
    receipt["phases"] = {**phases.rounded(), "total": round(time.monotonic() - began, 3)}
    write_receipt(out, receipt)
    # Why it failed, in the log too: a fleet step keeps no receipt.json when it fails (no artifact), so a look that
    # printed only its phases said nothing of the error it held (cmux#64610's look, 2026-11-29: "0 screens").
    for error in receipt.get("errors") or []:
        log(f"look error: {str(error)[:600]}")
    log("look " + ", ".join(f"{k} {v:.1f}" for k, v in receipt["phases"].items()) + f" (exit {code})")
    return code


def side_make_args(the_app: Path) -> list[str]:
    """side-instance.sh make's arguments for the look's copy. --neutral-shell: its terminals show `$ `, never the
    worker's `cmux@cmux23 ~ %`, which the privacy check withheld every new-tab shot and video for (2026-11-16)."""
    return ["make", "--from", str(the_app), "--label", SIDE_LABEL, "--neutral-shell"]


def stop_video(video: Video, receipt: dict, side, phases) -> None:
    """VIDEO ended into video.mp4 (its errors in the receipt's), and the receipt's video facts: which recorder, and
    whether it is the copy's window alone or the whole display (and why)."""
    with phases("video"):
        try:
            video.stop()
        except LookError as error:
            receipt["errors"].append(f"video: {error}")
        receipt["video"] = video.facts
        side.remember(recorder_pid=None, recorder_name=None)
    return None



# ---------------------------------------------------------------- the look's flow (look-flows/NAME.json)


def make_flow_gif(mp4: Path, gif: Path) -> str | None:
    """GIF from MP4 within look_flow.GIF_MAX_BYTES: ffmpeg when it is here, else media/make-gif.swift (AVFoundation and
    ImageIO, on every Mac: no display worker has ffmpeg). None when GIF was written; else why not."""
    if shutil.which("ffmpeg"):
        return look_flow.make_gif(mp4, gif)
    try:
        tool = swift_tool(HERE / "media/make-gif.swift")
    except LookError as error:
        return f"no ffmpeg, and {error}"
    why = "no GIF made"
    for fps, width in look_flow.GIF_STEPS:
        try:
            done = subprocess.run([str(tool), str(mp4), str(gif), str(fps), str(width),
                                   str(look_flow.GIF_MAX_BYTES)], capture_output=True, text=True, timeout=300)
        except (OSError, subprocess.SubprocessError) as error:
            return f"make-gif: {error}"
        if done.returncode == 2:
            # make-gif.swift aborted early once the streaming GIF crossed GIF_MAX_BYTES: try the next smaller step.
            why = (why_failed(done.stderr or done.stdout, 200)
                   or f"the GIF exceeded {look_flow.GIF_MAX_BYTES >> 10} KiB at {width} px")
            continue
        if done.returncode != 0 or not gif.is_file() or gif.stat().st_size == 0:
            why = why_failed(done.stderr or done.stdout, 200) or f"make-gif exited {done.returncode}"
            continue
        if gif.stat().st_size <= look_flow.GIF_MAX_BYTES:
            return None
        why = f"the GIF was {gif.stat().st_size >> 10} KiB at {width} px, over {look_flow.GIF_MAX_BYTES >> 10}"
    gif.unlink(missing_ok=True)
    return why


def finish_flow_gifs(futures: list[tuple[str, concurrent.futures.Future]], info: dict) -> None:
    """Collect background flow GIF encodings into INFO in deterministic stage order."""
    for stage, fut in futures:
        try:
            why = fut.result()
        except Exception as error:
            why = f"make-gif: {error}"
        if why is not None:
            info["errors"].append(f"flow {stage} gif: {why}")
        else:
            info["gif"] = True


def broken_flows(changed: list) -> list[str]:
    """Each flow file in look_flow.FLOW_DIR that is not a flow (look_flow.problems, the file-name rule) and that
    CHANGED touches, as its own path or through its paths globs: "NAME.json: what is wrong"."""
    out, folder = [], Path(look_flow.FLOW_DIR)
    for path in sorted(folder.glob("*.json")) if folder.is_dir() else []:
        try:
            manifest = json.loads(path.read_text())
        except (OSError, ValueError) as error:
            manifest, bad = None, [str(error)]
        else:
            bad = look_flow.problems(manifest)
            if not bad and manifest["name"] != path.stem:
                bad = [f"name {manifest['name']!r} is not the file's name"]
        if not bad:
            continue
        globs = manifest.get("paths") if isinstance(manifest, dict) else None
        picks = (isinstance(globs, list) and all(isinstance(g, str) and g for g in globs)
                 and look_flow.matched({"paths": globs}, changed))
        if picks or any(c.endswith(f"look-flows/{path.name}") for c in changed):
            out.append(f"{path.name}: {'; '.join(bad)}")
    return out


BUILTIN_RUN_STEP_KINDS = frozenset({"action", "rpc", "cmux", "wait", "shot", "waitFor"})
HOST_WORLD_PATH_MIN_SCORE = 10


def _load_ui_proof_suites():
    """Import sibling ui_proof_suites.py on demand; returns None when absent in sparse/exported checkouts."""
    mod = sys.modules.get("ui_proof_suites")
    if mod is not None:
        return mod
    script = HERE / "ui_proof_suites.py"
    if not script.is_file():
        return None
    try:
        if str(HERE) not in sys.path:
            sys.path.insert(0, str(HERE))
        import ui_proof_suites as loaded  # noqa: E402
        return loaded
    except Exception:  # noqa: BLE001 - optional in sparse checkouts
        return None


def select_host_world_suite(changed, *, suite_name: str | None = None):
    """Pick a Host-World scenario suite (via ui_proof_suites.plan_suites) by explicit --suite NAME or path triggers.

    Returns (module, suite_dict, selected_entry) or (None, None, None). Explicit unknown --suite raises Usage."""
    mod = _load_ui_proof_suites()
    if suite_name:
        if mod is None:
            raise Usage(f"--suite {suite_name}: scripts/cmux-next/ui_proof_suites.py is not available")
        try:
            suites = mod.load_suites()
        except Exception as error:  # noqa: BLE001
            raise Usage(f"--suite {suite_name}: could not load Host-World suites: {error}") from None
        plan = mod.plan_suites(suites, list(changed or []), cli_suites=[suite_name], max_suites=1)
        if plan.get("unknown_suites"):
            avail = ", ".join(s["name"] for s in suites)
            raise Usage(f"--suite {suite_name}: unknown Host-World suite (available: {avail})")
        selected = next((s for s in (plan.get("selected") or []) if s.get("name") == suite_name), None)
        by_name = {s["name"]: s for s in suites}
        if selected is None or suite_name not in by_name:
            raise Usage(f"--suite {suite_name}: suite could not be selected")
        return mod, by_name[suite_name], selected

    changed_list = list(changed or [])
    if mod is None or not changed_list:
        return None, None, None
    try:
        suites = mod.load_suites()
        plan = mod.plan_suites(suites, changed_list, max_suites=1)
    except Exception:  # noqa: BLE001 - advisory selector must never crash planning
        return None, None, None
    selected_list = plan.get("selected") or []
    if not selected_list:
        return None, None, None
    top = selected_list[0]
    if int(top.get("score") or 0) < HOST_WORLD_PATH_MIN_SCORE or not top.get("matched_paths"):
        return None, None, None
    by_name = {s["name"]: s for s in suites}
    suite = by_name.get(top.get("name"))
    if suite is None:
        return None, None, None
    return mod, suite, top


def planned_flow(changed) -> str | None:
    """The name of the flow CHANGED's paths pick (look_flow.select, else a path-matched Host-World suite from
    ui_proof_suites.plan_suites), None for the generic walk. A broken flow file the change touches (broken_flows)
    fails the plan with look_flow's own words (Usage): cmux#81349 (2026-12-13) added look-flows/annotation-scroll.json
    with clicks no `look` step waited for or read back (look_flow.click_problems); this returned None, the plan read
    flow:null with no reason, the client queued the generic walk, and the PR merged at 05:40Z with its declared flow
    never run. A broken flow the change does not touch stays the generic walk (choose_flow names it in the receipt),
    so one bad file does not stop every plan."""
    changed = list(changed or [])
    try:
        flow, _ = look_flow.select(look_flow.load_flows(), changed)
    except look_flow.FlowError:
        mine = broken_flows(changed)
        if mine:
            raise Usage(f"the change's look flow is not one: {' | '.join(mine)}: fix the flow file "
                        "(scripts/cmux-next/look_flow.py says what a flow needs); a broken flow is never dropped "
                        "for the generic walk") from None
        return None
    if flow:
        return flow["name"]
    mod, suite, hw_selected = select_host_world_suite(changed)
    if suite is not None and hw_selected is not None:
        compiled = mod.suite_to_flow(suite, {"steps": suite.get("steps") or [], "cleanup": suite.get("cleanup") or [],
                                             "env": {}})
        if not mod.unsupported_native_actions([*(compiled.get("steps") or []), *(compiled.get("cleanup") or [])]):
            return hw_selected["name"]
    return None


def planned_flow_steps(name: str | None) -> list:
    """The steps of the flow NAME (planned_flow's answer), [] for the generic walk or a flow that is gone."""
    if not name:
        return []
    try:
        flows = look_flow.load_flows()
    except look_flow.FlowError:
        flows = []
    found = next((list(f.get("steps") or []) for f in flows if f.get("name") == name), None)
    if found is not None:
        return found
    mod = _load_ui_proof_suites()
    if mod is None:
        return []
    try:
        suites = mod.load_suites()
    except Exception:  # noqa: BLE001
        return []
    suite = next((s for s in suites if s.get("name") == name), None)
    if suite is None:
        return []
    try:
        compiled = mod.suite_to_flow(suite, {"steps": suite.get("steps") or [], "cleanup": suite.get("cleanup") or [],
                                             "env": {}})
        return list(compiled.get("steps") or [])
    except Exception:  # noqa: BLE001
        return list(suite.get("steps") or [])


def planned_galleries(repo: Path, changed: list[str]) -> list[str]:
    """Targeted `*.gallery.ts(x)` entries that mount CHANGED webview files (via scripts/cmux-next/proof_relevance.py).
    Stored in `plan.galleries` so sparse CI publish jobs can report targeted galleries without checking out webviews/src."""
    if not changed:
        return []
    script = HERE / "proof_relevance.py"
    if not script.is_file():
        return []
    try:
        mod = sys.modules.get("hot_verify_proof_relevance")
        if mod is None or Path(getattr(mod, "__file__", "")) != script:
            spec = importlib.util.spec_from_file_location("hot_verify_proof_relevance", script)
            if spec is None or spec.loader is None:
                return []
            mod = importlib.util.module_from_spec(spec)
            sys.modules["hot_verify_proof_relevance"] = mod
            spec.loader.exec_module(mod)
        return [entry["path"] for entry in mod.discover_galleries(list(changed), repo_root=repo)]
    except Exception:  # noqa: BLE001 - optional advisory planner metadata
        return []


def video_refusal(flow: dict | None, no_video: bool) -> str | None:
    """Why a look must not start: a FLOW (its proof is the before and after video and GIF) with --no-video. Said
    before the copy launches, not as flow_pass's error after every step ran (cmux#77990, 2026-12-11: "flow before:
    no video and no GIF (--no-video)" at the end of a whole look)."""
    if flow is None or not no_video:
        return None
    return (f"flow {flow['name']}: a flow's proof is its before and after video and GIF, and --no-video records "
            "neither: look again with the video (`cmux-ci hot-verify PR --look --record --video`)")


def state_flow(path: str, steps: list, kit) -> dict | None:
    """A --state that sets "compare": true, as a flow: its steps run on NIGHTLY's copy before the change goes in and
    again after it, each pass recorded as flow/before.mp4 and flow/after.mp4 (flow_pass), so a fix whose settled
    screen is the same before and after (a bounce, a jump, a shift) still shows as a change in motion. cmux#81320
    (2026-12-12) took a composer-newline transcript bounce from ~23 px to 0.7 px; its --state steps ran only with the
    change in, and its look read "the after frames are the same as before". The state's own recording steps are
    dropped (the pass records the window, and CuaDriver runs one recording at a time); its "cleanup" steps run after
    each pass. Needs the capture kit (its Recorder records the passes); else None and the state runs once, after."""
    if kit is None:
        return None
    data = json.loads(Path(path).read_text())
    if not isinstance(data, dict) or data.get("compare") is not True:
        return None
    kept = [step for step in steps if not (isinstance(step, dict) and "recording" in step)]
    if not kept:
        raise Usage(f"--state {path}: \"compare\": true runs the steps before and after the change, and every step "
                    "is a recording step (each pass records the window itself): add the steps to compare")
    cleanup = data.get("cleanup")
    return {"name": "state", "steps": kept, **({"cleanup": cleanup} if isinstance(cleanup, list) and cleanup else {})}


def _compile_host_world_suite(mod, suite: dict, selected_entry: dict, kit, scratch: Path, info: dict, *,
                              explicit: bool = False):
    """Materialize a Host-World suite's deterministic fixture, compile its flow.json, and validate against kit."""
    suite_name = suite["name"]
    matched_paths = list(selected_entry.get("matched_paths") or [])
    hw_dir = scratch / "host-world" / suite_name
    try:
        fixture_manifest = mod.materialize_fixture(suite, hw_dir)
        compiled = mod.suite_to_flow(suite, fixture_manifest)
        flow_path = hw_dir / "flow.json"
        flow_path.write_text(json.dumps(compiled, indent=2) + "\n", encoding="utf-8")
    except Exception as error:  # noqa: BLE001 - fall back cleanly instead of crashing look
        info["name"], info["matched_paths"] = suite_name, matched_paths
        info["errors"].append(f"host-world suite {suite_name}: {str(error)[:300]}")
        return None, load_steps(None, kit), info

    hw_meta = {
        "suite": suite_name,
        "title": suite.get("title", suite_name),
        "fixture_id": fixture_manifest.get("fixture_id"),
        "fixture_digest": fixture_manifest.get("digest_sha256"),
        "backend": suite.get("backend", "host-world-native"),
        "fps": int(compiled.get("fps") or 120),
        "flow_path": str(flow_path),
        "explicit": bool(explicit),
    }
    raw_steps = list(compiled.get("steps") or [])
    cleanup = list(compiled.get("cleanup") or [])
    unsupported = mod.unsupported_native_actions([*raw_steps, *cleanup]) if hasattr(mod, "unsupported_native_actions") else []
    if unsupported:
        reason = ", ".join(unsupported)
        info["name"], info["matched_paths"] = suite_name, matched_paths
        info["steps_source"] = (f"generic walk: host-world suite {suite_name} uses conceptual actions "
                                f"not supported natively ({reason})")
        info["host_world_skipped"] = f"conceptual actions not supported natively ({reason})"
        return None, load_steps(None, kit), info
    if kit is None:
        kit_kinds = sorted({
            *(compiled.get("kit_step_kinds") or []),
            *{
                next((k for k in step if k not in ("name", "record")), "?")
                for step in raw_steps
                if isinstance(step, dict)
            } - BUILTIN_RUN_STEP_KINDS,
        })
        if kit_kinds or cleanup:
            reason = ", ".join(kit_kinds) if kit_kinds else "cleanup"
            info["name"], info["matched_paths"] = suite_name, matched_paths
            info["steps_source"] = (f"generic walk: host-world suite {suite_name} needs the capture kit for its "
                                    f"{reason} steps")
            info["host_world_skipped"] = f"needs capture kit ({reason})"
            return None, load_steps(None, kit), info
        info.update(
            name=suite_name,
            matched_paths=matched_paths,
            steps_source=f"--suite {suite_name}" if explicit else f"ui-proof-suites/{suite_name}.json",
            host_world=hw_meta,
        )
        return None, raw_steps, info

    try:
        steps = kit.validate({"steps": raw_steps})
    except (ValueError, KeyError, TypeError) as error:
        info["name"], info["matched_paths"] = suite_name, matched_paths
        info["errors"].append(f"host-world suite {suite_name}: the capture kit refused its steps: {str(error)[:300]}")
        return None, load_steps(None, kit), info

    flow = {
        "name": suite_name,
        "suite": suite_name,
        "title": compiled.get("title", suite_name),
        "why": compiled.get("why", ""),
        "backend": compiled.get("backend", "host-world-native"),
        "fps": int(compiled.get("fps") or 120),
        "compare": bool(compiled.get("compare", True)),
        "host_world_env": dict(compiled.get("host_world_env") or {}),
        "steps": steps,
        **({"cleanup": cleanup} if cleanup else {}),
    }
    info.update(
        name=suite_name,
        matched_paths=matched_paths,
        steps_source=f"--suite {suite_name}" if explicit else f"ui-proof-suites/{suite_name}.json",
        host_world=hw_meta,
    )
    return flow, steps, info


def _state_host_world_meta(state_path: str) -> dict | None:
    """Extract Host-World metadata when --state points directly at a compiled `cmux.host-world-flow.v1` JSON."""
    try:
        data = json.loads(Path(state_path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or data.get("schema") != "cmux.host-world-flow.v1" or not data.get("suite"):
        return None
    env = data.get("host_world_env") if isinstance(data.get("host_world_env"), dict) else {}
    return {
        "suite": str(data["suite"]),
        "title": str(data.get("title") or data["suite"]),
        "fixture_digest": env.get("CMUX_HOST_WORLD_DIGEST"),
        "backend": str(data.get("backend") or "host-world-native"),
        "fps": int(data.get("fps") or 120),
        "flow_path": str(Path(state_path).resolve()),
        "explicit": True,
    }


def choose_flow(args, planned: dict, kit, scratch: Path):
    """The look's flow and steps: (flow or None, steps, info), info being the receipt's `flow` record
    {name, matched_paths, steps_source, gif, errors, host_world?}. --state's steps win; else explicit --suite NAME;
    else the legacy look-flow whose paths match what the change touches (look_flow.select); else a path-matched
    Host-World scenario suite (ui_proof_suites.plan_suites); else the generic walk. A broken flow file, or a flow the
    capture kit's validator refuses, is an error in the record (and the walk runs): never a quiet fallback."""
    info = {"name": None, "matched_paths": [], "steps_source": "generic walk", "gif": False, "errors": []}
    if args.state:
        info["steps_source"] = "--state"
        steps = load_steps(args.state, kit)
        flow = state_flow(args.state, steps, kit)
        if flow is not None:
            info.update(name=flow["name"], steps_source="--state, before and after")
        hw_meta = _state_host_world_meta(args.state)
        if hw_meta is not None:
            info["host_world"] = hw_meta
        return flow, (flow["steps"] if flow else steps), info

    explicit_suite = getattr(args, "suite", None)
    if explicit_suite:
        mod, suite, selected = select_host_world_suite(list(planned.get("changed") or []), suite_name=explicit_suite)
        return _compile_host_world_suite(mod, suite, selected, kit, scratch, info, explicit=True)

    try:
        flows = look_flow.load_flows()
    except look_flow.FlowError as error:
        info["errors"].append(f"look-flows: {error}")
        return None, load_steps(None, kit), info
    changed = list(planned.get("changed") or [])
    flow, paths = look_flow.select(flows, changed)
    if flow is None:
        mod, suite, selected = select_host_world_suite(changed)
        if suite is not None and selected is not None:
            return _compile_host_world_suite(mod, suite, selected, kit, scratch, info, explicit=False)
        return None, load_steps(None, kit), info
    steps = look_flow.materialize(flow["steps"], scratch / "look-fixture.png")
    if kit is None:
        needs = sorted({next((k for k in step if k not in ("name", "record")), "?") for step in steps}
                       - set(STEP_KINDS))
        if needs:
            info["name"], info["matched_paths"] = flow["name"], paths
            info["steps_source"] = (f"generic walk: flow {flow['name']} needs the capture kit for its "
                                    f"{', '.join(needs)} steps")
            return None, load_steps(None, kit), info
    else:
        try:
            steps = kit.validate({"steps": steps, **({"engine": flow["engine"]} if flow.get("engine") else {})})
        except (ValueError, KeyError, TypeError) as error:
            info["name"], info["matched_paths"] = flow["name"], paths
            info["errors"].append(f"flow {flow['name']}: the capture kit refused its steps: {str(error)[:300]}")
            return None, load_steps(None, kit), info
    look_flow.fixture_png(scratch / "look-fixture.png")
    info.update(name=flow["name"], matched_paths=paths, steps_source=f"look-flows/{flow['name']}.json")
    return flow, steps, info


# The start both sides of a look with no route take (cmux#82857, 2026-12-14): a launch lands on Chief Home or on
# workspace-1's New Tab page (cmux-window-rules launch.rs fresh_landing), and the head's fresh copy and NIGHTLY's
# need not land alike, so a look shot two different screens and read the launch's difference as the change's. These
# steps make the sidebar Chief plus workspace-1 and show a New Tab page whatever the launch opened: a bulk close never
# closes the home workspace (layout_bulk.rs).
LOOK_START = [
    {"cmux": ["workspace", "create", "--empty", "--focus", "--name", "look-start"], "wait": 1.5},
    {"cmux": ["workspace", "look-start", "close", "--others"], "wait": 1.0},
    {"cmux": ["workspace", "look-start", "rename", "workspace-1"], "wait": 0.5},
    {"cmux": ["tab", "new-page"], "wait": 2.0},
]


def route_plan(planned: dict, flow_info: dict, read=None, registry: dict | None = None) -> tuple[list[dict], dict]:
    """The steps that put the copy on the screen the change shows (the `cmux ui goto` route its paths pick,
    scripts/cmux-next/ui_routes.py), run before the before and the after shots, and the receipt's `route` record
    {id, matched_paths, arrived, note, passes}. A launch opens Chief Home: without this every look of a sidebar or agent
    chat change shot Chief (Leo, 2026-12-08: "you guys need to be able to directly go form one place to the other").
    A flow or --state steps file names its own screens and starts from the launch, so it keeps the launch screen."""
    info = {"id": None, "matched_paths": [], "arrived": False, "note": None, "passes": []}
    if not str(flow_info.get("steps_source") or "").startswith("generic walk"):
        info["note"] = f"the steps ({flow_info.get('steps_source')}) name their own screens"
        return [], info
    try:
        table = ui_routes.load()
        entry, target, paths = ui_routes.pick_target(table, list(planned.get("changed") or []))
        if entry is None or target is None:
            info.update(id="look-start", note="no ui goto route shows the change's paths: both sides start from the "
                        "same screen (Chief plus workspace-1, on a New Tab page)")
            return list(LOOK_START), info
        if entry["id"] == "settings":
            surfaced = settings_route(planned, paths, info, read, target, registry)
            if surfaced is not None:
                return surfaced
        shown, steps, skipped = ui_routes.expand(table, target)
    except ui_routes.RouteError as error:
        info["note"] = f"ui goto routes: {error}"
        return [], info
    info.update(id=shown, matched_paths=paths[:20])
    if skipped:
        info["debug_only"] = skipped  # a NIGHTLY copy is a release build: no debug.* fixtures
    if entry["id"] == ui_routes.CHIEF:
        info.update(arrived=True, note="Chief Home is the change's screen, and a launch opens it")
        return [], info
    return steps, info


def settings_route(planned: dict, paths: list[str], info: dict, read, target: str, registry: dict | None = None):
    """The steps to the Settings page the change draws (ui_routes.settings_surface, from the Settings page registry)
    and the route record with its `surface` {category, title, setting, row, name}; None to take the file-name hint
    variant TARGET names. A Settings change no page can be named for records `unreached`, the loud reason the record
    fails with (ui_proof_verdict.py surface_problem), and takes no steps. Leo, 2026-12-15, on cutting the gate's noise:
    cmux#83006's look clicked Settings, landed on General, shot the same pixels twice and posted nothing."""
    try:
        surface = ui_routes.settings_surface(list(planned.get("changed") or []), read or (lambda _path: None),
                                             registry=registry)
    except ui_routes.RouteError as error:
        surface = {"category": None, "why": str(error)}
    info["matched_paths"] = paths[:20]
    if surface.get("category") is None:
        if target != "settings":
            info["note"] = f"no Settings page from the registry ({surface['why']}): the file-name hint {target}"
            return None
        name = "the Settings page this change draws"
        info.update(id="settings", surface={"name": name, "why": surface["why"]}, note=surface["why"],
                    unreached=ui_routes.surface_unreached(name, surface["why"]))
        return [], info
    name = f"Settings > {surface['title']}"
    info.update(id=f"settings/{surface['category']}", surface={**surface, "name": name},
                note=f"{name} ({surface['how']}: {surface['setting']})")
    return ui_routes.surface_steps(surface), info


SETTINGS_SCHEMA = "schemas/settings/settings-schema.json"


def head_registry(repo: Path, planned: dict) -> dict | None:
    """The Settings page registry as the change has it (SETTINGS_SCHEMA at its head, else its fork or base), None
    when no commit's copy reads. A fleet look's engine is an export of hot-verify's own scripts, with no schemas/:
    the engine's copy named no page, cmux#84001's look (step eff21763, 2026-12-15) recorded "no Settings page
    registry" and shot the main window, and cmux#83006's (step e02188b8) fell back to a file-name hint."""
    for ref in dict.fromkeys(r for r in (planned.get("head"), planned.get("fork"), planned.get("base")) if r):
        try:
            text = git(repo, "show", f"{ref}:{SETTINGS_SCHEMA}", check=False)
        except (OSError, subprocess.SubprocessError, LookError, Usage):
            continue
        if not text:
            continue
        try:
            return ui_routes.settings_registry(Path(f"{ref[:12]}:{SETTINGS_SCHEMA}"), text=text)
        except ui_routes.RouteError:
            continue
    return None


def unreached_refusal(route: dict) -> str | None:
    """The loud reason a look stops before it launches a copy: the route names the change's surface and no step
    reaches it (ui_routes.surface_unreached). Shots of another screen would read "not visible", which blames the
    change for the look's miss (cmux#84001, 2026-12-15: "captures-identical" on the main window)."""
    said = (route or {}).get("unreached")
    return str(said) if said else None


def web_pages(changed: list[str]) -> list[str]:
    """The pages (webviews/src/pages/NAME/) the change's paths draw."""
    return sorted({p.split("/")[3] for p in changed or [] if p.startswith("webviews/src/pages/") and p.count("/") >= 4})


# The bundled pages of a cmux NEXT .app, and the same folder in a published bundles root (web-overlay.sh APP_PAGES, PAGES).
APP_PAGES = "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages"
BUNDLE_PAGES = "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
# Close the tab the route opened: the copy's page loaded NIGHTLY's bundle before the swap, and a reopened tab is a new
# page, which loads what the overlay holds.
REOPEN = [{"cmux": ["action", "run", "closeTab"], "wait": 1.0}]


def page_chunks(index: Path) -> set[str]:
    """The script and style files a page's index.html names (its hashed chunk names), empty when unread."""
    try:
        text = index.read_text(errors="replace")
    except OSError:
        return set()
    return set(re.findall(r'(?:src|href)="[^"]*?([A-Za-z0-9_.-]+-[A-Za-z0-9]{6,}\.(?:js|css))"', text))


def swap_proof(asked: list[str], page: str, bundles: Path, app: Path) -> dict:
    """Whether the copy shows PAGE from the head's web: {"ok", "why"?, ...}. ASKED is what the copy asked the page
    log's server for since the install (look_page_log.Sink.asked_since): the server answers 404, so the copy takes
    each file from the overlay, and the names it asks for are the bundle it draws. BUNDLES is the installed bundles
    root, APP the copy's app. Fails, naming it, when the head's page is NIGHTLY's own bundle, when the copy never
    loaded the page again after the install, or when it asked only for NIGHTLY's chunks. cmux#83006's look (step
    e02188b8, 2026-12-15) opened Settings > Appearance before the swap and shot it after with NIGHTLY's dropdown:
    the reloaded overlay held the new tiles (its look with click-through steps showed them), the open page did not."""
    mine = page_chunks(bundles / BUNDLE_PAGES / page / "index.html")
    nightly = page_chunks(app / APP_PAGES / page / "index.html")
    if mine and mine == nightly:
        return {"ok": False, "page": page,
                "why": f"web swap did not take: served bundle hash == NIGHTLY's (the head's pages/{page} names "
                       f"NIGHTLY's own chunks, {', '.join(sorted(mine)[:2])}): the look cannot show the change"}
    paths = [p.split("?")[0] for p in asked]
    document = any(p.rstrip("/") in (f"/{page}", f"/{page}/index.html") for p in paths)
    names = {p.rsplit("/", 1)[-1] for p in paths}
    theirs, ours = sorted(names & (nightly - mine)), sorted(names & (mine - nightly))
    if not document:
        return {"ok": False, "page": page, "asked": len(paths),
                "why": f"web swap did not take: the copy never loaded pages/{page} again after the install (it asked "
                       f"its page server {len(paths)} times since, never for /{page}/): its shots would show "
                       "NIGHTLY's bundled page"}
    if theirs and not ours:
        return {"ok": False, "page": page, "asked": len(paths),
                "why": f"web swap did not take: served bundle hash == NIGHTLY's (pages/{page} loaded NIGHTLY's "
                       f"{', '.join(theirs[:2])}, none of the head's {len(mine)} chunks)"}
    return {"ok": True, "page": page, "asked": len(paths), "head_chunks": ours[:4]}


def change_lines(repo: Path, planned: dict):
    """READ(path) for settings_surface: the lines the change adds to PATH (a new file's whole text), None unread."""
    start = planned.get("fork") or planned.get("base")

    def read(path: str) -> str | None:
        if not start or not planned.get("head"):
            return None
        try:
            diff = git(repo, "diff", "--no-renames", "-U0", start, planned["head"], "--", path, check=False)
        except (OSError, subprocess.SubprocessError, LookError):
            return None
        lines = [line[1:] for line in (diff or "").splitlines() if line.startswith("+") and not line.startswith("+++")]
        return "\n".join(lines) or None
    return read


# action.run answers after about 2 s while the action goes on: {"error": {"code": "timeout", "data": {"state":
# "in_progress", "not_run": false, ...}}}. That step was taken, not failed. cmux#79690 (2026-12-11, 12-12): the
# agent-chat route's `workspace new --focus` answered so, arrive() stopped, and three looks shot Chief Home.
IN_PROGRESS = (re.compile(r'"code"\s*:\s*"timeout"'), re.compile(r'"state"\s*:\s*"in_progress"'),
               re.compile(r'"not_run"\s*:\s*false'))
IN_PROGRESS_CLI = (re.compile(r'action\.run did not finish within \d+ ms'),
                   re.compile(r'The change may still apply\.'))
IN_PROGRESS_SETTLE = 8.0


def still_running(said: str) -> bool:
    """Whether SAID (a step's error reply) says the app took the step and is still running it."""
    text = said or ""
    return all(p.search(text) for p in IN_PROGRESS) or all(p.search(text) for p in IN_PROGRESS_CLI)


def arrive(stage: str, steps: list[dict], sock: str, side: "Side", info: dict, env: dict | None = None) -> bool:
    """STEPS (route_plan's) on the copy before STAGE's shots, recorded in INFO's passes; stops at the first that
    fails. INFO["arrived"] says every pass got there: a release copy cannot read back its top page (that is
    debug.update_surfaces), so the steps answering is the evidence, and the shots show the rest.

    ENV is the environment the copy was launched with (a kit look's prepare_kit_home env), else the side's. The
    daemon's socket directory is scoped by HOME (cmux-daemon-launch-core runtime_scope): a kit copy runs on
    capture/home, so a route step under the look's own HOME dialed another scope's socket and answered "no cmux
    session is running" (cmux#74932 and about 15 other PRs, 2026-12-12: the look shot Chief Home)."""
    cli = side.app() / "Contents/Resources/bin/cmux"
    env = dict(env) if env is not None else {**os.environ, **side.env()}
    done = []
    for step in steps:
        started = time.monotonic()
        name = step.get("rpc") or " ".join(step.get("cmux") or [])
        try:
            if step.get("rpc"):
                answer = control_settings.send(lambda m, p: rpc(sock, m, p), step["rpc"], step.get("params") or {})
                ok, said = "error" not in answer, json.dumps(answer.get("error"), default=str)[:300]
                running = not ok and still_running(json.dumps(answer, default=str))
            else:
                ran = subprocess.run([str(cli), "--app-socket", sock, *step["cmux"]], capture_output=True, text=True,
                                     timeout=STEP_SECONDS, env=env)
                ok, said = ran.returncode == 0, (ran.stderr or ran.stdout)[-300:].strip()
                running = not ok and still_running(f"{ran.stdout}\n{ran.stderr}")
        except (OSError, ValueError, LookError, subprocess.SubprocessError) as error:
            ok, said, running = False, str(error)[:300], False
        if running:
            ok = True  # the app took the step and is still doing it: wait it out below, never stop the route here
        done.append({"step": name, "ok": ok, "ms": round((time.monotonic() - started) * 1000),
                     **({"in_progress": True} if running else {}), **({} if ok else {"error": said})})
        if not ok:
            break
        time.sleep(min(float(step.get("wait") or 0) + (IN_PROGRESS_SETTLE if running else 0), MAX_WAIT))
    got = bool(done) and all(d["ok"] for d in done)
    info["passes"].append({"stage": stage, "ok": got, "steps": done})
    info["arrived"] = all(p["ok"] for p in info["passes"])
    if not got:
        info["note"] = f"{stage}: {done[-1]['step']} failed: {done[-1].get('error')}" if done else f"{stage}: no steps"
    return got


def flow_pass(stage: str, flow: dict, steps: list, info: dict, ctx: dict) -> list[dict]:
    """The flow's STEPS once on the copy (STAGE "before" or "after"), recorded as out/flow/STAGE.mp4 (the copy's window)
    and STAGE.gif, its shots as out/flow/STAGE-NAME.png, then the flow's cleanup steps (the copy as the next pass
    needs it). Returns the steps' results; what went wrong goes in info["errors"]."""
    out, kit, pid = ctx["out"], ctx["kit"], ctx["pid"]
    work = ctx["scratch"] / f"flow-{stage}"
    folder = out / "flow"
    folder.mkdir(parents=True, exist_ok=True)
    video = None
    if not ctx["no_video"]:
        video = Video(folder, kit, stage, sock=ctx["sock"])
        try:
            video.start(pid)
        except LookError as error:
            info["errors"].append(f"flow {stage} video: {error}")
            video = None
    results: list[dict] = []
    try:
        work.mkdir(parents=True, exist_ok=True)
        results = run_kit_steps(kit, steps, pid, ctx["sock"], ctx["app"], work, env=ctx["env"],
                                prepared=ctx["prepared"])
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        info["errors"].append(f"flow {stage} steps: {type(error).__name__}: {str(error)[:300]}")
    finally:
        mp4 = None
        if video is not None:
            try:
                mp4 = video.stop()
            except LookError as error:
                info["errors"].append(f"flow {stage} video: {error}")
            if video.running:
                video.abandon()
            info.setdefault("video", {})[stage] = video.facts
            if mp4 is not None and not video.facts.get("window"):
                # A clip that is still the whole display shows what else runs on that Mac: never shipped.
                mp4.unlink(missing_ok=True)
                mp4 = None
                info["errors"].append(f"flow {stage} video: withheld, it is not the copy's window alone "
                                      f"({video.facts.get('display', 'unknown')})")
        if mp4 is not None:
            pending_gifs = ctx.get("pending_gifs")
            if isinstance(pending_gifs, list):
                pending_gifs.append((stage, mp4, folder / f"{stage}.gif"))
            else:
                why = make_flow_gif(mp4, folder / f"{stage}.gif")
                if why is not None:
                    info["errors"].append(f"flow {stage} gif: {why}")
                else:
                    info["gif"] = True
        elif video is None and ctx["no_video"]:
            info["errors"].append(f"flow {stage}: no video and no GIF (--no-video)")
    for index, entry in enumerate(results):
        if entry.get("ok") is False:
            info["errors"].append(f"flow {stage} step {index} ({entry.get('name')}): "
                                  f"{step_failure_note(entry.get('answer'))}")
    if len(results) < len(steps):
        info["errors"].append(f"flow {stage}: {len(results)} of {len(steps)} steps ran")
    shots = work / "steps"
    for png in sorted(shots.glob("*.png")) if shots.is_dir() else []:
        os.replace(png, folder / f"{stage}-{png.name}")
    for entry in results:
        if entry.get("shot"):
            entry["shot"] = f"flow/{stage}-{Path(entry['shot']).name}"
    if flow.get("cleanup"):
        try:
            cleanup_steps = kit.validate({"steps": flow["cleanup"]})
            cleanup_results = run_kit_steps(kit, cleanup_steps, pid, ctx["sock"], ctx["app"],
                                            work / "cleanup", env=ctx["env"], prepared=ctx["prepared"])
            for index, entry in enumerate(cleanup_results):
                if entry.get("ok") is False:
                    info["errors"].append(f"flow {stage} cleanup step {index} ({entry.get('name')}): "
                                          f"{step_failure_note(entry.get('answer'))}")
            if len(cleanup_results) < len(cleanup_steps):
                info["errors"].append(f"flow {stage} cleanup: {len(cleanup_results)} of {len(cleanup_steps)} steps ran")
        except (RuntimeError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
            info["errors"].append(f"flow {stage} cleanup: {str(error)[:300]}")
    return results


FAKE_CHAT_NAMES = {"claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "muse": "Muse Code"}
# The test agent's FAKE_STABLE_IDS seed: it names each cmux message id by its order in the chat, so a flow's before
# and after passes echo the same text and their shots differ only by the change (cmux#74932, 2026-12-14: the two
# passes' shots differed in the daemon's random msg_ ids alone).
LOOK_ID_SEED = "look"


def fake_chat_state(steps: list, scratch: Path, state: str | None = None, flow: dict | None = None) -> str | None:
    """Bind every chat, including compare cleanup, to the isolated test agent.

    The capture kit installs one profile. Both --state and path-selected flows must use it even when
    called without a wrapper. Keep the scenario's switches and the original state file intact.
    """
    all_steps = [*steps, *((flow or {}).get("cleanup") or [])]
    chats = [s["chat"] for s in all_steps if isinstance(s, dict) and isinstance(s.get("chat"), dict)]
    if not chats:
        return state
    data = json.loads(Path(state).read_text()) if state else {}
    spec = data.get("fakeHarness", (flow or {}).get("fakeHarness"))
    if spec is None or spec is False:
        named = next((c["harness"] for c in chats if isinstance(c.get("harness"), str)
                      and re.fullmatch(r"[a-z][a-z0-9-]{0,31}", c["harness"])), "claude")
        spec = {"id": named, "name": FAKE_CHAT_NAMES.get(named, named.capitalize()), "family": named}
    elif spec is True:
        spec = {}
    if not isinstance(spec, dict) or not isinstance(spec.get("env", {}), dict):
        raise Usage("fakeHarness must be a boolean or an object with optional env settings")
    # Match the kit's default id for fakeHarness: true and preserve explicit seeds.
    named = spec.get("id", "fake")
    for chat in chats:
        chat["harness"] = named
    # Built-in flows use a provider id for the look of that provider, even with a synthetic agent.
    if not state and named in FAKE_CHAT_NAMES:
        spec = {"name": FAKE_CHAT_NAMES[named], "family": named, **spec}
    fake = {**spec, "id": named, "env": {"FAKE_STABLE_IDS": LOOK_ID_SEED, **spec.get("env", {})}}
    path = scratch / "fake-chat-state.json"
    path.write_text(json.dumps({"fakeHarness": fake, "tunables": data.get("tunables")}))
    return str(path)


def look(args, repo, planned, side, the_app, out, receipt, phases, began, built: bool = False) -> int:
    kit = load_kit(args.kit)
    scratch = Path(tempfile.mkdtemp(prefix="hot-verify-look-"))
    flow, steps, flow_info = choose_flow(args, planned, kit, scratch)
    home_state = fake_chat_state(steps, scratch, args.state, flow) if kit is not None else args.state
    refused = video_refusal(flow, getattr(args, "no_video", False))
    if refused:
        shutil.rmtree(scratch, ignore_errors=True)
        raise Usage(refused)
    receipt["flow"] = flow_info
    if isinstance(flow_info.get("host_world"), dict):
        receipt["host_world"] = flow_info["host_world"]
    route_steps, receipt["route"] = route_plan(planned, flow_info, read=change_lines(repo, planned),
                                               registry=head_registry(repo, planned))
    refused = unreached_refusal(receipt["route"])
    if refused:
        shutil.rmtree(scratch, ignore_errors=True)
        receipt["errors"].append(refused)
        log(refused)
        return finish(out, receipt, phases, began, EXIT_FAILED)
    surface = receipt["route"].get("surface") or {}
    if surface.get("category") and flow is None and kit is None and not args.state:
        # The route opened the change's Settings page: its shot is the walk (the generic walk's New Tab and bare
        # Settings would leave that page).
        steps = [{"shot": "settings-" + re.sub(r"[^a-z0-9-]", "-", str(surface["category"]).lower())[:40]}]
    # Steps that name shots run on both copies, before and after the change, each before its theme pair: the
    # step shots are then a before/after pair the record diffs (before/steps/NAME.png against steps/NAME.png). Before
    # this they ran on the after copy alone, the record diffed only the theme pair, which a click-through had left on
    # another screen, and a look on the right page read "no change" (cmux#83006's steps/appearance-theme.png showed
    # the new tiles; 2026-12-15).
    paired = flow is None and kit is None and any(isinstance(s, dict) and "shot" in s for s in steps)
    engine = steps_engine(args.state)
    receipt["app"]["engine"] = engine
    shoot = Shooter(kit)
    rules = rules_for(repo)
    src_tree = resolve_tree(planned, args.source)
    video = None
    prepared = None
    step_env = None
    page_log = None
    look_web_prefetch: LookWebPrefetch | None = None
    pending_gifs: list[tuple[str, Path, Path]] = []
    gif_pool: concurrent.futures.ThreadPoolExecutor | None = None
    gif_futures: list[tuple[str, concurrent.futures.Future]] = []
    bc_cache: baseline_cache.BaselineCache | None = None
    bc_key: baseline_cache.BaselineCacheKey | None = None
    before_cache_stored = False
    bc_telemetry: dict = {}

    def reusable_running_look(app: Path) -> tuple[int, str, Repaint] | None:
        """Reuse an already-running warm copy of APP when --reuse-side is set and no binary/home state differs."""
        hw_flow_path = (flow_info.get("host_world") or {}).get("flow_path") if isinstance(flow_info, dict) else None
        hw_env = (flow or {}).get("host_world_env") if isinstance(flow, dict) else None
        if (not getattr(args, "reuse_side", False) or kit is not None or built_app is not None
                or bool(host_world_launch_args(args.state or hw_flow_path, hw_env))):
            return None
        if planned.get("ffi_baseline") or "rust" in (planned.get("layers") or []):
            return None
        if not side.exists():
            return None
        state = side.state()
        if state.get("look_app") != app_info(app) or state.get("look_engine") != engine:
            return None
        if state.get("look_mutated_binary"):
            return None
        pid = side.running_pid()
        if pid is None:
            return None
        sock = control_socket(pid, side.socket())
        if not sock:
            return None
        # Clear any web overlay or dev server from the prior look so before shots see clean base app.
        with contextlib.suppress(OSError, subprocess.SubprocessError, LookError):
            subprocess.run(["bash", str(HERE / "web-overlay.sh"), "off"], env={**os.environ, **side.env()},
                           capture_output=True, text=True, timeout=60)
        if isinstance(getattr(shoot, "sockets", None), dict):
            shoot.sockets[pid] = sock
        repaint = Repaint(shoot, pid, scratch)
        repaint.wait("warm side reset", REPAINT_THEME)
        receipt["side_reused"] = True
        return pid, sock, repaint

    def copy_of(app: Path):
        """A fresh side copy of APP, launched (or reused when --reuse-side matches): pid, socket, repaint."""
        nonlocal prepared, step_env
        reused = reusable_running_look(app)
        if reused is not None:
            return reused
        if side.exists():
            errors = side.stop()
            if errors:
                raise LookError("; ".join(errors))
        if prepared is not None:
            prepared.finish()
            prepared = None
        if side.exists():
            side.run("remove", timeout=300)
        side.run(*side_make_args(app), timeout=600)
        if kit is not None:
            step_env, prepared = prepare_kit_home(
                kit,
                home_state,
                repo,
                planned["head"],
                side,
                engine,
                flow_fake=None if args.state else (flow or {}).get("fakeHarness"),
            )
            side.remember(capture_kit=str(Path(kit.__file__).parent))
            receipt["preparation"] = prepared.notes
        set_browser_engine(Path(side.env()["CMUX_NEXT_CONFIG_FILE"]), engine)
        if planned.get("ffi_baseline"):
            receipt["ffi_baseline"] = apply_ffi_baseline(rules, planned, side)
        # The kit's Recorder records the main display (Video), so a kit look shows the copy there; else the copy
        # is parked on a display no person looks at (side-instance.sh launch, "parked") and shot by its window.
        launch_args = ["--shown", *kit_launch_args(step_env), "--", *KIT_APP_ARGS] if kit is not None else []
        hw_flow_path = (flow_info.get("host_world") or {}).get("flow_path") if isinstance(flow_info, dict) else None
        hw_env = (flow or {}).get("host_world_env") if isinstance(flow, dict) else None
        hw_args = host_world_launch_args(args.state or hw_flow_path, hw_env)
        if hw_args:
            cut = launch_args.index("--") if "--" in launch_args else len(launch_args)
            launch_args = [*launch_args[:cut], *hw_args, *launch_args[cut:]]
        launched = side.run("launch", *launch_args, timeout=launch_seconds())
        found = re.search(r"pid (\d+)", launched)
        if not found:
            raise LookError(f"side-instance.sh launch said no pid: {launched[-200:]}")
        pid = int(found.group(1))
        named = side.socket()
        sock = copy_socket(side, pid, named)
        if isinstance(getattr(shoot, "sockets", None), dict):  # a test's stand-in shooter keeps no sockets
            shoot.sockets[pid] = sock
        until("the copy's window", WINDOW_SECONDS, lambda: window_id(pid) if kit is None else True)
        side.remember(look_app=app_info(app), look_engine=engine,
                      look_mutated_binary=bool(planned.get("ffi_baseline") or "rust" in (planned.get("layers") or []) or built_app is not None))
        repaint = Repaint(shoot, pid, scratch)
        repaint.wait("launch", REPAINT_LAUNCH)
        return pid, sock, repaint

    try:
        built_app = None
        swapped = bool(built and getattr(args, "head_app", None))
        if swapped:
            # The head's Swift a fleet Mac swapped into a copy of NIGHTLY (scripts/measure/ui-proof-look.sh): its
            # web and rust layers still go in after it, as onto NIGHTLY's copy.
            built_app = real_app(args.head_app)
            if built_app is None:
                raise LookError(f"--head-app {args.head_app} is not an app")
        elif built and getattr(args, "prebuilt_fleet_app", None):
            # A caller (cmuxterm-hq's hot-verify kit) built the head's fleet app already, outside its cache lock.
            built_app = real_app(args.prebuilt_fleet_app)
            if built_app is None:
                raise LookError(f"--prebuilt-fleet-app {args.prebuilt_fleet_app} is not an app")
        elif built:
            # First, so a build that fails or times out costs no copy and no shots.
            with phases("app-build"):
                built_app = build_swift_app(repo, planned, args.source, scratch)
        if (built_app is None or swapped) and "web" in planned["layers"] and src_tree is None:
            look_web_prefetch = LookWebPrefetch(planned, app_abi=hot().app_abi(built_app or the_app))
            if not getattr(args, "as_shipped", False):
                try:
                    if planned["head"] in origin_heads(repo, planned["head"], planned.get("pr")):
                        planned["origin_verified"] = True
                except (Usage, LookError, OSError, subprocess.SubprocessError):
                    pass

        nightly_sha_raw = str((receipt.get("app") or {}).get("commit") or "")
        # Info.plist CMUXCommit is typically a 7-char short SHA (e.g. "2f4b198"), while baseline_cache requires
        # a full 40-char hex SHA. Resolve clean short SHAs from planned["base"] (when uncustomized and prefix-matched)
        # or git rev-parse so real NIGHTLY looks actually hit the baseline cache instead of 100% invalid-nightly-sha.
        if re.fullmatch(r"[0-9a-fA-F]{7,39}", nightly_sha_raw):
            planned_base = str(planned.get("base") or "")
            if (not planned.get("custom_base") and re.fullmatch(r"[0-9a-fA-F]{40}", planned_base)
                    and planned_base.lower().startswith(nightly_sha_raw.lower())):
                nightly_sha_raw = planned_base.lower()
            else:
                resolved = git(repo, "rev-parse", "--verify", f"{nightly_sha_raw}^{{commit}}", check=False).strip()
                if re.fullmatch(r"[0-9a-fA-F]{40}", resolved):
                    nightly_sha_raw = resolved.lower()
        app_version = str((receipt.get("app") or {}).get("version") or "")
        paired_shot_names = [str(s["shot"]) for s in steps if isinstance(s, dict) and s.get("shot")] if paired else []
        want_flow_video = bool(flow is not None and not args.no_video)
        bc_bypass = baseline_cache.bypass_reason(
            nightly_sha=nightly_sha_raw,
            fresh_before=bool(getattr(args, "fresh_before", False)),
            readback=bool(getattr(args, "readback", False)),
            ffi_baseline=bool(planned.get("ffi_baseline")),
            custom_base=bool(planned.get("custom_base")),
        )
        state_sha = ""
        if bc_bypass is None and args.state:
            try:
                state_sha = baseline_cache.file_sha256(Path(args.state))
            except OSError:
                bc_bypass = "unreadable-state"
        bc_cache: baseline_cache.BaselineCache | None = None
        bc_key: baseline_cache.BaselineCacheKey | None = None
        before_cached = False
        before_cache_stored = False
        bc_telemetry: dict = {
            "enabled": baseline_cache.cache_enabled() and bc_bypass not in ("disabled", "fresh-before"),
            "hit": False,
            "stored": False,
            "bypass_reason": bc_bypass,
            "key": None,
            "nightly_sha": nightly_sha_raw,
            "saved_before_run": False,
            "skipped_before_app_launch": False,
        }
        if bc_bypass is None:
            hw_meta = flow_info.get("host_world") if isinstance(flow_info.get("host_world"), dict) else {}
            geom = baseline_cache.detect_display_geometry(main_display_points_fn=main_display_points)
            bc_key = baseline_cache.build_cache_key(
                nightly_sha=nightly_sha_raw,
                app_version=app_version,
                flow_id=flow.get("name") if isinstance(flow, dict) else None,
                suite_name=hw_meta.get("suite"),
                fixture_digest=hw_meta.get("fixture_digest"),
                route_id=receipt["route"].get("id"),
                route_steps=route_steps,
                paired=paired,
                paired_steps=steps if paired else (),
                flow_steps=steps if flow is not None else (),
                flow_cleanup=(flow.get("cleanup") or ()) if isinstance(flow, dict) else (),
                want_flow_video=want_flow_video,
                kit_mode=kit is not None,
                state_sha=state_sha,
                engine=engine,
                theme_mode="light+dark",
                themes=THEMES,
                display_scale=geom["display_scale"],
                display_points=geom["display_points"],
                window_size=geom["window_size"],
            )
            bc_cache = baseline_cache.BaselineCache()
            with phases("baseline-cache"):
                restored = bc_cache.restore(
                    bc_key,
                    out,
                    expected_paired_shots=paired_shot_names,
                    flow_active=flow is not None,
                    want_flow_video=want_flow_video,
                )
            bc_telemetry["key"] = bc_key.key
            bc_telemetry["nightly_sha"] = bc_key.nightly_sha
            if restored.hit:
                before_cached = True
                meta = restored.metadata
                if route_steps and isinstance(meta.get("route_before_pass"), dict):
                    receipt["route"].setdefault("passes", []).append(dict(meta["route_before_pass"]))
                    receipt["route"]["arrived"] = all(p.get("ok") for p in receipt["route"]["passes"])
                if paired and isinstance(meta.get("before_steps"), list):
                    receipt["before_steps"] = list(meta["before_steps"])
                if isinstance(meta.get("theme_readback_skipped_before"), list) and meta["theme_readback_skipped_before"]:
                    receipt.setdefault("theme_readback_skipped", []).extend(meta["theme_readback_skipped_before"])
                if flow is not None:
                    if isinstance(meta.get("flow_before_video"), dict):
                        flow_info.setdefault("video", {})["before"] = dict(meta["flow_before_video"])
                    if want_flow_video:
                        gif_path = out / "flow" / "before.gif"
                        mp4_path = out / "flow" / "before.mp4"
                        if gif_path.is_file() and gif_path.stat().st_size > 0:
                            flow_info["gif"] = True
                        elif mp4_path.is_file():
                            pending_gifs.append(("before", mp4_path, gif_path))
                bc_telemetry.update(
                    hit=True,
                    saved_before_run=True,
                    skipped_before_app_launch=built_app is not None,
                    restored_files=list(restored.restored_files),
                    restore_ms=restored.restore_ms,
                    source=restored.source or "local",
                )
                log(
                    f"baseline cache HIT ({bc_key.key}, nightly {bc_key.nightly_sha[:12]}): "
                    f"restored {len(restored.restored_files)} files in {restored.restore_ms:.1f} ms, "
                    f"skipping before run" + (" and NIGHTLY app launch" if built_app is not None else "")
                )
            elif restored.corrupt_reason:
                bc_telemetry["corrupt_fallback"] = True
                bc_telemetry["corrupt_reason"] = restored.corrupt_reason
                log(f"baseline cache FALLBACK ({bc_key.key}): {restored.corrupt_reason}; running fresh before")
        receipt["baseline_cache"] = bc_telemetry

        pid, sock, repaint = None, None, None
        if not (before_cached and built_app is not None):
            with phases("side"):
                pid, sock, repaint = copy_of(the_app)
        before_ok = True
        flow_before_results: list[dict] | None = None
        if not before_cached:
            readback_before_start = len(receipt.get("theme_readback_skipped") or [])
            with phases("before"):
                try:
                    if route_steps:
                        arrive("before", route_steps, sock, side, receipt["route"], env=step_env)
                    if paired:
                        receipt["before_steps"] = run_steps(steps, pid, sock, side.app(), out / "before", shoot)
                    theme_pair("before", out, sock, pid, repaint, shoot, receipt, side=side)
                except LookError as error:
                    if built_app is None:
                        raise
                    # The before shots are NIGHTLY's own copy, not the change: when it cannot be driven (cmux#78225's
                    # look, 2026-12-10: its settings writer never connected), the head's own app, with its own
                    # bundled CLI and daemon, is still the look. Its after shots go on; the record says before is missing.
                    before_ok = False
                    # A pair showing one theme twice is gone already (theme_pair): never posted as before.
                    receipt["before_skipped"] = str(error)[:600]
                    receipt["errors"].append(f"before (NIGHTLY's copy, not the change): {str(error)[:400]}")
                    log(f"before: NIGHTLY's copy could not be driven; the look goes on with the head's app: {error}")

        def flow_ctx() -> dict:
            return {"out": out, "kit": kit, "pid": pid, "sock": sock, "app": side.app(), "env": step_env,
                    "prepared": prepared, "scratch": scratch, "no_video": args.no_video,
                    "pending_gifs": pending_gifs}

        if not before_cached and flow is not None and before_ok:
            # The flow's steps on the NIGHTLY copy, before the change goes in: the motion the change moves from.
            with phases("flow-before"):
                flow_before_results = flow_pass("before", flow, steps, flow_info, flow_ctx())

        if not before_cached and bc_cache is not None and bc_key is not None:
            store_skip = None
            if not before_ok:
                store_skip = "before-failed"
            elif receipt.get("errors"):
                store_skip = "receipt-errors"
            elif flow is not None and flow_info.get("errors"):
                store_skip = "flow-before-errors"
            elif route_steps and not receipt["route"].get("arrived"):
                store_skip = "route-not-arrived"
            elif paired and not all(
                isinstance(s, dict) and s.get("ok", not s.get("error"))
                for s in (receipt.get("before_steps") or [])
            ):
                store_skip = "before-steps-failed"
            elif flow is not None and (
                flow_before_results is None
                or len(flow_before_results) < len(steps)
                or any(r.get("ok") is False for r in flow_before_results)
            ):
                store_skip = "flow-before-incomplete"
            if store_skip is None:
                route_before_pass = next(
                    (p for p in (receipt["route"].get("passes") or []) if p.get("stage") == "before"),
                    None,
                )
                readback_notes = list((receipt.get("theme_readback_skipped") or [])[readback_before_start:])
                before_meta = {
                    **({"route_before_pass": route_before_pass} if route_before_pass else {}),
                    **({"before_steps": receipt["before_steps"]} if paired and "before_steps" in receipt else {}),
                    **({"flow_before_video": (flow_info.get("video") or {}).get("before")}
                       if flow is not None and (flow_info.get("video") or {}).get("before") else {}),
                    **({"theme_readback_skipped_before": readback_notes} if readback_notes else {}),
                }
                flow_shot_rels = [
                    str(r["shot"]) for r in (flow_before_results or [])
                    if isinstance(r, dict) and r.get("shot")
                ]
                stored = bc_cache.store(
                    bc_key,
                    out,
                    metadata=before_meta,
                    paired_shots=paired_shot_names,
                    flow_active=flow is not None,
                    flow_shots=flow_shot_rels,
                    want_flow_video=want_flow_video,
                )
                if stored.stored:
                    before_cache_stored = True
                    bc_telemetry["stored"] = True
                    bc_telemetry["stored_files"] = list(stored.stored_files)
                    log(
                        f"baseline cache STORED ({bc_key.key}, nightly {bc_key.nightly_sha[:12]}): "
                        f"{len(stored.stored_files)} files"
                    )
                else:
                    bc_telemetry["store_skipped_reason"] = stored.skip_reason
                    log(f"baseline cache store skipped ({bc_key.key}): {stored.skip_reason}")
            else:
                bc_telemetry["store_skipped_reason"] = store_skip
        def start_video():
            with phases("video"):
                started = Video(out, kit, sock=sock)
                try:
                    side.remember(recorder_pid=started.start(pid), recorder_name=started.name)
                except LookError as error:
                    receipt["errors"].append(f"video: {error}")
                    return None
                return started

        # A built app is a new copy and a new process: the video starts on it, after the swap.
        if not args.no_video and built_app is None:
            video = start_video()
        handed = time.monotonic()
        applied = {}
        with phases("apply"):
            if built_app is not None:
                pid, sock, repaint = copy_of(built_app)
                if route_steps:
                    # A new copy launched on Chief Home again.
                    arrive("after", route_steps, sock, side, receipt["route"], env=step_env)
                applied["app"] = ({"how": "the head's Swift swapped into a copy of NIGHTLY (swap-binary.sh)",
                                   "commit": planned.get("daemon_from") or planned["head"]} if swapped else
                                  {"how": "fleet app build of the head (a fresh side copy)", "commit": planned["head"]})
                if not args.no_video:
                    video = start_video()
            if (built_app is None or swapped) and "rust" in planned["layers"]:
                given = Path(args.rust_binary).resolve() if getattr(args, "rust_binary", None) else None
                head_binary = (Path(args.rust_binary_head).resolve() if getattr(args, "rust_binary_head", None)
                               else None)
                applied["rust"] = apply_rust(rules, planned, src_tree, side, scratch, given, head_binary)
            if (built_app is None or swapped) and "web" in planned["layers"]:
                if not getattr(args, "no_page_log", False):
                    config = Path(side.env()["CMUX_NEXT_CONFIG_FILE"])
                    page_log = look_page_log.Sink(out, config.parent / "web-dev.json")
                installed = time.time()
                applied["web"] = apply_web(
                    rules, planned, src_tree, side, scratch, page_log=page_log,
                    **({"prefetch": look_web_prefetch} if look_web_prefetch is not None else {}),
                )
                # The copy's pages reload on the new overlay: wait for the window to change from the before shot
                # and settle. When a look flow is about to open its own fresh pane (no route_steps, sitting on Chief
                # Home), polling Chief Home for 20s waiting for pixels to change wastes time; just wait for settle.
                dev = applied["web"].get("how") == "dev server"
                if (flow is not None and not route_steps) or (before_cached and built_app is None and route_steps):
                    repaint.wait("the web reload", REPAINT_FLOW_WEB, changed=False)
                else:
                    repaint.wait("the web reload", REPAINT_DEV_SERVER if dev else REPAINT_WEB, changed=True)
                page = str(receipt["route"].get("id") or "").split("/")[0]
                if before_cached and built_app is None and route_steps:
                    # Before was restored from cache, so the route tab was never opened on NIGHTLY's bundle:
                    # navigate directly on the newly installed overlay before taking after shots.
                    arrive("after", route_steps, sock, side, receipt["route"], env=step_env)
                    repaint.wait("the reopened page", REPAINT_WEB)
                    if page in web_pages(planned.get("changed") or []) and page_log is not None and applied["web"].get("key"):
                        proof = swap_proof(page_log.asked_since(installed), page,
                                           cache_dir() / "web-bundles" / applied["web"]["key"], side.app())
                        applied["web"]["proof"] = proof
                        if not proof["ok"]:
                            receipt["applied"] = applied
                            raise LookError(proof["why"])
                elif (route_steps and page in web_pages(planned.get("changed") or []) and page_log is not None
                        and applied["web"].get("key")):
                    # The route's page opened before the swap, on NIGHTLY's bundle: open it again, then prove the
                    # copy drew it from the head's bundles before any after shot.
                    arrive("after", REOPEN + route_steps, sock, side, receipt["route"], env=step_env)
                    repaint.wait("the reopened page", REPAINT_WEB)
                    proof = swap_proof(page_log.asked_since(installed), page,
                                       cache_dir() / "web-bundles" / applied["web"]["key"], side.app())
                    applied["web"]["proof"] = proof
                    if not proof["ok"]:
                        receipt["applied"] = applied
                        raise LookError(proof["why"])
            elif before_cached and built_app is None and route_steps:
                # Non-web hot-swap (e.g. rust-only) with cached before: open the route on the after copy.
                arrive("after", route_steps, sock, side, receipt["route"], env=step_env)
                repaint.wait("the route", REPAINT_THEME)
        receipt["applied"] = applied
        with phases("after"):
            def first_shot() -> None:
                receipt["edit_to_visible_s"] = round(time.monotonic() - handed, 3)
                pushed = commit_time(repo, planned["head"])
                if pushed is not None:
                    receipt["push_to_first_shot_s"] = round(time.time() - pushed, 3)
            if paired:
                receipt["steps"] = run_steps(steps, pid, sock, side.app(), out, shoot)
            # A new copy's first theme may be the one it launched in, as before's was. A pair that shows one theme
            # twice is removed and the look is not looked; the steps below still run, so their shots come back.
            theme_pair("after", out, sock, pid, repaint, shoot, receipt, side=side,
                       first_changed=(built_app is None and not before_cached), tolerate=True, on_first=first_shot)
        if should_stop_video_before_steps(video, flow, steps):
            # `flow_pass("after")` starts its own `Video` (via `window.record` or CuaDriver), and each backend runs
            # one recording at a time: end the look's video here so `flow after` does not collide with it. For
            # non-flow steps, `window.record` runs beside CuaDriver step clips while a CuaDriver look video ends here.
            video = stop_video(video, receipt, side, phases)
        with phases("steps"):
            if paired:
                pass  # taken with the after shots, as with the before ones
            elif flow is not None:
                receipt["steps"] = flow_pass("after", flow, steps, flow_info, flow_ctx())
            else:
                receipt["steps"] = (run_kit_steps(kit, steps, pid, sock, side.app(), out,
                                                  env=step_env, prepared=prepared) if kit is not None
                                    else run_steps(steps, pid, sock, side.app(), out, shoot))
        if video is not None:
            video = stop_video(video, receipt, side, phases)
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as error:
        receipt["errors"].append(f"{type(error).__name__}: {str(error)[:error_chars(error)]}")
    finally:
        if pending_gifs:
            if not shutil.which("ffmpeg"):
                with contextlib.suppress(LookError, OSError, subprocess.SubprocessError):
                    swift_tool(HERE / "media/make-gif.swift")
            gif_pool = concurrent.futures.ThreadPoolExecutor(max_workers=min(2, len(pending_gifs)))
            gif_futures = [(stage, gif_pool.submit(make_flow_gif, mp4, gif_dest))
                           for stage, mp4, gif_dest in pending_gifs]
        if video is not None and video.running:
            video.abandon()
        if page_log is not None and page_log.server is not None:
            # Before the copy stops: each shot takes the DOM snapshot that was live when it was written.
            try:
                receipt["page_log"] = page_log.attach(out)
            except OSError as error:
                receipt["errors"].append(f"page log: {error}")
            page_log.stop()
            if args.watch:
                # The copy keeps running with no sink: web-dev.json names no server again, so its pages load the
                # overlay with the app's own start check, as a look without a page log leaves them.
                with contextlib.suppress(OSError, subprocess.SubprocessError, LookError):
                    subprocess.run(["bash", str(HERE / "web-overlay.sh"), "server", "off"], env={**os.environ, **side.env()},
                                   capture_output=True, text=True, timeout=60)
        keep_warm = (bool(getattr(args, "keep_side", False)) and kit is None and built_app is None
                     and not planned.get("ffi_baseline") and "rust" not in (planned.get("layers") or []))
        if not args.watch and not keep_warm:
            with phases("stop"):
                receipt["errors"] += side.stop()
            if prepared is not None:
                prepared.finish()
            shutil.rmtree(scratch, ignore_errors=True)
        elif keep_warm and not args.watch:
            # Leave the warm side copy running for subsequent --reuse-side looks after clearing the overlay.
            with contextlib.suppress(OSError, subprocess.SubprocessError, LookError):
                subprocess.run(["bash", str(HERE / "web-overlay.sh"), "off"], env={**os.environ, **side.env()},
                               capture_output=True, text=True, timeout=60)
            shutil.rmtree(scratch, ignore_errors=True)
            log(f"keeping warm side {side.name} running for --reuse-side")
        else:
            log(f"watching: {side.name} keeps running; hot-verify.py stop --side {side.name} ends it")
        if gif_futures:
            with phases("flow-gif"):
                finish_flow_gifs(gif_futures, flow_info)
        if gif_pool is not None:
            gif_pool.shutdown(wait=True)
        if (before_cache_stored and bc_cache is not None and bc_key is not None
                and flow is not None and (out / "flow" / "before.gif").is_file()
                and not any(str(e).startswith("flow before gif:") for e in (flow_info.get("errors") or []))):
            if bc_cache.attach_file(bc_key, out, "flow/before.gif", metadata_updates={"flow_gif": True}):
                if "flow/before.gif" not in (bc_telemetry.get("stored_files") or []):
                    bc_telemetry.setdefault("stored_files", []).append("flow/before.gif")
    if flow is not None and "steps" not in receipt:
        flow_info["errors"].append(f"flow {flow['name']}: its steps never ran on the copy with the change in")
    receipt["errors"] += [f"flow: {error}" for error in flow_info["errors"]]
    step_pairs = paired and any((out / "before" / "steps" / p.name).is_file() for p in (out / "steps").glob("*.png"))
    looked = "applied" in receipt and (step_pairs or all((out / "after" / f"{mode}.png").is_file()
                                                         for mode in ("light", "dark")))
    return finish(out, receipt, phases, began, EXIT_LOOKED if looked else EXIT_FAILED)


def resolve_tree(planned: dict, source: str) -> Path | None:
    kind, _, value = source.partition(":")
    if kind != "dir":
        return None
    return Path(git(Path(value or "."), "rev-parse", "--show-toplevel"))


def command_stop(args) -> int:
    side = Side(args.side)
    errors = side.stop()
    if not errors and getattr(args, "remove", False) and side.exists():
        try:
            side.run("remove", timeout=300)
        except (LookError, subprocess.SubprocessError) as error:
            errors.append(str(error))
    for error in errors:
        log(error)
    return EXIT_FAILED if errors else EXIT_LOOKED


# ---------------------------------------------------------------- the golden copy: the closest published build


def appcast_builds(text: str, kind: str) -> list[dict]:
    """A Sparkle feed's builds, newest first: {kind, commit, label, url}. The commit is the item's
    cmux:sourceCommit (the NIGHTLY feed), else the commit its release notes link names (the tip feed); an item
    with neither, or with no https enclosure, is not a candidate."""
    try:
        items = list(ElementTree.fromstring(text).iter("item"))
    except ElementTree.ParseError:
        return []
    builds = []
    for item in items:
        commit = (item.findtext(f"{{{CMUX_XML}}}sourceCommit") or "").strip()
        if not SHORT_SHA.fullmatch(commit):
            found = re.search(r"/commit/([0-9a-f]{40})", item.findtext(f"{SPARKLE}fullReleaseNotesLink") or "")
            commit = found.group(1) if found else ""
        enclosure = item.find("enclosure")
        url = enclosure.get("url", "") if enclosure is not None else ""
        if commit and url.startswith("https://"):
            builds.append({"kind": kind, "commit": commit, "url": url,
                           "label": item.findtext(f"{SPARKLE}shortVersionString") or item.findtext("title") or ""})
    return builds


def cmux_ci() -> str | None:
    """The fleet client (`cmux-ci`), when this Mac has one: fleet Macs and the team's own do."""
    found = shutil.which("cmux-ci")
    if found:
        return found
    kept = Path.home() / ".local/bin/cmux-ci"
    return str(kept) if os.access(kept, os.X_OK) else None


def fleet_build(repo: Path, anchor: str, notes: list[str]) -> dict | None:
    """The nearest finished fleet app build (`cmux-ci build cmux`, which feat-cmux-next's own commits get as
    `ahead-*` builds) on ANCHOR or one of its first-parents, GOLDEN_FLEET_DEPTH at most; None without cmux-ci."""
    tool = cmux_ci()
    if tool is None:
        return None
    for commit in git(repo, "rev-list", "--first-parent", "-n", str(GOLDEN_FLEET_DEPTH), anchor).split():
        try:
            done = subprocess.run([tool, "status", "--ref", commit], capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.SubprocessError) as error:
            notes.append(f"fleet builds: cmux-ci status did not answer ({error})")
            return None
        if done.returncode != 0:
            notes.append(f"fleet builds: cmux-ci status --ref exited {done.returncode} (no controller?)")
            return None
        try:
            jobs = json.loads(done.stdout or "[]")
        except ValueError:
            jobs = []
        finished = sorted((job for job in jobs if isinstance(job, dict) and job.get("kind") == "cmux"
                           and job.get("state") == "done" and job.get("artifact")),
                          key=lambda job: str(job.get("updated_at") or ""), reverse=True)
        if finished:
            job = finished[0]
            return {"kind": "fleet", "commit": commit, "job": str(job.get("id")),
                    "label": str(job.get("tag") or job.get("id"))}
    return None


def golden_candidates(repo: Path, anchor: str, installed: str | None, notes: list[str]) -> list[dict]:
    """The published app builds a tree at ANCHOR (its merge base with feat-cmux-next) could be swapped into, nearest
    to ANCHOR first, a nightly before a DEV build at the same distance: the NIGHTLY feed's builds, the tip feed's
    signed DEV builds, and the nearest finished fleet build. Only builds on ANCHOR or behind it: a newer one has
    commits the tree lacks. INSTALLED (the installed NIGHTLY's commit, already planned) is left out."""
    found = []
    for kind, feed in (("nightly", NIGHTLY_FEED), ("tip", TIP_FEED)):
        text = fetch_text(feed)
        if text is None:
            notes.append(f"{kind} feed: {feed} did not answer")
        found += appcast_builds(text or "", kind)
    if (fleet := fleet_build(repo, anchor, notes)) is not None:
        found.append(fleet)
    if any(not has_commit(repo, build["commit"]) for build in found):
        # A build of a commit this clone has not fetched yet: feat-cmux-next once, then whatever is still missing
        # is not a candidate.
        fetch_upstream(repo, f"+refs/heads/{BASE_BRANCH}:refs/remotes/origin/{BASE_BRANCH}", check=False)
    ranked, seen = [], {installed} if installed else set()
    for build in found:
        commit = git(repo, "rev-parse", "--verify", "-q", f"{build['commit']}^{{commit}}", check=False)
        if not SHA.fullmatch(commit) or commit in seen:
            continue
        seen.add(commit)
        if subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", commit, anchor],
                          capture_output=True).returncode != 0:
            continue
        behind = int(git(repo, "rev-list", "--count", f"{commit}..{anchor}") or 0)
        ranked.append({**build, "commit": commit, "behind": behind, "identity": IDENTITY[build["kind"]]})
    ranked.sort(key=lambda build: (build["behind"], list(IDENTITY).index(build["kind"])))
    return ranked


def golden_anchor(repo: Path, head: str) -> str:
    """The commit a tree's golden copy should be built at: its merge base with feat-cmux-next (HEAD itself for a
    checkout of a feat-cmux-next commit)."""
    return git(repo, "merge-base", head, base_tip(repo))


def describe(build: dict) -> str:
    """One build, as `cmux app try .` names it."""
    where = {"installed": "the installed app", "nightly": "NIGHTLY", "tip": "tip DEV build",
             "fleet": "fleet build"}[build["kind"]]
    label = f" {build['label']}" if build.get("label") else ""
    return f"{where}{label} at {build['commit'][:12]}"


def pick_golden(repo: Path, source: str, installed: Path) -> dict:
    """The golden copy for SOURCE: INSTALLED when the change goes into it with no build, else the nearest published
    build it does go into (golden_candidates, each planned against its commit). Nothing is downloaded here:
    {kind, commit, label, identity, plan, why, tried, notes} and the build's url or fleet job; with no build that
    fits, INSTALLED's plan (needs_build) and what was tried."""
    planned = plan(repo, source, str(installed), None)
    mine = {"kind": "installed", "commit": planned["base"], "label": app_info(installed).get("version", ""),
            "identity": "nightly", "app": str(installed), "plan": planned, "tried": [], "notes": []}
    if not planned["needs_build"]:
        return {**mine, "why": f"{describe(mine)} takes this tree with no build"}
    reasons = "; ".join(planned["build"])
    anchor = golden_anchor(repo, planned["head"])
    notes: list[str] = []
    tried = [{"build": describe(mine), "build_reasons": list(planned["build"])}]
    for build in golden_candidates(repo, anchor, planned["base"], notes):
        theirs = plan(repo, source, None, build["commit"])
        if not theirs["needs_build"]:
            count = build["behind"]
            behind = ("at the tree's merge base" if count == 0 else
                      f"{count} commit{'s' if count != 1 else ''} behind the tree's merge base {anchor[:12]}")
            why = (f"{describe(build)} ({behind}) takes this tree with no build; {describe(mine)} needs one "
                   f"({reasons})")
            return {**build, "plan": theirs, "why": why, "tried": tried, "notes": notes}
        tried.append({"build": describe(build), "build_reasons": list(theirs["build"])})
    why = f"no published build takes this tree with no build: {describe(mine)} needs one ({reasons})"
    return {**mine, "why": why, "tried": tried, "notes": notes}


def golden_root() -> Path:
    return cache_dir() / "golden"


def golden_use_lock(root: Path, name: str):
    """The in-use lock of cached golden app NAME (root/.NAME.use, beside the app so removing the app keeps it): a try
    holds it shared until its clone is made; the cache's cleanup removes an app only when it can take it exclusive."""
    return open(root / f".{name}.use", "a")


def fetch_golden(build: dict, hold: contextlib.ExitStack | None = None) -> Path:
    """BUILD's app, downloaded and checked once into the cache (golden/<kind>-<commit>/), the newest GOLDEN_KEEP
    kept; each try then clones it (side-instance.sh make: an APFS clone). With HOLD, the app's in-use lock is taken
    shared before the cache lock is let go and stays held until HOLD closes, so another try's cleanup never removes
    the app while this try clones it."""
    if build["kind"] == "installed":
        return Path(build["app"])
    root = golden_root()
    root.mkdir(parents=True, exist_ok=True)
    dest = root / f"{build['kind']}-{build['commit'][:12]}"
    with open(root / ".lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not (dest / GOLDEN_READY).is_file():
            shutil.rmtree(dest, ignore_errors=True)
            part = Path(tempfile.mkdtemp(prefix=".part-", dir=root))
            try:
                log(f"golden copy: downloading {describe(build)} once (later tries clone it)")
                download_golden(build, part)
                app = golden_app(part)
                check_golden(app, build)
                stamp_commit(app, build["commit"])
                (part / GOLDEN_READY).write_text(json.dumps({k: build.get(k) for k in GOLDEN_FIELDS}) + "\n")
                os.replace(part, dest)
            finally:
                shutil.rmtree(part, ignore_errors=True)
        os.utime(dest)
        if hold is not None:
            mine = hold.enter_context(golden_use_lock(root, dest.name))
            fcntl.flock(mine, fcntl.LOCK_SH)
        kept = sorted((p for p in root.iterdir() if p.is_dir() and (p / GOLDEN_READY).is_file()),
                      key=lambda p: p.stat().st_mtime, reverse=True)
        for old in kept[GOLDEN_KEEP:]:
            if old == dest:
                continue
            with golden_use_lock(root, old.name) as used:
                try:
                    fcntl.flock(used, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    continue  # a try is cloning it now: the next fetch removes it
                shutil.rmtree(old, ignore_errors=True)
    return golden_app(dest)


def download_golden(build: dict, part: Path) -> None:
    """BUILD's app into PART: a feed's DMG (curl, mounted read-only, the app copied out), or a fleet job's app
    (cmux-ci artifact: its per-file bundle when the store has one and zstd is here, else its zip)."""
    if build["kind"] == "fleet":
        tool = cmux_ci()
        if tool is None:
            raise LookError("a fleet build needs cmux-ci")
        bundle = part / "bundle"
        done = subprocess.run([tool, "artifact", build["job"], str(bundle), "--bundle"], capture_output=True,
                              text=True, timeout=GOLDEN_SECONDS)
        if done.returncode == 0:
            return
        shutil.rmtree(bundle, ignore_errors=True)
        archive = part / "app.zip"
        done = subprocess.run([tool, "artifact", build["job"], str(archive)], capture_output=True, text=True,
                              timeout=GOLDEN_SECONDS)
        if done.returncode != 0:
            raise LookError(f"cmux-ci artifact {build['job']}: {(done.stderr or done.stdout).strip()[-300:]}")
        unzip = subprocess.run(["ditto", "-x", "-k", str(archive), str(part / "app")], capture_output=True, text=True,
                               timeout=GOLDEN_SECONDS)
        archive.unlink(missing_ok=True)
        if unzip.returncode != 0:
            raise LookError(f"ditto -x {archive.name}: {unzip.stderr.strip()[-300:]}")
        return
    image = part / "app.dmg"
    done = subprocess.run(["curl", "-fsSL", "--proto", "=https", "-o", str(image), build["url"]], capture_output=True,
                          text=True, timeout=GOLDEN_SECONDS)
    if done.returncode != 0:
        raise LookError(f"curl {build['url']}: {done.stderr.strip()[-300:]}")
    mount = part / "mnt"
    mount.mkdir()
    done = subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", str(mount),
                           str(image)], capture_output=True, text=True, timeout=600)
    if done.returncode != 0:
        raise LookError(f"hdiutil attach {image.name}: {done.stderr.strip()[-300:]}")
    try:
        app = golden_app(mount)
        done = subprocess.run(["ditto", str(app), str(part / "app" / app.name)], capture_output=True, text=True,
                              timeout=GOLDEN_SECONDS)
        if done.returncode != 0:
            raise LookError(f"ditto {app.name}: {done.stderr.strip()[-300:]}")
    finally:
        subprocess.run(["hdiutil", "detach", str(mount)], capture_output=True, timeout=120)
    image.unlink(missing_ok=True)


def golden_app(root: Path) -> Path:
    apps = sorted(root.glob("*.app")) or sorted(root.glob("*/*.app")) or sorted(root.glob("*/*/*.app"))
    if not apps:
        raise LookError(f"{root} holds no .app")
    return apps[0]


def check_golden(app: Path, build: dict) -> None:
    """The downloaded app is BUILD's: its CMUXCommit (when it has one: a fleet DEV build has none, and cmux-ci
    checked its artifact's sha256) is the build's commit, and a feed's signed app verifies."""
    commit = app_info(app).get("commit") or ""
    if commit and not build["commit"].startswith(commit) and not commit.startswith(build["commit"]):
        raise LookError(f"{describe(build)}'s app says CMUXCommit {commit[:12]}")
    if build["kind"] != "fleet":
        done = subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], capture_output=True, text=True,
                              timeout=600)
        if done.returncode != 0:
            raise LookError(f"{app.name} does not verify: {done.stderr.strip()[-300:]}")


def stamp_commit(app: Path, commit: str) -> None:
    """A fleet DEV build names no CMUXCommit, and hot-apply refuses to put a daemon into an app it cannot place
    ("has no CMUXCommit (a DEV build)", the first fleet golden copy's Rust apply on a fleet Mac, 2026-11-19): the
    cached app is stamped with the commit its job built, which `--from` that app then plans against too. Its seal
    breaks, as every copy's does; side-instance.sh make re-seals the copy."""
    path = app / "Contents/Info.plist"
    with open(path, "rb") as handle:
        info = plistlib.load(handle)
    if info.get("CMUXCommit"):
        return
    info["CMUXCommit"] = commit
    with open(path, "wb") as handle:
        plistlib.dump(info, handle, fmt=plistlib.FMT_XML)


def command_golden(args) -> int:
    """The golden copy `run --pick` would take for SOURCE, planned only: nothing is downloaded."""
    chosen = pick_golden(Path(args.repo).resolve(), args.source, real_app(args.app) or Path(NO_APP))
    if args.json:
        print(json.dumps(chosen, indent=2))
    else:
        print(f"golden: {describe(chosen)}\nwhy: {chosen['why']}")
        for tried in chosen["tried"]:
            print(f"tried: {tried['build']}: needs a build ({'; '.join(tried['build_reasons'])})")
        for note in chosen["notes"]:
            print(f"note: {note}")
        print(plan_text(chosen["plan"]), end="")
    return EXIT_NEEDS_BUILD if chosen["plan"]["needs_build"] else EXIT_LOOKED


# ---------------------------------------------------------------- run and extract: `cmux app try .`


def emit(result: dict, phases, began: float, code: int) -> int:
    """RESULT as the last stdout line (`cmux app try` reads it), and the exit code."""
    result["phases"] = {**phases.rounded(), "total": round(time.monotonic() - began, 3)}
    print(json.dumps(result), flush=True)
    return code


# Files under a Resources/ folder the complete app bundles as data, never as configuration or code: Info.plist,
# entitlements and scripts change what the app is, so they stay an explicit build (a manifest's reason).
RESOURCE_NOT_DATA = (".plist", ".entitlements", ".sh", ".py", ".dylib", ".so", ".a")


def web_bundle_outputs() -> tuple:
    """The web bundles every app build makes from the head's own sources (web-bundle-key.py OUTPUTS, read here so
    the list stays one: build-web-bundles.sh, WebUpdateTree.swift and this engine). A committed copy of one is
    rebuilt by the fleet's complete app build (cmux-build.sh runs build-web-bundles.sh --force), so it rides in
    that app like the head's Swift. cmux#78596 regenerated only Native/OptChat/optchat-chief/inspector/index.html
    (RFD 0048: a generated file), planned `Swift, resources or manifests` with no .swift path, and was refused a
    look, so cmux/ui-proof held it pending while the NEXT nightly failed on the stale page."""
    key = HERE / "web-bundle-key.py"
    try:
        tree = ast.parse(key.read_text())
    except (OSError, SyntaxError):
        return ()
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(getattr(t, "id", None) == "OUTPUTS" for t in node.targets):
            try:
                return tuple(str(item) for item in ast.literal_eval(node.value))
            except ValueError:
                return ()
    return ()


def web_bundle_output(path: str) -> bool:
    """Whether PATH is a web bundle output (web_bundle_outputs) or a file inside one."""
    return any(path == out or path.startswith(out.rstrip("/") + "/") for out in web_bundle_outputs())


def bundled_resource(path: str) -> bool:
    """Whether PATH is a data file the complete app bundles from a Resources/ folder (a theme file, an image, a
    JSON table). cmux#47278 changed only Resources/theme-files/*.json (Rust and web beside it): its plan named
    `Swift, resources or manifests` with no .swift path, so no look was built and cmux/ui-proof held it pending."""
    parts = path.split("/")
    return ("Resources" in parts[:-1] and "bin" not in parts[:-1] and not parts[-1].startswith(".")
            and not parts[-1].endswith(RESOURCE_NOT_DATA))


# The source trees of the helpers the app's Xcode project builds from source and bundles (Native/DiffSidecar,
# Native/OptChat: $(SRCROOT) inputs, hot-apply.py bundled_inputs, so the plan names them under `Swift, resources or
# manifests`).
HELPER_SOURCE_ROOTS = ("Native/",)


# The app packages every app build copies into the bundle (build-web-bundles.sh runs sync-app-runtime.sh --store:
# first-party-apps/<name> with a BUNDLED or STORE marker, samples/apps/<name>; plain copies of committed packages).
APP_PACKAGE_ROOTS = ("first-party-apps/", "samples/apps/")


def app_package(path: str) -> bool:
    """Whether PATH is a file of an app package the complete app bundles (APP_PACKAGE_ROOTS). cmux#79316 changed
    first-party-apps/widget-projects (src, dist/main.js, preview/scenes.json) beside web: live_apply planned them
    `Swift, resources or manifests` ("other app file") with no .swift path, so the look was refused a fleet app,
    `--record` exited 3 and cmux/ui-proof stayed pending with no way to pass. Scripts and configuration
    (RESOURCE_NOT_DATA) stay a build, as under Resources/."""
    name = path.rsplit("/", 1)[-1]
    return (path.startswith(APP_PACKAGE_ROOTS) and path.count("/") >= 2 and not name.startswith(".")
            and not name.endswith(RESOURCE_NOT_DATA))


def helper_source(path: str) -> bool:
    """Whether PATH is source a bundled helper is built from (Native/...), which the head's complete fleet app builds
    and bundles. cmux#78616 changed only Native/OptChat/optchat-chief/inspector/index.html (the page optchat-chief
    serves): its plan named `Swift, resources or manifests` with no .swift path, so no look was built, `--record`
    exited 3, and cmux/ui-proof held a base-red fix pending with no way to pass. Configuration and scripts
    (RESOURCE_NOT_DATA) stay a build, as under Resources/."""
    name = path.rsplit("/", 1)[-1]
    return (path.startswith(HELPER_SOURCE_ROOTS) and not name.startswith(".")
            and not name.endswith(RESOURCE_NOT_DATA))


# Build reasons the head's complete fleet app answers whatever their paths: the fleet's cmux build
# (cmuxterm-hq build-fleet/recipes/cmux-build.sh) builds the exact head, its web bundles too, and its app FFI from
# source whenever the head's FFI sources differ from the pinned release (recipes/app-ffi-source.py), so the app
# carries the PR's FFI. 2026-11-28, cmux#62151: Swift with a Package.swift edit, on an app FFI the NIGHTLY cannot
# take (cmux_updater ABI 3->4), was refused a look, so cmux/ui-proof could not pass.
FLEET_APP_REASONS = {
    HELPERS_REASON, "web ABI", "Rust the app links (FFI)", "Rust the app has and the change lacks",
    "Rust the app links (FFI), in the commits the app lacks",
    "Rust the app links (FFI): the app's release is not the change's",
}
# Committed files a generator writes whose bytes CI holds equal to a fresh run of it: the same list as cmux/ui-proof's
# (scripts/ci/ui_proof_verdict.py CHECKED_OUTPUTS, from manaflow-ai/cmux-infra#3563; this engine can run as an export
# of scripts/cmux-next without scripts/ci, so it keeps its own copy and scripts/cmux-next/tests/test_hot_verify.py
# holds the two equal wherever both are read). The complete fleet app builds the head and bundles them (the inspector
# page: build-web-bundles.sh, then optchat-chief's build.rs compiles it in), so a look can run. cmux#78596
# (2026-12-09) regenerated the inspector page alone, planned `Swift, resources or manifests`, and --record refused.
CHECKED_OUTPUTS = ("Native/OptChat/optchat-chief/inspector/index.html",)


def checked_output(path: str) -> bool:
    return path in CHECKED_OUTPUTS


# A package manifest builds in the complete app like its sources.
PACKAGE_MANIFESTS = ("Package.swift", "Package.resolved")


def cef_shim_source(path: str) -> bool:
    """Inputs compiled by build-cef-shim.sh in a complete app, never a Swift-only swap."""
    if path == "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h":
        return True
    root = "Packages/macOS/CmuxNext/CEFShim/src/"
    name = path.removeprefix(root)
    return (path.startswith(root) and "/" not in name and not name.startswith(".")
            and name.endswith((".h", ".mm")))


def can_build_swift_app(planned: dict) -> bool:
    """Whether a complete fleet app of the head covers every build reason in the plan: the look then shows that app
    (build_swift_app), not layers swapped into NIGHTLY's copy.

    It carries the head's Swift, package manifests, strings, the data files it bundles from Resources/
    (bundled_resource), the CEF shim sources compiled by the complete app build (cef_shim_source),
    the checked generator outputs it compiles in (CHECKED_OUTPUTS), the helpers it builds from Native/ (helper_source), its bundled helpers and daemon from the head's cmux-tui, its web and its own app FFI
    (FLEET_APP_REASONS). Info.plist, entitlements and scripts under Resources/ change what the app is (cmux#63968) and
    unrelated history has no NIGHTLY before: those remain an explicit build-required result.
    """
    build = planned.get("build")
    if not (planned.get("needs_build") and isinstance(build, dict) and build
            and set(build) <= {"Swift", "Swift, resources or manifests", "strings", *FLEET_APP_REASONS}):
        return False
    # A strings catalog rides in the complete app too (cmux#62345: a Swift change with its Localizable.xcstrings
    # copy planned `strings` beside `Swift` and was refused a build, so it could get no look).
    swift = (lambda path: path.endswith(".swift") and not path.endswith("Package.swift"))
    copy = (lambda path: path.endswith((".xcstrings", ".strings")))
    manifest = (lambda path: path.rsplit("/", 1)[-1] in PACKAGE_MANIFESTS)
    # A Swift change that also adds or edits a crate a bundled helper uses (cmux#38466: a new cmux-conductor-import
    # crate, so Cargo.lock) planned that reason beside Swift and was refused a build, so it could get no look.
    return all(paths and all(True if reason in FLEET_APP_REASONS else copy(path) if reason == "strings"
                             else (swift(path) or bundled_resource(path) or helper_source(path) or manifest(path)
                                   or web_bundle_output(path) or app_package(path) or checked_output(path)
                                   or cef_shim_source(path))
                             for path in paths)
               for reason, paths in build.items())


SWAP_REASONS = {"Swift", "Swift, resources or manifests", "strings"}


def swap_carries(planned: dict) -> bool:
    """Whether a swap of the head's Swift into NIGHTLY's copy (look --head-app, swap-binary.sh) carries every build
    reason in the plan: Swift, the packages' manifests and resources, strings. Helpers, the CEF shim, FFI and web ABI need
    the complete fleet app (can_build_swift_app); the plan's web and rust layers go in after the swap."""
    build = planned.get("build")
    return bool(planned.get("needs_build") and isinstance(build, dict) and build and set(build) <= SWAP_REASONS
                and not any(cef_shim_source(path) for paths in build.values() for path in paths))


def _ci_client() -> str:
    ci = os.environ.get("CMUX_CI") or str(Path.home() / ".local/bin/cmux-ci")
    if not os.access(ci, os.X_OK):
        raise LookError(f"no cmux-ci client at {ci} (CMUX_CI names another)")
    return ci


def _ci_run(argv: list[str], cwd: Path | None = None, timeout: int = APPLY_SECONDS) -> subprocess.CompletedProcess:
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, errors="replace", timeout=timeout)
    if done.returncode != 0:
        detail = why_failed(done.stderr or done.stdout, 500) or "no output"
        raise LookError(f"{' '.join(argv[1:])}: {detail}")
    return done


def _controller() -> str:
    """The fleet controller cmux-ci talks to: CMUX_CI_CONTROLLER, else the fleet client's configured one."""
    url = os.environ.get("CMUX_CI_CONTROLLER", "")
    if not url:
        with contextlib.suppress(OSError, ValueError, AttributeError):
            url = str(json.loads(FLEET_CLIENT_CONFIG.read_text()).get("controller") or "")
    return (url or DEFAULT_CONTROLLER).rstrip("/")


def _linux_pool_metrics() -> dict | None:
    """The controller's 24 h view of the Linux pool's cmux builds (GET /v1/linux-pool metrics_24h), or None."""
    try:
        request = urllib.request.Request(f"{_controller()}/v1/linux-pool", headers={"User-Agent": "cmux-hot-verify"})
        with urllib.request.urlopen(request, timeout=10) as response:
            metrics = json.loads(response.read()).get("metrics_24h")
    except (urllib.error.URLError, OSError, ValueError, AttributeError):
        return None
    return metrics if isinstance(metrics, dict) else None


def app_build_seconds(metrics: dict | None) -> int:
    """How long build_swift_app waits for its build: the measured queue_p90 + run_p90 of the pool's cmux builds
    times APP_BUILD_MARGIN, rounded up, between APP_BUILD_FLOOR and APP_BUILD_CAP; APP_BUILD_UNREAD when METRICS
    has no usable reading (none, no builds done, or not numbers)."""
    try:
        done = int((metrics or {}).get("done") or 0)
        measured = float(metrics["queue_p90"]) + float(metrics["run_p90"])
    except (KeyError, TypeError, ValueError, OverflowError):
        return APP_BUILD_UNREAD
    if done <= 0 or not measured > 0:  # NaN, no builds and empty readings
        return APP_BUILD_UNREAD
    wait = min(float(APP_BUILD_CAP), measured * APP_BUILD_MARGIN)  # clamped before rounding: inf stays out of it
    return int(max(APP_BUILD_FLOOR, -(-wait // 1)))


def _artifact_app(bundle: Path) -> Path:
    apps = sorted(p for pattern in ("*.app", "*/*.app") for p in bundle.glob(pattern)
                  if p.is_dir() and (p / "Contents/Info.plist").is_file())
    if len(apps) != 1:
        raise LookError(f"fleet build returned {len(apps)} top-level app artifacts; expected one")
    return apps[0]


def app_build_failed(ci: str, job: str, waited: subprocess.CompletedProcess, cwd: Path) -> str:
    """Why the fleet app build JOB gave no app: the job's own state and error (`cmux-ci status`), else the wait's
    words. The wait's last lines are its progress ("job ... running on ... after 11m05s; still waiting"), so a
    build that had failed read as one still running: cmux#63536's look, 2026-11-28, whose Linux-pool build had
    stopped on an undefined-symbol link error."""
    with contextlib.suppress(OSError, subprocess.SubprocessError, ValueError, IndexError, AttributeError):
        done = subprocess.run([ci, "status", job], cwd=cwd, capture_output=True, text=True, errors="replace",
                              timeout=60)
        answer = json.loads(done.stdout.strip().splitlines()[0])
        state, error = answer.get("state"), answer.get("error")
        if state in {"failed", "cancelled"} or (state and error):
            return (f"fleet app build {job} {state}" + (f": {str(error)[:500]}" if error else "")
                    + f" (its log: cmux-ci log {job})")
    said = why_failed(waited.stderr or waited.stdout, 500) or "no output"
    return f"cmux-ci wait {job} exited {waited.returncode}: {said}"


def build_swift_app(repo: Path, planned: dict, source: str, out: Path) -> Path:
    """Build the exact source tree on the fleet and return its complete app artifact."""
    ci = _ci_client()
    kind = source.partition(":")[0]
    tree = resolve_tree(planned, source) if kind == "dir" else repo
    if tree is None:
        raise LookError("working-tree source has no checkout")
    tag = f"app-try-{planned['head'][:12]}"
    build = [ci, "build", "cmux", "--builder", "linux", "--backend-mode", "local", "--tag", tag]
    if kind == "dir":
        build.append("--working-tree")
    else:
        build += ["--ref", planned["head"], "--workspace", f"app-try:{planned['head']}"]
    submitted = _ci_run(build, cwd=tree)
    try:
        job = str(json.loads(submitted.stdout)["id"])
    except (json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        raise LookError(f"cmux-ci build returned no job id: {why_failed(submitted.stdout, 300) or 'no output'}") from error
    metrics = _linux_pool_metrics()
    wait = app_build_seconds(metrics)
    measured = (f"the pool's p90 queue {metrics.get('queue_p90')} s + run {metrics.get('run_p90')} s"
                if wait != APP_BUILD_UNREAD and metrics else "no pool reading")
    log(f"fleet app build {job} for {planned['head'][:12]}: waiting up to {wait} s ({measured})")
    waited = subprocess.run([ci, "wait", "--timeout", str(wait), job], cwd=tree, capture_output=True, text=True,
                            errors="replace", timeout=wait + 30)
    if waited.returncode != 0:
        raise LookError(app_build_failed(ci, job, waited, tree))
    bundle = out / "fleet-bundle"
    bundle.mkdir(parents=True, exist_ok=True)
    artifact = subprocess.run([ci, "artifact", job, str(bundle), "--bundle"], cwd=tree,
                              capture_output=True, text=True, errors="replace", timeout=APPLY_SECONDS)
    if artifact.returncode != 0:
        # Exit 3 is "no bundle for this job"; a Linux-pool build that published only its zip answers the bundle
        # fetch with a 404 and exit 1 instead (cmux#47278, 2026-11-28: the look failed after a 682 s build whose
        # zip downloaded fine). The bundle is a faster form of the same app, so any failure falls back to the zip.
        bundle_error = why_failed(artifact.stderr or artifact.stdout, 300) or "no output"
        archive = out / "fleet-app.zip"
        try:
            _ci_run([ci, "artifact", job, str(archive)], cwd=tree)
        except LookError as error:
            raise LookError(f"cmux-ci artifact {job}: {bundle_error}; its zip: {error}") from error
        if artifact.returncode != 3:
            log(f"no bundle for fleet app build {job} ({bundle_error}); used its zip")
        shutil.rmtree(bundle, ignore_errors=True)
        bundle.mkdir(parents=True, exist_ok=True)
        # ditto preserves the executable modes and framework symlinks in macOS app archives.
        _ci_run(["ditto", "-x", "-k", str(archive), str(bundle)], cwd=tree)
    return _artifact_app(bundle)


def reusable_copy(state: dict, the_app: Path, label: str, layers: list[str]) -> str | None:
    """Why the kept copy must be made again for this try, or None when it can be reused.
    Reusing a copy skips the clone, re-seal, registration and cold launch. A copy is reused when it was cloned
    from the same golden app at the same version under the same label, and this try overwrites every layer the
    last try put in, so none of the last branch's code stays behind."""
    if state.get("try_from") != str(the_app):
        return "another golden app"
    if not state.get("try_app") or state.get("try_app") != app_info(the_app):
        return "the golden app changed"
    if state.get("try_label") != label:
        return "another label"
    left = sorted(set(state.get("try_layers") or []) - set(layers))
    if left:
        return f"the last try's {', '.join(left)} would stay"
    return None


def command_run(args) -> int:
    """`cmux app try .`: a clone of APP (the golden copy; by default the installed NIGHTLY) beside everything
    else, the source's web and Rust swapped in, left running. The kept copy of the last try is reused when it was
    cloned from the same APP and nothing of the last try would stay (reusable_copy); else it is cloned fresh.
    No screenshots, video or steps: the copy and its dev server keep running (saves under webviews/ show live)
    until `stop --side NAME`. Swift-only app changes use a complete per-commit fleet app before launch; other
    build-required changes exit 3 with their plan and make no copy."""
    began = time.monotonic()
    phases = hot().Phases()
    repo = Path(args.repo).resolve()
    side = Side(args.side)
    the_app = real_app(args.app)
    if the_app is None:
        raise Usage("run needs --app APP: the app the copy is cloned from")
    result = {"schema": 1, "side": side.name, "from": str(the_app), "app": app_info(the_app), "plan": None,
              "copy": None, "socket": None, "pid": None, "applied": {}, "errors": [], "edit_to_live_s": None,
              "run_to_socket_s": None, "run_to_apply_complete_s": None}
    scratch = None
    # Preparation can fail while an earlier try is still running. Only clean up a copy this run changed.
    side_mutation_started = False
    golden_held = contextlib.ExitStack()  # the cached golden app's in-use lock, until the copy is made
    # A checkout's published web, looked up and fetched while the plan and side phases run (WebPrefetch).
    prefetch = WebPrefetch(prefetch_source_tree(args.source)) if sys.platform == "darwin" else None
    try:
        with phases("plan"):
            if args.pick:
                golden = pick_golden(repo, args.source, the_app)
                result["golden"] = {k: golden.get(k) for k in (*GOLDEN_FIELDS, "why", "tried", "notes")}
                log(f"golden copy: {golden['why']}")
                planned = golden["plan"]
            else:
                golden, planned = None, plan(repo, args.source, str(the_app), None)
        result["plan"] = planned
        built_app = None
        if planned["needs_build"] and not can_build_swift_app(planned):
            return emit(result, phases, began, EXIT_NEEDS_BUILD)
        if golden is not None and golden["kind"] != "installed":
            with phases("golden"):
                the_app = fetch_golden(golden, golden_held)
            result.update({"from": str(the_app), "app": app_info(the_app)})
        unsupported = [layer for layer in planned["layers"] if layer not in ("web", "rust")]
        if unsupported:
            raise LookError(f"this engine applies no {', '.join(unsupported)} layer yet")
        if sys.platform != "darwin":
            raise LookError("a run launches the app: it needs macOS")
        # No layer is classified or applied when the requested app already has the revision.
        rules = rules_for(repo) if planned["layers"] else repo
        src_tree = resolve_tree(planned, args.source)
        scratch = Path(tempfile.mkdtemp(prefix="hot-verify-run-"))
        if can_build_swift_app(planned):
            try:
                with phases("app-build"):
                    built_app = build_swift_app(repo, planned, args.source, scratch)
                result["applied"]["app"] = {
                    "how": "fleet app build (re-sealed side instance)",
                    "commit": planned["head"],
                }
            except (LookError, OSError, ValueError, subprocess.SubprocessError):
                shutil.rmtree(scratch, ignore_errors=True)
                scratch = None
                raise
        label = args.label or f"cmux {side.name}"
        layers = sorted(planned["layers"])
        with phases("side"):
            # Reuse the kept copy when nothing from the previous try would be left behind (reusable_copy).
            # Otherwise remove the old copy and its dev server before cloning. Its own Cloud session stays
            # either way (side-instance.sh remove --keep-sign-in): a person
            # signs a copy in once, not every try. A built app is new each time, so it always makes a fresh clone.
            remake = "no copy yet"
            if side.exists():
                remake = "an app was built" if built_app is not None else \
                    reusable_copy(side.state(), the_app, label, layers)
                # A reused copy that still runs and takes only web, or nothing at all: no stop and no relaunch.
                # The overlay install below rewrites web-dev.json, which the running copy watches and reloads every
                # page on (web-overlay.sh); with no layers, the copy already runs the requested code.
                if remake is None and layers in ([], ["web"]) and side.running_pid() is not None:
                    result["copy_kept_running"] = True
                else:
                    stop_errors = side.stop(keep_dev_server_of=src_tree if remake is None and "web" in layers else None)
                    if stop_errors:
                        raise LookError("could not stop existing copy: " + "; ".join(stop_errors))
                    # A failed stop must preserve the record for retry, not trigger another stop.
                    side_mutation_started = True
            if remake is None:
                golden_held.close()
                result["copy_reused"] = True
            else:
                result["copy_reused"] = False
                result["remade_because"] = remake
                if side.exists():
                    side_mutation_started = True
                    side.run("remove", "--keep-sign-in", timeout=300)
                make = ["make", "--from", str(built_app or the_app), "--label", label]
                try:
                    side_mutation_started = True
                    side.run(*make, timeout=600)
                finally:
                    golden_held.close()
            now_s = int(time.time())
            try:
                idle_ttl_s = int(os.environ.get("CMUX_SIDE_TRY_IDLE_TTL_S", "7200"))
            except ValueError:
                idle_ttl_s = 7200
            try:
                owner_pid = int(os.environ.get("CMUX_SIDE_TRY_OWNER_PID", ""))
            except ValueError:
                owner_pid = None
            if owner_pid is not None and not 0 < owner_pid <= 2**31 - 1:
                owner_pid = None
            side_mutation_started = True
            side.remember(try_source=args.source, try_repo=str(repo), try_head=planned["head"],
                          try_fork=planned["fork"], try_from=str(the_app),
                          # A copy of a built app never passes for a clone of the golden one (reusable_copy).
                          try_app=app_info(the_app) if built_app is None else {"built": planned["head"]},
                          try_label=label, try_layers=layers,
                          started_at=now_s, last_activity_at=now_s, idle_ttl_s=idle_ttl_s,
                          # A reused copy belongs to this invocation, even when it has no owner.
                          owner_pid=owner_pid)
        try:
            handed = None
            # Swap Rust into the stopped copy before launch: the app boots cmux-tui and acpmux
            # directly on the new build with no post-launch handoff, acpmux restart race, or SSH
            # outside_login_session() skip leaving acpmux on the old build.
            if built_app is None and "rust" in planned["layers"]:
                handed = time.monotonic()
                with phases("apply"):
                    result["applied"]["rust"] = apply_rust(rules, planned, src_tree, side, scratch,
                                                           restart_acpmux=False)
            with phases("side"):
                launched = side.run("launch", timeout=launch_seconds())
                found = re.search(r"pid (\d+)", launched)
                if not found:
                    raise LookError(f"side-instance.sh launch said no pid: {launched[-200:]}")
                pid = int(found.group(1))
                named = side.socket()
                sock = copy_socket(side, pid, named)
                result["run_to_socket_s"] = round(time.monotonic() - began, 3)
            result.update(copy=str(side.app()), socket=sock, pid=pid)
            if handed is None:
                handed = time.monotonic()
            with phases("apply"):
                if built_app is None and "web" in planned["layers"]:
                    kept = side.state().get("web_applied") if result.get("copy_reused") else None
                    result["applied"]["web"] = apply_web(rules, planned, src_tree, side, scratch, settle=False,
                                                         kept=kept, prefetch=prefetch)
            applied_at = time.monotonic()
            result["edit_to_live_s"] = round(applied_at - handed, 3)
            result["run_to_apply_complete_s"] = round(applied_at - began, 3)
        finally:
            shutil.rmtree(scratch, ignore_errors=True)
        return emit(result, phases, began, EXIT_LOOKED)
    except (LookError, OSError, ValueError, subprocess.SubprocessError) as error:
        result["errors"].append(f"{type(error).__name__}: {str(error)[:error_chars(error)]}")
        if side_mutation_started:
            with phases("stop"):
                result["errors"] += side.stop()
        if scratch is not None:
            shutil.rmtree(scratch, ignore_errors=True)
        return emit(result, phases, began, EXIT_FAILED)
    finally:
        golden_held.close()


def inspect_side(side: Side) -> dict:
    """Observe a named child once; this is not a capture or input authorization."""
    result = {"schema": 1, "side": side.name, "state": "unavailable"}
    if sys.platform != "darwin":
        result["state"] = "unsupported_platform"
        return result
    if not side.exists():
        return result
    pid = side.running_pid()
    if pid is None:
        result["state"] = "stopped"
        return result
    # Inspect only this copy's named endpoint, without the launch-time socket scan.
    named = side.socket()
    if not named or rpc(named, "system.identify", timeout=2).get("pid") != pid:
        result["state"] = "waiting_for_control"
        return result
    # Observe a window using the same child-specific selector as the existing look.
    # A window observation is neither a committed frame nor a grant to view or drive it.
    wid = window_id(pid)
    if side.running_pid() != pid:
        result["state"] = "instance_changed"
        return result
    result["state"] = "window_observed" if wid is not None else "waiting_for_window"
    return result


def command_inspect(args) -> int:
    print(json.dumps(inspect_side(Side(args.side))), flush=True)
    return EXIT_LOOKED


def command_extract(args) -> int:
    """The code a run swapped in, kept: the branch cmux-try/NAME at the commit it ran (the working tree as it was
    then) and a patch of the change (from its fork with the app's commit to that commit) under the cache, so both
    outlive the copy. The checkout's working tree is not touched."""
    began = time.monotonic()
    phases = hot().Phases()
    side = Side(args.side)
    if not side.exists():
        raise Usage(f"no copy {side.name}: nothing was swapped in to extract")
    state = side.state()
    head, fork, repo = state.get("try_head"), state.get("try_fork"), state.get("try_repo")
    if not (SHA.fullmatch(str(head)) and SHA.fullmatch(str(fork)) and repo):
        raise Usage(f"copy {side.name} has no run recorded (hot-verify.py run records one)")
    repo = Path(repo)
    branch = f"cmux-try/{side.name}"
    git(repo, "update-ref", f"refs/heads/{branch}", head)
    out = Path(args.out) if args.out else cache_dir() / "extract" / f"{side.name}-{head[:12]}.patch"
    out.parent.mkdir(parents=True, exist_ok=True)
    diff = git(repo, "diff", "--binary", fork, head)
    out.write_text(diff + ("\n" if diff else ""))
    files = [line for line in git(repo, "diff", "--name-only", fork, head).splitlines() if line]
    result = {"schema": 1, "side": side.name, "branch": branch, "head": head, "fork": fork, "patch": str(out),
              "files": files, "repo": str(repo)}
    return emit(result, phases, began, EXIT_LOOKED)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[1].strip())
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--source", required=True)
    p.add_argument("--repo", default=str(ROOT))
    where = p.add_mutually_exclusive_group()
    where.add_argument("--app")
    where.add_argument("--base")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=command_plan)
    p = sub.add_parser("summarize-error")
    p.add_argument("path")
    p.add_argument("--max-chars", type=int, default=300)
    p.set_defaults(func=command_summarize_error)
    p = sub.add_parser("look")
    p.add_argument("--source", required=True)
    p.add_argument("--app", required=True)
    p.add_argument("--repo", default=str(ROOT))
    p.add_argument("--out", required=True)
    p.add_argument("--side", default=DEFAULT_SIDE)
    p.add_argument("--kit")
    p.add_argument("--state")
    p.add_argument("--suite", help="run a named Host-World UI proof suite (scripts/cmux-next/ui-proof-suites/*.json) directly")
    p.add_argument("--no-video", action="store_true")
    p.add_argument("--no-page-log", action="store_true",
                   help="no page/ (the agent pane's console and a DOM snapshot with each shot) for published web")
    p.add_argument("--rust-binary", help="the cmux-tui built from the plan's daemon_from (the change applied onto "
                   "the app's commit), when no CI build of it is published")
    p.add_argument("--rust-binary-head", help="the cmux-tui built from the head itself, for a plan with no "
                   "daemon_from whose head tree CI has not published (a lane head): used only while it is unpublished")
    p.add_argument("--watch", action="store_true")
    p.add_argument("--reuse-side", action="store_true",
                   help="reuse an already-running warm copy of --app when eligible, skipping clone/seal/cold launch")
    p.add_argument("--keep-side", action="store_true",
                   help="keep the clean base side copy running after the look so later --reuse-side looks start warm")
    p.add_argument("--fresh-before", action="store_true",
                   help="bypass the persistent NIGHTLY baseline cache and capture fresh before shots")
    p.add_argument("--pr", type=int, help="the pull request a sha: source is the head of: its published web layer")
    p.add_argument("--record", action="store_true",
                   help="after a look at pull request --pr, post its proof record (cmux/ui-proof reads it: "
                   "scripts/ci/ui_proof_verdict.py) and rerun that gate")
    p.add_argument("--repo-slug", default="manaflow-ai/cmux", help="the GitHub repository --record posts on")
    p.add_argument("--no-post", action="store_true",
                   help="with --record: write proof-record.md and post nothing (a fleet step: its caller posts it)")
    p.add_argument("--readback", action="store_true",
                   help="no change goes in: shoot --app as it ships and run --state's steps on it (scripts/measure/"
                   "nightly-look.sh: a merged change read back in the NIGHTLY that carries it)")
    p.add_argument("--head-app", help="the head's Swift swapped into a copy of --app (scripts/measure/"
                   "ui-proof-look.sh): the look's after copy for a plan whose build only a swap needs, instead of "
                   "a fleet app build")
    p.add_argument("--prebuilt-fleet-app", help="the head's fleet app a caller built (build_swift_app's result) "
                   "before this look: used as the after app for a Swift-only plan instead of building one here")
    p.set_defaults(func=command_look_recorded)
    p = sub.add_parser("run")
    p.add_argument("--source", required=True)
    p.add_argument("--app", required=True)
    p.add_argument("--repo", default=str(ROOT))
    p.add_argument("--side", required=True)
    p.add_argument("--label")
    p.add_argument("--pick", action="store_true",
                   help="when APP needs a build for the source, copy the nearest published build that does not")
    p.set_defaults(func=command_run)
    p = sub.add_parser("golden")
    p.add_argument("--source", required=True)
    p.add_argument("--app", required=True)
    p.add_argument("--repo", default=str(ROOT))
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=command_golden)
    p = sub.add_parser("inspect", help="read a named side copy's process, control and window readiness")
    p.add_argument("--side", required=True)
    p.set_defaults(func=command_inspect)
    p = sub.add_parser("extract")
    p.add_argument("--side", required=True)
    p.add_argument("--out")
    p.set_defaults(func=command_extract)
    p = sub.add_parser("stop")
    p.add_argument("--side", default=DEFAULT_SIDE)
    p.add_argument("--remove", action="store_true")
    p.set_defaults(func=command_stop)
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except Usage as error:
        log(str(error))
        return EXIT_USAGE
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        log(f"{type(error).__name__}: {error}")
        return EXIT_USAGE


if __name__ == "__main__":
    sys.exit(main())
