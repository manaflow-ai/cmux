#!/usr/bin/env python3
"""The resident UI preview worker: one reserved display Mac that shoots the screens a cmux NEXT UI push touches,
before and after, and hands them to the agent that pushed, with no app build and no agent action.

    ui-preview-worker.py serve --state DIR [--bind ADDR] [--port 8765] [--public URL] [--send CMD]
                               [--publish-receipts CMD] [--no-warm] [--no-swift] [--swift-peer URL|--swift-pull]
                               [--swift-reach CMD] [--follow]
    ui-preview-worker.py shoot --state DIR --job B64JSON
    ui-preview-worker.py pull --state DIR --from URL[,URL...] [--no-warm]
    ui-preview-worker.py once --state DIR [REQUEST.json|-] [--send CMD] [--public URL]
    ui-preview-worker.py warm --state DIR
    ui-preview-worker.py submit --to http://HOST:PORT [REQUEST.json|-]
    ui-preview-worker.py publish FILE HOST

--follow takes requests from the lane-gh broker's push trigger itself (`lane-gh call ui_preview_requests`, a 20 s
long-poll; cmuxterm-hq tools/lane-gh-broker/parts/49-calls-ui-preview.py), so a push needs no agent action and no
POST. The last seq taken is kept in DIR/follow-seq; a first start begins at the broker's newest, not its backlog.
--no-swift makes a web-only worker (a Linux host with no display or Xcode): it warms and shoots the web side only,
takes from the broker only requests with a web file, and names a request's Swift scenes as not shot here.
--swift-peer URL (with --no-swift) hands those Swift scenes to a display Mac's `serve` instead: a POST to URL/shoot
({"sha", "scenes", "branch"}) answers each scene's PNG, base64, and this worker posts the look as before. The Mac needs
Xcode, a display and the tailnet, but no lane-gh broker: no broker client is a Mac, so a Mac `--follow` never got a
request, and every Swift push was a miss.
--swift-pull (with --no-swift) reverses that connection: the tailnet ACL lets a lane VM reach a fleet Mac only on its
SSH port, so a POST to the Mac's :8765 never answered and no Swift look ever posted. Instead the worker queues each
Swift ask and the Mac's `pull --from URL` takes it over its own outbound connection (GET URL/swift/next, a 25 s
long-poll), shoots it and answers POST URL/swift/result/ID, the /shoot answer's shape. The Mac listens on nothing.
--swift-reach CMD (with --swift-pull) is the standby path when no Mac has pulled in PULL_STALE_S (the one pulling Mac
is asleep or off): the worker runs CMD with {job} replaced by the ask as base64 JSON, a command that reaches another
display Mac over a path the worker already has (its SSH reach, no new ACL rule) and runs `shoot --job {job}` there;
the last JSON line of its stdout is the /shoot answer. A Mac that pulls again takes the next ask back over :8765.
`publish FILE HOST` writes FILE (the receipts) as ui-preview/HOST.json on cmuxterm-hq's now-census through the
broker's state_put, which NOW's ui_preview.p95_push_to_post_s reads:
`--publish-receipts 'python3 ui-preview-worker.py publish {file} {host}'`.

Goal auto-ui-preview-under-60s (cmuxterm-hq goals/auto-ui-preview-under-60s.md), cuts 3, 4, 5 and 7: the look runs
on copies that stay warm between pushes instead of a NIGHTLY copied per look (hot-verify's fleet step: 154 s p50).
Leo, 2026-11-22: "we need to get more ambitious, especially given how we've made our stuff more efficient end to end
to end."

The request (ui-preview-request/v1; the trigger in the lane-gh broker sends it, see the record's `## Pipeline
contract`; until then `submit`, `once` or a POST to /request):

    {"schema": "ui-preview-request/v1", "repo": "manaflow-ai/cmux", "head_sha": "<40 hex>", "base_sha": "<40 hex>",
     "branch": "lane/x", "ui_files": ["webviews/src/...", "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/..."],
     "recipient": "<acpmux session that pushed, HOST/NAME>", "recipient_host": "<host>",
     "pushed_at": "<ISO UTC>"}

What stays warm under --state:

  cmux/          a blob-less clone of manaflow-ai/cmux; each look fetches only its head and base
  swift/         a worktree of it holding Prototypes/UiLayerHost's `.build` (the UI shell, cmux-ui-layer): a changed
                 file in a shell module is an incremental `swift build` (5.8 s in the ui-shell ceiling run), never
                 the app. The same warm `.build` holds the heavy modules' scene hosts (HEAVY_SCENES: cmux-ui-home
                 for CmuxNextHomeEngine, cmux-ui-agentpane, -screen, -browser and -layout for the view modules),
                 each built only for a push to its module
  web/           a worktree of it with webviews' node_modules and the live gallery (`bun run gallery:dev`, vite with
                 hot reload) running over it: a checkout of another commit is picked up by the dev server's watcher,
                 so a web look is a checkout plus a headless shot (ui-preview-shoot.mjs), no gallery build
  shots/KIND/SHA/  every shot set this worker took, by commit: the before of a push is the after of the push before
                 it (cut 7), so an agent's second push shoots one side
  shots/web-content/KEY.png  every web shot by what it is made of (Worker.content_keys: the entry, the gallery config,
                 the EVERYTHING files and the blobs of the files touched.ts --inputs names): a base side whose entries
                 are all here is not shot, and feat-cmux-next's new tip shoots the hot entries off the push path
  looks/TOKEN/   what the agent is sent: before/SCENE.png and after/SCENE.png, served at --public/looks/TOKEN/ under a
                 128-bit random token on the worker's tailnet address, and each changed scene's pair on the
                 push's PR on pr-media (the broker's media call, its privacy check first), which fleet lanes with no
                 route to the worker can read
  ui-preview-HOST.json  the ui-preview/v1 receipts (cmuxterm-hq tools/fleet-reconcilers/now_ui_preview.py), 36 h

Scenes come from the diff alone:
  - a Swift file under Packages/macOS/CmuxNext/Sources/<module>/ of a shell module: that module's playground windows
    (SWIFT_SCENES), a heavy module's from its own host (HEAVY_SCENES); the UI shell's own sources
    (Prototypes/UiLayerHost/Sources/UiLayerHost, UiShellShootKit) shoot every leaf scene, a heavy host's its scenes
  - a web file: the gallery entries webviews/scripts/gallery/touched.ts ranks first (WEB_CAP of them), each its
    default variant in dark at the gallery's narrow width
  - a Swift file outside the shell's modules, or a package manifest: no look, the receipt says the change needs an
    app build (hot-verify.py's own rule: Swift needs a build), and nothing is built

Each receipt carries `stages` (seconds: queue, fetch, plan, swift_before, swift_after, web_before, web_after, publish,
send) and `push_to_post_s`. Exit 0 posted, 1 failed, 2 usage.
"""
from __future__ import annotations

import argparse
import base64
import collections
import contextlib
import datetime as dt
import fcntl
import fnmatch
import hashlib
import http.server
import json
import os
import queue
import re
import secrets
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

HERE = Path(__file__).resolve().parent
SCHEMA_REQUEST = "ui-preview-request/v1"
SCHEMA_RECEIPT = "ui-preview/v1"
CMUX_REPO = "manaflow-ai/cmux"
CMUX_URL = f"https://github.com/{CMUX_REPO}.git"
BASE_BRANCH = "feat-cmux-next"
SHA = re.compile(r"^[0-9a-f]{40}$")
BRANCH_NAME = re.compile(r"^[A-Za-z0-9._][A-Za-z0-9._/-]*$")  # a plain branch name, as the brokered fetch takes it
SESSION = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/@-]{0,200}$")
BRANCH = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,250}$")
# The web gallery also reads design/ (icons) and first-party-apps/<app>/preview: both are web looks.
WEB_PREFIXES = ("webviews/", "cmux-tui/frontends/web/", "design/", "first-party-apps/")
UI_PREFIXES = (*WEB_PREFIXES, "Packages/macOS/CmuxNext/")
SWIFT_ROOT = "Packages/macOS/CmuxNext/Sources/"
SHELL_PACKAGE = "Prototypes/UiLayerHost"
SHELL_PRODUCT = "cmux-ui-layer"
SWIFT_APPEARANCES = ("light", "dark")
WEB_APPEARANCES = ("light", "dark")
# The shell's scenes (UiShellShoot.swift scenes()) by the module whose views each draws. A module the scenes all
# lean on (the design system, its tokens and icons) shoots them all. Other modules the shell links (Settings, Compat,
# the preview leaf) draw in no scene: a change there has nothing to show here. `sidebar` and `updated-card` are the
# real SidebarView over a fixed model (UiShellSidebarScene.swift), `toasts` the Toast Playground. Each scene's
# variants (`--variant`) and both looks (`--appearance light,dark`) are `cmux-ui-layer --list`'s and
# scripts/ci/ui-shell-shoot.sh's; scripts/cmux-next/check-ui-shell-scenes.py holds these tables to the hosts.
SHELL_SCENES = ("tabs", "sidebar-states", "all-themes", "keycaps", "sidebar", "updated-card", "toasts", "themed-controls")
# The heavy modules' scenes, by the UiLayerHost product that draws them. Each host links one heavy module (and what it
# needs), so a push to it is that module's incremental build plus the host's link, on the warm .build the leaf shell
# shares (ui-preview-heavy-rebuild.sh, one-module rebuilds: a per-module build 7.0 s median for AgentPane, the app
# library 31.2 s), and a leaf push never builds them. AgentPane's chat is a web page (the web gallery's looks); its
# scene draws the pane's native parts (Session Info, the act-as-me card). Each view module's scene is a DEBUG enum in
# the module (LayoutUiScene, BrowserUiScene, AgentPaneUiScene, MacScreenUiScene), so any file in it, logic or view,
# gets a before and after of the module's real views.
# CmuxNextApp has no public view to draw, and a scene hook there grows the App (the arch ratchet's app_lines row):
# it stays needs_build until a playground of its own moves out to a domain package.
HEAVY_SCENES = {
    "chief-teleport": "cmux-ui-home",  # CmuxNextHomeEngine: ChiefTeleportPlayground
    "agentpane-native": "cmux-ui-agentpane",  # CmuxNextAgentPane: AgentPaneUiScene
    "mac-screen-home": "cmux-ui-screen",  # CmuxNextMacScreen: MacScreenUiScene
    "browser-chrome": "cmux-ui-browser",  # CmuxNextBrowser: BrowserUiScene
    "screen-share-picker": "cmux-ui-browser",  # CmuxNextBrowser: ScreenShareUiScene
    "screen-share-grant": "cmux-ui-browser",
    "page-location": "cmux-ui-browser",
    "layout-columns": "cmux-ui-layout",  # CmuxNextLayout: LayoutUiScene
    "density-overlay": "cmux-ui-settings",  # CmuxNextSettingsWindow: DensityOverlayPlaygroundWindow
    "env-secrets": "cmux-ui-cloud",  # CmuxNextCloudUI: EnvSecretsPlayground
    "action-menus": "cmux-ui-actions",  # CmuxNextActions: ActionsUiScene
    "menu-bar": "cmux-ui-actions",  # CmuxNextActions: MenuBarUiScene
    "accounts-section": "cmux-ui-accounts",  # CmuxNextAccounts: AccountsUiScene
    "remote-layer-states": "cmux-ui-agentpane",  # CmuxNextRemoteLayerPane: RemoteLayerUiScene
}
HEAVY_HOST_SOURCES = {
    "UiHomeHost": ("chief-teleport",),
    "UiAgentPaneHost": ("agentpane-native", "remote-layer-states"),
    "UiScreenHost": ("mac-screen-home",),
    "UiBrowserHost": ("browser-chrome", "screen-share-picker", "screen-share-grant", "page-location"),
    "UiLayoutHost": ("layout-columns",),
    "UiSettingsHost": ("density-overlay",),
    "UiCloudHost": ("env-secrets",),
    "UiActionsHost": ("action-menus", "menu-bar"),
    "UiAccountsHost": ("accounts-section",),
}
ALL_SWIFT_SCENES = SHELL_SCENES + tuple(HEAVY_SCENES)
SWIFT_SCENES = {
    "CmuxNextTabs": ("tabs",),
    "CmuxNextSidebar": ("sidebar-states", "sidebar", "updated-card"),
    "CmuxNextDesign": SHELL_SCENES,
    "CmuxNextDesignTokens": SHELL_SCENES,
    "CmuxNextIcons": SHELL_SCENES,
    "CmuxNextHomeEngine": ("chief-teleport",),
    "CmuxNextAgentPane": ("agentpane-native",),
    "CmuxNextMacScreen": ("mac-screen-home",),
    "CmuxNextBrowser": ("browser-chrome", "screen-share-picker", "screen-share-grant", "page-location"),
    "CmuxNextLayout": ("layout-columns",),
    "CmuxNextSettingsWindow": ("density-overlay",),
    "CmuxNextCloudUI": ("env-secrets",),
    "CmuxNextActions": ("action-menus", "menu-bar"),
    "CmuxNextAccounts": ("accounts-section",),
    "CmuxNextRemoteLayerPane": ("remote-layer-states",),
}
# A Swift module whose screen is a bundled web page (build-web-bundles.sh copies webviews/ into its Resources): the
# page is the module's picture, so a push to it gets that page's gallery entries (touched.ts over these web files),
# not a needs_build miss. AgentActivityHostView is a WKWebView over webviews/src/agent-activity; its Swift is the
# socket source, the model and the bridge. The gallery draws the page over fixtures, so a Swift-only change shows
# the screen it feeds with no visible change, which the note says (web_page_of). CmuxNextPages bundles many pages,
# one per file name: not tabled until a file-to-page map exists.
SWIFT_WEB_PAGES = {
    "CmuxNextAgentActivity": ("webviews/src/agent-activity/agent-activity.gallery.tsx",),
}
# A host that links CmuxNext's CmuxGhosttyKit binary target needs the prebuilt GhosttyKit.xcframework at the tree's
# root (HomeEngine's, AgentPane's, MacScreen's, Browser's and Layout's closures do not).
GHOSTTY_PRODUCTS: set[str] = set()
GHOSTTY_STAMP = ".ui-preview-ghostty-sha"
SHELL_LINKED = {"CmuxNextUiLayerPreview", "CmuxNextSettings", "CmuxNextCompat"}
WEB_CAP = 4
# The Swift tree is whole but for the iOS app (0.5 of the tree's 1.35 GB, read by no macOS build). An allow-list drifts
# out from under the builds: the shell's settings plugin came to run scripts/cmux-next/gen-settings-sources.py, and
# every look failed on a file not checked out.
SWIFT_SPARSE = ("/*", "!/cmux-next-ios/")
# The web tree: everything but the large folders no web file imports. A hand list of folders drifted: bun install's
# postinstall reads release-notes/ and schemas/, protocol:codegen the acpmux IR, gallery entries fixtures under
# Packages/ and cmux-tui/crates/, the model catalog under web/data/; each missing one failed every web look.
WEB_SPARSE = ("/*", "!/cmux-next-ios/", "!/ghostty/", "!/ghostty-next/")
GALLERY_PORT = 4217
# Warm galleries (web tree, vite, shooter) kept at once, each on one gallery config; ports GALLERY_PORT and up.
GALLERIES = 2
# The content cache (shots/web-content): kept KEEP_H like the receipts' window, pruned past CONTENT_CACHE_MB. The
# prewarm shoots up to PREWARM_ENTRIES of the entries looks shot most in KEEP_H at each new feat-cmux-next tip, one
# entry at a time and only while no look runs, on a gallery no look holds.
CONTENT_CACHE_MB = 4096
CONTENT_SCHEMA = "ui-preview-content/3"  # in every key: a change to what a shot depends on starts a new cache
# The web shot cache's folder under shots/. A change to how a web shot is taken names a new one, so a before cached
# under the old way is never paired with an after taken the new way. web-settled: shots wait for every finite
# animation to end (ui-preview-settle.mjs); shots/web held frames caught mid-fade at a fixed 300 ms. web-warmed: no
# shot is an entry's first frame on a fresh vite (Gallery.warm_up); shots/web-settled held cold preshoot befores.
WEB_SHOTS = "web-warmed"
OLD_WEB_SHOTS = ("web", "web-settled")
PREWARM_ENTRIES = 8
KEEP_H = 36
# The published census copy (ui-preview/HOST.json on now-census) goes through the broker's state_put, which refuses a
# file over STATE_MAX (1 MiB, cmuxterm-hq tools/lane-gh-broker/parts/46-calls-state.py). The local receipts file kept
# 36 h pretty-printed with stages, plans and entries and passed it on 2026-11-26 about 11:20Z (1.4 MB by 23:30Z):
# every publish after was refused, the refusal went nowhere, and NOW read 3 covered of 2203 pushes from a copy 12 h
# old. So the published doc carries only what NOW's ui_preview reads (cmuxterm-hq fleet-reconcilers/now_ui_preview.py),
# only the window it counts, compact, and under PUBLISH_MAX bytes, oldest receipts dropped first.
PUBLISH_WINDOW_H = 25
PUBLISH_MAX = 768 << 10
PUBLISH_FILES = 8  # NOW asks only whether any is a UI path; the count stays as ui_files_n
PUBLISH_FIELDS = ("repo", "head_sha", "branch", "pushed_at", "ui_files", "recipient", "recipient_host", "posted_at", "error_posted_at", "error",
                  "synthetic", "before_cached", "before_s")
# Bounds, seconds.
FETCH_SECONDS = 180
SHALLOW_FETCH_SECONDS = 60  # a depth-1 fetch by id is about 1 s; past this the branch fetch takes over
SHALLOW_FETCH = os.environ.get("UI_PREVIEW_SHALLOW_FETCH", "1") != "0"
COLD_BUILD_SECONDS = 45 * 60
BUILD_SECONDS = 15 * 60
# No index store: a preview build is never opened in an editor, and Apple clang 21 segfaults in the index writer
# (ModuleMap::addHeader under writeUnitData) on swift-atomics' _AtomicsShims module, leaving a crash reproducer
# (.c/.sh/.cache) in the account's TMPDIR on every look.
# No debug info: a preview build is never debugged or symbolicated (a crash is the look's error text, and the symbol
# table stays), and DWARF is much of every object, module and binary the warm .build keeps. swift build spells this
# flag with one dash.
SWIFT_BUILD_FLAGS = ("--disable-index-store", "-debug-info-format", "none")


def drop_stale_build_trees(pkg: Path) -> list[Path]:
    """PKG's .build/<triple> trees of SwiftPM's native build system, removed once the default build system (swiftbuild,
    writing .build/out) owns the package: `.build/debug` then points into out/, and the native tree the toolchain last
    wrote before it moved is never read again (on a preview Mac in 2026-12 it held the warm build's objects and dSYMs a
    second time, days stale). A native build would write it afresh."""
    build = pkg / ".build"
    try:
        current = (build / "debug").resolve(strict=True)
    except OSError:
        return []
    if not current.is_relative_to((build / "out").resolve()):
        return []
    dropped = []
    for tree in sorted(build.glob("*-apple-macosx")):
        if tree.is_dir() and not tree.is_symlink():
            shutil.rmtree(tree, ignore_errors=True)
            dropped.append(tree)
    return dropped


# The warm .build/out's ceiling. One debug-info-free build of the shell and its packages sits well under it; swiftbuild
# never prunes out/, so only many commits' leftovers reach it. Past it the tree goes and the next look builds cold, so a
# preview Mac holds at most one capped tree per package.
# 4 GiB, under the host sweeps' 5 GiB cap on the same tree (state_caps ui_preview), so the worker prunes itself before a
# sweep has to (swiftbuild never prunes out/, and a preview Mac regrew it quickly under the old 8 GiB ceiling).
# UI_PREVIEW_BUILD_CAP_GIB overrides it per host.
def _cap_bytes() -> int:
    try:
        return int(float(os.environ.get("UI_PREVIEW_BUILD_CAP_GIB", "4")) * 1024**3)
    except ValueError:
        return 4 * 1024**3


BUILD_OUT_CAP_BYTES = _cap_bytes()


def tree_bytes(path: Path) -> int:
    """PATH's allocated size (du -sk); 0 when it is missing or du fails."""
    if not path.is_dir():
        return 0
    try:
        out = subprocess.run(["du", "-sk", str(path)], capture_output=True, text=True, timeout=120).stdout
        return int(out.split()[0]) * 1024
    except (OSError, subprocess.SubprocessError, ValueError, IndexError):
        return 0


def cap_build_out(pkg: Path, cap: int = BUILD_OUT_CAP_BYTES, size: Callable[[Path], int] = tree_bytes) -> int:
    """Remove PKG's .build/out when it holds more than CAP bytes: the bytes removed, 0 when it was under."""
    out = pkg / ".build" / "out"
    got = size(out)
    if got <= cap:
        return 0
    shutil.rmtree(out, ignore_errors=True)
    return got


def prune_missing_workspace_artifacts(pkg: Path) -> list[str]:
    """Drop entries from PKG/.build/workspace-state.json whose artifact path is missing on disk (or an xcframework
    lacking Info.plist), keeping `.build/out` warm. SwiftPM never re-downloads a binaryTarget listed in
    workspace-state.json after disk reclaim or an interrupted extract wipes `.build/artifacts/`, failing every
    subsequent `swift build` with `There is no XCFramework found at ...` until those stale records are removed."""
    ws = pkg / ".build" / "workspace-state.json"
    if not ws.is_file():
        return []
    try:
        doc = json.loads(ws.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    if not isinstance(doc, dict):
        return []
    obj = doc.get("object")
    if not isinstance(obj, dict):
        return []
    arts = obj.get("artifacts")
    if not isinstance(arts, list) or not arts:
        return []
    artifacts_root = (pkg / ".build" / "artifacts").resolve()
    kept = []
    pruned: list[str] = []
    for entry in arts:
        if not isinstance(entry, dict):
            kept.append(entry)
            continue
        raw_path = entry.get("path")
        if not isinstance(raw_path, str) or not raw_path:
            kept.append(entry)
            continue
        art_path = Path(raw_path)
        kind = entry.get("kind")
        is_xcf = (isinstance(kind, dict) and "xcframework" in kind) or raw_path.endswith(".xcframework")
        present = (art_path.is_dir() and (art_path / "Info.plist").is_file()) if is_xcf else art_path.exists()
        if present:
            kept.append(entry)
            continue
        pruned.append(str(entry.get("targetName") or art_path.name))
        if art_path.exists() or art_path.is_symlink():
            try:
                if art_path.resolve().is_relative_to(artifacts_root):
                    if art_path.is_dir() and not art_path.is_symlink():
                        shutil.rmtree(art_path, ignore_errors=True)
                    else:
                        art_path.unlink(missing_ok=True)
            except OSError:
                pass
    if not pruned:
        return []
    obj["artifacts"] = kept
    tmp = ws.with_name(f".{ws.name}.tmp")
    tmp.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, ws)
    return pruned
SHOOT_SECONDS = 180
# How long a shoot waits for another worker process on the same state (Worker.swift_tree_held), under PEER_SECONDS.
TREE_WAIT_S = 5 * 60
# In shots/swift/SHA/: the commit the tree was on when these shots were built. Shots without it, or naming another
# commit, are not SHA's (Worker._swift_cached).
BUILT_SHA = "built-sha"
# A peer's /shoot: its fetch, checkout, incremental build and shoot of one side (a cold build answers past it, and that
# look names the timeout; the next push finds the Mac's .build warm).
PEER_SECONDS = 10 * 60
PULL_POLL_S = 25  # GET /swift/next holds this long for a job before answering 204
PULL_STALE_S = 90  # no Mac asked for a job this long: a Swift ask fails at once instead of waiting PEER_SECONDS
# A web+Swift push posts its web pictures once they are shot and the Swift side has had this long more; the Swift
# scenes follow in a second note when they land. Before, the Swift side ran first and the web post waited on it:
# 11-28 15:29Z/15:40Z the pulling Mac did not answer in PEER_SECONDS, and two pushes whose web shots were ready
# in under 60 s posted at 710 s and 818 s (the 6 h p95).
SWIFT_GRACE_S = 20
PULL = "pull"  # worker.swift_peer under --swift-pull: a pulling Mac shoots the Swift scenes
REACH_SECONDS = PEER_SECONDS + 120  # --swift-reach: the reach's connect and lease on top of the peer's own bound

PROFILE_TOKEN_DEFAULT = "~/.config/cmux-ci/profile-token"


def profile_token_admission(path: str | None = None, host: str | None = None, run=subprocess.run,
                           environ=os.environ) -> tuple[bool, str]:
    """Return whether this display worker may enter the look pool.

    The file checks prevent an absent or malformed token from registering.  The read-only
    ``cmux-ci workers`` probe is the controller-side check, so a token minted for another
    host, expired, or revoked is refused before the worker starts its follow/claim loops.
    The probe command is injectable for tests and for fleet hosts that wrap the client.
    """
    token_path = Path(os.path.expanduser(path or environ.get("CMUX_CI_PROFILE_TOKEN_FILE", PROFILE_TOKEN_DEFAULT)))
    try:
        st = token_path.stat()
    except OSError:
        return False, f"host-bound profile token missing at {token_path}"
    if not token_path.is_file():
        return False, f"host-bound profile token path is not a regular file: {token_path}"
    if st.st_uid != os.getuid():
        return False, f"host-bound profile token is owned by another user: {token_path}"
    if st.st_mode & 0o777 != 0o600:
        return False, f"host-bound profile token must be mode 0600: {token_path}"
    try:
        token = token_path.read_text(encoding="utf-8").strip()
    except OSError:
        return False, f"host-bound profile token is unreadable: {token_path}"
    if not re.fullmatch(r"cmuxpt_[A-Za-z0-9_-]+", token):
        return False, f"host-bound profile token is malformed: {token_path}"
    command = shlex.split(environ.get("CMUX_CI_PROFILE_TOKEN_PROBE", "cmux-ci workers --online"))
    if "{host}" in command:
        command = [host if part == "{host}" else part for part in command]
    elif host:
        command.extend(["--name", host])
    try:
        probe_environ = dict(environ)
        probe_environ["CMUX_CI_PROFILE_TOKEN_FILE"] = str(token_path)
        result = run(command, env=probe_environ, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as err:
        return False, f"host-bound profile token probe failed: {err}"
    if result.returncode:
        detail = (result.stderr or "").strip().splitlines()[-1:] or [f"exit {result.returncode}"]
        return False, f"host-bound profile token was not admitted by cmux-ci: {detail[0]}"
    return True, "host-bound profile token admitted by cmux-ci"


class SwiftPulls:
    """serve --swift-pull: the Swift asks waiting for a display Mac's `pull` (GET /swift/next) and their answers
    (POST /swift/result/ID). An answer is taken only for a job still waiting; its id is random."""

    def __init__(self):
        self.cond = threading.Condition()
        self.waiting: list[dict] = []  # asked, not yet taken by a Mac
        self.answers: dict[str, dict | None] = {}  # id -> its answer (None until it comes), while its ask waits
        self.started_at = time.monotonic()
        self.polled_at = 0.0  # when a Mac last asked for a job

    def ask(self, job: dict, timeout: float = PEER_SECONDS) -> dict:
        job = dict(job, id=secrets.token_hex(16))
        with self.cond:
            now = time.monotonic()
            last_poll = self.polled_at if self.polled_at else self.started_at
            if now - last_poll > PULL_STALE_S:
                raise LookError(f"no display Mac has pulled a Swift job in {PULL_STALE_S} s (`pull --from` on the "
                                f"ui-preview-swift holder)")
            self.waiting.append(job)
            self.answers[job["id"]] = None
            self.cond.notify_all()
            try:
                if not self.cond.wait_for(lambda: self.answers[job["id"]] is not None, timeout):
                    raise LookError(f"the pulling Mac did not answer in {int(timeout)} s")
                return self.answers[job["id"]]
            finally:
                self.answers.pop(job["id"], None)
                if job in self.waiting:
                    self.waiting.remove(job)

    def next(self, timeout: float = PULL_POLL_S) -> dict | None:
        with self.cond:
            self.polled_at = time.monotonic()
            self.cond.wait_for(lambda: self.waiting, timeout)
            self.polled_at = time.monotonic()
            return self.waiting.pop(0) if self.waiting else None

    def fresh(self) -> bool:
        """A Mac asked for a job within PULL_STALE_S: an ask now goes to it."""
        with self.cond:
            now = time.monotonic()
            last_poll = self.polled_at if self.polled_at else self.started_at
            return now - last_poll <= PULL_STALE_S

    def answer(self, job_id: str, doc: dict) -> bool:
        with self.cond:
            if self.answers.get(job_id, False) is not None:
                return False
            self.answers[job_id] = doc if isinstance(doc, dict) else {"error": "the answer is not an object"}
            self.cond.notify_all()
            return True
INSTALL_SECONDS = 15 * 60
GALLERY_UP_SECONDS = 180
# The gallery's ranker of touched entries; a tree without it (a branch off main) has no gallery to shoot.
GALLERY_RANKER = "webviews/scripts/gallery/touched.ts"
STRINGS_GENERATOR = "scripts/pages/gen-strings.mjs"  # under webviews/; writes the gitignored generated/strings.json
GITHUB_REFS_GENERATOR = "scripts/gen-github-refs-wasm.mjs"
# These outputs are imported while the gallery ranks touched entries and derives the pane's stylesheet graph. They are
# ignored build products, so a resident sparse tree can have the same source digest while one has been removed.
GALLERY_GENERATED_ARTIFACTS = (
    "webviews/src/agent-session/acpmux/generated/strings.json",
    "webviews/src/gallery/generated/strings.json",
    "webviews/src/ui/designTokens.generated.ts",
    "webviews/src/ui/featureTips/tips.generated.json",
)
GITHUB_REFS_ARTIFACT = "webviews/src/githubRefs.wasm.ts"
SEND_SECONDS = 60
# The census publish (state_put of a doc up to PUBLISH_MAX through the broker) runs on the publisher's own thread, so a
# long bound costs no look. At SEND_SECONDS it timed out 417 times in two days on the two web workers (11-28..11-29)
# and NOW read a census copy an hour old, counting posted looks as uncovered.
PUBLISH_SECONDS = 240
# A fetch step slower than this says which step and refs it was, so the fetch tail (p95 38.6 s, max 176 s on 11-29,
# every one of them the brokered branch fetch) can be put on a cause.
FETCH_SLOW_S = 15
# The look's pictures also go to the push's PR on pr-media (the broker's `media` call: its privacy check, then
# raw.githubusercontent.com), because the tailnet URL is unreachable from fleet lanes: no ACL grant gives them
# the worker's port (fs-agent-lane-28's four fetches of 100.109.110.90:8765 timed out at 25 s each, 2026-11-28).
MEDIA_SECONDS = 60
MEDIA_MAX_FILES = 12  # 6 changed scenes, before and after
PIXEL_THRESHOLD = 8  # a channel difference at most this is antialiasing noise, not a change
SEND_RETRY_S = 2  # between a HOST/NAME send that failed and the bare-NAME lookup after it
PREFETCH_SECONDS = 300
# The VM's own mirror of manaflow-ai/cmux (repo-mirrors.timer, about every 15 min): the clone borrows its objects
# (objects/info/alternates), so a fetch from GitHub sends only what the mirror lacks and a checkout's blobs are local.
MIRROR = Path(os.environ.get("CMUX_UI_PREVIEW_MIRROR") or Path.home() / "Projects/.wt-mirrors/manaflow-ai/cmux.git")
# Looks run WEB_CAP at a time (fetch, verify, publish and send overlap; each gallery's web tree and the one shell tree
# are each one lock). A queued request is dropped for a newer push of its branch only once it waited this long.
LOOK_THREADS = WEB_CAP
SUPERSEDE_AGE_S = 45
# Warm befores (shadow-leo, 2026-11-28: "keep warm per-screen baselines refreshed on merge, re-render only mapped
# screens"). A look shot its base's Swift scenes on every push (swift_before, under swift_lock, before the head), and
# a push's base is a feat-cmux-next tip the worker had not shot yet. Under serve --follow a warm thread shoots each
# new tip's Swift scenes (shots/swift/TIP, the cache swift_side reads), one scene at a time, so a push's before is a
# cache read and its look shoots the head alone. A push queued or looking stops the warm between scenes (it goes on
# at the next poll); the last BASE_TIPS_KEPT warmed tips' shots stay, older ones go.
BASE_TIPS_KEPT = 8
WARM_BASE_POLL_S = 60
# A gallery shot waits this long for the frame's ready mark, then reloads the page and waits again, within its bound
# (a page that loaded while vite restarted or re-optimized its deps never marks ready on its own).
SHOT_TRY_S = 20
SHOT_BOUND_S = 60
# Files whose change makes vite restart its server or re-optimize its deps: the worker restarts the gallery itself
# after a checkout that changes one, and waits for it to answer, instead of shooting pages into vite's own restart.
GALLERY_CONFIG = ("webviews/vite.config*.ts", "webviews/vite.config*.mjs", "webviews/package.json", "webviews/dev-server/", "bun.lock",
                  "webviews/bun.lock")
# A gallery entry one side of the push does not have (the push adds it): that side's picture is a card that says so,
# not a 60 s wait for a frame that never marks ready (the frame settles the whole registry first, then fails).
ABSENT_PREFIX = "absent."
# Every gallery vite keeps its React Compiler (Babel) output on disk (webviews/reactCompiler.mjs
# CMUX_VITE_TRANSFORM_CACHE), one folder for all galleries: a vite restarted on a new config, or started on a spare
# tree, reads what any gallery already compiled instead of recompiling agent-pane (App.tsx alone ~33 s), which was
# the 41-63 s of a config push's cold side. Keyed by each module's exact code and the lockfile; pruned past
# TRANSFORM_CACHE_MB, oldest first, at warm.
TRANSFORM_CACHE_MB = 2048
PRESHOOT_FAMILIES = ("agent-pane.", "pages.")
# Files that shape every screen with no gallery entry importing them (the vite configs, the dev server): touched.ts
# ranks no entry for them, and 11-28 00-12Z 5 such pushes (webviews/vite.config.acpmux-pane.mjs,
# webviews/dev-server/hotSwapTiming.ts) went unpreviewed. Their look shoots the representative entries instead.
EVERY_SCREEN = re.compile(r"^webviews/(?:vite\.config[^/]*\.(?:ts|mts|js|mjs)$|dev-server/)")
# A shot whose page held modules from before a checkout under the same vite: its import of a module vite has since
# invalidated (URL `?t=...`) fails ("Failed to fetch dynamically imported module"), on every entry of the look.
# 11-28 00-12Z 6 looks took no shot this way, of files that load fine on a fresh vite. The look restarts that
# gallery's vite and shoots once more on a cold page.
STALE_MODULE = "Failed to fetch dynamically imported module"
# vite's optimized deps, one folder per gallery config in each tree (node_modules/.vite-<key>, CMUX_VITE_CACHE_DIR;
# inside webviews/, where the gallery's fs.allow lets vite serve it), the newest DEPS_KEYS kept: a gallery back on a
# config it served keeps its deps instead of a scan and bundle, and two galleries never share one folder.
DEPS_KEYS = 6
ENTRY_ID = re.compile(r'\bid:\s*"([a-z0-9][a-z0-9.-]*)"')
NO_LAZY = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")[:-4] + "Z"


def parse_ts(value) -> dt.datetime | None:
    try:
        t = dt.datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)


def log(message: str) -> None:
    print(f"{utc_now()} ui-preview: {message}", file=sys.stderr, flush=True)


def tail(text, most: int = 400) -> str:
    if isinstance(text, bytes):
        text = text.decode("utf-8", "replace")
    return " ".join((text or "").split())[-most:]


def error_excerpt(text, most: int = 500) -> str:
    """Keep the error's identifying prefix and its final stderr tail in bounded receipts and notices."""
    if isinstance(text, bytes):
        text = text.decode("utf-8", "replace")
    compact = " ".join((text or "").split())
    if len(compact) <= most:
        return compact
    marker = " … "
    head = min(160, max(1, (most - len(marker)) // 2))
    tail_length = most - len(marker) - head
    return f"{compact[:head]}{marker}{compact[-tail_length:]}"


def pixel_diff(before: Path, after: Path) -> dict | None:
    """Changed pixels between two shots: {"changed_px", "pct", "bbox"} (bbox: left, top, right, bottom), or
    {"size"} when the sizes differ; None without Pillow or for an unreadable PNG. A lane that cannot open the
    images still learns how much changed and where."""
    try:
        from PIL import Image, ImageChops
    except ImportError:
        return None
    try:
        with Image.open(before) as a_img, Image.open(after) as b_img:
            a, b = a_img.convert("RGB"), b_img.convert("RGB")
    except (OSError, ValueError):
        return None
    if a.size != b.size:
        return {"size": [list(a.size), list(b.size)]}
    mask = ImageChops.difference(a, b).convert("L").point(lambda v: 255 if v > PIXEL_THRESHOLD else 0)
    changed = mask.histogram()[255]
    box = mask.getbbox()
    return {"changed_px": changed, "pct": round(100 * changed / max(1, a.width * a.height), 2),
            "bbox": list(box) if box else None}


def diff_text(diff: dict) -> str:
    if "size" in diff:
        (bw, bh), (aw, ah) = diff["size"]
        return f"size changed {bw}x{bh} -> {aw}x{ah}"
    box = diff.get("bbox")
    where = f", within x {box[0]}-{box[2]} y {box[1]}-{box[3]}" if box else ""
    return f"{diff['changed_px']:,} px changed ({diff['pct']}%){where}"


def send_targets(req: dict) -> list[str]:
    """Whom a look's message goes to, in order: HOST/NAME when the request names the pushing session's host and the
    recipient is a bare name, then the recipient as given."""
    recipient, host = str(req["recipient"]), req.get("recipient_host")
    if host and "/" not in recipient and SESSION.match(str(host)) and "/" not in str(host):
        return [f"{host}/{recipient}", recipient]
    return [recipient]


def send_why(text) -> str:
    """A send's refusal, its `send:` line first: lane-gh prints hints (a report's --state) before the refusal, and
    the last 400 characters cut the refusal in half."""
    lines = [ln.strip() for ln in (text.decode("utf-8", "replace") if isinstance(text, bytes) else text or "").splitlines()]
    why = [ln for ln in lines if "send:" in ln and "reads faster" not in ln]
    return tail(" ".join(why) if why else "\n".join(lines), 300)


class LookError(Exception):
    pass


class NoShotError(LookError):
    """A look that ran and shot nothing: its errors say why."""


# A touched.ts failure is the head's own code failing to load (a pusher's bug), not this worker's.
PUSHER_ERROR = "touched.ts exited"


def run(argv: list[str], cwd: Path | None = None, timeout: float = 120, env: dict | None = None,
        what: str | None = None) -> str:
    """Runs argv and returns its stdout; a failure or a timeout raises LookError naming WHAT and its last words."""
    what = what or argv[0]
    try:
        done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=timeout,
                              env={**os.environ, **(env or {})})
    except subprocess.TimeoutExpired as err:
        raise LookError(f"{what} ran past {int(timeout)} s: {tail(err.stderr or err.stdout)}") from None
    except OSError as err:
        raise LookError(f"{what} could not start: {err}") from None
    if done.returncode != 0:
        raise LookError(f"{what} exited {done.returncode}: {tail(done.stderr or done.stdout)}")
    return done.stdout


def git(repo: Path, *args: str, timeout: float = 120) -> str:
    return run(["git", "-C", str(repo), *args], timeout=timeout, what=f"git {args[0]}").strip()


class SwiftRun:
    """One look's Swift sides (before, then after) on a thread of their own, so the web side shoots meanwhile and
    a slow or silent Mac does not hold the web post. pairs and error are set before done."""

    def __init__(self, worker, req: dict, scenes: list[str], stages: "Stages") -> None:
        self.pairs: list = []
        self.error: str | None = None
        self.done = threading.Event()
        self.thread = threading.Thread(target=self._run, args=(worker, req, scenes, stages), daemon=True,
                                       name=f"swift-{req['head_sha'][:8]}")
        self.thread.start()

    @staticmethod
    def _side(worker, sha: str, scenes: list[str], branch: str | None = None) -> tuple[dict, list[str]]:
        """Shoot one commit's scenes, retrying missing scenes separately when a host rejects a group.

        A scene can be introduced on the head while its base predates the host or scene. UiShellShootKit rejects
        that whole product group, so the base side must not prevent the head side from running.
        """
        requested = list(dict.fromkeys(scenes))
        shots: dict = {}
        errors: list[str] = []
        try:
            shots.update(worker.swift_side(sha, requested, branch))
        except LookError as err:
            errors.append(str(err))
        missing = [scene for scene in requested if scene not in shots]
        for scene in missing:
            try:
                shots.update(worker.swift_side(sha, [scene], branch))
            except LookError as err:
                errors.append(f"{scene}: {err}")
        if len(shots) == len(requested):
            errors.clear()
        return shots, errors

    def _run(self, worker, req, scenes, stages) -> None:
        try:
            with worker.swift_lock:
                with stages("swift_before"):
                    before, _ = self._side(worker, req["base_sha"], scenes)
                with stages("swift_after"):
                    after, after_errors = self._side(worker, req["head_sha"], scenes, req.get("branch"))
            self.pairs = []
            for scene in scenes:
                before_shots = worker.appearance_shots(before.get(scene))
                after_shots = worker.appearance_shots(after.get(scene))
                appearances = list(dict.fromkeys((*before_shots, *after_shots)))
                for appearance in appearances:
                    before_path, after_path = before_shots.get(appearance), after_shots.get(appearance)
                    if appearance == "system":
                        self.pairs.append(("swift", scene, before_path, after_path))
                    else:
                        self.pairs.append(("swift", scene, appearance, before_path, after_path))
            if after_errors:
                self.error = "; ".join(after_errors)
        except LookError as err:
            self.error = str(err)
        except Exception as err:  # a bug here must not leave the look waiting on done forever
            self.error = f"{type(err).__name__}: {err}"
        finally:
            self.done.set()


class Stages:
    """Wall seconds per named stage, in order."""

    def __init__(self) -> None:
        self.seconds: dict[str, float] = {}
        self.counts: dict[str, int] = {}  # not seconds: the receipt's web_cache (stages sum to the look's time)

    def __call__(self, name: str):
        stages = self

        class _Timer:
            def __enter__(self):
                self.began = time.monotonic()

            def __exit__(self, *exc):
                stages.seconds[name] = round(stages.seconds.get(name, 0) + time.monotonic() - self.began, 3)
                return False

        return _Timer()


# ---- the request ---------------------------------------------------------------------------------------------

def check_request(req) -> dict:
    """The request, checked; raises LookError on anything this worker will not act on."""
    if not isinstance(req, dict) or req.get("schema") != SCHEMA_REQUEST:
        raise LookError(f"not a {SCHEMA_REQUEST} request")
    if req.get("repo") != CMUX_REPO:
        raise LookError(f"repo must be {CMUX_REPO}, not {req.get('repo')!r}")
    for key in ("head_sha", "base_sha"):
        if not SHA.match(str(req.get(key) or "")):
            raise LookError(f"{key} must be 40 hex")
    if req.get("branch") is not None and not BRANCH.match(str(req["branch"])):
        raise LookError("branch is not a plain branch name")
    if not SESSION.match(str(req.get("recipient") or "")):
        raise LookError("recipient must name a session")
    files = req.get("ui_files")
    if not isinstance(files, list) or not files or not all(isinstance(f, str) and f and ".." not in f
                                                          and not f.startswith("/") for f in files):
        raise LookError("ui_files must be a non-empty list of repo paths")
    if parse_ts(req.get("pushed_at")) is None:
        raise LookError("pushed_at must be an ISO time")
    return req


def plan(files: list[str]) -> dict:
    """Which kinds of look the changed FILES need and which scenes: {swift: [scenes], web: bool, needs_build:
    [paths], nothing: [paths]}. Pure: the diff alone."""
    swift: list[str] = []
    web = False
    needs_build: list[str] = []
    nothing: list[str] = []
    web_pages: list[str] = []
    web_page_of: list[str] = []
    for path in files:
        if path.startswith(WEB_PREFIXES):
            web = True
        elif path.startswith(SHELL_PACKAGE + "/Sources/"):
            target = path[len(SHELL_PACKAGE + "/Sources/"):].split("/", 1)[0]
            swift.extend(HEAVY_HOST_SOURCES.get(target, SHELL_SCENES))
        elif path.startswith(SWIFT_ROOT):
            module = path[len(SWIFT_ROOT):].split("/", 1)[0]
            if module in SWIFT_SCENES:
                swift.extend(SWIFT_SCENES[module])
            elif module in SWIFT_WEB_PAGES:
                web = True
                web_pages.extend(SWIFT_WEB_PAGES[module])
                web_page_of.append(module)
            elif module in SHELL_LINKED:
                nothing.append(path)
            elif path.endswith(".swift") or "/" in path[len(SWIFT_ROOT):]:
                needs_build.append(path)
        elif path.startswith("Packages/macOS/CmuxNext/"):
            # Package.swift, Tests, resources outside Sources: a manifest needs a build; tests show nothing.
            (needs_build if path.endswith("Package.swift") else nothing).append(path)
        else:
            nothing.append(path)
    out = {"swift": [s for s in ALL_SWIFT_SCENES if s in swift], "web": web, "needs_build": needs_build,
           "nothing": nothing}
    if web_pages:
        out["web_pages"] = list(dict.fromkeys(web_pages))
        out["web_page_of"] = list(dict.fromkeys(web_page_of))
    return out


def screen_map(files: list[str]) -> dict:
    """Each UI file in FILES by what shows it: {path: [scenes] | "web" | "needs_build" | "nothing"}, the plan of that
    one file. The count of needs_build files is the coverage gap: each names a module no scene host draws yet."""
    out: dict = {}
    for path in files:
        if not path.startswith(UI_PREFIXES):
            continue
        p = plan([path])
        out[path] = p["swift"] or ("web" if p["web"] else "needs_build" if p["needs_build"] else "nothing")
    return out


def command_map(args) -> int:
    """`map [--tree DIR] [--json]`: every UI file in the tree's index by its screen, and the unmapped ones by name."""
    files = subprocess.run(["git", "-C", args.tree, "ls-files", "--", *UI_PREFIXES], check=True, text=True,
                           capture_output=True).stdout.split()
    got = screen_map(files)
    unmapped = sorted(f for f, v in got.items() if v == "needs_build")
    if args.json:
        print(json.dumps({"files": len(got), "unmapped": unmapped, "map": got}, indent=1, sort_keys=True))
        return 0
    by_module: dict = {}
    for f in unmapped:
        module = f[len(SWIFT_ROOT):].split("/", 1)[0] if f.startswith(SWIFT_ROOT) else f
        by_module[module] = by_module.get(module, 0) + 1
    print(f"{len(got)} UI files, {len(unmapped)} with no scene host (needs an app build)")
    for module, n in sorted(by_module.items(), key=lambda kv: -kv[1]):
        print(f"{n:6d}  {module}")
    return 0


# ---- the warm trees --------------------------------------------------------------------------------------------

class Gallery:
    """One web tree with its node_modules, its vite dev server (gallery:dev on its own port) and its resident shooter
    (one chromium). A worker keeps up to GALLERIES of them, each on one gallery config: a look whose sides differ in
    config shoots each side on a vite already on that config. Restarting one vite costs more than its start: the
    restart drops vite's module graph, and the next page recompiles it (40-60 s for agent-pane entries)."""

    def __init__(self, worker: "Worker", tree: Path, port: int, name: str) -> None:
        self.worker = worker
        self.tree = tree
        self.port = port
        self.name = name
        self.key: str | None = None  # the gallery config of the tree's checkout (Worker.gallery_key)
        self.used = 0.0
        self.lock = threading.Lock()  # the tree, its vite and its shooter: one side's checkout and shots at a time
        self.proc: subprocess.Popen | None = None
        self.lock_hash: str | None = None
        self.strings_hash: str | None = None
        self.shooter: subprocess.Popen | None = None
        self.shooter_lines: "queue.Queue[str | None]" = queue.Queue()
        # The entries this vite has drawn once (a throwaway shot, Gallery.warm_up): cleared when the vite stops.
        self.warmed: set[tuple[str, str]] = set()
        suffix = "" if name == "web" else f"-{name}"
        self.log_path = worker.state / f"gallery-dev{suffix}.log"
        self.shooter_log = worker.state / f"shooter{suffix}.log"

    def checkout(self, sha: str) -> None:
        """The tree at SHA. A checkout that changes the gallery's config, deps or dev server restarts the gallery here
        (start waits for it to answer): vite would restart or re-optimize on its own, and pages loaded meanwhile
        never marked ready (every base-side shot of a vite.config.ts push timed out at 60 s)."""
        old = None
        if (self.tree / ".git").exists():
            with _suppress():
                old = git(self.tree, "rev-parse", "HEAD").strip()
        self.worker.ensure_tree(self.tree, WEB_SPARSE, sha)
        if old and old != sha and self.worker.gallery_config_changed(old, sha):
            log(f"gallery {self.name}: config changed {old[:12]}..{sha[:12]}: restarting it")
            self.stop()
        self.key = self.worker.gallery_key(sha)

    def entry_ids(self) -> set[str]:
        """The gallery entry ids the tree's checkout holds, as the dev server's entry index reads them
        (webviews/dev-server/galleryHost.ts readEntryIndex: the first `id: "..."` after `export default` in each
        *.gallery.ts(x), else the file's first)."""
        ids = set()
        root = self.tree / "webviews" / "src"
        if not root.is_dir():
            return ids
        stack = [os.fspath(root)]
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name != "node_modules":
                                    stack.append(entry.path)
                                continue
                        except OSError:
                            continue
                        if not name.endswith((".gallery.ts", ".gallery.tsx")):
                            continue
                        with _suppress():
                            with open(entry.path, "r", encoding="utf-8", errors="replace") as fh:
                                text = fh.read()
                            at = text.find("export default")
                            m = (ENTRY_ID.search(text[at:]) if at >= 0 else None) or ENTRY_ID.search(text)
                            if m:
                                ids.add(m.group(1))
            except OSError:
                pass
        return ids

    def install(self) -> bool:
        """bun install when the lockfile changed since the last install; True when it ran. Then the strings tables
        when a catalog or their generator changed: generated/strings.json is gitignored build output that only
        bun install's postinstall writes, so a push adding a catalog on an unchanged lockfile had no table and
        touched.ts failed "Cannot find module '../generated/strings.json'" (3 looks on 11-27). Check the outputs too,
        because a resident sparse tree can lose an ignored output without changing the source digest."""
        lock = self.tree / "bun.lock"
        digest = git(self.tree, "hash-object", str(lock)) if lock.exists() else "none"
        ran = False
        if digest != self.lock_hash or not (self.tree / "webviews" / "node_modules").is_dir():
            run([self.worker.bun(), "install", "--frozen-lockfile"], cwd=self.tree / "webviews",
                timeout=INSTALL_SECONDS, what="bun install")
            self.lock_hash = digest
            ran = True
        strings = self.strings_digest()
        if ran:
            self.strings_hash = strings  # the postinstall wrote them
        missing = [path for path in GALLERY_GENERATED_ARTIFACTS if not (self.tree / path).exists()]
        if strings != self.strings_hash or missing:
            run([self.worker.bun(), STRINGS_GENERATOR, "--best-effort"], cwd=self.tree / "webviews",
                timeout=INSTALL_SECONDS, what="gen-strings")
            self.strings_hash = strings
        # The output is ignored and survives branch checkouts. Always ask the generator to validate its source key so
        # a module made for the previous checkout cannot poison touched.ts; a current module takes the generator's
        # fast path without compiling.
        run([self.worker.bun(), GITHUB_REFS_GENERATOR, "--best-effort"], cwd=self.tree / "webviews",
            timeout=INSTALL_SECONDS, what="gen-github-refs-wasm")
        return ran

    def strings_digest(self) -> str:
        """The checkout's string catalogs and their generator, as git names them (a tree read, no file hashing)."""
        listed = git(self.tree, "ls-tree", "-r", "HEAD", "--", "webviews/src", f"webviews/{STRINGS_GENERATOR}")
        return hashlib.sha256("".join(ln for ln in listed.splitlines(keepends=True)
                                      if ".xcstrings" in ln or ln.rstrip().endswith(STRINGS_GENERATOR)).encode()
                              ).hexdigest()

    def deps_dir(self, key: str | None = None) -> Path:
        return self.tree / "webviews" / "node_modules" / f".vite-{key or self.key or 'none'}"

    def vite_env(self) -> dict:
        """The gallery vite's port, the React Compiler pass, the shared transform cache and this config's deps folder.
        oxc, not babel: four agent-pane entries on a cold vite took 64-70 s under babel (App.tsx alone ~33 s) and
        21 s under oxc, with byte-identical PNGs. The transform cache only applies under babel (reactCompiler.mjs
        returns before it for oxc); it stays set so CMUX_REACT_COMPILER=babel in the worker's env is still fast."""
        return {"CMUX_GALLERY_DEV_PORT": str(self.port),
                "CMUX_REACT_COMPILER": os.environ.get("CMUX_REACT_COMPILER") or "oxc",
                "CMUX_VITE_TRANSFORM_CACHE": str(self.worker.state / "vite-transforms"),
                "CMUX_VITE_CACHE_DIR": str(self.deps_dir())}

    def seed_deps(self) -> None:
        """This config's deps folder: kept when the tree served the config before; else a copy of a sibling's on the
        same config, else of this tree's newest. vite keeps a copy whose hash still matches (most config pushes leave
        the deps alone) instead of a 50 s scan and bundle. The newest DEPS_KEYS folders stay."""
        mine = self.deps_dir()
        modules = mine.parent
        if not modules.is_dir():
            return
        if not mine.exists():
            same = [g.deps_dir(self.key) for g in self.worker.galleries if g is not self]
            own = sorted(modules.glob(".vite-*"), key=lambda p: p.stat().st_mtime, reverse=True)
            source = next((d for d in [*same, *own] if d.is_dir() and (d / "deps").is_dir()), None)
            if source is not None:
                with _suppress():
                    shutil.copytree(source, mine, symlinks=True, ignore=shutil.ignore_patterns("deps_temp_*"))
        with _suppress():
            mine.mkdir(exist_ok=True)
            os.utime(mine)
        kept = sorted(modules.glob(".vite-*"), key=lambda p: p.stat().st_mtime, reverse=True)
        for old in kept[DEPS_KEYS:]:
            shutil.rmtree(old, ignore_errors=True)

    def up(self) -> bool:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/gallery/", timeout=3) as r:
                return r.status == 200
        except OSError:
            return False

    def start(self) -> None:
        if self.proc is not None and self.proc.poll() is None and self.up():
            return
        self.stop()
        self.warmed.clear()
        self.seed_deps()
        logf = open(self.log_path, "ab")
        self.proc = subprocess.Popen([self.worker.bun(), "run", "gallery:dev"], cwd=self.tree / "webviews",
                                     stdout=logf, stderr=subprocess.STDOUT, start_new_session=True,
                                     env={**os.environ, **self.vite_env()})
        deadline = time.monotonic() + GALLERY_UP_SECONDS
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise LookError(f"gallery:dev exited {self.proc.returncode} (see {self.log_path})")
            if self.up():
                return
            time.sleep(0.5)
        raise LookError(f"gallery:dev did not answer in {GALLERY_UP_SECONDS} s")

    def stop(self) -> None:
        if self.proc is not None:
            # Its own group, whatever the leader's state: a child of an exited leader goes too.
            with _suppress():
                os.killpg(self.proc.pid, signal.SIGTERM)
            with _suppress():
                self.proc.wait(10)
        self.proc = None
        self.warmed.clear()

    def warm_up(self, entries: list[str], out: Path, appearance: str = "dark") -> None:
        """One throwaway shot of each of ENTRIES this vite has not drawn yet, before the measured one. An entry's first
        page on a fresh vite marks ready while its modules, fonts and styles still arrive, so that frame is not the
        one a warm page draws: the preshoot's agent-pane.access-offer, shot first on a cold vite and cached as the
        next push's before, differed from every warm after by 7.91% though neither side changed it (#65743,
        11-28; 0 px across warm head and base shots, job b85317d29211d429e3baacf4). The frame is discarded; a
        warm-up that fails leaves the measured shot to the usual path."""
        cold = [e for e in entries if (appearance, e) not in self.warmed]
        if not cold:
            return
        scratch = out.with_name(f".{out.name}.warm")
        shutil.rmtree(scratch, ignore_errors=True)
        scratch.mkdir(parents=True)
        spec = {"base": f"http://127.0.0.1:{self.port}/gallery/", "scheme": appearance, "out": str(scratch),
                "try_ms": SHOT_TRY_S * 1000, "bound_ms": SHOT_BOUND_S * 1000,
                "shots": [{"name": e, "entry": e} for e in cold]}
        try:
            shots, _ = self.collect(self.shoot_resident(spec), scratch)
            self.warmed.update((appearance, entry) for entry in shots)
        except LookError as err:
            log(f"gallery {self.name}: the warm-up shot of {len(cold)} entries: {err}")
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    def scenes(self, files: list[str]) -> list[str]:
        """The gallery entries touched.ts ranks first for FILES, at the tree's checkout."""
        return self.scene_plan(files)["entries"]

    def scene_plan(self, files: list[str] | None = None, entries: list[str] | None = None,
                   base: str | None = None) -> dict:
        """touched.ts at the tree's checkout: {"entries": the WEB_CAP it ranks first for FILES (or ENTRIES as given),
        "inputs": {entry: repo paths its picture is made of}, "base_inputs": the same at BASE ({entry: None} where
        git cannot say), "everything": its EVERYTHING patterns}. The inputs key the content cache; a touched.ts
        without --inputs (an older checkout) leaves them empty and the look shoots as before."""
        try:
            # A head branched before touched.ts had --inputs: its parseArgs refuses the flag, so it is not passed.
            inputs_on = "entryInputs" in (self.tree / GALLERY_RANKER).read_text(errors="replace")
        except OSError:
            inputs_on = False
        if entries is not None and not inputs_on:
            return {"entries": [], "inputs": {}, "base_inputs": {}, "everything": []}
        arg = self.worker.state / f"touched-{threading.get_ident()}.txt"
        arg.write_text("\n".join(files if entries is None else entries) + "\n")
        argv = [self.worker.bun(), "scripts/gallery/touched.ts", "--changed" if entries is None else "--entries", str(arg)]
        if inputs_on:
            argv += ["--inputs", str(WEB_CAP * 2)] + (["--base", base] if base else [])
        try:
            out = run(argv, cwd=self.tree / "webviews", timeout=120, what="touched.ts")
        finally:
            with _suppress():
                arg.unlink()
        touched = json.loads(out)
        if entries is None:
            ranked = [r.get("id") for r in touched.get("ranked") or [] if isinstance(r, dict)]
        else:
            ranked = list(entries)
        picked = [i for i in ranked if isinstance(i, str) and re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]*$", i)][:WEB_CAP]
        if entries is not None:
            picked = [i for i in ranked if isinstance(i, str) and re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]*$", i)]
        return {"entries": picked,
                "inputs": touched.get("inputs") if isinstance(touched.get("inputs"), dict) else {},
                "base_inputs": touched.get("base_inputs") if isinstance(touched.get("base_inputs"), dict) else {},
                "everything": [p for p in touched.get("everything") or [] if isinstance(p, str)]}

    def shoot(self, entries: list[str], out: Path, absent: dict | None = None) -> dict:
        """ENTRIES shot into OUT in both light and dark appearances.

        The resident shooter is reused between appearances. An entry in ABSENT ({entry: sha}) is not in this
        checkout, so each appearance gets a card saying so (file ABSENT_PREFIX...). The return value is
        ``{entry: {appearance: filename}}`` with filenames relative to OUT.
        """
        if out.exists():
            shutil.rmtree(out)
        out.mkdir(parents=True)
        absent = absent or {}
        all_shots: dict[str, dict[str, str]] = {}
        failures = []
        for appearance in WEB_APPEARANCES:
            part = out / f".{appearance}"
            part.mkdir(parents=True, exist_ok=True)
            self.warm_up([e for e in entries if e not in absent], part, appearance)
            spec = {"base": f"http://127.0.0.1:{self.port}/gallery/", "scheme": appearance, "out": str(part),
                    "try_ms": SHOT_TRY_S * 1000, "bound_ms": SHOT_BOUND_S * 1000,
                    "shots": [{"name": e, "entry": e, **({"absent": absent[e][:12]} if e in absent else {})}
                              for e in entries]}
            try:
                rows = self.shoot_resident(spec)
            except LookError as err:
                log(f"the resident shooter ({self.name}, {appearance}): {err}; one cold shoot")
                self.stop_shooter()
                rows = self.shoot_once(spec, part)
            shots, errors = self.collect(rows, part)
            if not shots and entries and any(STALE_MODULE in e for e in errors):
                log(f"gallery {self.name}: a stale module graph ({tail(errors[0], 160)}): restarting its vite, one cold shoot")
                self.stop_shooter()
                self.stop()
                self.start()
                self.warm_up([e for e in entries if e not in absent], part, appearance)
                shots, errors = self.collect(self.shoot_once(spec, part), part)
            if not shots and entries:
                failures.append(f"{appearance}: {tail('; '.join(errors)) or 'no answer'}")
            for entry, rel in shots.items():
                source = part / rel
                name = Path(rel).name
                if name.startswith(ABSENT_PREFIX):
                    name = f"{ABSENT_PREFIX}{appearance}.{name[len(ABSENT_PREFIX):]}"
                else:
                    name = f"{appearance}.{name}"
                shutil.copyfile(source, out / name)
                all_shots.setdefault(entry, {})[appearance] = name
            self.warmed.update((appearance, entry) for entry in shots)
            shutil.rmtree(part, ignore_errors=True)
        if failures:
            raise LookError(f"the gallery shoot missed an appearance: {'; '.join(failures)}")
        return all_shots

    @staticmethod
    def collect(rows: list, out: Path) -> tuple[dict, list[str]]:
        """A shooter's answer as ({entry: file} of the shots on disk, [the errors it named])."""
        shots = {row["name"]: row["file"] for row in rows
                 if isinstance(row, dict) and row.get("file") and (out / row["file"]).is_file()}
        return shots, [str(r.get("error")) for r in rows if isinstance(r, dict) and r.get("error")]

    def representative_entries(self) -> list[str]:
        """The entries a change to the gallery as a whole shows: the first one touched.ts ranks for the gallery
        itself, plus one entry of each big family (PRESHOOT_FAMILIES)."""
        entries = self.scenes(["webviews/src/gallery/warm"])[:1]
        held = sorted(self.entry_ids())
        for family in PRESHOOT_FAMILIES:
            pick = next((e for e in held if e.startswith(family)), None)
            if pick and not any(e.startswith(family) for e in entries):
                entries.append(pick)
        return entries

    def shoot_once(self, spec: dict, out: Path) -> list:
        (out / "spec.json").write_text(json.dumps(spec))
        try:
            done = subprocess.run([self.worker.bun(), str(HERE / "ui-preview-shoot.mjs"), str(out / "spec.json"),
                                   str(out)], cwd=self.tree / "webviews", capture_output=True, text=True,
                                  timeout=SHOOT_SECONDS)
        except subprocess.TimeoutExpired:
            raise LookError(f"the gallery shoot ran past {SHOOT_SECONDS} s") from None
        rows = []
        for line in done.stdout.splitlines():
            with _suppress():
                rows.append(json.loads(line))
        if not rows and done.returncode != 0:
            raise LookError(f"the gallery shoot exited {done.returncode}: {tail(done.stderr or done.stdout)}")
        return rows

    def shoot_resident(self, spec: dict) -> list:
        """One spec line to `ui-preview-shoot.mjs --serve` (started on first use, cwd the tree's webviews/), one
        answer line back: {"shots": [{name, file} | {name, error}]}."""
        if self.shooter is None or self.shooter.poll() is not None:
            self.shooter_lines = queue.Queue()
            with open(self.shooter_log, "ab") as logf:
                self.shooter = subprocess.Popen([self.worker.bun(), str(HERE / "ui-preview-shoot.mjs"), "--serve"],
                                                cwd=self.tree / "webviews", stdin=subprocess.PIPE,
                                                stdout=subprocess.PIPE, stderr=logf, text=True, start_new_session=True)
            lines, stdout = self.shooter_lines, self.shooter.stdout

            def pump() -> None:
                for line in stdout:
                    lines.put(line)
                lines.put(None)

            threading.Thread(target=pump, name=f"shooter-out-{self.name}", daemon=True).start()
        try:
            self.shooter.stdin.write(json.dumps(spec) + "\n")
            self.shooter.stdin.flush()
        except (OSError, ValueError) as err:
            raise LookError(f"could not hand it the spec: {err}") from None
        deadline = time.monotonic() + SHOOT_SECONDS
        while True:
            try:
                line = self.shooter_lines.get(timeout=max(0.1, deadline - time.monotonic()))
            except queue.Empty:
                raise LookError(f"no answer in {SHOOT_SECONDS} s") from None
            if line is None:
                raise LookError(f"it exited {self.shooter.wait()} (see {self.shooter_log})")
            with _suppress():
                answer = json.loads(line)
                if isinstance(answer, dict) and isinstance(answer.get("shots"), list):
                    return answer["shots"]

    def stop_shooter(self) -> None:
        if self.shooter is not None:
            if self.shooter.poll() is None:
                with _suppress():
                    self.shooter.stdin.close()
                with _suppress():
                    self.shooter.wait(10)
            # Its own group, whatever the leader's state: a child of an exited leader goes too.
            with _suppress():
                os.killpg(self.shooter.pid, signal.SIGTERM)
        if self.shooter is not None and self.shooter.stdout is not None:
            with _suppress():
                self.shooter.stdout.close()
        self.shooter = None


class Worker:
    def __init__(self, state: Path, public: str | None, send: str | None, publish: str | None,
                 host: str | None = None) -> None:
        self.state = state.resolve()
        self.state.mkdir(parents=True, exist_ok=True)
        self.clone = self.state / "cmux"
        self.swift_tree = self.state / "swift"
        self.public = (public or "").rstrip("/")
        self.send_template = send
        self.publish_template = publish
        self.host = host or socket.gethostname().split(".")[0]
        self.started_at = dt.datetime.now(dt.timezone.utc)  # before warm: replayed() measures from the takeover
        self.receipts_path = self.state / f"ui-preview-{self.host}.json"
        self.swift_lock = threading.Lock()  # the shell's tree and .build
        # The clone's fetches: one lock per ref or id fetched (Worker.fetching), so a prefetch and a look never fetch
        # one head twice while pushes to different branches fetch at once. One lock for every fetch serialized a burst:
        # four pushes at 01:23Z on 11-28 each waited 166-190 s in the look's fetch on gcp-agent-lane-1.
        self.clone_lock = threading.Lock()
        self.fetch_locks: dict[str, threading.Lock] = {}
        self.fetch_locks_lock = threading.Lock()
        self.receipt_lock = threading.Lock()
        self.follow_ups: list[threading.Thread] = []  # late Swift posts (tests join them)
        self.swift_on = True  # serve --no-swift: a web-only worker
        self.swift_peer = ""  # serve --swift-peer: the display Mac that shoots this worker's Swift scenes;
        # PULL under --swift-pull: a display Mac's `pull` takes them from self.pulls
        self.pulls = SwiftPulls()
        self.swift_reach = ""  # serve --swift-reach CMD: the standby Mac's `shoot`, run when no Mac pulls
        self.mirror = MIRROR if (MIRROR / "objects").is_dir() else None
        self.publisher = Publisher(self)
        # The pictures go to pr-media, and the PR's UI preview section (post_section), when this worker delivers
        # (serve --send: a test's worker writes outbox/ and calls nothing) and this host has a broker client. Neither
        # write needs a session: the broker takes `media` (no force) for any open PR after its privacy check, and
        # `pr_edit ui_preview_section` from any client; lane-gh names a session-less caller vm-shell for exactly these
        # two (cmux-infra tools/service_identity.py vm_shell_ui_preview_writer). Before this, both were gated on a
        # session name the systemd worker never has, and 0 of its 356 looks in 36 h reached a PR.
        self.lane_gh_bin = shutil.which("lane-gh") or ""
        delivers = bool(self.lane_gh_bin) and bool(send)
        self.media_on = delivers and os.environ.get("UI_PREVIEW_MEDIA", "1") != "0"
        self.section_on = self.media_on and os.environ.get("UI_PREVIEW_SECTION", "1") != "0"
        self.newest: dict[str, tuple[float, str]] = {}  # branch -> (received, head) of its newest queued request
        self.newest_lock = threading.Lock()
        self.galleries_lock = threading.Lock()
        self.gallery_keys: dict[str, str] = {}  # sha -> its gallery config's key
        self.web = Gallery(self, self.state / "web", GALLERY_PORT, "web")
        self.galleries = [self.web]
        self.content = self.state / "shots" / "web-content"
        self.blobs_lock = threading.Lock()
        self.blobs: "collections.OrderedDict[str, dict]" = collections.OrderedDict()  # sha -> {path: blob}, a few
        self.looks_running = 0
        self.looks_lock = threading.Lock()
        self.prewarm_wake = threading.Event()
        self.prewarm_thread: threading.Thread | None = None
        self.prewarmed: str | None = None  # the base tip the prewarm last finished
        self.warm_tips_path = self.state / "warm-tips.json"  # warmed BASE_BRANCH tips, newest first
        self.warm_tips_lock = threading.Lock()

    # The clone and its worktrees.
    @contextlib.contextmanager
    def fetching(self, *keys: str):
        """Hold the fetch lock of each of KEYS (`ref:BRANCH`, `id:SHA`), taken in sorted order (no deadlock)."""
        with self.fetch_locks_lock:
            locks = [self.fetch_locks.setdefault(k, threading.Lock()) for k in sorted(set(keys))]
        with contextlib.ExitStack() as held:
            for lock in locks:
                held.enter_context(lock)
            yield

    def ensure_clone(self) -> None:
        with self.clone_lock:
            if not ((self.clone / "HEAD").exists() or (self.clone / ".git").exists()):
                log(f"cloning {CMUX_URL} (blob-less{', borrowing ' + str(self.mirror) if self.mirror else ''}) "
                    f"into {self.clone}")
                run(["git", "clone", "--filter=blob:none", "--no-checkout", "--single-branch", "--branch", BASE_BRANCH,
                     *(["--reference-if-able", str(self.mirror)] if self.mirror else []), CMUX_URL, str(self.clone)],
                    timeout=1800, what="git clone")
            self.borrow_mirror()

    def borrow_mirror(self) -> None:
        """The clone reads the VM mirror's objects (commits, trees and the blobs its checkouts hold) before asking
        GitHub: one alternates line, added once. No mirror: GitHub alone, as before."""
        if not self.mirror:
            return
        alternates = self.clone / "objects" / "info" / "alternates"
        line = str(self.mirror / "objects")
        with _suppress():
            have = alternates.read_text().split("\n") if alternates.exists() else []
            if line not in have:
                alternates.parent.mkdir(parents=True, exist_ok=True)
                alternates.write_text("".join(f"{h}\n" for h in have if h) + line + "\n")

    def has_commit(self, sha: str) -> bool:
        return subprocess.run(["git", "-C", str(self.clone), "cat-file", "-e", f"{sha}^{{commit}}"],
                              capture_output=True, env=NO_LAZY).returncode == 0

    def has_gallery(self, sha: str) -> bool:
        """SHA's tree holds the gallery's ranker (GALLERY_RANKER): a branch off main, which has none, has no web look
        to take (every one failed "Module not found scripts/gallery/touched.ts" and counted as a miss)."""
        return subprocess.run(["git", "-C", str(self.clone), "cat-file", "-e", f"{sha}:{GALLERY_RANKER}"],
                              capture_output=True, env=NO_LAZY).returncode == 0

    def is_ancestor(self, sha: str, tip: str) -> bool:
        return subprocess.run(["git", "-C", str(self.clone), "merge-base", "--is-ancestor", sha, tip],
                              capture_output=True, env=NO_LAZY).returncode == 0

    def local_base_tips(self) -> list[str]:
        """BASE_BRANCH's tips held here with no GitHub read: the clone's (warm-up's fetch) and the VM mirror's (a
        mirror of manaflow-ai/cmux, so a commit under its tip landed). The clone reads the mirror's objects."""
        tips = []
        for repo, ref in ((self.clone, f"refs/remotes/origin/{BASE_BRANCH}"), (self.mirror, f"refs/heads/{BASE_BRANCH}")):
            if repo is None:
                continue
            done = subprocess.run(["git", "-C", str(repo), "rev-parse", "-q", "--verify", f"{ref}^{{commit}}"],
                                  capture_output=True, text=True, env=NO_LAZY)
            if done.returncode == 0 and SHA.match(done.stdout.strip()):
                tips.append(done.stdout.strip())
        return list(dict.fromkeys(tips))

    def fetch(self, *shas: str, branches: tuple[str | None, ...] = ()) -> None:
        """SHAS into the clone: what the clone or the mirror holds already is not fetched; the rest by BRANCHES as
        origin/B, then BASE_BRANCH only if a SHA is still missing (a push's head brings its base along: the base is
        its ancestor), then by id only for what is still missing. Each step holds its refs' locks and looks again
        under them, so a prefetch and a look never fetch one head twice. Fetching BASE_BRANCH on every look pulled
        the busy base's new commits into each look's fetch (fetch p50 7.2 s, p95 19.4 s on 11-28 against a 1 s
        ceiling). By branch, never by --filter or a bare id: on a lane VM that publishes through the broker (host-gh)
        git fetch carries plain branch names and tracking refspecs only, and every warm-up died "git fetch
        --filter=blob:none: an option the brokered fetch does not carry" (lane-1/2, 2026-11-26). The blob-less
        clone's own config (remote.origin.partialclonefilter) keeps a plain git's fetch blob-less."""
        missing = [s for s in dict.fromkeys(shas) if not self.has_commit(s)]
        if missing and SHALLOW_FETCH:
            self.fetch_shallow(missing)
            missing = [s for s in missing if not self.has_commit(s)]
        names = [b for b in dict.fromkeys(branches) if b and BRANCH_NAME.match(b) and b != BASE_BRANCH]
        for step in (names, [BASE_BRANCH]):
            if not missing:
                return
            if not step:
                continue
            with self.fetching(*(f"ref:{b}" for b in step)):
                missing = [s for s in missing if not self.has_commit(s)]
                if missing:
                    began = time.monotonic()
                    self.fetch_branches(*step)
                    took = time.monotonic() - began
                    if took > FETCH_SLOW_S:
                        log(f"fetch slow: {took:.1f} s for {' '.join(step)} ({len(missing)} commit(s) missing)")
            missing = [s for s in missing if not self.has_commit(s)]
        if missing:
            with self.fetching(*(f"id:{s}" for s in missing)):
                missing = [s for s in missing if not self.has_commit(s)]
                if missing:
                    began = time.monotonic()
                    git(self.clone, "fetch", "-q", "--no-tags", "--no-write-fetch-head", "origin", *missing,
                        timeout=FETCH_SECONDS)
                    took = time.monotonic() - began
                    if took > FETCH_SLOW_S:
                        log(f"fetch slow: {took:.1f} s by id for {' '.join(m[:12] for m in missing)}")

    def fetch_shallow(self, shas: list[str]) -> None:
        """SHAS by id at depth 1, one fetch: a look reads a head's tree and the diff against its base's tree, never
        their history, so the pack is two commits' trees whatever the distance to what the clone holds. The branch
        fetch sent every commit and tree between the clone's haves and the tip: fetch p95 38.6 s, max 176 s on 11-28/29
        (369 posts), while the same head by id at depth 1 took 0.9 s against a clone 5800 commits behind (32 s by
        branch). The cache passes a blob-less clone's fetch straight to GitHub (cmux-partial-only), so the pack's
        size is the whole cost. A refusal or a miss falls through to the branch fetches, which stay the fallback."""
        with self.fetching(*(f"id:{s}" for s in shas)):
            shas = [s for s in shas if not self.has_commit(s)]
            if not shas:
                return
            began = time.monotonic()
            try:
                git(self.clone, "fetch", "-q", "--no-tags", "--no-write-fetch-head", "--depth=1", "origin", *shas,
                    timeout=SHALLOW_FETCH_SECONDS)
            except LookError as err:
                log(f"shallow fetch {shas[0][:12]}: {err}; falling back to the branch fetch")
                return
            log(f"shallow fetch {len(shas)} id(s): {time.monotonic() - began:.1f} s")

    def fetch_branches(self, *branches: str | None) -> None:
        """BRANCHES' tips into the clone as refs/remotes/origin/B (the caller holds their `ref:` locks, or needs
        none)."""
        names = [b for b in dict.fromkeys(branches) if b and BRANCH_NAME.match(b)]
        if names:
            git(self.clone, "fetch", "-q", "--no-tags", "--no-write-fetch-head", "origin",
                *(f"+refs/heads/{b}:refs/remotes/origin/{b}" for b in names), timeout=FETCH_SECONDS)
            if BASE_BRANCH in names:
                self.prewarm_wake.set()  # feat-cmux-next may have moved: the prewarm thread looks when looks are done

    def remote_tip(self, branch: str) -> str | None:
        done = subprocess.run(["git", "-C", str(self.clone), "rev-parse", "-q", "--verify",
                               f"refs/remotes/origin/{branch}^{{commit}}"], capture_output=True, text=True, env=NO_LAZY)
        return done.stdout.strip() if done.returncode == 0 and SHA.match(done.stdout.strip()) else None

    def prefetch(self, req: dict) -> None:
        """While REQ waits in the queue: its head and base into the clone, and the blobs the diff between them reads
        (a partial clone fetches the missing ones in one batch), so the look's fetch and checkout find them here."""
        head, base = req["head_sha"], req["base_sha"]
        began = time.monotonic()
        try:
            self.ensure_clone()
            self.fetch(head, base, branches=(req.get("branch"),))
            git(self.clone, "diff", "--numstat", "--no-renames", base, head, "--", ".", ":!cmux-next-ios",
                ":!ghostty", ":!ghostty-next", timeout=PREFETCH_SECONDS)
            log(f"prefetch {head[:12]}: {time.monotonic() - began:.1f} s")
        except LookError as err:
            log(f"prefetch {head[:12]}: {err}")

    def start_prefetch(self, req: dict) -> threading.Thread:
        thread = threading.Thread(target=self.prefetch, args=(req,), name=f"prefetch-{req['head_sha'][:8]}",
                                  daemon=True)
        thread.start()
        return thread

    def ensure_tree(self, tree: Path, sparse: tuple[str, ...], sha: str) -> None:
        if not (tree / ".git").exists():
            git(self.clone, "worktree", "prune")
            git(self.clone, "worktree", "add", "--no-checkout", "--detach", str(tree), sha, timeout=300)
            git(tree, "sparse-checkout", "set", "--no-cone", *sparse)
        elif git(tree, "sparse-checkout", "list").split() != list(sparse):
            # A resident tree made under an older list: widen it in place, keeping its .build and node_modules.
            git(tree, "sparse-checkout", "set", "--no-cone", *sparse, timeout=600)
        self.checkout(tree, sha)

    def checkout(self, tree: Path, sha: str) -> None:
        git(tree, "checkout", "-q", "--detach", "--force", sha, timeout=600)

    def on_branch_tip_or_landed(self, head: str, branch: str | None) -> bool:
        """The head is a manaflow-ai/cmux branch's tip, or landed on feat-cmux-next: never a fork's commit (the
        look builds and runs the head's code). A head under a base tip held here asks GitHub nothing; else the
        branch tip the look's fetch wrote (origin/BRANCH: a tip the repo held, so the repo's own commit even if the
        branch moved since), and only when that is not the head one fetch of the branch, then of the base only if the
        branch's tip is not the head. No ls-remote: a lane VM's git has no GitHub credential, only the broker's fetch."""
        if any(self.is_ancestor(head, tip) for tip in self.local_base_tips()):
            return True
        if branch and self.remote_tip(branch) == head:
            return True
        if branch and BRANCH_NAME.match(branch) and branch != BASE_BRANCH:
            with self.fetching(f"ref:{branch}"):
                if self.remote_tip(branch) != head:
                    self.fetch_branches(branch)
            if self.remote_tip(branch) == head:
                return True
        with self.fetching(f"ref:{BASE_BRANCH}"):
            self.fetch_branches(BASE_BRANCH)
        tip = self.remote_tip(BASE_BRANCH)
        return bool(tip) and self.is_ancestor(head, tip)

    def gallery_config_changed(self, old: str, new: str) -> bool:
        out = git(self.clone, "diff", "--name-only", "--no-renames", old, new, "--",
                  *(f":(glob){p}**" if p.endswith("/") else f":(glob){p}" for p in GALLERY_CONFIG))
        return bool(out.strip())

    # The Swift shell.
    @contextlib.contextmanager
    def swift_tree_held(self, wait: float | None = None):
        """The Swift tree and its .build, this process's alone from checkout to shot. swift_lock covers one process's
        threads, but each standby `shoot` is a process of its own on one --state, and one whose asker gave up keeps
        running beside the next. On 2026-12-24 two overlapped: the second's checkout moved the tree under the first's
        build, and both commits got the second's picture. The kernel drops the lock when its holder exits."""
        wait = TREE_WAIT_S if wait is None else wait
        deadline = time.monotonic() + wait
        with open(self.state / "swift-tree.lock", "a") as held:
            while True:
                try:
                    fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        raise LookError(f"another shoot held the Swift tree for {int(wait)} s: no picture") from None
                    time.sleep(0.1)
            yield

    def tree_sha(self) -> str:
        return git(self.swift_tree, "rev-parse", "HEAD")

    def shell_binary(self, product: str = SHELL_PRODUCT) -> Path:
        pkg = self.swift_tree / SHELL_PACKAGE
        out = run(["swift", "build", *SWIFT_BUILD_FLAGS, "--product", product, "--show-bin-path"], cwd=pkg, timeout=120,
                  what="swift build --show-bin-path")
        return Path(out.strip().splitlines()[-1]) / product

    def build_shell(self, cold: bool = False, product: str = SHELL_PRODUCT) -> None:
        """An incremental build of PRODUCT (the leaf shell, or a heavy scene host) on the tree's warm .build."""
        pkg = self.swift_tree / SHELL_PACKAGE
        if not (pkg / "Package.swift").is_file():
            raise LookError(f"{SHELL_PACKAGE} is not at this commit")
        if f'"{product}"' not in (pkg / "Package.swift").read_text():
            raise LookError(f"{SHELL_PACKAGE} has no {product} at this commit")
        if product in GHOSTTY_PRODUCTS:
            self.ensure_ghosttykit()
        for tree in drop_stale_build_trees(pkg):
            log(f"removed {tree}: the native build system's tree, stale since swiftbuild took the package")
        if missing := prune_missing_workspace_artifacts(pkg):
            shown = ", ".join(missing[:6]) + (f", +{len(missing) - 6} more" if len(missing) > 6 else "")
            log(f"pruned {len(missing)} missing SwiftPM binary artifact(s) from workspace-state.json ({shown}): "
                "SwiftPM will re-fetch them while keeping .build/out warm")
        if freed := cap_build_out(pkg):
            log(f"removed {pkg / '.build/out'}: {freed / 1024**3:.1f} GiB, over its {BUILD_OUT_CAP_BYTES // 1024**3} GiB cap")
            cold = True
        bound = COLD_BUILD_SECONDS if cold else BUILD_SECONDS
        log(f"swift build {product}{' (cold)' if cold else ''}: starting, bound {bound} s")
        # The last commit's binary goes first, so the one that is shot was linked by this build or there is none.
        (pkg / ".build" / "debug" / product).unlink(missing_ok=True)
        began = time.monotonic()
        run(["swift", "build", *SWIFT_BUILD_FLAGS, "--product", product], cwd=pkg,
            timeout=bound, what=f"the {product} swift build")
        log(f"swift build {product}: done in {time.monotonic() - began:.1f} s")

    def ensure_ghosttykit(self) -> None:
        """The prebuilt GhosttyKit.xcframework for the tree's ghostty pin (the sparse tree has no submodule): kept
        across looks, fetched again only when the pin moves."""
        tree = self.swift_tree
        pin = git(tree, "rev-parse", "HEAD:ghostty").strip()
        kit = tree / "GhosttyKit.xcframework"
        stamp = kit / GHOSTTY_STAMP
        if (kit / "Info.plist").is_file() and stamp.is_file() and stamp.read_text().strip() == pin:
            return
        shutil.rmtree(kit, ignore_errors=True)
        run(["bash", "scripts/download-prebuilt-ghosttykit.sh"], cwd=tree, timeout=INSTALL_SECONDS,
            env={"GHOSTTY_SHA": pin}, what="the GhosttyKit download")
        stamp.write_text(pin + "\n")

    def shoot_shell(self, scenes: list[str], out: Path) -> dict:
        """SCENES shot into OUT, each by its host (the leaf shell, or HEAVY_SCENES' product, built here first: the
        caller built the leaf shell); {scene: file} for each scene that wrote a PNG."""
        if out.exists():
            shutil.rmtree(out)
        out.mkdir(parents=True)
        shots: dict = {}
        errors = []
        for product in dict.fromkeys(HEAVY_SCENES.get(s, SHELL_PRODUCT) for s in scenes):
            group = [s for s in scenes if HEAVY_SCENES.get(s, SHELL_PRODUCT) == product]
            part = out / f".{product}"
            try:
                if product != SHELL_PRODUCT:
                    self.build_shell(product=product)
                got = self.shoot_product(product, group, part)
            except LookError as err:
                errors.append(str(err))
                continue
            for scene, names in got.items():
                moved = {}
                for appearance, name in self.appearance_shots(names).items():
                    os.replace(part / name, out / name)
                    moved[appearance] = name
                if moved:
                    shots[scene] = moved.get("system") if set(moved) == {"system"} else moved
            shutil.rmtree(part, ignore_errors=True)
        if not shots and errors:
            raise LookError("; ".join(errors))
        return shots

    def shoot_product(self, product: str, scenes: list[str], out: Path) -> dict:
        """PRODUCT's --shoot of SCENES into OUT; {scene: {appearance: file}} for each PNG."""
        out.mkdir(parents=True)
        pkg = self.swift_tree / SHELL_PACKAGE
        binary = self.shell_binary(product)
        if not binary.is_file():
            raise LookError(f"the {product} swift build left no binary: no picture")
        try:
            done = subprocess.run([str(binary), "--shoot", str(out), "--scene", ",".join(scenes),
                                   "--appearance", ",".join(SWIFT_APPEARANCES)], cwd=pkg,
                                  capture_output=True, text=True, timeout=SHOOT_SECONDS)
        except subprocess.TimeoutExpired:
            raise LookError(f"{product}'s shoot ran past {SHOOT_SECONDS} s") from None
        receipt_file = out / "receipt.json"
        if not receipt_file.is_file():
            raise LookError(f"{product}'s shoot exited {done.returncode} with no receipt.json: "
                            f"{tail(done.stderr or done.stdout)}")
        shots = {}
        for shot in json.loads(receipt_file.read_text()).get("shots") or []:
            files = shot.get("files") or []
            appearance = shot.get("appearance") or "system"
            if files and (out / files[0]).is_file():
                shots.setdefault(shot["scene"], {})[appearance] = files[0]
        return shots

    def swift_side(self, sha: str, scenes: list[str], branch: str | None = None) -> dict:
        """SHA's shell shots of SCENES, from the shot cache when this worker already took them, else checkout,
        incremental build and shoot (here, or on the --swift-peer Mac). {scene: path}."""
        cache = self.state / "shots" / "swift" / sha
        have = {s: {appearance: cache / name for appearance, name in names.items()}
                for s, names in self._swift_cached(cache).items() if s in scenes}
        want = [s for s in scenes if not self.appearances_complete(have.get(s, {}))]
        if want:
            fresh = cache.with_name(f".{sha}.{os.getpid()}.{threading.get_ident()}")
            if self.swift_peer and not self.swift_on:
                merged = self.keep_swift(cache, fresh, self.peer_shoot(sha, want, fresh, branch))
            else:
                with self.swift_tree_held():
                    self.ensure_tree(self.swift_tree, SWIFT_SPARSE, sha)
                    if any(s in SHELL_SCENES for s in want):
                        self.build_shell()
                    shots = self.shoot_shell(want, fresh)
                    built = self.tree_sha()
                    if built != sha:
                        shutil.rmtree(fresh, ignore_errors=True)
                        raise LookError(f"the Swift tree was on {built[:12]} after the shoot of {sha[:12]}: no picture")
                    merged = self.keep_swift(cache, fresh, shots)
            have = {s: {appearance: cache / name for appearance, name in names.items()}
                    for s, names in merged.items() if s in scenes}
        return have

    def keep_swift(self, cache: Path, fresh: Path, shots: dict) -> dict:
        """SHOTS, shot into FRESH from CACHE's commit, moved into CACHE: its index. BUILT_SHA is written last, so an
        index from before it is never vouched for."""
        merged = self._merge_appearance_shots(self._swift_cached(cache), shots)
        cache.mkdir(parents=True, exist_ok=True)
        for names in shots.values():
            for name in self.appearance_shots(names).values():
                os.replace(fresh / name, cache / name)
        (cache / "index.json").write_text(json.dumps(merged))
        (cache / BUILT_SHA).write_text(cache.name + "\n")
        shutil.rmtree(fresh, ignore_errors=True)
        return merged

    def peer_shoot(self, sha: str, scenes: list[str], out: Path, branch: str | None = None) -> dict:
        """The --swift-peer Mac's shell shots of SCENES at SHA, written into OUT; {scene: file} as shoot_shell. An
        answer that does not say its pictures were built from SHA is refused."""
        if out.exists():
            shutil.rmtree(out)
        out.mkdir(parents=True)
        doc = self.peer_doc(sha, scenes, branch)
        if doc.get("shots") and doc.get("built_sha") != sha:
            raise LookError(f"the Swift peer's pictures are of {str(doc.get('built_sha') or 'an unnamed commit')[:40]}, "
                            f"not {sha[:12]}: none kept")
        return self._peer_shots(doc, scenes, out)

    def peer_doc(self, sha: str, scenes: list[str], branch: str | None) -> dict:
        if self.swift_peer == PULL:
            job = {"sha": sha, "scenes": scenes, "branch": branch}
            if self.swift_reach and not self.pulls.fresh():
                return self.reach_shoot(job)
            return self.pulls.ask(job)
        body = json.dumps({"sha": sha, "scenes": scenes, "branch": branch}).encode()
        request = urllib.request.Request(self.swift_peer.rstrip("/") + "/shoot", data=body,
                                         headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=PEER_SECONDS) as answer:
                return json.loads(answer.read())
        except urllib.error.HTTPError as err:
            raise LookError(f"the Swift peer {self.swift_peer} answered {err.code}: "
                            f"{tail(err.read().decode(errors='replace'))}") from None
        except (OSError, ValueError) as err:
            raise LookError(f"the Swift peer {self.swift_peer} did not answer: {err}") from None

    def reach_shoot(self, job: dict) -> dict:
        """--swift-reach: run the standby command with the ask as base64 JSON; its last JSON line is the answer."""
        encoded = base64.b64encode(json.dumps(job).encode()).decode()
        argv = [a.replace("{job}", encoded) for a in shlex.split(self.swift_reach)]
        started = time.monotonic()
        try:
            done = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                  timeout=REACH_SECONDS)
        except subprocess.TimeoutExpired:
            raise LookError(f"the standby Swift Mac did not answer in {REACH_SECONDS} s") from None
        except OSError as err:
            raise LookError(f"the standby Swift reach did not run: {err}") from None
        log(f"swift-reach: {job['sha'][:12]} {job['scenes']} exit {done.returncode} in "
            f"{time.monotonic() - started:.1f} s")
        for line in reversed(done.stdout.splitlines()):
            if line.startswith("{"):
                try:
                    doc = json.loads(line)
                except ValueError:
                    continue
                if isinstance(doc, dict):
                    return doc
        raise LookError(f"the standby Swift Mac answered no JSON (exit {done.returncode}): "
                        f"{tail(done.stderr or done.stdout)}")

    @staticmethod
    def _peer_shots(doc: dict, scenes: list[str], out: Path) -> dict:
        shots = {}
        for scene, data in (doc.get("shots") or {}).items():
            if scene not in scenes:
                continue
            if isinstance(data, str):
                data = {"system": data}
            if not isinstance(data, dict):
                continue
            for appearance, encoded in data.items():
                if not isinstance(encoded, str):
                    continue
                name = f"{scene}-{appearance}.png"
                (out / name).write_bytes(base64.b64decode(encoded))
                shots.setdefault(scene, {})[appearance] = name
        if not shots and doc.get("error"):
            raise LookError(f"the Swift peer: {doc['error']}")
        return shots

    def peer_answer(self, ask) -> dict:
        """What this display Mac answers a web worker's POST /shoot: SHA's shell shots of SCENES, base64."""
        if not isinstance(ask, dict) or not SHA.match(str(ask.get("sha") or "")):
            raise LookError("sha must be 40 hex")
        scenes = ask.get("scenes")
        if not isinstance(scenes, list) or not scenes or not set(scenes) <= set(ALL_SWIFT_SCENES):
            raise LookError(f"scenes must be some of {', '.join(ALL_SWIFT_SCENES)}")
        branch = ask.get("branch")
        if branch is not None and not BRANCH.match(str(branch)):
            raise LookError("branch is not a plain branch name")
        if not self.swift_on:
            raise LookError(f"this worker ({self.host}) shoots web scenes only")
        self.ensure_clone()
        self.fetch(ask["sha"], branches=(branch,))
        with self.swift_lock:
            shots = self.swift_side(ask["sha"], scenes)
        # swift_side keeps only shots whose build was checked against the ask, and says so in BUILT_SHA.
        built = self._built_sha(self.shot_dir("swift", ask["sha"]))
        return {"sha": ask["sha"], "built_sha": built, "shots": {s: {appearance: base64.b64encode(Path(f).read_bytes()).decode()
                                                   for appearance, f in self.appearance_shots(names).items()}
                                               for s, names in shots.items()}}

    def shot_dir(self, kind: str, sha: str) -> Path:
        """SHA's shot cache for KIND (swift, web): web shots live under WEB_SHOTS, so a change to how they are taken
        starts a new cache instead of pairing an old before with a new after."""
        return self.state / "shots" / (WEB_SHOTS if kind == "web" else kind) / sha

    def drop_old_web_shots(self) -> None:
        """The web shot folders an older shooter wrote (OLD_WEB_SHOTS): never read again, so gone."""
        for name in OLD_WEB_SHOTS:
            shutil.rmtree(self.state / "shots" / name, ignore_errors=True)

    @staticmethod
    def _cached(cache: Path) -> dict:
        try:
            index = json.loads((cache / "index.json").read_text())
        except (OSError, ValueError):
            return {}
        return {s: f for s, f in index.items() if (cache / f).is_file()}

    @classmethod
    def _web_cached(cls, cache: Path) -> dict:
        """Read the web cache as ``{scene: {appearance: filename}}``.

        A pre-appearance cache entry is treated as ``system`` so it remains readable, while a web side is
        complete only when it has both explicit appearances. This lets old entries age out naturally without
        pairing a dark-only before with a new light/dark after.
        """
        try:
            index = json.loads((cache / "index.json").read_text())
        except (OSError, ValueError):
            return {}
        cached = {}
        for scene, names in index.items():
            valid = {appearance: name for appearance, name in cls.appearance_shots(names).items()
                     if isinstance(name, (str, Path)) and (cache / name).is_file()}
            if valid:
                cached[scene] = valid
        return cached

    @classmethod
    def _web_cached_paths(cls, cache: Path) -> dict:
        return {scene: {appearance: cache / name for appearance, name in names.items()}
                for scene, names in cls._web_cached(cache).items()}

    @staticmethod
    def appearance_shots(shots) -> dict:
        """Normalize an old single PNG or a light/dark map to {appearance: filename/path}."""
        if isinstance(shots, dict):
            return {str(appearance): value for appearance, value in shots.items()
                    if isinstance(value, (str, Path))}
        if isinstance(shots, (str, Path)):
            return {"system": shots}
        return {}

    @staticmethod
    def _built_sha(cache: Path) -> str | None:
        try:
            return (cache / BUILT_SHA).read_text().strip()
        except OSError:
            return None

    @classmethod
    def _swift_cached(cls, cache: Path) -> dict:
        if cls._built_sha(cache) != cache.name:
            return {}  # shot before builds were tied to their commit: it may show another one's
        try:
            index = json.loads((cache / "index.json").read_text())
        except (OSError, ValueError):
            return {}
        cached = {}
        for scene, names in index.items():
            valid = {appearance: name for appearance, name in cls.appearance_shots(names).items()
                     if isinstance(name, str) and (cache / name).is_file()}
            if valid:
                cached[scene] = valid
        return cached

    @staticmethod
    def _merge_appearance_shots(*maps) -> dict:
        merged = {}
        for shots in maps:
            for scene, names in shots.items():
                merged.setdefault(scene, {}).update(Worker.appearance_shots(names))
        return merged

    @staticmethod
    def appearances_complete(shots: dict) -> bool:
        return "system" in shots or all(appearance in shots for appearance in SWIFT_APPEARANCES)

    @staticmethod
    def web_appearances_complete(shots: dict) -> bool:
        return all(appearance in shots for appearance in WEB_APPEARANCES)

    # The web gallery.
    def bun(self) -> str:
        found = shutil.which("bun") or next((p for p in ("/Users/Shared/cmux-build-fleet/tools/bin/bun",
                                                         str(Path.home() / ".bun/bin/bun")) if Path(p).exists()), None)
        if not found:
            raise LookError("no bun on this worker")
        return found

    @property
    def web_tree(self) -> Path:
        return self.web.tree

    def gallery_key(self, sha: str) -> str | None:
        """SHA's gallery config (GALLERY_CONFIG's blob ids, read from the tree: no blob fetched), or None when the
        clone cannot read it. Two commits with one key run on one vite without a restart."""
        with self.galleries_lock:
            if sha in self.gallery_keys:
                return self.gallery_keys[sha]
        try:
            rows = git(self.clone, "ls-tree", "-r", sha, "--", "webviews/", "bun.lock").splitlines()
        except LookError:
            return None
        picked = []
        for row in rows:
            path = row.split("\t", 1)[-1]
            if any(path.startswith(p) if p.endswith("/") else fnmatch.fnmatchcase(path, p) for p in GALLERY_CONFIG):
                picked.append(row)
        key = hashlib.sha256("\n".join(sorted(picked)).encode()).hexdigest()[:16]
        with self.galleries_lock:
            self.gallery_keys[sha] = key
        return key

    def gallery_for(self, sha: str, avoid: tuple = ()) -> "Gallery":
        """The gallery to shoot SHA on: one already on SHA's config (its vite warm), else one not yet checked out,
        else a new one up to GALLERIES, else the least recently used (its checkout restarts it). Never one in AVOID
        while another is free: the look's other side holds it."""
        key = self.gallery_key(sha)
        with self.galleries_lock:
            free = [g for g in self.galleries if g not in avoid]
            pick = next((g for g in free if key is not None and g.key == key), None)
            pick = pick or next((g for g in free if g.key is None), None)
            if pick is None and len(self.galleries) < GALLERIES:
                n = len(self.galleries) + 1
                pick = Gallery(self, self.state / f"web-{n}", GALLERY_PORT + n - 1, f"web-{n}")
                self.galleries.append(pick)
            pick = pick or min(free or self.galleries, key=lambda g: g.used)
            pick.used = time.monotonic()
            return pick

    def stop_gallery(self) -> None:
        for g in list(self.galleries):
            g.stop()

    def stop_shooter(self) -> None:
        for g in list(self.galleries):
            g.stop_shooter()

    # The content cache: a web shot by what it is made of, not by commit.
    def tree_blobs(self, sha: str) -> dict:
        """{path: blob id} of SHA's whole tree (one ls-tree, no blob fetched), the last few kept."""
        with self.blobs_lock:
            if sha in self.blobs:
                self.blobs.move_to_end(sha)
                return self.blobs[sha]
        rows = {}
        for row in git(self.clone, "ls-tree", "-r", "--full-tree", sha).splitlines():
            meta, _, path = row.partition("\t")
            parts = meta.split()
            if len(parts) == 3:
                rows[path] = parts[2]
        with self.blobs_lock:
            self.blobs[sha] = rows
            while len(self.blobs) > 6:
                self.blobs.popitem(last=False)
        return rows

    def content_keys(self, sha: str, inputs: dict, everything: list[str]) -> dict:
        """{entry: key} for INPUTS ({entry: repo paths at SHA}, touched.ts --inputs): sha256 of the entry, SHA's
        gallery config key, the blobs of every file an EVERYTHING pattern names and the blobs of the entry's inputs.
        Two commits with one key draw the entry alike. An entry with no inputs (None: git could not say) or a file
        SHA does not hold gets no key: it is shot."""
        if not inputs or not everything:
            return {}
        try:
            blobs = self.tree_blobs(sha)
            patterns = [re.compile(p) for p in everything]
        except (LookError, re.error):
            return {}
        config = self.gallery_key(sha)
        if config is None:
            return {}
        broad = hashlib.sha256("\n".join(f"{p} {b}" for p, b in sorted(blobs.items())
                                         if any(r.search(p) for r in patterns)).encode()).hexdigest()
        keys = {}
        for entry, paths in inputs.items():
            if not isinstance(paths, list) or not paths or any(p not in blobs for p in paths):
                continue
            body = "\n".join([CONTENT_SCHEMA, entry, config, broad, *(f"{p} {blobs[p]}" for p in sorted(paths))])
            keys[entry] = hashlib.sha256(body.encode()).hexdigest()[:32]
        return keys

    def content_file(self, key: str, appearance: str = "system") -> Path:
        suffix = "" if appearance == "system" else f"-{appearance}"
        return self.content / key[:2] / f"{key}{suffix}.png"

    def content_store(self, keys: dict, shots: dict) -> None:
        """Each appearance of SHOTS under its content key (a hard link; an absent card never)."""
        for entry, names in shots.items():
            key = keys.get(entry)
            if not key:
                continue
            for appearance, png in self.appearance_shots(names).items():
                png = Path(png)
                if png.name.startswith(ABSENT_PREFIX) or not png.is_file():
                    continue
                dest = self.content_file(key, appearance)
                if dest.is_file():
                    continue
                dest.parent.mkdir(parents=True, exist_ok=True)
                tmp = dest.with_name(f".{dest.name}.{os.getpid()}.{threading.get_ident()}")
                try:
                    try:
                        os.link(png, tmp)
                    except OSError:
                        shutil.copyfile(png, tmp)
                    os.replace(tmp, dest)
                except OSError:
                    with _suppress():
                        tmp.unlink()

    def content_hits(self, sha: str, entries: list[str], keys: dict) -> dict:
        """ENTRIES the content cache holds under KEYS, put into SHA's shot cache."""
        cache = self.shot_dir("web", sha)
        found = {}
        for entry in entries:
            key = keys.get(entry)
            if not key:
                continue
            names = {}
            old = self.content_file(key)
            if old.is_file():
                names["system"] = old
            for appearance in WEB_APPEARANCES:
                path = self.content_file(key, appearance)
                if path.is_file():
                    names[appearance] = path
            if names:
                found[entry] = names
        if not found:
            return {}
        cache.mkdir(parents=True, exist_ok=True)
        merged = self._web_cached(cache)
        have = {}
        for entry, names in found.items():
            merged_names = merged.setdefault(entry, {})
            for appearance, src in names.items():
                dest = cache / (f"{entry}.png" if appearance == "system" else f"{entry}.{appearance}.png")
                tmp = dest.with_name(f".{dest.name}.{os.getpid()}.{threading.get_ident()}")
                try:
                    try:
                        os.link(src, tmp)
                    except OSError:
                        shutil.copyfile(src, tmp)
                    os.replace(tmp, dest)
                except OSError:
                    with _suppress():
                        tmp.unlink()
                    continue
                os.utime(src)  # recently used: pruned last
                merged_names[appearance] = dest.name
            if merged_names:
                have[entry] = {appearance: cache / name for appearance, name in merged_names.items()}
        index = cache / "index.json"
        tmp = index.with_name(f".index.{os.getpid()}.{threading.get_ident()}")
        tmp.write_text(json.dumps(merged))
        os.replace(tmp, index)
        return have

    def cached_side(self, sha: str, entries: list[str], keys: dict | None = None) -> dict:
        """SHA's shots of ENTRIES this worker holds without shooting: its shot cache, then the content cache."""
        cache = self.shot_dir("web", sha)
        have = {s: names for s, names in self._web_cached_paths(cache).items() if s in entries}
        missing = [e for e in entries if e not in have]
        if missing and keys:
            have.update(self.content_hits(sha, missing, keys))
        return have

    def web_side(self, sha: str, entries: list[str], gallery: "Gallery | None" = None,
                 keys: dict | None = None) -> dict:
        """SHA's shots of ENTRIES: what the shot cache or the content cache (KEYS, Worker.content_keys) holds, the rest
        shot on GALLERY (else gallery_for) and stored in both."""
        cache = self.shot_dir("web", sha)
        have = self.cached_side(sha, entries, keys)
        want = [e for e in entries if not self.web_appearances_complete(have.get(e, {}))]
        if want:
            g = gallery or self.gallery_for(sha)
            with g.lock:
                g.checkout(sha)
                if g.install():
                    g.stop()
                    g.stop_shooter()
                g.start()
                # vite's watcher sees the checkout; a page loaded after it settles takes the new modules.
                time.sleep(0.4)
                fresh = cache.with_name(f".{sha}.{os.getpid()}.{threading.get_ident()}")
                held = g.entry_ids()
                absent = {e: sha for e in want if e not in held}
                shots = g.shoot(want, fresh, absent)
            shot_maps = {entry: self.appearance_shots(names) for entry, names in shots.items()}
            merged = self._merge_appearance_shots(self._web_cached(cache), shot_maps)
            cache.mkdir(parents=True, exist_ok=True)
            stored = {}
            for entry, names in shot_maps.items():
                for appearance, rel in names.items():
                    dest = cache / Path(rel).name
                    os.replace(fresh / rel, dest)
                    merged.setdefault(entry, {})[appearance] = dest.name
                    stored.setdefault(entry, {})[appearance] = dest
            (cache / "index.json").write_text(json.dumps(merged))
            shutil.rmtree(fresh, ignore_errors=True)
            if keys:
                self.content_store(keys, stored)
            have = {s: names for s, names in self._web_cached_paths(cache).items() if s in entries}
        if have and all(set(names) == {"system"} for names in have.values()):
            return {entry: names["system"] for entry, names in have.items()}
        return have

    def idle_twin(self, g: "Gallery") -> "Gallery | None":
        """Another gallery on G's config whose vite is up and that no look holds: the base side shoots there while
        the head shoots on G. None when there is none (it would be a cold vite start or a restart, slower than
        waiting for G)."""
        with self.galleries_lock:
            for other in self.galleries:
                if (other is not g and other.key is not None and other.key == g.key and not other.lock.locked()
                        and other.proc is not None and other.proc.poll() is None):
                    other.used = time.monotonic()
                    return other
        return None

    def web_sides(self, head: str, base: str, entries: list[str], g_head: "Gallery", stages: Stages,
                  keys: dict | None = None, base_keys: dict | None = None) -> tuple:
        """Both sides' shots, at once whenever a second warm vite can take the base: sides on two configs each on
        its own vite (a vite.config.ts push restarted one vite twice: 105 s), sides on one config on G_HEAD and an
        idle twin on that config (one after the other put web_before on every look's path: p50 5.8 s, p95 19.7 s
        on gcp-agent-lane-1, 11-28). No idle twin: one after the other on G_HEAD. A base whose every entry is in the
        shot or content cache (BASE_KEYS) is not shot at all: only the head is."""
        with stages("web_before_cache"):
            held = {entry: names for entry, names in self.cached_side(base, entries, base_keys).items()
                    if self.web_appearances_complete(names)}
        stages.counts["before_hits"] = len(held)
        stages.counts["before_misses"] = len(entries) - len(held)
        if len(held) == len(entries):
            with stages("web_after"):
                after = self.web_side(head, entries, g_head, keys)
            return held, after
        if self.gallery_key(base) in (None, g_head.key):
            g_base = self.idle_twin(g_head) or g_head
        else:
            g_base = self.gallery_for(base, avoid=(g_head,))
        if g_base is g_head:
            with stages("web_after"):
                after = self.web_side(head, entries, g_head, keys)
            with stages("web_before"):
                before = self.web_side(base, entries, g_base, base_keys)
            return before, after
        got: dict = {}

        def side(name: str, sha: str, g: "Gallery", side_keys: dict | None) -> None:
            try:
                with stages(name):
                    got[name] = self.web_side(sha, entries, g, side_keys)
            except LookError as err:
                got[name] = err

        other = threading.Thread(target=side, args=("web_before", base, g_base, base_keys),
                                 name=f"before-{base[:8]}", daemon=True)
        other.start()
        side("web_after", head, g_head, keys)
        other.join()
        for name in ("web_after", "web_before"):
            if isinstance(got.get(name), LookError):
                raise got[name]
        return got["web_before"], got["web_after"]

    # The prewarm: feat-cmux-next's new tip shoots the entries looks shot most, off the push path, so a later look
    # whose base draws them alike (any commit with the same inputs) skips its web_before.
    def hot_entries(self) -> list[str]:
        """The PREWARM_ENTRIES gallery entries the receipts' looks (KEEP_H) shot most, most first."""
        try:
            rows = json.loads(self.receipts_path.read_text()).get("receipts") or []
        except (OSError, ValueError):
            return []
        counts: collections.Counter = collections.Counter()
        for row in rows:
            if isinstance(row, dict):
                counts.update(e for e in row.get("web_entries") or [] if isinstance(e, str))
        return [e for e, _ in counts.most_common(PREWARM_ENTRIES)]

    def idle(self) -> bool:
        with self.looks_lock:
            return self.looks_running == 0

    def start_prewarm(self) -> threading.Thread:
        if self.prewarm_thread is None or not self.prewarm_thread.is_alive():
            self.prewarm_thread = threading.Thread(target=self._prewarm_loop, name="prewarm", daemon=True)
            self.prewarm_thread.start()
        return self.prewarm_thread

    def _prewarm_loop(self) -> None:
        while True:
            self.prewarm_wake.wait()
            self.prewarm_wake.clear()
            try:
                self.prewarm()
            except Exception as err:  # the thread outlives one bad prewarm
                log(f"prewarm: {err!r}")

    def prewarm(self) -> dict | None:
        """The hot entries at feat-cmux-next's tip into the content cache, when no look runs, on a gallery on the
        tip's config that no look holds (never a vite restart or an install); one entry at a time, stopping when a
        look starts. None when it did nothing."""
        if not self.idle():
            return None
        try:
            tip = git(self.clone, "rev-parse", "--verify", "-q", f"refs/remotes/origin/{BASE_BRANCH}").strip()
        except LookError:
            return None
        if not tip or tip == self.prewarmed:
            return None
        hot = self.hot_entries()
        if not hot:
            self.prewarmed = tip
            return None
        key = self.gallery_key(tip)
        with self.galleries_lock:
            free = [g for g in self.galleries if g.key is not None and g.key == key and g.proc is not None
                    and g.proc.poll() is None and not g.lock.locked()]
        g = min(free, key=lambda x: x.used) if free else None
        if g is None or not g.lock.acquire(blocking=False):
            return None
        began = time.monotonic()
        try:
            if not self.idle():
                return None
            g.checkout(tip)
            if g.key != key or g.proc is None or g.proc.poll() is not None:
                return None  # the checkout restarted it: the next look starts it
            touched = g.scene_plan(entries=hot)
        finally:
            g.lock.release()
        keys = self.content_keys(tip, touched["inputs"], touched["everything"])
        shot = held = 0
        for entry in touched["entries"]:
            if not keys.get(entry):
                continue
            if self.content_file(keys[entry]).is_file():
                held += 1
                continue
            if not self.idle():
                log(f"prewarm {tip[:12]}: a look started; {shot} shot, {held} held")
                return {"tip": tip, "shot": shot, "held": held, "stopped": True}
            self.web_side(tip, [entry], g, keys)
            shot += 1
        self.prewarmed = tip
        log(f"prewarm {tip[:12]}: {shot} shot, {held} held of {len(hot)} hot in {time.monotonic() - began:.1f} s")
        return {"tip": tip, "shot": shot, "held": held}

    # Warm-up: the clone, both trees at the base tip, the shell's .build, node_modules, the gallery and the shooter's
    # chromium, with one entry shot at the tip (vite has compiled the gallery; the shot is the next push's before).
    def warm(self, web: bool = True, swift: bool = True) -> dict:
        stages = Stages()
        with stages("clone"):
            self.ensure_clone()
            ref = f"refs/remotes/origin/{BASE_BRANCH}"
            with self.fetching(f"ref:{BASE_BRANCH}"):
                self.fetch_branches(BASE_BRANCH)
            tip = git(self.clone, "rev-parse", ref)
        errors = []
        prune_transforms(self.state / "vite-transforms")
        prune_transforms(self.content, CONTENT_CACHE_MB)  # the content cache by the same rule (hits touch their file)
        if swift:
            try:
                with stages("swift"), self.swift_tree_held():
                    self.ensure_tree(self.swift_tree, SWIFT_SPARSE, tip)
                    self.build_shell(cold=True)
            except LookError as err:
                errors.append(f"swift: {err}")
            # The heavy scene hosts warm too (the app library's cold build is minutes), so a push to their module
            # finds an incremental build; one that fails here leaves the leaf shell warm. A build that runs past its
            # bound skips the hosts after it (2026-12-10): each shares the app library's cold build, so the next one
            # would run as long, and a gallery push step sat 37 min in these builds, silent, until the fleet's
            # run-time limit killed it.
            slow = None
            for product in dict.fromkeys(HEAVY_SCENES.values()):
                if slow:
                    errors.append(f"swift {product}: skipped: {slow}")
                    continue
                try:
                    with stages(f"swift_{product}"), self.swift_tree_held():
                        self.ensure_tree(self.swift_tree, SWIFT_SPARSE, tip)  # a shoot may have moved it in between
                        self.build_shell(cold=True, product=product)
                except LookError as err:
                    errors.append(f"swift {product}: {err}")
                    if " ran past " in str(err):
                        slow = f"the {product} build ran past its bound"
        if web:
            try:
                g = self.web
                with stages("web"), g.lock:
                    g.checkout(tip)
                    g.install()
                    g.start()
                with stages("web_preshoot"):
                    # A change to the gallery itself touches every entry: the first one ranked is a real entry. Plus
                    # one entry of each big family (PRESHOOT_FAMILIES): vite and the transform cache hold its modules
                    # (agent-pane's App.tsx is ~33 s of React Compiler cold), so a push's first agent-pane look is warm.
                    entries = g.representative_entries()
                    if entries:
                        self.web_side(tip, entries, g)
                with stages("web_spare"):
                    # The spare galleries' trees and node_modules at the tip: a push that changes the gallery config
                    # checks one out and starts its vite (deps cache seeded), with no worktree add or cold install.
                    while len(self.galleries) < GALLERIES:
                        spare = self.gallery_for(tip, avoid=tuple(self.galleries))
                        with spare.lock:
                            spare.checkout(tip)
                            spare.install()
                            spare.seed_deps()
            except LookError as err:
                errors.append(f"web: {err}")
        return {"tip": tip, "stages": stages.seconds, "errors": errors}

    # Warm befores: each BASE_BRANCH tip's Swift scenes, shot when the tip moves (BASE_TIPS_KEPT).
    def warm_tips(self) -> list[str]:
        try:
            tips = json.loads(self.warm_tips_path.read_text())
        except (OSError, ValueError):
            return []
        return [t for t in tips if isinstance(t, str) and SHA.match(t)] if isinstance(tips, list) else []

    def note_warm_tip(self, tip: str) -> list[str]:
        """TIP first in the warmed tips; the shots of tips past BASE_TIPS_KEPT go (both kinds). The kept tips."""
        with self.warm_tips_lock:
            tips = [tip] + [t for t in self.warm_tips() if t != tip]
            kept, gone = tips[:BASE_TIPS_KEPT], tips[BASE_TIPS_KEPT:]
            for old in gone:
                for kind in ("swift", "web"):
                    shutil.rmtree(self.shot_dir(kind, old), ignore_errors=True)
            tmp = self.warm_tips_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(kept))
            os.replace(tmp, self.warm_tips_path)
        return kept

    def is_cached(self, kind: str, sha: str, scenes) -> bool:
        """Every one of SCENES' KIND shots at SHA is in the shot cache (a look's side that shoots nothing)."""
        scenes = list(scenes)
        if not scenes:
            return False
        if kind == "swift":
            cached = self._swift_cached(self.shot_dir(kind, sha))
            return all(scene in cached and self.appearances_complete(cached[scene]) for scene in scenes)
        cached = self._web_cached(self.shot_dir(kind, sha))
        return all(scene in cached and self.web_appearances_complete(cached[scene]) for scene in scenes)

    def swift_scenes_here(self) -> tuple[str, ...]:
        return ALL_SWIFT_SCENES if (self.swift_on or self.swift_peer) else ()

    def warm_base(self, tip: str, busy) -> dict:
        """TIP's Swift scenes into the shot cache, one scene per swift_lock hold; BUSY() true (a push waits or looks)
        stops it between scenes, unfinished, for the next poll. A finished tip joins the warmed tips."""
        began, shot, errors = time.monotonic(), [], []
        failed_products: dict[str, str] = {}
        for scene in self.swift_scenes_here():
            if busy():
                return {"tip": tip, "shot": shot, "stopped": True, "s": round(time.monotonic() - began, 3)}
            if self.is_cached("swift", tip, [scene]):
                continue
            product = HEAVY_SCENES.get(scene, SHELL_PRODUCT)
            if product in failed_products:
                errors.append(f"{scene}: skipped ({product} build failed)")
                continue
            try:
                with self.swift_lock:
                    self.swift_side(tip, [scene], BASE_BRANCH)
                shot.append(scene)
            except LookError as err:  # this scene's push shoots its before itself, as before the warm
                msg = str(err)
                errors.append(f"{scene}: {msg}")
                if (f"the {product} swift build" in msg or "swift build exited" in msg
                        or "There is no XCFramework found" in msg):
                    failed_products[product] = msg
        self.note_warm_tip(tip)
        return {"tip": tip, "shot": shot, "errors": errors, "s": round(time.monotonic() - began, 3)}

    def warm_bases(self, jobs: "queue.Queue", stop: threading.Event | None = None) -> None:
        """serve --follow's warm thread: each WARM_BASE_POLL_S, BASE_BRANCH's tip; a tip not warmed yet is."""
        while not (stop and stop.is_set()):
            try:
                with self.fetching(f"ref:{BASE_BRANCH}"):
                    self.fetch_branches(BASE_BRANCH)
                tip = git(self.clone, "rev-parse", f"refs/remotes/origin/{BASE_BRANCH}")
                if tip not in self.warm_tips()[:1]:
                    done = self.warm_base(tip, lambda: jobs.unfinished_tasks > 0)
                    if done["shot"] or done.get("errors") or done.get("stopped"):
                        log(f"warm base: {json.dumps(done)}")
            except (LookError, OSError, subprocess.SubprocessError) as err:
                log(f"warm base: {err}")
            (stop.wait if stop else time.sleep)(WARM_BASE_POLL_S)

    # One look.
    def new_receipt(self, req: dict) -> dict:
        receipt = {k: req.get(k) for k in ("repo", "head_sha", "base_sha", "branch", "pushed_at", "ui_files",
                                           "recipient", "recipient_host")}
        receipt.update(posted_at=None, scenes=[], worker=self.host, started_at=utc_now())
        if req.get("synthetic"):
            receipt["synthetic"] = True
        return receipt

    def refuse(self, req: dict, why: str, received: float | None = None) -> dict:
        """REQ's receipt with WHY and no look: nothing fetched, nothing shot."""
        receipt = self.new_receipt(req)
        receipt["error"] = error_excerpt(why)
        receipt["stages"] = {"queue": round(time.monotonic() - received, 3) if received is not None else 0.0}
        self.write_receipt(receipt)
        log(f"{req.get('head_sha', '')[:12]}: {receipt['error']}")
        return receipt

    def note_queued(self, req: dict, received: float) -> None:
        if req.get("branch"):
            with self.newest_lock:
                if received >= self.newest.get(req["branch"], (float("-inf"), ""))[0]:
                    self.newest[req["branch"]] = (received, req["head_sha"])

    def superseded_by(self, req: dict, received: float, now: float | None = None) -> str | None:
        """The newer head of REQ's branch that replaces it, once REQ waited past SUPERSEDE_AGE_S; else None (a look
        that can start in time runs, even when its branch moved on)."""
        now = time.monotonic() if now is None else now
        if not req.get("branch") or now - received <= SUPERSEDE_AGE_S:
            return None
        with self.newest_lock:
            at, head = self.newest.get(req["branch"], (float("-inf"), ""))  # monotonic() starts near 0 at boot
        return head if at > received and head != req["head_sha"] else None

    def look(self, req: dict, received: float | None = None) -> dict:
        received = received if received is not None else time.monotonic()
        stages = Stages()
        stages.seconds["queue"] = round(time.monotonic() - received, 3)
        receipt = self.new_receipt(req)
        self.write_receipt(receipt)
        with self.looks_lock:
            self.looks_running += 1
        try:
            self._look(req, receipt, stages)
        except LookError as err:
            receipt["error"] = error_excerpt(str(err))
            log(f"{req.get('head_sha', '')[:12]}: {receipt['error']}")
            if isinstance(err, NoShotError) and PUSHER_ERROR in receipt["error"]:
                self.post_error(req, receipt)
        finally:
            with self.looks_lock:
                self.looks_running -= 1
            self.prewarm_wake.set()
        receipt["stages"] = stages.seconds
        if stages.counts:
            receipt["web_cache"] = stages.counts
        before_s = sum(stages.seconds.get(k, 0) for k in ("swift_before", "web_before"))
        if receipt.get("before_cached"):
            receipt["before_s"] = round(before_s, 3)
        pushed, posted = parse_ts(receipt.get("pushed_at")), parse_ts(receipt.get("posted_at"))
        if pushed and posted:
            receipt["push_to_post_s"] = round((posted - pushed).total_seconds(), 3)
        self.post_section(req, receipt)
        self.write_receipt(receipt)
        return receipt

    def _look(self, req: dict, receipt: dict, stages: Stages) -> None:
        head, base = req["head_sha"], req["base_sha"]
        with stages("plan"):
            planned = plan(req["ui_files"])
        receipt["plan"] = planned
        why = skip_reason(planned)
        if why:
            raise LookError(why)
        with stages("fetch"):
            self.ensure_clone()
            self.fetch(head, base, branches=(req.get("branch"),))
            if not self.on_branch_tip_or_landed(head, req.get("branch")):
                raise LookError(f"{head[:12]} is neither {req.get('branch')}'s tip on {CMUX_REPO} nor on "
                                f"{BASE_BRANCH}: no look at a commit that is not the repo's own")
            if planned["web"] and not self.has_gallery(head):
                planned = {**planned, "web": False, "no_gallery": True}
                receipt["plan"] = planned
                if not planned["swift"]:
                    raise LookError(f"no scene shows these files: {head[:12]} has no {GALLERY_RANKER} "
                                    f"(a branch off main, not {BASE_BRANCH})")
        pairs: list[tuple] = []  # (kind, scene, before, after), or with an appearance before those paths
        errors = []
        if planned["needs_build"]:
            pass  # The web side still shows; the shell is not built over Swift it does not hold (said below).
        elif planned["swift"] and not self.swift_on and not self.swift_peer:
            errors.append(f"swift: {', '.join(planned['swift'])} not shot: this worker ({self.host}) shoots web "
                          "scenes only")
        swift_run = None
        if not planned["needs_build"] and planned["swift"] and (self.swift_on or self.swift_peer):
            receipt.setdefault("before_cached", {})["swift"] = self.is_cached("swift", base, planned["swift"])
            swift_run = SwiftRun(self, req, planned["swift"], stages)
        if planned["web"]:
            try:
                began = time.monotonic()
                g = self.gallery_for(head)
                with stages("web_plan"):
                    with g.lock:  # the head's gallery: its checkout and touched.ts, then each side under its own lock
                        stages.seconds["web_wait"] = round(time.monotonic() - began, 3)
                        g.checkout(head)
                        if g.install():
                            g.stop()
                            g.stop_shooter()
                        web_files = [f for f in req["ui_files"] if f.startswith(WEB_PREFIXES)]
                        web_files += [f for f in planned.get("web_pages", []) if f not in web_files]
                        touched = g.scene_plan(web_files, base=base)
                        entries = touched["entries"]
                        if not entries and any(EVERY_SCREEN.match(f) for f in web_files):
                            entries = g.representative_entries()
                            receipt["web_entries_why"] = "every screen"
                    with stages("web_keys"):
                        keys = self.content_keys(head, touched["inputs"], touched["everything"])
                        base_keys = self.content_keys(base, touched["base_inputs"], touched["everything"])
                receipt["web_entries"] = entries
                if entries:
                    receipt.setdefault("before_cached", {})["web"] = self.is_cached("web", base, entries)
                    # Head first: its tree is checked out already; the base is often cached (the last push's head).
                    before, after = self.web_sides(head, base, entries, g, stages, keys, base_keys)
                    for entry in entries:
                        before_names = self.appearance_shots(before.get(entry))
                        after_names = self.appearance_shots(after.get(entry))
                        appearances = [appearance for appearance in WEB_APPEARANCES
                                       if appearance in before_names or appearance in after_names]
                        if appearances:
                            pairs += [("web", entry, appearance, before_names.get(appearance),
                                       after_names.get(appearance)) for appearance in appearances]
                        else:
                            pairs.append(("web", entry, before_names.get("system"), after_names.get("system")))
                else:
                    errors.append("web: touched.ts names no gallery entry for these files")
            except LookError as err:
                errors.append(f"web: {err}")
        late = None
        if swift_run is not None:
            web_shot = any(b is not None and a is not None and b.is_file() and a.is_file()
                           for pair in pairs for b, a in [(pair[-2], pair[-1])])
            with stages("swift_wait"):
                swift_run.done.wait(SWIFT_GRACE_S if web_shot else None)
            if swift_run.done.is_set():
                pairs = swift_run.pairs + pairs
                if swift_run.error:
                    errors.insert(0, f"swift: {swift_run.error}")
            else:
                late = swift_run
                receipt["swift_late"] = list(planned["swift"])
        token = secrets.token_hex(16)
        with stages("publish"):
            scenes = self.scene_rows(token, pairs)
            self.publish_media(req, scenes, receipt)
        receipt["scenes"] = scenes
        receipt["look"] = token
        if planned["needs_build"]:
            errors.append(needs_build_reason(planned))  # last: the 500-character error keeps the web side's why
        if errors:
            receipt["error"] = error_excerpt("; ".join(errors))
        if not any(s.get("before") and s.get("after") for s in scenes):
            raise NoShotError(receipt.get("error") or "no scene was shot")
        with stages("send"):
            receipt["sent_to"] = self.send(send_targets(req), self.message(req, scenes, receipt))
        receipt["posted_at"] = utc_now()
        if late is not None:
            follow = threading.Thread(target=self.swift_follow_up, args=(req, receipt, late, token), daemon=True,
                                      name=f"swift-post-{head[:8]}")
            self.follow_ups.append(follow)
            follow.start()

    def swift_follow_up(self, req: dict, receipt: dict, run: SwiftRun, token: str) -> None:
        """The Swift scenes of a look whose web pictures posted without them: once the Swift side ends, its pictures
        (or why it shot none) go to the same recipient in a second note, and the receipt gains them."""
        run.done.wait()
        head = req["head_sha"][:12]
        try:
            rows = []
            if run.pairs:
                rows = self.scene_rows(token, run.pairs)
                self.publish_media(req, rows, receipt)
            shot = [r for r in rows if r.get("before") and r.get("after")]
            if shot:
                text = self.message(req, shot, {**receipt, "error": f"swift: {run.error}" if run.error else None})
                text = text.replace(f"UI preview of your push {head}", f"UI preview (Swift scenes) of your push {head}", 1)
            else:
                text = (f"UI preview of your push {head} ({req.get('branch') or 'no branch'}): the Swift scenes "
                        f"{', '.join(receipt.get('swift_late') or [])} were not shot: {run.error or 'no scene was shot'}\n")
            sent = self.send(send_targets(req), text)
            with self.receipt_lock:
                receipt["scenes"] = rows + list(receipt.get("scenes") or [])
                if shot:
                    receipt["swift_posted_at"] = utc_now()
                if run.error:
                    receipt["error"] = error_excerpt("; ".join(x for x in (f"swift: {run.error}", receipt.get("error")) if x))
                receipt["swift_sent_to"] = sent
        except LookError as err:
            with self.receipt_lock:
                receipt["error"] = error_excerpt("; ".join(x for x in (receipt.get("error"), f"swift follow-up: {err}") if x))
        except Exception as err:
            log(f"{head}: swift follow-up: {type(err).__name__}: {err}")
        with self.receipt_lock:
            receipt["swift_late"] = []  # shot or failed: the section no longer says they are coming
        self.post_section(req, receipt)
        self.write_receipt(receipt)

    def scene_rows(self, token: str, pairs) -> list[dict]:
        """Each (kind, scene, before, after) as a posted row: both sides copied under looks/TOKEN, URLs, changed,
        and the pixel diff."""
        look_dir = self.state / "looks" / token
        scenes = []
        for pair in pairs:
            if len(pair) == 5:
                kind, scene, appearance, before, after = pair
            else:
                kind, scene, before, after = pair
                appearance = None
            row = {"scene": scene, "kind": kind}
            if appearance and appearance != "system":
                row["appearance"] = appearance
            for side, src in (("before", before), ("after", after)):
                if src is not None and src.is_file():
                    suffix = f"-{appearance}" if appearance and appearance != "system" else ""
                    dest = look_dir / side / f"{kind}-{scene}{suffix}.png"
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(src, dest)
                    row[side] = self.url(token, side, dest.name)
                    row[f"{side}_path"] = str(dest)
                    if src.name.startswith(ABSENT_PREFIX):
                        row[f"{side}_absent"] = True  # the entry is not in this side's commit (a new entry)
            if before is not None and after is not None and before.is_file() and after.is_file():
                row["changed"] = before.read_bytes() != after.read_bytes()
                if row["changed"]:
                    diff = pixel_diff(before, after)
                    if diff:
                        row["diff"] = diff
            if kind == "swift" and before is None and after is not None and after.is_file():
                row["before_absent"] = True
            scenes.append(row)
        return scenes

    def post_error(self, req: dict, receipt: dict) -> None:
        """Tells the pusher why its push has no pictures, when the why is in its own code (touched.ts could not
        load the head: "already declared", a SyntaxError, merge markers; 10 silent looks on 11-27). posted_at stays
        null (no pictures were posted); error_posted_at says the note landed, and only when it did."""
        head = req["head_sha"][:12]
        text = (f"UI preview of your push {head} ({req.get('branch') or 'no branch'}): no pictures, the gallery "
                f"could not load this commit. Fix it and push again:\n{receipt['error']}\n")
        try:
            receipt["sent_to"] = self.send(send_targets(req), text)
            receipt["error_posted_at"] = utc_now()
        except LookError as err:
            receipt["error"] = error_excerpt(f"{receipt['error']}; the error note: {err}")

    def publish_media(self, req: dict, scenes: list[dict], receipt: dict) -> None:
        """Each changed scene's before and after, onto the push's open PR on pr-media (lane-gh call media), so a
        lane with no route to this worker's tailnet port can still read them: row[side + "_public"]. A push with no
        open PR, or no broker client here, keeps the tailnet URLs only; receipt["media_error"] says why. A look where
        no scene changed still sends one picture: the first unchanged scene's after (nochange_shot), so the section
        shows what the PR looks like. Leo, on a PR without one: "i have no idea what that does and there's no
        screenshot and no way to try out the thing"."""
        if not self.media_on or not req.get("branch"):
            return
        rows = [s for s in scenes if s.get("changed", True) and s.get("before_path") and s.get("after_path")]
        sides = ("before", "after")
        if not rows:
            rows = [s for s in [nochange_shot(scenes)] if s and s.get("after_path")]
            sides = ("after",)
        if not rows:
            return
        try:
            number = self.open_pr(req["branch"])
        except LookError as err:
            receipt["media_error"] = str(err)[:300]
            return
        if not number:
            receipt["media_error"] = f"no open PR for {req['branch']}: the pictures stay on the tailnet"
            return
        head = req["head_sha"][:12]
        sent = 0
        errors = []
        for row in rows:
            for side in sides:
                if sent >= MEDIA_MAX_FILES:
                    break
                path = Path(row[f"{side}_path"])
                name = re.sub(r"[^A-Za-z0-9._-]", "_", f"ui-preview-{head}-{side}-{path.name}")
                body = json.dumps({"number": number, "name": name,
                                   "content": base64.b64encode(path.read_bytes()).decode()})
                try:
                    url = self.lane_gh(["call", "media", CMUX_REPO, "-", "--field", "url"], body).strip()
                except LookError as err:
                    errors.append(f"{name}: {err}")
                    continue
                sent += 1
                if url.startswith("https://"):
                    row[f"{side}_public"] = url
        receipt["media_pr"] = number
        if errors:
            receipt["media_error"] = "; ".join(errors)[:300]

    def post_section(self, req: dict, receipt: dict) -> None:
        """The look onto its PR's body: the marked UI preview section (section_text), replaced at each head by the
        broker's pr_edit ui_preview_section (cmuxterm-hq lane-gh-broker parts/49-calls-ui-preview.py), which writes
        only between the markers, only at the live head, only with this PR's own media links. Leo, 2026-12-16: "i need
        you guys to all be able to do renderings ... they aren't being automatically done". A look that shot nothing
        writes its reason there too, so a PR never just lacks pictures. receipt["section_posted_at"], or
        ["section_error"] saying why not. Detector: tests/test_ui_preview_worker.py PrSectionTests."""
        if not self.section_on or not req.get("branch"):
            return
        try:
            number = receipt.get("media_pr") or self.open_pr(req["branch"])
            if not number:
                receipt["section_error"] = f"no open PR for {req['branch']}"
                return
            text = section_text(req, list(receipt.get("scenes") or []), receipt)
            args = {"number": number, "head_sha": req["head_sha"], "ui_preview_section": text}
            self.lane_gh(["call", "pr_edit", CMUX_REPO, "-"], json.dumps(args))
            receipt["section_pr"] = number
            receipt["section_posted_at"] = utc_now()
            receipt.pop("section_error", None)
        except LookError as err:
            receipt["section_error"] = str(err)[:300]

    def post_refusal_section(self, req: dict, receipt: dict) -> None:
        """post_section for a request refused before any look (needs an app build, no scene), off the follow loop."""
        self.post_section(req, receipt)
        self.write_receipt(receipt)

    def open_pr(self, branch: str) -> int | None:
        query = {"path": "pulls", "query": {"head": f"{CMUX_REPO.split('/')[0]}:{branch}", "state": "open",
                                             "per_page": 1}}
        try:
            out = self.lane_gh(["call", "get", CMUX_REPO, "-", "--field", "0.number"], json.dumps(query)).strip()
        except LookError as err:
            # lane-gh's --field 0.number on the empty list GitHub answers for a branch with no open PR exits 1 "the
            # data is a list of 0"; that is no PR, not a failed write (2026-12-16 receipts kept it as section_error).
            if "list of 0" in str(err):
                return None
            raise
        return int(out) if out.isdigit() else None

    def lane_gh(self, argv: list[str], stdin: str) -> str:
        try:
            done = subprocess.run([self.lane_gh_bin, *argv], input=stdin, capture_output=True, text=True,
                                  timeout=MEDIA_SECONDS)
        except (subprocess.TimeoutExpired, OSError) as err:
            raise LookError(f"lane-gh {argv[1]}: {err}") from None
        if done.returncode != 0:
            raise LookError(f"lane-gh {argv[1]} exited {done.returncode}: {send_why(done.stderr or done.stdout)}")
        return done.stdout

    def url(self, token: str, side: str, name: str) -> str:
        rel = f"looks/{token}/{side}/{name}"
        return f"{self.public}/{rel}" if self.public else str(self.state / rel)

    def message(self, req: dict, scenes: list[dict], receipt: dict) -> str:
        head = req["head_sha"][:12]
        lines = [f"UI preview of your push {head} ({req.get('branch') or 'no branch'}), before {req['base_sha'][:12]} "
                 f"and after, from the resident preview worker on {self.host}:"]
        for s in scenes:
            mark = (" (new: not in the base)" if s.get("before_absent") else " (removed)" if s.get("after_absent")
                    else "" if s.get("changed", True) else " (no visible change)")
            before = s.get("before_public") or s.get("before") or "none"
            after = s.get("after_public") or s.get("after") or "none"
            look = f" [{s['appearance']}]" if s.get("appearance") else ""
            lines.append(f"- {s['kind']} {s['scene']}{look}{mark}: before {before}  after {after}")
            if s.get("diff"):
                lines.append(f"  diff: {diff_text(s['diff'])}")
        page_of = (receipt.get("plan") or {}).get("web_page_of")
        if page_of:
            lines.append(f"{', '.join(page_of)} draws a bundled web page: its web scenes are that page over the "
                         "gallery's fixtures, so Swift-only changes there (source, model, bridge) show no visible "
                         "change.")
        if receipt.get("error"):
            lines.append(f"Partly: {receipt['error']}")
        if receipt.get("swift_late") and not receipt.get("swift_sent_to") and all(s["kind"] != "swift" for s in scenes):
            lines.append(f"The Swift scenes ({', '.join(receipt['swift_late'])}) are still shooting: they follow in "
                         "a second note.")
        public = any(s.get("before_public") or s.get("after_public") for s in scenes)
        if public:
            lines.append(f"Read one: d=$(mktemp -d) && curl -sL -o \"$d/ui-preview-{head}.png\" URL, then open it "
                         f"(raw.githubusercontent.com: pr-media on #{receipt.get('media_pr')}).")
        elif self.public:
            lines.append(f"Read one: d=$(mktemp -d) && curl -s -o \"$d/ui-preview-{head}.png\" URL, then open it (tailnet only).")
        return "\n".join(lines) + "\n"

    def send(self, recipients, text: str) -> str:
        """Hands TEXT to the first of RECIPIENTS that takes it, with --send's command ({recipient} filled in, the
        text on stdin), and returns the one that did. The pushing session is named HOST/NAME first (the request's
        recipient_host): a bare NAME makes `lane-gh send` look it up on every machine, and with any machine unread
        it refuses ("no session named X on the machines read; unread: ..."), which dropped 33 posts on 11-27. The
        bare NAME comes second, for a session that moved off its host since the push. With no --send, writes it to
        outbox/ (a test)."""
        if isinstance(recipients, str):
            recipients = [recipients]
        if not self.send_template:
            box = self.state / "outbox"
            box.mkdir(exist_ok=True)
            (box / f"{int(time.time() * 1000)}-{re.sub(r'[^A-Za-z0-9._-]', '_', recipients[0])}.txt").write_text(text)
            return recipients[0]
        errors = []
        for attempt, recipient in enumerate(recipients):
            if attempt:
                time.sleep(SEND_RETRY_S)
            argv = [a.replace("{recipient}", recipient) for a in shlex.split(self.send_template)]
            try:
                done = subprocess.run(argv, input=text, capture_output=True, text=True, timeout=SEND_SECONDS)
            except (subprocess.TimeoutExpired, OSError) as err:
                errors.append(f"the send to {recipient} failed: {err}")
                continue
            if done.returncode == 0:
                return recipient
            errors.append(f"the send to {recipient} exited {done.returncode}: {send_why(done.stderr or done.stdout)}")
        raise LookError("; ".join(errors))

    # Receipts.
    def write_receipt(self, receipt: dict) -> None:
        with self.receipt_lock:
            try:
                doc = json.loads(self.receipts_path.read_text())
            except (OSError, ValueError):
                doc = {}
            rows = [r for r in doc.get("receipts") or [] if isinstance(r, dict)]
            cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=KEEP_H)
            key = (receipt.get("repo"), receipt.get("head_sha"))
            rows = [r for r in rows if (r.get("repo"), r.get("head_sha")) != key
                    and (parse_ts(r.get("pushed_at")) or cutoff) >= cutoff]
            rows.append({k: v for k, v in receipt.items() if not k.endswith("_path")})
            for row in rows:
                for scene in row.get("scenes") or []:
                    scene.pop("before_path", None)
                    scene.pop("after_path", None)
            doc = {"schema": SCHEMA_RECEIPT, "host": self.host, "at": utc_now(), "receipts": rows}
            tmp = self.receipts_path.with_suffix(f".{threading.get_ident()}.tmp")
            tmp.write_text(json.dumps(doc, indent=1) + "\n")
            os.replace(tmp, self.receipts_path)
        if self.publish_template and receipt.get("stages") is not None:
            self.publisher.kick()

    def publish_now(self) -> None:
        """--publish-receipts once over the file as it is now (the publisher's thread; never a look's)."""
        argv = [a.replace("{file}", str(self.receipts_path)).replace("{host}", self.host)
                for a in shlex.split(self.publish_template or "")]
        if not argv:
            return
        try:
            done = subprocess.run(argv, capture_output=True, text=True, timeout=PUBLISH_SECONDS)
        except (OSError, subprocess.SubprocessError) as err:
            log(f"publish: {err}")
            return
        if done.returncode != 0:  # a refused publish was silent for 12 h (PUBLISH_MAX): say it each time
            log(f"publish exited {done.returncode}: {tail(done.stderr or done.stdout)}")


class Publisher:
    """One background thread publishes the receipts file; a look only marks it stale and goes on. Writes coalesce:
    the file is rewritten whole, so the publish that runs next carries every receipt written before it began (the
    latest doc wins), and a burst of N writes during one slow publish costs one more publish, not N."""

    def __init__(self, worker: "Worker") -> None:
        self.worker = worker
        self.cv = threading.Condition()
        self.pending = False
        self.busy = False
        self.runs = 0
        self.thread: threading.Thread | None = None

    def kick(self) -> None:
        with self.cv:
            self.pending = True
            if self.thread is None or not self.thread.is_alive():
                self.thread = threading.Thread(target=self._loop, name="publish", daemon=True)
                self.thread.start()
            self.cv.notify_all()

    def _loop(self) -> None:
        while True:
            with self.cv:
                while not self.pending:
                    self.cv.wait()
                self.pending, self.busy = False, True
            try:
                self.worker.publish_now()
            finally:
                with self.cv:
                    self.busy = False
                    self.runs += 1
                    self.cv.notify_all()

    def flush(self, timeout: float = PUBLISH_SECONDS * 2) -> bool:
        """Waits for the publishes asked for so far (a one-shot command before it exits); False past TIMEOUT."""
        deadline = time.monotonic() + timeout
        with self.cv:
            while self.pending or self.busy:
                left = deadline - time.monotonic()
                if left <= 0:
                    return False
                self.cv.wait(left)
        return True


def prune_transforms(folder: Path, cap_mb: int = TRANSFORM_CACHE_MB) -> int:
    """The shared transform cache under CAP_MB: the oldest entries go first, down to three quarters of it (each push
    adds the modules it changed). The number removed."""
    if not folder.is_dir():
        return 0
    rows = []
    stack = [os.fspath(folder)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                            continue
                        st = entry.stat(follow_symlinks=True)
                        rows.append((st.st_mtime, st.st_size, Path(entry.path)))
                    except OSError:
                        pass
        except OSError:
            pass
    total = sum(r[1] for r in rows)
    if total <= cap_mb << 20:
        return 0
    removed = 0
    for _, size, path in sorted(rows):
        if total <= (cap_mb << 20) * 3 // 4:
            break
        with _suppress():
            path.unlink()
            total -= size
            removed += 1
    return removed


# The PR body's UI preview section is public text: no fleet host, address or local path. The broker's public-text
# check refuses a section that names one (section_error then says so); these keep a look's own error from tripping it.
SECTION_HOST_RE = re.compile(r"\b(?:cmuxs-[\w.-]+|cmux\d+|gcp-[\w-]+|aws-[\w-]+|datapacket-\d+|ovh-\d+|scw-[\w-]+"
                             r"|owned-[\w-]+|ultra\d*|[\w-]+\.local|[\w.-]+\.ts\.net)\b"
                             r"|\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b", re.I)
SECTION_PATH_RE = re.compile(r"(?:/(?:Users|home|srv|cache|tmp|private|var|opt)/|~/)[^\s,;)]*")
SECTION_OWNER = "`scripts/cmux-next/ui-preview-worker.py` (RFD 0285)"


def public_text(text) -> str:
    """TEXT with fleet hosts, addresses and local paths taken out, for the PR's section."""
    text = SECTION_PATH_RE.sub("<path>", str(text or ""))
    return SECTION_HOST_RE.sub("a preview host", text)[:600]


def scene_label(s: dict) -> str:
    look = f", {s['appearance']}" if s.get("appearance") else ""
    return f"{s['kind']} {s['scene']}{look}"


def nochange_shot(scenes: list[dict]) -> dict | None:
    """The scene pictured when none changed: the first unchanged one with an after, or None when any scene changed
    (those are pictured instead) or none was shot."""
    if any(s.get("changed", True) is not False for s in scenes):
        return None
    return next((s for s in scenes if s.get("after_path") or s.get("after_public")), None)


def section_text(req: dict, scenes: list[dict], receipt: dict) -> str:
    """The PR's UI preview section for REQ's look (post_section): each changed scene's before and after, full width,
    one per line, caption above (never a table); when none changed, the first unchanged scene's after (same layout);
    the unchanged ones by name; why anything was not pictured, and whose it is."""
    head, base = req["head_sha"][:12], str(req.get("base_sha") or "")[:12]
    lines = ["## UI preview", "",
             f"Pictured automatically at `{head}`" + (f" against base `{base}`" if base else "")
             + f" by {SECTION_OWNER}. Each push replaces this section.", ""]
    shown, unchanged, unuploaded = [], [], []
    for s in scenes:
        if s.get("changed", True) is False:
            unchanged.append(scene_label(s))
        elif s.get("after_public") or s.get("before_public"):
            shown.append(s)
        elif s.get("before") or s.get("after"):
            unuploaded.append(scene_label(s))
    for s in shown:
        mark = " (new)" if s.get("before_absent") else " (removed)" if s.get("after_absent") else ""
        for side in ("before", "after"):
            url = s.get(f"{side}_public")
            if url:
                lines += [f"**{scene_label(s)}{mark}: {side}**", "", f"![{scene_label(s)} {side}]({url})", ""]
        if s.get("diff"):
            lines += [f"Changed: {public_text(diff_text(s['diff']))}", ""]
    same = nochange_shot(scenes)
    if same and same.get("after_public"):
        label = scene_label(same)
        lines += [f"**{label}: after (same as before)**", "", f"![{label} after]({same['after_public']})", ""]
    if unchanged:
        lines += [f"No visible change: {', '.join(unchanged)}.", ""]
    if unuploaded:
        why = public_text(receipt.get("media_error") or "the upload failed")
        lines += [f"Shot but not uploaded: {', '.join(unuploaded)} ({why}).", ""]
    late = receipt.get("swift_late") or []
    if late:
        lines += [f"Swift scenes still shooting: {', '.join(late)}. This section updates when they finish.", ""]
    error = receipt.get("error")
    if error:
        lead = "Not pictured" if not shown else "Partly"
        lines += [f"{lead}: {public_text(error)}", ""]
        if "needs an app build" in error:
            lines += ["These files change the app itself, which the resident worker pictures without building. A DEV "
                      "build of this head shows them.", ""]
    if not shown and not unchanged and not unuploaded and not error and not late:
        lines += ["No scene was shot for this push.", ""]
    plan_ = receipt.get("plan") or {}
    if plan_.get("web"):
        lines += ["Try it live with no build: `cmux app try .` from this branch's checkout.", ""]
    return "\n".join(lines).strip() + "\n"


def needs_build_reason(planned: dict) -> str:
    files = planned["needs_build"]
    more = f" and {len(files) - 3} more" if len(files) > 3 else ""
    return f"needs an app build (Swift outside the UI shell's modules, or a manifest): {', '.join(files[:3])}{more}"


def skip_reason(planned: dict) -> str | None:
    """Why a plan gets no look at all (said in the receipt at once, nothing fetched): every file needs an app build or
    shows in no scene. A needs_build file beside a web file still gets the web look."""
    if planned["web"]:
        return None
    if planned["needs_build"]:
        return needs_build_reason(planned)
    if not planned["swift"]:
        return "no scene shows these files"
    return None


class _suppress:
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return exc[0] is not None and issubclass(exc[0], Exception)


# ---- the daemon ----------------------------------------------------------------------------------------------

def make_handler(worker: Worker, jobs: "queue.Queue"):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def reply(self, code: int, body, kind: str = "application/json") -> None:
            data = body if isinstance(body, bytes) else (json.dumps(body) + "\n").encode()
            self.send_response(code)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path == "/health":
                return self.reply(200, {"ok": True, "host": worker.host, "queued": jobs.qsize(),
                                        "gallery": worker.web.up()})
            if path == "/swift/next" and worker.swift_peer == PULL:
                job = worker.pulls.next()
                return self.reply(200, job) if job else self.reply(204, b"")
            if path == "/receipts":
                try:
                    return self.reply(200, worker.receipts_path.read_bytes())
                except OSError:
                    return self.reply(200, {"schema": SCHEMA_RECEIPT, "host": worker.host, "receipts": []})
            found = re.match(r"^/looks/([0-9a-f]{32})/(before|after)/([A-Za-z0-9._-]+\.png)$", path)
            if found:
                file = worker.state / "looks" / found[1] / found[2] / found[3]
                if file.is_file():
                    return self.reply(200, file.read_bytes(), "image/png")
            return self.reply(404, {"error": "not found"})

        def do_POST(self):
            found = re.match(r"^/swift/result/([0-9a-f]{32})$", self.path)
            if found:
                try:
                    size = int(self.headers.get("Content-Length") or 0)
                    doc = json.loads(self.rfile.read(min(size, 1 << 26)))
                except ValueError as err:
                    return self.reply(400, {"error": str(err)})
                if not worker.pulls.answer(found[1], doc):
                    return self.reply(404, {"error": "no such job waiting"})
                return self.reply(200, {"ok": True})
            if self.path == "/shoot":
                try:
                    size = int(self.headers.get("Content-Length") or 0)
                    return self.reply(200, worker.peer_answer(json.loads(self.rfile.read(min(size, 1 << 16)))))
                except ValueError as err:
                    return self.reply(400, {"error": str(err)})
                except LookError as err:
                    return self.reply(422, {"error": str(err)[:500]})
            if self.path != "/request":
                return self.reply(404, {"error": "not found"})
            try:
                size = int(self.headers.get("Content-Length") or 0)
                req = check_request(json.loads(self.rfile.read(min(size, 1 << 20))))
            except (ValueError, LookError) as err:
                return self.reply(400, {"error": str(err)})
            enqueue(worker, jobs, req)
            return self.reply(202, {"queued": jobs.qsize(), "head_sha": req["head_sha"]})

    return Handler


def tailnet_address() -> str | None:
    for tool in ("tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"):
        with _suppress():
            out = subprocess.run([tool, "ip", "-4"], capture_output=True, text=True, timeout=10).stdout.split()
            if out:
                return out[0]
    return None


FOLLOW_WAIT_S = 20  # the broker's long-poll bound (UI_PREVIEW_WAIT_MAX_S)
FOLLOW_RETRY_S = 10  # after a failed call
# A request pushed longer than this before the worker started is the previous lease holder's (replayed): the lease's
# ttl_s 60 and probe_s 10 (leo-workspace machines/role-leases.json ui-preview-web), role_lease's STOP_S 15 and
# RESTART_S 5.
TAKEOVER_S = 90
# A replayed request no worker answered is taken late only this soon after its push; an older one gets an error
# receipt instead of a look. 2026-11-28 ~15:06Z gcp-agent-lane-2 took the role over with its follow-seq from its
# last term (27T18Z); the 27T18-19Z pushes had no receipt anywhere, so it looked at each and posted them 68,000 to
# 72,000 s after their push: messages about pushes their lanes had long moved past, and the census's p95 with them.
REPLAY_MAX_S = 60 * 60
# Where every worker's census copy is (answered_keys reads the predecessor's answers from it).
CENSUS_REPO, CENSUS_REF, CENSUS_FOLDER = "manaflow-ai/cmuxterm-hq", "reconciler-state/now-census", "ui-preview"


def lane_gh_call(tool: str, args: dict, timeout: float, repo: str | None = None, whole: bool = False):
    """One `lane-gh call TOOL [REPO] JSON` through the broker: the answer's data (any 2xx status), or LookError. With a
    REPO the JSON goes on stdin (`lane-gh call TOOL REPO -`): one argv string holds at most 128 KiB on Linux
    (MAX_ARG_STRLEN), and the census copy state_put carries runs to PUBLISH_MAX, so in argv every publish of a
    receipts file past 128 KiB failed with E2BIG and the host's census copy stood still for hours. A tool with no
    repo (ui_preview_requests) takes its few bytes in argv: lane-gh reads stdin only in the REPO form."""
    body = json.dumps(args)
    argv = ["lane-gh", "call", tool, repo, "-"] if repo else ["lane-gh", "call", tool, body]
    try:
        done = subprocess.run(argv, input=body if repo else None, capture_output=True, text=True, timeout=timeout)
    except (subprocess.TimeoutExpired, OSError) as err:
        raise LookError(f"lane-gh call {tool}: {err}") from None
    if done.returncode != 0:
        raise LookError(f"lane-gh call {tool} exited {done.returncode}: {tail(done.stderr or done.stdout)}")
    try:
        answer = json.loads(done.stdout)
    except ValueError:
        raise LookError(f"lane-gh call {tool}: not JSON: {tail(done.stdout)}") from None
    # Any 2xx is an answer: state_put says 201 for a written commit, and reading only 200 as success logged
    # "publish exited 1" for every census publish that landed, hiding the ones that really failed.
    status = answer.get("status") if isinstance(answer, dict) else None
    if not isinstance(status, int) or not 200 <= status < 300:
        raise LookError(f"lane-gh call {tool}: not answered 2xx: {tail(json.dumps(answer))}")
    data = answer.get("data")
    if whole:
        return data  # a list answer too (a contents folder listing)
    return data if isinstance(data, dict) else {}


def enqueue(worker: "Worker", jobs: "queue.Queue", req: dict) -> threading.Thread | None:
    """REQ into the jobs queue, or its receipt at once when no look would show it (no fetch). A queued request's
    head and base are fetched while it waits (the prefetch thread returned)."""
    received = time.monotonic()
    why = skip_reason(plan(req["ui_files"]))
    if why:
        receipt = worker.refuse(req, why, received)
        if worker.section_on:
            threading.Thread(target=worker.post_refusal_section, args=(req, receipt), daemon=True,
                             name=f"section-{req['head_sha'][:8]}").start()
        return None
    worker.note_queued(req, received)
    jobs.put((req, received))
    return worker.start_prefetch(req)


def drain(worker: "Worker", jobs: "queue.Queue", once: bool = False) -> None:
    """One of the LOOK_THREADS look threads: takes the next request; one that waited past SUPERSEDE_AGE_S while its
    branch was pushed again gets a superseded receipt instead of a look."""
    while True:
        req, received = jobs.get()
        try:
            newer = worker.superseded_by(req, received)
            if newer:
                receipt = worker.refuse(req, f"superseded by {newer[:12]} after {SUPERSEDE_AGE_S} s queued", received)
            else:
                receipt = worker.look(req, received)
            log(f"{req['head_sha'][:12]}: posted_at {receipt.get('posted_at')} push_to_post_s "
                f"{receipt.get('push_to_post_s')} stages {receipt.get('stages')} error {receipt.get('error')}"
                + (f" web_cache {receipt['web_cache']}" if receipt.get("web_cache") else ""))
        except Exception as err:  # a look thread outlives one bad look
            log(f"{req.get('head_sha', '')[:12]}: look thread: {err!r}")
        finally:
            jobs.task_done()
        if once:
            return


def replayed(worker: "Worker", req: dict) -> bool:
    """Whether REQ was pushed while another worker held the role: more than TAKEOVER_S before this one started.

    The role runs on two hosts under a lease (leo-workspace tools/role_lease.py) and DIR/follow-seq is each host's
    own, so the host that takes the lease over resumes from the seq it held when it last led and the broker answers
    every request pushed since: 2026-11-27 the second host took over at 01:18:28 and posted ten pushes the first had
    already handled, one of them 1,000 s after its push, and NOW keeps the later posted_at of a key, so a replay
    also turns a covered 25 s post into a 1,000 s one. A request pushed more than TAKEOVER_S before this worker
    started was its predecessor's term; within TAKEOVER_S it may have been in flight when the predecessor stopped
    (the lease's TTL plus its probe, role_lease's stop and restart), so it is taken. Whether a replayed request is
    then skipped is answered_keys': only one a poster already answered."""
    pushed = parse_ts(req.get("pushed_at"))
    since = getattr(worker, "started_at", None)
    return pushed is not None and since is not None and (since - pushed).total_seconds() > TAKEOVER_S


def answered(receipt) -> bool:
    """A poster's receipt: the look reached its recipient (posted_at) or ended with why it did not (error). The
    trigger's posted_at null receipt, and a look's own started one, are neither."""
    return isinstance(receipt, dict) and bool(receipt.get("posted_at") or receipt.get("error"))


def answered_keys(worker: "Worker", call=lane_gh_call) -> set | None:
    """(repo, head_sha) of every request a poster already answered: this host's receipts file and every other
    host's census copy (ui-preview/HOST.json on cmuxterm-hq reconciler-state/now-census, through the broker). None
    when the census could not be read: the caller falls back to the time cutoff alone.

    2026-11-27 03:48-04:19Z the worker was restarted every few minutes mid-backlog, and each new leader dropped
    every request pushed more than TAKEOVER_S before it started as "its predecessor's", though the predecessor
    had been stopped before posting them: they stayed uncovered. The skip has to ask whether the predecessor
    answered, not only when the push was. A file over PUBLISH_MAX is a trigger's (the broker host's), whose
    receipts are never answers, so it is not read; the rest are read by blob (a contents read of a file over 1 MB
    has no body)."""
    keys: set = set()
    try:
        own = json.loads(worker.receipts_path.read_text())
        keys |= {(r.get("repo"), r.get("head_sha")) for r in own.get("receipts") or [] if answered(r)}
    except (OSError, ValueError, AttributeError):
        pass
    try:
        listing = call("get", {"path": f"contents/{CENSUS_FOLDER}", "query": {"ref": CENSUS_REF}},
                       SEND_SECONDS, repo=CENSUS_REPO, whole=True)
        if not isinstance(listing, list):
            raise LookError(f"the census folder listing is not a list: {tail(json.dumps(listing))}")
        for item in listing:
            if not isinstance(item, dict) or item.get("name") == f"{worker.host}.json" \
                    or not str(item.get("name", "")).endswith(".json") or (item.get("size") or 0) > PUBLISH_MAX:
                continue
            blob = call("get", {"path": f"git/blobs/{item['sha']}"}, SEND_SECONDS, repo=CENSUS_REPO)
            doc = json.loads(base64.b64decode(blob.get("content") or ""))
            keys |= {(r.get("repo"), r.get("head_sha")) for r in doc.get("receipts") or [] if answered(r)}
    except (LookError, ValueError, KeyError, TypeError, AttributeError) as err:
        log(f"follow: the census copies could not be read ({err}): a request pushed before this worker took the "
            "role is skipped by its push time alone")
        return None
    return keys


def follow_once(worker: "Worker", jobs: "queue.Queue", after: int | None, call=lane_gh_call) -> int:
    """One long-poll of the broker's push trigger: queues each request this worker takes and returns the seq to ask
    after next. AFTER None (a first start): the broker's newest, taking nothing (no backlog). A request pushed
    before this worker took the role over is its predecessor's (replayed)."""
    answer = call("ui_preview_requests", {"after": after or 0, "wait": 0 if after is None else FOLLOW_WAIT_S},
                  FOLLOW_WAIT_S + 60)
    newest = answer.get("seq") if isinstance(answer.get("seq"), int) else 0
    if after is None:
        return newest
    answers: set | None = getattr(worker, "takeover_answers", None)
    for raw in answer.get("requests") or []:
        seq = raw.get("seq") if isinstance(raw, dict) else None
        if isinstance(seq, int):
            after = max(after, seq)
        try:
            req = check_request(raw)
        except LookError as err:
            log(f"follow: request {seq} not taken: {err}")
            continue
        if replayed(worker, req):
            if answers is None and not getattr(worker, "takeover_read", False):
                worker.takeover_read = True  # once per takeover: the first batch that has replayed requests
                answers = worker.takeover_answers = answered_keys(worker, call)
            if answers is None or (req["repo"], req["head_sha"]) in answers:
                log(f"follow: request {seq} {req['head_sha'][:12]} pushed {req.get('pushed_at')}, before this worker "
                    f"took the role: its predecessor's, not posted again")
                continue
            age = (dt.datetime.now(dt.timezone.utc) - parse_ts(req["pushed_at"])).total_seconds()
            if age > REPLAY_MAX_S:
                worker.refuse(req, f"pushed {int(age)} s before this worker took it over and no worker answered it: "
                                   f"past REPLAY_MAX_S ({REPLAY_MAX_S} s), not posted this late")
                continue
            log(f"follow: request {seq} {req['head_sha'][:12]} pushed {req.get('pushed_at')}, before this worker "
                f"took the role, and no worker answered it: taken late")
        planned = plan(req["ui_files"])
        if not worker.swift_on and not worker.swift_peer and not planned["web"] and not skip_reason(planned):
            continue  # Swift scenes only: the display Mac's
        if enqueue(worker, jobs, req):
            log(f"follow: request {seq} {req['head_sha'][:12]} ({req.get('branch')}) queued for {req['recipient']}")
    if answer.get("reset"):
        return newest  # the broker's queue restarted below our seq
    return after


def follow(worker: "Worker", jobs: "queue.Queue", call=lane_gh_call) -> None:
    seq_file = worker.state / "follow-seq"
    try:
        after: int | None = int(seq_file.read_text().strip())
    except (OSError, ValueError):
        after = None
    while True:
        try:
            nxt = follow_once(worker, jobs, after, call)
        except LookError as err:
            log(f"follow: {err}; again in {FOLLOW_RETRY_S} s")
            time.sleep(FOLLOW_RETRY_S)
            continue
        if nxt != after:
            after = nxt
            with _suppress():
                seq_file.write_text(f"{after}\n")


REQUEST_FIELDS = ("repo", "head_sha", "base_sha", "branch", "pushed_at", "ui_files", "recipient", "recipient_host")


def resume_interrupted(worker: "Worker", jobs: "queue.Queue", now: dt.datetime | None = None) -> list[str]:
    """At serve start, each of this host's own receipts a stopped worker left started-only (started_at, no stages,
    neither posted_at nor error) is looked at again, or closed with a named error when it cannot be: the head shas
    re-queued or closed.

    A look writes its started receipt first and its final one after; follow-seq had already moved past the request,
    so a worker stopped mid-look (a restart, a deploy, a SIGTERM) left it answered by no one, with no post and no
    error: 77 of 357 receipts in 36 h (2026-12-15/16), each worker restart taking the looks in flight with it."""
    now = now or dt.datetime.now(dt.timezone.utc)
    try:
        rows = json.loads(worker.receipts_path.read_text()).get("receipts") or []
    except (OSError, ValueError, AttributeError):
        return []
    done = []
    for row in rows:
        if not isinstance(row, dict) or answered(row) or row.get("stages") is not None or not row.get("started_at"):
            continue
        req = dict({k: row.get(k) for k in REQUEST_FIELDS}, schema=SCHEMA_REQUEST)
        if row.get("synthetic"):
            req["synthetic"] = True
        stopped = f"the worker stopped mid-look (started {row['started_at']})"
        pushed = parse_ts(req.get("pushed_at"))
        age = (now - pushed).total_seconds() if pushed else None
        try:
            check_request(req)
        except LookError as err:
            worker.refuse(req, f"{stopped} and the request cannot be taken again: {err}")
        else:
            if req.get("synthetic"):
                worker.refuse(req, f"{stopped}: a synthetic request is not looked at again")
            elif age is None or age > REPLAY_MAX_S:
                worker.refuse(req, f"{stopped} and its push is {int(age or 0)} s old, past REPLAY_MAX_S "
                                   f"({REPLAY_MAX_S} s): not looked at again this late")
            else:
                log(f"resume: {req['head_sha'][:12]} ({req.get('branch')}): {stopped}; looked at again")
                enqueue(worker, jobs, req)
        done.append(str(req.get("head_sha") or ""))
    return done


def command_serve(args) -> int:
    worker = Worker(Path(args.state), args.public, args.send, args.publish_receipts)
    worker.drop_old_web_shots()
    worker.swift_on = not args.no_swift
    if worker.swift_on:
        admitted, reason = profile_token_admission(host=worker.host)
        if not admitted:
            log(f"refusing display-worker registration: {reason}")
            return 3
    worker.swift_peer = PULL if args.swift_pull else (args.swift_peer or "")
    worker.swift_reach = (args.swift_reach or "") if args.swift_pull else ""
    bind = args.bind or tailnet_address() or "127.0.0.1"
    if not worker.public:
        worker.public = f"http://{bind}:{args.port}"
    if not args.no_warm:
        log(f"warming: {json.dumps(worker.warm(swift=worker.swift_on))}")
    jobs: queue.Queue = queue.Queue()
    worker.start_prewarm()
    if args.follow:
        resume_interrupted(worker, jobs)
        threading.Thread(target=follow, args=(worker, jobs), name="follow", daemon=True).start()
        if worker.swift_scenes_here() and not args.no_warm:
            threading.Thread(target=worker.warm_bases, args=(jobs,), name="warm-base", daemon=True).start()

    for n in range(LOOK_THREADS):
        threading.Thread(target=drain, args=(worker, jobs), name=f"look-{n}", daemon=True).start()
    server = http.server.ThreadingHTTPServer((bind, args.port), make_handler(worker, jobs))
    log(f"serving on http://{bind}:{args.port} (state {worker.state})")
    try:
        server.serve_forever()
    finally:
        worker.stop_shooter()
        worker.stop_gallery()
    return 0


def pull_from(worker: Worker, url: str, stop: threading.Event | None = None) -> None:
    """`pull`'s loop for one web worker: take its next Swift ask over this Mac's own outbound connection, shoot it
    and post the answer (the /shoot answer's shape, or {"error"})."""
    url = url.rstrip("/")
    said = ""  # the last failure logged: a candidate web host that does not hold the role's lease refuses each poll
    while not (stop and stop.is_set()):
        try:
            with urllib.request.urlopen(url + "/swift/next", timeout=PULL_POLL_S + 20) as answer:
                job = json.loads(answer.read()) if answer.status == 200 else None
            if said:
                log(f"pull {url}: answering again")
                said = ""
        except (OSError, ValueError) as err:
            if str(err) != said:
                log(f"pull {url}: {err} (retrying every {FOLLOW_RETRY_S} s)")
                said = str(err)
            (stop.wait if stop else time.sleep)(FOLLOW_RETRY_S)
            continue
        if not isinstance(job, dict) or not re.fullmatch(r"[0-9a-f]{32}", str(job.get("id") or "")):
            continue
        started = time.monotonic()
        try:
            doc = worker.peer_answer(job)
        except LookError as err:
            doc = {"error": str(err)[:500]}
        except Exception as err:  # noqa: BLE001 - a crash in one shoot must not end the loop
            doc = {"error": f"{type(err).__name__}: {err}"[:500]}
        log(f"pull {url}: {job.get('sha', '')[:12]} {job.get('scenes')} in {time.monotonic() - started:.1f} s"
            f"{': ' + doc['error'] if doc.get('error') else ''}")
        result = urllib.request.Request(f"{url}/swift/result/{job['id']}", data=json.dumps(doc).encode(),
                                        headers={"Content-Type": "application/json"})
        try:
            urllib.request.urlopen(result, timeout=60).close()
        except (OSError, ValueError) as err:
            log(f"pull {url}: posting {job['id']}: {err}")


def command_pull(args) -> int:
    worker = Worker(Path(args.state), None, None, None)
    if not args.no_warm:
        log(f"warming: {json.dumps(worker.warm(web=False, swift=True))}")
    urls = [u for u in args.from_.split(",") if u.strip()]
    threads = [threading.Thread(target=pull_from, args=(worker, u.strip()), name=f"pull-{n}", daemon=True)
               for n, u in enumerate(urls)]
    for t in threads:
        t.start()
    log(f"pulling Swift jobs from {', '.join(urls)} (state {worker.state})")
    try:
        for t in threads:
            t.join()
    finally:
        worker.stop_shooter()
    return 0


def command_shoot(args) -> int:
    """One Swift ask, answered on stdout as one JSON line (the /shoot answer, or {"error"}): the far end of
    serve --swift-reach, run over the web worker's reach to this display Mac."""
    try:
        job = json.loads(base64.b64decode(args.job, validate=True))
    except (ValueError, TypeError) as err:
        print(json.dumps({"error": f"--job is not base64 JSON: {err}"[:500]}))
        return 2
    worker = Worker(Path(args.state), None, None, None)
    try:
        doc = worker.peer_answer(job)
    except LookError as err:
        doc = {"error": str(err)[:500]}
    except Exception as err:  # noqa: BLE001 - the caller reads the error line, not a traceback
        doc = {"error": f"{type(err).__name__}: {err}"[:500]}
    finally:
        worker.stop_shooter()
    sys.stdout.write("\n" + json.dumps(doc) + "\n")
    return 1 if doc.get("error") else 0


def read_request(source: str) -> dict:
    text = sys.stdin.read() if source == "-" else Path(source).read_text()
    return check_request(json.loads(text))


def command_once(args) -> int:
    worker = Worker(Path(args.state), args.public, args.send, args.publish_receipts)
    try:
        req = read_request(args.request)
    except (OSError, ValueError, LookError) as err:
        print(f"ui-preview-worker: {err}", file=sys.stderr)
        return 2
    try:
        receipt = worker.look(req)
    finally:
        worker.stop_shooter()
        if not args.keep_gallery:
            worker.stop_gallery()
        worker.publisher.flush()
    print(json.dumps(receipt, indent=1))
    return 0 if receipt.get("posted_at") else 1


def command_warm(args) -> int:
    worker = Worker(Path(args.state), None, None, None)
    result = worker.warm(web=not args.no_web, swift=not args.no_swift)
    worker.stop_shooter()
    worker.stop_gallery()
    print(json.dumps(result, indent=1))
    return 0 if not result["errors"] else 1


def command_submit(args) -> int:
    try:
        req = read_request(args.request)
    except (OSError, ValueError, LookError) as err:
        print(f"ui-preview-worker: {err}", file=sys.stderr)
        return 2
    data = json.dumps(req).encode()
    request = urllib.request.Request(args.to.rstrip("/") + "/request", data=data,
                                     headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as r:
        print(r.read().decode().strip())
    return 0


def publish_doc(doc: dict, now: dt.datetime | None = None, limit: int = PUBLISH_MAX) -> str:
    """DOC (the local receipts file) as the census copy: the receipts pushed in the last PUBLISH_WINDOW_H hours, each
    with PUBLISH_FIELDS (at most PUBLISH_FILES ui_files) and its scenes' before and after (relative to the row's
    look_base, when every shot shares one), compact, newest kept and oldest dropped until it is at most
    LIMIT bytes. Raises ValueError for a doc that is not ui-preview/v1."""
    if not isinstance(doc, dict) or doc.get("schema") != SCHEMA_RECEIPT or not isinstance(doc.get("receipts"), list):
        raise ValueError("the receipts file is not a ui-preview/v1 document")
    cutoff = (now or dt.datetime.now(dt.timezone.utc)) - dt.timedelta(hours=PUBLISH_WINDOW_H)
    rows = []
    for r in doc["receipts"]:
        pushed = parse_ts(r.get("pushed_at")) if isinstance(r, dict) else None
        if pushed is None or pushed < cutoff:
            continue
        row = {k: r[k] for k in PUBLISH_FIELDS if r.get(k) is not None}
        if isinstance(row.get("error"), str):
            row["error"] = row["error"][:200]
        files = row.get("ui_files")
        if isinstance(files, list) and len(files) > PUBLISH_FILES:  # a whole-tree push named 17 KB of paths
            row["ui_files"], row["ui_files_n"] = files[:PUBLISH_FILES], len(files)
        scenes = [{k: s[k] for k in ("scene", "kind", "before", "after") if s.get(k)}
                  for s in r.get("scenes") or [] if isinstance(s, dict)]
        # Every shot's URL is the worker's http://HOST:PORT/looks/LOOK/ and a short tail: the base once, as look_base.
        bases = {m[1] for s in scenes for k in ("before", "after")
                 if isinstance(s.get(k), str) and (m := re.match(r"^(.*/looks/[0-9a-f]{32}/)(.+)$", s[k]))}
        if len(bases) == 1:
            row["look_base"] = base = bases.pop()
            for s in scenes:
                for k in ("before", "after"):
                    if isinstance(s.get(k), str) and s[k].startswith(base):
                        s[k] = s[k][len(base):]
        if scenes:
            row["scenes"] = scenes
        rows.append((pushed, row))
    rows.sort(key=lambda pr: pr[0])
    kept = [row for _, row in rows]
    head = {"schema": SCHEMA_RECEIPT, "host": doc.get("host"), "at": doc.get("at") or utc_now()}

    def encode(receipts: list) -> str:
        return json.dumps({**head, "receipts": receipts}, separators=(",", ":")) + "\n"

    text = encode(kept)
    while len(text.encode()) > limit and kept:
        over = len(text.encode()) - limit
        drop = max(1, over * len(kept) // max(1, len(text.encode())))
        kept = kept[drop:]
        text = encode(kept)
    return text


def command_publish(args) -> int:
    """FILE as ui-preview/HOST.json on cmuxterm-hq's reconciler-state/now-census (the broker's state_put)."""
    try:
        text = publish_doc(json.loads(Path(args.file).read_text()))
        lane_gh_call("state_put", {"name": "now-census", "files": {f"ui-preview/{args.host}.json": text}},
                     PUBLISH_SECONDS - 10, repo="manaflow-ai/cmuxterm-hq")
    except (OSError, ValueError, LookError) as err:
        print(f"ui-preview-worker: publish: {err}", file=sys.stderr)
        return 1
    return 0


# rolldown (bundle.mjs under touched.ts, the gallery's vite and its dev server) starts one worker thread per core in
# each process: 96 on a 128-core host. The unit's task cap (TasksMax counts threads) was hit 100 times on 2026-12-13
# with two galleries and a touched.ts run up; bundle.mjs died and every web look failed "touched.ts exited 1 ... at
# hostStylesheets". The worker runs about eight rolldown processes at once (two galleries' vite and dev server, their
# bundle.mjs and touched.ts children); rolldown as a whole gets a quarter of the cap, so one process a 32nd. The
# output is the same at 8 threads as at 96 (touched.ts --inputs 16: same JSON, 5.3 s against 5.5 s).
ROLLDOWN_THREAD_ENV = ("ROLLDOWN_WORKER_THREADS", "ROLLDOWN_MAX_BLOCKING_THREADS")
ROLLDOWN_SHARE_OF_TASKS = 32


def cgroup_pids_max(proc_cgroup: str = "/proc/self/cgroup", root: str = "/sys/fs/cgroup") -> int | None:
    """The smallest pids.max on this process's cgroup v2 path, its own group up to the root (a parent's cap binds
    too); None with no cap (macOS, cgroup v1, "max" all the way up)."""
    try:
        line = next(ln for ln in Path(proc_cgroup).read_text().splitlines() if ln.startswith("0::"))
    except (OSError, StopIteration):
        return None
    base = Path(root)
    group = base / line[3:].strip().lstrip("/")
    caps: list[int] = []
    while True:
        with _suppress():
            value = (group / "pids.max").read_text().strip()
            if value.isdigit():
                caps.append(int(value))
        if group == base or base not in group.parents:
            break
        group = group.parent
    return min(caps) if caps else None


def rolldown_threads(cpus: int | None, pids_max: int | None) -> int | None:
    """Worker threads for one rolldown process under a task cap of PIDS_MAX; None leaves rolldown's own default."""
    if not pids_max or not cpus:
        return None
    return max(2, min(cpus, pids_max // ROLLDOWN_SHARE_OF_TASKS))


def bound_rolldown_threads(environ=os.environ, cpus: int | None = None, pids_max: int | None = None) -> int | None:
    """The rolldown thread bound every child (touched.ts, the gallery's vite) inherits; a value the unit set wins."""
    n = rolldown_threads(cpus or os.cpu_count(), pids_max if pids_max is not None else cgroup_pids_max())
    if n is not None:
        for key in ROLLDOWN_THREAD_ENV:
            environ.setdefault(key, str(n))
    return n


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="command", required=True)
    for name in ("serve", "once"):
        p = sub.add_parser(name)
        p.add_argument("--state", required=True)
        p.add_argument("--public", help="the URL the looks are served at (serve: http://<tailnet ip>:PORT)")
        p.add_argument("--send", help="the command that hands the message to the recipient, {recipient} filled in, "
                                      "text on stdin (e.g. 'lane-gh send {recipient} -'); none: outbox/")
        p.add_argument("--publish-receipts", help="a command run after each receipt write, {file} and {host} "
                                                  "filled in")
        if name == "serve":
            p.add_argument("--bind")
            p.add_argument("--port", type=int, default=8765)
            p.add_argument("--no-warm", action="store_true")
            p.add_argument("--no-swift", action="store_true", help="a web-only worker (no display, no Xcode)")
            p.add_argument("--swift-peer", help="with --no-swift: the display Mac's serve URL (http://HOST:PORT) "
                                                "that shoots the Swift scenes (POST /shoot)")
            p.add_argument("--swift-pull", action="store_true",
                           help="with --no-swift: queue the Swift scenes for a display Mac's `pull` (GET /swift/next)")
            p.add_argument("--swift-reach", help="with --swift-pull: when no Mac has pulled lately, run this "
                                                 "command ({job}: the ask, base64 JSON) that runs `shoot` on a "
                                                 "standby display Mac; its last JSON stdout line is the answer")
            p.add_argument("--follow", action="store_true",
                           help="take requests from the lane-gh broker's push trigger (ui_preview_requests)")
        else:
            p.add_argument("request", nargs="?", default="-")
            p.add_argument("--keep-gallery", action="store_true")
    p = sub.add_parser("warm")
    p.add_argument("--state", required=True)
    p.add_argument("--no-web", action="store_true")
    p.add_argument("--no-swift", action="store_true")
    p = sub.add_parser("pull")
    p.add_argument("--state", required=True)
    p.add_argument("--from", dest="from_", required=True, help="the web workers' serve URLs, comma-separated")
    p.add_argument("--no-warm", action="store_true")
    p = sub.add_parser("shoot", help="one Swift ask (base64 JSON) shot here, answered as a JSON line")
    p.add_argument("--state", required=True)
    p.add_argument("--job", required=True)
    p = sub.add_parser("submit")
    p.add_argument("--to", required=True)
    p.add_argument("request", nargs="?", default="-")
    p = sub.add_parser("map", help="every UI file by the scene that shows it; the unmapped ones by name")
    p.add_argument("--tree", default=".")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("publish")
    p.add_argument("file")
    p.add_argument("host")
    args = ap.parse_args(argv)
    bound_rolldown_threads()
    return {"serve": command_serve, "once": command_once, "warm": command_warm, "submit": command_submit,
            "publish": command_publish, "pull": command_pull, "shoot": command_shoot,
            "map": command_map}[args.command](args)


if __name__ == "__main__":
    raise SystemExit(main())
