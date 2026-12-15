#!/usr/bin/env python3
"""Route a feat-cmux-next pull request to the cmux-next checks its change can break.

Every check in .github/workflows/cmux-next.yml has a tier, and a pull request
runs the tiers its changed files reach (docs/ci/cmux-next-tiers.md):

  checks      always: god files, concurrency, crash safety, string tables,
              script tests, package conventions (Linux, about a minute)
  generated   any change to the CmuxNext package, plans/cmux-next or a settings
              export: the generated action catalog, surfaces and inventory, the
              CI target graph and the settings exports are fresh (a mini; a
              stale file is fixed by a bot commit)
  native      Swift or app sources: the Release compile
  canary      changed CmuxNext Swift targets type-check on a warm mini; this
              is the pull-request gate for small package-only Swift diffs
  scheme      app host, Xcode project, webviews or other local packages: the
              Debug compile of the cmux app scheme
  swift       the CmuxNext test targets the change can affect, from the SwiftPM
              target graph (Packages/macOS/CmuxNext/ci-target-graph.json)
  daemon      the daemon, Rust core, FFI or control paths: the same-tree
              cmux-tui fetch and the live-daemon suites, routed from the crate
              graph of the binaries it fetches (scripts/ci/affected-jobs.json)
  fast_tier   the Mac half of the PR fast tier (scripts/cmux-next/fast-tier.json
              `swift` entries): one `swift build --build-tests` of the CmuxNext
              package and a few of its suites. Only a change to what that build
              or those suites read can change its result: a package target's
              sources, a file read by a test target that holds one of its suites
              (read from fast-tier.json and the target graph), its own registry,
              runner or package, or an input of every tier. The job builds no
              web bundles, so a change only to their sources, or to a file only
              other test targets read, leaves it off, as a daemon-only or
              app-host-only route (cmux-tui Rust, App/) does; swift test, the
              daemon and scheme tiers carry those.

An app FFI re-pin runs native and the fast tier's HandlerCoverageTests only: its diff is only the
pin in app-ffi-pin.json and the checksum line of Package.swift's loader block, and that release's source commit has
HEAD's FFI sources (pure_ffi_repin, read with `--base-rev`). The app compile is its compile verdict, with the Mac Release
compile as the fallback when the build fleet gives none; "Check the app FFI pin" (checks) proves the pin.
HandlerCoverageTests binds the app actions against that pin so a catalog-only addition cannot trap at launch.

A change to .github/workflows/cmux-next.yml runs every tier, unless `--base-rev`
names the base and the change leaves every job a Mac job runs or needs as it was
(`on:` paths, a Linux-only job): then it is a CI-only file, like the rest of
.github/workflows. A changed job that never runs on a pull request adds no tier, and a
changed Mac job WORKFLOW_JOB_TIERS lists runs only its own tiers. When the base workflow
cannot be read or parsed, every tier runs.

A pull request a running app takes live is hot-only (hot_only_layers): each changed file is a web bundle
source or daemon Rust that scripts/cmux-next/hot-apply.py swaps in (live_apply.py's web-live and daemon kinds,
less Rust the app links or bundles, the web ABI and files a Swift test reads), or a file that reaches no app
tier by itself. It runs no app compile or package test tier: ci-web, the cargo jobs, the signed tree publish,
hot-verify and the daemon tier check it. `hot_only` and `hot_layers` say so.

Pushes, dispatches and pull requests labeled `full-ci` run every tier (under `full-ci`, the app
compile tiers native and mac_release only when the diff reaches them: full_ci_app_compile). The
workflow runs the tiers picked here on every same-repository pull request; a
fork pull request runs the heavier Mac tiers only with `full-ci`. A changed file this script cannot place selects every
tier, so an unknown input never skips a check.

Usage: cmux_next_route.py --event NAME [--changed-files FILE] [--labels a,b]
       [--base-rev REV] [--github-output FILE] [--summary FILE]
"""

from __future__ import annotations

import argparse
import fnmatch
import functools
import importlib.util
import json
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from select_package_tests import input_prefixes, package_dirs, under  # noqa: E402
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
import cmux_next_rust_inputs as rust_inputs  # noqa: E402
from cmux_next_rust_inputs import (  # noqa: E402,F401 - re-exported: callers and tests read them here
    APP_FFI_CRATE, APP_PROJECT, CARGO_PATH, CARGO_WORKSPACE_DEP, CMUX_TUI, PHASE_INPUT, _scheme_phase_rust_inputs,
)

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = "Packages/macOS/CmuxNext/"
GRAPH = PACKAGE + "ci-target-graph.json"
TREE_INPUTS = "scripts/cmux-next/cmux-tui-tree-inputs.txt"

# Inputs of every package test: the manifest, the graph, the test runner and
# the workflow. A change selects every tier.
FULL_INPUTS = (
    PACKAGE + "Package.swift",
    # The app FFI pin Package.swift reads at manifest time (scripts/ci/app_ffi_pin.py): a re-pin changes it alone.
    PACKAGE + "app-ffi-pin.json",
    PACKAGE + "Package.resolved",
    GRAPH,
    ".github/workflows/cmux-next.yml",
    "scripts/ci/cmux_next_route.py",
    "scripts/ci/cmux_next_rust_inputs.py",
    "scripts/ci/select_package_tests.py",
    "scripts/cmux-next/ci-target-graph.py",
    "scripts/cmux-next/swift-test-with-hang-sampler.sh",
    # Which suites run in which test process, for every target (#26809).
    "scripts/cmux-next/main-thread-heavy-suites.py",
    "scripts/cmux-next/swift-test-shards.py",
    "scripts/cmux-next/compile-string-catalogs.sh",
    "scripts/select-ci-xcode.sh",
    "scripts/ci/xcode-pins.txt",
    ".xcode-version",
)

# The binary pins NEXT vendors: GhosttyNextKit's checksum and CEF's manifest.
# A bump changes code no app diff shows (classic's #19672 passed on macOS 26
# and crashed on macOS 27), so it runs every tier and swift test on its PR.
VENDORED_PINS = (
    "Packages/Shared/CmuxGhosttyKit/Package.swift",
    "scripts/cmux-next/cef-manifest.json",
)

# The live-daemon suites (they skip without the same-tree cmux-tui) test these
# targets and everything they depend on.
LIVE_DAEMON_SUBJECTS = ("CmuxNextDaemon", "CmuxNextMobile")
# Control forwards CLI verbs to cmux-tui: its own sources reach the daemon.
DAEMON_DIRECT_TARGETS = ("CmuxNextControl", "CmuxNextDaemonTests", "CmuxNextMobileTests", "CmuxNextControlTests")
# The daemon tier is cmux-next.yml's daemon-test job, routed from the crate graph through the map the cmux-tui jobs
# share (scripts/ci/affected-jobs.json, scripts/ci/affected_jobs.py): the crates of the binaries it fetches
# (`pin-cmux-tui.sh fetch`) and every crate and file they reach, the tree build's recipe, and its own scripts and
# suites. `affected_jobs.py check` fails when the job runs a script, or the tree key holds an input, that is not one
# of them, or when this workflow's paths miss one.
AFFECTED_JOBS_MAP = "scripts/ci/affected-jobs.json"
DAEMON_JOB = "daemon-test"


def _daemon_map_inputs(root: Path) -> tuple[str, ...]:
    """The map's daemon-test inputs, read from ROOT; beside this file when ROOT lacks it (the routing replay copies
    the base's router and map out of git into one directory: cmux_next_route_replay.py load_router)."""
    path = root / AFFECTED_JOBS_MAP
    if not path.is_file():
        path = Path(__file__).resolve().parent / Path(AFFECTED_JOBS_MAP).name
    data = json.loads(path.read_text(encoding="utf-8"))
    for entry in data["workflows"].values():
        if DAEMON_JOB in entry["jobs"]:
            return tuple(entry.get("inputs", [])) + tuple(entry["jobs"][DAEMON_JOB].get("inputs", []))
    raise SystemExit(f"cmux_next_route: {AFFECTED_JOBS_MAP} lists no {DAEMON_JOB}")


# The daemon-test job's own files (its scripts, the suites its filter names): the map's, read once.
DAEMON_PATHS = tuple(path for path in _daemon_map_inputs(ROOT) if not path.endswith("/"))

# The Mac fast tier's own registry and runner (fast-tier.py reads fast-tier.json and quarantine.json).
NO_FAST_TIER_REASON = "(no Mac fast tier)"
FAST_TIER_INPUTS = (
    "scripts/cmux-next/fast-tier.py",
    "scripts/cmux-next/fast-tier.json",
    "scripts/cmux-next/quarantine.json",
    "scripts/cmux-next/fast-tier-cache-key.sh",
)

# Scripts the swift test job runs before the package tests.
SWIFT_JOB_INPUTS = (
    "scripts/cmux-next/bundle-server-helper.sh",
    "scripts/sign-cmux-bundle-helpers.sh",
    "scripts/cmux-next/check-app-personalities.sh",
    "scripts/cmux-next/check-app-ffi-pin.sh",
    "scripts/cmux-next/tests/bundle-server-helper.test.sh",
    "scripts/cmux-next/tests/sign-cmux-bundle-helpers.test.sh",
    "tests/test_check_app_personalities.sh",
    ".github/actions/setup-cmux-tui-rust/",
    ".github/actions/runner-cargo-home/",
    # The warm target dir the sidebar layout reducer's cargo test sources on a self-hosted Mac (#66891).
    "scripts/ci/fleet-rust-cache.sh",
    # check-app-ffi-pin.sh's sources (the pinned CCmuxAppFFI release) and the
    # sidebar layout reducer's cargo test.
    "cmux-tui/crates/cmux-app-ffi/",
    "cmux-tui/crates/cmux-focus-core/",
    "cmux-tui/crates/cmux-cloud-start-core/",
    "cmux-tui/crates/cmux-tab-discard/",
    "cmux-tui/crates/cmux-browser-rules/",
    "cmux-tui/crates/cmux-app-closed-tabs/",
    "cmux-tui/crates/cmux-app-workspace-creation/",
    "cmux-tui/crates/cmux-cloud-config/",
    "cmux-tui/crates/cmux-cloud-environment/",
    "cmux-tui/crates/cmux-build-space/",
    "cmux-tui/crates/cmux-cloud-handlers/",
    "cmux-tui/crates/cmux-cloud-machine/",
    "cmux-tui/crates/cmux-cloud-tasks/",
    "cmux-tui/crates/cmux-cookie-sync/",
    "cmux-tui/crates/cmux-daemon-conn-core/",
    "cmux-tui/crates/cmux-daemon-launch-core/",
    "cmux-tui/crates/cmux-update-prewarm-core/",
    "cmux-tui/crates/cmux-health-core/",
    "cmux-tui/crates/cmux-launch-draft/",
    "cmux-tui/crates/cmux-sign-clone-sweep/",
    "cmux-tui/crates/cmux-launch-image/",
    "cmux-tui/crates/cmux-pane-pictures/",
    "cmux-tui/crates/cmux-design-core/",
    "cmux-tui/crates/cmux-chat-markdown/",
    "cmux-tui/crates/cmux-acpmux-remote-wire/",
    "cmux-tui/crates/cmux-screenshots/",
    "cmux-tui/crates/cmux-screen-stream/",
    "cmux-tui/crates/cmux-local-auth/",
    "cmux-tui/crates/cmux-imessage/",
    "cmux-tui/crates/cmux-layout-reducer/",
    "cmux-tui/crates/cmux-layout-reducer-ffi/",
    "cmux-tui/crates/cmux-rd-core/",
    "cmux-tui/crates/cmux-rd-proto/",
    "cmux-tui/crates/cmux-rd-ffi/",
    # The SDK's C ABI (the app's daemon client). The SDK it wraps (cmux-tui/bindings/rust/)
    # reaches the app only through the pinned FFI release, whose repin routes the Swift jobs.
    "cmux-tui/crates/cmux-sdk-ffi/",
    # CmuxNextAgentPane's relay policy tables are generated from it at build time (AgentPanePolicyPlugin).
    "cmux-tui/crates/cmux-agent-pane-policy/policy.json",
    "scripts/cmux-next/gen-agent-pane-policy-swift.py",
    # CmuxNextWindowRules' FFI wire types are generated from its Rust source at build time
    # (WindowRulesWireTypesPlugin), so a Rust type edit changes the Swift build without a repin.
    "cmux-tui/crates/cmux-window-rules/src/",
    # CmuxNextHomeEngine's rule wire types likewise (HomeRulesWireTypesPlugin, home_rules.json).
    "cmux-tui/crates/cmux-home-rules/src/",
    "cmux-tui/bindings/codegen/swift_ffi/",
    "cmux-tui/rust-toolchain.toml",
    "scripts/cmux-next/build-app-ffi.sh",
)

# Keep the per-PR route narrow. App-host, manifest, resource and toolchain edits
# are covered by the batch Release cadence and the base-push backstop.
CANARY_SWIFT_PREFIXES = (
    PACKAGE + "Sources/",
)

GENERATED_INPUTS = (
    PACKAGE,
    "plans/cmux-next/",
    "scripts/cmux-next/regenerate-action-contracts.sh",
    "scripts/cmux-next/check-action-surfaces.sh",
    "scripts/cmux-next/judge-action-exports.sh",
    # The settings exports (regenerate-settings-exports.sh; the generated
    # files job exports them fresh and compares). The CmuxNextSettings sources
    # and the export tests are under PACKAGE.
    # (The defaults snapshot and defaults_guard.py are checked on Linux.)
    "schemas/settings/settings-schema.json",
    "docs/mdm/",
    "scripts/cmux-next/regenerate-settings-exports.sh",
    "scripts/cmux-next/check-settings-exports.sh",
    "scripts/cmux-next/settings-exports.txt",
)

# Under PACKAGE, the generated files job's verdict reads only the generators' own inputs: the action exports
# are judged against the CmuxNextActionsTests closure (scripts/cmux-next/action_export_inputs.py, the set
# judge-action-exports.sh keys and judges a stale export by), and the settings exports are re-exported only when
# the source stamp's files change (check-settings-exports.sh, defaults_guard.py SETTINGS_SOURCE_DIR and
# SETTINGS_EXPORTER_FILES). A pull request that changes neither gets the base's verdict there, which the base push
# run already reports; on 2026-11-21 06-16Z 104 of 290 pull request runs of the job (3,921 runner-minutes, 35%)
# changed no such path. Leo: "CI runner-minutes per merged PR drop 10x ... by skipping jobs whose result is
# predictable".
ACTION_EXPORT_INPUTS = "scripts/cmux-next/action_export_inputs.py"
SETTINGS_EXPORT_INPUTS = (
    PACKAGE + "Sources/CmuxNextSettings/",
    PACKAGE + "Sources/CmuxNextSettingsExport/",
    PACKAGE + "Tests/CmuxNextSettingsTests/ManagedPreferencesManifestTests.swift",
    PACKAGE + "Tests/CmuxNextSettingsTests/SettingsSchemaExportTests.swift",
)
NO_GENERATOR_INPUT_REASON = "(no generator input)"

# The PR's Mac Release compile (check-release-compile.sh) builds the CmuxNext package, scheme
# CmuxNextApp, with xcodebuild: not the Xcode app target (App/, Resources/, cmux.xcodeproj and its
# build phases are the scheme compile's). The fleet Release compile check (cmux-next/compile)
# builds the same package sources with SwiftPM and compiles its string catalogs. What
# only xcodebuild sees: how it resolves the package graph (every local package's Package.swift and
# Package.resolved), actool on package asset catalogs, package plists, xcconfigs and entitlements,
# and the Xcode pin and the compile scripts. A same-repository pull request runs the Mac Release
# compile only when it changes one of these. Xcode's own Swift (26.6) against the check's
# toolchain, -O codegen and tests are caught after the merge by the base push's Mac Release
# compile.
MAC_RELEASE_INPUTS = (
    "Packages/*/Package.swift", "Packages/*/Package.resolved", "Packages/*.xcassets/*",
    # The app FFI pin that Packages/macOS/CmuxNext/Package.swift reads: which binary xcodebuild links.
    "Packages/macOS/CmuxNext/app-ffi-pin.json",
    "Packages/*.plist", "Packages/*.xcconfig", "Packages/*.entitlements",
    # check-release-compile.sh and what it sources or runs. (scripts/ci/ files are CI-only: the
    # router sends them to the Linux CI tests, never to a Mac tier, before and after this.)
    "scripts/cmux-next/check-release-compile.sh", "scripts/cmux-next/release-derived-data-path.sh",
    "scripts/cmux-next/lib/*", "scripts/cmux-next/stale-pcm-retry-needed.sh",
    "scripts/cmux-next/clear-stale-scheme-build-state.sh",
    "scripts/select-ci-xcode.sh", ".xcode-version",
)


# What scripts/cmux-next/build-cef-shim.sh compiles against the pinned Chromium engine: the CEF shim's Objective-C++
# and headers, the C header Swift shares with it, the pin and the build script. No Swift compile reads them (SwiftPM
# and xcodebuild see only the header, as a resource), so the build fleet's app compile passes on a shim that does not
# compile: #66874 (2026-11-29) merged with that check green and every nightly from 17:41Z to 19:59Z failed on
# shim_history_actor.mm (docs/ci/cmux-next-workflow-notes/2026-11-29-cef-shim-pr-compile.md). A same-repository
# pull request that changes one runs the Mac Release compile, whose shim steps compile them, whatever the fleet said.
CEF_SHIM_INPUTS = (
    "Packages/macOS/CmuxNext/CEFShim/src/*",
    "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/*",
    "scripts/cmux-next/build-cef-shim.sh", "scripts/cmux-next/cef-manifest.json",
)


def cef_shim_input(path: str) -> bool:
    return any(fnmatch.fnmatch(path, pattern) for pattern in CEF_SHIM_INPUTS)


def mac_release_input(path: str) -> bool:
    return any(fnmatch.fnmatch(path, pattern) for pattern in MAC_RELEASE_INPUTS)


# The path classes of the original routing: these never need a Mac.
WEB_ONLY = (
    "web/*", "workers/*", "config/vite-plus/*", "docs/*", "design/*", "plans/*",
    "*.md", "*.mdx", "*.txt", "README", "README.*", "package.json", "bun.lock",
    "biome.json", "bunfig.toml", ".npmrc", ".vercelignore", "vercel.json",
)
WEBVIEW = (
    "webviews/*", "Resources/markdown-viewer/webviews-app/*",
    "scripts/build-webviews-app.sh", "scripts/check-webviews-react-compiler.mjs",
)

# The web bundles are build output since cx-vn5 (scripts/cmux-next/build-web-bundles.sh
# runs before every package build). A change to what they are built from changes the
# app the scheme and Release compiles build (`native`), but no swift test suite: the
# targets that ship them take them as `.copy` resources (or one processed .js), which
# no source edit can break, and their suites load fixture pages (AgentPaneView with a
# temporary index.html, loadHTMLString, a scratch page root), never a built page's
# content; the app suites that open a real page assert only the native side
# (DebugSettingsHangWatchTests runs with or without the built page). A bundle source a
# test does read, such as the dev server's entries (PageDevServerTests) or a shared
# fixture (webviews/test/fixtures/new-tab-intents.json), selects that test through the
# graph's reads, like any other file. ci-web type-checks, lints, tests and builds the
# bundles on Linux, as it does for every webviews change that touches nothing else.
BUNDLE_INPUTS = (
    "webviews/src/*", "webviews/scripts/*", "webviews/package.json", "webviews/bun.lock",
    "webviews/reactCompiler.mjs", "webviews/vite.config.ts", "schemas/settings/*",
    # The feature tips' source (webviews/scripts/pages/gen-feature-tips.mjs).
    "release-notes/next/highlights/*",
    "Resources/markdown-viewer/marked.min.js",
    "scripts/build-webviews-app.sh", "scripts/check-webviews-bun-version.sh",
    "scripts/webviews_bun_version.py",
    "scripts/cmux-next/build-agent-pane-web.sh", "scripts/cmux-next/build-pages-web.sh",
    "scripts/cmux-next/build-agent-activity-web.sh",
    "scripts/cmux-next/build-optchat-inspector-web.sh",
    "scripts/cmux-next/build-web-bundles.sh", "scripts/cmux-next/web-bundle-key.py",
    # The Node pin the bundles build on (web-bundle-key.py INPUTS).
    ".node-version",
    # Files outside webviews/ that webviews sources import (web-bundle-key.py --inputs;
    # tests/test_web_bundle_key_inputs.sh keeps this list complete).
    "web/data/model-catalog/*", "Resources/markdown-viewer/viewer-navigation.js", "config/vite-plus/*",
    "schemas/sync-motion/*", "schemas/agent-pane/*",
    # The layout grid the transcript imports (src/agent-session/acpmux/transcriptGrid.ts).
    "schemas/layout-grid/layout-grid.json",
    # The cloud catalog's wire types the Cloud page imports (src/pages/cloud/ops.ts).
    "clients/ts/cloud/src/generated.ts",
    # The upstream-error vocabulary the failure card imports (src/agent-session/acpmux/failureCopy.ts, #62023).
    "web/services/upstreamError.ts",
    "schemas/type-scale/type-scale.json",
    # The design scale the shared tooltip tokens import (src/ui/tooltipTokens.ts).
    "schemas/design-scale/design-scale.json",
    # The theme slots the slot registry imports (src/slots/registry.ts).
    "schemas/theme/slots.json",
    # The layout-motion contract the motion judge imports (src/layout/motionContract.ts).
    "schemas/layout-motion/contract.json",
    # The transcript look the transcript imports (src/agent-session/acpmux/conversation/transcriptLook.ts).
    "schemas/transcript-look/transcript-look.json",
    # The composer status peek pin the agent pane imports (src/agent-session/acpmux/peekPin.ts).
    "schemas/composer-status/peek-pin.json",
    # The gallery index and looks the Customize checklist imports (src/pages/settings/customizeLooks.ts).
    "examples/gallery/gallery.json", "examples/looks/*",
    # The setups the Make cmux Yours setups shelf imports (src/pages/onboarding/setupShelf.ts).
    "examples/setups/*/cmux-setup.json",
    # The key styles the key presentation imports (src/ui/keyStyle.ts).
    "schemas/keymap/key-styles.json",
    # The overlay surface roles the shared surface imports (src/ui/surface/Surface.tsx).
    "schemas/surface-roles/surface-roles.json",
    # The scene type scale the scene app imports (src/apps/scene/sceneStyle.ts).
    "schemas/type-scale/scene-type.json",
    # The Cloud page's declaration the confirm count reads (src/agent-session/acpmux/cloudErgonomics/confirms.ts).
    "Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift",
    # The peek pin the composer status imports (src/agent-session/acpmux/peekPin.ts).
    "schemas/composer-status/peek-pin.json",
    # The upstream-error copy the agent pane's failure card imports (src/agent-session/acpmux/failureCopy.ts).
    "web/services/upstreamError.ts",
    # The theme sides the Settings theme page imports (src/pages/settings/themeSides.ts).
    "schemas/theme/theme-sides.json",
)
BUNDLE_TARGETS = ("CmuxNextAgentPane", "CmuxNextPages", "CmuxNextAgentActivity")
BUNDLE_SWIFT_TEST_REASON = "(no swift test suite reads a built bundle; only the tests that read this file run)"
# Committed web bundles that ci-web rebuilds and compares (`--check`) on every pull request,
# and that the app takes as a `.copy` resource: a change to them needs no compile.
CHECKED_WEB_BUNDLES = (
    PACKAGE + "Sources/CmuxNextAgentPane/Resources/agent-pane/*",
)

# CI-only files: workflows, CI scripts, the router and gh-merge-green, the warm-sources table
# (tests/test_ci_warm_sources.py), and their tests. actionlint and the CI unit tests (ci.yml's
# guards) and the routing replay (the checks job) cover them on Linux, and `gh-merge-green
# --revert` undoes one in a command.
# Top-level paths no Mac compile reads: the Cloud VM image (images/), Go and Bun services, the
# agent and review-bot configs. Nothing in cmux.xcodeproj, a Package.swift or a scripts/ build script
# names them (test_no_app_input_is_named_by_a_build_input keeps that true), so a change to one runs no
# Release or scheme compile: #29013 (images/cmux-vm/inputs.lock.json) waited 80 minutes on a fleet
# Release compile its diff could not change. A test target that reads one still runs (consumed()).
NO_APP_INPUT = (
    "images/*", "services/*", "vault/*", "agent-chat/*", "markdown-obsidian-parity/*",
    "tests_v2/*", ".agents/*", ".claude/*", ".codex/*", ".greptile/*", ".coderabbit.yaml",
    # Script directories under scripts/cmux-next/ that only a workflow or a person runs, and that
    # import nothing of the app's and nothing of the app's imports: the classic -> NEXT migration CLI
    # (classic-migration-staging.yml runs it with bun), the proxy demo, the team VM spike and the Mac
    # screen remote-desktop rig. #40575 (classic-migrate and its workflow) waited on cmux-next/compile.
    "scripts/cmux-next/classic-migrate/*", "scripts/cmux-next/proxy-demo/*",
    "scripts/cmux-next/team-vm-spike/*", "scripts/cmux-next/mac-screen-rd-rig/*",
)


def no_app_input(path: str) -> bool:
    return any(fnmatch.fnmatch(path, pattern) for pattern in NO_APP_INPUT)


CI_ONLY = (
    ".github/workflows/*", ".github/warm-sources.json", ".github/checkout-lean.json", "scripts/ci/*", "scripts/gh-merge-green",
    "tests/test_cmux_next_route.py", "tests/test_cmux_next_route_replay.py",
    "tests/test_cmux_next_checks_workflow.py", "tests/test_gh_merge_green*.py",
    "tests/test_base_red_excuse.py", "tests/test_test_reds.py", "tests/fixtures/test_reds/*", "tests/test_ci_*.py",
    # The unrecognized-selector lint: cmux-next-crash-class.yml runs it on Linux, and its fleet step
    # wrapper only reads the table. No compile reads any of the three (#29032 changed only the table
    # and waited on the fleet Release compile).
    "scripts/cmux-next/objc-selector-table.json", "scripts/cmux-next/check-objc-selectors.py",
    "scripts/cmux-next/check-objc-selectors.sh",
    # Inputs of the checks job's own tests that no build reads (cmux-next.yml admits them on pull requests for
    # those tests: tests/test_ci_workflow_paths_cover_inputs.py). CI tables outside .github/workflows, and the
    # developer and test tooling scripts/ci/product_input_identity.py also counts as non-product: git hooks and
    # merge drivers, web lints, the CEF embedder fleet step, the tagged-app launcher, the TestFlight notes step
    # that runs after upload. A Mac tier that reads one still runs (consumed()).
    ".github/github-token-budget.json", ".github/runners.json",
    "scripts/install-git-hooks.sh", "scripts/merge-cargo-lock.py", "scripts/merge-pbxproj.py", "scripts/merge-xcstrings.py",
    "scripts/web-lint.sh", "scripts/web_lint_prepush.py", "scripts/lib/reload-shim.test.mjs",
    "scripts/cef/test-embedder-step.sh", "scripts/cef/tests/test-embedder-step.test.sh",
    "scripts/launch-tagged-automation.sh", "cmux-next-ios/scripts/set-test-notes.sh",
)
# Files the app build or its packaging reads that the patterns above would route by their name to a Linux
# tier: an app resource (THIRD_PARTY_LICENSES.md, *.md), a build phase's input list or helper
# (cmux-tui-tree-inputs.txt, daemon-capabilities.json, scripts/ci/*), the GhosttyKit checksums the download checks (*.txt), the CEF
# license the app ships (*.txt), and the scripts/ci helpers reload.sh and the signing scripts run. A change to
# one runs the app compiles. tests/test_cmux_next_route.py's test_native_script_inputs_run_the_app_compiles
# walks the Xcode project's build phases and the build and packaging scripts, and every script those run or
# source, and fails on a file they read that routes elsewhere or that cmux-next.yml's push or pull_request
# paths miss.
NATIVE_SCRIPT_INPUTS = (
    "THIRD_PARTY_LICENSES.md",
    "scripts/ghosttykit-checksums.txt",
    "scripts/cmux-next/cmux-tui-tree-inputs.txt",
    "scripts/cmux-next/cef-license/LICENSE.txt",
    "scripts/ci/macho_minos.py", "scripts/ci/macos-floor/swift-exports-14.bin", "scripts/ci/macos-floor/swift-exports-15.bin", "scripts/ci/cmux_tui_tree_key.py",
    "scripts/ci/lib/signing-runtime-guard.sh", "scripts/ci/signing-keychain.sh",
    # scripts/live-code/seed.sh runs seed_derived_data.py, which reads these two: the app build reads them.
    "scripts/ci/seed_derived_data.py", "scripts/ci/owned_build_state.py", "scripts/ci/r2-cache.sh",
    # reload.sh builds through run-xcodebuild-with-diagnostics.sh, which sources github-egress-direct.sh for the
    # package fetches xcodebuild resolves before it builds, and swiftpm-binary-module-guard.sh (fetch retries).
    "scripts/ci/run-xcodebuild-with-diagnostics.sh", "scripts/ci/github-egress-direct.sh", "scripts/ci/swiftpm-binary-module-guard.sh",
    "scripts/ci/nightly_version.py", "scripts/ci/swift_incremental_diagnostics.py",
    # The job deadline pin-cmux-tui.sh sources for its rate-limit waits (#67214).
    "scripts/ci/job_deadline.sh",
    # The app's daemon capability list, which a build phase checks the bundled daemon against (also a
    # daemon input), and the Rust cache helper the Chief build phase runs.
    "plans/cmux-next/daemon-capabilities.json", "scripts/ci/fleet-rust-cache.sh",
    # The Screen Sharing helper identity check sign-cmux-bundle.sh runs, and the stall bound
    # ensure-cef.sh wraps its CEF download in.
    "scripts/ci/check-screen-share-identity.sh", "scripts/ci/timeout.sh",
    # The LAN cache fetch download-prebuilt-ghosttykit.sh tries before GitHub (#57515).
    "scripts/ci/lan_cache_fetch.py",
    # zig-fetch-all.sh seeds the Ghostty build from these locked archives and download helpers.
    "scripts/ci/seed-zig-package-archives.sh", "scripts/ci/zig-packages.lock",
    "scripts/ci/zig-packages-r2.sh", "scripts/ci/github-release-download.sh",
    "scripts/ci/github_release_asset.py",
    # swiftpm-seed.sh runs this before resolving the app's binary artifacts.
    "scripts/ci/swiftpm_prefetch_binary_artifacts.py",
    # build-screen-sharing-helper.sh reads the helper's release (and its machine channel) to bundle it.
    "scripts/ci/screen_sharing_helper_release.py", "scripts/ci/cmux-machine-channel.py",
)
# The CI files that route themselves (the router reads them; the replay checks them).
CI_SELF = (".github/workflows/cmux-next.yml", "scripts/ci/cmux_next_route.py", "scripts/ci/cmux_next_rust_inputs.py",
           "scripts/ci/select_package_tests.py")

# These suites already have dedicated workflow steps after the broad package
# pass. Running them in the priority shard would execute the same coverage
# twice and make the job more likely to hit its total deadline.
ISOLATED_PRIORITY_SUITES = frozenset((
    "CmuxNextControlTests", "BranchStateResourcesTests", "CLISurfaceParityTests",
))

# The priority shard only reorders: the broad pass skips its suites and would run them anyway. Past
# this many suites its regex stalls swift-testing's filter (cmux#27236's 378 suites, a 9.7 KB
# `.*(A|B|...)\.`, sat 1500 s in Configuration.TestFilter.apply before any test ran, and the broad
# pass's matching `--skip` stalled the same way), so a diff that wide gets no priority shard.
MAX_PRIORITY_SUITES = 40
# The fleet step takes its env under 1024 bytes (2026-12-06-pr-swift-suites.md); the filter keeps to this.
MAX_PRIORITY_FILTER_BYTES = 1000


def web_fast(path: str) -> bool:
    """Web sources, their checked bundles, docs: ci-web and the checks job cover them all."""
    if path in NATIVE_SCRIPT_INPUTS:
        return False
    if any(fnmatch.fnmatch(path, pattern) for pattern in WEBVIEW + CHECKED_WEB_BUNDLES):
        return True
    if no_app_input(path):
        return True
    return any(fnmatch.fnmatch(path, pattern) for pattern in WEB_ONLY) and not path.startswith(PACKAGE)


def ci_only(path: str) -> bool:
    return path not in NATIVE_SCRIPT_INPUTS and any(fnmatch.fnmatch(path, pattern) for pattern in CI_ONLY)


# The Python test registry. A tests/test_*.py file whose lane there is linux-guard runs only on
# Linux (scripts/ci/run_python_test_lane.py; the macOS lanes are ci-macos.yml's), so a change to it
# needs no Mac tier unless a Mac tier reads it (consumed()). Its lane is read from the registry,
# never from a list here: a file moved to a macOS lane routes to the Mac tiers again. No cmux-next
# Mac tier reads the registry itself.
REGISTRY = "tests/test-execution.toml"
# The registry's area fragments (scripts/ci/test_execution_registry.py), which replaced REGISTRY.
REGISTRY_FRAGMENT = re.compile(r"tests/test-execution\.d/[^/]+\.toml")
LINUX_LANE = "linux-guard"


def linux_guard_tests(root: Path) -> frozenset[str]:
    """The registry's linux-guard test files; none when it or its reader cannot be read, so they keep their tiers."""
    try:
        from test_execution_registry import load_tree  # noqa: PLC0415 - a copied router may come without it
        entries = load_tree(root)
    except (ImportError, OSError, ValueError, SyntaxError):
        return frozenset()
    return frozenset(str(entry.get("path")) for entry in entries
                     if entry.get("lane") == LINUX_LANE and fnmatch.fnmatch(str(entry.get("path")), "tests/test_*.py"))


def linux_only_test(path: str, linux_tests: frozenset[str]) -> bool:
    registry = path == REGISTRY or REGISTRY_FRAGMENT.fullmatch(path) is not None
    return path in linux_tests or (registry and bool(linux_tests))


# A test target's "reads" (ci-target-graph.py) are the repository paths its sources name in string
# literals. A literal built by interpolation counts up to its first `\(`, so a helper such as
# `planURL(_ name:)` returning "plans/cmux-next/\(name)" makes the whole of plans/cmux-next/ a read,
# and every design note there then ran swift test and the generated files job (#28326: one
# sidebar-owner.md edit queued both Mac jobs). A doc under such a directory read is read only when a
# string literal in the target names it, or names the directory itself (a test that lists it).
UNREAD_DOC_REASON = "(no Mac tier)"
DOC_SUFFIXES = (".md", ".mdx", ".html", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg")
STRING_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
GENERATED_OUTPUTS = "scripts/cmux-next/generated_outputs.py"


@functools.lru_cache(maxsize=None)
def source_literals(directory: Path) -> frozenset[str] | None:
    """The string literals of a target's Swift sources, comment lines left out; None when unreadable."""
    try:
        sources = sorted(directory.rglob("*.swift"))
        if not sources:
            return None
        found: set[str] = set()
        for source in sources:
            for line in source.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith(("//", "/*", "*")):
                    continue
                found.update(STRING_LITERAL.findall(line))
        return frozenset(found)
    except (OSError, UnicodeDecodeError):
        return None


@functools.lru_cache(maxsize=None)
def generated_output(root: Path, path: str) -> bool:
    """Whether a generator writes `path` (generated_outputs.py OUTPUTS); True when that cannot be read."""
    try:
        spec = importlib.util.spec_from_file_location("cmux_next_generated_outputs", root / GENERATED_OUTPUTS)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module.output_of(path) is not None
    except (OSError, ImportError, AttributeError, SyntaxError, SystemExit):
        return True


def action_export_closure(root: Path) -> tuple[str, ...] | None:
    """The action exports' inputs (action_export_inputs.py on this tree's target graph); None when either cannot be
    read, so every PACKAGE path counts."""
    if ("actions", root) not in _READ:
        try:
            spec = importlib.util.spec_from_file_location("cmux_next_action_export_inputs", root / ACTION_EXPORT_INPUTS)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            _READ["actions", root] = tuple(module.inputs(load_graph(root)))
        except (OSError, ImportError, AttributeError, SyntaxError, SystemExit, ValueError, KeyError, TypeError):
            _READ["actions", root] = None
    return _READ["actions", root]


def generator_input(root: Path, path: str) -> bool:
    """Whether the generated files job's verdict reads `path` (GENERATED_INPUTS, narrowed under PACKAGE)."""
    if not matches(path, PACKAGE):
        return any(matches(path, prefix) for prefix in GENERATED_INPUTS)
    closure = action_export_closure(root)
    if closure is None:
        return True
    return any(matches(path, prefix) for prefix in closure + SETTINGS_EXPORT_INPUTS) or generated_output(root, path)


def names(literal: str, name: str) -> bool:
    return literal == name or literal.endswith("/" + name)


def unread_doc(root: Path, graph: dict, path: str, tree_inputs: list[str]) -> bool:
    """A doc (web_fast, a DOC_SUFFIXES file outside Packages/) that test targets read only through a
    directory read whose sources never name it: no Mac tier reads it. A doc no directory read covers
    routes as before."""
    if not path.endswith(DOC_SUFFIXES) or not web_fast(path) or path.startswith("Packages/"):
        return False
    if path in FULL_INPUTS or path in DAEMON_PATHS or path in VENDORED_PINS:
        return False
    if any(matches(path, p) for p in SWIFT_JOB_INPUTS + tuple(tree_inputs)):
        return False
    if any(matches(path, p) for p in GENERATED_INPUTS if not p.endswith("/")) or generated_output(root, path):
        return False
    covered = False
    for target in graph["targets"].values():
        for read in target.get("reads", []):
            if read == path or ("*" in read and matches(path, read)):
                return False
            if not (read.endswith("/") and under(path, read)):
                continue
            covered = True
            literals = source_literals(root / target["path"]) if target.get("path") else None
            if literals is None:
                return False
            directory = read.rstrip("/")
            relative, base = path[len(read):], path.rsplit("/", 1)[-1]
            if any(names(lit, relative) or names(lit, base) or names(lit.rstrip("/"), directory) for lit in literals):
                return False
    return covered


def consumed(path: str, tree_inputs: list[str], read) -> bool:
    """A Mac tier reads this file (a toolchain pin, a job script, a daemon or tree input, a
    generated-file input or a test fixture), whatever its name looks like."""
    if path in FULL_INPUTS and path not in CI_SELF:
        return True
    if path in DAEMON_PATHS or path in FAST_TIER_INPUTS or any(matches(path, p) for p in SWIFT_JOB_INPUTS + tuple(tree_inputs)):
        return True
    if any(matches(path, p) for p in GENERATED_INPUTS) and not any(fnmatch.fnmatch(path, b) for b in CHECKED_WEB_BUNDLES):
        return True
    return read(path)


@dataclass
class Route:
    full: bool = False
    native: bool = False
    swift_canary: bool = False
    # Any .swift file under the CmuxNext package (Sources or Tests): the PR runs the Release compile.
    cmuxnext_swift: bool = False
    # An input only the Mac Release compile sees changed (MAC_RELEASE_INPUTS): a same-repository
    # pull request runs it. Every tier sets it.
    mac_release: bool = False
    # A CEF shim compile input changed (CEF_SHIM_INPUTS): the pull request's Mac Release compile runs for its shim
    # steps even when the build fleet compiled the head. Pull requests only: the push run is as it was.
    cef_shim: bool = False
    webview: bool = False
    scheme: bool = False
    generated: bool = False
    swift: bool = False
    daemon: bool = False
    # A CmuxNext package target's sources (or a local package it uses) changed: the package build
    # the Mac fast tier runs can break. A web bundle input alone does not: that job builds no bundle.
    package_build: bool = False
    # A file read by a test target holding a fast tier suite changed.
    fast_reads: bool = False
    # A file under a package a fast tier swift entry builds changed.
    fast_package: bool = False
    # The fast tier's own registry, runner or job action changed.
    fast_registry: bool = False
    vendored_pin: bool = False
    # A pure app FFI re-pin (pure_ffi_repin): the app compile and only handler coverage in the Mac fast tier.
    ffi_repin: bool = False
    # A change to the swift test job's own steps (WORKFLOW_JOB_TIERS): every test target runs.
    all_tests: bool = False
    tests: set[str] = field(default_factory=set)
    # Suites named by changed Swift files get a first, narrow invocation so a
    # later broad target run cannot hide the PR's own signal.
    priority_suites: set[str] = field(default_factory=set)
    # The priority suites that are there for using a changed type, not for a changed file of their name.
    dependent_suites: set[str] = field(default_factory=set)
    swift_canary_targets: set[str] = field(default_factory=set)
    reasons: list[str] = field(default_factory=list)
    # Every changed file is web or daemon Rust a running app takes live, or a file no app tier reads
    # (hot_only_layers): the app build and test tiers are off, the daemon tier stays.
    hot_only: bool = False
    hot_layers: dict[str, list[str]] = field(default_factory=dict)

    def everything(self, reason: str) -> None:
        self.full = self.native = self.scheme = self.generated = self.swift = self.daemon = True
        self.mac_release = True
        self.reasons.append(reason)

    def macos(self) -> bool:
        """Any tier that needs a Mac: the placement job places these runs. The Mac fast tier is one: a change
        only it reads (its registry, runner or job action, outside every Swift compile's inputs since #48937)
        must still place it."""
        return self.native or self.webview or self.swift or self.generated or self.daemon or self.fast_tier()

    def fast_tier(self) -> bool:
        """The Mac fast tier's package build or suites can change: a package target's sources, a file its
        suites' test targets read, a package it builds, its registry, runner or job action, an input only
        the Mac Release compile sees, or an input of every tier. A pure app FFI re-pin runs only handler coverage."""
        return (self.ffi_repin or self.full or self.package_build or self.fast_reads or self.fast_package or self.mac_release
                or self.swift_canary or self.fast_registry)


@dataclass
class DaemonGraph:
    """What the daemon tier reads, from the crate graph at ROOT's HEAD (affected_jobs.placement)."""
    inputs: list[str]
    placement: object  # affected_jobs.Placement
    present: frozenset[str] = frozenset()  # every path in ROOT's HEAD tree

    def reason(self, path: str) -> str | None:
        if self.placement.unknown(path):
            return f"{path} is under cmux-tui/ in no Cargo package and no job's input: the daemon tier runs"
        # An entry is a file, or a directory with or without its "/" (a gitlink: the submodule's path itself).
        # The path and each folder above it are looked up in an index of the inputs (the first listed entry
        # wins, as a scan of the list did): a scan of every input per path cost changed files x inputs and
        # made a diff of a few hundred files take minutes (tests/test_cmux_next_route.py exit 124, 2026-12-13).
        index = self._input_index()
        parts = path.split("/")
        hits = [index[a] for a in ("/".join(parts[:i]) for i in range(1, len(parts) + 1)) if a in index]
        if not hits:
            return None
        hit = self.inputs[min(hits)]
        return f"{path} reaches the daemon ({hit} is an input of {AFFECTED_JOBS_MAP} {DAEMON_JOB})"

    def _input_index(self) -> dict[str, int]:
        """Each input without its trailing "/", to its first position in self.inputs; built once."""
        index = self.__dict__.get("_index")
        if index is None:
            index = {}
            for i, entry in enumerate(self.inputs):
                index.setdefault(entry.rstrip("/"), i)
            self.__dict__["_index"] = index
        return index


def daemon_graph(root: Path, changed: list[str]) -> DaemonGraph | None:
    """The daemon tier's inputs and placement of CHANGED at ROOT's HEAD; unreadable graphs return None."""
    try:
        import affected_jobs  # noqa: PLC0415 - cargo_test_verdict needs tomllib (Python 3.11)
        import git_tree  # noqa: PLC0415
        head = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True,
                              check=True).stdout.strip()
        key = ("daemon", str(root.resolve()), head)
        cached = _READ.get(key)
        if cached is not None and cached.placement.covers(changed):
            return cached
        with git_tree.GitTree(root, head) as tree:
            found = affected_jobs.placement(DAEMON_JOB, tree, root, changed=changed)
            present = frozenset(tree.entries())
        _READ[key] = daemon = DaemonGraph(found.inputs, found, present)
        return daemon
    except Exception:  # noqa: BLE001 - unreadable: never fewer daemon runs than the tree key gives
        return None


def load_graph(root: Path) -> dict:
    return json.loads((root / GRAPH).read_text(encoding="utf-8"))


def tree_input_paths(root: Path) -> list[str]:
    """The v2 cmux-tui tree key's inputs (the classic ghostty gitlink is v1 only)."""
    paths = []
    for line in (root / TREE_INPUTS).read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) != 2 or line.startswith("#") or parts == ["gitlink", "ghostty"]:
            continue
        paths.append(parts[1] + ("/" if parts[0] == "tree" else ""))
    return paths


# The routing replay (cmux_next_route_replay.py) accepts dropped native and scheme tiers with this reason.
NO_SWIFT_COMPILE_REASON = "(no Swift compile reads it)"
# Top-level trees no Swift compile of the app reads. The pull request compiles (the build fleet's SwiftPM app
# compile, `app-compile-fleet`, and its Release -Onone compile, `compile-status`) build Packages/ only: the
# recipe (cmuxterm-hq build-fleet/swift-linux-builder/pool/recipe-swift-check.sh --app) keys its verdict on
# Packages/macOS/CmuxNext, its local packages, App/, cmux.xcodeproj and the ghostty gitlinks, runs no script of
# this repository and copies no resource; every Package.swift reads only files under Packages/. These trees are
# build and packaging scripts, tests, Rust the scheme's build phases build (Native/), other apps and services:
# the app scheme compile (`scheme`) still runs for them, `native` does not. A file here that the build or its
# packaging names keeps `native` through NATIVE_SCRIPT_INPUTS, MAC_RELEASE_INPUTS or BUNDLE_INPUTS, which are
# read first. Any other top-level path still runs `native`.
# Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period".
NO_SWIFT_COMPILE_ROOTS = (
    "scripts/", "tests/", "Native/", ".github/", "backend/", "examples/", "experiments/", "samples/", "evals/",
    "first-party-apps/", "cmux-next-ios/", "ios/",
)


def no_swift_compile_root(path: str) -> bool:
    return path.startswith(NO_SWIFT_COMPILE_ROOTS)


_READ: dict = {}  # (reader, root) -> its paths, read once a run


def app_ffi_inputs(root: Path) -> list[str]:
    if ("ffi", root) not in _READ:
        _READ["ffi", root] = _app_ffi_inputs(root)
    return _READ["ffi", root]


def app_ffi_excluded(root: Path) -> list[str]:
    """The FFI crates' tests/, benches/ and examples/ that Cargo never builds into the library: not app FFI inputs.
    One definition, app_ffi_pin.not_built, read by check-app-ffi-pin.sh (--list-excluded) and base_red_excuse.py too."""
    if ("ffi-excluded", root) not in _READ:
        import app_ffi_pin  # noqa: PLC0415 - scripts/ci, beside this file
        _READ["ffi-excluded", root] = app_ffi_pin.not_built(root, app_ffi_inputs(root))
    return _READ["ffi-excluded", root]


def app_ffi_input(root: Path, path: str) -> bool:
    """PATH reaches the CCmuxAppFFI archive: under app_ffi_inputs and outside app_ffi_excluded."""
    import app_ffi_pin  # noqa: PLC0415 - scripts/ci, beside this file
    return app_ffi_pin.is_input(path, app_ffi_inputs(root), app_ffi_excluded(root))


def app_ffi_pathspecs(root: Path) -> list[str]:
    """app_ffi_inputs, then app_ffi_excluded as git exclude pathspecs: what `git diff` compares."""
    return list(app_ffi_inputs(root)) + [f":(exclude,literal){d}" for d in app_ffi_excluded(root)]


def scheme_phase_rust_inputs(root: Path) -> list[str]:
    if ("scheme", root) not in _READ:
        _READ["scheme", root] = _scheme_phase_rust_inputs(root)
    return _READ["scheme", root]


def _app_ffi_inputs(root: Path) -> list[str]:
    """cmux_next_rust_inputs.app_ffi_inputs, plus the swift test job's crates."""
    return rust_inputs.app_ffi_inputs(root, SWIFT_JOB_INPUTS)


def matches(path: str, pattern: str) -> bool:
    """A trailing / is a directory; a `*` is a test target's pattern read (ci-target-graph.py
    glob_read: fnmatch, whose `*` also crosses /, so it matches at least what the test reads). A `/**/`
    is zero or more folders, as in the generator's pathlib glob: `Sources/**/*.swift` reads
    `Sources/A.swift` too, which fnmatch alone would miss."""
    if "*" in pattern:
        pattern = pattern + "*" if pattern.endswith("/") else pattern
        return fnmatch.fnmatchcase(path, pattern) or ("/**/" in pattern and fnmatch.fnmatchcase(path, pattern.replace("/**/", "/")))
    return under(path, pattern) if pattern.endswith("/") else path == pattern


def closure(graph: dict, start: set[str]) -> set[str]:
    """`start` and every target they depend on."""
    seen: set[str] = set()
    pending = list(start)
    while pending:
        name = pending.pop()
        if name in seen:
            continue
        seen.add(name)
        pending.extend(graph["targets"][name]["targets"])
    return seen


def package_inputs(root: Path, graph: dict) -> dict[str, set[str]]:
    """Local package name -> its directory and its transitive path dependencies."""
    dirs = package_dirs(root)
    result = {}
    for name, directory in graph["packages"].items():
        key = Path(directory).name
        result[name] = input_prefixes(root, key, dirs) if key in dirs else {directory.rstrip("/") + "/"}
    return result


def owning_target(graph: dict, path: str) -> str | None:
    best = None
    for name, target in graph["targets"].items():
        prefix = target["path"]
        if prefix and under(path, prefix + "/") and (best is None or len(prefix) > len(graph["targets"][best]["path"])):
            best = name
    return best


def priority_suites(root: Path, graph: dict, changed: list[str]) -> set[str]:
    """Find test suites whose Swift source or test file changed in this diff."""
    test_dirs = [root / target["path"] for target in graph["targets"].values()
                 if target["kind"] == "test" and target.get("path")]
    names: set[str] = set()
    for path in changed:
        if not path.startswith(PACKAGE) or not path.endswith(".swift"):
            continue
        stem = Path(path).stem
        candidate = stem if stem.endswith("Tests") else stem + "Tests"
        if candidate in ISOLATED_PRIORITY_SUITES:
            continue
        if any((directory / f"{candidate}.swift").is_file() or
               any(directory.rglob(f"{candidate}.swift")) for directory in test_dirs):
            names.add(candidate)
    return names


WORKFLOW = ".github/workflows/cmux-next.yml"
FAST_TIER_REGISTRY = "scripts/cmux-next/fast-tier.json"
FAST_TIER_JOB = "fast-tier"
SUITE_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


@dataclass(frozen=True)
class FastTierScope:
    """What the Mac fast tier reads besides its registry and every tier's inputs."""
    # Test targets holding its CmuxNext suites; None when one cannot be placed (every test target counts).
    targets: frozenset[str] | None
    # The package directories its swift entries build (`swift build --build-tests --package-path`).
    packages: frozenset[str]


# A top-level type a Swift file declares or extends: `public final class Name`, `@MainActor struct Name`,
# `extension Name`. Column 0 only, so a nested `struct Harness` names nothing on its own.
TOP_LEVEL_TYPE = re.compile(
    r"^(?:@[A-Za-z_][A-Za-z0-9_.]*(?:\([^)\n]*\))?\s+)*"
    r"(?:(?:public|package|internal|fileprivate|private|open|final|indirect|nonisolated|distributed)\s+)*"
    r"(class|struct|enum|actor|protocol|extension)\s+([A-Z][A-Za-z0-9_]*)", re.M)


def top_level_types(text: str) -> tuple[set[str], set[str]]:
    """The top-level types a Swift source declares, and those it extends."""
    declared: set[str] = set()
    extended: set[str] = set()
    for kind, name in TOP_LEVEL_TYPE.findall(text):
        (extended if kind == "extension" else declared).add(name)
    return declared, extended - declared


def _swift_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def package_declares(root: Path, names: set[str]) -> set[str]:
    """The `names` a CmuxNext source or test declares as a top-level type (one git grep). An extension of a
    system type (`extension NSView`) names no package type, and every suite would match it."""
    if not names:
        return set()
    pattern = r"^(@[^ ]+ +)*((public|package|internal|fileprivate|private|open|final|indirect|nonisolated) +)*" \
              r"(class|struct|enum|actor|protocol) +(" + "|".join(sorted(names)) + r")\b"
    try:
        found = subprocess.run(["git", "-C", str(root), "grep", "-h", "-o", "-E", pattern, "--", f"{PACKAGE}*.swift"],
                               capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.SubprocessError):
        return set()
    return {match.group(1) for line in found.stdout.splitlines()
            if (match := re.search(r"([A-Z][A-Za-z0-9_]*)$", line.strip())) and match.group(1) in names}


def file_suites(path: Path, declared: set[str]) -> set[str]:
    """The swift-testing or XCTest suites a test file holds: its top-level types named `...Tests`, else its stem."""
    suites = {name for name in declared if name.endswith("Tests")}
    if not suites and path.stem.endswith("Tests") and SUITE_NAME.fullmatch(path.stem):
        suites = {path.stem}
    return suites - ISOLATED_PRIORITY_SUITES


# A member a changed Swift file declares one level in (`    func installClicked(`, `    static var shared`).
MEMBER = re.compile(
    r"^    (?:@[A-Za-z_][A-Za-z0-9_.]*(?:\([^)\n]*\))?\s+)*"
    r"(?:(?:public|package|internal|fileprivate|private|open|final|static|class|nonisolated|override|mutating|lazy"
    r"|weak|dynamic|convenience|required)\s+)*(?:func|var|let)\s+([a-zA-Z_][A-Za-z0-9_]*)", re.M)
# A member counts only when at most this many test files call it (`.installClicked`: 9 files; `.perform`: 509),
# and only with a name this long, so `send` or `card` ranks nothing.
RARE_MEMBER_FILES = 12
MIN_MEMBER_NAME = 5


def dependent_suites(root: Path, graph: dict, changed: list[str], tests: set[str]) -> list[str]:
    """The suites of the selected test targets that use what a changed CmuxNext Swift file declares, nearest first.

    A test file is near when it calls a member the changed file declares that few test files call
    (`h.updater.installClicked()` in the UpdateClick suites, cmux#77305), or names a top-level type the changed file
    declares, or extends when the package declares it. Then, one hop, the suites that name a type one of those type
    users declares: a shared harness (`typealias Base = UpdateStagedYieldsToNewerTests`). A file the diff deletes names
    nothing here; the test-target compile sees what still uses it."""
    seeds: set[str] = set()
    extended: set[str] = set()
    members: set[str] = set()
    for name in changed:
        if not name.startswith(PACKAGE) or not name.endswith(".swift"):
            continue
        source = _swift_text(root / name)
        if source is None:
            continue
        own, extends = top_level_types(source)
        seeds |= own
        extended |= extends
        members |= {member for member in MEMBER.findall(source) if len(member) >= MIN_MEMBER_NAME}
    seeds |= package_declares(root, extended - seeds)
    if not seeds and not members:
        return []
    files: list[tuple[Path, str, set[str]]] = []
    for target in sorted(tests):
        directory = graph["targets"].get(target, {}).get("path")
        if not directory or graph["targets"][target]["kind"] != "test":
            continue
        for source in sorted((root / directory).rglob("*.swift")):
            body = _swift_text(source)
            if body is not None:
                files.append((source, body, top_level_types(body)[0]))

    def words(names: set[str]) -> re.Pattern[str] | None:
        return re.compile(r"\b(" + "|".join(sorted(names, key=len, reverse=True)) + r")\b") if names else None

    type_word = words(seeds)
    member_call = re.compile(r"\.(" + "|".join(sorted(members, key=len, reverse=True)) + r")\b") if members else None
    calls = {source: set(member_call.findall(body)) if member_call else set() for source, body, _ in files}
    callers: dict[str, int] = {}
    for found in calls.values():
        for member in found:
            callers[member] = callers.get(member, 0) + 1
    rare = {member for member, count in callers.items() if count <= RARE_MEMBER_FILES}
    direct: list[tuple[int, Path, set[str]]] = []
    harness: set[str] = set()
    for source, body, declared in files:
        types = (set(type_word.findall(body)) - declared) if type_word else set()
        called = calls[source] & rare
        if types or called:
            direct.append((3 * len(called) + len(types), source, declared))
        if types:
            harness |= declared
    harness -= seeds
    near = {source for _, source, _ in direct}
    second: list[tuple[int, Path, set[str]]] = []
    harness_word = words(harness)
    if harness_word:
        for source, body, declared in files:
            if source not in near and (hits := set(harness_word.findall(body)) - declared):
                second.append((len(hits), source, declared))
    ordered: list[str] = []
    for _, source, declared in (sorted(direct, key=lambda row: (-row[0], str(row[1])))
                                + sorted(second, key=lambda row: (-row[0], str(row[1])))):
        for suite in sorted(file_suites(source, declared)):
            if suite not in ordered:
                ordered.append(suite)
    return ordered


def capped_suites(first: list[str], then: list[str]) -> tuple[list[str], list[str]]:
    """`first` and then `then`, cut at MAX_PRIORITY_SUITES names and MAX_PRIORITY_FILTER_BYTES of filter."""
    kept: list[str] = []
    left: list[str] = []
    size = len(".*()\\.")
    for suite in first + then:
        if suite in kept or suite in left:
            continue
        cost = len(suite) + (1 if kept else 0)
        if len(kept) < MAX_PRIORITY_SUITES and size + cost <= MAX_PRIORITY_FILTER_BYTES:
            kept.append(suite)
            size += cost
        else:
            left.append(suite)
    return kept, left


def suite_targets(root: Path, graph: dict, suite: str) -> set[str]:
    """The CmuxNext test targets that declare `suite`: those with a file of that name, else those whose
    sources declare a type so named (an unreadable source counts)."""
    sources = {name: sorted((root / target["path"]).rglob("*.swift"))
               for name, target in graph["targets"].items() if target["kind"] == "test" and target.get("path")}
    found = {name for name, files in sources.items() if any(source.stem == suite for source in files)}
    if found:
        return found
    declared = re.compile(rf"\b(?:class|struct|actor|enum)\s+{re.escape(suite)}\b")
    for name, files in sources.items():
        for source in files:
            try:
                if declared.search(source.read_text(encoding="utf-8")):
                    found.add(name)
                    break
            except (OSError, UnicodeDecodeError):
                found.add(name)
                break
    return found


def fast_tier_job_actions(root: Path) -> frozenset[str] | None:
    """The local actions (`uses: ./...`) the Mac fast tier job runs, from the workflow itself; None when
    it cannot be read (every local action then counts). Read once a run, and only for a changed action."""
    if ("fast-actions", root) not in _READ:
        _READ["fast-actions", root] = _fast_tier_job_actions(root)
    return _READ["fast-actions", root]


def _fast_tier_job_actions(root: Path) -> frozenset[str] | None:
    try:
        import yaml  # noqa: PLC0415 - only the workflow readers need it
        jobs = yaml.load((root / WORKFLOW).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)["jobs"]
        steps = jobs[FAST_TIER_JOB]["steps"]
        return frozenset(step["uses"][2:].rstrip("/") + "/" for step in steps
                         if isinstance(step, dict) and str(step.get("uses", "")).startswith("./"))
    except Exception:  # noqa: BLE001 - unreadable: every local action counts (route below)
        return None


def fast_tier_scope(root: Path, graph: dict) -> FastTierScope:
    """The Mac fast tier's suites and packages (fast-tier.json `swift` entries). A CmuxNext entry whose
    suite no test target declares, or with no plain suite name, makes every test target count."""
    if ("fast", root) not in _READ:
        _READ["fast", root] = _fast_tier_scope(root, graph)
    return _READ["fast", root]


def _fast_tier_scope(root: Path, graph: dict) -> FastTierScope:
    try:
        entries = json.loads((root / FAST_TIER_REGISTRY).read_text(encoding="utf-8"))["entries"]
    except (OSError, ValueError, KeyError, TypeError):
        return FastTierScope(None, frozenset())
    targets: set[str] = set()
    packages: set[str] = set()
    placed = True
    for entry in entries:
        if not isinstance(entry, dict) or entry.get("kind") != "swift":
            continue
        package = str(entry.get("package") or "").strip("/")
        if not package:
            placed = False
            continue
        packages.add(package + "/")
        if package + "/" != PACKAGE:
            continue  # another package: its whole directory is an input (packages)
        suite = str(entry.get("filter") or "")
        found = suite_targets(root, graph, suite) if SUITE_NAME.fullmatch(suite) else set()
        if found:
            targets |= found
        else:
            placed = False
    return FastTierScope(frozenset(targets) if placed else None, frozenset(packages))


# The top-level workflow keys a pull request's Mac jobs never read: `on:` decides which events and
# paths start a run (a pull_request run sees no workflow_dispatch input), `run-name` its title.
QUIET_WORKFLOW_KEYS = ("on", "run-name")
def split_top(text: str, operator: str) -> list[str] | None:
    """`text` split at `operator` outside quotes and parentheses; None when they do not balance."""
    parts, depth, quoted, last, index = [], 0, False, 0, 0
    while index < len(text):
        char = text[index]
        if char == "'":
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
            if depth < 0:
                return None
        elif not quoted and depth == 0 and text.startswith(operator, index):
            parts.append(text[last:index])
            index += len(operator)
            last = index
            continue
        index += 1
    if quoted or depth:
        return None
    return parts + [text[last:]]


def linux_values(expression: str) -> bool:
    """Whether every value an expression can give is a Linux label: `a && b || c` gives b or c, so each
    `||` alternative's last `&&` operand must be a literal naming ubuntu, 'cmux-linux', or a variable whose name says
    LINUX (a parenthesised group is read the same way). Anything else may be a Mac."""
    alternatives = split_top(expression.strip(), "||")
    if not alternatives:
        return False
    for alternative in alternatives:
        operands = split_top(alternative.strip(), "&&")
        if not operands:
            return False
        value = operands[-1].strip()
        if value.startswith("(") and value.endswith(")") and split_top(value[1:-1], "||") is not None:
            if not linux_values(value[1:-1]):
                return False
        elif re.fullmatch(r"'[^']*'", value):
            if "ubuntu" not in value and value != "'cmux-linux'":
                return False
        elif not (re.fullmatch(r"vars\.\w+", value) and "LINUX" in value):
            return False
    return True


def linux_runs_on(value) -> bool:
    """Whether a job's runs-on can only be a Linux runner (linux_values for an expression)."""
    if not isinstance(value, str) or not value.strip():
        return False
    text = value.strip()
    if "${{" not in text:
        return "ubuntu" in text
    match = gh_expressions.EXPRESSION.fullmatch(text)
    return bool(match) and "${{" not in match.group(1) and linux_values(match.group(1))


def _workflow_jobs():
    """tests/workflow_jobs.py, the one reader of a job's runs-on. Imported on use, not at the top: it needs PyYAML,
    and jobs with a sparse scripts/ci checkout import this module without tests/."""
    tests = str(ROOT / "tests")
    if tests not in sys.path:
        sys.path.append(tests)
    import workflow_jobs  # noqa: PLC0415

    return workflow_jobs


def linux_job(job, root: Path | None, seen: frozenset[str] = frozenset()) -> bool:
    """Whether a job runs only on Linux: every matrix cell of its runs-on (workflow_jobs.runs_on_label_cells,
    each one label that linux_runs_on reads), or for a call of a local reusable workflow
    (`uses: ./.github/workflows/X.yml`, read at `root`), every job of that workflow."""
    if not isinstance(job, dict):
        return False
    uses = job.get("uses")
    if uses is None:
        cells = _workflow_jobs().runs_on_label_cells(job)
        return bool(cells) and all(len(cell) == 1 and linux_runs_on(cell[0]) for cell in cells)
    if root is None or not isinstance(uses, str) or not uses.startswith("./.github/workflows/") or uses in seen:
        return False
    try:
        import yaml  # noqa: PLC0415
        called = yaml.load((root / uses[2:]).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)["jobs"]
    except Exception:  # noqa: BLE001 - unreadable: it may run on a Mac
        return False
    return isinstance(called, dict) and bool(called) and all(
        linux_job(inner, root, seen | {uses}) for inner in called.values())


# What a pull request's change to one Mac job of cmux-next.yml runs: that job's own tiers (#5424: a
# change to the DEV compile's steps ran swift test, the daemon suites and every compile). "swift" is
# every CmuxNext test target, and swift test and the daemon suites take "generated" too, so the
# generated-files check they fold in runs as it does on a pull request. Any other job that runs on a
# Mac or that one needs (path routing, placement, the web bundles, the fast tier, the canary) runs
# every tier, and so does a change to a listed job's `if:` (it changes when the job runs, on every
# route), a job added or removed, or a top-level key. A job that never runs on a pull request
# (never_on_pull_request) adds no tier: the pull request cannot run it, and the base push does.
WORKFLOW_JOB_TIERS: dict[str, tuple[str, ...]] = {
    "swift-test": ("swift", "generated"),
    "daemon-test": ("daemon", "generated"),
    "generated-files": ("generated",),
    "release-compile": ("native", "mac_release"),
    "app-compile-fleet": ("native", "mac_release"),
    "cmux-scheme-compile": ("native", "scheme"),
    "cmux-scheme-compile-fleet": ("native", "scheme"),
}
# The tiers a Route can take from WORKFLOW_JOB_TIERS (its attribute names; "swift" also sets all_tests).
WORKFLOW_TIER_FIELDS = ("swift", "generated", "daemon", "native", "mac_release", "scheme")
NOT_ON_PULL_REQUEST_REASON = "(it never runs on a pull request; the base push runs it)"
# An `if:` operand that is false on every pull_request run: another event, a branch ref (a pull
# request's github.ref is refs/pull/N/merge) or a dispatch input set to true (a pull request has none).
NEVER_ON_PULL_REQUEST = re.compile(
    r"github\.event_name\s*==\s*'(?:push|workflow_dispatch|schedule)'"
    r"|github\.ref\s*==\s*'refs/heads/[^']*'"
    r"|inputs\.[\w-]+\s*==\s*true")
NEEDS_OPERAND = re.compile(r"needs\.([\w-]+)\.(?:result\s*==\s*'success'|outputs\.[\w-]+\s*==\s*'[^']+')")


def never_on_pull_request(name: str, jobs: dict, seen: frozenset[str] = frozenset()) -> bool:
    """Whether job `name` cannot run on a pull request: its `if:` has a top-level `&&` operand that is
    false there (NEVER_ON_PULL_REQUEST), or that needs a job of its own `needs:` to succeed (or to set an
    output) that cannot run there either. A parenthesised operand counts when each of its `||`
    alternatives has such an operand. Anything else, an unreadable `if:` included, may run."""
    job = jobs.get(name)
    if not isinstance(job, dict) or name in seen:
        return False
    text = str(job.get("if") or "").strip()
    match = gh_expressions.EXPRESSION.fullmatch(text)
    needs = job.get("needs", [])
    needs = {needs} if isinstance(needs, str) else set(needs) if isinstance(needs, list) else set()

    def false_on_pr(expression: str) -> bool:
        operands = split_top(expression.strip(), "&&")
        for operand in operands or []:
            operand = operand.strip()
            if NEVER_ON_PULL_REQUEST.fullmatch(operand):
                return True
            need = NEEDS_OPERAND.fullmatch(operand)
            if need and need.group(1) in needs and never_on_pull_request(need.group(1), jobs, seen | {name}):
                return True
            if operand.startswith("(") and operand.endswith(")"):
                alternatives = split_top(operand[1:-1], "||")
                if alternatives and all(false_on_pr(alternative) for alternative in alternatives):
                    return True
        return False

    return bool(text) and "${{" not in (match.group(1) if match else text) and false_on_pr(match.group(1) if match else text)


@dataclass
class WorkflowChange:
    """How a cmux-next.yml change routes: `every` says why it runs every tier (None: it does not);
    otherwise `tiers` are the tiers of the Mac jobs it changed and `skipped` the changed jobs no pull
    request runs."""
    every: str | None
    tiers: dict[str, tuple[str, ...]] = field(default_factory=dict)
    skipped: list[str] = field(default_factory=list)


def workflow_change(base_text: str, head_text: str, root: Path | None = None) -> WorkflowChange:
    """What a cmux-next.yml change runs on a pull request (WORKFLOW_JOB_TIERS): nothing when it leaves
    every Mac job and every job one needs as it was, a changed job's own tiers, or every tier (a parse
    failure included, so an unreadable change runs every tier)."""
    try:
        import yaml  # noqa: PLC0415
        _workflow_jobs()  # linux_job reads runs-on through it: no reader runs every tier, like a parse failure
        base = yaml.load(base_text, Loader=yaml.BaseLoader)
        head = yaml.load(head_text, Loader=yaml.BaseLoader)
    except Exception as error:  # noqa: BLE001 - any failure to compare runs every tier
        return WorkflowChange(f"the base and head workflows could not be compared ({error.__class__.__name__})")
    if not (isinstance(base, dict) and isinstance(head, dict)
            and isinstance(base.get("jobs"), dict) and isinstance(head.get("jobs"), dict)):
        return WorkflowChange("the base or head workflow has no jobs map")
    top = sorted(key for key in set(base) | set(head)
                 if key != "jobs" and key not in QUIET_WORKFLOW_KEYS and base.get(key) != head.get(key))
    if top:
        return WorkflowChange(f"its top-level {', '.join(top)} changed")
    both = (base["jobs"], head["jobs"])
    reach = {name for jobs in both for name, job in jobs.items() if not linux_job(job, root)}
    pending = list(reach)
    while pending:
        name = pending.pop()
        for jobs in both:
            job = jobs.get(name)
            needs = job.get("needs", []) if isinstance(job, dict) else []
            for need in [needs] if isinstance(needs, str) else needs if isinstance(needs, list) else []:
                if need not in reach:
                    reach.add(need)
                    pending.append(need)
    changed = sorted(name for name in set(both[0]) | set(both[1]) if both[0].get(name) != both[1].get(name))
    result = WorkflowChange(None)
    every = []
    for name in (name for name in changed if name in reach):
        old, new = both[0].get(name), both[1].get(name)
        if not (isinstance(old, dict) and isinstance(new, dict)):
            every.append(name)  # added or removed
        elif never_on_pull_request(name, both[0]) and never_on_pull_request(name, both[1]):
            result.skipped.append(name)
        elif name in WORKFLOW_JOB_TIERS and old.get("if") == new.get("if"):
            result.tiers[name] = WORKFLOW_JOB_TIERS[name]
        else:
            every.append(name)
    if every:
        return WorkflowChange(f"{', '.join(every)} {'runs' if len(every) == 1 else 'run'} on a Mac or "
                              f"feed{'s' if len(every) == 1 else ''} a Mac job")
    return result


def base_workflow_text(root: Path, rev: str) -> str | None:
    """The workflow at `rev`, or None when git cannot show it (every tier then runs for a change to it)."""
    import subprocess  # noqa: PLC0415
    try:
        return subprocess.run(["git", "-C", str(root), "show", f"{rev}:{WORKFLOW}"], check=True,
                              capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.SubprocessError):
        return None


REPIN_MANIFEST = PACKAGE + "Package.swift"
REPIN_PIN_FILE = PACKAGE + "app-ffi-pin.json"
# A re-pin writes the pin file and the checksum line of Package.swift's loader block together (app_ffi_pin.rewrite).
REPIN_PATHS = sorted((REPIN_MANIFEST, REPIN_PIN_FILE))
REPIN_REASON = "(an app FFI re-pin: compile and handler coverage only)"


def pure_ffi_repin(root: Path, changed: list[str] | None, base_rev: str | None) -> str | None:
    """Why the pull request is a pure app FFI re-pin, or None. It is one only when all of these hold:

    - it changes app-ffi-pin.json and Package.swift and no other file;
    - the base's and the head's pin file read strictly and their Package.swift each holds that pin's one loader
      block (app_ffi_pin.py), the pin moved, and rewriting the base's pin to the head's release sha and checksum
      gives the head's two texts byte for byte: the pin and the loader's checksum line are the only change;
    - the release's source commit (its tag is cmux-app-ffi-<sha>, and the publish job checks SOURCE_SHA is that
      sha) has HEAD's FFI sources: `git diff <sha> HEAD` over app_ffi_pathspecs, a superset of the paths
      check-app-ffi-pin.sh compares, is empty. A shallow checkout fetches that one commit.

    Anything it cannot read (no base, a git or network error, a pin that is not canonical) is not a re-pin."""
    if not base_rev or sorted(changed or []) != REPIN_PATHS:
        return None
    import subprocess  # noqa: PLC0415
    try:
        import app_ffi_pin  # noqa: PLC0415 - scripts/ci, beside this file

        def git(*args: str) -> subprocess.CompletedProcess:
            return subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, timeout=120)

        base_pin, base_manifest = (git("show", f"{base_rev}:{path}") for path in (REPIN_PIN_FILE, REPIN_MANIFEST))
        if base_pin.returncode != 0 or base_manifest.returncode != 0:
            return None
        head_pin = (root / REPIN_PIN_FILE).read_text(encoding="utf-8")
        head_manifest = (root / REPIN_MANIFEST).read_text(encoding="utf-8")
        sha, checksum = app_ffi_pin.read(head_pin)
        app_ffi_pin.check_manifest(head_manifest, checksum)
        if app_ffi_pin.read(base_pin.stdout) == (sha, checksum):
            return None
        if app_ffi_pin.rewrite(base_pin.stdout, base_manifest.stdout, sha, checksum) != (head_pin, head_manifest):
            return None
        if git("cat-file", "-e", f"{sha}^{{commit}}").returncode != 0:
            shallow = git("rev-parse", "--is-shallow-repository").stdout.strip() == "true"
            if git("fetch", "--quiet", "--no-tags", *(["--depth=1"] if shallow else []), "origin", sha).returncode:
                return None
        if git("diff", "--quiet", sha, "HEAD", "--", *app_ffi_pathspecs(root)).returncode != 0:
            return None
    except (OSError, ValueError, subprocess.SubprocessError):  # app_ffi_pin.NotCanonical is a ValueError
        return None
    return (f"{REPIN_PIN_FILE} only re-pins CCmuxAppFFI to cmux-app-ffi-{sha[:12]}, whose source has HEAD's FFI "
            "sources")


def route(root: Path, event: str, changed: list[str] | None, labels: set[str],
          base_workflow: str | None = None, repin: str | None = None) -> Route:
    """The tiers `changed` reaches (path_route), then hot_only: a pull request whose files a running app takes
    live (hot_only_layers) keeps only the daemon tier of the Mac tiers."""
    result = path_route(root, event, changed, labels, base_workflow, repin)
    layers = None if result.full else hot_only_layers(root, event, changed, labels, base_workflow, repin)
    if layers:
        for name in HOT_ONLY_OFF:
            setattr(result, name, False)
        result.tests, result.priority_suites, result.swift_canary_targets = set(), set(), set()
        result.dependent_suites = set()
        result.hot_only, result.hot_layers = True, layers
        what = " and ".join(f"{len(paths)} {HOT_LAYER_NAMES[layer]}" for layer, paths in sorted(layers.items()))
        result.reasons.append(f"hot-only: {what} file(s) a running app takes live (hot-apply.py) and nothing an app "
                              f"tier reads: the app build and test matrix is skipped, the daemon tier stays "
                              f"{HOT_ONLY_REASON}")
    return result


# Leo, 2026-11-15: "if it's only needing to swap out the app, isn't there like a more minimal set of CI that we can
# get it to do". A pull request whose every changed file is either a web bundle source or daemon Rust that
# scripts/cmux-next/hot-apply.py swaps into a running app (live_apply.py's web-live and daemon kinds), or a file that
# by itself reaches no app tier, needs no new app: ci-web, the cargo jobs, the signed tree publish and hot-verify check
# it, and the daemon tier keeps the live-daemon suites. Not hot: Rust the app links (CCmuxAppFFI, the swift test job's
# crates) or bundles through the scheme's build phases (hot-apply leaves those to a new app), the web ABI file
# (hot-verify: a new ABI needs a new app), and any file a Swift test target reads.
HOT_ONLY_REASON = "(hot-only: no app build)"
HOT_LAYER_NAMES = {"web": "web", "rust": "daemon Rust"}
HOT_WEB_NEEDS_APP = ("webviews/src/web-abi.json",)
# The Route fields hot_only turns off: every app compile and package test tier. `daemon` stays.
HOT_ONLY_OFF = ("native", "scheme", "webview", "swift", "generated", "mac_release", "swift_canary", "cmuxnext_swift",
                "package_build", "fast_reads", "fast_package", "fast_registry", "all_tests", "ffi_repin")
# What `--hot-only` writes. On a hot-only pull request cmux-next-guards.yml keeps tooling-tests off the minis (it
# still runs, on Linux) and fleet-test-compile.yml compiles no Swift test target: both read this router's verdict on
# the same merge-commit diff, never a copy of its rule.
HOT_ONLY_OUTPUTS = ("hot_only", "hot_layers")
# A part of the rest that keeps hot_only off: any of these tiers.
APP_TIERS = ("native", "scheme", "webview", "swift", "generated", "mac_release", "swift_canary", "cmuxnext_swift")


def live_apply_module():
    """scripts/cmux-next/live_apply.py, imported by name (one module object: tests/test_script_module_loads.py);
    None when this copy of the router came without it, and then nothing is hot."""
    folder = str(ROOT / "scripts" / "cmux-next")
    if folder not in sys.path:
        sys.path.append(folder)
    try:
        import live_apply  # noqa: PLC0415
    except ImportError:
        return None
    return live_apply


def hot_layer(root: Path, path: str, read) -> str | None:
    """"web" or "rust" when hot-apply.py takes PATH into a running app with no new build, else None."""
    module = live_apply_module()
    if module is None or read(path) or path in NATIVE_SCRIPT_INPUTS or path in FULL_INPUTS or path in VENDORED_PINS:
        return None
    kind = module.classify([("M", path)], {})["verdict"]
    if kind == "web-live":
        return None if path in HOT_WEB_NEEDS_APP else "web"
    if kind == "daemon":
        if app_ffi_input(root, path) or any(
                matches(path, prefix) for prefix in SWIFT_JOB_INPUTS + tuple(scheme_phase_rust_inputs(root))):
            return None  # linked into the app (FFI) or bundled by its build phases: a new app
        return "rust"
    return None


def hot_only_layers(root: Path, event: str, changed: list[str] | None, labels: set[str],
                    base_workflow: str | None = None, repin: str | None = None) -> dict[str, list[str]] | None:
    """The hot layers ({"web"|"rust": paths}) of a pull request into feat-cmux-next whose change a running app takes
    live, or None. Pushes, dispatches, full-ci, dev-build (its dogfood app is the scheme compile's) and an FFI re-pin
    are never hot; nor is a pull request whose other files, routed by themselves, reach an app tier."""
    if event != "pull_request" or not changed or labels & {"full-ci", "dev-build"} or repin is not None:
        return None
    graph = load_graph(root)
    tests = [name for name, target in graph["targets"].items() if target["kind"] == "test"]
    read = lambda path: any(matches(path, r) for name in tests for r in graph["targets"][name].get("reads", []))  # noqa: E731
    layers: dict[str, list[str]] = {}
    rest = []
    for path in changed:
        layer = hot_layer(root, path, read)
        if layer:
            layers.setdefault(layer, []).append(path)
        else:
            rest.append(path)
    if not layers:
        return None
    if rest:
        other = path_route(root, event, rest, labels, base_workflow, repin)
        if other.full or other.tests or other.fast_tier() or any(getattr(other, name) for name in APP_TIERS):
            return None
    return layers


FULL_CI_NO_APP_COMPILE_REASON = ("full-ci, but no changed file reaches an app compile (the same paths without the label"
                                 " leave native and mac_release off): the Release compile runs after the merge, on"
                                 " the feat-cmux-next push")


def full_ci_app_compile(root: Path, event: str, changed: list[str], labels: set[str],
                        base_workflow: str | None, repin: str | None, result: Route) -> None:
    """Under full-ci, the app compile tiers (native, mac_release) follow what the diff reaches.

    Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of ci time, period." `ready-to-land` adds full-ci,
    and full-ci asked every tier, so the Mac Release compile (Xcode 26) ran on daemon-Rust-, iOS- and CI-only heads it
    cannot change: 2026-11-27T07..13Z, 9 of its 24 pull request heads (166 of 393 runner-min). Path routing without
    the label (path_route) is the input-reach rule every other pull request already uses: a Swift, app, web bundle,
    app-linked Rust (FFI) or Mac Release input, the workflow's Mac jobs, or a file it cannot place keeps them on. The
    other full-ci tiers stay. Every feat-cmux-next push still runs the Release compile (path_route: push), so the
    merge is fully covered, as fast_tier_cargo_route.py does for the cargo fast tier under full-ci."""
    reach = path_route(root, event, changed, labels - {"full-ci"}, base_workflow, repin)
    if reach.full or reach.native or reach.mac_release or reach.cmuxnext_swift:
        return
    result.native = result.mac_release = False
    result.reasons.append(FULL_CI_NO_APP_COMPILE_REASON)


def path_route(root: Path, event: str, changed: list[str] | None, labels: set[str],
               base_workflow: str | None = None, repin: str | None = None) -> Route:
    """`base_workflow`: the base's cmux-next.yml, for a pull request that changes it (None: every tier).
    `repin`: pure_ffi_repin's reason when the pull request is a pure app FFI re-pin (None: it is not)."""
    result = Route()
    mac_inputs = [path for path in changed or [] if mac_release_input(path)]
    if mac_inputs:
        result.mac_release = True
        more = f" and {len(mac_inputs) - 3} more" if len(mac_inputs) > 3 else ""
        result.reasons.append(f"{', '.join(mac_inputs[:3])}{more} only the Mac Release compile sees: it runs")
    shim_inputs = [path for path in changed or [] if cef_shim_input(path)]
    if shim_inputs and event == "pull_request":
        result.cef_shim = result.mac_release = result.native = True
        more = f" and {len(shim_inputs) - 3} more" if len(shim_inputs) > 3 else ""
        result.reasons.append(f"{', '.join(shim_inputs[:3])}{more} only the CEF shim compile sees: the Mac Release "
                              "compile runs for it")
    # Release-only optimizer crashes (cx-ebm.59.5) are invisible to the Debug tiers, so a PR that
    # changes any CmuxNext package Swift file runs the Release compile, whatever else it changes.
    result.cmuxnext_swift = any(path.startswith(PACKAGE) and path.endswith(".swift") for path in changed or [])
    if result.cmuxnext_swift and event == "pull_request":
        result.reasons.append("a CmuxNext package Swift file changed: the Release compile runs")
    if event != "pull_request":
        result.everything(f"{event}: base coverage runs every tier")
        return result
    if "full-ci" in labels:
        result.everything("labeled full-ci (batch integration PR): every tier")
        if changed:
            full_ci_app_compile(root, event, changed, labels, base_workflow, repin, result)
        return result
    if not changed:
        result.everything("the diff is unknown or empty: every tier")
        return result
    if repin is not None and sorted(changed) == REPIN_PATHS and "dev-build" not in labels:
        # The pin and Package.swift are inputs of every package test, but a pure re-pin changes only which published
        # release the app links. Compile plus runtime handler coverage decide it; ffi_repin limits both
        # fast-tier routes to that suite. mac_release remains the compile fallback.
        result.native = result.mac_release = result.ffi_repin = True
        result.reasons.append(f"{repin}: the app compile and handler coverage run {REPIN_REASON}")
        return result

    # The workflow defines the native build and its routing contract. A change
    # to it must exercise the release compile even though other CI-only files
    # can stay on the Linux fast tier.
    # A change only to `on:` or to Linux jobs no Mac job needs is a CI-only file here (actionlint and
    # the workflow tests check it); one that reaches a Mac job, or that cannot be compared, is not.
    # A change to Mac jobs WORKFLOW_JOB_TIERS lists runs their tiers, and one to jobs no pull request
    # runs adds none (workflow_change).
    quiet_workflow = False
    workflow_tiers: dict[str, tuple[str, ...]] = {}
    if WORKFLOW in changed:
        try:
            head_workflow = (root / WORKFLOW).read_text(encoding="utf-8")
        except OSError:
            head_workflow = None
        change = (WorkflowChange("its base was not read") if base_workflow is None or head_workflow is None
                  else workflow_change(base_workflow, head_workflow, root))
        if change.every:
            result.everything(f"cmux-next workflow changed ({change.every}): run every tier")
            return result
        quiet_workflow = True
        workflow_tiers = change.tiers
        for job in change.skipped:
            result.reasons.append(f"{WORKFLOW} job {job} changed {NOT_ON_PULL_REQUEST_REASON}")
        for job, job_tiers in sorted(workflow_tiers.items()):
            result.reasons.append(f"{WORKFLOW} job {job} changed: its tiers run ({', '.join(job_tiers)})")
        if not workflow_tiers:
            result.reasons.append(f"{WORKFLOW} changed only `on:`, jobs no Mac job runs on or needs, or jobs"
                                  f" no pull request runs: a CI-only file")

    graph = load_graph(root)
    tests = {name for name, target in graph["targets"].items() if target["kind"] == "test"}
    result.priority_suites = priority_suites(root, graph, changed)
    read = lambda path: any(matches(path, r) for name in tests for r in graph["targets"][name].get("reads", []))  # noqa: E731
    # The fast tiers: a web nit or a CI change lands in minutes. ci-web's bundle --check stands in for
    # the app compile; actionlint, the CI tests and the routing replay check CI changes. A file a Mac
    # tier reads keeps its tier, and a dev-build PR still compiles its dogfood app.
    tree_inputs_early = tree_input_paths(root)
    linux_tests = linux_guard_tests(root)
    unread = {path for path in changed if unread_doc(root, graph, path, tree_inputs_early)}
    for path in sorted(unread):
        result.reasons.append(f"{path} is a doc no test or generator names {UNREAD_DOC_REASON}")
    if "dev-build" not in labels and not workflow_tiers and all(
        (web_fast(path) or ci_only(path) or linux_only_test(path, linux_tests))
        and (path in unread or not consumed(path, tree_inputs_early, read)) for path in changed
    ):
        kinds = sorted({"CI" if ci_only(path) else "Linux-lane test" if linux_only_test(path, linux_tests)
                        else "non-app" if no_app_input(path) else "web" for path in changed})
        result.reasons.append(f"only {' and '.join(kinds)} files changed: Linux checks cover them (no Mac tier)")
        return result
    packages = package_inputs(root, graph)
    tree_inputs = tree_input_paths(root)
    daemon = daemon_graph(root, changed)
    if daemon is None:
        result.reasons.append("the crate graph could not be read: the daemon tier routes by the tree key's inputs")
    daemon_closure = closure(graph, set(LIVE_DAEMON_SUBJECTS))
    # Targets whose sources (or local packages) changed: the package build itself can change. A web
    # bundle input is none of them: it changes only the resources the bundle targets copy (BUNDLE_INPUTS).
    changed_targets: set[str] = set()
    fast = fast_tier_scope(root, graph)

    for path in changed:
        if path in unread or (quiet_workflow and path == WORKFLOW):
            continue
        if any(under(path, package) for package in fast.packages):
            result.fast_package = True
        actions = fast_tier_job_actions(root) if path.startswith(".github/actions/") else frozenset()
        if path.startswith(".github/actions/") and (actions is None or any(under(path, a) for a in actions)):
            result.fast_registry = True
            result.reasons.append(f"{path} is an action the Mac fast tier job runs")
        if path in NATIVE_SCRIPT_INPUTS:
            result.native = result.scheme = True
            result.reasons.append(f"{path} is read by the app build or its packaging (NATIVE_SCRIPT_INPUTS)")
        elif any(fnmatch.fnmatch(path, pattern) for pattern in WEBVIEW):
            result.webview = True
        elif any(fnmatch.fnmatch(path, pattern) for pattern in WEB_ONLY) and not path.startswith(PACKAGE):
            pass
        elif no_app_input(path):
            result.reasons.append(f"{path} is in no Mac build input {NO_SWIFT_COMPILE_REASON}")
        elif path.startswith(CMUX_TUI):
            # Rust: the daemon tier (tree inputs, below) builds and tests it. Only the
            # CCmuxAppFFI sources reach the Swift compiles, and only the app scheme's build
            # phases read the rest of what they name; nothing else needs a Mac compile.
            if app_ffi_input(root, path):
                result.native = result.scheme = True
                result.reasons.append(f"{path} is a CCmuxAppFFI source: the Swift compiles run")
            elif "dev-build" in labels or any(matches(path, prefix) for prefix in scheme_phase_rust_inputs(root)):
                # A dev-build PR's dogfood app is the scheme compile's, with this tree bundled.
                result.scheme = True
                result.reasons.append(f"{path} is bundled by the app scheme's build phases {NO_SWIFT_COMPILE_REASON}")
            else:
                result.reasons.append(f"{path} is Rust the daemon tier builds {NO_SWIFT_COMPILE_REASON}")
        elif ci_only(path) or linux_only_test(path, linux_tests):
            # Alone it runs no Mac tier (above); beside other files it adds none either.
            result.reasons.append(f"{path} is a CI file or a Linux-lane test {NO_SWIFT_COMPILE_REASON}")
        elif mac_release_input(path) or any(fnmatch.fnmatch(path, pattern) for pattern in BUNDLE_INPUTS):
            result.native = result.scheme = True
        elif no_swift_compile_root(path):
            # A build or packaging script, a test, Rust a build phase builds: the scheme compile reads it.
            result.scheme = True
            result.reasons.append(f"{path} is outside every Swift compile's inputs (NO_SWIFT_COMPILE_ROOTS): "
                                  f"only the app scheme compile runs {NO_SWIFT_COMPILE_REASON}")
        elif not path.startswith("Packages/"):
            # App host, Xcode project, CLI, resources and build scripts: only
            # the app scheme compiles them.
            result.native = result.scheme = True
        if generator_input(root, path):
            result.generated = True

        if path in VENDORED_PINS:
            result.vendored_pin = True
            result.everything(f"{path} is a vendored binary pin")
            continue
        if path in FULL_INPUTS:
            result.everything(f"{path} is an input of every package test")
            continue
        tree_key_hit = any(matches(path, prefix) for prefix in tree_inputs) or path in DAEMON_PATHS
        if daemon is not None:
            why = daemon.reason(path)
            # The head's graph cannot name a file the change deletes (the false skip #45420 fixed for the cmux-tui
            # jobs): a deleted path routes by the tree key's inputs, as before the graph.
            if why is None and tree_key_hit and path not in daemon.present:
                why = f"{path} is deleted at HEAD and is a tree key input: the daemon tier runs"
        elif tree_key_hit:
            why = f"{path} reaches the daemon (a tree key input)"
        else:
            why = None
        if why:
            result.daemon = True
            result.reasons.append(why)
        if any(matches(path, prefix) for prefix in SWIFT_JOB_INPUTS):
            result.swift = True
            result.reasons.append(f"{path} is a swift test job script")
        if path in FAST_TIER_INPUTS:
            result.fast_registry = True
            result.reasons.append(f"{path} is the Mac fast tier's registry or runner")

        if any(fnmatch.fnmatch(path, pattern) for pattern in BUNDLE_INPUTS):
            # The compiles ship the bundles; swift test reads none of their content (BUNDLE_INPUTS).
            shipped = {name for name in BUNDLE_TARGETS if name in graph["targets"]}
            result.native = True
            result.reasons.append(f"{path} is built into the web bundles of {', '.join(sorted(shipped))}"
                                  f" {BUNDLE_SWIFT_TEST_REASON}")

        owner = owning_target(graph, path)
        if owner is not None:
            changed_targets.add(owner)
            result.native = True
            # An executable target (the server helper) is bundled by the app
            # scheme's build phases, not linked into CmuxNextApp.
            if graph["targets"][owner]["kind"] == "executable":
                result.scheme = True
        elif path.startswith(PACKAGE) and not path.endswith(".md"):
            result.everything(f"{path} is in the CmuxNext package but in no target")
            continue
        for name, prefixes in packages.items():
            if any(under(path, prefix) for prefix in prefixes):
                users = {t for t, target in graph["targets"].items() if name in target["packages"]}
                changed_targets |= users
                result.native = result.scheme = True
                result.reasons.append(f"{path} is in local package {name}, used by {', '.join(sorted(users))}")
        for name in tests:
            if any(matches(path, read) for read in graph["targets"][name].get("reads", [])):
                result.tests.add(name)
                result.reasons.append(f"{path} is read by {name}")
                if fast.targets is None or name in fast.targets:
                    result.fast_reads = True

    if result.full:
        return result
    for job_tiers in workflow_tiers.values():
        for tier in job_tiers:
            setattr(result, tier, True)
        result.all_tests |= "swift" in job_tiers
    result.package_build = bool(changed_targets)
    for name in tests:
        if name in changed_targets or closure(graph, {name}) & changed_targets:
            result.tests.add(name)
    # A pull request into feat-cmux-next runs only this shard (2026-12-06-pr-swift-suites.md), so it holds the
    # changed suites and then the suites that use a changed type, within the filter's bounds; a wide diff keeps
    # a capped shard rather than none (2026-12-06-pr-swift-suites.md, its 2026-12-14 section).
    own = sorted(result.priority_suites)
    dependents = dependent_suites(root, graph, changed, result.tests) if result.tests and not result.all_tests else []
    kept, left = capped_suites(own, dependents)
    result.priority_suites = set(kept) & set(own)
    result.dependent_suites = set(kept) - set(own)
    if result.dependent_suites:
        result.reasons.append(f"{len(result.dependent_suites)} Swift suites use a type this change declares or extends")
    if left:
        result.reasons.append(f"{len(left)} Swift suites left out of the priority shard (over {MAX_PRIORITY_SUITES}"
                              f" names or {MAX_PRIORITY_FILTER_BYTES} bytes, its filter stalls swift-testing): "
                              + ", ".join(left[:20]) + (" ..." if len(left) > 20 else ""))
    if changed_targets & daemon_closure or changed_targets & set(DAEMON_DIRECT_TARGETS):
        result.daemon = True
        result.reasons.append(
            "changed targets reach the live-daemon suites: "
            + ", ".join(sorted(changed_targets & (daemon_closure | set(DAEMON_DIRECT_TARGETS))))
        )
    if result.tests:
        result.swift = True
    if not result.generated and any(matches(path, PACKAGE) for path in changed):
        result.reasons.append("no changed CmuxNext path is an action or settings export input: the generated files "
                              f"job would repeat the base's verdict {NO_GENERATOR_INPUT_REASON}")
    if result.swift and changed_targets and all(canary_swift_path(path) for path in changed):
        result.swift_canary_targets = canary_targets(graph, changed_targets)
        result.swift_canary = bool(result.swift_canary_targets)
        if result.swift_canary:
            result.reasons.append(
                "small CmuxNext Swift-only diff: the canary gates this pull request"
            )
    if result.webview:
        result.scheme = True
    if "dev-build" in labels and result.native:
        # The dogfood artifact a dev-build PR publishes is the scheme compile's app.
        result.scheme = True
        result.reasons.append("labeled dev-build: the scheme compile builds the dogfood app")
    if result.macos() and not result.fast_tier():
        result.reasons.append(f"the Mac fast tier's package build reads none of these files {NO_FAST_TIER_REASON}")
    return result


def swift_filter(result: Route) -> str:
    """A `swift test --filter` regex for the selected test targets ('' is all)."""
    if result.full or result.all_tests:
        return ""
    return "^(" + "|".join(sorted(result.tests)) + ")\\." if result.tests else ""


def swift_priority_filter(result: Route) -> str:
    """A regex matching the suites named by changed Swift files and the suites that use what they declare."""
    # SwiftPM names a suite as Target.Suite.Test; unlike the target filter,
    # this shard must allow the target prefix before the changed suite.
    suites = result.priority_suites | result.dependent_suites
    return ".*(" + "|".join(sorted(suites)) + ")\\." if suites else ""


def canary_swift_path(path: str) -> bool:
    return path.endswith(".swift") and any(path.startswith(prefix) for prefix in CANARY_SWIFT_PREFIXES)


def canary_targets(graph: dict, changed_targets: set[str]) -> set[str]:
    """Return buildable production targets affected by changed package targets.

    Test sources remain covered by the normal swift-test tier. Mapping a test
    target to its direct production targets keeps this lane a short module
    type-check instead of rebuilding and linking every test bundle.
    """
    targets: set[str] = set()
    for name in changed_targets:
        target = graph["targets"].get(name)
        if not target:
            continue
        if target["kind"] in {"regular", "executable"}:
            targets.add(name)
    return targets


def outputs(result: Route) -> dict[str, str]:
    flag = lambda value: "true" if value else "false"  # noqa: E731
    macos = result.macos()
    fast_tier = result.fast_tier()
    return {
        "native": flag(result.native),
        "swift_canary": flag(result.swift_canary),
        "cmuxnext_swift": flag(result.cmuxnext_swift),
        "mac_release": flag(result.mac_release),
        "cef_shim": flag(result.cef_shim),
        "macos": flag(macos),
        "fast_tier": flag(fast_tier),
        "ffi_repin": flag(result.ffi_repin),
        "scheme": flag(result.scheme or result.webview or result.full),
        "generated": flag(result.generated),
        "swift": flag(result.swift),
        "daemon": flag(result.daemon),
        "full": flag(result.full),
        "vendored_pin": flag(result.vendored_pin),
        "swift_filter": swift_filter(result),
        "swift_priority_filter": swift_priority_filter(result),
        "swift_targets": "all" if result.full or result.all_tests else " ".join(sorted(result.tests)),
        "swift_canary_targets": " ".join(sorted(result.swift_canary_targets)),
        "hot_only": flag(result.hot_only),
        "hot_layers": " ".join(sorted(result.hot_layers)),
    }


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--event", required=True)
    parser.add_argument("--changed-files", type=Path)
    parser.add_argument("--labels", default="")
    parser.add_argument("--base-rev", help="the pull request's base commit, to compare a change to the workflow")
    parser.add_argument("--github-output", type=Path)
    parser.add_argument("--summary", type=Path)
    parser.add_argument("--hot-only", action="store_true",
                        help="write only hot_only and hot_layers (HOT_ONLY_OUTPUTS), for a workflow outside "
                             "cmux-next.yml that skips its Mac part on a hot-only pull request")
    args = parser.parse_args(argv)

    changed = None
    if args.changed_files:
        changed = [line for line in args.changed_files.read_text(encoding="utf-8").splitlines() if line]
    labels = {label for label in args.labels.split(",") if label}
    base_workflow = None
    if args.base_rev and changed and WORKFLOW in changed:
        base_workflow = base_workflow_text(args.root, args.base_rev)
    repin = None
    if args.event == "pull_request" and "full-ci" not in labels:
        repin = pure_ffi_repin(args.root, changed, args.base_rev)
    result = route(args.root, args.event, changed, labels, base_workflow, repin)
    values = outputs(result)
    if args.hot_only:
        values = {key: values[key] for key in HOT_ONLY_OUTPUTS}
    lines = [f"{key}={value}" for key, value in values.items()]
    print("\n".join(lines))
    if args.github_output:
        with args.github_output.open("a", encoding="utf-8") as stream:
            stream.write("\n".join(lines) + "\n")
    if args.summary and args.hot_only:
        with args.summary.open("a", encoding="utf-8") as stream:
            stream.write(f"### hot-only route\n\nhot_only: {values['hot_only']} "
                         f"(layers: {values['hot_layers'] or 'none'})\n\n")
            for reason in dict.fromkeys(result.reasons):
                if HOT_ONLY_REASON in reason:
                    stream.write(f"- {reason}\n")
    elif args.summary:
        with args.summary.open("a", encoding="utf-8") as stream:
            stream.write("### cmux-next tiers\n\n| tier | runs |\n| --- | --- |\n")
            for key in ("generated", "native", "swift_canary", "cmuxnext_swift", "mac_release", "scheme", "swift", "daemon", "fast_tier", "full", "hot_only"):
                stream.write(f"| {key} | {values[key]} |\n")
            stream.write(f"\nSwift test targets: {values['swift_targets'] or 'none'}\n\n")
            stream.write(f"Swift canary targets: {values['swift_canary_targets'] or 'none'}\n\n")
            for reason in dict.fromkeys(result.reasons):
                stream.write(f"- {reason}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
