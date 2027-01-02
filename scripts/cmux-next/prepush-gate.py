#!/usr/bin/env python3
"""cmux-next pre-push gate: refuse a push that adds a static-check violation.

Runs, in seconds and with no build, the static checks of the "cmux-next checks" CI job
(.github/workflows/cmux-next.yml, job `checks`) plus pinned syntax tools, and fails only on what
the pushed commits ADD. Base debt never blocks a push.

Which commits are the push's own (push_range.py, shared with guardrails.py, the arch ratchet and the web lint,
so all of them judge the same range): the commits of each pushed head that none of its remote head, its
remote-tracking ref, this clone's origin/feat-cmux-next, the remote's HEAD and the integration branch it was cut
from reaches. That last one is read, not guessed: the pushed branch's configured upstream when it is a
remote-tracking ref of the pushed remote (`git worktree add -b topic origin/perf/chrome-parity` records it, for
any long-lived branch), plus the known integration refs (push_range.INTEGRATION_REFS: origin/perf/chrome-parity,
origin/main) for a branch cut with --no-track. Each is one more `--not` of git's walk, so git itself stops at the
nearest one by history; none is chosen by name, and none hides a commit nobody pushed (a local branch or another
remote's branch never counts). A push onto an integration branch itself adds none of them. With none of them
nearer, nothing changes: the base is where HEAD meets origin/feat-cmux-next. (2026-10-29: a branch cut from perf
was judged over its 9,426 commits past feat-cmux-next and refused for files it never touched.)
Their boundary is the base: the remote head for a second push (every new commit is judged, nothing pushed
before), where HEAD meets origin/feat-cmux-next for a new branch or a rebase onto it (the upstream commits the
rebase brought in are not judged; the rebased commits are), where HEAD left perf for a branch cut from perf.
A branch that merged origin/feat-cmux-next in is judged over the upstream it
merged, less what its old remote head already had over the upstream it started from (gate_own), so upstream's
changes are never the push's and an upstream removal never pays for the branch's debt. With none of those refs
in the clone, or a shallow clone cut below the pushed commits, every ref of the remote bounds the walk; when even
that gives no boundary the push is refused with what to fetch. The gate prints, per pushed head, the base it
chose and how many commits are its own.

How: the files the push changes are written into two small trees, one at the base and one at the
head, next to the check scripts (from the head) and their baselines (from each side). Every check
runs on both trees; a finding is new when the head has it and the base does not. A finding is keyed
by file, rule and the text of its source line, not its line number, so moving code is not new.

Layers (each one only on files the push changes under Packages/macOS/CmuxNext, cmux-tui, webviews, cmux-next-ios):
  scanners     the CI job's line scanners: concurrency, crash safety, dialog key hints, type scale,
               motion, scrollbars, state roots, process scan, Swift CLI, closed history, test
               notification centers, string tables, module resources, capability text, browser
               chrome icons, App Store review rules (also on cmux-next-ios/ changes), the perf
               source guard, fleet host names in gallery fixtures (also on Packages/ changes), lists draw
               only visible rows (check-visible-only.py: the visible-only-* ast-grep rules, counted per file
               against visible-only-baseline.tsv; also on Packages/Shared, Packages/iOS and cmux-next-ios changes)
  ast-grep     scripts/cmux-next/lint/ast-grep-rules: try!, blocking calls, raw font sizes, system
               dialogs, opaque glass (tree-sitter, so comments, strings and `case .alert` never match); not the
               visible-only-* rules, which the visible-only scanner ratchets per file
  swiftformat  --lint with scripts/cmux-next/lint/swiftformat.conf; local only: the pre-push hook and a plain
               local run, never --base/--head, --commits or GitHub Actions (lead 2026-10-27, made under the 2026-10-23 no-new-CI rule, since lifted)
  rustfmt      changed cmux-tui/**/*.rs through the pinned rustfmt (cmux-tui/rustfmt.toml); local only, like
               swiftformat; a file the base already left unformatted does not block
  swiftlint    swift-syntax rules only (scripts/cmux-next/lint/swiftlint.yml), no SourceKit
Tool versions are pinned in scripts/cmux-next/lint-tools.lock and downloaded once (sha256 checked)
to $CMUX_LINT_TOOLS_DIR (default ~/Library/Caches/cmux-lint-tools, ~/.cache/cmux-lint-tools on Linux).

Also on every push, whatever it changes: "Ghostty-default keys" (check-ghostty-reserved-keys.py): the
exported default keymap keeps Ghostty's split keys (schemas/keybindings/ghostty-reserved-keys.json),
and the push removes no reserved entry. CMUX_NEXT_CHECKS_SKIP_REASON does not skip it; only a
`Ghostty-defaults-OK: <the user's words>` trailer on a pushed commit does (Lawrence 2026-10-20).
Also on every push: "Sidebar look owner" (plans/cmux-next/sidebar-owner.md): a commit that changes the
sidebar package's code (CmuxNextSidebar/, not its strings, resources or mock) carries a `Sidebar-Look: <the user's words, or "no visual
change">` trailer, and a visual change also adds its entry under plans/cmux-next/sidebar-owner/ (one file per
entry, scripts/ci/entry_logs.py; editing the frozen sidebar-owner.md still counts) in the same commit.
233 sidebar commits in four days with no owner undid each other (Lawrence 2026-10-23: "why were there so
many changes to sidebar?"). CMUX_NEXT_CHECKS_SKIP_REASON does not skip it. A commit the owner logged in
that note or an entry file (its 11-character sha) passes. CI also sweeps every commit since the check landed
(`--only sidebar --commits`), so a push from an old hook copy or a cancelled CI run is still caught.
A commit that adds a new kind of sidebar row (a case of SidebarRowKey, or of a fold's SidebarDoneFoldID.Kind)
needs its Sidebar-Look quote to name that row: #49506 added an "Automatic" row under a quote that named none
(Leo 2026-11-27: "WE NEED TO NOT HAVE THOSE THINGS MERGE").
Also on every push: "Chrome layer look" (schemas/theme/chrome-layer-colors.json): a commit that changes that
file (the colours ChromeLayerColorTests reads off the sidebar, footer and titlebar in the default themes, plain
and over a picture), or a hunk of a chrome-layer token source naming a chrome token, carries a `Chrome-Look-OK:`
trailer quoting Leo: his name and his words in quotes. #39984 dimmed the sidebar for a non-Leo issue (Leo
2026-11-11: "bro why is the sidebar now a different color?"). CMUX_NEXT_CHECKS_SKIP_REASON does not skip it.
Also on every push, in any file: "Merge conflict markers": a file the push adds both a `<<<<<<< ` and
a `>>>>>>> ` line to (c779988d57d, 2026-10-22, broke CmuxNextAppTests). Nothing skips it.
Also on every push: "UI font" (check-ui-font.py): the UI font stays the macOS system font with no
letter-spacing and nothing bundled (schemas/type-scale/ui-font-pin.json; Lawrence 2026-11-07), and no
webviews default font stack names Inter. It is not skippable either; only a `Font-order: <the user's
words>` trailer changes the pin.

Also on every local run (the hook and a plain run; never --base/--head, --commits or GitHub Actions, so CI gains no
gate): "What's New highlights": each release-notes/next/highlights/*.md file the push adds or changes is validated as
the release-notary job's test (scripts/whats-new/test_digest.py, test_the_repository_highlights_validate) validates
it after the merge: digest.parse, then digest.entry_problems (scripts/whats-new/validate.py's rules: a tryIt or docs
link, at most 2 sentences, 240 characters, no internal names). Unchanged highlights are never read. The hook runs
the validator of this clone's origin/feat-cmux-next, never the pushed one (a plain run: the head's). 2026-11-01:
#30774, #31156 and #31140 each landed a highlight that turned that check red on every pull request.
Also on every local run, the same way: "What's New pictures": each New or Improved highlight the push adds names
where its picture comes from: a `gallery:` or `clip:` line, a clip spec (release-notes/next/clips/<id>.json), or a
webview *.gallery.ts(x) change on the branch (whats-new-gallery.yml picks the state). On 2026-11-08, 61 of the 166
New or Improved highlights of 21 days changed only Swift and went out with no picture (goal whats-new-pretty).
Also on every local run, the same way: "Workflow YAML parses": each .github/workflows/*.yml (and composite
action.yml) the push changes must parse at the pushed head (PyYAML, else Ruby's Psych; plus the local actionlint's
new [syntax-check] findings when it is on PATH), for a push to any branch, main and feat-cmux-next included.
CMUX_NEXT_CHECKS_SKIP_REASON does not skip it: GitHub runs no job of a workflow it cannot load (dd8b867f,
2026-11-06: no nightly for 3.5 hours). CI's "Lint every workflow" step is the backstop.
Every run, CI's fast gates too: "Cargo manifests parse (Cargo.toml)": each Cargo.toml the range changes must load
as TOML at the head (tomllib, else tomli). CMUX_NEXT_CHECKS_SKIP_REASON does not skip it: #60612 (2026-11-27)
merged a duplicate `url.workspace = true` and every pull request's `plan (changed Cargo workspaces)` went red.
Also on every local run, the same way: "Runs-on variables declare their single-host fallback": when the push changes
.github/workflows/ or .github/single-host-fallbacks.json, check-single-host-fallbacks.py (the installed copy for the
hook) refuses each runs-on variable or single-host label the head reads with no declared fallback that the base did
not already have (cmux#40221 merged two). CI runs it only with --advisory: warnings, never a red step.

Also on every local run, the same way: "Test redefinitions" (check-test-redefinitions.py): each tests/**/*.py file
the push changes may not define one name twice in one class or module body (ruff/pyflakes F811); only a
redefinition the head has and the base did not refuses. cmux#41779 landed a second `count_fetches` that replaced the
locked one, so its parallel test appended from several threads with no lock.

Also on every local run, the same way: "Every Cargo.lock matches its manifests" (cargo-locks.py check): when the push
changes any Cargo.toml or Cargo.lock, every tracked Cargo.lock in the repository is resolved with
`cargo update --workspace --locked` (index only, no build, seconds), not only the changed workspace's: a manifest
reaches other workspaces' locks through path dependencies (2026-11-10: eb4f3eb1d94 changed cmux-tui/Cargo.toml, a
direct push, and cmux-app-ffi's lock failed --locked on every pull request until #40883). It refuses only on cargo's
own lock error. CI's rust workspaces plan job runs the same check, and the base autofix rewrites a stale lock on
feat-cmux-next (base-autofix.sh --locks).

Also on every local run, the same way: "Settings exports keep their keys" (settings-export-key-drift.py): when the
push changes a settings source (schemas/settings/) or a keyed settings export (settings-schema.json, the docs settings
reference, docs/mdm/), no export may drop a key the base's export had and the head's sources still declare, or gain a
key no head source declares. Git objects only, keys only, so it is never red on the base. #43022 and #43027
(2026-11-15) carried exports regenerated at an older tree that dropped tabs.newTabApp; the Mac export comparison was
red on the base all day, so its signal was ignored.

Also on every local run, the same way: "Cargo.lock adds no new crate versions" (cargo-lock-new-versions.py): when the
push changes a Cargo.lock, every downloaded (crate, version) in each changed lock must be in some Cargo.lock at the
base, unless a pushed commit has a `Cargo-Lock-New-Versions: <why>` line (#42155 said it added no versions and added
seven). Git objects only, no cargo.

Also on every push and in CI: "Process-scan row review" (process_scan_unreviewed): a row the push adds or raises in
process-scan-baseline.tsv is a `keep` row with a reason, in a commit whose `Process-scan-OK: <path> <lines> <reviewer or
review id>` line names that path and that number. The hook reads such a row and no other raise.

Also on every local run, the same way: "Port drift" (ffi_caller_ratchet.py): every function a cmux-tui crate exports
in cmux-tui/crates/*/include/*.h has a caller in Packages/**/*.swift outside test targets, or is listed in
scripts/cmux-next/ffi-caller-baseline.txt, which only shrinks. A push that adds an uncalled export, removes its last
caller, or gives a listed one a caller without `--update` is refused; an export the app's pinned library
(Packages/macOS/CmuxNext/app-ffi-pin.json) lacks is a note until the re-pin. It runs only when the push changes a
header, the baseline, the checker or a Swift line naming a cmux_/acpmux_ function: a push that only moves the pin
(the re-pin bot's, or one by hand) is not judged. The fast gates' --advisory pass warns.
Also on every local run: "Panic ratchet allow reasons" (panic_allow_reasons): CI's Rust panic ratchet's own source scan
(rust_panic_ratchet.py allow_without_reason) over the cmux-tui crate and binding files the push changes, at HEAD: an
allow of the ratchet's lints without `reason =` (or an expect of them) is refused, a base one in a touched file too,
as CI refuses it; the counting half of that ratchet needs a clippy build and stays CI's.
Also on every local run, the same way: "Crash ratchet" (crash_ratchet_findings): the Rust classes of CI's crash
ratchet (crash_ratchet.py: unwrap, expect, panic!/unreachable!/todo!/unimplemented!, process::exit/abort, outside
test code), judged per crate over the files the push changes: a crate whose count rises in those files is refused
(2026-11-08: #39304's first head added two non-test `.lock().unwrap()`, passed the hook and CI refused it, because
the crate's count in the gate's small trees never reached its crash-safety-baseline.json row). The ratchet code is
CI's own, never a copy of its rules: the installed reviewed copy for the hook. A row the push raises with a reviewed
Crash-allow-OK commit, and a hit that moved from another crate, are allowed. A main-based push (its tree has no
CmuxNext app entry, or it left origin/main after feat-cmux-next did) runs main's own crash rule instead of
check-crash-safety.sh, which reads that feat-only file: origin/main's crash_ratchet.py when main has one, else
the installed one (main's CI has none today); a reviewed `// crash-allow: <reason>` passes there, as main keeps
no baseline to record it in.

Also on every local run (the hook and a plain run; never --commits, never under GitHub Actions, so CI
gains no gate; Lawrence 2026-10-23, since lifted): "Guardrails" (guardrails.py, plans/cmux-next/codebase-health.md):
refuses NEW unjustified @unchecked Sendable / nonisolated(unsafe) (the crash ratchet's class and escape, which
its per-module count cannot see before a push), DispatchQueue.main.async, ObservableObject/@Published, store
references in list rows, generic classes with an implicit deinit, waiting action binds, detached tasks without a
priority and bench hooks in shipped builds, in lines the push adds, and CmuxNextApp composition-root growth beyond
its wiring budget or a new App file that is not a move (`app-size`, a net count) and a new type that is not a move
in an existing App file or a moved one (`app-type`); sleeps and assumeIsolated are the scanners' rules above
(check-concurrency.sh, crash_ratchet.py), never repeated here. Warns on CmuxNextApp source growth, `// perf-hot:`
functions and OWNERS.md areas. Skip one push with
CMUX_GUARDRAILS_SKIP_REASON="<rule>[,<rule>]: <why>" (it skips only the named rules); the guardrails get the
gate's own ranges (above), so lines a push only brings in from origin/feat-cmux-next (a merge or rebase onto
it) never count; --no-guardrails turns it off for a manual run.
The guardrails include the arch ratchet (guardrails.py runs arch-ratchet.py; plans/cmux-next/arch-ratchet.json):
it refuses a push that raises the total of an architecture count (layer edges, stateful singletons, global
mutable statics, assumeIsolated outside seam adapters, app broadcast names, observer sites; arch_counts.py
defines them), counting only the files the push changes (a move between packages passes), or that raises the
json's own totals; its rule modules (arch_rules/, the layer gate) refuse what they find. guardrails' ratchet
starts on a thread before the scanners, so a push pays what is left of it at the guardrails (its cost is the
Swift files it reads and analyzes; --timings prints the wait). Its one escape is a dated exception in
arch-ratchet.json; --no-guardrails turns it off for a manual run; it fails open.

No new committed generated files (GENERATED_CHECK, every run, CI's fast gates too): a file the push adds that a
generator in scripts/ci/generated-files.json writes, or that is named or headed as generated, and that no
"committed" generator covers, refuses the push (generated_files_guard.py added: git objects only, under a second;
2026-11-22, #49757 committed a settings-sources output the SwiftPM build plugin makes, and the package stopped
compiling). CI's full guard (cmux-next-guards.yml) still judges hand edits, rule changes and the baseline.

Committed generated files are fresh (GENERATED_FRESH_CHECK, local runs only like the highlights): when the push
changes a "committed" generator's generator, inputs or outputs (generated-files.json, a pure-Python gen-*.py with
--check) and the checkout is the pushed head with no uncommitted edits, the generator's --check runs there; a stale
one is run for real (the fix lands in the checkout) and the push is refused until the rewritten files are committed.

Not here (they stay on CI and the fleet): the other generators (cargo, node and gofmt ones), god types and Rust
function counts, the app size cap, script tests, Swift and Rust builds and tests. A file the push grows past its
god-file line budget is only named, never refused (god_file_warning).

  scripts/cmux-next/prepush-gate.py                  # what HEAD adds over the integration branch it left
  scripts/cmux-next/prepush-gate.py --base A --head B  # exactly what B adds over A
  scripts/cmux-next/prepush-gate.py --pre-push       # the hook: reads pre-push stdin
  scripts/cmux-next/prepush-gate.py --commits A..B   # CI: each commit against its parent, named
Escape hatch for one push: CMUX_NEXT_CHECKS_SKIP_REASON="<check> fails in files this push does not
touch (base <sha>)". The reason is printed; say it in your report.
"""
from __future__ import annotations

import argparse
import ast
import collections
import concurrent.futures
import ctypes
import contextlib
import fcntl
import hashlib
import importlib.util
import io
import json
import os
import platform
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import sysconfig
import tarfile
import tempfile
import threading
import time
import urllib.request
import zipfile
from pathlib import Path
from typing import NamedTuple
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

# Full remote-tracking names, never `origin/feat-cmux-next`: git reads a short name as a local branch of that name
# (refs/heads/origin/feat-cmux-next, which some tool creates) when one exists (push_range.UPSTREAM, 2026-11-20).
# Reports print them without refs/remotes/.
DEFAULT_BASE_REFS = ("refs/remotes/origin/feat-cmux-next",)
PKG = "Packages/macOS/CmuxNext"
SCRIPTS = "scripts/cmux-next"
SCOPES = (PKG + "/", "cmux-tui/", "webviews/")
# The paths the trees hold: SCOPES and the Swift outside the macOS package some scanners judge (the visible-only
# ratchet's Packages/Shared, Packages/iOS and cmux-next-ios; the App Store rules' cmux-next-ios).
CHANGED_SCOPES = SCOPES + ("Packages/Shared/", "Packages/iOS/", "cmux-next-ios/")
# Where a RATCHET_BASELINES row may name a file its scanner reads: CHANGED_SCOPES and the state-roots scanner's extra
# scopes (its SCANNERS entry). ratchet_row_files puts those files in both trees so the row is judged against them.
RATCHET_ROW_SCOPES = CHANGED_SCOPES + ("Packages/macOS/", SCRIPTS + "/")
SWIFT_SCOPE = PKG + "/"
# Files a scanner reads besides the changed ones: present in both trees, so they never differ.
CONTEXT = (
    PKG + "/Package.swift",
    PKG + "/Sources/CmuxNextApp/CmuxNextApp.swift",
    PKG + "/Sources/CmuxNextIcons/IconName+Members.swift",
    PKG + "/Sources/CmuxNextIcons/Resources/icon-catalog.json",
    "cmux.xcodeproj/project.pbxproj",
    "cmux-next-ios/project.yml",
    "schemas/motion-scale/motion-scale.json",  # check-motion-tokens.py reads the scale's steps
    "schemas/surface-materials/surface-materials.json",  # check-surface-materials.py reads the manifest
    "backend/apps/api/wrangler.jsonc",  # check-build-spaces.py reads every Durable Object binding
    "backend/apps/api/src/build-space.ts",  # and its two lists of them
    PKG + "/app-ffi-pin.json",  # check-app-ffi-manifest.py reads the pin
    "scripts/ci/app_ffi_pin.py",  # through the one reader the re-pin uses
)
# The cloud API Worker's sources: only check-build-spaces.py reads them.
BUILD_SPACES_SCOPE = "backend/apps/api/"
# Check code outside scripts/cmux-next: check-package-dependency-lists.py imports the masker from scripts/ (an installed
# copy reads its own, beside it). Like the check code, it is the head's on both sides.
CHECK_CODE = ("scripts/swift_source_mask.py",)
DATA_SUFFIXES = (".tsv", ".json")
# A push that changes the manifest can drop a dependency an unchanged file imports: the dependency check then
# needs every Swift file of the package, not only the changed ones. It alone gets trees with them all (DEPS_CHECK):
# in the shared trees every other scanner would scan the whole package too (44 s instead of 2 s, measured on a
# manifest-only push).
MANIFEST = PKG + "/Package.swift"
MANIFEST_SOURCES = (PKG + "/Sources/", PKG + "/Tests/")
SPAWN_OWNER_CHECK = "Every spawn has an owner (cmux_scope::Scope, cmux_process::Child; cmuxterm-hq#9096)"
DEPS_CHECK = "Package dependency lists sorted"
VISIBLE_ONLY_CHECK = "Lists draw only visible rows (check-visible-only.py, visible-only-baseline.tsv)"
# The ast-grep rules whose hits that scanner counts per file against its baseline: the ast-grep layer leaves them out,
# so a hit is judged once, by count (an edit to a listed line is not a new hit).
RATCHETED_RULE_PREFIX = "visible-only-"
SURFACE_MATERIALS_CHECK = "Each surface's material is one its kind allows (design/surface-materials.md)"
# The check reads its manifest and every file it judges, not only the changed ones: it gets each side's whole set.
SURFACE_MATERIALS_DATA = "schemas/surface-materials/"
SURFACE_MATERIALS_CHECKER = "scripts/cmux-next/check-surface-materials.py"
SURFACE_MATERIALS_SOURCES = (PKG + "/Sources/", "webviews/src/ui/", "webviews/src/agent-session/")
# Its finding that a baseline import is gone, and the hint line it prints under any finding.
STALE_PAIR = re.compile(r": IMPORT_BASELINE lists (.+?), which is declared or gone now")
DEPS_HINT = "One dependency per line"
DEPS_CHECKER = "scripts/cmux-next/check-package-dependency-lists.py"
APPKIT_INIT_TRAPS_CHECK = "AppKit subclasses carry no unimplemented-initializer traps"
APPKIT_INIT_TRAPS_CHECKER = "scripts/cmux-next/check-appkit-init-traps.py"

# (CI step name, command, path prefixes that make it run). {root} is the tree, {pkg} its CmuxNext
# package, {s} its scripts/cmux-next. Mirrors the job's steps; tests/test_cmux_next_prepush_gate.py
# keeps this list in step with the workflow.
# The exit codes each scanner's verdicts use (audited 2026-11-11): 0 for none and 1 for findings, all of them. Exit 2
# is a refusal to judge in check-crash-safety.sh (not a git checkout), check-state-roots.sh, check-no-process-scan.py,
# check-no-raw-spawn.py, check-no-raw-flock.py, check-display-writes.py and check-visible-only.py (a bad baseline row;
# for the last also an ast-grep failure); any other code, or a signal, is no verdict either. A scanner whose verdicts
# use other codes names them here.
SCANNER_VERDICT_CODES: dict[str, tuple[int, ...]] = {}
DEFAULT_VERDICT_CODES = (0, 1)

SCANNERS = (
    ("Dialog buttons show their keys (u2647)", ["python3", "-I", "{s}/check-dialog-key-hints.py", "{root}"], (PKG + "/", "webviews/")),
    ("Main-thread concurrency", ["/bin/bash", "{s}/check-concurrency.sh", "{pkg}"], (PKG + "/", "Packages/Shared/")),
    ("Crash safety", ["/bin/bash", "{s}/check-crash-safety.sh", "{pkg}"], (PKG + "/", "cmux-tui/")),
    ("Type scale", ["python3", "-I", "{s}/check-swift-type-scale.py", "--root", "{root}",
                    "--baseline", "{s}/swift-type-scale-baseline.tsv"], (PKG + "/",)),
    ("Motion tokens", ["/bin/bash", "{s}/check-motion.sh", "{pkg}"], (PKG + "/",)),
    ("Motion and colour tokens", ["python3", "-I", "{s}/check-motion-tokens.py", "--root", "{root}"],
     # Only paths the gate diffs (SCOPES); CI's step reads the whole tree, the first-party apps and the Rust tokens.
     (PKG + "/", "webviews/src/", "cmux-tui/crates/acpmux/web/")),
    ("Overlays are glass, never solid", ["python3", "-I", "{s}/check-overlay-glass.py", "{root}"], (PKG + "/",)),
    # Aziz 2026-12-05: "replace each with the real native API-backed scroll edge effect ... Add a guard so fake ones
    # can't come back." A hand-drawn top or bottom scroll edge (a fade, mask, scrim or material strip) fails.
    ("Scroll edges are the system's (no hand-drawn fades)",
     ["python3", "-I", "{s}/check-native-scroll-edges.py", "{root}"],
     (PKG + "/Sources/", "Packages/Shared/", "Packages/iOS/", "cmux-next-ios/",
      "scripts/cmux-next/check-native-scroll-edges.py", "scripts/cmux-next/native-scroll-edges-baseline.tsv")),
    (SURFACE_MATERIALS_CHECK,
     ["python3", "-I", "{s}/check-surface-materials.py", "{root}"],
     (PKG + "/", "webviews/src/", "schemas/surface-materials/", "scripts/cmux-next/check-surface-materials.py")),
    ("Scrollbars thin, one style", ["/bin/bash", "{s}/check-scrollbars.sh", "{root}"], (PKG + "/", "webviews/")),
    # Lawrence 2026-11-12: "roundness of all buttons should match roundness of tabs/workspaces".
    ("Buttons round as tabs", ["python3", "-I", "{s}/check-button-radius.py", "{root}"], (PKG + "/", "webviews/src/")),
    # Lawrence 2026-11-15: "all dialogs needs concentric padding with buttons inside".
    ("Containers concentric with their buttons", ["python3", "-I", "{s}/check-concentric-containers.py", "{root}"],
     (PKG + "/", "webviews/src/", "scripts/cmux-next/check-concentric-containers.py",
      "scripts/cmux-next/concentric-containers-baseline.txt")),
    # Lawrence 2026-11-15: "for all buttons ... we only want to have different bg color on mousedown".
    ("Buttons change only their fill when pressed", ["python3", "-I", "{s}/check-pressed-state.py", "{root}"], (PKG + "/", "webviews/src/")),
    ("No literal state roots (per-build isolation S7, cx-is1kf.8)", ["/bin/bash", "{s}/check-state-roots.sh", "{root}"],
     # Also its Classic ids check (goal next-zero-classic-footprint-all-surfaces): every macOS package and the scripts.
     SCOPES + ("Packages/macOS/", "scripts/cmux-next/")),
    ("No process scanning (holders register themselves, plans/cmux-next/pty-holder.md 4)",
     ["python3", "-I", "{s}/check-no-process-scan.py", "{root}"], SCOPES),
    # Leo 2026-11-21: "i wonder if there's a script or some kinda tool we can build to simply get rid fo the prompt?"
    # A keychain or LocalAuthentication call with no no-UI guard can stop an unattended Mac on a panel.
    ("Keychain calls never prompt unattended (keychain-prompt ratchet)",
     ["python3", "-I", "{s}/check-keychain-no-prompt.py", "{root}"],
     (PKG + "/Sources/", "Packages/macOS/CmuxPhonePush/", "Packages/Shared/",
      "scripts/cmux-next/check-keychain-no-prompt.py", "scripts/cmux-next/keychain-no-prompt-baseline.tsv")),
    ("No raw spawns in the daemon (cmux_process, reviews of pl-holder-11)",
     ["python3", "-I", "{s}/check-no-raw-spawn.py", "{root}"], ("cmux-tui/", "scripts/cmux-next/raw-spawn-baseline.tsv")),
    (SPAWN_OWNER_CHECK,
     ["python3", "-I", "{s}/check-spawn-owner.py", "{root}"], ("cmux-tui/", "scripts/cmux-next/spawn-owner-baseline.tsv")),
    # Lawrence 2026-11-16: "think of root cause fixes ... that make focus stealers easier to audit in central place".
    ("Keyboard moves go through the focus route (plans/cmux-next/focus-loss-AUDIT.md)",
     ["python3", "-I", "{s}/check-focus-routes.py", "{root}"], (PKG + "/", "webviews/src/", "scripts/cmux-next/focus-routes-baseline.tsv")),
    ("No raw file locks (cmux_file_lock::FileLock, lane c-agenthost lock audit)",
     ["python3", "-I", "{s}/check-no-raw-flock.py", "{root}"], ("cmux-tui/", "scripts/cmux-next/raw-flock-baseline.tsv")),
    # The display-pass audit (2026-12-07): a view marked while Core Animation displays the layers (updateLayer,
    # viewWillDraw, draw) makes AppKit display the window a second time in the same commit and walk every layer of
    # the app: 28% of the main thread's busy samples in an idle sidebar flick.
    ("A display hook writes layers only (display-pass audit)",
     ["python3", "-I", "{s}/check-display-writes.py", "{root}"],
     (PKG + "/Sources/", "scripts/cmux-next/check-display-writes.py", "scripts/cmux-next/display-writes-baseline.tsv")),
    ("No app id special cases (zero first-party privilege, docs/app-store-platonic-ideal.md 5)",
     ["python3", "-I", "{s}/check-app-id-special-cases.py", "{root}"],
     (PKG + "/", "cmux-tui/", "first-party-apps/", "scripts/cmux-next/app-id-special-cases-baseline.tsv")),
    ("No Swift CLI (the cmux CLI is Rust, plans/cmux-next/cli.md)", ["/bin/bash", "{s}/check-no-swift-cli.sh", "{root}"], (PKG + "/",)),
    ("No Swift closed history (the daemon owns it, plans/cmux-next/reopen-closed.md 9)",
     ["/bin/bash", "{s}/check-no-swift-closed-history.sh", "{root}"], (PKG + "/",)),
    ("Tests inject their notification center", ["/bin/bash", "{s}/check-test-notification-centers.sh", "{pkg}"], (PKG + "/",)),
    # Leo 2026-11-29: "this is lint level stuff you would've seen block scompiles and thereforeshouldnt merge".
    ("Test arguments read no main-actor value", ["python3", "-I", "{s}/check-test-arguments-isolation.py", "--root", "{root}"],
     (PKG + "/", "Packages/Shared/", "scripts/cmux-next/check-test-arguments-isolation.py")),
    # Nightly 1.0.0-nightly.4675756871301 (cmux#71504/#72356/#72444): MenuFieldEditor trapped in _swift_stdlib_reportUnimplementedInitializer.
    (APPKIT_INIT_TRAPS_CHECK,
     ["python3", "-I", "{s}/check-appkit-init-traps.py", "--root", "{root}"],
     ("Packages/macOS/", "Packages/Shared/", "Packages/iOS/", APPKIT_INIT_TRAPS_CHECKER)),
    ("String tables (21 languages)", ["/bin/bash", "{s}/check-l10n.sh", "{root}"], (PKG + "/",)),
    ("Module resource bundles", ["/bin/bash", "{s}/check-module-resources.sh", "{pkg}"], (PKG + "/",)),
    ("Capability texts never say update the app", ["python3", "-I", "{s}/check-capability-text.py", "--root", "{root}"], ("cmux-tui/",)),
    ("Browser chrome icons", ["python3", "-I", "{s}/lint-browser-chrome-icons.py"], (PKG + "/",)),
    ("App Store review rules (cmux-next-ios intents, Info.plist)",
     ["python3", "-I", "{s}/check-app-store-rules.py", "--source", "{root}"],
     ("cmux-next-ios/", "Packages/iOS/", "Packages/Shared/")),
    ("Perf source guard (no window capture or CATransaction.flush)",
     ["python3", "-I", "{s}/check-perf-source-guard.py", "{root}"], (PKG + "/",)),
    ("No fleet host names in gallery fixtures",
     ["python3", "-I", "{s}/check-fixture-host-names.py", "{root}"], ("Packages/", "webviews/src/", "cmux-tui/")),
    # Leo 2026-11-18: "we draw the visible area, right? ... there are so many places where I'm pretty sure we're just
    # drawing the whole list. And we need to be able to guard against that."
    (VISIBLE_ONLY_CHECK, ["python3", "-I", "{s}/check-visible-only.py", "{root}"],
     (PKG + "/Sources/", "Packages/Shared/", "Packages/iOS/", "cmux-next-ios/", "scripts/cmux-next/visible-only-baseline.tsv")),
    # A target's new import of another local target must be declared (2026-10-29: a63986a4 and e875485c each pushed
    # an undeclared test import straight to feat-cmux-next and turned this CI step red on every pull request).
    # Pure Python, no build: it reads the manifest and the pushed Swift files.
    ("Package dependency lists sorted",
     ["python3", "-I", "{s}/check-package-dependency-lists.py", "{pkg}/Package.swift"], (PKG + "/",)),
    # 2026-11-29: #43444 ended the targets list `] + [appFFI, .plugin(...)]`, a shape the pin reader refuses; nothing
    # on its pull request read it, and every FFI re-pin failed for five hours after it (run 46236175223).
    ("Check the app FFI pin (manifest shape)", ["python3", "-I", "{s}/check-app-ffi-manifest.py", "{root}"],
     (PKG + "/Package.swift", PKG + "/app-ffi-pin.json", "scripts/ci/app_ffi_pin.py")),
    # Dev builds do not intertwine (AGENTS.md "Dev builds are separate"): every Durable Object binding is classified
    # per build or account-wide, and no entry point or object reaches an object outside its build space.
    ("Build spaces (backend/apps/api/src/build-space.ts)",
     ["python3", "-I", "{s}/check-build-spaces.py", "{root}"], (BUILD_SPACES_SCOPE, "scripts/cmux-next/check-build-spaces.py")),
    # The user, 2026-11-16: "for dev builds we must make sure that all such values and configurations have a dev
    # build isolation that prevents each dev build from deriving state from each other even from prod." A new path
    # every build shares (~/.config/cmux, a fixed Application Support or Caches folder, Keychain service or defaults
    # suite) needs BuildStatePaths or a reviewed row in dev-build-state-baseline.tsv.
    ("Dev build state is its own (BuildStatePaths)",
     ["python3", "-I", "{s}/check-dev-build-state.py", "{root}"],
     (PKG + "/Sources/", "cmux-tui/crates/", "scripts/cmux-next/check-dev-build-state.py",
      "scripts/cmux-next/dev-build-state-baseline.tsv")),
)

# Ghostty's default split keys stay Ghostty's (Lawrence 2026-10-20, after 2f3e1f95983).
RESERVED_CHECK = "Ghostty-default keys (schemas/keybindings/ghostty-reserved-keys.json)"
CONFLICT_CHECK = "Merge conflict markers"
# A workflow GitHub cannot load runs no job at all: dd8b867f (2026-11-06, a direct commit) left an unquoted `: ` in a
# nightly.yml input description, every push made a 0-job failed run and no nightly built for 3.5 hours.
WORKFLOW_CHECK = "Workflow YAML parses (.github/workflows, .github/actions)"
WORKFLOW_FILE = re.compile(r"^\.github/(?:workflows/[^/]+|actions/.+/action)\.ya?ml$")
# A Cargo.toml TOML cannot load stops its whole workspace: #60612 (2026-11-27) merged a second `url.workspace = true`
# into cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml, cargo refused the manifest, and every pull request's
# `plan (changed Cargo workspaces)` failed in rust-workspaces.py's tomllib read until #62073 dropped the key.
CARGO_MANIFEST_CHECK = "Cargo manifests parse (Cargo.toml)"
CARGO_MANIFEST_HINT = ("Fix the manifest: a key may appear once per table (a duplicate dependency line is the usual "
                       "cause), then push. Cargo cannot load a Cargo.toml that does not parse, so no crate of its "
                       "workspace builds and no skip reason passes it.")
# Hand-typed motion-scale literals in webviews TS/TSX scripts (e.g. `cachedLagMs = 120`, `{ atMs: 120 }`, `"180ms"`):
# check:design-tokens fails PRs in CI 10+ minutes later with zero baseline allowance. Pure Python on git blobs (<50 ms).
WEBVIEWS_MOTION_LITERALS_FILE = "webviews_motion_literals.py"
WEBVIEWS_MOTION_LITERALS_CHECK = "Webviews script motion literals (check:design-tokens)"
WEBVIEWS_MOTION_LITERALS_HINT = (
    "Import motion durations/curves from `webviews/src/motion/scale.generated.ts` "
    "(`MOTION_MS.quick/micro/standard/large`, `MOTION_EASE_OUT`, `MOTION_SETTLE`) or mark a "
    "non-motion timer with `// motion-allow: <reason>` on the same or preceding line. "
    "Verify locally: `cd webviews && bun scripts/check-design-tokens.ts --files <file>`."
)
WORKFLOW_HINT = ("Fix the workflow: quote a value that holds `: ` or ` #` (description: \"a: b\"), then push. GitHub "
                 "cannot load a workflow that does not parse and runs none of its jobs, so no skip reason passes it.")
# Ruby's Psych (libyaml), the parser a Mac without PyYAML still has: it parses only, it builds no objects.
RUBY_YAML_PARSE = """require 'psych'
begin
  Psych.parse_stream($stdin.read)
rescue Psych::SyntaxError => e
  puts "#{e.line}:#{e.column}: #{[e.problem, e.context].compact.join(' ')}"
  exit 1
end
"""
# A runs-on variable with no declared fallback (cmux#40221 merged two; the build-fleet policy test read this repository
# live and went red after the merge). Local only: ci-guards.yml runs the same script with --advisory, warnings only.
FALLBACKS_CHECK = "Runs-on variables declare their single-host fallback (.github/single-host-fallbacks.json)"
FALLBACKS_SCRIPT = "scripts/cmux-next/check-single-host-fallbacks.py"
FALLBACKS_DECLARATION = ".github/single-host-fallbacks.json"
# A Rust port that stops at step A: a C ABI function with no Swift caller (cmuxterm-hq
# docs/architecture/consolidation-2026-11-12.md: 0 of 28 cmux-daemon-conn-core functions called). Local only, like
# the workflow parse (the 2026-10-23 no-new-CI rule, since lifted); the fast gates' --advisory pass names it as a warning.
PORT_DRIFT_CHECK = "Port drift (ffi_caller_ratchet.py: every exported cmux-tui C function has a Swift caller)"
PORT_DRIFT_SCRIPT = SCRIPTS + "/ffi_caller_ratchet.py"
PORT_DRIFT_HEADER = re.compile(r"^cmux-tui/crates/[^/]+/include/[^/]+\.h$")
PORT_DRIFT_NAME = re.compile(r"\b(?:cmux|acpmux)_\w+")
PORT_DRIFT_TIP = "refs/remotes/origin/feat-cmux-next"  # drift already here is not a push's (port_drift)
# The production journey's schedule registers from main, so main's copy of this workflow is what runs; only the
# scripts come from feat-cmux-next. cmux#43781's --preclaim-login sat on feat-cmux-next's copy and never reached
# production until cmux#43866 synced main's. Local only (Lawrence's 2026-10-23 no-new-CI rule, since lifted).
#
# Every scheduled workflow is held the same way (cmuxterm-hq docs/investigations/2026-11-18-boneheaded-designs.md
# section 10: thirteen scheduled files existed only here and never fired, and all 33 on both branches differed): a push
# that changes a workflow with a `schedule:` is refused when main has no copy of it (the schedule never fires) or when
# its jobs or crons now differ from main's, unless a pushed commit names the main twin in a `Main-Twin:` trailer.
# A file whose main copy is another workflow under the same path (other job names or triggers before the push:
# classic's nightly.yml beside NEXT's) has no twin to open: only its crons are held (cmux#44131).
# NO_MAIN_TWIN lists the scheduled files that stay here on purpose, each with why.
MAIN_TWIN_CHECK = "Scheduled workflows match main's (a schedule runs main's copy)"
MAIN_TWIN_FILE = ".github/workflows/cloud-journey-prod.yml"  # compared whether or not it has a schedule
MAIN_TWIN_DIR = ".github/workflows/"
MAIN_TWIN_REF = "refs/remotes/origin/main"
MAIN_TWIN_SCHEDULE = re.compile(r"^  schedule:[ \t]*(#.*)?$", re.MULTILINE)
MAIN_TWIN_CRON = re.compile(r"^\s*-\s*cron:\s*['\"]?([^'\"#\n]+?)['\"]?\s*(#.*)?$", re.MULTILINE)
NO_MAIN_TWIN = {
    "ios-testflight.yml": "a TestFlight delivery workflow (secrets, uploads): turning its schedule on is its owner's call",
    "ios-internal-nightly-trigger.yml": "the INTERNAL nightly builder's trigger: turning it on is the nightly owner's call",
    "nightly-next-cua-signed-host.yml": "an hourly nightly-next Mac check: turning it on is the nightly owner's call",
}
MAIN_TWIN_TRAILER = re.compile(r"^Main-Twin:[ \t]*\S", re.MULTILINE)
# feat-cmux-next's `environment: {name, deployment: false}` and main's `environment: NAME` are one setting to compare.
MAIN_TWIN_ENV_BLOCK = re.compile(r"^(\s*)environment:\n\s+name: (\S+)\n\s+deployment: false$")
MAIN_TWIN_HINT = ("Open the same change against main (`gh pr create --base main`; workflows land there under the CI "
                  "exception), then add a `Main-Twin: <that PR's URL>` trailer to this commit and push again.")
FALLBACKS_HINT = ("Declare each name in .github/single-host-fallbacks.json (variables.NAME or labels.LABEL: the "
                  "`fallback` that takes the job and `after_minutes`), then push. Check with "
                  "`python3 scripts/cmux-next/check-single-host-fallbacks.py`.")
# A test file that defines one name twice in one body keeps only the last (ruff/pyflakes F811): cmux#41779's second
# `count_fetches` replaced the locked one and its parallel test appended without the lock. Local only, like SwiftFormat.
REDEFINITION_CHECK = "Test redefinitions (scripts/cmux-next/check-test-redefinitions.py)"
REDEFINITION_SCRIPT = SCRIPTS + "/check-test-redefinitions.py"
REDEFINITION_FILE = re.compile(r"^tests/.+\.py$")
# What follows `<path>:` on a checker line. The path is never read from the text (a test path may hold `:`, and a
# `[^:]+` path pattern then matched nothing, so a finding or an older checker's parse error with exit 1 read as clean:
# #41827 review, F1); it is the one of the files the gate passed that the line starts with (redefinition_record).
REDEFINITION_REST = re.compile(r"^\d+: (?:(?P<what>.+?) redefines line \d+|(?P<unparsed>does not parse): )")
# The checker's own stderr summaries; any other line on a run that exits 1 is output the gate cannot read.
REDEFINITION_SUMMARY = re.compile(r"^\d+ redefinition\(s\) in tests/ |^a tests/ file does not parse")
REDEFINITION_HINT = ("Keep one definition of each name: Python keeps only the last `def` of a name in a class or module, "
                     "so the earlier one never runs (a lock it held, a fixture it set up, a test it was). Merge what "
                     "the two did into the one that stays, then push.")
CARGO_LOCK_CHECK = "Every Cargo.lock matches its manifests (scripts/cmux-next/cargo-locks.py)"
CARGO_FILE = re.compile(r"(^|/)Cargo\.(toml|lock)$")
CARGO_LOCKS_SCRIPT = SCRIPTS + "/cargo-locks.py"
# The gate's outer limit on the lock check, and the deadline it gives the check inside it: the check ends its own
# resolves by then and reports what it could not judge, so this limit is never what ends it (cmux#41742 review F2).
CARGO_LOCKS_TIMEOUT = 300
CARGO_LOCKS_DEADLINE = CARGO_LOCKS_TIMEOUT - 45
# A changed Cargo.lock adds no (crate, version) that no base Cargo.lock has, unless a pushed commit says so
# (2026-11-12: #42155 called itself a lock alignment that added no versions and added seven).
NEW_VERSIONS_CHECK = "Cargo.lock adds no new crate versions (scripts/cmux-next/cargo-lock-new-versions.py)"
NEW_VERSIONS_SCRIPT = SCRIPTS + "/cargo-lock-new-versions.py"
NEW_VERSIONS_HINT = ("A changed Cargo.lock uses a crate version that no Cargo.lock on the base has. If the change means "
                     "to add it, say so: add a line `Cargo-Lock-New-Versions: <why>` to a pushed commit's message "
                     "(and the PR body). Otherwise pin it to a version a base lock already has "
                     "(`cargo update -p NAME --precise VERSION`).")
# A settings export keeps every key the base's export had and the sources declare, and gains none they do not
# (2026-11-15: #43022 and #43027 carried exports from an older tree without tabs.newTabApp).
GENERATED_CHECK = "No new committed generated files (scripts/ci/generated_files_guard.py added)"
GENERATED_SCRIPT = "scripts/ci/generated_files_guard.py"
GENERATED_HELPER = "scripts/ci/ci_process_tree.py"  # the guard imports it from beside itself
SETTINGS_KEYS_CHECK = "Settings exports keep their keys (scripts/cmux-next/settings-export-key-drift.py)"
SETTINGS_KEYS_SCRIPT = SCRIPTS + "/settings-export-key-drift.py"
SETTINGS_KEYS_PATHS = ("schemas/settings/", "web/data/next-docs/settings-reference.generated.json", "docs/mdm/")
SETTINGS_KEYS_HINT = ("A settings export lost a key its source declares, or has one no source declares: it was "
                      "regenerated at another tree. Regenerate the exports at this head on the fleet "
                      "(scripts/cmux-next/regenerate-settings-exports.sh; its header has the command) and apply the "
                      "patch; never hand-edit them. On a merge conflict in an export, take the base's side first.")
CARGO_HINT = ("Fix the locks: run `scripts/cmux-next/cargo-locks.py fix` (it runs `cargo update --workspace` in each "
              "stale workspace, which rewrites only what the manifests now need), commit the Cargo.lock files, then "
              "push. A manifest change in one workspace can leave another workspace's lock stale (eb4f3eb1d94).")
# cmux#55547: #51769 added 3 keys to a string catalog and its diff rewrote 281k lines: its base merges ran main's older
# trusted merge driver, which put the branch's text and order back over the base's. Compared with the push's merge base
# with feat-cmux-next, so a base merge's own changes never count. CI's fast gates run it on BASE..MERGE.
XCSTRINGS_CHECK = "String catalogs edited in place (scripts/cmux-next/check-xcstrings-diff.py)"
XCSTRINGS_SCRIPT = SCRIPTS + "/check-xcstrings-diff.py"
XCSTRINGS_HINT = ("A string catalog was re-serialized, not edited: take the merge base's text back (git checkout "
                  "$(git merge-base HEAD origin/feat-cmux-next) -- <catalog>) and add or remove keys in place with "
                  "scripts/xcstrings-edit.py. After a base merge, rerun scripts/install-git-hooks.sh from a feat-cmux-next "
                  "checkout (the clone's trusted merge driver may be main's older copy) and redo the merge. A deliberate "
                  "reformat: an `Xcstrings-Reformat: <why>` commit trailer.")
SIDEBAR_CHECK = "Sidebar look owner (plans/cmux-next/sidebar-owner.md)"
SIDEBAR_VIEWS = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/"
# The sidebar package's code, not only Views/: a702 (9a2fceefbbb, 2026-10-25) changed the pinned section from tiles
# to rows in Sections/ and the gate never asked. Strings and resources (copy, catalogs) and the mock are left out.
SIDEBAR_CODE = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/"
SIDEBAR_EXEMPT = ("Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Resources/",
                  "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Mock/",
                  "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Strings")
SIDEBAR_NOTE = "plans/cmux-next/sidebar-owner.md"
# New entries, one file each (scripts/ci/entry_logs.py ENTRY_LOGS): two PRs adding entries never touch one line. The
# frozen note had 47 GitHub conflicts among 96 PRs in the 14 days to 2026-11-25 (scripts/ci/conflict_hotspots.py).
SIDEBAR_ENTRIES = "plans/cmux-next/sidebar-owner/"
SIDEBAR_TRAILER = re.compile(r"^Sidebar-Look:[ \t]*(\S.*)$", re.MULTILINE)
SIDEBAR_NO_VISUAL = re.compile(r"^no visual change\b", re.IGNORECASE)
# A new kind of sidebar row (a case added to `SidebarRowKey`, or to a fold's `SidebarDoneFoldID.Kind`) needs words in the
# Sidebar-Look quote that name it. #49506 added an "Automatic (N)" fold row, shown by default, under a Leo quote
# that asked for fewer sessions in the sidebar and named no row (Leo 2026-11-27: "what is automatic!? ...
# WE NEED TO NOT HAVE THOSE THINGS MERGE"); #55721 removed it. The file -> the enum whose cases are row kinds.
SIDEBAR_ROW_KINDS = {f"{SIDEBAR_CODE}Logic/SidebarRow.swift": "SidebarRowKey",
                     f"{SIDEBAR_CODE}Logic/SidebarLayout+DoneFold.swift": "Kind"}
SIDEBAR_QUOTED = re.compile(r"[\"“]([^\"“”]{3,})[\"”]")
# Words of a case name that say nothing about which row it is.
SIDEBAR_KIND_GENERIC = frozenset(("fold", "row", "rows"))
# The chrome layer (sidebar, footer, titlebar) keeps its colour unless Leo asks (#39984 laid a 20% black dim on the
# sidebar for a non-Leo issue; Leo 2026-11-11: "bro why is the sidebar now a different color?", reverted by #41047).
# ChromeLayerColorTests holds the colours each region paints in the default dark and light themes, plain and over a
# picture, against CHROME_VECTORS; a commit that changes that file, or a hunk of a chrome-layer token source that
# names a chrome token, needs a `Chrome-Look-OK:` trailer quoting Leo: his name and his words in quotes.
CHROME_CHECK = "Chrome layer look (schemas/theme/chrome-layer-colors.json)"
CHROME_VECTORS = "schemas/theme/chrome-layer-colors.json"
CHROME_SOURCES = (f"{PKG}/Sources/CmuxNextDesign/Palette.swift",
                  f"{PKG}/Sources/CmuxNextDesign/PaletteDynamic.swift",
                  f"{PKG}/Sources/CmuxNextDesign/MainPane.swift",
                  f"{PKG}/Sources/CmuxNextSidebar/Views/SidebarStyle.swift",
                  f"{PKG}/Sources/CmuxNextSidebar/Views/SidebarContainerView.swift",
                  f"{PKG}/Sources/CmuxNextSidebar/Logic/SidebarTunables.swift",
                  f"{PKG}/Sources/CmuxNextApp/WindowRootView+Surface.swift",
                  "Packages/Shared/CmuxTheme/Sources/CmuxTheme/ThemeTokens.swift")
CHROME_TOKENS = re.compile(r"\b(surfaceDim\w*|sidebarDim|sidebarBackground|windowBackground|surfaceBackground|"
                           r"chromeBackground|sidebarStep|mainPaneChromeShade|mainPaneShade\w*|applySurfaceFill|"
                           r"SidebarStyle\.ground)\b")
CHROME_TRAILER = re.compile(r"^Chrome-Look-OK:[ \t]*(\S.*)$", re.MULTILINE)
CHROME_LEO = re.compile(r"\bLeo\b")
CHROME_QUOTE = re.compile(r"[\"“][^\"“”]{3,}[\"”]")
# An added line that opens or closes a conflict hunk (`=======` alone is a Markdown or RST rule).
CONFLICT_OPEN = re.compile(r"^<{7} ")
CONFLICT_CLOSE = re.compile(r"^>{7} ")
RESERVED_SCRIPT = SCRIPTS + "/check-ghostty-reserved-keys.py"
RESERVED_LIST = "schemas/keybindings/ghostty-reserved-keys.json"
RESERVED_SURFACES = "plans/cmux-next/action-surfaces.json"
RESERVED_OK = re.compile(r"^Ghostty-defaults-OK:\s*\S", re.MULTILINE)
# A reviewed crash allowlist or baseline raise (lead 2026-10-24: the hook runs the INSTALLED crash data, so a
# reviewed entry, PL-blocking's Debug trap, could not pass it): a commit's `Crash-allow-OK: <reviewer or review id>`
# trailer lets the hook read that commit's own additions to crash-allowlist.json (entries added or with a higher
# count) and crash-safety-baseline.json (rows raised), and nothing else; CI names each commit that adds an allowlist
# entry without one (CRASH_ALLOW_CHECK).
CRASH_ALLOWLIST = SCRIPTS + "/crash-allowlist.json"
CRASH_BASELINE = SCRIPTS + "/crash-safety-baseline.json"
CRASH_OK = re.compile(r"^Crash-allow-OK:[ \t]*(\S.*)$", re.MULTILINE)
# A reviewed process-scan row, the same way and one row at a time: a commit that adds or raises a `keep` row (with its
# reason) in process-scan-baseline.tsv carries `Process-scan-OK: <path> <lines> <reviewer or review id>`. The hook then
# reads that row, when the pushed head still holds it as that commit wrote it; every other raise is judged against the
# installed table. CI, which reads the pushed table, names each raised row without one (PROCESS_SCAN_ALLOW_CHECK).
PROCESS_SCAN_TABLE = "process-scan-baseline.tsv"
PROCESS_SCAN_OK = re.compile(r"^Process-scan-OK:[ \t]*(\S+)[ \t]+([0-9]+)[ \t]+(\S.*)$", re.MULTILINE)
# Ratchet baselines a scanner here reads from the scripts folder: file -> (key columns, count column). The hook copies
# its INSTALLED scripts over both trees, and that copy cannot know that a push removed sites and lowered or deleted
# their row in the same commit: the check then reads "fewer than the baseline, lower its row" as a new finding and
# refuses the fix (lead 2026-11-03: the merge service refused #33091, the process-scan base red's fix, this way). So
# each tree reads its own commit's row wherever it is lower than the installed one (a deleted row counts as 0), and
# the installed row everywhere else: a raise or a new row is still judged against the installed copy, as before
# (but for a reviewed process-scan row, above).
# A file the push renames (baseline_renames.py: git's renames, one map for this hook and CI's check-spawn-owner) is
# the same code: the head tree first gives its new path the old path's installed row (and LINE_BASELINES line), capped
# at the old row and at the push's own new row, and carry_crash_moves does the same for crash rows that moved crate
# (2026-11-24: acpmux's TUI split into acpmux-tui, every row moved with it, was refused as new debt three times).
# Left out: crash-safety-baseline.json (a count under its row is only a note there; a raise needs Crash-allow-OK),
# and the baselines no scanner here reads (godfile, layers, main-actor-work, check-menu-actions, rust-panic,
# system-blue, type-scale, app-size): their CI checks read the pushed tree's own copy.
RATCHET_BASELINES = {
    "focus-routes-baseline.tsv": ((0,), 1),
    "display-writes-baseline.tsv": ((0,), 1),
    "process-scan-baseline.tsv": ((0,), 1),
    "keychain-no-prompt-baseline.tsv": ((0,), 1),
    "state-roots-baseline.tsv": ((0,), 1),
    # check-state-roots.sh's Classic ids check: path, text, count. Left out, a push that removed a Classic site
    # and deleted its row was refused (goal next-zero-classic-footprint-all-surfaces: 41 stale rows on base).
    "classic-ids-baseline.tsv": ((0, 1), 2),
    "raw-spawn-baseline.tsv": ((0,), 1),
    "raw-flock-baseline.tsv": ((0,), 1),
    "spawn-owner-baseline.tsv": ((0,), 1),
    "app-id-special-cases-baseline.tsv": ((0,), 1),
    "swift-type-scale-baseline.tsv": ((0, 1), 2),
    "visible-only-baseline.tsv": ((0, 1), 2),
    # check-native-scroll-edges.py: path, rule, hits (Aziz 2026-12-05: no hand-drawn scroll edges).
    "native-scroll-edges-baseline.tsv": ((0, 1), 2),
    # check-dev-build-state.py: path, count, reason (per-build isolation S7; carries renamed rows across R100 moves).
    "dev-build-state-baseline.tsv": ((0,), 1),
}


def classic_ids_text(text: str) -> str:
    """A classic-ids row's text in the trimmed form check-state-roots.sh keys on (cmux#55211): the character after
    the match (a quote, slash, comma or paren) is context, not key. Base's old-form rows (the matched text with its
    trailing quote, slash or comma kept) and the trimmed ones then key the same, so an installed copy of either form
    never reads the other's rows as deleted and its hits as new (2026-11-25: #55211 was refused for ~60 such rows)."""
    if text.startswith("com.cmuxterm.app"):
        return "com.cmuxterm.app"
    if re.match(r"(\.config|\.local|Library|\.cache)", text):
        return re.sub(r"cmux.$", "cmux", text)
    if not text.startswith("/tmp/"):
        return re.sub(r"[,)]$", ")", text)
    return text


# A ratchet baseline whose key text has more than one written form: file -> {key column: its one form}.
RATCHET_KEY_FORMS = {"classic-ids-baseline.tsv": {1: classic_ids_text}}
# A ratchet baseline whose rows also live in an entry directory, one file per path (RFD 0212: two pushes that add rows
# for different files no longer touch one file). The baseline's rows are its frozen file's plus every entry file's.
RATCHET_ENTRY_DIRS = {"classic-ids-baseline.tsv": "classic-ids-baseline.d"}


def ratchet_entry_texts(repo: Path, rev: str) -> dict[str, str]:
    """{baseline name: the rows REV's RATCHET_ENTRY_DIRS files hold, joined}: one ls-tree and one batch read."""
    out: dict[str, str] = {}
    for name, folder in RATCHET_ENTRY_DIRS.items():
        paths = [p for p in ls_tree(repo, rev, f"{SCRIPTS}/{folder}/") if p.endswith(".tsv")]
        if not paths:
            continue
        try:
            blobs = git_batch.cat_file(repo, [f"{rev}:{p}" for p in paths])
        except git_batch.GitError as error:
            raise CannotDecide(f"prepush-gate: {error}")
        out[name] = "".join(_with_newline(blobs[f"{rev}:{p}"].decode(errors="replace"))
                            for p in sorted(paths) if blobs.get(f"{rev}:{p}") is not None)
    return out


def _with_newline(text: str) -> str:
    return text if not text or text.endswith("\n") else text + "\n"


def fold_ratchet_entries(scripts_dir: Path) -> None:
    """In SCRIPTS_DIR (a gate tree's own copy of the installed scripts), append each RATCHET_ENTRY_DIRS file's rows to
    its baseline file and drop the folder, so the lowering and the scanners read one file, as before the split."""
    for name, folder in RATCHET_ENTRY_DIRS.items():
        entries = scripts_dir / folder
        if not entries.is_dir():
            continue
        rows = "".join(_with_newline(f.read_text(encoding="utf-8")) for f in sorted(entries.glob("*.tsv")))
        base = scripts_dir / name
        if base.is_file() or rows:
            base.write_text(_with_newline(base.read_text(encoding="utf-8") if base.is_file() else "") + rows,
                            encoding="utf-8")
        shutil.rmtree(entries)
# Shrink-only baselines kept as a list of lines (path and the line's text): a push that fixes a listed site removes
# its line, and the installed copy over both trees then reads the fix as "fixed, remove from the baseline", a new
# finding (2026-11-17: the act-as-me consent card moved onto the shared dialog card and could not push). Each tree
# keeps only the installed lines its own commit still lists: a removed line is taken, an added one never is.
LINE_BASELINES = ("concentric-containers-baseline.txt",)
CRASH_ALLOW_CHECK = "Crash allowlist review (Crash-allow-OK trailer)"
PROCESS_SCAN_ALLOW_CHECK = "Process-scan row review (Process-scan-OK trailer)"
# check-crash-safety.sh reads the CmuxNext app entry, a file only feat-cmux-next's tree has: a main-based push skips
# that scanner and runs main's crash rule, the crash ratchet (crash_ratchet_findings).
CRASH_SAFETY_CHECK = "Crash safety"
APP_ENTRY = PKG + "/Sources/CmuxNextApp/CmuxNextApp.swift"
# PKG_SCANNERS: every scanner handed {pkg} reads PKG's Package.swift or Sources, which main's tree does not have, so a
# push whose head has no PKG manifest skips them all (2026-11-17: a main-based push touching Packages/Shared/ ran
# "Main-thread concurrency", whose check-concurrency.sh died with FileNotFoundError in package_targets, and the hook
# refused the push without a verdict).
MAIN_REF = "refs/remotes/origin/main"  # full name: see DEFAULT_BASE_REFS
CRASH_RATCHET_CHECK = "Crash ratchet (crash_ratchet.py: no crate gains a Rust unwrap, expect, panic or exit)"
CRASH_RATCHET = "crash_ratchet.py"
RUST_CRATES = "cmux-tui/crates/"
CRASH_RATCHET_HINT = ("Crash ratchet: handle the failure instead (a poisoned lock: "
                      "`.lock().unwrap_or_else(PoisonError::into_inner)`); test code is not counted. On "
                      "feat-cmux-next a reviewed `// crash-allow: <reason>` is a waived hit whose row needs recording "
                      "(crash_ratchet.py --record-waivers) in a commit with a `Crash-allow-OK: <reviewer>` trailer; "
                      "on a main-based push the reviewed comment alone passes.")
FREEZE_CHECK = "Coordinator path freeze (WINDOW FREEZE lines)"
# The coordinator's WINDOW (`FREEZE: <path prefix> token=<token>` lines; a `# LIFTED ...` line is not one). It
# exists on the coordinator's Mac only; elsewhere the check finds no file and checks nothing.
WINDOW_FILE = Path(os.environ.get("CMUX_WINDOW_FILE") or
                   Path.home() / "fun/cmuxterm-hq/.cmux-scratch/nx-coordinator/WINDOW")
FREEZE_LINE = re.compile(r"(?m)^FREEZE:[ \t]*(\S+)[ \t]+token=(\S+)")
FREEZE_TRAILER = re.compile(r"(?mi)^Freeze-Token:[ \t]*(\S+)[ \t]*$")

# The UI font is the macOS system font, everywhere (Lawrence 2026-11-07).
UI_FONT_CHECK = "UI font (the system font, schemas/type-scale/ui-font-pin.json)"
UI_FONT_SCRIPT = SCRIPTS + "/check-ui-font.py"
# check-ui-font.py's stop on a read outside its INPUTS (Tree.covered).
UI_FONT_GUARD = "which is not in INPUTS"

# The What's New highlights (release-notes/next/WRITING.md), judged by the release-notary job's own validator.
HIGHLIGHTS_CHECK = "What's New highlights (scripts/whats-new/validate.py, the release-notary test)"
HIGHLIGHTS_DIR = "release-notes/next/highlights/"
HIGHLIGHTS_CODE = ("scripts/whats-new/digest.py", "scripts/whats-new/validate.py")
HIGHLIGHTS_HINT = ("Fix the highlight: add docs: https://cmux.com/next/docs/<page> or a tryIt; at most 2 sentences, "
                   "240 characters (release-notes/next/WRITING.md).")
# A New or Improved highlight the push adds names where its picture comes from (goal whats-new-pretty; Leo, 2026-10-20:
# "tho i think vids and before/afters for our techincal stuff is p important... we want things to be PRETTY!!!!").
PICTURES_CHECK = "What's New pictures (release-notes/next/WRITING.md, \"A gallery picture\" and \"A clip\")"
PICTURES_GALLERY_FILE = re.compile(r"webviews/.+\.gallery\.tsx?")
PICTURES_CLIPS_DIR = "release-notes/next/clips/"
PICTURES_HINT = ("Give each one a picture: change the webview *.gallery.ts(x) state that shows it on this branch "
                 "(whats-new-gallery.yml picks it), or add a line such as `gallery: agent-pane.composer-send-menu/idle`, "
                 "or, for a native change, write release-notes/next/clips/<id>.json (a clip spec).")
# A variant a gallery file marks as the look its change replaced: a note opening "Before:" (or "Before ("), or a
# variant key (`name: {`) ending in an old-look word; whats-new-gallery.py marked_before reads the same marks. Only
# notes and variant keys count, never a prop such as `before: true`.
PICTURES_BEFORE_MARK = re.compile(r"""^\s*note:\s*["'`]Before\s*[:(]|^\s*["']?(?:[\w.]+-)*(?:before|old|solid|previous)["']?\s*:\s*\{""",
                                  re.M)
PICTURES_BEFORE_HINT = ("An Improved entry's before is its state at the commit before it, and a gallery file the branch "
                        "adds has none there: add the variant that draws the old look, its note opening \"Before:\", "
                        "or name both with `gallery:` and `before:` lines.")
# Run in its own interpreter: argv[1] holds digest.py and validate.py, argv[2] is the result file, then pairs of
# (file name, path to its text). Each file is judged alone, as test_the_repository_highlights_validate judges it: read
# as strict UTF-8 like the test's open() (a file it cannot decode is a test error there, so a finding here), and a file
# digest.parse refuses is its ValueError. The result, one JSON object {name: [problem, ...]}, goes to the result file,
# never to stdout or stderr: a warning the validator prints cannot hide it (review of #31260).
HIGHLIGHTS_PROGRAM = """\
import json, sys
sys.path.insert(0, sys.argv[1])
import digest
out = {}
pairs = sys.argv[3:]
for name, path in zip(pairs[0::2], pairs[1::2]):
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except UnicodeDecodeError as error:
        out[name] = [f"is not UTF-8 text ({error}); the release-notary test cannot read it"]
        continue
    try:
        out[name] = list(digest.entry_problems(digest.parse(name, text)))
    except ValueError as error:
        out[name] = [str(error)]
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(out, f)
"""
# The validator names the made-up nightly document it wraps one entry in; the finding names the file instead.
HIGHLIGHTS_DOCUMENT = re.compile(r"^[^\s:]+\.json: ")

# Reviewed escapes the CI scanners honor, per ast-grep rule (same line or the comment block above).
ESCAPES = {
    "no-try-bang": re.compile(r"//\s*crash-allow:\s*\S"),
    "no-main-thread-block": re.compile(r"//\s*concurrency-allow:\s*\S"),
    "no-system-dialog": re.compile(r"dialog-keys-exempt:\s*\S"),
    "no-opaque-glass": re.compile(r"//\s*glass-opaque-allow:\s*\S"),
}
COMMENT_LINE = re.compile(r"^\s*(//|\*|/\*)")
LOCATION = re.compile(r"(?P<path>[\w.+@/-]+\.(?:swift|rs|ts|tsx|py|sh|json|xcstrings|md)):(?P<line>\d+)(?::\d+)?")
NUMBER = re.compile(r"\d+")
# Lines a scanner prints that are not findings: summaries, backlogs and warning-tier annotations.
INFO = re.compile(r"^(needs_review \(machine translated\)|note: more strings await review|\d+ [a-z]+, \d+ [a-z]+[,:]|::warning|.*ratchet debt|perf source guard: )")
# A check that crashed instead of judging (both sides crash alike, so the diff alone would hide it).
BROKEN = re.compile(r"Traceback \(most recent call last\)|No such file or directory|command not found|SyntaxError")
# The warning tiers CI gives the ratchets (cmux-next.yml, checks job).
CI_ENV = {"L10N_STYLE_WARN_MAX": "100", "SCROLLBARS_WARN_MAX": "10", "GODFILES_WARN_SLACK": "20"}


def log(message: str) -> None:
    print(message, file=sys.stderr)


TOOL_INT_MAX_DIGITS = 4300


class ToolOutputNoVerdict(ValueError):
    """A numeric field from checker output was too large or malformed to parse safely."""


def parse_tool_int(raw: str, context: str) -> int:
    """Parse a decimal integer from tool output, refusing unbounded or malformed text."""
    text = str(raw).strip()
    digits = text[1:] if text[:1] in "+-" else text
    if not digits or not digits.isascii() or not digits.isdecimal():
        raise ToolOutputNoVerdict(f"{context}: expected a decimal integer, got {text[:80]!r}")
    if len(digits) > TOOL_INT_MAX_DIGITS:
        raise ToolOutputNoVerdict(f"{context}: integer has {len(digits)} digits (limit {TOOL_INT_MAX_DIGITS})")
    return int(text)


def absolute(path: Path) -> Path:
    """Anchor a path before changing cwd, preserving symlinks (rustup selects its tool by argv[0])."""
    return Path(os.path.abspath(path))


def load_sibling(name: str, filename: str):
    """The module FILENAME beside this file (scripts/cmux-next in a checkout; the hook folder for the installed copy)."""
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# Request bytes go through a file, not a pipe (git_batch.py says why); guardrails.py uses the same helper.
git_batch = load_sibling("cmux_next_git_batch", "git_batch.py")


BASELINE_RENAMES = "baseline_renames.py"


def load_baseline_renames(trusted_scripts: Path | None):
    """baseline_renames.py (the one rename map every path-keyed baseline reads): the installed reviewed copy for the
    hook, else this checkout's. An install older than it has no map, and the hook carries nothing (as before)."""
    script = (trusted_scripts / BASELINE_RENAMES) if trusted_scripts else Path(__file__).with_name(BASELINE_RENAMES)
    if not script.is_file():
        return None
    spec = importlib.util.spec_from_file_location("cmux_next_baseline_renames", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module if all(hasattr(module, attr) for attr in ("diff_args", "parse")) else None


def baseline_moves(repo: Path, base: str, head: str, trusted_scripts: Path | None) -> dict[str, str]:
    """{new path: old path} of the push's renames (git diff -M plus baseline_renames.MOVED_BASELINE_PATHS)."""
    renames = load_baseline_renames(trusted_scripts)
    return renames.parse(git(repo, *renames.diff_args(base, head))) if renames else {}


# head tree -> the crash baseline rows it read before carry_crash_moves gave moved hits to their new crate, so
# crash_ratchet_findings (which adds the proven moves itself) does not allow a moved hit twice.
CRASH_ROWS_BEFORE_CARRY: dict[str, dict] = {}


def git(repo: Path, *args: str, check: bool = True) -> bytes:
    repo = absolute(repo)
    result = git_batch.run(repo, list(args))
    if check and result.returncode != 0:
        raise CannotDecide(f"prepush-gate: git {' '.join(args)} failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def rev_ok(repo: Path, rev: str) -> bool:
    repo = absolute(repo)
    return subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}"],
                          capture_output=True).returncode == 0


_DIFF_CACHE_LOCK = threading.Lock()
_DIFF_CACHE_DEPTH = 0
_DIFF_CACHE: dict[tuple[str, str, str], list[tuple[str, str]]] = {}


@contextlib.contextmanager
def _diff_cache():
    """Reuse one `git diff --name-status --no-renames -z base head` per (repo, base, head) across a gate run."""
    global _DIFF_CACHE_DEPTH
    with _DIFF_CACHE_LOCK:
        _DIFF_CACHE_DEPTH += 1
    try:
        yield
    finally:
        with _DIFF_CACHE_LOCK:
            _DIFF_CACHE_DEPTH -= 1
            if _DIFF_CACHE_DEPTH == 0:
                _DIFF_CACHE.clear()


def diff_name_status(repo: Path, base: str, head: str, check: bool = True) -> list[tuple[str, str]]:
    """[(status, path)] for `git diff --name-status --no-renames -z base head`, cached while _diff_cache() runs."""
    key = (str(absolute(repo)), base, head)
    with _DIFF_CACHE_LOCK:
        active = _DIFF_CACHE_DEPTH > 0
        if active and key in _DIFF_CACHE:
            return _DIFF_CACHE[key]
    if check:
        out = git(repo, "diff", "--name-status", "--no-renames", "-z", base, head)
        ok = True
    else:
        done = subprocess.run(["git", "-C", str(repo), "diff", "--name-status", "--no-renames", "-z", base, head],
                              capture_output=True)
        ok = done.returncode == 0
        out = done.stdout if ok else b""
    tokens = out.decode("utf-8", "surrogateescape").split("\0")
    entries: list[tuple[str, str]] = []
    i = 0
    while i + 1 < len(tokens):
        status = tokens[i]
        if not status:
            i += 1
            continue
        code = status[0]
        if code in ("R", "C") and i + 2 < len(tokens):
            entries.append((code, tokens[i + 2]))
            i += 3
        else:
            entries.append((code, tokens[i + 1]))
            i += 2
    if active and ok:
        with _DIFF_CACHE_LOCK:
            if _DIFF_CACHE_DEPTH > 0:
                _DIFF_CACHE[key] = entries
    return entries


def _path_matches_prefixes(path: str, prefixes: tuple[str, ...]) -> bool:
    for prefix in prefixes:
        clean = prefix.rstrip("/")
        if not clean or path == clean or path.startswith(clean + "/"):
            return True
    return False


def diff_names(repo: Path, base: str, head: str, *, diff_filter: str | None = None,
               prefixes: tuple[str, ...] | None = None, check: bool = True) -> list[str]:
    """Changed paths between BASE and HEAD, matching `git diff --name-only --no-renames [--diff-filter=...] [-- ...]`."""
    entries = diff_name_status(repo, base, head, check=check)
    if diff_filter:
        include = {c for c in diff_filter if c.isupper()}
        exclude = {c.upper() for c in diff_filter if c.islower()}
    else:
        include, exclude = None, None
    out: list[str] = []
    for status, path in entries:
        if not path:
            continue
        if include and status not in include:
            continue
        if exclude and status in exclude:
            continue
        if prefixes is not None and not _path_matches_prefixes(path, prefixes):
            continue
        out.append(path)
    return out


PUSH_RANGE = "push_range.py"
PUSH_RANGE_MODULE = "cmux_next_push_range"


def load_push_range(repo: Path, trusted_scripts: Path | None):
    """push_range.py (the push's own range, shared with guardrails.py, arch-ratchet.py and the web lint): the
    installed reviewed copy for the hook, else this checkout's. The gate cannot judge a push without it: a
    missing copy exits with what to do (main() refuses the push)."""
    name = PUSH_RANGE_MODULE
    if name in sys.modules:
        return sys.modules[name]
    script = (trusted_scripts or repo / SCRIPTS) / PUSH_RANGE
    if not script.is_file():
        raise CannotDecide(f"prepush-gate: {script} is missing; rerun scripts/install-git-hooks.sh")
    spec = importlib.util.spec_from_file_location(name, script)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module  # dataclasses resolve their module through sys.modules
    spec.loader.exec_module(module)
    return module


def changed_files(repo: Path, base: str, head: str) -> list[str]:
    names = diff_names(repo, base, head, diff_filter="ACMRT")
    return sorted(n for n in names if n.startswith(CHANGED_SCOPES + (BUILD_SPACES_SCOPE,)))


def ratchet_row_files(repo: Path, base: str, head: str) -> list[str]:
    """Files whose RATCHET_BASELINES row the push adds or changes, present at both revs. The trees hold only changed
    files, so a row added for an untouched file (a base red's fix: a reviewed row for sites already on base) read 0
    sites against its row and was refused as "fewer than the baseline" (#37531, fast gates on the merge)."""
    # Fast path: when no ratchet baseline TSV or entry-dir file changed between base and head, no row can differ.
    baseline_paths = {f"{SCRIPTS}/{name}" for name in RATCHET_BASELINES}
    entry_prefixes = tuple(f"{SCRIPTS}/{folder}/" for folder in RATCHET_ENTRY_DIRS.values())
    touched = diff_names(repo, base, head, prefixes=(SCRIPTS + "/",))
    if not any(p in baseline_paths or p.startswith(entry_prefixes) for p in touched):
        return []
    # Two batch reads, not a `git show` a file: each cost about 0.5 s on a Linux workstation's cmux mirror (2026-11-21: 11 s).
    try:
        blobs = git_batch.cat_file(repo, [f"{rev}:{SCRIPTS}/{name}" for name in RATCHET_BASELINES for rev in (base, head)])
    except git_batch.GitError as error:
        raise CannotDecide(f"prepush-gate: {error}")
    entries = {rev: ratchet_entry_texts(repo, rev) for rev in (base, head)}
    files: set[str] = set()
    for name, (keys, count) in RATCHET_BASELINES.items():
        rows = [_ratchet_rows(_with_newline(blob.decode(errors="replace") if blob else "") + entries[rev].get(name, ""),
                              keys, count, name)
                for rev, blob in ((rev, blobs[f"{rev}:{SCRIPTS}/{name}"]) for rev in (base, head))]
        files.update(key[0] for key in rows[0].keys() | rows[1].keys() if rows[0].get(key) != rows[1].get(key))
    # The scopes a ratchet's scanner reads, not just CHANGED_SCOPES: check-state-roots.sh's Classic ids check also
    # reads Packages/macOS and scripts/cmux-next, so a row added there for an untouched script read as "no longer
    # has ...: delete its row" (#62254, fast gates 140720698561: agent-conn-chaos/linux_daemon.py).
    files = {p for p in files if p.startswith(RATCHET_ROW_SCOPES)}
    try:
        present = git_batch.cat_file(repo, [f"{rev}:{p}" for p in sorted(files) for rev in (base, head)])
    except git_batch.GitError as error:
        raise CannotDecide(f"prepush-gate: {error}")
    return sorted(p for p in files if present[f"{base}:{p}"] is not None and present[f"{head}:{p}"] is not None)


def deleted_package_swift(repo: Path, base: str, head: str) -> list[str]:
    """Package Swift files the push deletes (a rename's old path too). Deleting a baseline import's last file makes its
    IMPORT_BASELINE line stale, so the dependency check runs on them: the base tree holds them, the head tree not."""
    names = diff_names(repo, base, head, diff_filter="D")
    return sorted(n for n in names if n.startswith(MANIFEST_SOURCES) and n.endswith(".swift"))


# ---------------------------------------------------------------- pinned tools

def side_workers(environ=os.environ, cpus: int | None = None) -> int:
    """How many scanners the gate runs at once: a core each, at most 16, and no more than the cores a CI mini's runner
    hook granted the job (CMUX_CI_CPU_BUDGET). The checks job runs the gate's own suite beside its other checks, each
    gate spawning one scanner per core of the whole mini on a grant of 5 (job 131984422217)."""
    workers = min(16, cpus or os.cpu_count() or 4)
    budget = environ.get("CMUX_CI_CPU_BUDGET", "")
    if budget.isdigit() and int(budget) > 0:
        workers = min(workers, int(budget))
    return workers


def platform_key() -> str:
    system = {"Darwin": "darwin", "Linux": "linux"}.get(platform.system(), platform.system().lower())
    machine = {"aarch64": "arm64", "amd64": "x86_64"}.get(platform.machine(), platform.machine())
    return f"{system}-{machine}"


def tools_dir() -> Path:
    if os.environ.get("CMUX_LINT_TOOLS_DIR"):
        return Path(os.environ["CMUX_LINT_TOOLS_DIR"])
    if platform.system() == "Darwin":
        return Path.home() / "Library" / "Caches" / "cmux-lint-tools"
    return Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "cmux-lint-tools"


def read_lock(lock: Path) -> dict[str, tuple[str, str, str, str]]:
    rows, key = {}, platform_key()
    for line in lock.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        tool, version, plat, url, sha, member = line.split("\t")
        if plat == key:
            rows[tool] = (version, url, sha, member)
    return rows


def release_download():
    """scripts/ci/github_release_download.py: the copy install-git-hooks.sh puts beside the hook's copy of this
    file, else this checkout's, else None. None in a hook installed before it: that install's refresh_checks.py
    rewrites this file from feat-cmux-next but copies nothing from scripts/ci (#38454 review)."""
    name = "cmux_github_release_download"
    if name not in sys.modules:
        script = Path(__file__).with_name("github_release_download.py")
        if not script.is_file():
            script = Path(__file__).resolve().parent.parent / "ci" / "github_release_download.py"
        if not script.is_file():
            return None
        spec = importlib.util.spec_from_file_location(name, script)
        module = importlib.util.module_from_spec(spec)
        try:
            spec.loader.exec_module(module)
        except ImportError:
            # The helper imports deadline_http.py from beside itself. A hook installed before that has an older
            # refresh_checks.py, which rewrites the helper from feat-cmux-next but not deadline_http.py: download
            # directly, as with no helper, until scripts/install-git-hooks.sh runs again.
            return None
        sys.modules[name] = module
    return sys.modules[name]


def download(url: str, archive: Path) -> None:
    """The pinned archive at `url`, through the release-assets API when its GitHub release download fails
    (github_release_download.py). The caller's sha256 check judges either."""
    fetcher = release_download()
    if fetcher is None:
        log("prepush-gate: github_release_download.py is not installed, so a failed release download is not retried "
            "through the release-assets API; rerun scripts/install-git-hooks.sh")
        with urllib.request.urlopen(url, timeout=120) as response, open(archive, "wb") as out:
            shutil.copyfileobj(response, out)
        return
    try:
        fetcher.download(url, archive, log=lambda message: log(f"prepush-gate: {message}"))
    except fetcher.NoAsset as error:
        raise CannotDecide(f"prepush-gate: {error}") from error


def ensure_tool(lock: Path, tool: str) -> Path:
    """The pinned binary, downloaded and sha256-checked once per version."""
    rows = read_lock(lock)
    if tool not in rows:
        raise CannotDecide(f"prepush-gate: {tool} has no pinned build for {platform_key()} in {lock}")
    version, url, sha, member = rows[tool]
    target = absolute(tools_dir()) / f"{tool}-{version}-{platform_key()}" / tool
    if target.is_file() and os.access(target, os.X_OK):
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    log(f"prepush-gate: downloading {tool} {version} (once) from {url}")
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        archive = absolute(Path(tmp)) / "tool.zip"
        download(url, archive)
        with open(archive, "rb") as _afh:
            if hasattr(hashlib, "file_digest"):
                digest = hashlib.file_digest(_afh, "sha256").hexdigest()
            else:
                _h = hashlib.sha256()
                for _chunk in iter(lambda: _afh.read(1 << 20), b""):
                    _h.update(_chunk)
                digest = _h.hexdigest()
        if digest != sha:
            raise CannotDecide(f"prepush-gate: {tool} download sha256 {digest} != pinned {sha}; refusing it")
        with zipfile.ZipFile(archive) as zf:
            extracted = Path(zf.extract(member, tmp))
        extracted.chmod(0o755)
        os.replace(extracted, target)
    return target


# ---------------------------------------------------------------- trees

_DARWIN_CLONEFILE = None
_DARWIN_CLONEFILE_CHECKED = False


def _clone_tree(src: Path, dst: Path) -> bool:
    """Copy-on-write clone directory SRC to DST via APFS clonefile(2) on macOS; False elsewhere or on error."""
    global _DARWIN_CLONEFILE, _DARWIN_CLONEFILE_CHECKED
    if sys.platform != "darwin":
        return False
    if not _DARWIN_CLONEFILE_CHECKED:
        _DARWIN_CLONEFILE_CHECKED = True
        try:
            libc = ctypes.CDLL("libc.dylib")
            fn = libc.clonefile
            fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
            fn.restype = ctypes.c_int
            _DARWIN_CLONEFILE = fn
        except (OSError, AttributeError):
            _DARWIN_CLONEFILE = None
    if _DARWIN_CLONEFILE is None:
        return False
    return _DARWIN_CLONEFILE(os.fsencode(src), os.fsencode(dst), 0) == 0


def _index_tree(dest: Path, present_oids: dict[str, str], env: dict[str, str],
                object_format: str, objects: Path) -> None:
    """Initialize a scratch git index in dest pointing at the repo's object store."""
    subprocess.run(["git", "init", "-q", f"--object-format={object_format}", str(dest)],
                   check=True, env=env, capture_output=True)
    (dest / ".git/objects/info/alternates").write_bytes(os.fsencode(objects) + b"\n")

    # Keep git add's ignore rules and the modes of the materialized files. Use the IDs returned by cat-file
    # so Git does not reread, hash and compress every file into the scratch repository.
    present = sorted(present_oids)
    ignored = git_batch.run(dest, ["check-ignore", "-z", "--stdin"],
                            b"".join(os.fsencode(path) + b"\0" for path in present), env=env)
    if ignored.returncode not in (0, 1):
        raise CannotDecide(f"prepush-gate: git check-ignore failed: {ignored.stderr.decode(errors='replace').strip()}")
    excluded = set(ignored.stdout.split(b"\0"))
    entries = []
    for path in present:
        name = os.fsencode(path)
        if name in excluded:
            continue
        mode = "100755" if path.endswith(".sh") else "100644"
        oid = present_oids[path]
        entries.append(f"{mode} {oid}\t".encode() + name + b"\0")
    result = git_batch.run(dest, ["update-index", "-z", "--index-info"], b"".join(entries), env=env)
    if result.returncode != 0:
        raise CannotDecide(f"prepush-gate: git update-index failed: {result.stderr.decode(errors='replace').strip()}")


def write_tree(repo: Path, dest: Path, files: dict[str, str], index: bool = True) -> None:
    """Write {path: rev} blobs into dest and, for scanners that use Git, index the same blobs."""
    paths = sorted(files)
    object_ids: dict[str, str] = {}
    try:
        blobs = git_batch.cat_file(repo, [f"{files[p]}:{p}" for p in paths], ids=object_ids if index else None)
    except git_batch.GitError as error:
        raise CannotDecide(f"prepush-gate: {error}")
    made_dirs: set[Path] = set()
    for path in paths:
        blob = blobs[f"{files[path]}:{path}"]
        if blob is None:
            continue  # missing at this rev (added or deleted file)
        target = dest / path
        parent = target.parent
        if parent not in made_dirs:
            parent.mkdir(parents=True, exist_ok=True)
            made_dirs.add(parent)
        target.write_bytes(blob)
        if path.endswith(".sh"):
            target.chmod(0o755)
    (dest / PKG / "Sources").mkdir(parents=True, exist_ok=True)
    (dest / PKG / "Tests").mkdir(parents=True, exist_ok=True)
    if not index:
        return
    # A hook runs with GIT_DIR (and maybe GIT_INDEX_FILE, GIT_WORK_TREE) of the pushing checkout:
    # without them stripped, Git would modify the pushing checkout instead of the temp tree.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    object_format, object_dir = git(repo, "rev-parse", "--show-object-format", "--git-path", "objects").split(b"\n", 1)
    objects = (repo / os.fsdecode(object_dir.rstrip(b"\n"))).resolve()
    present_oids = {path: object_ids[f"{files[path]}:{path}"]
                    for path in paths if f"{files[path]}:{path}" in object_ids}
    _index_tree(dest, present_oids, env, object_format.decode(), objects)


def ls_tree(repo: Path, rev: str, prefix: str) -> list[str]:
    out = git(repo, "ls-tree", "-r", "-z", "--name-only", rev, "--", prefix).decode()
    return [p for p in out.split("\0") if p]


def ls_tree_blobs(repo: Path, rev: str, prefix: str) -> dict[str, str]:
    """{path: blob_oid} for every blob under PREFIX at REV (trees only: no lazy fetch)."""
    quiet = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    listing = git_batch.run(repo, ["ls-tree", "-r", "-z", rev, "--", prefix], env=quiet)
    if listing.returncode != 0:
        raise CannotDecide(f"prepush-gate: git ls-tree failed: {listing.stderr.decode(errors='replace').strip()}")
    found: dict[str, str] = {}
    for entry in listing.stdout.split(b"\0"):
        meta, _, name = entry.partition(b"\t")
        fields = meta.split()
        if len(fields) == 3 and fields[1] == b"blob":
            found[name.decode("utf-8", "surrogateescape")] = fields[2].decode()
    return found


def _ls_tree_prefixes(paths: set[str]) -> list[str] | None:
    """Compact directory prefixes covering PATHS so `git ls-tree -r` skips unrelated subtrees of large repos."""
    for depth in (3, 2, 1):
        prefixes = sorted({"/".join(p.split("/")[:depth]) for p in paths})
        if len(prefixes) <= 16:
            return prefixes
    return None


def _resolve_blob_oids(repo: Path, by_rev: dict[str, set[str]]) -> dict[str, str | None]:
    """{rev:path -> blob_oid or None} from tree listings only (GIT_NO_LAZY_FETCH=1), run in parallel across revs."""
    quiet = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}

    def one(rev: str, paths: set[str]) -> dict[str, str | None]:
        if not paths:
            return {}
        if len(paths) < git_batch.RESOLVE_MIN_SPECS:
            args = ["--literal-pathspecs", "ls-tree", "-z", "--full-tree", "--end-of-options", rev, "--", *sorted(paths)]
        else:
            prefixes = _ls_tree_prefixes(paths)
            args = (["--literal-pathspecs", "ls-tree", "-r", "-z", "--full-tree", "--end-of-options", rev, "--", *prefixes]
                    if prefixes else ["ls-tree", "-r", "-z", "--full-tree", "--end-of-options", rev])
        listing = git_batch.run(repo, args, env=quiet)
        if listing.returncode != 0:
            return {}  # leave unresolved: cat-file will query these specs directly
        found: dict[str, str] = {}
        for entry in listing.stdout.split(b"\0"):
            meta, _, name = entry.partition(b"\t")
            fields = meta.split()
            if len(fields) == 3 and fields[1] == b"blob":
                path = name.decode("utf-8", "surrogateescape")
                if path in paths:
                    found[path] = fields[2].decode()
        return {f"{rev}:{path}": found.get(path) for path in paths}

    items = [(rev, paths) for rev, paths in by_rev.items() if paths]
    if not items:
        return {}
    oids: dict[str, str | None] = {}
    if len(items) == 1:
        oids.update(one(*items[0]))
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(items), 4)) as pool:
            for part in pool.map(lambda kv: one(*kv), items):
                oids.update(part)
    return oids


def _cat_file_resolved(repo: Path, specs: list[str], queries: dict[str, str],
                       ids: dict[str, str] | None = None) -> dict[str, bytes | None]:
    """Read SPECS in one git cat-file --batch using already-resolved {spec: blob_oid} QUERIES, skipping
    git_batch.resolve_specs()'s full-repo ls-tree while preserving partial-clone prefetch behavior."""
    if not specs:
        return {}
    remote = git_batch.promisor_remote(repo)
    if remote is None:
        return git_batch._cat_file_batch(repo, specs, None, ids, set(), queries)
    if not git_batch.honors_no_lazy_fetch():
        known = [queries[s] for s in specs if s in queries]
        if known:
            git_batch.fetch_missing_ids(repo, remote, known)
        unresolved = [s for s in specs if s not in queries]
        if unresolved:
            git_batch.fetch_blobs(repo, remote, unresolved, only_missing=True)
        return git_batch._cat_file_batch(repo, specs, None, ids, set(), queries)
    missing: set[str] = set()
    quiet = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    try:
        found = git_batch._cat_file_batch(repo, specs, quiet, ids, missing, queries)
    except git_batch.GitError:
        return git_batch._cat_file_batch(repo, specs, None, ids, set(), queries)
    if missing:
        again = [s for s in specs if s in missing]
        miss_oids = [queries[s] for s in again if s in queries]
        if miss_oids:
            git_batch.fetch_ids(repo, remote, miss_oids)
        miss_specs = [s for s in again if s not in queries]
        if miss_specs:
            git_batch.fetch_blobs(repo, remote, miss_specs)
        found.update(git_batch._cat_file_batch(repo, again, None, ids, set(), queries))
    return found


def build_trees(repo: Path, base: str, head: str, changed: list[str], work: Path,
                trusted_scripts: Path | None = None, index: bool = True) -> tuple[Path, Path]:
    # The check scripts and their data sit at the top of scripts/cmux-next (plus lint/); its test,
    # release and harness subfolders are not read by any check and would only slow the copy.
    head_scripts_blobs: dict[str, str] = {}
    base_scripts_blobs: dict[str, str] = {}
    if trusted_scripts is None:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            f_h = pool.submit(ls_tree_blobs, repo, head, SCRIPTS + "/")
            f_b = pool.submit(ls_tree_blobs, repo, base, SCRIPTS + "/")
            head_scripts_blobs = f_h.result()
            base_scripts_blobs = f_b.result()
    scripts = [p for p in head_scripts_blobs
               if "/" not in p[len(SCRIPTS) + 1:] or p.startswith(SCRIPTS + "/lint/")]
    base_data = set(base_scripts_blobs)
    moved = baseline_moves(repo, base, head, trusted_scripts) if trusted_scripts else {}
    if trusted_scripts:
        # The hook never takes check code from the push: an install without the masker the push's head has
        # refuses, never falls back to the pushed scripts/swift_source_mask.py.
        missing = [p for p in CHECK_CODE if not (trusted_scripts / Path(p).name).is_file()
                   and blob_at(repo, head, p) is not None]
        if missing:
            raise CannotDecide(f"prepush-gate: {STALE_INSTALL} (it has no {', '.join(Path(p).name for p in missing)}).")

    base_files = {p: head for p in scripts}  # the check code is the head's on both sides
    head_files = {p: head for p in scripts}
    for p in scripts:
        if p.endswith(DATA_SUFFIXES):
            base_files[p] = base if p in base_data else head  # each side's own baselines
    for p in CONTEXT:
        base_files[p] = base
        head_files[p] = head
    for p in CHECK_CODE if trusted_scripts is None else ():
        base_files[p] = head  # a hook run reads the installed copy's, beside the checks (below)
        head_files[p] = head
    for p in changed:
        base_files[p] = base
        head_files[p] = head

    # Resolve blob OIDs from tree listings so each unique blob SHA across base and head is read from
    # git cat-file --batch at most once, and identical (path, blob_oid, mode) files are shared (APFS CoW
    # clonefile on macOS, or os.link with copy fallback elsewhere).
    known_oids: dict[str, str | None] = {}
    remaining_by_rev: dict[str, set[str]] = {}
    scripts_prefix = SCRIPTS + "/"
    for files in (head_files, base_files):
        for path, rev in files.items():
            spec = f"{rev}:{path}"
            if spec in known_oids:
                continue
            if trusted_scripts is None and path.startswith(scripts_prefix):
                if rev == head:
                    known_oids[spec] = head_scripts_blobs.get(path)
                    continue
                if rev == base:
                    known_oids[spec] = base_scripts_blobs.get(path)
                    continue
            remaining_by_rev.setdefault(rev, set()).add(path)
    if remaining_by_rev:
        known_oids.update(_resolve_blob_oids(repo, remaining_by_rev))

    oid_to_spec: dict[str, str] = {}
    unique_specs: list[str] = []
    queries: dict[str, str] = {}
    unresolved_seen: set[str] = set()
    # Visit head_files first so shared blobs use head:path as their representative spec.
    for files in (head_files, base_files):
        for path in sorted(files):
            spec = f"{files[path]}:{path}"
            if spec in known_oids:
                oid = known_oids[spec]
                if oid is None:
                    continue
                if oid not in oid_to_spec:
                    oid_to_spec[oid] = spec
                    unique_specs.append(spec)
                    queries[spec] = oid
            elif spec not in unresolved_seen:
                unresolved_seen.add(spec)
                unique_specs.append(spec)

    fetched_oids: dict[str, str] = {}
    try:
        blobs = _cat_file_resolved(repo, unique_specs, queries, ids=fetched_oids)
    except git_batch.GitError as error:
        raise CannotDecide(f"prepush-gate: {error}")

    def lookup(spec: str) -> tuple[bytes | None, str | None]:
        if spec in known_oids:
            oid = known_oids[spec]
            if oid is None:
                return None, None
            rep = oid_to_spec[oid]
            blob = blobs[rep]
            return (blob, fetched_oids.get(rep, oid)) if blob is not None else (None, None)
        blob = blobs[spec]
        return (blob, fetched_oids.get(spec)) if blob is not None else (None, None)

    head_dest = work / "head"
    base_dest = work / "base"
    head_items: list[tuple[str, bytes, str, str | None]] = []
    head_meta: dict[str, tuple[str | None, str]] = {}
    head_present_oids: dict[str, str] = {}
    for path in sorted(head_files):
        blob, oid = lookup(f"{head_files[path]}:{path}")
        if blob is None:
            continue
        mode = "100755" if path.endswith(".sh") else "100644"
        head_items.append((path, blob, mode, oid))
        head_meta[path] = (oid, mode)
        if oid is not None:
            head_present_oids[path] = oid

    base_items: list[tuple[str, bytes, str, str | None]] = []
    base_present_oids: dict[str, str] = {}
    for path in sorted(base_files):
        blob, oid = lookup(f"{base_files[path]}:{path}")
        if blob is None:
            continue
        mode = "100755" if path.endswith(".sh") else "100644"
        base_items.append((path, blob, mode, oid))
        if oid is not None:
            base_present_oids[path] = oid

    def mkdir_parents(root: Path, items: list[tuple[str, bytes, str, str | None]]) -> None:
        root.mkdir(parents=True, exist_ok=True)
        for parent in sorted({os.path.dirname(p) for p, _, _, _ in items}):
            if parent:
                (root / parent).mkdir(parents=True, exist_ok=True)

    def write_chunk(root: Path, chunk: list[tuple[str, bytes, str, str | None]]) -> None:
        for path, blob, mode, _ in chunk:
            target = root / path
            target.write_bytes(blob)
            if mode == "100755":
                target.chmod(0o755)

    mkdir_parents(head_dest, head_items)
    workers = min(8, max(1, (os.cpu_count() or 2)))
    if len(head_items) >= 256 and workers > 1:
        step = (len(head_items) + workers - 1) // workers
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(lambda c: write_chunk(head_dest, c),
                          [head_items[i:i + step] for i in range(0, len(head_items), step)]))
    else:
        write_chunk(head_dest, head_items)

    # Prefer APFS CoW directory clone on macOS (one syscall, independent CoW inodes), then patch only
    # the base-vs-head delta; elsewhere hardlink identical (path, oid, mode) files with copy fallback.
    if _clone_tree(head_dest, base_dest):
        base_paths = {path for path, _, _, _ in base_items}
        for path in head_meta:
            if path not in base_paths:
                (base_dest / path).unlink(missing_ok=True)
        delta = [item for item in base_items
                 if head_meta.get(item[0]) != (item[3], item[2]) or item[3] is None]
        if delta:
            mkdir_parents(base_dest, delta)
            for path, blob, mode, _ in delta:
                target = base_dest / path
                target.unlink(missing_ok=True)
                target.write_bytes(blob)
                if mode == "100755":
                    target.chmod(0o755)
    else:
        mkdir_parents(base_dest, base_items)

        def materialize_base_chunk(chunk: list[tuple[str, bytes, str, str | None]]) -> None:
            for path, blob, mode, oid in chunk:
                target = base_dest / path
                # Never hardlink under SCRIPTS when trusted_scripts is set: copytree + baseline rewrites
                # mutate dest/SCRIPTS in place, and a shared inode would leak head mutations into base.
                can_link = not (trusted_scripts is not None and (path == SCRIPTS or path.startswith(scripts_prefix)))
                if can_link and oid is not None and head_meta.get(path) == (oid, mode):
                    try:
                        os.link(head_dest / path, target)
                        continue
                    except OSError:
                        pass
                target.write_bytes(blob)
                if mode == "100755":
                    target.chmod(0o755)

        if len(base_items) >= 256 and workers > 1:
            step = (len(base_items) + workers - 1) // workers
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                list(pool.map(materialize_base_chunk,
                              [base_items[i:i + step] for i in range(0, len(base_items), step)]))
        else:
            materialize_base_chunk(base_items)

    for dest in (base_dest, head_dest):
        (dest / PKG / "Sources").mkdir(parents=True, exist_ok=True)
        (dest / PKG / "Tests").mkdir(parents=True, exist_ok=True)

    env: dict[str, str] = {}
    object_format = ""
    objects = Path()
    if index:
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        raw_format, raw_dir = git(repo, "rev-parse", "--show-object-format", "--git-path", "objects").split(b"\n", 1)
        object_format = raw_format.decode()
        objects = (repo / os.fsdecode(raw_dir.rstrip(b"\n"))).resolve()

    def finish(side: str, dest: Path, rev: str, present_oids: dict[str, str]) -> list[str]:
        if index:
            _index_tree(dest, present_oids, env, object_format, objects)
        notes: list[str] = []
        if trusted_scripts:
            shutil.copytree(trusted_scripts, dest / SCRIPTS, dirs_exist_ok=True)
            lowered = lower_ratchet_baselines(repo, rev, dest / SCRIPTS, moved if side == "head" else None)
            if lowered and side == "head":
                notes.append("prepush-gate: these ratchet rows read the push's own lower values (or moved with a renamed file):\n  " + "\n  ".join(lowered))
            if side == "head":
                taken = apply_reviewed_crash_data(repo, base, head, dest / SCRIPTS)
                if taken:
                    notes.append("prepush-gate: Crash safety reads these reviewed raises of the pushed crash data:\n  "
                                 + "\n  ".join(taken))
                rows = apply_reviewed_process_scan_rows(repo, base, head, moved, dest / SCRIPTS)
                if rows:
                    notes.append("prepush-gate: the process-scan check reads these reviewed rows of the push:\n  "
                                 + "\n  ".join(rows))
                carried = carry_crash_moves(repo, base, head, moved, dest / SCRIPTS, work / "crash-moves")
                if carried:
                    notes.append("prepush-gate: Crash safety reads these hits as moved with their files, not new:\n  "
                                 + "\n  ".join(carried))
        return notes

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_base = pool.submit(finish, "base", base_dest, base, base_present_oids)
        f_head = pool.submit(finish, "head", head_dest, head, head_present_oids)
        base_notes = f_base.result()
        head_notes = f_head.result()
    for note in base_notes + head_notes:
        log(note)
    return base_dest, head_dest



def _literal(node: ast.AST, names: dict[str, str] | None = None):
    """The value of IMPORT_BASELINE's expression, read without running it: strings, tuples, `+`, frozenset()/tuple()
    and a generator of f-strings over a literal tuple (how the checker writes CmuxNextAppTests' rows)."""
    names = names or {}
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    if isinstance(node, (ast.Tuple, ast.List, ast.Set)):
        return tuple(_literal(e, names) for e in node.elts)
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        return _literal(node.left, names) + _literal(node.right, names)
    if isinstance(node, ast.Name) and node.id in names:
        return names[node.id]
    if isinstance(node, ast.JoinedStr):
        return "".join(_literal(v.value if isinstance(v, ast.FormattedValue) else v, names) for v in node.values)
    if (isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in ("frozenset", "tuple")
            and len(node.args) == 1 and not node.keywords):
        return tuple(_literal(node.args[0], names))
    if (isinstance(node, ast.GeneratorExp) and len(node.generators) == 1 and not node.generators[0].ifs
            and isinstance(node.generators[0].target, ast.Name)):
        var = node.generators[0].target.id
        return tuple(_literal(node.elt, names | {var: item}) for item in _literal(node.generators[0].iter, names))
    raise ValueError(ast.dump(node))


def import_baseline(source: bytes) -> frozenset[str] | None:
    """The IMPORT_BASELINE of the dependency check's SOURCE, parsed and never executed; None when unreadable."""
    try:
        for node in ast.parse(source.decode("utf-8")).body:
            # `IMPORT_BASELINE = ...` or, annotated, `IMPORT_BASELINE: frozenset[str] = ...` (review of c9beb1af)
            targets = node.targets if isinstance(node, ast.Assign) else [node.target] if (
                isinstance(node, ast.AnnAssign) and node.value is not None) else []
            if len(targets) == 1 and isinstance(targets[0], ast.Name) and targets[0].id == "IMPORT_BASELINE":
                return frozenset(_literal(node.value))
    except (SyntaxError, UnicodeDecodeError, ValueError, TypeError):
        return None
    return None


def pushed_import_baseline(repo: Path, head: str) -> frozenset[str] | None:
    """The pushed head's IMPORT_BASELINE (the dependency check's); None when unreadable.
    The hook runs the installed checker, whose baseline is the one before the push: a push that declares a pair and
    drops its line (the cleanup the checker asks for) would be told to drop a line it already dropped. A head without
    the checker reads as None, not a failed push (review of 3f01de17: `git()` exits on a failed `git show`)."""
    return import_baseline(git(repo, "show", f"{head}:{DEPS_CHECKER}", check=False))


def dropped_baseline_pairs(repo: Path, head: str, trusted_scripts: Path | None) -> frozenset[str]:
    """Pairs the installed checker's IMPORT_BASELINE lists and the pushed head's no longer does. The installed checker
    still excuses them, so it would report neither a missing import nor a stale line for them: deps_findings judges
    them itself, over the whole package (gate() gives the check full trees when this is not empty)."""
    if trusted_scripts is None:
        return frozenset()  # the trees run the head's own checker, with the head's own baseline
    try:
        installed = import_baseline((trusted_scripts / Path(DEPS_CHECKER).name).read_bytes())
    except OSError:
        return frozenset()
    pushed = pushed_import_baseline(repo, head)
    return installed - pushed if installed is not None and pushed is not None else frozenset()


def deps_check_files(repo: Path, base: str, head: str, changed: list[str], dropped,
                     trusted_scripts: Path | None) -> tuple[list[str], bool, frozenset[str]]:
    """The files the dependency check's trees hold on a push that changes the manifest or drops IMPORT_BASELINE lines,
    and whether they are the whole package. A target judges alike on both sides when its kind, declared dependencies
    and path are the same in both manifests and the pair it names in a baseline line names no target the push adds or
    removes: its unchanged files give both sides the same findings, which cancel (new_records, and deps_findings'
    stale lines against the base). So the trees hold, on both sides, every file of each target whose entry differs or
    that a dropped or affected baseline pair names, the files of any target that mention a target the push adds (an
    `import X` of what was no local target is judged only now), and the push's own changed and deleted package files
    (CHANGED holds both).
    A manifest either side cannot parse, or a checker that will not load, takes the whole package, as before.
    2026-11-18: two pushes' whole-package checks (12,863 Swift files written twice each, then scanned) were the gate's
    top cost on a person's Mac at load 21 on 15 cores (check-package-dependency-lists.py at 128% CPU, x2)."""
    def whole() -> tuple[list[str], bool, frozenset[str]]:
        return sorted({p for rev in (base, head) for prefix in MANIFEST_SOURCES
                       for p in ls_tree(repo, rev, prefix) if p.endswith(".swift")} | {MANIFEST}), True, frozenset()
    script = (trusted_scripts / Path(DEPS_CHECKER).name) if trusted_scripts else repo / DEPS_CHECKER
    saved = list(sys.path)
    try:
        # A manual run's trees run the head's checker: read targets with the same one, never a dirty or older copy.
        if trusted_scripts is None and script.read_bytes() != git(repo, "show", f"{head}:{DEPS_CHECKER}"):
            return whole()
        spec = importlib.util.spec_from_file_location("cmux_next_deps_checker", script)
        checker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(checker)
        sides = [checker.manifest_targets(git(repo, "show", f"{rev}:{MANIFEST}").decode(errors="replace"))
                 for rev in (base, head)]
        installed = frozenset(checker.IMPORT_BASELINE)
    except (Exception, SystemExit):  # a checker or manifest this cannot read: the whole package
        return whole()
    finally:
        sys.path[:] = saved  # the checker puts its own folders first
    before, after = sides
    if not before or not after:
        return whole()
    added, removed = set(after) - set(before), set(before) - set(after)
    affected = {name for name in set(before) | set(after) if before.get(name) != after.get(name)}
    for pair in installed | (pushed_import_baseline(repo, head) or frozenset()) | set(dropped):
        target, _, module = pair.partition(": ")
        if pair in dropped or target in affected or module in added | removed:
            affected.add(target)

    def folder(entry: tuple, name: str) -> str:
        kind, _, path = entry
        return os.path.normpath(f"{PKG}/{path or (('Tests' if kind == 'testTarget' else 'Sources') + '/' + name)}") + "/"
    folders = tuple({folder(side[name], name) for side in sides for name in affected if name in side})
    files = {p for p in changed if p.startswith(MANIFEST_SOURCES) and p.endswith(".swift")} | {MANIFEST}
    for rev in (base, head):
        if folders:
            files |= {p for p in ls_tree(repo, rev, PKG + "/") if p.startswith(folders) and p.endswith(".swift")}
        if added:  # a file that names an added target (git grep exits 1 on no match; any other failure: the whole package)
            patterns = [arg for name in sorted(added) for arg in ("-e", name)]
            found = git_batch.run(absolute(repo), ["grep", "-l", "-z", "-F", *patterns, rev, "--", *MANIFEST_SOURCES])
            if found.returncode not in (0, 1):
                return whole()
            files |= {p.split(":", 1)[1] for p in found.stdout.decode().split("\0") if p.endswith(".swift")}
    # Each affected target is whole in both trees, so its stale baseline lines are true there (deps_findings).
    return sorted(files), False, frozenset(affected)


def stale_pairs(output: str) -> set[str]:
    """The `Target: Module` pairs the dependency check calls stale IMPORT_BASELINE lines in OUTPUT."""
    return {m.group(1) for r in records(output) for m in [STALE_PAIR.search(r)] if m}


def deps_findings(repo: Path, base: str, head: str, base_out: str, head_out: str, head_code: int, *,
                  full_package: bool, cmd: list[str], work: Path,
                  trusted_scripts: Path | None, manifest_trees: bool | None = None,
                  whole_targets: frozenset[str] = frozenset()) -> tuple[str, int]:
    """The dependency check's head output with its "IMPORT_BASELINE lists ...: drop its line" findings judged.

    Missing imports always come from the installed checker (a push cannot weaken it). Which baseline lines are stale
    is the pushed head's call: its IMPORT_BASELINE may already have dropped a line the installed one still lists, and
    dropping a pair there never hides a missing import, which the installed checker still reports.
    With FULL_PACKAGE (the push changed the manifest) the trees hold every Swift file, so a stale finding is true.
    Without it the trees hold only the changed files: a module no file there imports may still be imported by an
    untouched one. So a stale line is kept only when this push made it stale (not stale in the base tree, which holds
    the same files at the base) and the whole package at the head confirms it (WORK gets that tree, only then).
    MANIFEST_TREES (default FULL_PACKAGE): the trees are deps_check_files', which hold every file of each dropped
    pair's target, whole package or not; their other stale lines are judged as without FULL_PACKAGE."""
    pushed = pushed_import_baseline(repo, head)
    head_stale = stale_pairs(head_out)
    # A pair the push dropped from IMPORT_BASELINE that the installed checker (which still excuses it) does not call
    # stale is still imported and undeclared: CI's pushed checker fails on it. The trees hold its target's every file.
    manifest_trees = full_package if manifest_trees is None else manifest_trees
    dropped = dropped_baseline_pairs(repo, head, trusted_scripts) if manifest_trees else frozenset()
    missing = [f"{MANIFEST}: {target}: imports {module} but does not declare it in its dependencies, and this push "
               f"drops its IMPORT_BASELINE line. Fix: add \"{module}\" to the dependencies of {target}, or keep the line"
               for target, module in (p.split(": ", 1) for p in sorted(dropped - head_stale))]
    if missing:
        head_out, head_code = "\n".join(missing + records(head_out)), head_code or 1
    if not head_stale:
        return head_out, head_code
    if full_package:
        keep = {p for p in head_stale if pushed is None or p in pushed}
    else:
        candidates = {p for p in head_stale - stale_pairs(base_out) if pushed is None or p in pushed}
        # A target the trees hold whole (WHOLE_TARGETS) needs no whole-package tree to confirm its stale lines.
        keep = {p for p in candidates if p.partition(": ")[0] in whole_targets}
        candidates -= keep
        if candidates:
            package = sorted({p for prefix in MANIFEST_SOURCES for p in ls_tree(repo, head, prefix)
                              if p.endswith(".swift")} | {MANIFEST})
            _, full_head = build_trees(repo, base, head, package, work, trusted_scripts, index=False)
            keep |= candidates & stale_pairs(run(fill(cmd, full_head), full_head)[1])
    kept = [r for r in records(head_out)
            if not (m := STALE_PAIR.search(r)) or m.group(1) in keep]
    if len(kept) == len(records(head_out)):
        return head_out, head_code
    return "\n".join(kept), (0 if all(r.startswith(DEPS_HINT) for r in kept) else head_code)

# ---------------------------------------------------------------- findings

def source_line(tree: Path, roots: list[Path], rel: str, number: int) -> str | None:
    for root in roots:
        path = root / rel
        if path.is_file():
            try:
                lines = path.read_text(encoding="utf-8", errors="replace").split("\n")
            except OSError:
                return None
            return lines[number - 1].strip() if 0 < number <= len(lines) else None
    return None


def normalize(text: str, tree: Path, moved: dict[str, str] | None = None) -> str:
    """A finding's identity: file, rule and source text; no tree path, no line or count numbers. MOVED ({new path:
    old path}, the push's renames) keys a head finding in a moved file by its old path, so the base's same finding
    there matches it (2026-11-27: a695910bf8bb `git mv`d SleepySceneView.swift to another module with its two raw
    font sizes and was refused for adding them)."""
    text = text.replace(str(tree.resolve()) + "/", "").replace(str(tree) + "/", "")
    roots = [tree, tree / PKG, tree / PKG / "Sources", tree / PKG / "Tests", tree / "Packages"]

    def keyed(match: re.Match) -> str:
        line = source_line(tree, roots, match.group("path"),
                           parse_tool_int(match.group("line"), "finding line"))
        path = renamed_from(match.group("path"), moved) if moved else match.group("path")
        return f"{path}:«{line}»" if line is not None else path
    parts = []
    last = 0
    for match in LOCATION.finditer(text):
        parts.append(NUMBER.sub("N", text[last:match.start()]))
        parts.append(keyed(match))
        last = match.end()
    parts.append(NUMBER.sub("N", text[last:]))
    return "".join(parts).strip()


def renamed_from(path: str, moved: dict[str, str]) -> str:
    """PATH's old path when the push moved it (MOVED is repo-relative; a finding may name its path from a package
    root, so a moved path that ends with PATH maps by its matching tail), else PATH."""
    if path in moved:
        return moved[path]
    for new, old in moved.items():
        if new.endswith("/" + path):
            root = new[:len(new) - len(path)]  # the root the finding names its path from
            return old[len(root):] if old.startswith(root) else old
    return path


def records(output: str) -> list[str]:
    """Output lines, an indented line joined to the finding above it."""
    out: list[str] = []
    for line in output.splitlines():
        if not line.strip():
            continue
        if line[:1].isspace() and out and LOCATION.search(out[-1]):
            out[-1] += "\n" + line
        else:
            out.append(line)
    return out


class Finding(str):
    """A finding as printed, plus KEY: its identity across runs (normalize(): file, rule and source text, no tree
    path, line or count numbers). gate_own matches a merge's runs by KEY: their trees and line numbers differ."""

    key: str

    def __new__(cls, text: str, key: str) -> "Finding":
        finding = super().__new__(cls, text)
        finding.key = key
        return finding


class NoVerdict(str):
    """A check that ran but gave no verdict (it crashed, timed out, or printed output of the wrong shape). It is
    never subtracted as old debt: not by a base run that gave no verdict alike (both sides crash the same way, so
    the diff would hide it), and not by gate_own's runs over a merge's upstream ranges. Its key is its own object,
    so push_range.less never matches it.

    OUTSIDE, when set, is why the missing verdict is not the push's (outside_cause: the check timed out or was
    killed, gave no verdict at the base too, or a tool or install this machine lacks): main() then warns with it and
    lets the push through. Unset, the push's own change stopped the check (it judged the base and not the head), and
    the push is refused (Leo 2026-11-22: a gate refuses only for the pusher's own diff)."""

    outside: str | None

    def __new__(cls, text: str, outside: str | None = None) -> "NoVerdict":
        record = super().__new__(cls, text)
        record.outside = outside
        return record

    @property
    def key(self) -> str:
        return f"no-verdict:{id(self)}"


def outside_cause(head_stopped: str, base_stopped: str | None = None) -> str | None:
    """Why a check's no verdict at the head is not the push's own doing, or None when it is: only when the base run
    of the same check gave no verdict either (it crashed, timed out or was killed there too: the check is broken, or
    this machine too loaded, without the push). A check that judged the base and timed out, was killed or crashed at
    the head stopped on the push's change, and refuses (#50633 review B2)."""
    if base_stopped:
        return (f"it {head_stopped} at the pushed head and gave no verdict at the base either ({base_stopped}), so "
                "the push's diff did not cause it")
    return None


# Whether this run is a developer's own push through the installed hook (--pre-push with the reviewed checks copy,
# off GitHub Actions). Only then does a no verdict from outside the push's diff warn and let the push through
# (own_refusals, main(), the unbounded range, the watchdog). Every other run (--base/--head, --commits, no installed
# copy, CI) takes the check code from the pushed head on both sides, so a push that breaks a checker would read as
# "no verdict at the base either": there any no verdict fails, as before (#50633 review B1/B3). Set by _main.
HOOK_RUN = False


def hook_run(pre_push: bool, trusted_scripts: Path | None) -> bool:
    return bool(pre_push and trusted_scripts is not None and not os.environ.get("GITHUB_ACTIONS"))


class CannotDecide(SystemExit):
    """The gate cannot judge the push for a reason outside its diff (a tool or install this machine lacks, a git
    read that failed): main() warns with the reason and lets the push through. A SystemExit, so every handler that
    catches one (fail-open layers) still does."""


REFUSED_WORDS = re.compile(r",? so (?:the )?push is refused|,? and (?:the )?push is refused|(?:the )?push is refused")


def own_refusals(found: list[tuple[str, list[str]]], hook: bool) -> tuple[list[tuple[str, list[str]]], list[str]]:
    """(the findings that refuse the push, a warning line for each NoVerdict whose cause is outside the diff). Off a
    hook run (HOOK_RUN) every finding refuses, a no verdict too."""
    if not hook:
        return found, []
    kept, warned = [], []
    for name, records in found:
        mine = []
        for record in records:
            if isinstance(record, NoVerdict) and record.outside:
                # The record's own text says the push is refused, which is not so here (#50633 review F3).
                said = REFUSED_WORDS.sub("", str(record))
                warned.append(f"prepush-gate: WARNING: {name} could not judge this push for a reason outside its "
                              f"diff ({record.outside}); the push goes through unchecked by it, so say so in your "
                              f"report (CI still runs its own checks). What it said: {said}")
            else:
                mine.append(record)
        if mine:
            kept.append((name, mine))
    return kept, warned


# Output that says a check stopped instead of judging: a Python traceback, or run()'s timeout line.
NO_VERDICT = re.compile(r"Traceback \(most recent call last\)|^timed out after \d+s$|^ast-grep failed: |"
                        r"^(?:SwiftFormat|SwiftLint|rustfmt) gave no verdict: ", re.M)


def no_verdict(code: int, out: str, codes: tuple[int, ...] | None = None) -> str | None:
    """Why a check's run gave no verdict, or None when it gave one: it timed out (run()'s 124), was killed by a signal
    (a negative code), crashed (a traceback), or exited with a code outside CODES (the codes its verdicts use)."""
    if code == 124:
        return "timed out"
    if code < 0:
        return f"was killed by signal {-code}"
    if NO_VERDICT.search(out):
        return "crashed"
    if codes is not None and code not in codes:
        return f"exited {code}"
    return None


def new_records(base_out: str, head_out: str, base_tree: Path, head_tree: Path,
                moved: dict[str, str] | None = None) -> list[str]:
    """HEAD_OUT's findings the base run did not print; a finding in a file the push moved (MOVED) matches its old
    path's."""
    seen = collections.Counter(normalize(r, base_tree) for r in records(base_out))
    fresh = []
    for record in records(head_out):
        key = normalize(record, head_tree, moved)
        if seen[key] > 0:
            seen[key] -= 1
        elif not re.search(r": ok\b|^All |passed|^ok\b", record) and not INFO.match(record):
            # Both spellings of the temporary tree (macOS: /var is /private/var).
            text = record.replace(str(head_tree.resolve()) + "/", "").replace(str(head_tree) + "/", "")
            fresh.append(Finding(text, key))
    return fresh


def run_fed(cmd: list[str], data: bytes | str, **kwargs) -> subprocess.CompletedProcess:
    """subprocess.run(CMD, input=DATA, **KWARGS), with DATA read from a temporary file instead of a pipe.

    2026-12-19: on a Mac whose kernel pipe memory is used up (a loaded host with many processes), every new pipe holds
    512 bytes and cannot grow, yet select() still calls it writable. subprocess's communicate() then blocks in a
    write to the child's stdin while the child blocks writing its full stdout, which nothing reads: a deadlock that
    even run()'s timeout cannot end, since the check sits in the write. generated_files_guard.py's `cat-file --batch`
    hung that way for 120 s on every push from one such Mac. A file has no such buffer: nothing here ever writes to
    the child, and communicate() only reads."""
    with tempfile.TemporaryFile() as fed:
        fed.write(data.encode() if isinstance(data, str) else data)
        fed.seek(0)
        return subprocess.run(cmd, stdin=fed, **kwargs)


def run(cmd: list[str], cwd: Path, timeout: int = 120, extra_env: dict[str, str] | None = None) -> tuple[int, str]:
    """CMD's exit code and output, or 124 and "timed out" past TIMEOUT seconds, scaled for this host's load
    (loaded_timeout). EXTRA_ENV is added to CMD's environment only.

    A timed-out command is stopped with stop(), not subprocess.run's SIGKILL, so a `git` under it clears
    the lock it holds (see stop())."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")} | CI_ENV | (extra_env or {})
    cwd = absolute(cwd)
    limit = loaded_timeout(timeout)
    with subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
                          stdin=subprocess.DEVNULL) as process:
        try:
            out, err = process.communicate(timeout=limit)
        except subprocess.TimeoutExpired:
            stop([process.pid, *_descendants(process.pid)])
            try:
                process.communicate(timeout=GRACE_SECONDS + 5)
            except subprocess.TimeoutExpired:  # not even SIGKILL got it reaped (an unkillable disk wait)
                process.kill()
            return 124, f"timed out after {limit:.0f}s"
    return process.returncode, out + err


def fill(cmd: list[str], tree: Path) -> list[str]:
    tree = absolute(tree)
    return [c.format(root=tree, pkg=tree / PKG, s=tree / SCRIPTS) for c in cmd]


def escaped(tree: Path, rel: str, index: int, rule: str) -> bool:
    """Whether ast-grep's match of RULE at line INDEX (0-based) of REL carries a reviewed escape (ESCAPES) on that
    line or in the comment block above it. A match it cannot place, a path outside TREE or a line outside the file,
    escapes nothing: the finding stands (#41851 review: lines[index] was read before INDEX was checked, so a negative
    one read the file's last line, one past the end crashed the comment walk, and `../x` read outside the tree)."""
    pattern = ESCAPES.get(rule)
    if pattern is None:
        return False
    root = tree.resolve()
    path = (root / rel).resolve()
    if not path.is_relative_to(root) or path == root:
        return False
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").split("\n")
    except OSError:
        return False
    if not 0 <= index < len(lines):
        return False
    if pattern.search(lines[index]):
        return True
    j = index - 1
    while j >= 0 and COMMENT_LINE.match(lines[j]):
        if pattern.search(lines[j]):
            return True
        j -= 1
    return False


def ast_grep_shape_fault(matches) -> str | None:
    """Why MATCHES (ast-grep's parsed `--json=compact` output) is not a list of matches, or None when it is: each a dict
    with a str `file`, an int `range.start.line`, and str `ruleId` and `message`. Valid JSON of another shape (an
    `{"error": ...}` object) made the reads below raise and crash the gate instead of refusing (#41827 review, F1)."""
    if not isinstance(matches, list):
        return f"a {type(matches).__name__}, not a list"
    for index, m in enumerate(matches):
        start = m.get("range", {}).get("start", {}) if isinstance(m, dict) and isinstance(m.get("range"), dict) else None
        if (not isinstance(m, dict) or not isinstance(m.get("file"), str) or not isinstance(start, dict)
                or not isinstance(start.get("line"), int) or isinstance(start.get("line"), bool)
                or not isinstance(m.get("ruleId"), str) or not isinstance(m.get("message"), str)):
            return f"match {index} has no file, range.start.line, ruleId and message"
    return None


def ast_grep(binary: Path, config: Path, tree: Path, swift: list[str]) -> str:
    binary, config, tree = absolute(binary), absolute(config), absolute(tree)
    present = [p for p in swift if (tree / p).is_file()]
    if not present:
        return ""
    result = subprocess.run([str(binary), "scan", "-c", str(config), "--json=compact", *present],
                            cwd=tree, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    # Its verdicts exit 0 (no error-level match) or 1 (one, and the list holds it). A config error exits 1 with no
    # list, a crash otherwise; `stdout or "[]"` read either as "no matches" and passed the push.
    if result.returncode not in (0, 1) or (result.returncode != 0 and not result.stdout.strip()):
        return f"ast-grep failed: exit {result.returncode}: {result.stderr.strip()[-300:] or 'no output'}"
    try:
        matches = json.loads(result.stdout)
    except json.JSONDecodeError:
        return f"ast-grep failed: {result.stderr.strip()}"
    fault = ast_grep_shape_fault(matches)
    if fault:
        return f"ast-grep failed: printed JSON of the wrong shape ({fault}): {result.stdout.strip()[:200]}"
    lines = []
    for m in matches:
        rel, index = m["file"], m["range"]["start"]["line"]
        if m["ruleId"].startswith(RATCHETED_RULE_PREFIX) or escaped(tree, rel, index, m["ruleId"]):
            continue
        lines.append(f"{rel}:{index + 1}: [{m['ruleId']}] {m['message']}")
    return "\n".join(sorted(lines))


# A SwiftFormat --lint finding line (0.64): `/abs/path/A.swift:3:1: error: (consecutiveBlankLines) Remove ...`.
SWIFTFORMAT_FINDING = re.compile(r"^\S.*\.swift:\d+:\d+: (?:error|warning): \([A-Za-z]+\) ")


def swiftformat(binary: Path, config: Path, tree: Path, swift: list[str]) -> str:
    binary, config, tree = absolute(binary), absolute(config), absolute(tree)
    present = [p for p in swift if (tree / p).is_file()]
    if not present:
        return ""
    # No cache: the trees are fresh temporary folders on every run and SwiftFormat keys its cache by absolute path,
    # so a persistent one never hits. It only grew (335 MB on a busy machine) and every call spent ~50 s reading and
    # rewriting it, even for one file. Linting the changed files takes milliseconds without it.
    # No --quiet: with it SwiftFormat 0.64 prints only "Source input did not pass lint check." and no finding, so this
    # layer never refused anything. Its findings are `<path>:<line>:<col>: error: (<rule>) <message>` lines.
    code, out = run([str(binary), "--lint", "--config", str(config), "--cache", "ignore", *present], tree)
    # Its verdicts exit 0 (clean) or 1 (findings). A file it cannot parse, a bad config or a crash exits otherwise
    # (70), and keeping only the finding lines of that run passed a push it never read.
    if code not in (0, 1):
        return f"SwiftFormat gave no verdict: exit {code}: {' '.join(out.strip().splitlines()[-2:])[:300]}"
    found = "\n".join(l for l in out.splitlines() if SWIFTFORMAT_FINDING.match(l))
    # Exit 1 is "the lint failed": with no line the gate reads as a finding (a changed output format), it is no verdict,
    # never "clean" (#41827 review: unrecognized checker output must not count as a pass).
    if code == 1 and not found:
        return f"SwiftFormat gave no verdict: exit 1 with no finding line: {' '.join(out.strip().splitlines()[-2:])[:300]}"
    return found


RUST_SCOPE = "cmux-tui/"


EDITION = re.compile(r'^\s*edition\s*=\s*"(\d{4})"', re.M)


def rust_edition(repo: Path) -> str:
    """The cmux-tui workspace's Rust edition (`[workspace.package] edition`), else 2024."""
    try:
        text = (repo / RUST_SCOPE / "Cargo.toml").read_text()
    except OSError:
        return "2024"
    found = EDITION.search(text)
    return found.group(1) if found else "2024"


def _manifest_text(repo: Path, tree: Path, rel: str) -> str | None:
    """REL's text in the judged tree, else in the checkout, else None."""
    for root in (tree, repo):
        try:
            return (root / rel).read_text()
        except OSError:
            continue
    return None


# The files the rustfmt layer reads from the checkout around the judged files: each crate's manifest (its edition, or
# its own [workspace]), the config, and the toolchain pin rustup reads from the folder rustfmt runs in.
RUST_WORKSPACE_FILES = ("Cargo.toml", "rustfmt.toml", ".rustfmt.toml", "rust-toolchain.toml", "rust-toolchain")


def has_work_tree(repo: Path) -> bool:
    """REPO is a checkout, not a clone with no work tree (a bare mirror or core.bare clone root, REPO its git dir)."""
    done = subprocess.run(["git", "-C", str(absolute(repo)), "rev-parse", "--is-inside-work-tree"],
                          capture_output=True, text=True)
    return done.returncode == 0 and done.stdout.strip() == "true"


def rust_workspace_root(repo: Path, head: str, work: Path) -> Path:
    """The folder rustfmt() reads the cmux-tui workspace from: the checkout, or, for a clone with no work tree (the
    bare mirror repo_publish pushes from), the head's RUST_WORKSPACE_FILES written under WORK from git objects. Without
    them that push found no rustfmt.toml and the layer judged nothing."""
    if has_work_tree(repo):
        return repo
    names = [p for p in ls_tree(repo, head, RUST_SCOPE) if p.rsplit("/", 1)[-1] in RUST_WORKSPACE_FILES]
    root = work / "rust-workspace"
    write_tree(repo, root, {p: head for p in [*names, "rust-toolchain.toml", "rust-toolchain"]}, index=False)
    (root / RUST_SCOPE).mkdir(parents=True, exist_ok=True)  # rustfmt runs there
    return root


def rustfmt_edition(repo: Path, tree: Path, path: str) -> str | None:
    """The edition `cargo fmt --all` in cmux-tui/ formats PATH with, or None when it does not format PATH at all.

    The nearest Cargo.toml above PATH names its crate. A crate with its own `[workspace]`, or one the cmux-tui
    workspace lists under `exclude`, is outside that check (cmux-rd-host: own workspace, edition 2021), so the
    layer leaves its files alone rather than judge them by another crate's edition. A crate's literal `edition`
    wins; `edition.workspace = true` (or none) is the workspace's."""
    root_text = _manifest_text(repo, tree, RUST_SCOPE + "Cargo.toml") or ""
    excluded = set()
    found = re.search(r"^\s*exclude\s*=\s*\[(.*?)\]", root_text, re.M | re.S)
    if found:
        excluded = {RUST_SCOPE + e for e in re.findall(r'"([^"]+)"', found.group(1))}
    crate = Path(path).parent
    while str(crate).startswith(RUST_SCOPE.rstrip("/")) and str(crate) != RUST_SCOPE.rstrip("/"):
        text = _manifest_text(repo, tree, f"{crate}/Cargo.toml")
        if text is not None:
            if str(crate) in excluded or re.search(r"^\s*\[workspace\]", text, re.M):
                return None
            own = EDITION.search(text)
            return own.group(1) if own else rust_edition(repo)
        crate = crate.parent
    return rust_edition(repo)


# rustup's answers when the toolchain rust-toolchain.toml pins, or its rustfmt component, is not installed
# (RUSTUP_AUTO_INSTALL=0): `error: 'rustfmt' is not installed for the toolchain 'T'` (newer: `... 'T'.`, `... for
# the custom toolchain 'T'`), `error: toolchain 'T' is not installed`, `error: override toolchain 'T' is not
# installed`, and `error: the 'rustfmt' binary, normally provided by the 'rustfmt' component, is not applicable to the
# 'T' toolchain`. Each is the whole of stderr's first line, and rustup prints nothing after it but its own hint
# (RUSTUP_HINT): `help: run `rustup ...` to install it`, or `To install, run `rustup ...``.
RUSTUP_MISSING = re.compile(
    r"error: (?:'rustfmt(?:\.exe)?' is not installed for the (?:custom )?toolchain '[^'\n]+'\.?"
    r"|(?:override )?toolchain '[^'\n]+' is not installed"
    r"|the 'rustfmt(?:\.exe)?' binary, normally provided by the 'rustfmt' component, is not applicable to the "
    r"'[^'\n]+' toolchain)")
RUSTUP_HINT = re.compile(r"(?:help: (?:run|use) `rustup [^`\n]+`(?: to install it)?|To install, run `rustup [^`\n]+`)\.?")


def rustup_missing(stderr: bytes) -> bool:
    """True when STDERR is rustup's "no such toolchain or component" answer and nothing else: its error as the first
    line, then only rustup's own hint. A rustfmt diagnostic or a panic that carries such a line anywhere else is not
    (#41888 review: a diagnostic quoting `let toolchain = ;` passed as a missing component)."""
    lines = [line.strip() for line in stderr.decode(errors="replace").splitlines() if line.strip()]
    return bool(lines) and RUSTUP_MISSING.fullmatch(lines[0]) is not None and all(
        RUSTUP_HINT.fullmatch(line) for line in lines[1:])


def resolve_rustfmt(env: dict[str, str], cwd: Path) -> Path | None:
    """The rustfmt the layer runs: the first file named rustfmt, executable or not, in a folder of ENV's PATH, each
    folder read from CWD (the folder rustfmt runs in) as the shell reads it there, an empty one being CWD itself; None
    when there is none. rustfmt() runs exactly this file, so "is it there" and "what runs" are one lookup (#41945
    review: the probe read PATH=. and an empty entry from the gate's own folder while rustfmt ran in cmux-tui/), and
    a test that mocks the run mocks this too, with no real install."""
    cwd = absolute(cwd)
    for folder in env.get("PATH", os.defpath).split(os.pathsep):
        candidate = absolute((cwd / folder) / "rustfmt")  # an absolute folder replaces CWD; "" and "." are CWD
        if candidate.is_file():
            return candidate
    return None


def rustfmt(repo: Path, config: Path, tree: Path, rust: list[str]) -> str:
    """One finding per changed cmux-tui Rust file that rustfmt would change: `<path>: not rustfmt-clean ...`.

    Each file goes through rustfmt's stdin mode, so only that file is judged (a path argument would also format the
    files its `mod` lines name). The rustfmt is the one the cmux-tui checkout pins (rust-toolchain.toml, run in
    cmux-tui/), never installed for this check; with no rustfmt on PATH, or rustup's own answer that the pinned
    toolchain or its rustfmt is not installed, the layer warns and finds nothing; a rustfmt that will not start is no
    verdict. The tip's `cargo fmt --all --check` (cmux-tui-rust-check.sh fmt) stays the backstop."""
    repo, config, tree = absolute(repo), absolute(config), absolute(tree)
    present = [p for p in rust if (tree / p).is_file()]
    if not present or not config.is_file():
        return ""
    env = {**os.environ, "RUSTUP_AUTO_INSTALL": "0"}
    # No rustfmt (and no rustup proxy) on PATH: not available here, which warns. Asked of PATH itself, from the folder
    # rustfmt runs in: a launch that raises FileNotFoundError can also be a rustfmt that is there with a missing `#!`
    # interpreter (#41927 review). Any file named rustfmt counts, executable or not: one that will not start is no
    # verdict, below. The file found is the one run, by its path (#41945 review).
    scope = repo / RUST_SCOPE
    binary = resolve_rustfmt(env, scope)
    if binary is None:
        log("prepush-gate: WARNING: no rustfmt on PATH; Rust formatting NOT checked")
        return ""
    findings = []
    for path in present:
        edition = rustfmt_edition(repo, tree, path)
        if edition is None:
            continue  # outside the cmux-tui workspace's `cargo fmt --all`: not this layer's to judge
        args = [str(binary), "--edition", edition, "--config-path", str(config), "--emit", "stdout"]
        source = (tree / path).read_bytes()
        try:
            done = run_fed(args, source, cwd=scope, env=env, capture_output=True, timeout=loaded_timeout(60))
        except subprocess.TimeoutExpired:
            # It started and did not finish: no verdict on the file, not a pass (no rustfmt at all, below, warns).
            return f"rustfmt gave no verdict: timed out after 60s on {path}"
        except OSError as error:
            # A rustfmt that is on PATH and would not start (not executable, a `#!` interpreter that is gone, raising
            # FileNotFoundError): no verdict (#41888 and #41927 review).
            return f"rustfmt gave no verdict: it could not be started on {path} ({type(error).__name__}: {error})"
        if done.returncode != 0:
            # Only rustup's own "no such toolchain or component" answer is "not available here" and warns, and only
            # as the whole of stderr (rustup_missing): a rustfmt diagnostic quotes the source, which can say
            # "toolchain" or "not installed" anywhere (#41888 review). Then a parse error is a finding; any other
            # failure (a panic, a crash) is no verdict, never a pass (#41827 review).
            if rustup_missing(done.stderr):
                log("prepush-gate: WARNING: the pinned rustfmt is not available here (rustup component add rustfmt in "
                    f"cmux-tui/); Rust formatting NOT checked: {done.stderr.decode(errors='replace').strip()[:200]}")
                return ""
            # A parse error is rustfmt's exit 1 with its diagnostic first; a panic (exit 101) quoting `error:` is not.
            first = next((line.strip() for line in done.stderr.splitlines() if line.strip()), b"")
            if done.returncode == 1 and (first.startswith(b"error[") or first.startswith(b"error:")):
                findings.append(f"{path}: rustfmt cannot parse it: "
                                f"{done.stderr.decode(errors='replace').strip().splitlines()[0][:200]}")
                continue
            tail = " ".join(done.stderr.decode(errors="replace").strip().splitlines()[-2:])[:300] or "no output"
            return f"rustfmt gave no verdict: exit {done.returncode} on {path}: {tail}"
        if done.stdout != source:
            findings.append(f"{path}: not rustfmt-clean; run `cargo fmt` in cmux-tui/ (the pre-commit hook does this)")
    return "\n".join(findings)


# SwiftLint loads sourcekitd at start, even for syntax-only rules, from the toolchain `xcrun -find swift` names, and
# never from the Command Line Tools (their usr/lib layout). With those as the active developer dir and DEVELOPER_DIR
# unset it traps (exit 133) before it reads a file: "Loading sourcekitdInProc.framework/Versions/A/sourcekitdInProc
# failed".
SOURCEKITD = "Toolchains/XcodeDefault.xctoolchain/usr/lib/sourcekitdInProc.framework/Versions/A/sourcekitdInProc"


def swiftlint_developer_dir() -> tuple[str | None, str | None]:
    """(the DEVELOPER_DIR to run SwiftLint with, a hint for its no verdict when no developer dir has SOURCEKITD).
    Neither off macOS, when DEVELOPER_DIR is set, or when the active developer dir (`xcode-select -p`) has SOURCEKITD;
    else the first installed Xcode with it: /Applications/Xcode.app, then the other /Applications/Xcode*.app by name.
    The dir goes to SwiftLint's environment only: nothing global (xcode-select -s) changes."""
    if platform.system() != "Darwin" or os.environ.get("DEVELOPER_DIR"):
        return None, None
    try:
        active = subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True, text=True, timeout=10,
                                stdin=subprocess.DEVNULL).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        active = ""
    if active and (Path(active) / SOURCEKITD).is_file():
        return None, None
    apps = Path("/Applications")
    for app in [apps / "Xcode.app", *sorted(p for p in apps.glob("Xcode*.app") if p.name != "Xcode.app")]:
        if (app / "Contents" / "Developer" / SOURCEKITD).is_file():
            return str(app / "Contents" / "Developer"), None
    return None, (f"no full Xcode: SwiftLint loads sourcekitd from one, and the active developer dir "
                  f"({active or 'unknown'}) and /Applications/Xcode*.app have none; install Xcode, or set DEVELOPER_DIR "
                  "to an Xcode's Contents/Developer")


def swiftlint(binary: Path, config: Path, tree: Path, swift: list[str]) -> str:
    binary, config, tree = absolute(binary), absolute(config), absolute(tree)
    present = [p for p in swift if (tree / p).is_file()]
    if not present:
        return ""
    developer, hint = swiftlint_developer_dir()
    code, out = run([str(binary), "lint", "--config", str(config), "--quiet", "--no-cache", "--reporter", "xcode",
                     *present], tree, extra_env={"DEVELOPER_DIR": developer} if developer else None)
    # Its verdicts exit 0, 2 (serious violations) or 3 (strict warnings). A config it cannot read or a crash exits 1
    # or a signal, and keeping only the located lines of that run passed a push it never read.
    if code not in (0, 2, 3):
        said = " ".join(out.strip().splitlines()[-2:])[:300]
        # The hint goes first: the gate prints only this line's first 300 characters (the NoVerdict at the head).
        if hint and "sourcekitd" in out:
            said = f"{hint}. SwiftLint said: {said}"
        return f"SwiftLint gave no verdict: exit {code}: {said}"
    found = "\n".join(l for l in out.splitlines() if LOCATION.search(l))
    # Exit 2 or 3 says it found violations: with no located line the gate reads, that is no verdict, never "clean".
    if code in (2, 3) and not found:
        return f"SwiftLint gave no verdict: exit {code} with no located finding: {' '.join(out.strip().splitlines()[-2:])[:300]}"
    return found


# ---------------------------------------------------------------- gate

def _json_at(repo: Path, rev: str, path: str) -> dict:
    repo = absolute(repo)
    result = subprocess.run(["git", "-C", str(repo), "show", f"{rev}:{path}"], capture_output=True)
    try:
        value = json.loads(result.stdout) if result.returncode == 0 else {}
    except ValueError:
        value = {}
    return value if isinstance(value, dict) else {}


def _allow_entries(data: dict) -> dict[tuple, dict]:
    return {(e.get("path"), e.get("class")): e for e in data.get("allow") or [] if isinstance(e, dict)}


def _rows(data: object, prefix: tuple = ()) -> dict[tuple, int]:
    """The baseline's leaves {(section, ..., module): hits}."""
    if isinstance(data, dict):
        out = {}
        for key, value in data.items():
            if not str(key).startswith("_"):
                out.update(_rows(value, prefix + (str(key),)))
        return out
    return {prefix: data} if isinstance(data, int) and not isinstance(data, bool) else {}


def crash_raises(repo: Path, base: str, head: str) -> list[tuple[str, str, str | None, dict, dict]]:
    """Per non-merge commit of BASE..HEAD that changes the crash data: (sha, subject, its Crash-allow-OK trailer or
    None, {allowlist key: entry added or raised}, {baseline row: value raised}), against the commit's own parent."""
    out = git(repo, "log", "--reverse", "--no-merges", "--format=%x1e%H%x1f%B", f"{base}..{head}", "--",
              CRASH_ALLOWLIST, CRASH_BASELINE, check=False).decode(errors="replace")
    found = []
    for record in out.split("\x1e")[1:]:
        sha, _, message = record.partition("\x1f")
        sha = sha.strip()
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            continue
        old, new = _allow_entries(_json_at(repo, sha + "^", CRASH_ALLOWLIST)), _allow_entries(_json_at(repo, sha, CRASH_ALLOWLIST))
        allow = {k: e for k, e in new.items() if k not in old or (e.get("count") or 0) > (old[k].get("count") or 0)}
        old_rows, new_rows = _rows(_json_at(repo, sha + "^", CRASH_BASELINE)), _rows(_json_at(repo, sha, CRASH_BASELINE))
        rows = {k: v for k, v in new_rows.items() if v > old_rows.get(k, 0)}
        if allow or rows:
            trailer = CRASH_OK.search(message)
            subject = message.strip().splitlines()[0] if message.strip() else ""
            found.append((sha, subject, trailer.group(1).strip() if trailer else None, allow, rows))
    return found


def _ratchet_rows(text: str, keys: tuple[int, ...], count: int, name: str = "") -> dict[tuple[str, ...], int]:
    """{key: count} of a ratchet baseline's rows; comments, blank and malformed lines are not rows. NAME's
    RATCHET_KEY_FORMS bring each key to its one form, and rows that then share a key add up."""
    forms = RATCHET_KEY_FORMS.get(name, {})
    rows: dict[tuple[str, ...], int] = {}
    for line in text.splitlines():
        parts = line.split("\t")
        if line.startswith("#") or len(parts) <= max(*keys, count) or not parts[count].isdigit():
            continue
        key = tuple(forms[i](parts[i]) if i in forms else parts[i] for i in keys)
        rows[key] = rows.get(key, 0) + parse_tool_int(parts[count], "ratchet count")
    return rows


def carry_renamed_rows(lines: list[str], moved: dict[str, str], parse, pushed_paths: set[str],
                       count: int) -> tuple[list[str], list[str]]:
    """(LINES with carried rows, notes): each installed row of an old path in MOVED ({new: old}) is also given to its
    new path (column 0), added to any row the new path already has: a moved file is the same code, never a new file's
    debt. Only while the pushed copy (PUSHED_PATHS, its row paths) keeps no row for the old path, as a move leaves it;
    an old path that still has its own row keeps it, and the new path takes nothing. The rows are capped at the old
    row's count here, and at the pushed copy's own row by the lowering after."""
    old_to_new: dict[str, list[str]] = {}
    for new, old in moved.items():
        if old not in pushed_paths and new != old:
            old_to_new.setdefault(old, []).append(new)
    if not old_to_new:
        return lines, []
    gains: dict[tuple[str, ...], tuple[int, str]] = {}
    for line in lines:
        row = parse(line)
        if not row:
            continue
        (key, n), = row.items()
        for new in old_to_new.get(key[0], ()):
            new_key = (new, *key[1:])
            prior, _ = gains.get(new_key, (0, line))
            gains[new_key] = (prior + n, line)
    out, notes = [], []
    for line in lines:
        row = parse(line)
        if row:
            (key, n), = row.items()
            if key in gains:
                gain, _ = gains.pop(key)
                parts = line.rstrip("\n").split("\t")
                parts[count] = str(n + gain)
                line = "\t".join(parts) + ("\n" if line.endswith("\n") else "")
                notes.append(f"{' '.join(key)} {n} -> {n + gain} (carried across a rename)")
        out.append(line)
    for new_key, (gain, template) in sorted(gains.items()):
        parts = template.rstrip("\n").split("\t")
        parts[0] = new_key[0]
        parts[count] = str(gain)
        if out and not out[-1].endswith("\n"):
            out[-1] += "\n"
        out.append("\t".join(parts) + "\n")
        notes.append(f"{' '.join(new_key)} 0 -> {gain} (carried across a rename)")
    return out, notes


def carry_renamed_lines(lines: list[str], moved: dict[str, str], listed: set[str]) -> list[str]:
    """The LINE_BASELINES lines ("path: site") of each old path in MOVED, under its new path, while the pushed copy
    (LISTED) no longer lists the old line; the shrink-only filter after keeps one only if the pushed copy lists it."""
    out = []
    for new, old in moved.items():
        for line in lines:
            if line.startswith(old + ":") and line.rstrip("\n") not in listed:
                carried = new + line[len(old):]
                out.append(carried if carried.endswith("\n") else carried + "\n")
    return out


def lower_ratchet_baselines(repo: Path, rev: str, scripts_dir: Path, moved: dict[str, str] | None = None) -> list[str]:
    """Rewrite each RATCHET_BASELINES file in SCRIPTS_DIR (a tree's copy of the installed scripts) so a row reads REV's
    own count where that is lower (a row REV deleted reads 0 and is dropped); every other line stays the installed
    one, so a raise or a new row is never taken. REV without the file changes nothing. Returns what was lowered.
    MOVED ({new path: old path}, baseline_renames.py) first gives each new path its old path's installed row and line
    (carry_renamed_rows), so a moved file is the same code; the lowering then caps it at REV's own row."""
    taken: list[str] = []
    # One `cat-file --batch` for every baseline, not a `git show` each: each git start costs 0.3 s on a big mirror, and
    # this runs for every side of every tree a gate builds (2026-11-21: 13 s of one merge push's dependency trees).
    try:
        texts = git_batch.cat_file(repo, [f"{rev}:{SCRIPTS}/{name}" for name in (*RATCHET_BASELINES, *LINE_BASELINES)])
    except git_batch.GitError as error:
        raise CannotDecide(f"prepush-gate: {error}")
    entries = ratchet_entry_texts(repo, rev)
    fold_ratchet_entries(scripts_dir)
    for name, (keys, count) in RATCHET_BASELINES.items():
        path = scripts_dir / name
        own = texts.get(f"{rev}:{SCRIPTS}/{name}")
        if not path.is_file() or own is None:
            continue
        pushed = _ratchet_rows(_with_newline(own.decode(errors="replace")) + entries.get(name, ""), keys, count, name)
        installed_lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
        carried = carry_renamed_rows(installed_lines, moved or {},
                                     lambda line: _ratchet_rows(line, keys, count, name),
                                     set(k[0] for k in pushed), count)
        taken += [f"{name}: {note}" for note in carried[1]]
        lines, changed = [], bool(carried[1])
        # Installed rows that share a key (two written forms of one text) share the push's count: each takes what
        # is left of it, in file order.
        left = dict(pushed)
        for line in carried[0]:
            row = _ratchet_rows(line, keys, count, name)
            if not row:
                lines.append(line)
                continue
            (key, installed), = row.items()
            now = min(installed, left.get(key, 0))
            left[key] = left.get(key, 0) - now
            if now >= installed:
                lines.append(line)
                continue
            changed = True
            if now == 0:
                taken.append(f"{name}: {' '.join(key)} {installed} -> 0 (row deleted)")
                continue
            parts = line.rstrip("\n").split("\t")
            parts[count] = str(now)
            lines.append("\t".join(parts) + ("\n" if line.endswith("\n") else ""))
            taken.append(f"{name}: {' '.join(key)} {installed} -> {now}")
        if changed:
            path.write_text("".join(lines), encoding="utf-8")
    for name in LINE_BASELINES:
        path = scripts_dir / name
        own = texts.get(f"{rev}:{SCRIPTS}/{name}")
        if not path.is_file() or own is None:
            continue
        listed = set(own.decode(errors="replace").splitlines())
        installed = path.read_text(encoding="utf-8").splitlines(keepends=True)
        carried = carry_renamed_lines(installed, moved or {}, listed)
        # A comment or blank line stays; a site line stays only while the pushed copy still lists it.
        kept = [line for line in installed + carried
                if not line.strip() or line.startswith("#") or line.rstrip("\n") in listed]
        if kept != installed:
            taken += [f"{name}: {line.rstrip()} (line removed)" for line in installed if line not in kept]
            taken += [f"{name}: {line.rstrip()} (carried across a rename)" for line in carried if line in kept]
            path.write_text("".join(kept), encoding="utf-8")
    return taken


def apply_reviewed_crash_data(repo: Path, base: str, head: str, scripts_dir: Path) -> list[str]:
    """Write into SCRIPTS_DIR (the head tree's installed scripts) the crash data raises of the pushed commits that
    carry a Crash-allow-OK trailer, over the installed files; a raise without one stays out, so it is still refused.
    Returns what was taken, one line each, for the gate to print."""
    taken: list[str] = []
    allow_path, baseline_path = scripts_dir / Path(CRASH_ALLOWLIST).name, scripts_dir / Path(CRASH_BASELINE).name
    try:
        allow_data = json.loads(allow_path.read_text()) if allow_path.is_file() else {"banned": [], "allow": []}
        baseline = json.loads(baseline_path.read_text()) if baseline_path.is_file() else {}
    except (OSError, ValueError):
        return taken
    changed = False
    for sha, subject, trailer, allow, rows in crash_raises(repo, base, head):
        if trailer is None:
            continue
        entries = [e for e in allow_data.setdefault("allow", []) if isinstance(e, dict)]
        for key, entry in allow.items():
            entries = [e for e in entries if (e.get("path"), e.get("class")) != key] + [entry]
            taken.append(f"{sha[:11]} (Crash-allow-OK: {trailer[:60]}): allow {key[1]} in {key[0]} count {entry.get('count')}")
        allow_data["allow"] = entries
        for row, value in rows.items():
            node = baseline
            for part in row[:-1]:
                node = node.setdefault(part, {}) if isinstance(node, dict) else None
            if isinstance(node, dict) and value > (node.get(row[-1]) or 0):
                node[row[-1]] = value
                taken.append(f"{sha[:11]} (Crash-allow-OK: {trailer[:60]}): baseline {'.'.join(row)} -> {value}")
        changed = changed or bool(allow or rows)
    if changed:
        allow_path.write_text(json.dumps(allow_data, indent=1) + "\n")
        baseline_path.write_text(json.dumps(baseline, indent=1, sort_keys=True) + "\n")
    return taken


def crash_allow_unreviewed(repo: Path, base: str, head: str) -> list[str]:
    """Each commit of BASE..HEAD that adds or raises a crash allowlist entry without a Crash-allow-OK trailer."""
    return [f"{sha[:11]} {subject[:70]}: adds {', '.join(f'{k[1]} in {k[0]}' for k in list(allow)[:3])}"
            f"{f' and {len(allow) - 3} more' if len(allow) > 3 else ''} to {CRASH_ALLOWLIST} without a "
            "`Crash-allow-OK: <reviewer or review id>` trailer"
            for sha, subject, trailer, allow, _ in crash_raises(repo, base, head) if allow and trailer is None]


class ProcessScanRaise(NamedTuple):
    """A process-scan row HEAD holds with more lines than BASE's."""
    path: str
    count: int
    row: str
    review: str  # "<sha> (<reviewer>)" of the commit that says so, else ""
    missing: str  # what the review lacks, else ""


def process_scan_raises(repo: Path, base: str, head: str, moved: dict[str, str]) -> list[ProcessScanRaise]:
    """Each process-scan row BASE..HEAD adds or raises. A row that moved with its file (MOVED) is no raise. It is
    reviewed when it is one `keep` row with a reason, and a non-merge commit of BASE..HEAD raised it to exactly this row
    under a Process-scan-OK trailer that names its path and its count."""
    table, keys, count = f"{SCRIPTS}/{PROCESS_SCAN_TABLE}", *RATCHET_BASELINES[PROCESS_SCAN_TABLE]

    def rows(text: str) -> dict[tuple[str, ...], int]:
        return _ratchet_rows(text, keys, count, PROCESS_SCAN_TABLE)

    def tables(*revs: str) -> list[str]:
        try:
            blobs = git_batch.cat_file(repo, [f"{rev}:{table}" for rev in revs])
        except git_batch.GitError as error:
            raise CannotDecide(f"prepush-gate: {error}")
        return [(blobs.get(f"{rev}:{table}") or b"").decode(errors="replace") for rev in revs]

    old, new = tables(base, head)
    if old == new:
        return []
    now = rows(new)
    carried = carry_renamed_rows(old.splitlines(keepends=True), moved, rows, {key[0] for key in now}, count)[0]
    before = rows("".join(carried))
    raised = {key[0]: n for key, n in now.items() if n > before.get(key, 0)}
    if not raised:
        return []
    said: dict[str, list[tuple[int, str, str]]] = {}  # path -> (count named, the commit's own row or "", who)
    log_out = git(repo, "log", "--reverse", "--no-merges", "--format=%x1e%H%x1f%B", f"{base}..{head}", "--",
                  table).decode(errors="replace")
    for record in log_out.split("\x1e")[1:]:
        sha, _, message = record.partition("\x1f")
        named = PROCESS_SCAN_OK.findall(message)
        if not named:
            continue
        parent, own = tables(f"{sha.strip()}^", sha.strip())
        was, has = rows(parent), rows(own)
        for path, number, who in named:
            row = next((line for line in own.splitlines() if line.startswith(path + "\t")), "")
            rose = has.get((path,), 0) > was.get((path,), 0)
            said.setdefault(path, []).append((parse_tool_int(number, "Process-scan-OK count"), row if rose else "",
                                              f"{sha.strip()[:11]} ({who.strip()[:60]})"))
    found = []
    for path, n in sorted(raised.items()):
        lines = [line for line in new.splitlines() if line.startswith(path + "\t")]
        parts = lines[0].split("\t")
        reviews = said.get(path, [])
        who = next((by for number, row, by in reviews if number == n and row == lines[0]), "")
        if len(lines) != 1:
            missing = f"has {len(lines)} rows, not one"
        elif len(parts) < 4 or parts[2] != "keep" or not parts[3].strip():
            missing = "is not a `keep` row with a reason"
        elif not reviews:
            missing = "has no Process-scan-OK trailer on the commit that raises it"
        elif not who:
            missing = ("is not the row its Process-scan-OK trailer names ("
                       + ", ".join(f"{by}: {number} line(s)" for number, _, by in reviews) + ")")
        else:
            missing = ""
        found.append(ProcessScanRaise(path, n, lines[0], "" if missing else who, missing))
    return found


def apply_reviewed_process_scan_rows(repo: Path, base: str, head: str, moved: dict[str, str],
                                     scripts_dir: Path) -> list[str]:
    """Write each reviewed raise of process_scan_raises into SCRIPTS_DIR's process-scan table (the head tree's copy of
    the installed one), in place of the path's installed row. Returns what was taken, one line each."""
    path = scripts_dir / PROCESS_SCAN_TABLE
    reviewed = [r for r in process_scan_raises(repo, base, head, moved) if r.review]
    if not reviewed or not path.is_file():
        return []
    paths = tuple(r.path + "\t" for r in reviewed)
    kept = [line for line in path.read_text(encoding="utf-8").splitlines() if not line.startswith(paths)]
    path.write_text("\n".join([*kept, *(r.row for r in reviewed)]) + "\n", encoding="utf-8")
    return [f"{r.review}: {r.path} {r.count} line(s)" for r in reviewed]


def process_scan_unreviewed(repo: Path, base: str, head: str, trusted_scripts: Path | None) -> list[str]:
    """Each row BASE..HEAD adds or raises in the process-scan table without its review."""
    if f"{SCRIPTS}/{PROCESS_SCAN_TABLE}" not in diff_names(repo, base, head):
        return []
    moved = baseline_moves(repo, base, head, trusted_scripts)
    return [f"{SCRIPTS}/{PROCESS_SCAN_TABLE}: {r.path} ({r.count} line(s)) {r.missing}. A reviewed exception is a "
            f"`keep` row with its reason, in a commit with the line `Process-scan-OK: {r.path} {r.count} "
            "<reviewer or review id>`" for r in process_scan_raises(repo, base, head, moved) if not r.review]


PANIC_ALLOW_CHECK = "Panic ratchet allow reasons (rust_panic_ratchet.py: an allow of its lints says reason = \"...\")"
PANIC_RATCHET_SCRIPT = SCRIPTS + "/rust_panic_ratchet.py"
PANIC_ALLOW_SCOPES = ("cmux-tui/crates/", "cmux-tui/bindings/")
PANIC_ALLOW_HINT = ("Panic ratchet allow reasons: give each listed `#[allow(clippy::<lint>)]` its "
                    "`reason = \"why it cannot panic\"` (and use allow, not expect, for these lints). CI's Rust panic "
                    "ratchet fails a reasonless allow in any file the change touches, the base's own included.")


def panic_allow_reasons(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """The reasonless (or `expect`) allows of the panic ratchet's lints in the Rust files the push changes, as CI's
    Rust panic ratchet (rust_panic_ratchet.py allow_without_reason, its own code) reports them at HEAD.

    That half of the ratchet reads source text only, while its counting half needs a cmux-tui clippy build, so CI was
    the first to say it: in a 2026-11-26 sample of 83 merged cmux PRs, 3 of 35 that took past an hour made a later
    commit only to add a reason (#47140, #55721, #54225). CI fails such an allow in any file the change touches, a
    base allow too (#56273 spared only untouched files), so this does as well: the push's own files are the change's.
    """
    names = diff_names(repo, base, head, diff_filter="d", prefixes=PANIC_ALLOW_SCOPES)
    rust = [p for p in names if p.endswith(".rs")]
    if not rust:
        return []
    script = check_script(repo, head, PANIC_RATCHET_SCRIPT, trusted_scripts, base)
    if script is None:
        return []  # a commit older than the ratchet
    with tempfile.TemporaryDirectory(prefix="cmux-panic-allow-") as tmp:
        root = absolute(Path(tmp))
        check = root / "rust_panic_ratchet.py"
        check.write_bytes(script)
        spec = importlib.util.spec_from_file_location("cmux_panic_allow_" + hashlib.sha256(script).hexdigest()[:12],
                                                      check)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        if not hasattr(module, "allow_without_reason"):
            return []  # an older ratchet without the scan
        tree = root / "tree"
        for path in rust:
            blob = blob_at(repo, head, path)
            if blob is None:
                continue
            target = tree / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(blob)
        return list(module.allow_without_reason(str(tree)))


STALE_INSTALL = "the installed hook is older than the checks this push needs: rerun scripts/install-git-hooks.sh"


def main_based(repo: Path, head: str, head_tree: Path) -> bool:
    """True for a push cut from main: HEAD's tree has no CmuxNext app entry, or the commit where HEAD left origin/main
    is not on origin/feat-cmux-next (HEAD_TREE holds HEAD's copy of the entry when HEAD has one)."""
    repo, head_tree = absolute(repo), absolute(head_tree)
    if not (head_tree / APP_ENTRY).is_file():
        return True
    feat = DEFAULT_BASE_REFS[0]
    if not (rev_ok(repo, MAIN_REF) and rev_ok(repo, feat)):
        return False
    fork = git(repo, "merge-base", head, MAIN_REF, check=False).decode().strip()
    return bool(fork) and subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", fork, feat],
                                         capture_output=True).returncode == 1


def load_crash_ratchet(repo: Path, head_tree: Path, trusted_scripts: Path | None, on_main: bool, work: Path):
    """CI's crash ratchet (crash_ratchet.py) as a module, never the pushed copy on a hook run: origin/main's for a
    main-based push when main has one, else the installed reviewed copy (HEAD_TREE's scripts on a hook run; the head's,
    else this checkout's, on a plain run). A hook install without it refuses."""
    candidates: list[Path] = []
    if on_main:
        source = blob_at(repo, MAIN_REF, f"{SCRIPTS}/{CRASH_RATCHET}")
        if source is not None:
            folder = work / "main-crash-ratchet"
            folder.mkdir(parents=True, exist_ok=True)
            (folder / CRASH_RATCHET).write_bytes(source)
            allowlist = blob_at(repo, MAIN_REF, f"{SCRIPTS}/crash-allowlist.json")
            if allowlist is not None:
                (folder / "crash-allowlist.json").write_bytes(allowlist)
            candidates.append(folder / CRASH_RATCHET)
    candidates.append(head_tree / SCRIPTS / CRASH_RATCHET)
    if trusted_scripts is None:
        candidates.append(Path(__file__).with_name(CRASH_RATCHET))
    for script in candidates:
        if not script.is_file():
            continue
        name = "cmux_crash_ratchet_" + hashlib.sha256(str(script).encode()).hexdigest()[:12]
        spec = importlib.util.spec_from_file_location(name, script)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        if all(hasattr(module, attr) for attr in ("Scan", "scan_rust", "scan_rows", "baseline_rows", "load_baseline",
                                                  "proven_moves", "WAIVED")):
            return module
        log(f"prepush-gate: {script} has no crash ratchet this gate can call; trying the next copy")
    raise CannotDecide(f"prepush-gate: {STALE_INSTALL} (it has no {CRASH_RATCHET}).")


def rust_owner_files(path: str) -> list[str]:
    """The files that can declare PATH's module or a folder above it (`#[cfg(test)] mod name;` makes PATH test code):
    for cmux-tui/crates/C/src/a/b.rs, src/a.rs and src/a/mod.rs, then src/lib.rs and src/main.rs."""
    crate, sep, rest = path.partition("/src/")
    if not sep:
        return []
    folders = rest.split("/")[:-1]
    owners = [f"{crate}/src/lib.rs", f"{crate}/src/main.rs"]
    for depth in range(1, len(folders) + 1):
        above = "/".join([crate, "src", *folders[:depth - 1]])
        owners += [f"{above}/{folders[depth - 1]}.rs", f"{above}/{folders[depth - 1]}/mod.rs"]
    return [p for p in owners if p != path]


def add_blobs(repo: Path, tree: Path, rev: str, paths: list[str]) -> None:
    """Write each of PATHS that TREE lacks and REV has into TREE (one `git cat-file --batch`)."""
    wanted = [p for p in paths if not (tree / p).exists()]
    try:
        blobs = git_batch.cat_file(repo, [f"{rev}:{p}" for p in wanted])
    except git_batch.GitError as error:
        raise CannotDecide(f"prepush-gate: {error}")
    for path in wanted:
        blob = blobs[f"{rev}:{path}"]
        if blob is not None:
            (tree / path).parent.mkdir(parents=True, exist_ok=True)
            (tree / path).write_bytes(blob)


def carry_crash_moves(repo: Path, base: str, head: str, moved: dict[str, str], scripts_dir: Path,
                      work: Path) -> list[str]:
    """Give the crash baseline in SCRIPTS_DIR (the head tree's installed copy, which Crash safety reads) the hits of
    each renamed Rust file (MOVED, {new: old}) that changed crate, where the push's own baseline moved them: CI's
    crash_ratchet.carry_moves over the proven moves (the same lines, gone from the old crate's files and in the new
    one's), capped at the installed source row and at the push's own new row; the source row goes down by as much.
    Only the renamed files are scanned. Returns what was carried."""
    pairs = [(new, old) for new, old in moved.items() if new.endswith(".rs") and old.endswith(".rs")
             and new.startswith(RUST_CRATES) and old.startswith(RUST_CRATES)
             and new.split("/")[2] != old.split("/")[2]]
    baseline_path = scripts_dir / Path(CRASH_BASELINE).name
    if not pairs or not baseline_path.is_file() or not (scripts_dir / CRASH_RATCHET).is_file():
        return []
    spec = importlib.util.spec_from_file_location("cmux_crash_ratchet_carry", scripts_dir / CRASH_RATCHET)
    ratchet = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ratchet)
    if not all(hasattr(ratchet, a) for a in ("Scan", "scan_rust", "baseline_rows", "baseline_data", "proven_moves",
                                             "carry_moves", "row_label")):
        return []
    own = blob_at(repo, head, CRASH_BASELINE)
    try:
        installed = ratchet.baseline_rows(json.loads(baseline_path.read_text()))
        pushed = ratchet.baseline_rows(json.loads(own)) if own is not None else {}
    except (OSError, ValueError, AttributeError):
        return []
    scans = []
    for side, rev, paths in (("old", base, [old for _, old in pairs]), ("new", head, [new for new, _ in pairs])):
        add_blobs(repo, work / side, rev, paths)
        scan = ratchet.Scan()
        ratchet.scan_rust(str(work / side), scan, True)
        scans.append(scan)
    moves = ratchet.proven_moves(*scans)
    targets = {(s, l, k, t) for s, l, k, _, t in moves}
    risen = {row: n for row, n in pushed.items() if row in targets and n > installed.get(row, 0)}
    allowance, carried = ratchet.carry_moves(installed, risen, moves)
    if not carried:
        return []
    CRASH_ROWS_BEFORE_CARRY[str(scripts_dir.parent.parent)] = installed
    baseline_path.write_text(json.dumps(ratchet.baseline_data(allowance), indent=1, sort_keys=True) + "\n")
    return [f"{ratchet.row_label(source)} -> {ratchet.row_label(target)}: {hits} (moved with a renamed file)"
            for source, target, hits in carried]


def prepare_crash_ratchet(repo: Path, base: str, head: str, head_tree: Path, trusted_scripts: Path | None,
                          work: Path) -> tuple[bool, object, list[str], float]:
    """(main-based, the ratchet module, the crate files the push deletes, seconds taken): the git reads of crash_ratchet_findings,
    which touch no tree, so gate() runs them next to the scanners (the merge-base reads take about a second)."""
    started = time.monotonic()
    on_main = main_based(repo, head, head_tree)
    ratchet = load_crash_ratchet(repo, head_tree, trusted_scripts, on_main, work)
    deleted = [p for p in diff_names(repo, base, head, diff_filter="D", prefixes=(RUST_CRATES,)) if p.endswith(".rs")]
    return on_main, ratchet, deleted, time.monotonic() - started


def crash_ratchet_findings(repo: Path, base: str, head: str, base_tree: Path, head_tree: Path, crates: list[str],
                           prepared: tuple[bool, object, list[str], float]) -> list["Finding"]:
    """The Rust crash ratchet over what the push adds: per crate and class (and waived hits apart), CI's crash
    ratchet code counts the hits in the changed crate files at BASE and at HEAD, and a count that rises is refused,
    less the rows the head's baseline raises over the base's (a reviewed raise, the same rows CI reads) and the hits
    that moved in from another crate. The trees also get the files that declare each changed file's module (test code
    is told by a `#[cfg(test)] mod name;` line) and, on the base side, the crate files the push deletes (a file moved
    within its crate is no new hit). One finding per added hit line, at its place in HEAD. PREPARED is
    prepare_crash_ratchet's answer."""
    on_main, ratchet, deleted, _ = prepared
    owners = sorted({o for p in crates + deleted for o in rust_owner_files(p)})
    add_blobs(repo, base_tree, base, owners + deleted)
    add_blobs(repo, head_tree, head, owners)
    scans = []
    for tree in (base_tree, head_tree):
        scan = ratchet.Scan()
        ratchet.scan_rust(str(tree), scan, True)
        scans.append(scan)
    old, new = scans
    old_rows, new_rows = ratchet.scan_rows(old), ratchet.scan_rows(new)

    def baseline(tree: Path) -> dict:
        data = ratchet.load_baseline(str(tree / SCRIPTS / "crash-safety-baseline.json"))
        return ratchet.baseline_rows(data) if data else {}
    base_rows = baseline(base_tree)
    # The installed rows before carry_crash_moves: the proven moves below are added here, not taken twice.
    head_rows = CRASH_ROWS_BEFORE_CARRY.get(str(head_tree)) or baseline(head_tree)
    allowance = {row: n - base_rows.get(row, 0) for row, n in head_rows.items() if n > base_rows.get(row, 0)}
    for (section, lang, kind, _source, target), hits in ratchet.proven_moves(old, new).items():
        row = (section, lang, kind, target)
        allowance[row] = allowance.get(row, 0) + hits
    findings = []
    for row, count in sorted(new_rows.items()):
        section, lang, kind, crate = row
        if lang != "rust" or (on_main and section == ratchet.WAIVED):
            continue
        if count - old_rows.get(row, 0) - allowance.get(row, 0) <= 0:
            continue
        label = f"{kind}{'.waived' if section == ratchet.WAIVED else ''}"
        added = [key[4] for key, hits in new.lines.items()
                 if key[:4] == row and hits > old.lines.get(key, 0)]
        for text in sorted(added):
            places = [f"{p}:{i + 1}" for p in crates if p.split("/")[2] == crate and (head_tree / p).is_file()
                      for i, line in enumerate((head_tree / p).read_text(encoding="utf-8", errors="replace")
                                               .split("\n")) if line.strip() == text]
            where = places[0] if places else f"{RUST_CRATES}{crate}"
            # Keyed without line numbers or counts, so gate_own matches it across a merge's runs.
            findings.append(Finding(f"{where}: [crash-ratchet] rust {crate}: a new non-test {label} hit "
                                    f"({old_rows.get(row, 0)} -> {count} in the files this push changes): {text}",
                                    f"{where.split(':')[0]}: [crash-ratchet] rust {crate} {label}: {text}"))
    return findings


def blob_at(repo: Path, rev: str, path: str) -> bytes | None:
    """PATH's content in commit REV, or None when REV has no such file."""
    result = subprocess.run(["git", "-C", str(repo), "show", f"{rev}:{path}"], capture_output=True)
    return result.stdout if result.returncode == 0 else None


def tree_mode(repo: Path, rev: str, path: str) -> str | None:
    """The Git tree mode for PATH at REV, or None when the path is absent."""
    result = subprocess.run(["git", "-C", str(repo), "ls-tree", "-z", rev, "--", path], capture_output=True)
    if result.returncode != 0:
        return None
    for entry in result.stdout.split(b"\0"):
        if not entry:
            continue
        header, name = entry.split(b"\t", 1)
        if name.decode(errors="surrogateescape") == path:
            return header.split(b" ", 1)[0].decode("ascii")
    return None


def non_regular_inputs(repo: Path, rev: str, *paths: str) -> list[str]:
    """Required check inputs present at REV that are directories, symlinks or other non-regular tree entries."""
    return [path for path in paths if (mode := tree_mode(repo, rev, path)) is not None and not mode.startswith("100")]


def deleted_inputs(repo: Path, base: str, head: str, *paths: str) -> list[str]:
    """Each of PATHS (a file a check reads, a declaration it judges against, or the check itself) that BASE has and
    HEAD does not. "HEAD has no such file, so the check does not apply" holds only for a branch older than the file:
    BASE lacks it too. A push that deletes it is not older than the check, and skipping the check for it would let a
    push turn a check off by deleting what the check reads (review F1 on #40894: deleting
    .github/single-host-fallbacks.json passed undeclared runs-on variables). Every such exemption asks this first."""
    return [path for path in paths if blob_at(repo, head, path) is None and blob_at(repo, base, path) is not None]


def deleted_input_refusals(check: str, paths: list[str]) -> list[str]:
    """The refusal for a push that deletes PATHS, which CHECK reads (deleted_inputs). Never subtracted as old debt."""
    return [NoVerdict(f"prepush-gate: {check}: the push deletes {path}, which this check reads, so the check cannot "
                      f"judge the pushed head and the push is refused (only a branch whose base lacks it too is "
                      f"exempt); restore it, or land its removal with the check's own change") for path in paths]


def check_script(repo: Path, head: str, path: str, trusted_scripts: Path | None, base: str | None = None) -> bytes | None:
    """The check script at PATH to run for a push to HEAD: the installed reviewed copy on a hook run (TRUSTED_SCRIPTS),
    HEAD's own on a manual run; None when HEAD is older than the check (BASE, when given, lacks it too). A hook run
    never falls back to the pushed head's copy (the hook never runs code a push controls): an install that lacks a
    check HEAD has refuses the push. A push that deletes the check (BASE has it, HEAD not: deleted_inputs) still runs
    it: the installed copy on a hook run, BASE's on a manual one."""
    malformed = non_regular_inputs(repo, head, path)
    if malformed:
        raise SystemExit(f"prepush-gate: {path} must be a regular file at the pushed head; refusing the check.")
    at_head = blob_at(repo, head, path)
    deleted = at_head is None and base is not None and bool(deleted_inputs(repo, base, head, path))
    if trusted_scripts is None:
        return blob_at(repo, base, path) if at_head is None and deleted else at_head
    if at_head is None and not deleted:
        return None  # a commit older than this check
    installed = trusted_scripts / Path(path).name
    if not installed.is_file():
        raise CannotDecide(f"prepush-gate: {STALE_INSTALL} (it has no {Path(path).name}).")
    return installed.read_bytes()


def reserved_keys(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """What head adds to the Ghostty-default keys check (RESERVED_CHECK) over base."""
    def blob(rev: str, path: str) -> bytes | None:
        result = subprocess.run(["git", "-C", str(repo), "show", f"{rev}:{path}"], capture_output=True)
        return result.stdout if result.returncode == 0 else None

    # The hook runs the installed reviewed checker (as for the scanners); a manual run, the checkout's.
    script = check_script(repo, head, RESERVED_SCRIPT, trusted_scripts, base)
    if script is None:
        return []  # a commit older than this check
    # A head without the list or the surfaces reads as no findings below: only a branch older than them may.
    gone = deleted_inputs(repo, base, head, RESERVED_LIST, RESERVED_SURFACES)
    if gone:
        return deleted_input_refusals(RESERVED_CHECK, gone)
    with tempfile.TemporaryDirectory(prefix="cmux-reserved-") as tmp:
        work = absolute(Path(tmp))
        (work / "check.py").write_bytes(script)

        def findings(rev: str, base_list: bytes | None) -> tuple[list[str], str | None] | None:
            reserved, surfaces = blob(rev, RESERVED_LIST), blob(rev, RESERVED_SURFACES)
            if reserved is None or surfaces is None:
                return None
            (work / f"{rev}.reserved.json").write_bytes(reserved)
            (work / f"{rev}.surfaces.json").write_bytes(surfaces)
            cmd = ["python3", "-I", str(work / "check.py"), "--reserved", str(work / f"{rev}.reserved.json"),
                   "--surfaces", str(work / f"{rev}.surfaces.json")]
            if base_list is not None:
                (work / "base-list.json").write_bytes(base_list)
                cmd += ["--base-reserved", str(work / "base-list.json")]
            code, out = run(cmd, work)
            # Its verdicts exit 0 (none) or 1 (findings); anything else, a traceback or a timeout is no verdict, and so
            # is an exit 1 that prints no finding, and output that is not its findings (#41888 review: "could not read
            # checker input" on both revisions subtracted to [] and passed).
            lines = [line for line in out.splitlines() if line.strip()]
            return lines, no_verdict(code, out, (0, 1)) or unread_findings(code, lines, RESERVED_FINDING)

        head_lines, head_stopped = findings(head, blob(base, RESERVED_LIST)) or ([], None)
        base_lines, base_stopped = findings(base, None) or ([], None)
    if head_stopped:
        return [NoVerdict(f"{RESERVED_SCRIPT} {head_stopped} at the pushed head instead of judging it, so the push is "
                          f"refused: {' '.join(head_lines[-2:])[:300]}", outside_cause(head_stopped, base_stopped))]
    fresh = [line for line in head_lines if base_stopped or line not in base_lines]
    if fresh and RESERVED_OK.search(git(repo, "log", "--format=%B", f"{base}..{head}", check=False).decode(errors="replace")):
        log(f"prepush-gate: {RESERVED_CHECK}: allowed by a Ghostty-defaults-OK trailer:\n  " + "\n  ".join(fresh))
        return []
    return fresh


# check-ghostty-reserved-keys.py's findings: each names the file it is about, then what is wrong.
RESERVED_FINDING = re.compile(r"(?:ghostty-reserved-keys|action-surfaces)\.json: \S.*")
# check-ui-font.py's INPUTS, for a copy too old to answer --inputs: its findings name one of these paths.
UI_FONT_INPUTS = ("schemas/type-scale/type-scale.json", "schemas/type-scale/ui-font-pin.json",
                  "webviews/src/pages/shared/desktop.css", "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Resources/",
                  "webviews/src/", "Native/OptChat/")


def unread_findings(code: int, lines: list[str], finding: re.Pattern[str]) -> str | None:
    """Why LINES, a checker's verdict output for exit CODE (0 or 1), are not its findings, or None when they are:
    exit 1 prints at least one finding and nothing that is not one (FINDING, a whole line); exit 0 prints nothing.
    Only parsed findings subtract base from head: anything else is no verdict."""
    if code == 1 and not lines:
        return "exited 1 but printed no finding"
    unread = [line for line in lines if not finding.fullmatch(line.strip())]
    if unread:
        return f"exited {code} with output that is not a finding: {unread[0][:200]}"
    if code == 0 and lines:
        return f"exited 0 but printed findings: {lines[0][:200]}"
    return None


# check-ui-font.py's own summary, the last line of each run: `ui font: ok`, or `ui font: N finding(s). ...` after
# its findings. Only these are dropped before the findings are read; any other `ui font:` line is output the gate did
# not parse (#41945 review, F2: `ui font: could not read ...` with exit 0 was dropped and read as a clean run).
UI_FONT_SUMMARY = re.compile(r"ui font: (?:ok|\d+ finding\(s\)\.(?: .*)?)")
UI_FONT_COUNT = re.compile(r"ui font: (?:(?:ok)|(?P<count>\d+) finding\(s\)\.(?: .*)?)")


# One line of a checker's `--inputs` answer: a repository path, a file (`a/b.json`) or a folder (`a/b/`), in plain
# path characters with no `.` or `..` part, and with a `/` or a `.` in it. A diagnostic (`could not ...: ...`, a
# traceback, an absolute or `../` path, a bare word like `error`) is not one.
INPUT_PATH = re.compile(r"(?=[^/]*[/.])(?!/)(?:(?!\.\.?(?:/|$))[A-Za-z0-9._@+-]+(?:/|$))+")


def input_paths(paths: tuple[str, ...]) -> bool:
    """Whether every one of PATHS is a repository path (INPUT_PATH), so the answer can be a list of what a checker
    reads. Not whether each is in the head's tree: a checker may name an input the head lacks and report it missing
    itself (check-ui-font.py: `<pin>: missing`), and a push that adds it changes that path, so it still runs."""
    return bool(paths) and all(INPUT_PATH.fullmatch(path) for path in paths)


def ui_font_finding(inputs: tuple[str, ...]) -> re.Pattern[str]:
    """A check-ui-font.py finding: `<path>: <what>` or `<path>:<line>: <what>`, the path one of its INPUTS."""
    return re.compile(r"(?:%s)[^:\s]*(?::\d+)?: \S.*" % "|".join(re.escape(i) for i in inputs))


def ui_font_inputs(check: Path) -> tuple[str, ...] | None:
    """The files and folders CHECK (a check-ui-font.py) reads, from its own `--inputs`; None when it cannot say
    (a copy older than --inputs, or any failure), so the caller runs it."""
    check = absolute(check)
    try:
        code, out = run(["python3", "-I", str(check), "--inputs"], check.parent, timeout=60)
    except Exception:  # any failure to ask means "unknown": the check runs
        return None
    inputs = tuple(line for line in out.splitlines() if line.strip())
    return inputs if code == 0 and inputs else None


def ui_font(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """What head adds to the UI font check (UI_FONT_CHECK) over base: findings base does not have, and a
    pin change in base..head with no `Font-order:` trailer.

    A push that changes none of the files the check reads (its `--inputs`) and not the check itself cannot
    change what it finds, so neither pass runs. Each pass reads every webviews/src and Native/OptChat source
    (4268 files on feat-cmux-next, 2026-11-09): 9.6 s of an 18.8 s gate on a push of one Python file, plus one
    on-demand fetch (5-8 s) per source blob a blob:none clone lacks."""
    repo = absolute(repo)
    script = check_script(repo, head, UI_FONT_SCRIPT, trusted_scripts, base)
    if script is None:
        return []  # a commit older than this check
    with tempfile.TemporaryDirectory(prefix="cmux-ui-font-") as tmp:
        check = absolute(Path(tmp)) / "check.py"
        check.write_bytes(script)
        inputs = ui_font_inputs(check)
        # An exit-0 answer is only the check's inputs when every line is a repository path; a diagnostic there
        # would be the changed-path set, match no changed file, and skip the check (#41945 review, F1). Then it is
        # not known what the check reads, and it runs.
        if inputs is not None and not input_paths(inputs):
            log(f"prepush-gate: {UI_FONT_SCRIPT} --inputs printed something other than repository paths "
                f"({' | '.join(inputs)[:200]!r}); running the check")
            inputs = None
        if inputs is not None:
            names = diff_names(repo, base, head)
            if not any(path.startswith((*inputs, UI_FONT_SCRIPT)) for path in names):
                return []

        shape = ui_font_finding(inputs or UI_FONT_INPUTS)

        def findings(*args: str) -> tuple[list[str], str | None]:
            code, out = run(["python3", "-I", str(check), "--repo", str(repo), *args], absolute(Path(tmp)), timeout=600)
            summaries = [line.strip() for line in out.splitlines() if UI_FONT_SUMMARY.fullmatch(line.strip())]
            lines = [line for line in out.splitlines()
                     if line.strip() and not UI_FONT_SUMMARY.fullmatch(line.strip())]
            count = UI_FONT_COUNT.fullmatch(summaries[-1]).group("count") if summaries else None
            count = 0 if summaries and count is None and summaries[-1] == "ui font: ok" else (
                parse_tool_int(count, "ui font summary count") if count is not None else None)
            if code in (0, 1) and (len(summaries) != 1 or count is None or (code == 0 and count != 0)
                                   or (code == 1 and count == 0)):
                reason = f"summary disagrees with exit {code}: {summaries[-1] if summaries else 'missing'}"
                return lines, reason
            # Its verdicts exit 0 or 1; anything else, a traceback or a timeout is no verdict, and so is an exit 1 that
            # prints no finding (only its `ui font:` summary), and output that is not its findings (#41888 review).
            # Its INPUTS guard stop is not a finding either; it refuses on its own below.
            reason = no_verdict(code, out, (0, 1))
            if reason is None and not any(UI_FONT_GUARD in line for line in lines):
                reason = unread_findings(code, lines, shape)
            return lines, reason

        head_lines, head_stopped = findings("--rev", head, "--base", base)
        # A guard stop (a read outside the check's INPUTS) prints the same line on both passes, so the diff below
        # would hide it and pass a push the check never judged (review of #39838): it refuses on its own.
        stopped = [line for line in head_lines if UI_FONT_GUARD in line]
        if stopped:
            return stopped
        # A crash or a timeout is the same class: both passes can print it alike, so it refuses on its own too.
        base_lines, base_stopped = findings("--rev", base)
        if head_stopped:
            return [NoVerdict(f"{UI_FONT_SCRIPT} {head_stopped} at the pushed head instead of judging it, so the push "
                              f"is refused: {' '.join(head_lines[-2:])[:300]}", outside_cause(head_stopped, base_stopped))]
        # A base pass with no verdict never subtracts: every head finding counts.
        return [line for line in head_lines if base_stopped or line not in set(base_lines)]


def _journey_jobs(text: str) -> str:
    """The `jobs:` section of a journey workflow as GitHub runs it, for comparing feat-cmux-next's copy with main's:
    comment lines and blank lines dropped, and an `environment:` block with `deployment: false` read as main's string
    form (main's actionlint knows only `environment: NAME`; cmux#43866). `runs-on:` lines are dropped too: main's guards
    pin a job holding production secrets to a literal label (tests/test_ci_runner_set.py PINNED), while
    feat-cmux-next's runs it from the runner pool, so the runner is each branch's own."""
    lines = text.splitlines()
    start = next((i for i, line in enumerate(lines) if line.rstrip() == "jobs:"), None)
    if start is None:
        return ""
    kept = [line.rstrip() for line in lines[start:]
            if line.strip() and not line.lstrip().startswith(("#", "runs-on:"))]
    out: list[str] = []
    i = 0
    while i < len(kept):
        block = MAIN_TWIN_ENV_BLOCK.match("\n".join(kept[i:i + 3]))
        if block:
            out.append(f"{block.group(1)}environment: {block.group(2)}")
            i += 3
            continue
        out.append(kept[i])
        i += 1
    return "\n".join(out)


def _twin_shape(text: str) -> tuple[str, tuple[str, ...]]:
    """What a schedule runs from a workflow file: its jobs as _journey_jobs reads them, and its crons."""
    crons = tuple(sorted(m.group(1).strip() for m in MAIN_TWIN_CRON.finditer(text))) if MAIN_TWIN_SCHEDULE.search(
        text) else ()
    return _journey_jobs(text), crons


def _twin_identity(text: str) -> tuple[frozenset[str], frozenset[str]]:
    """A workflow's job ids and trigger names. Two copies of one path that differ here are two workflows, not one
    that drifted: main's nightly.yml is classic's build (18 jobs) and feat-cmux-next's is NEXT's (52), so a change to
    one has no counterpart in the other to open as a twin."""
    def section(key: str) -> tuple[str, str]:
        found = re.search(rf"^['\"]?{key}['\"]?:[ \t]*(.*)$", text, re.MULTILINE)
        if not found:
            return "", ""
        rest = text[found.end():]
        end = re.search(r"^\S", rest, re.MULTILINE)
        return found.group(1).split("#")[0].strip(), rest[:end.start() if end else len(rest)]

    inline, body = section("on")
    triggers = re.findall(r"[a-z_]+", inline) if inline else re.findall(r"^  ([a-z_]+):", body, re.MULTILINE)
    _, jobs = section("jobs")
    return frozenset(re.findall(r"^  ([A-Za-z0-9_-]+):", jobs, re.MULTILINE)), frozenset(triggers)


def _cut_from_main(repo: Path, head: str, main_ref: str) -> bool:
    """True when HEAD is a branch off main, by git objects alone: feat-cmux-next has the CmuxNext app entry and HEAD
    does not, or the commit where HEAD left main is not on feat-cmux-next (main_based's test, without a head tree)."""
    feat = DEFAULT_BASE_REFS[0]

    def ok(*args: str) -> bool:
        return subprocess.run(["git", "-C", str(repo), *args], capture_output=True).returncode == 0

    if not ok("rev-parse", "--verify", "--quiet", feat):
        return False
    if ok("cat-file", "-e", f"{feat}:{APP_ENTRY}") and not ok("cat-file", "-e", f"{head}:{APP_ENTRY}"):
        return True
    fork = git(repo, "merge-base", head, main_ref, check=False).decode().strip()
    return bool(fork) and subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", fork, feat],
                                         capture_output=True).returncode == 1


def main_twin_drift(repo: Path, base: str, head: str, main_ref: str = MAIN_TWIN_REF) -> list[str]:
    """What head adds to MAIN_TWIN_CHECK: a scheduled workflow that main lacks, or whose jobs or crons main's lacks.

    A schedule registers from main, so main's definition is what runs; only scripts come from feat-cmux-next.
    cmux#43781 changed feat-cmux-next's copy of the production journey (--preclaim-login) and production never ran it
    until cmux#43866 brought main's copy along; thirteen scheduled files never fired at all (boneheaded-designs
    section 10). For each workflow the push changes that has a `schedule:` (here or on main; MAIN_TWIN_FILE always):
    a file main has no copy of is refused unless NO_MAIN_TWIN lists it; a file whose jobs or crons differ from main's
    is refused, unless the push left them as base had them (a warning: the drift is base's) or a pushed commit that changes the file names the main
    twin PR in a `Main-Twin:` trailer. A file whose main copy was already another workflow before the push (other
    job ids or triggers, _twin_identity) is held by its crons only, like a main dispatcher: no twin of a job change
    can exist there. A scheduled file main lacks that base already had with the same crons is base's drift too: a
    warning on a hook run (HOOK_RUN; any other run refuses it, as before). A push when main cannot be read passes (local only: not a CI gate)."""
    names = [n for n in diff_names(repo, base, head, prefixes=(MAIN_TWIN_DIR,), check=False)
             if n.endswith((".yml", ".yaml")) and "/" not in n[len(MAIN_TWIN_DIR):]]
    if not names:
        return []
    main_readable = subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", main_ref],
                                   capture_output=True).returncode == 0
    if not main_readable:
        return []
    if _cut_from_main(repo, head, main_ref):
        # The main twin PR itself (cmux#48672's scheduled shim, 2026-11-21): the file this push adds or changes is
        # main's copy, the one that fires, so it names no twin.
        return []

    def read(rev: str, name: str) -> str | None:
        done = subprocess.run(["git", "-C", str(repo), "show", f"{rev}:{name}"], capture_output=True)
        return done.stdout.decode(errors="replace") if done.returncode == 0 else None

    problems = []
    for name in names:
        ours, before, main = read(head, name), read(base, name), read(main_ref, name)
        if ours is None:
            continue  # deleted here: nothing of this branch's is left to fire
        scheduled = bool(MAIN_TWIN_SCHEDULE.search(ours) or (main and MAIN_TWIN_SCHEDULE.search(main)))
        if name != MAIN_TWIN_FILE and not scheduled:
            continue
        messages = git(repo, "log", "--format=%B%x1e", f"{base}..{head}", "--", name,
                       check=False).decode(errors="replace")
        if MAIN_TWIN_TRAILER.search(messages):
            continue
        if main is None:
            if name == MAIN_TWIN_FILE or Path(name).name in NO_MAIN_TWIN or not MAIN_TWIN_SCHEDULE.search(ours):
                continue
            if (HOOK_RUN and before is not None and MAIN_TWIN_SCHEDULE.search(before)
                    and _twin_shape(before)[1] == _twin_shape(ours)[1]):
                # Base already had this schedule and main no copy: the drift is not the push's (it leaves the crons
                # as base had them), so it warns, never refuses (Leo 2026-11-22: refuse only the pusher's own diff).
                log(f"prepush-gate: WARNING: {name}: has a schedule, but {main_ref} has no copy of it, so the schedule "
                    f"never fires. This was so before this push, which does not change its crons, so the push goes "
                    f"through. {MAIN_TWIN_HINT}")
                continue
            problems.append(f"{name}: has a schedule, but {main_ref} has no copy of it, so the schedule never fires. "
                            f"Add the same file to main, or drop the schedule, or list it in NO_MAIN_TWIN with why. "
                            f"{MAIN_TWIN_HINT}")
            continue
        shape = _twin_shape(ours)
        other = before is not None and _twin_identity(before) != _twin_identity(main)
        if other or re.search(rf"gh workflow run {re.escape(Path(name).name)}\b[^\n]*--ref feat-cmux-next", main):
            # main's copy is a dispatcher (cmux-next-ios-kit.yml's shape): its cron starts this file on
            # feat-cmux-next, so this copy's jobs are what run; only the crons must agree. The same when main's copy
            # is another workflow (other): no twin of a job change can exist in it, but a cron edit still never fires.
            crons = shape[1]
            if not crons or crons == _twin_shape(main)[1] or (before is not None and crons == _twin_shape(before)[1]):
                continue
            problems.append(f"{name}: its crons {list(crons)} differ from {main_ref}'s "
                            f"{'copy (another workflow under this path)' if other else 'dispatcher'} "
                            f"{list(_twin_shape(main)[1])}, which is what fires. {MAIN_TWIN_HINT}")
            continue
        if shape == _twin_shape(main):
            continue
        if before is not None and shape == _twin_shape(before):
            # The jobs and crons differ from main's as they did before the push: base's drift, not the push's.
            log(f"prepush-gate: WARNING: {name}: its jobs or crons differ from {main_ref}'s, as they did before this "
                f"push (which leaves them as they were), so the push goes through. {MAIN_TWIN_HINT}")
            continue
        problems.append(f"{name}: its jobs or crons now differ from {main_ref}'s, and the schedule runs main's copy, so "
                        f"this change never runs on its schedule. {MAIN_TWIN_HINT}")
    return problems


# A job with no timeout-minutes runs for GitHub's 6 h default when it hangs; a job-level always() with no !cancelled()
# still queues on a cancelled run and holds its group on a label with no free runner (boneheaded-designs section 11).
# Local only, like the twin check (the 2026-10-23 no-new-CI rule, since lifted); tests/test_ci_workflow_job_bounds.py is the
# manual check.
JOB_BOUNDS_CHECK = "Workflow jobs are bounded (a timeout-minutes; no always() on a cancelled run)"
JOB_BOUNDS_ALLOW = ".github/workflow-job-bounds.json"


def job_bounds_drift(repo: Path, base: str, head: str) -> list[str]:
    """What head adds to JOB_BOUNDS_CHECK: a job in a changed workflow that has no timeout-minutes, or a job-level
    always() with no !cancelled() that .github/workflow-job-bounds.json (at head) does not list. A finding base already
    had is not the push's. The reader is the trusted hook copy beside this gate (install-git-hooks.sh), else
    scripts/ci's; a push passes when neither is there."""
    names = [n for n in diff_names(repo, base, head, prefixes=(MAIN_TWIN_DIR,), check=False)
             if n.endswith((".yml", ".yaml")) and "/" not in n[len(MAIN_TWIN_DIR):]]
    if not names:
        return []
    here = Path(__file__).resolve()
    module_path = next((p for p in (here.with_name("workflow_job_bounds.py"),
                                    here.parent.parent / "ci" / "workflow_job_bounds.py") if p.is_file()), None)
    if module_path is None:
        return []
    spec = importlib.util.spec_from_file_location("cmux_workflow_job_bounds", module_path)
    bounds = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(bounds)

    def read(rev: str, name: str) -> str | None:
        done = subprocess.run(["git", "-C", str(repo), "show", f"{rev}:{name}"], capture_output=True)
        return done.stdout.decode(errors="replace") if done.returncode == 0 else None

    try:
        allow = json.loads(read(head, JOB_BOUNDS_ALLOW) or "{}").get("always_on_cancel") or {}
    except ValueError:
        allow = {}
    problems = []
    for name in names:
        ours = read(head, name)
        if ours is None:
            continue
        short = Path(name).name
        missing, unguarded = bounds.text_bounds(short, ours)
        before = read(base, name)
        old_missing, old_unguarded = bounds.text_bounds(short, before) if before is not None else ([], {})
        for where in missing:
            if where not in old_missing:
                problems.append(f"{where}: no timeout-minutes; size it to the job's p99 plus headroom")
        for where, cond in unguarded.items():
            if where not in old_unguarded and where not in allow:
                problems.append(f"{where}: if: {cond} still queues on a cancelled run; use !cancelled(), or list it in "
                                f"{JOB_BOUNDS_ALLOW} with why it must run on a cancel")
    return problems


# A local reusable call whose callee (any of its jobs, even one its `if` skips) asks for a scope the calling job does
# not grant fails the caller at startup: no job runs. 2026-11-25: #55503 gave base-coalesce's coalesce job actions:
# read, and every feat-cmux-next run of cmux-next.yml and cmux-tui-artifacts.yml ended startup_failure. The detector
# (scripts/ci/check_reusable_workflow_permissions.py) ran only in ci.yml's guard group, which a feat-cmux-next pull
# request without full-ci never starts. Local only, like the job-bounds check; git objects only, about a second, only when a workflow changes.
REUSABLE_PERMS_CHECK = "Reusable-workflow calls stay within the caller's permissions (else startup_failure)"


def reusable_perms_drift(repo: Path, base: str, head: str) -> list[str]:
    """What head adds to REUSABLE_PERMS_CHECK: a local `uses: ./.github/workflows/...` call that GitHub would reject at
    startup, when base..head changes a workflow file. A failure base already had is not the push's. The reader is the
    trusted hook copy beside this gate (install-git-hooks.sh), else scripts/ci's; a push passes when neither is there."""
    names = [n for n in diff_names(repo, base, head, prefixes=(MAIN_TWIN_DIR,), check=False)
             if n.endswith((".yml", ".yaml")) and "/" not in n[len(MAIN_TWIN_DIR):]]
    if not names:
        return []
    here = Path(__file__).resolve()
    module_path = next((p for p in (here.with_name("check_reusable_workflow_permissions.py"),
                                    here.parent.parent / "ci" / "check_reusable_workflow_permissions.py")
                        if p.is_file()), None)
    if module_path is None:
        return []
    spec = importlib.util.spec_from_file_location("cmux_reusable_workflow_permissions", module_path)
    perms = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = perms  # its @dataclass reads its own module from sys.modules
    spec.loader.exec_module(perms)

    def failures(rev: str) -> list[str] | None:
        with tempfile.TemporaryDirectory(prefix="cmux-reusable-perms-") as tmp:
            # One archive of the directory (about 0.1 s), not a `git show` per file (about 1.5 s for ~100 workflows).
            archive = subprocess.run(["git", "-C", str(repo), "archive", "--format=tar", rev, MAIN_TWIN_DIR],
                                     capture_output=True)
            if archive.returncode != 0:
                return None
            # Materialize only committed regular workflow files. Python 3.9 lacks tarfile's
            # extraction filter; unrestricted extraction would let a workflow symlink read host files.
            workflows = Path(tmp) / MAIN_TWIN_DIR
            workflows.mkdir(parents=True)
            prefix = MAIN_TWIN_DIR.rstrip("/") + "/"
            invalid = []
            with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as tar:
                for member in tar:
                    if not member.name.startswith(prefix):
                        continue
                    name = member.name[len(prefix):]
                    if "/" in name or Path(name).suffix not in {".yml", ".yaml"} or member.isdir():
                        continue
                    if not member.isfile():
                        invalid.append(f"{member.name}: workflow is not a regular file")
                        continue
                    with tar.extractfile(member) as stream:
                        (workflows / name).write_bytes(stream.read())
            try:
                return invalid + perms.check_workflows_dir(workflows, "write")[1]
            except Exception:  # a workflow its YAML-subset reader cannot parse: the workflow parse check names it
                return invalid or None

    ours = failures(head)
    if not ours:
        return []
    theirs = set(failures(base) or [])
    return [f for f in ours if f not in theirs]


def port_drift(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """What head adds to the port-drift ratchet (PORT_DRIFT_CHECK) over base: an exported cmux-tui C function with
    no Swift caller that the baseline does not list, or a baseline line whose function gained a caller.

    It runs only when base..head changes a header, the baseline, the checker, or a Swift line under Packages that
    names an exported-looking function (cmux_*, acpmux_*): a caller is gained or lost only on such a line, so a
    Swift change that names none cannot move the verdict, and most pushes skip both passes (each reads every
    Packages Swift file at its commit, about 3 s). The head pass runs first; the base pass only when it found
    something, and subtracts what the base already had.

    A push that only moves the app's FFI pin (app-ffi-pin.json) is not judged, though a re-pin can turn an export
    the old pin lacked into drift: that export was step A's, its caller is step B's, and the re-pin (the bot's, or
    one by hand) cannot add it. The full check names it from the re-pin on. A push that moves the pin and also
    changes one of the paths above is judged as any other."""
    names = diff_names(repo, base, head)
    if not any(PORT_DRIFT_HEADER.match(n) or n in (PORT_DRIFT_SCRIPT, SCRIPTS + "/ffi-caller-baseline.txt")
               for n in names):
        swift = [n for n in names if n.startswith("Packages/") and n.endswith(".swift")]
        if not swift:
            return []
        diff = git(repo, "diff", "--no-renames", "--no-ext-diff", "-U0", base, head, "--", *swift,
                   check=False).decode("utf-8", "replace")
        # A comment opened or closed on a changed line can hide or reveal an unchanged caller below it.
        if not any(PORT_DRIFT_NAME.search(line) or "/*" in line or "*/" in line for line in diff.splitlines()
                   if line[:1] in "+-" and not line.startswith(("+++", "---"))):
            return []
    script = check_script(repo, head, PORT_DRIFT_SCRIPT, trusted_scripts)
    if script is None:
        return []  # a commit older than this check
    with tempfile.TemporaryDirectory(prefix="cmux-port-drift-") as tmp:
        check = Path(tmp) / "check.py"
        check.write_bytes(script)

        def findings(rev: str) -> tuple[list[str], str | None]:
            code, out = run(["python3", "-I", str(check), "--repo", str(repo), "--rev", rev], Path(tmp), timeout=300)
            lines = [line for line in out.splitlines() if line.startswith("ffi-caller-ratchet: ")
                     and not line.startswith("ffi-caller-ratchet: ok:")]
            # Its verdicts exit 0 or 1; anything else, a traceback or a timeout is no verdict, and so is an exit 1
            # that prints no finding.
            return lines, no_verdict(code, out, (0, 1)) or ("exited 1 but printed no finding" if code == 1 and not lines
                                                            else None)

        head_lines, head_stopped = findings(head)
        if head_stopped:
            return [NoVerdict(f"{PORT_DRIFT_SCRIPT} {head_stopped} at the pushed head instead of judging it, so the "
                              f"push is refused: {out_tail(head_lines)}",
                              outside_cause(head_stopped, findings(base)[1]))]
        if not head_lines:
            return []
        base_lines, base_stopped = findings(base)
        fresh = [line for line in head_lines if base_stopped or line not in set(base_lines)]
        # Drift already on the integration branch is not the push's: a branch that merged it in would otherwise be
        # refused for a finding it cannot fix (the baseline never takes a line back), e.g. two PRs that each passed,
        # one dropping a baseline entry and one removing that function's last caller. That is a base red for its
        # owner, not a refusal of every later push.
        tip = rev_or_none(repo, PORT_DRIFT_TIP)
        if fresh and tip and tip not in (base, head):
            tip_lines, tip_stopped = findings(tip)
            if not tip_stopped:
                fresh = [line for line in fresh if line not in set(tip_lines)]
        return fresh


def rev_or_none(repo: Path, ref: str) -> str | None:
    result = subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", ref + "^{commit}"],
                            capture_output=True, text=True)
    return result.stdout.strip() or None


def out_tail(lines: list[str]) -> str:
    return " ".join(lines[-2:])[:300]


def cargo_lock_drift(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """Every tracked Cargo.lock that no longer matches its workspace's manifests at head, when the push changes any
    Cargo.toml or Cargo.lock anywhere in the repository (scripts/cmux-next/cargo-locks.py check).

    2026-11-02: #31462 moved fs4 between two crates' Cargo.toml and put it under the wrong crate in Cargo.lock.
    Every --locked cargo step on feat-cmux-next then stopped ("cannot update the lock file"), the NEXT nightly
    included, until #31717. 2026-11-10: eb4f3eb1d94 changed cmux-tui/Cargo.toml and cmux-tui/Cargo.lock only, and
    the cmux-app-ffi and cmux-layout-reducer-ffi workspaces (their own locks, cmux-tui's crates by path) went stale;
    this check then read only the lock of the workspace a changed file sat in, so it passed. Now any Cargo change
    checks every lock: a manifest reaches other workspaces through path dependencies. It reads the pushing
    checkout itself (no tree is exported), so it runs only when head is the checked-out HEAD and no Cargo file has
    uncommitted edits; it refuses only on cargo's own lock error and lets the push through on any other (no cargo,
    an uncached index, a timeout).
    """
    names = diff_names(repo, base, head)
    if not any(CARGO_FILE.search(p) for p in names) or shutil.which("cargo") is None:
        return []
    if not has_work_tree(repo):
        # cargo resolves the checkout itself; a clone with no work tree (a bare mirror) has none to resolve.
        log("prepush-gate: Cargo.lock check skipped: this clone has no work tree (CI's --locked cargo steps check it)")
        return []
    try:
        checked_out = git(repo, "rev-parse", "HEAD").decode().strip() == git(repo, "rev-parse", head).decode().strip()
    except subprocess.CalledProcessError:
        return []
    # Pathspecs here use git's default matching, where `*` also matches `/`.
    dirty = subprocess.run(["git", "-C", str(repo), "diff", "--quiet", "HEAD", "--", "*Cargo.toml", "*Cargo.lock"],
                           capture_output=True).returncode != 0
    if not checked_out or dirty:
        log("prepush-gate: Cargo.lock check skipped: the pushed head is not this checkout's clean HEAD")
        return []
    script = check_script(repo, head, CARGO_LOCKS_SCRIPT, trusted_scripts, base)
    if script is None:
        return []  # a commit older than the shared check
    with tempfile.TemporaryDirectory(prefix="cmux-cargo-locks-") as tmp:
        check = absolute(Path(tmp)) / "cargo-locks.py"
        check.write_bytes(script)
        # 30 workspaces resolve offline in parallel (about 4 s on a warm index); any the cached index cannot answer
        # then resolve with the network one at a time, each with its own 120 s limit, all inside --deadline.
        command = ["python3", "-I", str(check), "check", "--repo", str(repo.resolve())]
        if b"--deadline" in script:  # an older head's copy has no --deadline (and its own default budget)
            command += ["--deadline", str(CARGO_LOCKS_DEADLINE)]
        code, out = run(command, absolute(Path(tmp)), timeout=CARGO_LOCKS_TIMEOUT)
    if code == 124:
        log(f"prepush-gate: Cargo.lock check skipped: {out}")
        return []
    # A traceback is the checker crashing, not cargo answering: no verdict on any lock, so it refuses (its own
    # handled failures, no cargo or an uncached index, print no traceback and still let the push through).
    if NO_VERDICT.search(out) and code != 0:
        return [NoVerdict(f"{CARGO_LOCKS_SCRIPT} crashed instead of judging the locks, so the push is refused: "
                          f"{' '.join(out.strip().splitlines()[-2:])[:300]}")]
    stale = [line.removeprefix("stale: ") for line in out.splitlines() if line.startswith("stale: ")]
    # Its exit 1 means "a lock is stale" and comes with the `stale:` lines; an exit 1 the gate cannot read one from is
    # no verdict, never a pass (#41827 review: unrecognized checker output).
    if code == 1 and not stale:
        return [NoVerdict(f"{CARGO_LOCKS_SCRIPT} exited 1 but named no stale lock, so the push is refused: "
                          f"{' '.join(out.strip().splitlines()[-2:])[:300] or 'no output'}")]
    return stale


def new_crate_versions(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """`<lock>: <crate> <version>` of each downloaded crate version a Cargo.lock changed in base..head has and no
    Cargo.lock at base has (NEW_VERSIONS_CHECK), unless a commit in base..head has a `Cargo-Lock-New-Versions: <why>`
    line. It reads git objects only (no cargo, no network), and runs only when the range changes a Cargo.lock."""
    names = diff_names(repo, base, head)
    if not any(p == "Cargo.lock" or p.endswith("/Cargo.lock") for p in names):
        return []
    script = check_script(repo, head, NEW_VERSIONS_SCRIPT, trusted_scripts, base)
    if script is None:
        return []  # a commit older than this check
    with tempfile.TemporaryDirectory(prefix="cmux-new-versions-") as tmp:
        check = absolute(Path(tmp)) / "cargo-lock-new-versions.py"
        check.write_bytes(script)
        code, out = run(["python3", "-I", str(check), "--repo", str(repo.resolve()), "--base", base, "--head", head],
                        absolute(Path(tmp)), timeout=120)
    found = [line.removeprefix("new: ") for line in out.splitlines() if line.startswith("new: ")]
    stopped = no_verdict(code, out, (0, 1)) or ("exited 1 but named no crate version" if code == 1 and not found
                                                else None)
    if stopped:
        return [NoVerdict(f"{NEW_VERSIONS_SCRIPT} {stopped} instead of judging the locks, so the push is refused: "
                          f"{out_tail(out.splitlines())}", outside_cause(stopped))]
    return found


def settings_export_keys(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """`<export>: ...` per settings export the range leaves without a key the base's export had and the head's sources
    declare, or with a key no head source declares (SETTINGS_KEYS_CHECK). Git objects only, and only when the range
    changes a settings source or export. Compared with HEAD's merge base with feat-cmux-next, like xcstrings_rewrites:
    a base merge that takes the base's export (CI's generated-drift check demands that copy) brings back keys the
    branch's previous push removed, and those are the base's, not this push's (cmux#55721)."""
    names = diff_names(repo, base, head)
    if not any(p.startswith(SETTINGS_KEYS_PATHS) for p in names):
        return []
    # When BASE already descends from the merge base (no base merge in the range), BASE is closer.
    fork = git(repo, "merge-base", head, DEFAULT_BASE_REFS[0], check=False).decode().strip()
    if not fork or subprocess.run(["git", "-C", str(absolute(repo)), "merge-base", "--is-ancestor", fork, base],
                                  capture_output=True).returncode == 0:
        fork = base
    script = check_script(repo, head, SETTINGS_KEYS_SCRIPT, trusted_scripts, base)
    if script is None:
        return []  # a commit older than this check
    with tempfile.TemporaryDirectory(prefix="cmux-settings-keys-") as tmp:
        check = absolute(Path(tmp)) / "settings-export-key-drift.py"
        check.write_bytes(script)
        code, out = run(["python3", "-I", str(check), "--repo", str(repo.resolve()), "--base", fork, "--head", head],
                        absolute(Path(tmp)), timeout=120)
    found = [line.removeprefix("drift: ") for line in out.splitlines() if line.startswith("drift: ")]
    stopped = no_verdict(code, out, (0, 1)) or ("exited 1 but named no export" if code == 1 and not found else None)
    if stopped:
        return [NoVerdict(f"{SETTINGS_KEYS_SCRIPT} {stopped} instead of judging the exports, so the push is refused: "
                          f"{out_tail(out.splitlines())}", outside_cause(stopped))]
    return found


def xcstrings_rewrites(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """`<catalog>: ...` per string catalog the push re-serializes (moved keys, entries rewritten with no value change,
    changed separators) instead of adding, removing or editing entries (XCSTRINGS_CHECK). Compared with HEAD's merge base
    with feat-cmux-next, the diff a pull request shows. Git objects only, and only when the push changes a catalog."""
    if not any(p.endswith(".xcstrings") for p in diff_names(repo, base, head)):
        return []
    # The push's merge base with feat-cmux-next, so a base merge's own changes never count. When BASE already
    # descends from it (no base merge in the range; CI's BASE..MERGE with a stale or missing ref), BASE is closer.
    fork = git(repo, "merge-base", head, DEFAULT_BASE_REFS[0], check=False).decode().strip()
    if not fork or subprocess.run(["git", "-C", str(absolute(repo)), "merge-base", "--is-ancestor", fork, base],
                                  capture_output=True).returncode == 0:
        fork = base
    script = check_script(repo, head, XCSTRINGS_SCRIPT, trusted_scripts, base)
    if script is None:
        return []  # a commit older than this check
    with tempfile.TemporaryDirectory(prefix="cmux-xcstrings-") as tmp:
        check = absolute(Path(tmp)) / "check-xcstrings-diff.py"
        check.write_bytes(script)
        code, out = run(["python3", "-I", str(check), "range", fork, head], repo, timeout=120)
    lines = out.splitlines()
    found = [line.strip() for line in lines if line.startswith("  ") and ".xcstrings: " in line]
    stopped = no_verdict(code, out, (0, 1)) or ("exited 1 but named no catalog" if code == 1 and not found else None)
    if stopped:
        return [NoVerdict(f"{XCSTRINGS_SCRIPT} {stopped} instead of judging the catalogs, so the push is refused: "
                          f"{out_tail(lines)}", outside_cause(stopped))]
    return found if code == 1 else []


def new_generated_files(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """`<file>: a new committed generated file (...)` per file the range adds that a generator writes, or that is
    named or headed as generated, and that no "committed" generator covers (GENERATED_CHECK). Git objects only, and
    only when the range adds a file; the rules are the base's.

    2026-11-22: #49757 committed SettingsSchema+Appearance5.generated.swift after #50929 moved the settings sources
    into a SwiftPM build plugin (settings-sources, status "build"), and the package stopped compiling. CI's full
    guard (cmux-next-guards.yml) judges a feat-cmux-next pull request only with full-ci and a push once per
    30-minute window, so the merge landed unjudged."""
    added = diff_names(repo, base, head, diff_filter="A")
    if not added:
        return []
    script = check_script(repo, head, GENERATED_SCRIPT, trusted_scripts, base)
    helper = check_script(repo, head, GENERATED_HELPER, trusted_scripts, base)
    if script is None or helper is None:
        return []  # a commit older than this check
    with tempfile.TemporaryDirectory(prefix="cmux-generated-") as tmp:
        work = absolute(Path(tmp))
        check = work / "generated_files_guard.py"
        check.write_bytes(script)
        (work / "ci_process_tree.py").write_bytes(helper)
        code, out = run(["python3", "-I", str(check), "added", "--repo", str(repo.resolve()), "--base", base,
                         "--head", head], work, timeout=120)
    found = [line.removeprefix("error: ") for line in out.splitlines() if line.startswith("error: ")]
    stopped = no_verdict(code, out, (0, 1)) or ("exited 1 but named no file" if code == 1 and not found else None)
    if stopped:
        return [NoVerdict(f"{GENERATED_SCRIPT} {stopped} instead of judging the added files, so the push is refused: "
                          f"{out_tail(out.splitlines())}", outside_cause(stopped))]
    return found


GENERATED_FRESH_CHECK = "Committed generated files match their generators (gen-*.py --check, regenerated here)"
GENERATED_CONFIG = "scripts/ci/generated-files.json"


def generated_glob(pattern: str) -> re.Pattern[str]:
    """generated_files_guard.py's glob: `**/` spans any directories (or none), `**` anything, `*` and `?` one level."""
    out, i = [], 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out.append(r"(?:.*/)?")
            i += 3
        elif pattern.startswith("**", i):
            out.append(r".*")
            i += 2
        elif pattern[i] in "*?":
            out.append(r"[^/]*" if pattern[i] == "*" else r"[^/]")
            i += 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    return re.compile("".join(out) + r"\Z")


def fresh_generators(repo: Path, base: str, head: str, changed: list[str]) -> list[dict]:
    """The base's "committed" generators with a Python `--check` whose generator, inputs or outputs the push changes.
    The rules are the base's (a push cannot widen what is judged), read from git objects."""
    raw = blob_at(repo, base, GENERATED_CONFIG)
    if raw is None:
        return []
    try:
        generators = json.loads(raw).get("generators", [])
    except (ValueError, AttributeError):
        return []
    picked = []
    for entry in generators:
        if not isinstance(entry, dict) or entry.get("status") != "committed" or entry.get("check") != ["--check"]:
            continue
        script = entry.get("generator", "")
        if not (script.startswith(SCRIPTS + "/") and script.endswith(".py")):
            continue  # a .py beside the checks only: the installed copy has it, and it needs no build or tool
        patterns = [generated_glob(g) for g in [script, *entry.get("inputs", []), *entry.get("outputs", [])]]
        if any(pattern.match(path) for path in changed for pattern in patterns):
            picked.append(entry)
    return picked


def generated_freshness(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """`<output>: stale ...` per committed generated file the pushed head does not match its generator on, for each
    "committed" generator (generated-files.json) with a `--check` whose generator, inputs or outputs the push
    changes. These generators read and write far more than the json lists (motion-scale walks the webviews trees),
    so the check runs in the checkout itself, and only when the checkout is the pushed head: HEAD is HEAD and no
    tracked file differs from it. The script it runs is the checkout's, and on a hook run only when its bytes are the
    installed reviewed copy's (the hook never runs code a push controls); a push that changes a generator leaves it
    to CI's generated drift job.

    Mistakes this mechanical are fixed, not only refused (Leo, 2026-11-23: "Mistakes should also be auto fixed and
    ran properly a lot of these are pretty mechanical"): a stale generator is run for real in the checkout, and the
    refusal names the files it rewrote, to commit and push again."""
    changed = diff_names(repo, base, head)
    picked = fresh_generators(repo, base, head, changed)
    if not picked:
        return []
    head_now = git(repo, "rev-parse", "--verify", "--quiet", "HEAD", check=False).decode().strip()
    dirty = git(repo, "status", "--porcelain", "-z", "--untracked-files=no", check=False).strip(b"\0")
    names = ", ".join(entry.get("id", "?") for entry in picked)
    if head_now != head or dirty:
        why = "the checkout is not at the pushed head" if head_now != head else "the checkout has uncommitted edits"
        log(f"prepush-gate: generated freshness ({names}) not checked: {why}; CI's generated drift job judges it.")
        return []
    found: list[str] = []
    for entry in picked:
        script = entry["generator"]
        code_bytes = check_script(repo, head, script, trusted_scripts, base)
        if code_bytes is None or not (repo / script).is_file():
            continue  # a commit older than this generator, or one that deletes it
        if code_bytes != (repo / script).read_bytes():
            log(f"prepush-gate: {entry.get('id')}: the push changes {script}, so its freshness is left to CI's "
                "generated drift job (the hook runs only the installed copy).")
            continue
        code, out = run(["python3", "-I", str(repo / script), "--check"], repo, timeout=60)
        if code == 0:
            continue
        stopped = no_verdict(code, out, (0, 1))
        if stopped:
            found.append(NoVerdict(f"{script} --check {stopped} at the pushed head: {out_tail(out.splitlines())}"))
            continue
        before = set(git(repo, "diff", "--name-only", "-z").decode().split("\0")) - {""}
        fix_code, fix_out = run(["python3", "-I", str(repo / script)], repo, timeout=60)
        rewrote = sorted(set(git(repo, "diff", "--name-only", "-z").decode().split("\0")) - {""} - before)
        if fix_code == 0 and rewrote:
            shown = ", ".join(rewrote[:5]) + (f" and {len(rewrote) - 5} more" if len(rewrote) > 5 else "")
            found.append(f"{script}: its outputs were stale at the pushed head, so it ran and rewrote {len(rewrote)} "
                         f"file(s) in your checkout ({shown}): review and commit them, then push again")
        else:
            found.append(f"{script} --check fails at the pushed head and running it fixed nothing (exit {fix_code}); "
                         f"fix what it says: {out_tail((out + fix_out).splitlines())}")
    return found


def conflict_markers(repo: Path, base: str, head: str) -> list[str]:
    """`file:line` of each conflict marker the push adds, in any file of the repository.

    2026-10-22: c779988d57d landed `<<<<<<< HEAD` in SidebarNowLineTests.swift and CmuxNextAppTests
    stopped compiling; no scanner reads a test file. A file counts only when the push adds both an
    opening and a closing marker to it, so a fixture that mentions one marker never matches.
    """
    # Fixed prefixes: with a user's diff.noprefix the `+++ b/` headers this parse reads would be missing. No
    # inter-hunk context: a user's diff.interHunkContext would put unchanged lines between the added ones.
    diff = git(repo, "diff", "-U0", "--inter-hunk-context=0", "--no-color", "--no-renames", "--no-ext-diff",
               "--src-prefix=a/", "--dst-prefix=b/", base, head).decode("utf-8", "replace")
    found: dict[str, list[tuple[int, str]]] = collections.defaultdict(list)
    name, number = "", 0
    for line in diff.splitlines():
        if line.startswith("+++ "):
            name = line[6:] if line.startswith("+++ b/") else ""
        elif line.startswith("@@"):
            match = re.search(r"\+(\d+)", line)
            number = parse_tool_int(match.group(1), "diff hunk line") if match else 0
        elif line.startswith("+") and name:
            text = line[1:]
            if CONFLICT_OPEN.match(text) or CONFLICT_CLOSE.match(text):
                found[name].append((number, text))
            number += 1
        elif line.startswith(" ") and name:  # a context line, should one come, is a head line too
            number += 1
    return [f"{name}:{n}: {text}" for name, marks in sorted(found.items())
            if any(CONFLICT_OPEN.match(t) for _, t in marks) and any(CONFLICT_CLOSE.match(t) for _, t in marks)
            for n, text in marks]


def redefinition_record(line: str, files: list[str]) -> tuple[str, str, bool] | None:
    """(path, dotted name, whether it is a parse error) for one checker line about one of FILES, else None. The longest
    file the line starts with wins, so `tests/a:1.py` is never read as `tests/a` line 1."""
    for path in sorted(files, key=len, reverse=True):
        if line.startswith(path + ":"):
            rest = REDEFINITION_REST.match(line[len(path) + 1:])
            if rest:
                return path, rest["what"] or "", bool(rest["unparsed"])
    return None


def redefinition_verdict(code: int, out: str, files: list[str]) -> tuple[list[tuple[str, tuple[str, str]]], str | None]:
    """([(finding line, (path, name))], why the run gave no verdict or None) for one checker run over FILES.

    No verdict: run()'s timeout, a signal, a crash or an exit outside 0 and 1 (no_verdict); a file the checker could
    not parse, whatever the exit; an exit 1 that names no finding or prints a line the gate cannot read; an exit 0 that
    names a finding or prints a line the gate cannot read. Exit 1 is the checker's "findings" verdict only when its
    output says which."""
    found, unread, unparsed = [], [], None
    for line in out.splitlines():
        if not line.strip():
            continue
        record = redefinition_record(line, files)
        if record is None:
            if not REDEFINITION_SUMMARY.match(line):
                unread.append(line)
        elif record[2]:
            unparsed = unparsed or line
        else:
            found.append((line, record[:2]))
    if unparsed and code in (1, 2):  # its parse-error exit, or 1 from a copy older than it
        return [], f"could not parse {unparsed}"
    stopped = no_verdict(code, out, (0, 1))
    if stopped:
        return [], stopped
    if unparsed:
        return [], f"could not parse {unparsed}"
    if code == 1 and (unread or not found):
        return [], (f"exited 1 with output it cannot read: {unread[0][:200]}" if unread
                    else "exited 1 but named no redefinition")
    if code == 0 and found:
        return [], "exited 0 but named a redefinition"
    if code == 0 and unread:  # a line in no shape it reads: nothing it can trust, whatever the exit (#41888 review)
        return [], f"exited 0 with output it cannot read: {unread[0][:200]}"
    return found, None


def test_redefinition_problems(repo: Path, base: str, head: str, trusted_scripts: Path | None = None,
                               restrict: set[str] | None = None) -> list[str]:
    """Each name a tests/**/*.py file the push changes defines twice in one class or module body at HEAD and not at
    BASE (REDEFINITION_CHECK). A finding is keyed by file and dotted name, not line, so moved code is not new.

    The checker is the installed reviewed copy on a hook run, HEAD's own on a plain run; a checker that gives no
    verdict (a crash, a timeout, an exit other than 0 or 1, a file it could not parse) refuses, and its refusal is a
    NoVerdict, so gate_own never takes it off against an upstream range that failed alike."""
    names = [n for n in diff_names(repo, base, head, diff_filter="ACMRT", prefixes=("tests/",))
             if REDEFINITION_FILE.match(n)]
    if restrict is not None:
        names = [n for n in names if n in restrict]
    if not names:
        return []
    if trusted_scripts is None:
        script = blob_at(repo, head, REDEFINITION_SCRIPT)
    else:
        installed = trusted_scripts / Path(REDEFINITION_SCRIPT).name
        script = installed.read_bytes() if installed.is_file() else None
    if script is None:
        log(f"prepush-gate: WARNING: no {Path(REDEFINITION_SCRIPT).name} in the hook's checks copy yet, so the test "
            "redefinition check did not run; `scripts/install-git-hooks.sh` from origin/feat-cmux-next adds it.")
        return []
    with tempfile.TemporaryDirectory(prefix="cmux-redefinitions-") as tmp:
        work = absolute(Path(tmp))
        (work / "check.py").write_bytes(script)

        def findings(rev: str) -> tuple[list[tuple[str, tuple[str, str]]], str | None]:
            tree = work / rev[:12]
            files = []
            for name in names:
                data = blob_at(repo, rev, name)
                if data is None:
                    continue
                (tree / name).parent.mkdir(parents=True, exist_ok=True)
                (tree / name).write_bytes(data)
                files.append(name)
            if not files:
                return [], None
            code, out = run(["python3", "-I", str(work / "check.py"), "--root", str(tree), *files], tree)
            return redefinition_verdict(code, out, files)

        head_lines, stopped = findings(head)
        base_lines, base_stopped = findings(base)
        if stopped:
            return [NoVerdict(f"{REDEFINITION_SCRIPT} {stopped} at the pushed head instead of judging it, so the "
                              "push is refused", outside_cause(stopped, base_stopped))]

    old = set() if base_stopped else {key for _, key in base_lines}
    return [line for line, key in head_lines if key not in old]


def yaml_problem(text: str) -> tuple[bool, str | None]:
    """(whether TEXT could be parsed here, `line:column: problem` when it does not parse).

    PyYAML when this Python has it (CI's guard venv and most dev Pythons), else Ruby's Psych (macOS ships it).
    Neither: (False, None), and the caller warns; no network is needed either way."""
    try:
        import yaml  # noqa: PLC0415  (optional: the gate runs on Pythons without it)
    except ImportError:
        yaml = None
    if yaml is not None:
        try:
            yaml.safe_load(text)
        except yaml.MarkedYAMLError as error:
            mark = error.problem_mark or error.context_mark
            where = f"{mark.line + 1}:{mark.column + 1}" if mark else "1:1"
            return True, f"{where}: {error.problem or error.context or error}"
        except yaml.YAMLError as error:
            return True, f"1:1: {error}"
        return True, None
    ruby = shutil.which("ruby")
    if ruby is None:
        return False, None
    try:
        result = run_fed([ruby, "-e", RUBY_YAML_PARSE], text, text=True, capture_output=True, timeout=loaded_timeout(30))
    except (OSError, subprocess.SubprocessError):
        return False, None
    if result.returncode == 0:
        return True, None
    first = result.stdout.strip().splitlines()
    # No line printed: Ruby itself failed (no psych), which says nothing about the file.
    return (True, first[0]) if first else (False, None)


def actionlint_syntax(actionlint: str, path: str, text: str) -> set[str] | None:
    """actionlint's [syntax-check] messages for TEXT as PATH, without their line and column; None if it did not run.

    Its external linters are off (-shellcheck= -pyflakes=): syntax is what keeps GitHub from loading a workflow."""
    try:
        result = run_fed([actionlint, "-no-color", "-oneline", "-shellcheck=", "-pyflakes=",
                          "-stdin-filename", path, "-"], text, text=True, capture_output=True, timeout=loaded_timeout(60))
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode not in (0, 1):
        return None
    found = set()
    for line in result.stdout.splitlines():
        match = re.match(r"^[^:]+:(\d+):(\d+): (.*\[syntax-check\])$", line)
        if match:
            found.add(f"{match.group(1)}:{match.group(2)}: {match.group(3)}")
    return found


def load_webviews_motion_literals(trusted_scripts: Path | None):
    """webviews_motion_literals.py: the installed reviewed copy for the hook, else this checkout's."""
    if trusted_scripts is None:
        here = str(Path(__file__).resolve().parent)
        if here not in sys.path:
            sys.path.insert(0, here)
        try:
            import webviews_motion_literals  # noqa: PLC0415
            return webviews_motion_literals
        except ImportError:
            return None
    script = trusted_scripts / WEBVIEWS_MOTION_LITERALS_FILE
    if not script.is_file():
        return None
    spec = importlib.util.spec_from_file_location("cmux_next_trusted_webviews_motion_literals", script)
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def webviews_motion_literal_problems(repo: Path, base: str, head: str,
                                     trusted_scripts: Path | None = None,
                                     restrict: set[str] | None = None) -> list[Finding]:
    """`file:line: motion-literal (...) value` for each new hand-typed motion-scale literal BASE..HEAD adds in
    webviews/src or webviews/test TS/TSX files. Git objects only, <50 ms, zero node_modules dependency."""
    names = diff_names(repo, base, head, diff_filter="ACMRT", prefixes=("webviews/src/", "webviews/test/"))
    if not names:
        return []
    wml = load_webviews_motion_literals(trusted_scripts)
    if wml is None:
        return []
    files = sorted(n for n in names if wml.is_scannable_webviews_script(n) and (restrict is None or n in restrict))
    if not files:
        return []
    scale_blob = blob_at(repo, head, wml.SCALE_JSON_REL) or blob_at(repo, base, wml.SCALE_JSON_REL)
    scale = wml.load_scale_from_text(scale_blob.decode("utf-8", "replace") if scale_blob else None)
    found: list[Finding] = []
    for path in files:
        head_blob = blob_at(repo, head, path)
        if head_blob is None:
            continue
        base_blob = blob_at(repo, base, path)
        hits = wml.diff_script_motion_literals(
            path,
            head_blob.decode("utf-8", "replace"),
            base_blob.decode("utf-8", "replace") if base_blob is not None else None,
            scale,
        )
        found.extend(Finding(hit.format(), "\t".join(hit.key())) for hit in hits)
    return found


def cargo_manifest_problems(repo: Path, base: str, head: str, restrict: set[str] | None = None) -> list[str]:
    """`file: problem` for each Cargo.toml BASE..HEAD changes that HEAD leaves unparsable as TOML.

    Constant cost: only the manifests the range changes, read from git objects with tomllib (tomli on Python 3.9 and
    3.10). Only the head counts, as with the workflow parse: cargo loads the pushed head's file. Not skippable by
    CMUX_NEXT_CHECKS_SKIP_REASON (main())."""
    names = diff_names(repo, base, head, diff_filter="ACMRT")
    files = sorted(n for n in names if (n == "Cargo.toml" or n.endswith("/Cargo.toml"))
                   and (restrict is None or n in restrict))
    if not files:
        return []
    try:
        import tomllib as toml
    except ModuleNotFoundError:
        try:
            import tomli as toml  # type: ignore[no-redef]
        except ModuleNotFoundError:
            log(f"prepush-gate: WARNING: no TOML parser here (Python 3.11+ or tomli), so {', '.join(files)} went "
                "unchecked; CI's fast gates still check it.")
            return []
    found = []
    for path in files:
        data = blob_at(repo, head, path)
        if data is None:
            continue
        try:
            toml.loads(data.decode("utf-8", "replace"))
        except toml.TOMLDecodeError as error:
            found.append(f"{path}: {error} (the TOML does not parse; cargo refuses this manifest)")
    return found


def workflow_problems(repo: Path, base: str, head: str, restrict: set[str] | None = None) -> list[str]:
    """`file:line:column: problem` for each workflow (or composite action) BASE..HEAD changes that HEAD leaves
    unloadable: YAML that does not parse, and the local actionlint's new [syntax-check] findings when it is on PATH.

    Only the head counts: GitHub loads the pushed head's file, so a broken commit fixed later in the push passes, and
    a file the push does not change is never read. Not skippable by CMUX_NEXT_CHECKS_SKIP_REASON (main())."""
    names = diff_names(repo, base, head, diff_filter="ACMRT", prefixes=(".github/",))
    files = sorted(n for n in names if WORKFLOW_FILE.match(n) and (restrict is None or n in restrict))
    actionlint = shutil.which("actionlint")
    found, unchecked = [], []
    for path in files:
        data = blob_at(repo, head, path)
        if data is None:
            continue
        text = data.decode("utf-8", "replace")
        checked, problem = yaml_problem(text)
        if problem:
            found.append(f"{path}:{problem} (the YAML does not parse; GitHub will not load this file)")
            continue
        if not checked:
            unchecked.append(path)
        if actionlint and path.startswith(".github/workflows/"):
            now = actionlint_syntax(actionlint, path, text)
            if now:
                before = blob_at(repo, base, path)
                old = actionlint_syntax(actionlint, path, before.decode("utf-8", "replace")) if before else set()
                old_keys = {line.split(": ", 1)[1] for line in old or ()}
                found += [f"{path}:{line} (actionlint)" for line in sorted(now)
                          if line.split(": ", 1)[1] not in old_keys]
    if unchecked and not actionlint:
        log(f"prepush-gate: WARNING: no YAML parser here (PyYAML, ruby or actionlint), so {', '.join(unchecked)} "
            "went unchecked; CI's \"Lint every workflow\" step still checks it. `pip install pyyaml` fixes this.")
    return found


# scripts/ci/guards-local.sh's pin, so the hook and the local guard venv read YAML with the same PyYAML.
PYYAML_PIN = "PyYAML==6.0.3"


def has_pyyaml(python: str) -> bool:
    """Whether PYTHON, run the way the hook runs every layer (`-I`: no user site), can import yaml."""
    try:
        return subprocess.run([python, "-I", "-c", "import yaml"], capture_output=True, timeout=loaded_timeout(60)).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


# Where Debian and Ubuntu's python3-yaml lands: the one place `apt-get install` can put PyYAML for an interpreter.
APT_DIST_PACKAGES = "/usr/lib/python3/dist-packages"


def interpreter_sys_path(python: str) -> list[str]:
    """PYTHON's sys.path as the hook runs it (-I, so no user site and no PYTHONPATH); [] when it does not answer."""
    try:
        done = subprocess.run([python, "-I", "-c", "import json, sys; print(json.dumps(sys.path))"],
                              capture_output=True, text=True, timeout=loaded_timeout(30))
        listed = json.loads(done.stdout) if done.returncode == 0 else []
    except (OSError, ValueError, subprocess.SubprocessError):
        return []
    return [p for p in listed if isinstance(p, str)] if isinstance(listed, list) else []


# How pip may install into an interpreter (PEP 668), as one line run with `python -I -c PEP668_ROUTE [STDLIB PURELIB]`
# (both paths or neither: the interpreter's own). Externally managed: not a venv (sys.prefix == sys.base_prefix; a
# venv reads its base's stdlib, so it sees the base's marker, yet pip installs into the venv: Codex on #40966) and
# STDLIB holds EXTERNALLY-MANAGED. It prints one route:
#   pip       not externally managed, PURELIB writable: plain pip
#   sudo-pip  not externally managed, PURELIB not writable by this user: pip with sudo
#   break     externally managed, PURELIB writable (Homebrew): pip --break-system-packages (Codex on leo-workspace#4198)
#   refuse    externally managed, PURELIB not writable (a system Python under /usr): no pip; say what to do
# leo-workspace machines/host-baseline.json's PyYAML install runs this same text, and both repos' tests pin its sha256
# (tests/test_ci_single_host_fallbacks.py PEP668_ROUTE_SHA256), so change both sides together.
PEP668_ROUTE = 'import os, sys, sysconfig; p = sysconfig.get_paths(); s, w = sys.argv[1:3] if len(sys.argv) == 3 else (p["stdlib"], p["purelib"]); m = sys.prefix == sys.base_prefix and os.path.exists(os.path.join(s, "EXTERNALLY-MANAGED")); print(("break" if m else "pip") if os.access(w, os.W_OK) else ("refuse" if m else "sudo-pip"))'
PEP668_ROUTES = ("pip", "sudo-pip", "break", "refuse")


def pep668_route(python: str, stdlib: str | None = None, purelib: str | None = None) -> str:
    """PEP668_ROUTE's answer for PYTHON, asked of PYTHON itself with -I. STDLIB and PURELIB override the paths PYTHON
    reports (a missing one of the two is this interpreter's). A PYTHON that does not answer is judged by this
    interpreter, with PYTHON's paths taken as this interpreter's."""
    paths = sysconfig.get_paths()
    given = [] if stdlib is None and purelib is None else [
        paths["stdlib"] if stdlib is None else stdlib, paths["purelib"] if purelib is None else purelib]
    for asked, extra in ((python, given), (sys.executable, given or [paths["stdlib"], paths["purelib"]])):
        try:
            done = subprocess.run([asked, "-I", "-c", PEP668_ROUTE, *extra], capture_output=True, text=True, timeout=loaded_timeout(30))
        except (OSError, subprocess.SubprocessError):
            continue
        if done.returncode == 0 and done.stdout.strip() in PEP668_ROUTES:
            return done.stdout.strip()
    return "refuse"


def pyyaml_install_command(python: str, purelib: str | None = None, stdlib: str | None = None,
                           apt: bool | None = None, syspath: list[str] | None = None) -> str:
    """The one command that makes PyYAML importable for PYTHON under `-I`, which ignores user site-packages, so
    `pip install --user` never helps the hook. apt's python3-yaml only where it reaches PYTHON: apt-get exists and
    PYTHON's own sys.path (SYSPATH; read from PYTHON when None) holds APT_DIST_PACKAGES (Codex on #40880: a venv or
    a custom Python on an apt host never sees it). Otherwise pip, run as -I so a PyYAML already in the user site does
    not satisfy it, into PYTHON's own prefix, by pep668_route(): plain, with sudo, with --break-system-packages, or
    no pip at all and what to do instead."""
    apt = shutil.which("apt-get") is not None if apt is None else apt
    if apt and APT_DIST_PACKAGES in (interpreter_sys_path(python) if syspath is None else syspath):
        return "sudo apt-get install -y python3-yaml"
    route = pep668_route(python, stdlib, purelib)
    if route == "refuse":
        return (f"{python} is externally managed (PEP 668) and this user cannot write its prefix: install PyYAML "
                "6.0.3 with its own package manager, or rerun scripts/install-git-hooks.sh with a venv's python3 "
                "first on PATH")
    pip = f"{shlex.quote(python)} -I -m pip install {'--break-system-packages ' if route == 'break' else ''}{PYYAML_PIN}"
    return f"sudo {pip}" if route == "sudo-pip" else pip


FALLBACKS_STATUSES = ("found", "incomplete")
FALLBACKS_RESOLVER = "tests/workflow_jobs.py"  # the shared resolve step the checker reads runs-on through
FALLBACKS_INCOMPLETE = "incomplete"


def fallback_output_fault(listed: object) -> str | None:
    """What is wrong with the checker's --json output LISTED, or None: it must be a list of objects, each with a string
    key, a string message and a status of FALLBACKS_STATUSES (Codex on #40840: findings were str()-coerced, so
    `[{"key": [], "message": {}}]` read as one equal finding on both sides and was subtracted)."""
    if not isinstance(listed, list):
        return f"a {type(listed).__name__}, not a list"
    for index, item in enumerate(listed):
        if not isinstance(item, dict):
            return f"item {index} is a {type(item).__name__}, not an object"
        for field in ("key", "message"):
            if not isinstance(item.get(field), str):
                return f"item {index}'s {field} is a {type(item.get(field)).__name__}, not a string"
        if item.get("status") not in FALLBACKS_STATUSES:
            return f"item {index}'s status is {item.get('status')!r}, not one of {', '.join(FALLBACKS_STATUSES)}"
    return None


def single_host_fallback_problems(repo: Path, base: str, head: str, trusted_scripts: Path | None = None) -> list[str]:
    """Each runs-on variable or single-host label HEAD reads with no declared fallback that BASE did not already have.

    Runs only when BASE..HEAD changes .github/workflows/ or the declaration. The checker is the installed reviewed copy
    on a hook run (TRUSTED_SCRIPTS), HEAD's own on a plain run (BASE's when the push deletes it). Only two cases pass
    unchecked: a branch older than the declaration (BASE and HEAD both lack it), and a hook install older than the
    checker (a warning). Review F1 on #40894: a HEAD without the declaration was exempt whatever BASE had, so deleting
    it with a new `runs-on: ${{ vars.X }}` passed; a push that deletes it (deleted_inputs) now refuses. A checker that runs
    and crashes, exits non-zero or prints no JSON list REFUSES the push (Codex on #40799: a null `variables` crashed
    the checker and the layer passed), whatever the cause, a missing PyYAML included.

    Codex on #40840. F1: a finding whose status is "incomplete" (the scan did not run: a declaration of the wrong
    shape, a workflow that does not load) refuses at the head whether or not the base had it too; the base's copy was
    subtracted as old debt, so a new vars.NAME passed with no scan. F2: the output must be a list of objects, each
    with a string key, a string message and a known status; anything else (`[{"key": [], "message": {}}]`, which
    str() made equal on both sides) is a checker failure and refuses. A base that gives no verdict, or an incomplete
    one, subtracts nothing."""
    names = diff_names(repo, base, head, prefixes=(".github/",))
    if not any(n == FALLBACKS_DECLARATION or n.startswith(".github/workflows/") for n in names):
        return []
    malformed = non_regular_inputs(repo, head, FALLBACKS_DECLARATION)
    if malformed:
        return [NoVerdict(f"prepush-gate: {FALLBACKS_CHECK}: {path} must be a regular file at the pushed head, so the "
                          "check cannot judge the declaration") for path in malformed]
    gone = deleted_inputs(repo, base, head, FALLBACKS_DECLARATION)
    if gone:
        return deleted_input_refusals(FALLBACKS_CHECK, gone)
    if blob_at(repo, head, FALLBACKS_DECLARATION) is None:
        return []  # a branch older than the declaration: its base lacks it too
    if trusted_scripts is None:
        # A push that deletes the checker or its resolver still runs them (check_script): the base's copy.
        script = check_script(repo, head, FALLBACKS_SCRIPT, None, base)
        resolver = check_script(repo, head, FALLBACKS_RESOLVER, None, base)
    else:
        installed = trusted_scripts / Path(FALLBACKS_SCRIPT).name
        script = installed.read_bytes() if installed.is_file() else None
        beside = trusted_scripts / Path(FALLBACKS_RESOLVER).name
        resolver = beside.read_bytes() if beside.is_file() else None
    if script is None:
        log(f"prepush-gate: WARNING: no {Path(FALLBACKS_SCRIPT).name} in the hook's checks copy yet, so the single-host "
            "fallback check did not run; `scripts/install-git-hooks.sh` from origin/feat-cmux-next adds it.")
        return []
    # The checker reads runs-on through the shared resolver beside it. A checker that needs one the install lacks
    # (an install from before it) refuses with the reinstall command; it never reads the pushed copy.
    if resolver is None and b"load_workflow_jobs" in script:
        return [NoVerdict(f"prepush-gate: {STALE_INSTALL} (it has no {Path(FALLBACKS_RESOLVER).name}, which "
                          f"{Path(FALLBACKS_SCRIPT).name} reads runs-on through).",
                          "this clone's installed checks copy is older than the check")]
    # The checker runs under this interpreter: the one the hook picked (scripts/git-hooks/hook_python.sh), which
    # imports yaml whenever any candidate on this host does. When none does, the refusal names each it tried.
    if not has_pyyaml(sys.executable):
        fix = pyyaml_install_command(sys.executable)
        tried = os.environ.get("CMUX_HOOK_PYTHON_TRIED", "").strip()
        also = f" (no Python the hook tried imports yaml: {tried})" if tried else ""
        return [NoVerdict((f"PyYAML missing: {fix}" if "externally managed" in fix else f"PyYAML missing: run {fix}")
                          + also, "no Python on this machine imports yaml, which the checker needs")]
    with tempfile.TemporaryDirectory(prefix="cmux-fallbacks-") as tmp:
        work = absolute(Path(tmp))
        (work / "check.py").write_bytes(script)
        if resolver is not None:
            (work / Path(FALLBACKS_RESOLVER).name).write_bytes(resolver)

        def keyed(rev: str) -> tuple[dict[str, str], list[str]] | str:
            """(the findings at REV by key, the messages of its incomplete ones), or the reason the checker gave no
            verdict (a crash, an exit, no JSON, output of the wrong shape)."""
            tree = work / rev[:12]
            tree.mkdir()
            paths = [".github/workflows"] + ([FALLBACKS_DECLARATION] if blob_at(repo, rev, FALLBACKS_DECLARATION) else [])
            archive = subprocess.run(["git", "-C", str(repo), "archive", "--format=tar", rev, *paths],
                                     capture_output=True)
            if archive.returncode != 0:
                return f"git archive {rev[:12]} failed: {archive.stderr.decode(errors='replace').strip()[:200]}"
            subprocess.run(["tar", "-x", "-C", str(tree)], input=archive.stdout, check=True)
            if not (tree / FALLBACKS_DECLARATION).is_file():
                return {}, []
            code, out = run([sys.executable, "-I", str(work / "check.py"), "--root", str(tree), "--json"], work)
            tail = " ".join(out.strip().splitlines()[-3:])[:300]
            if code != 0:
                return f"exited {code}: {tail or 'no output'}"
            try:
                listed = json.loads(next(line for line in out.splitlines() if line.startswith("[")))
            except (ValueError, StopIteration) as error:
                return f"printed no JSON list of findings ({error.__class__.__name__}): {tail or 'no output'}"
            bad = fallback_output_fault(listed)
            if bad:
                return f"printed findings of the wrong shape ({bad}): {tail[:200]}"
            return ({f["key"]: f["message"] for f in listed},
                    [f["message"] for f in listed if f["status"] == FALLBACKS_INCOMPLETE])

        now = keyed(head)
        if isinstance(now, str):
            then = keyed(base)
            return [NoVerdict(f"the single-host fallback checker did not give a verdict at the pushed head, so the "
                              f"push is refused (fix the declaration or the checker; `python3 {FALLBACKS_SCRIPT}` "
                              f"shows it): {now}", outside_cause(now, then if isinstance(then, str) else None))]
        found, incomplete = now
        if incomplete:
            return [NoVerdict(f"the single-host fallback scan did not run at the pushed head, so the push is refused "
                              f"whatever the base had (fix the declaration or the workflow): {message}")
                    for message in incomplete]
        before = keyed(base)
        # No verdict at the base, or an incomplete one: subtract nothing, every head finding is new.
        before = before[0] if isinstance(before, tuple) and not before[1] else {}
        return [message for key, message in sorted(found.items()) if key not in before]


def highlight_problems(repo: Path, base: str, head: str, trusted_scripts: Path | None = None,
                       restrict: set[str] | None = None) -> list[str]:
    """`<highlight file>: <validator problem>` for each problem of each What's New highlight BASE..HEAD adds or changes.

    The validator is the release-notary test's (HIGHLIGHTS_CODE): for the hook (TRUSTED_SCRIPTS) the one at this
    clone's origin/feat-cmux-next, so a pushed edit to it cannot pass its own highlight; for a plain run the head's.
    No validator at that ref (a clone without the base, a validator older than the rules) prints a warning and refuses
    nothing: CI's release-notary test still judges it. A validator that ran and crashed, exited non-zero or wrote no
    result gave no verdict on the highlight, and refuses (a NoVerdict): a highlight that crashes it passed before."""
    names = diff_names(repo, base, head, diff_filter="ACMRT", prefixes=(HIGHLIGHTS_DIR,))
    files = sorted(n for n in names if n.endswith(".md") and "/" not in n[len(HIGHLIGHTS_DIR):]
                   and (restrict is None or n in restrict))
    if not files:
        return []
    code_rev = next((ref for ref in DEFAULT_BASE_REFS if rev_ok(repo, ref)), None) if trusted_scripts else head
    try:
        if code_rev is None:
            raise ValueError(f"no {' or '.join(r.removeprefix('refs/remotes/') for r in DEFAULT_BASE_REFS)} in this "
                             "clone to read the validator from")
        blobs = git_batch.cat_file(repo, [f"{code_rev}:{p}" for p in HIGHLIGHTS_CODE] + [f"{head}:{p}" for p in files])
        if any(blobs[f"{code_rev}:{p}"] is None for p in HIGHLIGHTS_CODE):
            return []  # a validator older than the highlights' rules: CI's test is older too
        with scratch_dir(prefix="cmux-prepush-highlights-") as tmp:
            work = absolute(Path(tmp))
            for p in HIGHLIGHTS_CODE:
                (work / Path(p).name).write_bytes(blobs[f"{code_rev}:{p}"])
            args = []
            for index, p in enumerate(files):
                (work / f"{index}.md").write_bytes(blobs[f"{head}:{p}"] or b"")
                args += [Path(p).name, str(work / f"{index}.md")]
            result = work / "result.json"
            code, out = run([sys.executable, "-I", "-c", HIGHLIGHTS_PROGRAM, str(work), str(result), *args], work,
                            timeout=60)
            # The exit code and the result file are the answer; the output is only for the refusal below.
            try:
                problems = json.loads(result.read_text(encoding="utf-8")) if code == 0 else None
            except (OSError, ValueError):
                problems = None
            # A dict of highlight name to a list of problem strings; any other shape (a value that is not a list, a
            # problem that is not a string) raised in the loop below and crashed the gate (#41827 review).
            if not isinstance(problems, dict) or not all(
                    isinstance(v, list) and all(isinstance(x, str) for x in v) for v in problems.values()):
                tail = out.strip().splitlines()[-1] if out.strip() else "no output"
                shape = "" if problems is None else ", wrote a result of the wrong shape"
                return [NoVerdict(f"the What's New validator gave no verdict on {', '.join(files)} (exit {code}{shape}: "
                                  f"{tail[:300]}), so the push is refused; run python3 scripts/whats-new/test_digest.py",
                                  outside_cause(no_verdict(code, out) or ""))]
    except (Exception, SystemExit) as error:  # noqa: BLE001 - no validator here: CI's release-notary test still runs it
        log(f"prepush-gate: WARNING: the What's New highlights were not validated ({type(error).__name__}: {error}); "
            "run python3 scripts/whats-new/test_digest.py before pushing a highlight.")
        return []
    found = []
    for p in files:
        name = Path(p).name
        for problem in problems.get(name, []):
            problem = HIGHLIGHTS_DOCUMENT.sub("", problem, count=1)
            problem = problem[len(name) + 2:] if problem.startswith(name + ": ") else problem
            found.append(f"{p}: {problem}")
    return found


def picture_problems(repo: Path, base: str, head: str, restrict: set[str] | None = None) -> list[str]:
    """`<highlight file>: ...` for each New or Improved What's New highlight BASE..HEAD adds with no picture source.

    NOW's whats_new line counts the New and Improved highlights of the last ten nightlies that went out with no
    picture; on 2026-11-08, 61 of the 166 in 21 days changed only Swift, where whats-new-gallery.yml finds no state,
    and none named one. A highlight passes with a `clip:` or `gallery:` line, with a clip spec
    (release-notes/next/clips/<id>.json) at HEAD, or when the branch changes a webview *.gallery.ts(x) file since it
    left origin/feat-cmux-next (a gallery change pushed before the highlight counts). An Improved one also needs, in
    each gallery file the branch adds (with a `gallery:` line and no `before:`, the file of its entry), a variant
    marked as the old look (PICTURES_BEFORE_MARK): its before is otherwise the same state at the commit before it,
    where the file is not (agent-file-result-cards and agent-web-result-cards shipped with none, 2026-11-09). Fixed and Security entries need no picture; a highlight
    already on the base is never judged. It fails open, with a warning."""
    names = diff_names(repo, base, head, diff_filter="A", prefixes=(HIGHLIGHTS_DIR,))
    files = sorted(n for n in names if n.endswith(".md") and "/" not in n[len(HIGHLIGHTS_DIR):]
                   and (restrict is None or n in restrict))
    if not files:
        return []
    try:
        since = base
        for ref in DEFAULT_BASE_REFS:
            if rev_ok(repo, ref):
                since = git(repo, "merge-base", ref, head).decode().strip() or base
                break
        changed = [p for p in git(repo, "diff", "--name-only", "--no-renames", "-z", since, head).decode().split("\0")
                   if PICTURES_GALLERY_FILE.fullmatch(p)]
        added = set(git(repo, "diff", "--name-only", "--no-renames", "--diff-filter=A", "-z", since, head, "--",
                        *changed).decode().split("\0")) if changed else set()
        # A gallery file the branch adds has no state at the commit before, so an improvement drawn from it has
        # its before only where that file marks the old look; each new file on its own (one marked never covers another).
        new_files = sorted(added - {""})
        new_blobs = git_batch.cat_file(repo, [f"{head}:{path}" for path in new_files])
        texts = {path: (new_blobs[f"{head}:{path}"] or b"").decode("utf-8", "replace") for path in new_files}
        unmarked = sorted(path for path, text in texts.items() if not PICTURES_BEFORE_MARK.search(text))
        clips = set(git(repo, "ls-tree", "--name-only", "-z", head, "--", PICTURES_CLIPS_DIR).decode().split("\0"))
        blobs = git_batch.cat_file(repo, [f"{head}:{p}" for p in files])
        found = []
        for p in files:
            meta = {}
            for line in (blobs[f"{head}:{p}"] or b"").decode("utf-8", "replace").partition("\n\n")[0].splitlines():
                key, sep, value = line.partition(":")
                if sep:
                    meta[key.strip().lower()] = value.strip()
            highlight_id = Path(p).stem
            category = (meta.get("category") or "new").lower()
            if category not in ("new", "improved") or meta.get("clip") or f"{PICTURES_CLIPS_DIR}{highlight_id}.json" in clips:
                continue
            if meta.get("gallery"):
                # A named state with no `before:` is rendered at the commit before too: its entry's file must exist there.
                entry = meta["gallery"].partition("/")[0]
                new = [path for path in unmarked if re.search(r"""\bid:\s*["']""" + re.escape(entry) + r"""["']""",
                                                              texts[path])]
                if category == "improved" and not meta.get("before") and new:
                    found.append(f"{p}: an improved highlight whose gallery file is new, with no before ({', '.join(new)})")
                continue
            if not changed:
                found.append(f"{p}: a {category} highlight with no picture source")
            elif category == "improved" and unmarked:
                found.append(f"{p}: an improved highlight whose gallery file is new, with no before ({', '.join(unmarked)})")
        return found
    except (Exception, SystemExit) as error:  # noqa: BLE001 - fail open: the NOW count still shows a miss
        log(f"prepush-gate: WARNING: the What's New pictures were not checked ({type(error).__name__}: {error}).")
        return []


def window_freezes(repo: Path, base: str, head: str, window: Path | None = None) -> list[str]:
    """Each pushed commit that changes a path a WINDOW FREEZE line holds without that line's token.

    2026-10-25 (Lawrence): "freeze for all" on cmux.xcodeproj/project.pbxproj; landq honored the FREEZE lines,
    a direct push did not. A commit passes with a `Freeze-Token: <token>` trailer equal to the line's token
    (a slot grant replaces `none` with a token; `none` never matches). No WINDOW file: nothing is checked.
    """
    try:
        text = (window or WINDOW_FILE).read_text()
    except OSError:
        return []
    freezes = FREEZE_LINE.findall(text)
    if not freezes:
        return []
    found: list[str] = []
    out = git(repo, "log", "--reverse", "--no-merges", "--name-only", "--format=%x1e%H%x1f%B%x1f",
              f"{base}..{head}", "--", check=False).decode(errors="replace")
    for record in out.split("\x1e")[1:]:
        sha, message, names = (record.split("\x1f") + ["", ""])[:3]
        files = [f for f in names.split("\n") if f]
        tokens = set(FREEZE_TRAILER.findall(message))
        for prefix, token in freezes:
            hit = sorted(f for f in files if f == prefix or f.startswith(prefix.rstrip("/") + "/"))
            if hit and (token.startswith("none") or token not in tokens):
                found.append(f"{sha[:11]} changes {hit[0]}, frozen in WINDOW (`FREEZE: {prefix} token={token}`). "
                             f"Ask the coordinator for a slot grant, then add `Freeze-Token: <its token>` to the commit.")
    return found


def sidebar_owner(repo: Path, base: str, head: str, ack_rev: str | None = None) -> list[str]:
    """Each pushed commit that changes the sidebar's drawing code without the owner's record (sidebar_owner_by_commit)."""
    return [finding for _, finding in sidebar_owner_by_commit(repo, base, head, ack_rev)]


def sidebar_owner_by_commit(repo: Path, base: str, head: str, ack_rev: str | None = None) -> list[tuple[str, str]]:
    """(sha, finding) for each pushed commit that changes the sidebar's drawing code without the owner's record.

    A commit touching the sidebar package's code (`SIDEBAR_CODE` but `SIDEBAR_EXEMPT`) needs a `Sidebar-Look:` trailer: the user's words that asked for the
    look (a visual change, which must also add or edit an entry under `SIDEBAR_ENTRIES`, or edit `SIDEBAR_NOTE`, in
    that commit) or `no visual change` (a
    behavior or performance change; the sidebar look contract tests hold the look). Checked per commit, so a
    later commit cannot launder an earlier one.

    A commit the owner has logged passes too: its 11-character sha in `SIDEBAR_NOTE` or an entry at `ack_rev` (default
    `head`). That is how a commit that reached the branch without a trailer (an old hook, a cancelled CI
    run; dcd4316ef5c, 2026-10-23) is reviewed once instead of failing every later sweep.
    """
    found: list[tuple[str, str]] = []
    # One `git log` for the whole range (a CI sweep reads every commit since the check landed): per commit a
    # record separator, the sha, the message, then the files it changes.
    out = git(repo, "log", "--reverse", "--no-merges", "--name-only", "--format=%x1e%H%x1f%B%x1f",
              f"{base}..{head}", "--", check=False).decode(errors="replace")
    logged: str | None = None
    for record in out.split("\x1e")[1:]:
        sha, message, names = (record.split("\x1f") + ["", ""])[:3]
        files = [f for f in names.split("\n") if f]
        views = sorted(f for f in files if f.startswith(SIDEBAR_CODE) and not f.startswith(SIDEBAR_EXEMPT))
        if not views:
            continue
        if logged is None:
            note = subprocess.run(["git", "-C", str(repo), "show", f"{ack_rev or head}:{SIDEBAR_NOTE}"], capture_output=True)
            logged = note.stdout.decode(errors="replace") if note.returncode == 0 else ""
            # Every entry file's lines in one call (`git grep` over the tree at that revision, names left off).
            entries = subprocess.run(["git", "-C", str(repo), "grep", "-h", "-I", "-e", "", f"{ack_rev or head}", "--",
                                      SIDEBAR_ENTRIES], capture_output=True)
            logged += entries.stdout.decode(errors="replace") if entries.returncode == 0 else ""
        if sha[:11] in logged:
            continue
        subject = message.strip().splitlines()[0] if message.strip() else ""
        trailer = SIDEBAR_TRAILER.search(message)
        where = f"{sha[:11]} {subject[:70]} ({views[0]}{f' and {len(views) - 1} more' if len(views) > 1 else ''})"
        if trailer is None:
            found.append((sha, f"{where}: no `Sidebar-Look:` trailer. Add `Sidebar-Look: <the user's words>` (and add "
                               f"an entry file under {SIDEBAR_ENTRIES}) or `Sidebar-Look: no visual change`."))
        elif (not SIDEBAR_NO_VISUAL.match(trailer.group(1).strip()) and SIDEBAR_NOTE not in files
              and not any(f.startswith(SIDEBAR_ENTRIES) for f in files)):
            found.append((sha, f"{where}: a visual change (`Sidebar-Look: {trailer.group(1).strip()[:60]}`) must add its "
                               f"entry under {SIDEBAR_ENTRIES} in the same commit: the target look and the commit log."))
        for kind in sidebar_new_row_kinds(repo, sha, files):
            if not row_kind_named(kind, SIDEBAR_TRAILER.findall(message)):
                found.append((sha, f"{sha[:11]} {subject[:70]}: adds a new kind of sidebar row (`{kind}`) with no "
                                   "`Sidebar-Look:` quote that names it. A new row ships only when someone asked for "
                                   "that row: quote their words naming it (`Sidebar-Look: Leo <date> \"<his words>\"`), "
                                   f"or leave {', '.join(sorted(SIDEBAR_ROW_KINDS.values()))} as they are."))
    return found


def enum_cases(text: str, name: str) -> set[str]:
    """The case names of enum NAME in Swift TEXT (its own level only, not a nested type's)."""
    lines = text.split("\n")
    start = next((i for i, line in enumerate(lines) if re.search(rf"\benum\s+{re.escape(name)}\b", line)), None)
    if start is None:
        return set()
    cases: set[str] = set()
    depth, opened = 0, False
    for line in lines[start:]:
        code = line.split("//", 1)[0]
        if depth == 1 and (m := re.match(r"\s*case\s+(.+)", code)):
            # `case a, b(X)` and `case a(Y, Z)`: drop payloads, then split on commas.
            names = re.sub(r"\([^()]*\)", "", m.group(1))
            cases.update(n.strip().split("=")[0].strip() for n in names.split(",") if n.strip())
        depth += code.count("{") - code.count("}")
        opened = opened or "{" in code
        if opened and depth <= 0:
            break
    return {c for c in cases if re.fullmatch(r"[A-Za-z_]\w*", c)}


def sidebar_new_row_kinds(repo: Path, sha: str, files: list[str]) -> list[str]:
    """Row kinds commit SHA adds: cases of a SIDEBAR_ROW_KINDS enum at SHA that its first parent lacks."""
    added: list[str] = []
    for path, name in sorted(SIDEBAR_ROW_KINDS.items()):
        if path not in files:
            continue
        head = git(repo, "show", f"{sha}:{path}", check=False).decode(errors="replace")
        base = git(repo, "show", f"{sha}^:{path}", check=False).decode(errors="replace")
        before = enum_cases(base, name)
        # A commit that makes the enum (or moves it here) adds no row: its cases were rows before it.
        if before:
            added += sorted(enum_cases(head, name) - before)
    return added


def row_kind_named(kind: str, trailers: list[str]) -> bool:
    """Whether the quote of a Sidebar-Look trailer (its first quoted span: the words that asked) names row KIND: a
    word of its camelCase name (`automatic`, `doneFold` -> done), stem-matched so `archive` finds "archived". Only
    the first span, so the commit's own description of the row later in the line ("Settled (N)") does not count."""
    words = [w.lower() for w in re.findall(r"[A-Z]?[a-z]+|[A-Z]+(?![a-z])", kind)]
    words = [w for w in words if len(w) >= 3 and w not in SIDEBAR_KIND_GENERIC]
    quotes = " ".join(m.group(1) for t in trailers if (m := SIDEBAR_QUOTED.search(t)))
    return any(re.search(rf"\b{re.escape(w[:max(4, len(w) - 2)])}", quotes, re.IGNORECASE) for w in words)


def chrome_hunks(repo: Path, sha: str, sources: list[str]) -> list[str]:
    """The chrome-layer token sources among SOURCES whose change in SHA touches a hunk naming a chrome token
    (`CHROME_TOKENS`, in a changed line or its three lines of context)."""
    out = git(repo, "show", "--format=", "--no-color", "-U3", sha, "--", *sources, check=False).decode(errors="replace")
    named: list[str] = []
    path, hunk, changed = "", [], False

    def close() -> None:
        if changed and path and path not in named and any(CHROME_TOKENS.search(line) for line in hunk):
            named.append(path)

    for line in out.split("\n"):
        if line.startswith("diff --git "):
            close()
            path, hunk, changed = line.split(" b/", 1)[-1], [], False
        elif line.startswith("@@"):
            close()
            hunk, changed = [], False
        elif line.startswith(("+++", "---")):
            continue
        elif line[:1] in ("+", "-", " "):
            hunk.append(line[1:])
            changed = changed or line[:1] != " "
    close()
    return named


def chrome_look(repo: Path, base: str, head: str) -> list[str]:
    """Each pushed commit that changes the chrome layer's recorded colours (`CHROME_VECTORS`) or a chrome token in
    its sources (`CHROME_SOURCES`) without a `Chrome-Look-OK:` trailer quoting Leo (his name and quoted words).

    Checked per commit, like the sidebar owner, so a later commit cannot launder an earlier one. Leo's ask
    (2026-11-11, after #39984 dimmed the sidebar for a non-Leo issue): a chrome-layer token change fails unless
    the pull request quotes him. ChromeLayerColorTests fails on any change to what those regions paint until the
    file is rewritten, so a colour change reaches this rule through the file even from an unlisted source."""
    found: list[str] = []
    watched = [CHROME_VECTORS, *CHROME_SOURCES]
    out = git(repo, "log", "--reverse", "--no-merges", "--name-only", "--format=%x1e%H%x1f%B%x1f",
              f"{base}..{head}", "--", *watched, check=False).decode(errors="replace")
    for record in out.split("\x1e")[1:]:
        sha, message, names = (record.split("\x1f") + ["", ""])[:3]
        files = [f for f in names.split("\n") if f in watched]
        if not files:
            continue
        touched = ([CHROME_VECTORS] if CHROME_VECTORS in files else []) + chrome_hunks(
            repo, sha, [f for f in files if f != CHROME_VECTORS])
        if not touched:
            continue
        trailer = CHROME_TRAILER.search(message)
        words = trailer.group(1).strip() if trailer else ""
        if CHROME_LEO.search(words) and CHROME_QUOTE.search(words):
            continue
        subject = message.strip().splitlines()[0] if message.strip() else ""
        where = f"{sha[:11]} {subject[:70]} ({touched[0]}{f' and {len(touched) - 1} more' if len(touched) > 1 else ''})"
        why = ("no `Chrome-Look-OK:` trailer" if trailer is None else
               f"`Chrome-Look-OK: {words[:60]}` does not quote Leo (his name and his words in quotes)")
        found.append(f"{where}: changes the chrome layer's colour (sidebar, footer, titlebar) with {why}. The chrome "
                     "keeps its colour unless Leo asks: add `Chrome-Look-OK: Leo <date> \"<his words>\"`, or leave "
                     f"the chrome tokens and {CHROME_VECTORS} as they are.")
    return found


AST_GREP_JOB = "ast-grep (scripts/cmux-next/lint/ast-grep-rules)"
SWIFTFORMAT_JOB = "SwiftFormat --lint"
RUSTFMT_JOB = "rustfmt (cmux-tui)"
SWIFTLINT_JOB = "SwiftLint (syntax rules)"
# Every check gate() runs in its temp trees: a run whose CHECKS names none of them builds no tree.
TREE_CHECKS = frozenset({name for name, _cmd, _prefixes in SCANNERS} | {DEPS_CHECK, AST_GREP_JOB, SWIFTFORMAT_JOB,
                                                                        RUSTFMT_JOB, SWIFTLINT_JOB, CRASH_RATCHET_CHECK})
# The checks the pull request's fast-gates job runs with the same refusal (cmux_next_fast_gates.py: this gate with
# --base/--head, which runs no hook-only layer): the scanners, ast-grep and SwiftLint. A loaded host's hook leaves these
# to that job (--defer-ci-layers, deferred_ci_layers); every other check still runs in the hook.
CI_LAYER_CHECKS = frozenset({name for name, _cmd, _prefixes in SCANNERS} | {DEPS_CHECK, AST_GREP_JOB, SWIFTLINT_JOB})
# The pushed refs no pull request's CI judges before they land: a push to these runs every layer, loaded or not.
INTEGRATION_PUSH_REFS = ("refs/heads/feat-cmux-next", "refs/heads/main")
INTEGRATION_PUSH_PREFIXES = ("refs/heads/perf/",)
# What this run leaves to CI (main sets it from deferred_ci_layers; empty everywhere else, CI included).
DEFERRED_CHECKS: frozenset[str] = frozenset()


def deferred_ci_layers(pushed_lines: list[str]) -> frozenset[str]:
    """CI_LAYER_CHECKS when every pushed ref with commits is a branch a pull request's CI judges, else nothing.

    For a loaded host (the hook passes --defer-ci-layers at a load average of one runnable process per core or more).
    2026-11-22: cosmic-gray, Leo's own Mac that also hosts agents, sat at load 163-234 on 15 cores while he typed, with
    a gate starting every 7 s; the scanners, ast-grep and SwiftLint the hook ran there are the ones the PR's fast-gates
    job runs again with the same refusal. A push to feat-cmux-next, main or perf/* (no PR CI before it lands), a tag,
    or a line the gate cannot read keeps every layer."""
    refs = []
    for line in pushed_lines:
        parts = line.split()
        if len(parts) != 4:
            if line.strip():
                return frozenset()
            continue
        if set(parts[1]) == {"0"}:
            continue  # a delete sends no commits
        refs.append(parts[2])
    if not refs or any(not ref.startswith("refs/heads/") or ref in INTEGRATION_PUSH_REFS
                       or ref.startswith(INTEGRATION_PUSH_PREFIXES) for ref in refs):
        return frozenset()
    return CI_LAYER_CHECKS


# A push of only backup/* refs saves old work (the consolidate step pushes a checkout's branches to
# backup/<dir>[--<branch>] before its folder goes); no pull request is opened from them, and a PR made later is judged
# by its own CI. The code-quality layers (the scanners, ast-grep, SwiftFormat, SwiftLint, the crash and panic
# ratchets, the guardrails and their arch ratchet, the compile trailer) have nothing to guard there, and they refused
# saves of work that predates their rows (2026-11-28: backup/cmux-cg-composer, backup/cmux-cg-tower and
# backup/cmux-tp-mutedtokens.noindex, over arch-ratchet rows). The layers about what GitHub runs for any pushed branch
# with the repo's secrets (its workflows: they parse, each job is bounded, a reusable call stays within its caller's
# permissions) still judge them. Checkpoint `-wip` refs are not backups: the fleet opens draft PRs from them.
# The WIP net's backup of a checkout the gate refused is one (lane/backup/<branch>-<host>-wip, leo-workspace
# tools/wip_checkpoint.py backup_push): under lane/ because a lane VM's broker takes no other name, ending in -wip
# because no first-push draft is opened for such a ref (lane_gh_auto_draft.side_ref), and never the head of a PR.
# lane/cold-activation-865-next, 2026-11-28: the arch ratchet (CmuxNextApp +13 lines) refused every
# checkpoint of lane/cold-activation-865-next-wip from 02:00Z to 14:17Z, so 3 commits were only on that VM's disk 12 h.
BACKUP_PUSH_PREFIX = "refs/heads/backup/"
WIP_BACKUP_PREFIX, WIP_BACKUP_SUFFIX = "refs/heads/lane/backup/", "-wip"
BACKUP_PUSH_LAYERS = frozenset({"workflows", "job-bounds", "reusable-perms"})


def backup_only_push(pushed_lines: list[str]) -> bool:
    """True when every pushed ref with commits is under refs/heads/backup/ (BACKUP_PUSH_PREFIX) or is a WIP-net backup
    (refs/heads/lane/backup/<name>-wip); a line the gate cannot read, a push with no commits, or any other ref beside
    them is False (every layer runs)."""
    refs = []
    for line in pushed_lines:
        parts = line.split()
        if len(parts) != 4:
            if line.strip():
                return False
            continue
        if set(parts[1]) == {"0"}:
            continue  # a delete sends no commits
        refs.append(parts[2])
    return bool(refs) and all((ref.startswith(BACKUP_PUSH_PREFIX) and len(ref) > len(BACKUP_PUSH_PREFIX))
                              or (ref.startswith(WIP_BACKUP_PREFIX) and ref.endswith(WIP_BACKUP_SUFFIX)
                                  and len(ref) > len(WIP_BACKUP_PREFIX) + len(WIP_BACKUP_SUFFIX))
                              for ref in refs)


def gate(repo: Path, base: str, head: str, only: set[str] | None, timings: bool,
         trusted_scripts: Path | None = None, ack_rev: str | None = None,
         restrict: set[str] | None = None, swiftformat_layer: bool = False,
         highlights_layer: bool = False, checks: set[str] | None = None) -> list[tuple[str, list[str]]]:
    """[(check, new findings)] that head adds over base; the tree checks read only RESTRICT's files when given.

    CHECKS: run only the checks of these names (gate_own's runs over the ranges a merge does not own, which only take
    findings off the push's own run: a check that found nothing there has nothing to take off). None runs them all.

    SWIFTFORMAT_LAYER: run SwiftFormat (main() sets it for the local pre-push hook and a plain local run only), or
    when `--only` names swiftformat. HIGHLIGHTS_LAYER: validate the What's New highlights the push changes (set
    like SWIFTFORMAT_LAYER), or when `--only` names highlights."""
    with _diff_cache():
        return _gate(repo, base, head, only, timings, trusted_scripts, ack_rev, restrict,
                     swiftformat_layer, highlights_layer, checks)


def _gate(repo: Path, base: str, head: str, only: set[str] | None, timings: bool,
          trusted_scripts: Path | None = None, ack_rev: str | None = None,
          restrict: set[str] | None = None, swiftformat_layer: bool = False,
          highlights_layer: bool = False, checks: set[str] | None = None) -> list[tuple[str, list[str]]]:
    repo = absolute(repo)
    trusted_scripts = absolute(trusted_scripts) if trusted_scripts is not None else None

    def want(name: str) -> bool:
        return name not in DEFERRED_CHECKS and (checks is None or name in checks)

    reserved: list[tuple[str, list[str]]] = []
    if (only is None or "reserved" in only) and want(RESERVED_CHECK):
        # On a normal run (`only is None`), skip spawning the checker when neither its inputs nor its script changed.
        if only is not None or any(p in (RESERVED_LIST, RESERVED_SURFACES, RESERVED_SCRIPT)
                                   for p in diff_names(repo, base, head)):
            fresh = reserved_keys(repo, base, head, trusted_scripts)
            reserved = [(RESERVED_CHECK, fresh)] if fresh else []
    if (only is None or "ui-font" in only) and want(UI_FONT_CHECK):
        fresh = ui_font(repo, base, head, trusted_scripts)
        reserved += [(UI_FONT_CHECK, fresh)] if fresh else []
    if (only is None or "conflicts" in only) and want(CONFLICT_CHECK):
        markers = conflict_markers(repo, base, head)
        if markers:
            reserved.append((CONFLICT_CHECK, markers))
    # Every run, CI's too: git objects only, and only the manifests the range changes.
    if (only is None or "cargo-manifests" in only) and want(CARGO_MANIFEST_CHECK):
        unparsable = cargo_manifest_problems(repo, base, head, restrict)
        if unparsable:
            reserved.append((CARGO_MANIFEST_CHECK, unparsable))
    # Every run, CI's too: git objects only (<50 ms), catches check:design-tokens motion-literal failures pre-push.
    if (only is None or "webviews-motion-literals" in only) and want(WEBVIEWS_MOTION_LITERALS_CHECK):
        motion_literals = webviews_motion_literal_problems(repo, base, head, trusted_scripts, restrict)
        if motion_literals:
            reserved.append((WEBVIEWS_MOTION_LITERALS_CHECK, motion_literals))
    # Every run, CI's too: git objects only, under a second, and only when the range adds a file.
    if (only is None or "generated-files" in only) and want(GENERATED_CHECK):
        generated = new_generated_files(repo, base, head, trusted_scripts)
        if generated:
            reserved.append((GENERATED_CHECK, generated))
    # Local only (a hook run or a plain run): CI's generated drift job judges every pull request after the push.
    # Cheap: only when the push changes a committed generator's generator, inputs or outputs.
    if (highlights_layer if only is None else "generated-fresh" in only) and want(GENERATED_FRESH_CHECK):
        stale = generated_freshness(repo, base, head, trusted_scripts)
        if stale:
            reserved.append((GENERATED_FRESH_CHECK, stale))
    # Local only, like the highlights (the 2026-10-23 no-new-CI rule, since lifted): CI's "Lint every workflow" step (actionlint, on
    # every pull request and every feat-cmux-next and main push) is the backstop. Here it meets a direct commit first.
    if (highlights_layer if only is None else "workflows" in only) and want(WORKFLOW_CHECK):
        broken = workflow_problems(repo, base, head, restrict)
        if broken:
            reserved.append((WORKFLOW_CHECK, broken))
    # Local only, like the workflow parse (the 2026-10-23 no-new-CI rule, since lifted): ci-guards.yml runs the checker --advisory.
    if (highlights_layer if only is None else "single-host-fallbacks" in only) and restrict is None and want(FALLBACKS_CHECK):
        undeclared = single_host_fallback_problems(repo, base, head, trusted_scripts)
        if undeclared:
            reserved.append((FALLBACKS_CHECK, undeclared))
    # Local only, like SwiftFormat: CI's own --locked cargo steps stay the backstop. Not in gate_own's runs over the
    # ranges a merge does not own (RESTRICT): the check reads only the checkout, never those ranges' heads.
    if (highlights_layer if only is None else "cargo-lock" in only) and restrict is None and want(CARGO_LOCK_CHECK):
        drift = cargo_lock_drift(repo, base, head, trusted_scripts)
        if drift:
            reserved.append((CARGO_LOCK_CHECK, drift))
    # Local only (the 2026-10-23 no-new-CI rule, since lifted): git objects only, seconds, and only when a Cargo.lock changes.
    if (highlights_layer if only is None else "new-crate-versions" in only) and want(NEW_VERSIONS_CHECK):
        added = new_crate_versions(repo, base, head, trusted_scripts)
        if added:
            reserved.append((NEW_VERSIONS_CHECK, added))
    # Local only (the 2026-10-23 no-new-CI rule, since lifted): git objects only, keys only, and only when a settings file changes. Not
    # in gate_own's runs over the ranges a merge does not own (RESTRICT): this is not a debt check, so those runs have
    # nothing to take off. A merge push's own run already compares with the merged base's exports (#43022's shape).
    if (highlights_layer if only is None else "settings-export-keys" in only) and restrict is None and want(SETTINGS_KEYS_CHECK):
        drift = settings_export_keys(repo, base, head, trusted_scripts)
        if drift:
            reserved.append((SETTINGS_KEYS_CHECK, drift))
    # Local only, like SwiftFormat (the 2026-10-23 no-new-CI rule, since lifted).
    if (highlights_layer if only is None else "redefinitions" in only) and want(REDEFINITION_CHECK):
        redefined = test_redefinition_problems(repo, base, head, trusted_scripts, restrict)
        if redefined:
            reserved.append((REDEFINITION_CHECK, redefined))
    # Local only, like the workflow parse (the 2026-10-23 no-new-CI rule, since lifted): the fast gates' --advisory pass warns.
    if (highlights_layer if only is None else "port-drift" in only) and restrict is None and want(PORT_DRIFT_CHECK):
        drift = port_drift(repo, base, head, trusted_scripts)
        if drift:
            reserved.append((PORT_DRIFT_CHECK, drift))
    # Local only, like the workflow parse (the 2026-10-23 no-new-CI rule, since lifted): hq's NOW names a standing difference.
    if (highlights_layer if only is None else "main-twin" in only) and restrict is None and want(MAIN_TWIN_CHECK):
        drift = main_twin_drift(repo, base, head)
        if drift:
            reserved.append((MAIN_TWIN_CHECK, drift))
    # Local only, like the twin check (the 2026-10-23 no-new-CI rule, since lifted).
    if (highlights_layer if only is None else "job-bounds" in only) and restrict is None and want(JOB_BOUNDS_CHECK):
        unbounded = job_bounds_drift(repo, base, head)
        if unbounded:
            reserved.append((JOB_BOUNDS_CHECK, unbounded))
    # Local only, like the job-bounds check.
    if (highlights_layer if only is None else "reusable-perms" in only) and restrict is None and want(REUSABLE_PERMS_CHECK):
        rejected = reusable_perms_drift(repo, base, head)
        if rejected:
            reserved.append((REUSABLE_PERMS_CHECK, rejected))
    if (only is None or "sidebar" in only) and want(SIDEBAR_CHECK):
        owner = sidebar_owner(repo, base, head, ack_rev)
        if owner:
            reserved.append((SIDEBAR_CHECK, owner))
    if (only is None or "chrome" in only) and want(CHROME_CHECK):
        chrome = chrome_look(repo, base, head)
        if chrome:
            reserved.append((CHROME_CHECK, chrome))
    if (only is None or "freeze" in only) and want(FREEZE_CHECK):
        frozen = window_freezes(repo, base, head)
        if frozen:
            reserved.append((FREEZE_CHECK, frozen))
    if (only is None or "xcstrings" in only) and want(XCSTRINGS_CHECK):
        rewritten = xcstrings_rewrites(repo, base, head, trusted_scripts)
        if rewritten:
            reserved.append((XCSTRINGS_CHECK, rewritten))
    # Local only, like the Cargo.lock check: CI's Rust panic ratchet stays the backstop. Source text only, the
    # changed Rust files at HEAD, milliseconds.
    if (highlights_layer if only is None else "panic-allow" in only) and restrict is None and want(PANIC_ALLOW_CHECK):
        reasonless = panic_allow_reasons(repo, base, head, trusted_scripts)
        if reasonless:
            reserved.append((PANIC_ALLOW_CHECK, reasonless))
    if (only is None or "crash-allow" in only) and want(CRASH_ALLOW_CHECK):
        unreviewed = crash_allow_unreviewed(repo, base, head)
        if unreviewed:
            reserved.append((CRASH_ALLOW_CHECK, unreviewed))
    if (only is None or "process-scan-allow" in only) and want(PROCESS_SCAN_ALLOW_CHECK):
        unreviewed = process_scan_unreviewed(repo, base, head, trusted_scripts)
        if unreviewed:
            reserved.append((PROCESS_SCAN_ALLOW_CHECK, unreviewed))
    # Local only, like SwiftFormat (the 2026-10-23 no-new-CI rule, since lifted): CI's release-notary test stays the backstop.
    if (highlights_layer if only is None else "highlights" in only) and want(HIGHLIGHTS_CHECK):
        t0 = time.monotonic()
        bad = highlight_problems(repo, base, head, trusted_scripts, restrict)
        if timings:
            log(f"  {time.monotonic() - t0:5.2f}s  {HIGHLIGHTS_CHECK}")
        if bad:
            reserved.append((HIGHLIGHTS_CHECK, bad))
    # Local only, like the highlights (the 2026-10-23 no-new-CI rule, since lifted): NOW's whats_new count is the backstop.
    if (highlights_layer if only is None else "pictures" in only) and want(PICTURES_CHECK):
        missing = picture_problems(repo, base, head, restrict)
        if missing:
            reserved.append((PICTURES_CHECK, missing))
    # The git-only checks above need no trees: a run of only those (CI's sidebar sweep) stops here.
    if only is not None and not only & {"scanners", "ast-grep", "swiftformat", "swiftlint", "rustfmt", "crash-ratchet"}:
        return reserved
    # So does a run whose CHECKS name no tree check: it builds no tree (on 2026-11-21 a merge push's upstream run built
    # its dependency and surface material trees, about 13,000 and 10,000 files a side, for checks it never read).
    if checks is not None and not checks & TREE_CHECKS:
        return reserved
    # And a run whose tree layers were all left to CI (DEFERRED_CHECKS: a loaded host's hook) builds none either.
    if (DEFERRED_CHECKS >= CI_LAYER_CHECKS and only is not None
            and not only & {"swiftformat", "rustfmt", "crash-ratchet"}):
        return reserved
    changed = sorted(set(changed_files(repo, base, head)) | set(ratchet_row_files(repo, base, head)))
    deleted = deleted_package_swift(repo, base, head) if only is None or "scanners" in only else []
    if restrict is not None:
        changed = [p for p in changed if p in restrict]
        deleted = [p for p in deleted if p in restrict]
    # The checker lies outside SCOPES: a push that only drops IMPORT_BASELINE lines still needs the dependency check.
    dropped = dropped_baseline_pairs(repo, head, trusted_scripts) if only is None or "scanners" in only else ()
    # The surface materials manifest lies outside SCOPES too: a push that only edits it, or only deletes a file the
    # check judges (an entry then goes stale), still runs its check.
    materials_data = diff_names(repo, base, head, prefixes=(SURFACE_MATERIALS_DATA,))
    materials_data += [n for n in diff_names(repo, base, head, diff_filter="D", prefixes=SURFACE_MATERIALS_SOURCES)
                       if n.endswith((".swift", ".tsx"))]
    if not changed and not dropped and not deleted and not materials_data:
        return reserved
    swift = [p for p in changed if p.startswith(SWIFT_SCOPE) and p.endswith(".swift")]
    sources = [p for p in swift if p.startswith(PKG + "/Sources/")]
    # The push's renames ({new path: old path}): a moved file's findings are its old path's, not new ones.
    moved = baseline_moves(repo, base, head, trusted_scripts) if changed else {}
    started = time.monotonic()
    found: list[tuple[str, list[str]]] = list(reserved)
    with scratch_dir() as tmp:
        base_tree, head_tree = build_trees(repo, base, head, changed + deleted, absolute(Path(tmp)), trusted_scripts)
        # The tool rules and pins: on a hook run, only the installed reviewed copy's (head_tree/SCRIPTS is that copy);
        # a pin names a binary the gate downloads and runs, and its sha256 proves nothing when the same file names it.
        # An install without them refuses. A manual run reads the head's, else (a commit older than the gate) the
        # checkout's.
        if trusted_scripts is not None and not (trusted_scripts / "lint-tools.lock").is_file():
            raise CannotDecide(f"prepush-gate: {STALE_INSTALL} (it has no lint-tools.lock).")
        config_root = head_tree if (head_tree / SCRIPTS / "lint-tools.lock").is_file() else repo
        lint = config_root / SCRIPTS / "lint"
        lock = config_root / SCRIPTS / "lint-tools.lock"
        jobs: dict[str, tuple] = {}
        trees_for: dict[str, tuple[Path, Path]] = {}
        deps_whole, deps_targets = True, frozenset()
        has_package = (head_tree / MANIFEST).is_file()
        for name, cmd, prefixes in SCANNERS:
            script = next(Path(c) for c in fill(cmd, head_tree) if c.startswith(str(head_tree / SCRIPTS)))
            if not script.is_file():
                continue  # a commit older than this check
            if name == CRASH_SAFETY_CHECK and not (head_tree / APP_ENTRY).is_file():
                continue  # a main-based push: its crash rule is the crash ratchet below
            if not has_package and any("{pkg}" in c for c in cmd):
                continue  # a main-based push: no CmuxNext package for a {pkg} scanner to judge (PKG_SCANNERS)
            runs = any(p.startswith(prefixes) for p in changed) or (name == SURFACE_MATERIALS_CHECK and materials_data)
            if runs and (only is None or "scanners" in only) and want(name):
                jobs[name] = ("cmd", cmd)
        if VISIBLE_ONLY_CHECK in jobs and lock.is_file():
            # The scanner runs the pinned ast-grep the layer below runs (downloaded once, sha256 checked).
            os.environ["CMUX_AST_GREP"] = str(ensure_tool(lock, "ast-grep"))
        if (dropped or deleted) and DEPS_CHECK not in jobs and has_package and want(DEPS_CHECK):
            jobs[DEPS_CHECK] = ("cmd", next(cmd for name, cmd, _ in SCANNERS if name == DEPS_CHECK))
        if DEPS_CHECK in jobs and (MANIFEST in changed or dropped):
            # Each side's own Swift files, so a finding both sides have still cancels out. Its own list: `sources` is
            # ast-grep's, the changed production files only. Only the targets the push can judge differently.
            package, deps_whole, deps_targets = deps_check_files(repo, base, head, changed + deleted, dropped, trusted_scripts)
            # Not indexed: the check reads files, never ls-files, and indexing 9,000 files twice was most of the cost.
            trees_for[DEPS_CHECK] = build_trees(repo, base, head, package, absolute(Path(tmp)) / "deps", trusted_scripts,
                                                index=False)
        if SURFACE_MATERIALS_CHECK in jobs and (materials_data or SURFACE_MATERIALS_CHECKER in changed):
            # A manifest edit, source deletion/rename or checker change needs every file the check judges.
            # Plain edits to Swift/TSX files run on the shared sparse trees (which carry surface-materials.json
            # via CONTEXT): untouched manifest entries report identical stale lines on both sides and cancel out.
            judged = sorted({p for rev in (base, head) for prefix in SURFACE_MATERIALS_SOURCES
                             for p in ls_tree(repo, rev, prefix) if p.endswith((".swift", ".tsx"))}
                            | {p for rev in (base, head) for p in ls_tree(repo, rev, SURFACE_MATERIALS_DATA)})
            trees_for[SURFACE_MATERIALS_CHECK] = build_trees(repo, base, head, judged, absolute(Path(tmp)) / "materials",
                                                             trusted_scripts, index=False)
        if APPKIT_INIT_TRAPS_CHECK in jobs and APPKIT_INIT_TRAPS_CHECKER in changed:
            # A checker-only push needs every scanned Swift file on both sides (not only CONTEXT), so a
            # rule edit is judged against the whole AppKit source scope (the checker's SCAN_ROOTS).
            macos_swift = sorted({p for rev in (base, head)
                                  for root in ("Packages/macOS/", "Packages/Shared/", "Packages/iOS/")
                                  for p in ls_tree(repo, rev, root) if p.endswith(".swift")})
            trees_for[APPKIT_INIT_TRAPS_CHECK] = build_trees(repo, base, head, macos_swift,
                                                             absolute(Path(tmp)) / "appkit-init-traps",
                                                             trusted_scripts, index=False)
        if not lock.is_file():
            sources, swift = [], []  # a checkout older than the pinned tools: scanners only
        if sources and (only is None or "ast-grep" in only) and want(AST_GREP_JOB):
            jobs[AST_GREP_JOB] = ("fn", ast_grep, ensure_tool(lock, "ast-grep"),
                                                                       lint / "sgconfig.yml", sources)
        # Local only (lead 2026-10-27): CI and the merge-time gates (fast gates, car guards: --base/--head; pushes:
        # --commits) never refused a SwiftFormat finding, and must not start to (lead 2026-10-27; the
        # 2026-10-23 no-new-CI rule it cited was lifted 2026-11-18, and changing this is a separate decision).
        if swift and (swiftformat_layer if only is None else "swiftformat" in only) and want(SWIFTFORMAT_JOB):
            jobs[SWIFTFORMAT_JOB] = ("fn", swiftformat, ensure_tool(lock, "swiftformat"),
                                          lint / "swiftformat.conf", swift)
        # Local only, like SwiftFormat (lead 2026-11-05: PRs merge before CI's fmt check ends; no new CI gate, a 2026-10-23 rule since lifted).
        rust = [p for p in changed if p.startswith(RUST_SCOPE) and p.endswith(".rs")]
        if rust and (swiftformat_layer if only is None else "rustfmt" in only) and want(RUSTFMT_JOB):
            rust_root = rust_workspace_root(repo, head, absolute(Path(tmp)))
            jobs[RUSTFMT_JOB] = ("fn", rustfmt, rust_root, rust_root / RUST_SCOPE / "rustfmt.toml", rust)
        if swift and (only is None or "swiftlint" in only) and want(SWIFTLINT_JOB):
            jobs[SWIFTLINT_JOB] = ("fn", swiftlint, ensure_tool(lock, "swiftlint"),
                                                lint / "swiftlint.yml", swift)

        def side(job, tree, is_base=False):
            t0 = time.monotonic()
            tree = absolute(tree)
            if job[0] == "cmd":
                code, out = run(fill(job[1], tree), tree)
            else:
                _, fn, binary, config, files = job
                if is_base:
                    # A moved file's old path, so its findings there key the head's in the new path (new_records).
                    files = [*files, *(moved[p] for p in files if p in moved)]
                out = fn(absolute(binary), absolute(config), tree, files)
                code = 1 if out else 0
            return code, out, time.monotonic() - t0

        crates = [p for p in changed if p.startswith(RUST_CRATES) and p.endswith(".rs")]
        crash_layer = (bool(crates) and (highlights_layer if only is None else "crash-ratchet" in only)
                       and want(CRASH_RATCHET_CHECK))
        with concurrent.futures.ThreadPoolExecutor(max_workers=side_workers()) as pool:
            futures = {(name, i): pool.submit(side, job, tree, i == 0)
                       for name, job in jobs.items()
                       for i, tree in enumerate(trees_for.get(name, (base_tree, head_tree)))}
            prepared = (pool.submit(prepare_crash_ratchet, repo, base, head, head_tree, trusted_scripts, absolute(Path(tmp)))
                        if crash_layer else None)
            for name in jobs:
                name_base, name_head = trees_for.get(name, (base_tree, head_tree))
                base_code, base_out, base_s = futures[(name, 0)].result()
                head_code, head_out, head_s = futures[(name, 1)].result()
                if name == SPAWN_OWNER_CHECK and head_code == 1 and crates:
                    # A sparse tree can omit the unchanged #[cfg(test)] declaration of a reported
                    # spawn, including a #[path] in a sibling module. Confirm the finding with each
                    # affected crate's actual module declarations on both sides.
                    roots = sorted({"/".join(path.split("/", 3)[:3]) for path in crates})
                    sources = sorted({path for rev in (base, head) for root in roots
                                      for path in ls_tree(repo, rev, root) if path.endswith(".rs")})
                    name_base, name_head = build_trees(repo, base, head, sources, absolute(Path(tmp)) / "spawn-owner",
                                                       trusted_scripts, index=False)
                    sides = [pool.submit(side, jobs[name], tree) for tree in (name_base, name_head)]
                    base_code, base_out, base_elapsed = sides[0].result()
                    head_code, head_out, head_elapsed = sides[1].result()
                    base_s += base_elapsed
                    head_s += head_elapsed
                if timings:
                    log(f"  {max(base_s, head_s):5.2f}s  {name}")
                if BROKEN.search(head_out):
                    log(f"prepush-gate: WARNING: {name} did not run cleanly in the push's tree; CI still runs it:\n"
                        + "\n".join(head_out.splitlines()[-5:]))
                if os.environ.get("CMUX_PREPUSH_GATE_DEBUG"):
                    log(f"--- {name} (head exit {head_code})\n{head_out}")
                # One rule for every scanner, before any subtraction (Codex on #40880): a run outside the scanner's
                # verdict codes, a signal, a crash or a timeout is no verdict. At the head it refuses; at the base it
                # subtracts nothing, here or in the dependency check's stale-line diff.
                codes = SCANNER_VERDICT_CODES.get(name, DEFAULT_VERDICT_CODES) if jobs[name][0] == "cmd" else None
                stopped = no_verdict(head_code, head_out, codes)
                base_stopped = no_verdict(base_code, base_out, codes)
                if stopped:
                    found.append((name, [NoVerdict(f"{name} {stopped} at the pushed head instead of judging it, so the "
                                                   f"push is refused: "
                                                   f"{' '.join(head_out.strip().splitlines()[-2:])[:300]}",
                                                   outside_cause(stopped, base_stopped))]))
                    continue
                if base_stopped:
                    base_out = ""
                if name == DEPS_CHECK:
                    head_out, head_code = deps_findings(repo, base, head, base_out, head_out, head_code,
                                                        manifest_trees=name in trees_for,
                                                        full_package=name in trees_for and deps_whole, whole_targets=deps_targets,
                                                        cmd=jobs[name][1],
                                                        work=absolute(Path(tmp)) / "deps-head", trusted_scripts=trusted_scripts)
                if head_code == 0:
                    continue  # passing on the head: what it prints is a warning tier, as in CI
                fresh = new_records(base_out, head_out, name_base, name_head, moved)
                if fresh:
                    found.append((name, fresh))
        # Its scan after the scanners: it adds files to the trees (the modules that declare a changed file, deleted
        # files). Its git reads ran next to them.
        if prepared is not None:
            ready = prepared.result()
            t0 = time.monotonic()
            fresh = crash_ratchet_findings(repo, base, head, base_tree, head_tree, crates, ready)
            if timings:
                log(f"  {time.monotonic() - t0:5.2f}s  {CRASH_RATCHET_CHECK} (after the scanners; its git reads, "
                    f"{ready[3]:.2f}s, ran next to them)")
            if fresh:
                found.append((CRASH_RATCHET_CHECK, fresh))
    if timings:
        log(f"prepush-gate: {len(changed)} changed file(s), {time.monotonic() - started:.1f}s")
    return found


COMPILE_REMOTE = re.compile(r"github\.com[:/]+manaflow-ai/cmux(\.git)?/?$")
COMPILE_REF = "refs/heads/feat-cmux-next"


def compile_ranges(repo: Path, pushed_lines: list[str], push_range=None,
                   remote: str | None = "origin") -> list[tuple[str, str]]:
    """The pushed ranges the compile trailer rule applies to: those that update manaflow-ai/cmux's feat-cmux-next (the
    hook passes the remote's URL in CMUX_PREPUSH_REMOTE_URL), as (base, head) of the push's own commits
    (PUSH_RANGE.pushed_ranges over REMOTE; PUSH_RANGE is the push_range.py next to this file when None; a merge's base
    is the merged upstream). A row whose own range cannot be told is left out: main() refuses the push for it. A side
    branch is where an agent pushes a commit to compile it (cmux-ci compile-check needs it pushed), so a side-branch
    push needs no trailer."""
    if not COMPILE_REMOTE.search(os.environ.get("CMUX_PREPUSH_REMOTE_URL", "")):
        return []
    lines = [line for line in pushed_lines if len(line.split()) == 4 and line.split()[2] == COMPILE_REF]
    if not lines:
        return []
    push_range = push_range or load_push_range(repo, Path(__file__).resolve().parent)
    ranges, _errors = push_range.pushed_ranges(repo, lines, remote)
    return [(own.base, own.head) for own in ranges]


def compile_trailer(repo: Path, ranges: list[tuple[str, str]], trusted_scripts: Path | None) -> bool:
    """The compile trailer rule (compile_trailer.py, lead 2026-10-24): a push that changes Swift names a passing compile
    job (`Compiled: <cmux-ci job id>`) of its Swift. Local only (like the guardrails), from the installed copy for the
    hook; any error or a controller that does not answer in 5 s lets the push through with a loud
    `!!! COMPILE TRAILER NOT CHECKED` line naming the reason. True: refused."""
    script = (trusted_scripts / "compile_trailer.py") if trusted_scripts else (repo / SCRIPTS / "compile_trailer.py")
    if not ranges or not script.is_file():
        return False
    try:
        spec = importlib.util.spec_from_file_location("cmux_next_compile_trailer", script)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        refused, lines = module.check(repo, ranges)
    except Exception as error:  # noqa: BLE001 - fail open: a bug here must not block every push
        log(f"!!! COMPILE TRAILER NOT CHECKED: compile_trailer.py failed ({type(error).__name__}: {error}). The push "
            "goes through UNCHECKED; the tip may not build. Say so in your report. !!!")
        return False
    for line in lines:
        log(line)
    return bool(refused)


def finding_key(record: str) -> str:
    """What gate_own matches a finding by: a scanner's normalized key, else (a git-only check) its text."""
    return getattr(record, "key", record)


def gate_own(repo: Path, own, only: set[str] | None, timings: bool,
             trusted_scripts: Path | None = None, swiftformat_layer: bool = False,
             highlights_layer: bool = False) -> list[tuple[str, list[str]]]:
    """[(check, findings)] the push's own range OWN (push_range.OwnRange) adds.

    gate() over own.base..own.head; for a merge (own.before), less what gate() finds over each range the push
    does not own (push_range.less): the old remote head's delta over the upstream it started from. Findings are
    matched by finding_key (a scanner's by file, rule and source text with no line or count numbers; a git-only
    check's by its text). Those runs read only the files the push's own range changes (a finding elsewhere
    cannot take one off), so a merge costs the branch's delta, never the files upstream changed. A scanner whose
    text depends on other files in its tree can word one finding differently in the two runs; it is then not
    taken off and refuses (fails closed). A record without a file location in a check that also printed located
    ones describes them (`check-crash-safety: 1 violation(s)`): it is kept only when one of that check's located
    findings is."""
    if own.base == own.head:
        return []  # every pushed commit is already on the remote: the push adds nothing to judge
    with _diff_cache():
        found = gate(repo, own.base, own.head, only, timings, trusted_scripts, swiftformat_layer=swiftformat_layer,
                     highlights_layer=highlights_layer)
        if not own.before or not found:
            return found
        # Every path the own range changes, added or deleted, in any folder: each restricted layer keeps only its own
        # files from it. A list cut to SCOPES left tests/ and .github/ out, so the upstream runs of the redefinition and
        # workflow layers read nothing, subtracted nothing, and blamed the push for upstream's debt (#41818 review, F1).
        changed = set(diff_names(repo, own.base, own.head))
        # Only the checks the own run found something in (CHECKS): no other check's findings are read below, and on
        # 2026-11-21 the upstream run's other checks (whole-package trees among them) cost 293 s of a 798 s merge push.
        wanted = {name for name, _ in found}
        before = [dict(gate(repo, b, a, only, timings, trusted_scripts, restrict=changed, swiftformat_layer=swiftformat_layer,
                            highlights_layer=highlights_layer, checks=wanted))
                  for b, a in own.before]
        push_range = sys.modules[PUSH_RANGE_MODULE]
        kept = []
        for name, fresh in found:
            # A run of the check that gave no verdict over an upstream range takes nothing off: what it printed is not
            # its findings. A NoVerdict of the push's own range is never taken off (its key matches nothing).
            sides = [run.get(name, []) for run in before]
            mine = push_range.less(fresh, [[] if any(isinstance(r, NoVerdict) for r in side) else side for side in sides],
                                   key=finding_key)
            if (any(LOCATION.search(r) for r in fresh) and not any(LOCATION.search(r) for r in mine)
                    and not any(isinstance(r, NoVerdict) for r in mine)):
                mine = []
            if mine:
                kept.append((name, mine))
        return kept


CHECKS_IN_USE = ".in-use"


def claim_trusted_scripts(link: Path):
    """(the checks copy LINK points at, an open handle that holds it in use until this process exits).

    install-git-hooks.sh removes a copy only when it can take an exclusive flock on the copy's .in-use, and
    renames it away first while holding that lock; this takes a shared one. A copy removed between resolving
    the link and taking the lock is seen (open fails, or the file has no link left) and the link resolved
    again: a link only ever moves to a newer copy. A copy without .in-use is from an install before the lock
    (handle None), as is a link that points at nothing (the caller refuses it).
    """
    target = link.resolve()
    while True:
        try:
            handle = open(target / CHECKS_IN_USE, "rb")
        except FileNotFoundError:
            again = link.resolve()
            if again == target:
                return target, None
            target = again
            continue
        fcntl.flock(handle, fcntl.LOCK_SH)
        if os.fstat(handle.fileno()).st_nlink > 0:
            return target, handle
        handle.close()
        target = link.resolve()


def load_guardrails(repo: Path, trusted_scripts: Path | None):
    """The guardrails module: the installed reviewed copy for the hook, else this checkout's."""
    script = (trusted_scripts / "guardrails.py") if trusted_scripts else (repo / SCRIPTS / "guardrails.py")
    if not script.is_file():
        return None
    spec = importlib.util.spec_from_file_location("cmux_next_guardrails", script)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # dataclasses resolve their module through sys.modules
    spec.loader.exec_module(module)
    return module


def start_guardrails(repo: Path, ranges: list, trusted_scripts: Path | None):
    """(module, ratchet, error): guardrails.py loaded, and its arch ratchet started on a thread at once.

    The ratchet runs next to the scanners, so the push pays what is left of it when the gate reaches the
    guardrails (its cost is the Swift files it reads and analyzes; guardrails.Ratchet). A load error is
    reported there (fail open).
    """
    try:
        module = load_guardrails(repo, trusted_scripts)
        if module is None:
            return None, None, ("guardrails.py is not installed; rerun scripts/install-git-hooks.sh"
                                if trusted_scripts else None)
        start = getattr(module, "start_ratchet", None)
        return module, (start(repo, ranges) if start is not None else None), None
    except (Exception, SystemExit) as error:  # SystemExit: guardrails.git() exits on a failed git call
        return None, None, (f"WARNING: guardrails.py failed ({type(error).__name__}: {error}); not applied to this "
                            "push. Tell the Performance Lead (PL-guardrails) with this line.")


def guardrails(repo: Path, ranges: list, started) -> bool:
    """Print the guardrail warnings and refusals (line rules and arch ratchet) for RANGES; True when they refuse.

    STARTED is start_guardrails()'s result. The rules are advisory debt checks in every agent's hook: a bug in
    one rule turns off only that rule (guardrails.check warns and runs the rest); a bug outside the rules (a
    failed load or git call, a parse edge) prints a warning and lets the push through instead of blocking
    every push with a traceback. RANGES are the gate's push_range.OwnRange values, so the guardrails judge the
    same own commits as the scanners: what a push only brings in from origin/feat-cmux-next (a merge of it, or a
    rebase onto it and a force push) never counts, because CI never runs these rules and that base can carry
    debt.
    """
    module, ratchet, error = started
    if error:
        log(f"prepush-gate: {error}")
        return False
    if module is None:
        return False
    try:
        return bool(module.run_push(repo, ranges, ratchet))
    except (Exception, SystemExit) as error:  # SystemExit: guardrails.git() exits on a failed git call
        log(f"prepush-gate: WARNING: guardrails.py failed ({type(error).__name__}: {error}); not applied to "
            "this push. Tell the Performance Lead (PL-guardrails) with this line.")
        return False


# The perf cron's unit tests (scripts/cmux-next/perf-cron.py) never run on CI (Lawrence 2026-10-23: no new CI tests, lifted 2026-11-18;
# the owner runs them), and the hook never runs them either: they are the push's own code. When a push changes the
# cron or its tests, the gate names them and the command to run them (perf_cron_tests).
PERF_CRON_PATHS = ("scripts/cmux-next/perf-cron", "scripts/cmux-next/tests/test_perf_cron")


def perf_cron_tests(repo: Path, ranges: list) -> None:
    """Name the perf cron's unit tests when a pushed head's own changes touch the perf cron; never run them.

    They are that head's own code, and the hook never runs code the push controls (docs/contributor-verification.md,
    trust boundary: a pushed branch may be a contributor's). Running the reviewed copy of the tests would still import
    the pushed perf-cron.py. CI does not run them either (the 2026-10-23 no-new-CI rule, since lifted), so the person runs them on code they
    trust, with the command printed here. RANGES are push_range.OwnRange values: a path counts when it changes over
    the base and since the head of every range the push does not own. Never refuses the push."""
    for own in ranges:
        head = own.head
        try:
            # changed_files keeps only the app's source scopes; the cron is under scripts/.
            changed = [set(diff_names(repo, base, head))
                       for base in [own.base, *(a for _, a in own.before)]]
        except (Exception, SystemExit) as error:  # SystemExit: git() exits on a failed git call
            log(f"prepush-gate: WARNING: could not tell whether {head[:12]} changes the perf cron "
                f"({type(error).__name__}: {error}).")
            continue
        touched = sorted(p for p in set.intersection(*changed) if p.startswith(PERF_CRON_PATHS))
        if touched:
            log(f"prepush-gate: {head[:12]} changes the perf cron ({', '.join(touched[:3])}"
                f"{' ...' if len(touched) > 3 else ''}). The hook does not run its unit tests: they are this push's own "
                "code. Run them yourself on code you trust: python3 -I -m unittest discover -s scripts/cmux-next/tests "
                "-p 'test_perf_cron*.py'.")


# God files at push time (warns, never refuses). CI's god-file steps (check-no-godfiles.sh, warn-only since Lawrence
# 2026-10-10) run only in the full-ci `cmux-next checks` job, so a file a push grew past its budget showed up there,
# after the PR's tests, and the move commit paid a second CI round. 2026-11-28, Aziz's sidebar PRs (cmux#64304,
# cmux#64305): SidebarListView+Layout.swift (750), SidebarListView.swift (547) and GroupHeaderRowView.swift (830 to
# 855) were flagged at 18:49, moved at 19:27 and CI ran again until 20:02 and 20:26: about 1 h 20 min per PR that
# this line, printed at the push, saves (Leo 2026-11-29: "i felt like aziz was taking too long in his own
# verification loops"). The hook never runs code the push controls, so this counts lines from git objects itself
# rather than run the pushed check-no-godfiles.sh: each changed file's line count (wc -l) against its file budget
# (the script's limits: Swift 400, Swift tests 600, Rust 1000, Rust tests 1500) or its godfile-baseline.tsv row at
# the base. A file over that allowance that the push grew (or added) is named; one it left alone or shrank is not.
# Swift god types and Rust function counts stay CI's (they span files or need a parser).
GOD_FILE_PATH = re.compile(r"^(?:Packages/macOS/CmuxNext/(?:Sources|Tests)/.+\.swift|cmux-tui/.+\.rs)$")
GOD_FILE_BASELINE = "scripts/cmux-next/godfile-baseline.tsv"
GOD_FILE_SLACK_PCT = 20  # CI's GODFILES_WARN_SLACK: past budget + 20% CI's step reports a failure (shown as a warning)
GOD_FILE_SHOWN = 8


def god_file_budget(path: str) -> int:
    """check-no-godfiles.sh's line limit for PATH (a GOD_FILE_PATH match)."""
    if path.endswith(".swift"):
        return 600 if "/Tests/" in path else 400
    if re.search(r"/(tests|benches|examples)/", path) or re.search(r"(^|/|_)tests\.rs$", path):
        return 1500
    return 1000


def _blob_lines(repo: Path, rev: str, paths: list[str]) -> dict[str, int | None]:
    """wc -l of each REV:PATH (None: no such blob), from one `git cat-file --batch` stream."""
    if not paths:
        return {}
    proc = run_fed(["git", "-C", str(absolute(repo)), "cat-file", "--batch"],
                   "".join(f"{rev}:{p}\n" for p in paths).encode(), capture_output=True, timeout=60)
    out, at, found = proc.stdout, 0, {}
    for path in paths:
        end = out.index(b"\n", at)
        header = out[at:end].split()
        at = end + 1
        if len(header) != 3 or header[1] != b"blob":
            found[path] = None
            continue
        size = int(header[2])
        found[path] = out[at:at + size].count(b"\n")
        at += size + 1
    return found


def god_file_rows(repo: Path, base: str, head: str, paths: list[str]) -> list[str]:
    """One line per PATH that HEAD has over its allowance and longer than BASE has it (or new)."""
    paths = sorted(p for p in paths if GOD_FILE_PATH.match(p))
    if not paths:
        return []
    allowed: dict[str, int] = {}
    raw = git(repo, "cat-file", "-p", f"{base}:{GOD_FILE_BASELINE}", check=False).decode(errors="replace")
    for row in raw.splitlines():
        cells = row.split("\t")
        if len(cells) >= 3 and cells[0] == "rust-file" and cells[2].isdigit():
            allowed[cells[1]] = int(cells[2])
    before, after = _blob_lines(repo, base, paths), _blob_lines(repo, head, paths)
    rows = []
    for path in paths:
        now, was = after.get(path), before.get(path)
        budget = god_file_budget(path)
        allowance = max(budget, allowed.get(path, 0))
        if now is None or now <= allowance or (was is not None and now <= was):
            continue
        ceiling = allowance + budget * GOD_FILE_SLACK_PCT // 100
        grew = "new" if was is None else f"{was} -> {now}"
        tier = "past CI's hard ceiling" if now > ceiling else "ratchet debt on CI"
        rows.append(f"{path}: {now} lines ({grew}; allowance {allowance}, {tier} {ceiling})")
    return rows


def god_file_warning(repo: Path, ranges: list) -> list[str]:
    """Name the files each pushed head grew past check-no-godfiles.sh's line budget; never refuses. Returns the rows."""
    rows: list[str] = []
    for own in ranges:
        try:
            changed = [set(diff_names(repo, b, a, diff_filter="AM"))
                       for b, a in [(own.base, own.head), *own.before]]
            found = god_file_rows(repo, own.base, own.head, sorted(set.intersection(*changed)))
        except (Exception, SystemExit) as error:  # SystemExit: git() exits on a failed git call
            log(f"prepush-gate: WARNING: god-file line check skipped for {own.head[:12]} ({type(error).__name__}: {error}).")
            continue
        if not found:
            continue
        rows += found
        log(f"prepush-gate: WARNING (never refuses): {own.head[:12]} grows {len(found)} file(s) past the god-file line "
            "budget; the full-ci `cmux-next checks` job flags them (check-no-godfiles.sh), and moving code out after "
            "that costs another CI round. Split now, before the PR's tests run:")
        for row in found[:GOD_FILE_SHOWN]:
            log(f"  {row}")
        if len(found) > GOD_FILE_SHOWN:
            log(f"  ... and {len(found) - GOD_FILE_SHOWN} more")
        log("  Check a change by hand: bash scripts/cmux-next/check-no-godfiles.sh --base origin/feat-cmux-next --file PATH")
    return rows


# guardrails.py loads count-swift-code-lines.py (CI's lexer) from the installed copy: an old one counts
# source lines unlike CI's check-app-size.sh. push_range.py decides which commits are the push's own, for the
# gate, guardrails.py and arch-ratchet.py alike. The arch_rules/*.py modules are compared as a folder
# (_stale_rules), so a rule module added upstream needs no entry here.
TRUSTED_COPIES = ("prepush-gate.py", "guardrails.py", "count-swift-code-lines.py", "arch-ratchet.py", "arch_counts.py",
                  "push_range.py", "git_batch.py")
RULES_SUBDIR = "arch_rules"


def _blob_id(data: bytes, hex_len: int) -> str:
    """The git object id of a blob with DATA (sha1, or sha256 in a sha256 repository)."""
    digest = hashlib.sha256 if hex_len == 64 else hashlib.sha1
    return digest(b"blob %d\0" % len(data) + data).hexdigest()


def _stale_rules(tree: bytes, hex_len: int, installed: Path) -> list[str]:
    """The arch_rules/*.py files whose installed copy differs from TREE's (a raw git tree object)."""
    want: dict[str, str] = {}
    raw_len = hex_len // 2
    i = 0
    while i < len(tree):
        nul = tree.find(b"\0", i)
        if nul < 0:
            break
        mode, _, name = tree[i:nul].partition(b" ")
        oid = tree[nul + 1:nul + 1 + raw_len].hex()
        i = nul + 1 + raw_len
        if mode.startswith(b"100") and name.endswith(b".py"):
            want[name.decode(errors="replace")] = oid
    have = {p.name: p for p in installed.glob("*.py")} if installed.is_dir() else {}
    stale = [f"{RULES_SUBDIR}/{n}" for n, oid in sorted(want.items())
             if n not in have or _blob_id(have[n].read_bytes(), hex_len) != oid]
    stale += [f"{RULES_SUBDIR}/{n} (removed upstream)" for n in sorted(set(have) - set(want))]
    return stale


def stale_hook_warning(repo: Path, trusted_scripts: Path) -> None:
    """Warn when the installed checker copies differ from origin/feat-cmux-next's (a rebase never refreshes them).

    The copies: TRUSTED_COPIES and every arch_rules/*.py module (a rule the install missed never runs).
    """
    for ref in DEFAULT_BASE_REFS:
        if not rev_ok(repo, ref):
            continue
        stale = []
        # One `git cat-file --batch` for every copy and the arch_rules tree (a `git show` each cost a process).
        names = [f"{SCRIPTS}/{name}" for name in TRUSTED_COPIES] + [f"{SCRIPTS}/{RULES_SUBDIR}"]
        batch = "".join(f"{ref}:{name}\n" for name in names).encode()
        out = git_batch.run(repo, ["cat-file", "--batch"], batch).stdout
        i = 0
        for index, name in enumerate(names):
            nl = out.find(b"\n", i)
            if nl < 0:
                break
            header = out[i:nl].split()
            i = nl + 1
            if len(header) < 3 or header[1] not in (b"blob", b"tree"):
                continue
            size = parse_tool_int(header[2].decode(errors="replace"), "git cat-file size")
            theirs = out[i:i + size]
            i += size + 1
            if header[1] == b"tree":
                stale += _stale_rules(theirs, len(header[0]), trusted_scripts / RULES_SUBDIR)
                continue
            mine = trusted_scripts / TRUSTED_COPIES[index]
            if not mine.is_file() or mine.read_bytes() != theirs:
                stale.append(TRUSTED_COPIES[index])
        # The pre-push hook itself (it passes the remote's URL to the compile trailer rule, 7ea27860336): the
        # installed hook sits next to the checks folder.
        hook = trusted_scripts.parent / "pre-push"
        tracked = subprocess.run(["git", "-C", str(repo), "show", f"{ref}:scripts/git-hooks/pre-push"], capture_output=True)
        if tracked.returncode == 0 and hook.is_file() and hook.read_bytes() != tracked.stdout:
            stale.append("pre-push (the hook)")
        if stale:
            shown = ref.removeprefix("refs/remotes/")
            log(f"prepush-gate: WARNING: this clone's installed hook copy of {', '.join(stale)} is not {shown}'s, so "
                f"its rules may be old: run scripts/install-git-hooks.sh from a checkout at {shown} (rebase and fetch do "
                "not).")
        return


def print_findings(found: list[tuple[str, list[str]]], header: str) -> None:
    print(header)
    for name, fresh in found:
        print(f"  {name}:")
        for record in fresh:
            for line in record.splitlines():
                print(f"    {line}")


HOW_TO_FIX = """\
Fix them before pushing (AGENTS.md, "Before every push"): background APIs instead of blocking calls,
typed errors instead of try!, TypeScale/Typography fonts, CmuxDialogSpec / CmuxDialogActionButton for
dialogs, translucent theme tints on glass. A reviewed escape comment (`// concurrency-allow: <why>`,
`// crash-allow: <why>`, `dialog-keys-exempt: <why>`, `// glass-opaque-allow: <why>`) is allowed only when the code is provably safe.
Never --no-verify: CI names every commit that adds a violation (step "Pushed commits add no violations")."""


# ---------------------------------------------------------------- advisory (CI: named, never a gate)

# The pull request's fast gates pass --advisory (scripts/ci/cmux_next_fast_gates.py, its existing "prepush gate").
# The five layers below never run on CI otherwise, so a push that skipped the hook landed what they would have
# refused and nobody saw it. Here they run on the same range and each finding is a `::warning file=,line=` annotation
# plus a row in the step summary. They never change the exit code: the step passes or fails exactly as it did
# without them. It was built advisory under the 2026-10-23 "no new CI" rule (lifted 2026-11-18): no gate, no job
# and no step, as fleet-test-compile.yml is ("It gates nothing"). The hook stays the gate.
ADVISORY_ARCH = "arch ratchet"
ADVISORY_GUARDRAILS = "guardrails line rules"
ADVISORY_SWIFTFORMAT = "SwiftFormat"
ADVISORY_PICTURES = "What's New pictures"
ADVISORY_PORT_DRIFT = "port drift"
ADVISORY_LAYERS = (ADVISORY_ARCH, ADVISORY_GUARDRAILS, ADVISORY_SWIFTFORMAT, ADVISORY_PICTURES, ADVISORY_PORT_DRIFT)
# The whole advisory pass, in its own process group (advisory_supervise): past it the group is killed and one
# "timed out" warning is printed. CMUX_PREPUSH_ADVISORY_SECONDS sets it (a test's short deadline); it skips nothing.
ADVISORY_SECONDS = 240.0
ADVISORY_SECONDS_ENV = "CMUX_PREPUSH_ADVISORY_SECONDS"
ADVISORY_ANNOTATIONS = 50  # GitHub shows at most this many annotations of a job; the summary has every count
# A site under an arch ratchet refusal: `  path:line: text` (a count row) or `  path: text` (an escape site).
ARCH_SITE = re.compile(r"^\s+(?P<path>[\w.+@/-]+\.\w+)(?::(?P<line>\d+))?: (?P<text>.*)$")


class AdvisoryFinding:
    __slots__ = ("layer", "path", "line", "title", "message")

    def __init__(self, layer: str, path: str | None, line: int | None, title: str, message: str) -> None:
        self.layer, self.path, self.line, self.title, self.message = layer, path, line, title, message


def _workflow_data(text: str) -> str:
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def _workflow_property(text: str) -> str:
    return _workflow_data(text).replace(":", "%3A").replace(",", "%2C")


def advisory_annotation(finding: AdvisoryFinding) -> str:
    """The `::warning` workflow command for FINDING: file and line when it has them, the layer in its title."""
    props = []
    if finding.path:
        props.append(f"file={_workflow_property(finding.path)}")
        if finding.line:
            props.append(f"line={finding.line}")
    props.append(f"title={_workflow_property(f'prepush advisory ({finding.layer}) {finding.title}')}")
    return f"::warning {','.join(props)}::{_workflow_data(finding.message)}"


def _repo_path(repo: Path, path: str) -> str:
    """PATH as a repository path (an annotation's file=): as given, or under the package when it is relative to it."""
    for prefix in ("", PKG + "/", PKG + "/Sources/"):
        if (repo / (prefix + path)).exists():
            return prefix + path
    return path


def _load_script(repo: Path, name: str, filename: str):
    script = repo / SCRIPTS / filename
    spec = importlib.util.spec_from_file_location(name, script)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # dataclasses resolve their module through sys.modules
    spec.loader.exec_module(module)
    return module


# An arch ratchet note that says part of the push was not judged (a rule module or the ratchet failed, a row's map did
# not parse): the layer is incomplete, never clean.
ARCH_DIAGNOSTIC = re.compile(r"^arch-ratchet: (WARNING: |.*\bnot judged\b)")


def advisory_arch(repo: Path, ranges: list) -> tuple[list[AdvisoryFinding], list[str]]:
    """(findings, diagnostics): the arch ratchet's refusals for RANGES, one finding per named site (or one for a
    refusal that names none), and its notes that say something was not judged."""
    module = _load_script(repo, "cmux_next_arch_ratchet", "arch-ratchet.py")
    refusals, notes = module.push_refusals(repo, ranges)
    diagnostics = [str(note) for note in notes if ARCH_DIAGNOSTIC.match(str(note))]
    found = []
    for row, text in refusals:
        lines = text.splitlines()
        title = re.sub(r"^arch-ratchet: ", "", lines[0]).strip() if lines else f"[{row}]"
        sites = [m for m in (ARCH_SITE.match(line) for line in lines[1:]) if m]
        for m in sites:
            found.append(AdvisoryFinding(ADVISORY_ARCH, _repo_path(repo, m.group("path")),
                                         parse_tool_int(m.group("line"), "arch advisory line") if m.group("line") else None,
                                         f"[{row}]",
                                         f"{title}: {m.group('text').strip()}"))
        if not sites:
            found.append(AdvisoryFinding(ADVISORY_ARCH, None, None, f"[{row}]", text))
    return found, diagnostics


def advisory_guardrails(repo: Path, ranges: list) -> tuple[list[AdvisoryFinding], list[str]]:
    """(findings, diagnostics): guardrails.py's line rules (and its Ghostty pin) for RANGES, one finding per refused
    line, and check_own's own failure warnings (kind "guardrails": a rule that raised and was not applied)."""
    module = load_guardrails(repo, None)
    if module is None:
        raise RuntimeError(f"{SCRIPTS}/guardrails.py is missing")
    found, diagnostics = [], []
    for own in module.load_push_range().as_own_ranges(repo, ranges):
        refusals, warnings = module.check_own(repo, own.base, own.head, own.before)
        diagnostics += [text for kind, text in warnings if kind == "guardrails" and text not in diagnostics]
        for rule, hits in refusals:
            for hit in hits:
                found.append(AdvisoryFinding(ADVISORY_GUARDRAILS, hit.path, hit.number or None, f"[{rule.id}]",
                                             f"{rule.title}: {hit.text.strip()[:140]}. Do: {rule.fix}"))
        try:
            pin = module.ghostty_pin_problem(repo, own.base, own.head, own.before)
        except Exception as error:  # noqa: BLE001 - as run_push: the pin check failing is a diagnostic
            diagnostics.append(module.check_failure("ghostty-pin", error))
            pin = None
        if pin:
            found.append(AdvisoryFinding(ADVISORY_GUARDRAILS, None, None, "[ghostty-pin]", pin))
    return found, diagnostics


def _record_findings(layer: str, repo: Path, found: list[tuple[str, list[str]]]) -> list[AdvisoryFinding]:
    out = []
    for name, records_ in found:
        for record in records_:
            first = str(record).splitlines()[0] if str(record) else ""
            at = LOCATION.match(first)
            if at:
                path, line = at.group("path"), parse_tool_int(at.group("line"), "advisory finding line")
            else:
                path, line = (first.partition(": ")[0] or None), None
            out.append(AdvisoryFinding(layer, _repo_path(repo, path) if path else None, line, name, str(record)))
    return out


def advisory_swiftformat(repo: Path, ranges: list) -> tuple[list[AdvisoryFinding], list[str], str | None]:
    """(findings, the reason the layer was skipped or None). Skipped, not installed, when the runner has no binary:
    the rule above forbids an install step."""
    if not any(p.startswith(SWIFT_SCOPE) and p.endswith(".swift")
               for own in ranges for p in changed_files(repo, own.base, own.head)):
        return [], [], "no Swift file changed"
    repo = absolute(repo)
    lock = repo / SCRIPTS / "lint-tools.lock"
    try:
        binary = ensure_tool(lock, "swiftformat")
        probe = subprocess.run([str(absolute(binary)), "--version"], capture_output=True, text=True, timeout=loaded_timeout(30),
                               stdin=subprocess.DEVNULL)
    except (Exception, SystemExit) as error:  # noqa: BLE001 - no binary for this runner: say so, never fail
        return [], [], f"no SwiftFormat binary on this runner ({type(error).__name__}: {error})"
    if probe.returncode != 0:
        return [], [], f"the pinned SwiftFormat does not run on this runner: {(probe.stderr or probe.stdout).strip()[:200]}"
    found = []
    for own in ranges:
        found += gate_own(repo, own, {"swiftformat"}, False, None, swiftformat_layer=True)
    return _record_findings(ADVISORY_SWIFTFORMAT, repo, found), [], None


def advisory_pictures(repo: Path, ranges: list) -> tuple[list[AdvisoryFinding], list[str]]:
    found = []
    for own in ranges:
        found += gate_own(repo, own, {"pictures"}, False, None)
    return _record_findings(ADVISORY_PICTURES, repo, found), []


def advisory_port_drift(repo: Path, ranges: list) -> tuple[list[AdvisoryFinding], list[str]]:
    found = []
    for own in ranges:
        found += gate_own(repo, own, {"port-drift"}, False, None)
    return _record_findings(ADVISORY_PORT_DRIFT, repo, found), []


def _advisory_report(summary: str | None, ranges: list, rows: list[tuple[str, str, str]]) -> None:
    """One receipt in the job log, even without a step-summary file; advisory results never authorize a merge."""
    receipt = {
        "schema": 1,
        "ranges": [{"base": own.base, "head": own.head, "excluded": own.before} for own in ranges],
        "checks": [{"check": name, "state": state, "detail": detail} for name, state, detail in rows],
    }
    safe_print("prepush-advisory-receipt: " + json.dumps(receipt, separators=(",", ":")), flush=True)
    if not summary:
        return
    lines = ["### prepush advisory (hook-only checks, never a gate)", "",
             "Run on CI only to show what a push that skipped the pre-push hook adds; the step's result is "
             "unchanged by them.", "", "| check | result |", "| --- | --- |"]
    lines += [f"| {name} | {result.replace('|', '/')} |" for name, _, result in rows]
    try:
        with open(summary, "a", encoding="utf-8") as stream:
            stream.write("\n".join(lines) + "\n\n")
    except OSError as error:
        print(f"prepush-gate: advisory: could not write the step summary ({error})", flush=True)


def advisory_run(repo: Path, ranges: list, summary: str | None) -> None:
    """The advisory child (--advisory-only): run the hook-only layers on RANGES one after the other, print each
    finding as a `::warning`, each internal failure diagnostic as a `::warning` too, and the summary table.

    A layer whose checker reports it did not judge everything (a rule that raised, a ratchet note that says "not
    judged") or that raised itself is "incomplete", never "clean"."""
    rows: list[tuple[str, str, str]] = []
    findings: list[AdvisoryFinding] = []
    diagnostics: list[tuple[str, str]] = []
    layers = ((ADVISORY_ARCH, advisory_arch), (ADVISORY_GUARDRAILS, advisory_guardrails),
              (ADVISORY_SWIFTFORMAT, advisory_swiftformat), (ADVISORY_PICTURES, advisory_pictures),
              (ADVISORY_PORT_DRIFT, advisory_port_drift))
    for name, fn in layers:
        t0 = time.monotonic()
        try:
            got = fn(repo, ranges)
        except (Exception, SystemExit) as error:  # noqa: BLE001 - advisory: report it, never fail the gate
            text = f"did not run ({type(error).__name__}: {str(error)[:300]})"
            diagnostics.append((name, text))
            rows.append((name, "incomplete", f"incomplete: {text}"))
            continue
        found, notes, skipped = (got + (None,))[:3]
        if skipped:
            rows.append((name, "skipped", f"skipped: {skipped}"))
            continue
        findings.extend(found)
        diagnostics += [(name, note) for note in notes]
        took = f" ({time.monotonic() - t0:.1f}s)"
        if notes:
            rows.append((name, "incomplete", f"incomplete: {len(found)} finding(s), {len(notes)} check(s) did not run{took}"))
        else:
            rows.append((name, "findings" if found else "clean", (f"{len(found)} finding(s)" if found else "clean") + took))
    print("prepush-gate: advisory, hook-only checks on this range (they never fail this step): "
          + "; ".join(f"{name}: {result}" for name, _, result in rows), flush=True)
    for name, text in diagnostics:
        print(f"::warning title={_workflow_property(f'prepush advisory ({name}) incomplete')}::{_workflow_data(text)}",
              flush=True)
    for finding in findings[:ADVISORY_ANNOTATIONS]:
        print(advisory_annotation(finding), flush=True)
    if len(findings) > ADVISORY_ANNOTATIONS:
        print(f"prepush-gate: advisory: {len(findings) - ADVISORY_ANNOTATIONS} more finding(s) not annotated", flush=True)
    _advisory_report(summary, ranges, rows)


def advisory_seconds() -> float:
    raw = os.environ.get(ADVISORY_SECONDS_ENV, "").strip()
    try:
        return float(raw) if raw else ADVISORY_SECONDS
    except ValueError:
        return ADVISORY_SECONDS


def advisory_start(repo: Path, base: str | None, head: str):
    """Start the advisory child (this script, --advisory-only) in its own process group, or None when it cannot
    start. Its own session, so advisory_finish can kill everything it started (git, the arch checks' workers)."""
    repo = absolute(repo)
    cmd = [sys.executable, "-I", str(Path(__file__).resolve()), "--advisory-only", "--repo", str(repo), "--head", head]
    if base:
        cmd += ["--base", base]
    sys.stdout.flush()
    try:
        return subprocess.Popen(cmd, cwd=repo, start_new_session=True, stdin=subprocess.DEVNULL), time.monotonic()
    except OSError as error:
        print(f"::warning title=prepush advisory did not start::{_workflow_data(str(error))}", flush=True)
        return None


def advisory_incomplete(summary: str | None, ranges: list, reason: str) -> None:
    _advisory_report(summary, ranges, [(name, "incomplete", f"incomplete: {reason}") for name in ADVISORY_LAYERS])


def advisory_finish(started, summary: str | None, seconds: float, ranges: list) -> None:
    """Wait for the advisory child until SECONDS after it started. Past that: SIGTERM then SIGKILL to its whole
    process group, reap it, and print one "timed out" warning. Returns nothing: the gate's exit code never depends
    on the child (Codex review of #40811: a stalled child joined at interpreter exit ran into the gate's watchdog)."""
    if started is None:
        advisory_incomplete(summary, ranges, "advisory child did not start")
        return
    process, t0 = started
    try:
        code = process.wait(timeout=max(0.0, seconds - (time.monotonic() - t0)))
    except subprocess.TimeoutExpired:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(process.pid, sig)
            except (ProcessLookupError, PermissionError):
                break
            try:
                process.wait(timeout=GRACE_SECONDS)
            except subprocess.TimeoutExpired:
                pass
        try:
            os.killpg(process.pid, signal.SIGKILL)  # members that outlived the leader
        except (ProcessLookupError, PermissionError):
            pass
        try:
            process.wait(timeout=GRACE_SECONDS + 5)
        except subprocess.TimeoutExpired:
            pass
        safe_print(f"::warning title=prepush advisory timed out::the hook-only checks gave no result in {seconds:g}s and "
                   "were stopped; this step's result is unchanged. Rerun the applicable CI check or the local hook.",
                   flush=True)
        advisory_incomplete(summary, ranges, f"timed out after {seconds:g}s")
        return
    if code != 0:
        safe_print(f"::warning title=prepush advisory incomplete::the advisory pass exited {code}; this step's result is "
                   "unchanged.", flush=True)
        advisory_incomplete(summary, ranges, f"advisory child exited {code}")


def _main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default=None)
    parser.add_argument("--base")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--pre-push", action="store_true", help="read pre-push stdin (the hook)")
    parser.add_argument("--trusted-scripts-dir", help="installed reviewed checker snapshot (required with --pre-push)")
    parser.add_argument("--remote", default="origin",
                        help="the pushed remote's name (the hook's first argument; a URL for a push to a URL)")
    parser.add_argument("--commits", help="CI: check each non-merge commit of RANGE against its first parent")
    parser.add_argument("--own-range", help="sidebar sweep on a pull request: the PR's own commits (BASE..HEAD). A "
                                            "finding on a commit outside it (on the base) is a warning that names the "
                                            "commit and the owner file; one inside it is an error")
    parser.add_argument("--only", help="comma list of layers: scanners,ast-grep,swiftformat,rustfmt,swiftlint,reserved,ui-font,conflicts,"
                                       "cargo-lock,sidebar,crash-allow,process-scan-allow,crash-ratchet,panic-allow,freeze,highlights,pictures,workflows,"
                                       "single-host-fallbacks,redefinitions,port-drift,new-crate-versions,"
                                       "settings-export-keys,main-twin,job-bounds,reusable-perms,generated-files,generated-fresh,xcstrings,"
                                       "webviews-motion-literals")
    parser.add_argument("--timings", action="store_true")
    parser.add_argument("--defer-ci-layers", action="store_true",
                        help="the hook on a loaded host: leave the checks the PR's fast-gates job runs (scanners, "
                             "ast-grep, SwiftLint) to it, for a push of a non-integration branch (deferred_ci_layers)")
    parser.add_argument("--no-guardrails", action="store_true", help="skip guardrails.py and its arch ratchet (they never run on CI)")
    parser.add_argument("--advisory-only", action="store_true", help=argparse.SUPPRESS)  # advisory_start's child
    parser.add_argument("--advisory", action="store_true",
                        help="CI (the fast gates): also run the hook-only layers (arch ratchet, guardrails line rules, "
                             "SwiftFormat, What's New pictures) and print each finding as a ::warning; never changes "
                             "the exit code")
    args = parser.parse_args(argv)
    repo = absolute(Path(args.repo or git(Path.cwd(), "rev-parse", "--show-toplevel").decode().strip()))
    only = set(args.only.split(",")) if args.only else None
    started = time.monotonic()
    # The handle keeps the installed checks copy this run reads in use until main returns (claim_trusted_scripts).
    trusted_scripts, _in_use = (claim_trusted_scripts(absolute(Path(args.trusted_scripts_dir))) if args.trusted_scripts_dir
                                else (None, None))
    if args.pre_push and (trusted_scripts is None or not trusted_scripts.is_dir()):
        raise SystemExit("prepush-gate: --pre-push requires the installed --trusted-scripts-dir snapshot")
    global HOOK_RUN
    HOOK_RUN = hook_run(args.pre_push, trusted_scripts)

    if args.commits and only == {"sidebar"}:
        # The sidebar sweep: one pass over the range (per commit already: each commit is judged on its own).
        tip = git(repo, "rev-parse", args.commits.split("..")[-1] or "HEAD").decode().strip()
        base = args.commits.split("..")[0]
        found = sidebar_owner_by_commit(repo, base, tip)
        # A pull request is judged on its own commits: a base commit without the owner's record is the base's
        # debt, named as a warning here and still an error on every push sweep of the branch (2026-10-29: two
        # base commits put an error on every feat-cmux-next pull request's checks, #27454).
        own = (set(git(repo, "rev-list", "--no-merges", args.own_range).decode().split())
               if args.own_range else None)
        fresh = [finding for sha, finding in found if own is None or sha in own]
        inherited = [(sha, finding) for sha, finding in found if own is not None and sha not in own]
        if fresh:
            print_findings([(SIDEBAR_CHECK, fresh)], "prepush-gate: sidebar commits without the owner's record:")
            print(f"::error title=Sidebar look owner::{len(fresh)} commit(s) change the sidebar's drawing code without "
                  f"a Sidebar-Look: trailer or an entry under {SIDEBAR_ENTRIES}")
        for sha, finding in inherited:
            # The whole finding (one line); % escaped, as a workflow command reads %0A as a new line.
            text = (f"{finding} This commit is on the base, not in this pull request: the owner logs {sha[:11]} in "
                    f"an entry under {SIDEBAR_ENTRIES}.").replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
            print(f"::warning title=Sidebar look owner (base commit)::{text}")
        print(f"prepush-gate: sidebar sweep {base[:11]}..{tip[:11]}, {len(fresh)} finding(s)"
              + (f", {len(inherited)} on base commits (warnings)" if inherited else "")
              + f" ({time.monotonic() - started:.1f}s)")
        return 1 if fresh else 0

    if args.commits:
        commits = git(repo, "rev-list", "--reverse", "--no-merges", args.commits).decode().split()
        bad = 0
        for sha in commits:
            parent = f"{sha}^"
            if not rev_ok(repo, parent):
                continue
            # The owner's log is read at the tip of the range: a later commit may log an earlier one.
            found = gate(repo, parent, sha, only, args.timings, trusted_scripts, ack_rev=commits[-1])
            if found:
                bad += 1
                subject = git(repo, "log", "-1", "--format=%h %an: %s", sha).decode().strip()
                print_findings(found, f"commit {subject} adds violations:")
                for name, fresh in found:
                    print(f"::error title=commit {sha[:11]} adds violations::{name}: {len(fresh)} new finding(s)")
        print(f"prepush-gate: {len(commits)} commit(s) checked, {bad} add violations "
              f"({time.monotonic() - started:.1f}s)")
        return 1 if bad else 0

    push_range = load_push_range(repo, trusted_scripts)
    pushed_lines: list[str] = []
    try:
        if args.pre_push:
            pushed_lines = sys.stdin.read().splitlines()
            ranges, errors = push_range.pushed_ranges(repo, pushed_lines, args.remote)
        else:
            # A run by hand fetches the shared base first, as a push does (push_range.manual_range); an installed
            # copy older than it has only own_range.
            manual = getattr(push_range, "manual_range", None) or push_range.own_range
            ranges, errors = [push_range.given_range(repo, args.base, args.head) if args.base
                              else manual(repo, args.head)], []
    except ValueError as error:  # a git call failed (a commit gone between two reads)
        ranges, errors = [], [str(error)]
    if errors:
        # With no bound on the pushed commits the gate cannot tell what the push adds. That is this clone's state (an
        # unfetched or unreadable base), not the push's diff, so it warns and lets the push through (Leo 2026-11-22:
        # a gate refuses only for the pusher's own diff); CI still names a commit that adds a violation.
        for error in errors:
            print(f"prepush-gate: cannot tell which commits are this push's own: {error}")
        if not HOOK_RUN:
            print("prepush-gate: push refused; nothing was checked. Fix the clone as said above and push again.")
            return 1
        print("prepush-gate: WARNING: nothing was checked, and the push goes through UNCHECKED (the reason above is "
              "this clone's, not the push's diff). Fix the clone as said above; say so in your report.")
        return 0
    if args.advisory_only:
        advisory_run(repo, ranges, os.environ.get("GITHUB_STEP_SUMMARY"))
        return 0
    global DEFERRED_CHECKS
    if args.defer_ci_layers and args.pre_push and only is None and not os.environ.get("GITHUB_ACTIONS"):
        DEFERRED_CHECKS = deferred_ci_layers(pushed_lines)
        if DEFERRED_CHECKS:
            log("prepush-gate: this host is loaded (load average at one runnable process per core or more): the "
                "scanners, ast-grep and SwiftLint are left to the pull request's fast-gates CI job, which runs them "
                "with the same refusal; every other check runs here.")
    backup_push = args.pre_push and only is None and backup_only_push(pushed_lines)
    if backup_push:
        only = set(BACKUP_PUSH_LAYERS)
        log("prepush-gate: every pushed ref is under backup/ or lane/backup/...-wip (saved work, no pull request): "
            "the code-quality layers "
            "and the arch ratchet are skipped; the workflow checks (" + ", ".join(sorted(BACKUP_PUSH_LAYERS))
            + ") still run.")
    for own in ranges:
        log(f"prepush-gate: judging {own.describe()}")
    # Next to the gate, in its own process group; joined (or killed at its deadline) after the gate's own checks.
    advisory_requested = args.advisory and only is None and not args.pre_push
    advised = advisory_start(repo, args.base, args.head) if advisory_requested else None
    # Local only: CI runs this script too (--commits, and --base/--head on pull requests), and must gain no gate.
    local_only = (not args.no_guardrails and not backup_push and not os.environ.get("GITHUB_ACTIONS")
                  and only is None)
    started_guardrails = start_guardrails(repo, ranges, trusted_scripts) if local_only else None
    # SwiftFormat only for the pre-push hook and a plain local run (no --base: CI's pull request run, the fast gates
    # and the car guards name one), never on GitHub Actions.
    swiftformat_layer = not args.base and not os.environ.get("GITHUB_ACTIONS")
    found_any = []
    for own in ranges:
        # The highlights run where SwiftFormat runs: the hook and a plain local run, never CI or a merge-time gate.
        found_any += gate_own(repo, own, only, args.timings, trusted_scripts, swiftformat_layer,
                              highlights_layer=swiftformat_layer)
    if advisory_requested:
        advisory_finish(advised, os.environ.get("GITHUB_STEP_SUMMARY"), advisory_seconds(), ranges)
    if args.pre_push and trusted_scripts:
        stale_hook_warning(repo, trusted_scripts)
    guarded = False
    if local_only:
        t0 = time.monotonic()
        guarded = guardrails(repo, ranges, started_guardrails)
        if args.timings:
            ratchet = started_guardrails[1]
            waited = getattr(ratchet, "waited", None)
            log(f"  {time.monotonic() - t0:5.2f}s  guardrails (line rules, and the arch ratchet's wait left: it "
                "ran next to the scanners)"
                + (f"; of it {waited:.2f}s waiting for the arch ratchet" if isinstance(waited, float) else ""))
        t0 = time.monotonic()
        perf_cron_tests(repo, ranges)  # names the perf cron tests a push changes; never refuses
        if args.timings:
            log(f"  {time.monotonic() - t0:5.2f}s  perf cron (named, not run)")
        t0 = time.monotonic()
        god_file_warning(repo, ranges)  # names the files a push grows past the god-file budget; never refuses
        if args.timings:
            log(f"  {time.monotonic() - t0:5.2f}s  god-file lines (warned, never refused)")
        t0 = time.monotonic()
        guarded = compile_trailer(repo, compile_ranges(repo, pushed_lines, push_range, args.remote), trusted_scripts) or guarded
        if args.timings:
            log(f"  {time.monotonic() - t0:5.2f}s  compile trailer")
    elapsed = time.monotonic() - started
    # A check that gave no verdict for a reason outside the push's diff warns and lets the push through; a finding in
    # the push's own change, and a no verdict the push's change caused, still refuse.
    found_any, warned = own_refusals(found_any, HOOK_RUN)
    for line in warned:
        print(line)
    if not found_any:
        if guarded:
            print(f"prepush-gate: push refused by the guardrails or the compile trailer ({elapsed:.1f}s)")
            return 1
        print(f"prepush-gate: no new violations ({elapsed:.1f}s)")
        return 0
    skip = os.environ.get("CMUX_NEXT_CHECKS_SKIP_REASON", "").strip()
    print_findings(found_any, "prepush-gate: this push adds violations:")
    if skip and any(name == CONFLICT_CHECK for name, _ in found_any):
        print(f"prepush-gate: CMUX_NEXT_CHECKS_SKIP_REASON does not skip {CONFLICT_CHECK}: finish the merge "
              "(keep one side of each hunk), then push.")
    elif skip and any(name == CARGO_MANIFEST_CHECK for name, _ in found_any):
        print(f"prepush-gate: CMUX_NEXT_CHECKS_SKIP_REASON does not skip {CARGO_MANIFEST_CHECK}. {CARGO_MANIFEST_HINT}")
    elif skip and any(name == WORKFLOW_CHECK for name, _ in found_any):
        # A workflow GitHub cannot load stops every run of it (all its jobs, on every push), not one check.
        print(f"prepush-gate: CMUX_NEXT_CHECKS_SKIP_REASON does not skip {WORKFLOW_CHECK}. {WORKFLOW_HINT}")
    elif skip and any(name == SIDEBAR_CHECK for name, _ in found_any):
        print(f"prepush-gate: CMUX_NEXT_CHECKS_SKIP_REASON does not skip {SIDEBAR_CHECK}. Amend the commit with a "
              "`Sidebar-Look:` trailer (and the note for a visual change); the sidebar owner keeps the look.")
    elif skip and any(name == CHROME_CHECK for name, _ in found_any):
        print(f"prepush-gate: CMUX_NEXT_CHECKS_SKIP_REASON does not skip {CHROME_CHECK}. The chrome layer keeps its "
              "colour unless Leo asks, quoted in a `Chrome-Look-OK: Leo <date> \"<his words>\"` commit trailer.")
    elif skip and any(name == RESERVED_CHECK for name, _ in found_any):
        print(f"prepush-gate: CMUX_NEXT_CHECKS_SKIP_REASON does not skip {RESERVED_CHECK}. Changing a Ghostty-default "
              "shortcut needs the user's explicit OK, quoted in a `Ghostty-defaults-OK: <the user's words>` commit trailer.")
    elif skip and any(name == UI_FONT_CHECK for name, _ in found_any):
        print(f"prepush-gate: CMUX_NEXT_CHECKS_SKIP_REASON does not skip {UI_FONT_CHECK}. The UI font changes only "
              "on the user's order, quoted in a `Font-order: <the user's words>` commit trailer.")
    elif skip:
        print(f"prepush-gate: SKIPPED by CMUX_NEXT_CHECKS_SKIP_REASON={skip!r}. Say so in your report; "
              "CI still names the commit.")
        if guarded:
            print("prepush-gate: push refused by the guardrails (CMUX_NEXT_CHECKS_SKIP_REASON does not skip them)")
            return 1
        return 0
    if any(name == HIGHLIGHTS_CHECK for name, _ in found_any):
        print(HIGHLIGHTS_HINT)
    if any(name == PICTURES_CHECK for name, _ in found_any):
        lines = [line for name, found in found_any if name == PICTURES_CHECK for line in found]
        if any("no picture source" in line for line in lines):
            print(PICTURES_HINT)
        if any("with no before" in line for line in lines):
            print(PICTURES_BEFORE_HINT)
    if any(name == CARGO_LOCK_CHECK for name, _ in found_any):
        print(CARGO_HINT)
    if any(name == NEW_VERSIONS_CHECK for name, _ in found_any):
        print(NEW_VERSIONS_HINT)
    if any(name == SETTINGS_KEYS_CHECK for name, _ in found_any):
        print(SETTINGS_KEYS_HINT)
    if any(name == XCSTRINGS_CHECK for name, _ in found_any):
        print(XCSTRINGS_HINT)
    if any(name == FALLBACKS_CHECK for name, _ in found_any):
        print(FALLBACKS_HINT)
    if any(name == CRASH_RATCHET_CHECK for name, _ in found_any):
        print(CRASH_RATCHET_HINT)
    if any(name == PANIC_ALLOW_CHECK for name, _ in found_any):
        print(PANIC_ALLOW_HINT)
    if any(name == WORKFLOW_CHECK for name, _ in found_any):
        print(WORKFLOW_HINT)
    if any(name == CARGO_MANIFEST_CHECK for name, _ in found_any):
        print(CARGO_MANIFEST_HINT)
    if any(name == WEBVIEWS_MOTION_LITERALS_CHECK for name, _ in found_any):
        print(WEBVIEWS_MOTION_LITERALS_HINT)
    if any(name == REDEFINITION_CHECK for name, _ in found_any):
        print(REDEFINITION_HINT)
    print(HOW_TO_FIX)
    print(f"prepush-gate: push refused ({elapsed:.1f}s)")
    return 1


def main(argv: list[str] | None = None) -> int:
    try:
        with _diff_cache():
            return _main(argv)
    except ToolOutputNoVerdict as error:
        if not HOOK_RUN:
            print(f"prepush-gate: no verdict: {error}")
            return 1
        # A tool's output this gate cannot read (ps, a checker's count) is this machine's, not the push's diff.
        print(f"prepush-gate: WARNING: no verdict: {error}. The push goes through UNCHECKED: the cause is outside "
              "its diff; say so in your report.")
        return 0
    except CannotDecide:
        if not HOOK_RUN:
            raise  # a SystemExit with its message: exit 1, as before
        error = sys.exc_info()[1]
        print(f"{error.code}\nprepush-gate: WARNING: the gate could not judge this push for a reason outside its "
              "diff (above); the push goes through UNCHECKED. Fix it as said; say so in your report.")
        return 0


GATE_LIMIT_SECONDS = 600.0  # a whole gate takes under a minute; a hang (a786, a796, a808: 28-30 min) stops here and warns


_DEFAULT_SUBPROCESS_RUN_GATE = subprocess.run


def _linux_pid_ppid(proc: str = "/proc") -> dict[int, list[int]]:
    kids: dict[int, list[int]] = collections.defaultdict(list)
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with open(f"{proc}/{name}/stat", "rb") as fh:
                        raw = fh.read()
                except OSError:
                    continue
                rparen = raw.rfind(b")")
                if rparen < 0:
                    continue
                fields = raw[rparen + 2:].split()
                if len(fields) >= 2 and fields[1].isdigit():
                    kids[int(fields[1])].append(int(name))
    except OSError:
        return kids
    return kids


def _descendants(pid: int) -> list[int]:
    """Every live process this gate started, children first (from `ps`; the gate is not a process-group leader)."""
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN_GATE:
        kids = _linux_pid_ppid()
    else:
        try:
            rows = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True, timeout=10).stdout
        except (OSError, subprocess.SubprocessError):
            return []
        kids = collections.defaultdict(list)
        for row in rows.splitlines():
            parts = row.split()
            if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                kids[parse_tool_int(parts[1], "process parent PID")].append(parse_tool_int(parts[0], "process PID"))
    out, todo = [], [pid]
    while todo:
        for kid in kids.get(todo.pop(), []):
            out.append(kid)
            todo.append(kid)
    return out


GRACE_SECONDS = 2.0  # how long a stopped process has to clean up before it is killed outright


def stop(pids: list[int], grace: float = GRACE_SECONDS) -> None:
    """Stop PIDS: SIGTERM, then SIGKILL whatever is still alive GRACE seconds later.

    Not SIGKILL first. A `git` that reads the working tree (`git diff --quiet HEAD`) takes `.git/index.lock`
    to write back the index it refreshed, and on SIGKILL that lock stays behind with no process left to blame,
    so the developer's next git command refuses ("Another git process seems to be running"). On SIGTERM git
    removes its own lock files. Measured on a checkout with stale index times (which is what a fresh checkout
    or a fetch leaves): SIGKILL left the lock in 3 of 3 runs, SIGTERM in 0 of 3 (live-apply-nightly saw this
    three times, 2026-11-04)."""
    def alive(pid: int) -> bool:
        try:
            os.kill(pid, 0)
        except OSError:
            return False
        return True

    for signum in (signal.SIGTERM, signal.SIGKILL):
        for pid in pids:
            try:
                os.kill(pid, signum)
            except OSError:
                pass
        if signum is signal.SIGKILL:
            return
        deadline = time.monotonic() + grace
        while time.monotonic() < deadline:
            if not any(alive(pid) for pid in pids):
                return
            time.sleep(0.02)


def start_watchdog(limit: float) -> None:
    """Past LIMIT seconds, print every thread's stack, stop the processes this gate started, and let the push through
    with a warning: a gate that did not finish reached no verdict, and the cause (load, a hang) is not the push's
    diff (Leo 2026-11-22). The stacks say where it hung."""
    import faulthandler
    import threading

    def fire() -> None:
        if not HOOK_RUN:
            sys.stderr.write(f"prepush-gate: the gate ran past its {limit:g}s limit (CMUX_NEXT_GATE_LIMIT_SECONDS); "
                             "push refused. A Mac too loaded to finish it pushes through an idle one: "
                             "scripts/cmux-next/push-from-host.sh <branch>. Where each thread was:\n")
            sys.stderr.flush()
            faulthandler.dump_traceback(file=sys.stderr, all_threads=True)
            stop(_descendants(os.getpid()))
            remove_live_scratch()
            sys.stdout.flush()
            os._exit(1)
        sys.stderr.write(f"prepush-gate: WARNING: the gate ran past its {limit:g}s limit "
                         "(CMUX_NEXT_GATE_LIMIT_SECONDS), which is this machine's load or a hang, not the push's "
                         "diff: the push goes through UNCHECKED; say so in your report. Where each thread was:\n")
        sys.stderr.flush()
        faulthandler.dump_traceback(file=sys.stderr, all_threads=True)
        stop(_descendants(os.getpid()))
        remove_live_scratch()
        sys.stdout.flush()
        os._exit(0)

    timer = threading.Timer(limit, fire)
    timer.daemon = True
    timer.start()


GATE_LIMIT_MAX_SECONDS = 3600.0  # the most a busy Mac's gate gets; past it the push goes through another Mac
BUSY_CPU_PCT = 90.0  # CPU % busy at or past which a host is busy and a check's limit stretches
BUSY_STRETCH = 10.0  # how much longer a check gets on a busy host


def loaded_limit(base: float, cpu_busy_pct: float | None) -> float:
    """BASE on a host with CPU to spare, and BASE times BUSY_STRETCH on one at BUSY_CPU_PCT % busy or more, up to
    GATE_LIMIT_MAX_SECONDS. The limit is there to refuse a hang, and a check sharing every core is slow, not hung:
    on 2026-11-10 (every one of 18 cores busy) every push's gate ran to 600 s and was refused with nothing wrong in
    it, while the same push's gate took 8 s on an idle Mac. Measured CPU, never a load average: Leo, 2026-12-16:
    "\"load \" is meaningless we cant keep doing load"."""
    if cpu_busy_pct is None or cpu_busy_pct < BUSY_CPU_PCT:
        return base
    return max(base, min(base * BUSY_STRETCH, GATE_LIMIT_MAX_SECONDS))


_CPU_BUSY: list = []


def cpu_busy_pct() -> float | None:
    """This host's CPU % busy, read once a process (a gate runs minutes; its checks ask often): Linux /proc/stat over
    0.2 s (I/O wait counts idle), macOS the processes' CPU % (`ps`) over the cores. None when unread."""
    if _CPU_BUSY:
        return _CPU_BUSY[0]
    got = None
    try:
        def ticks():
            with open("/proc/stat", encoding="ascii") as f:
                v = [int(x) for x in f.readline().split()[1:9]]
            return sum(v), v[3] + v[4]
        (t1, i1), _, (t2, i2) = ticks(), time.sleep(0.2), ticks()
        got = round(100.0 * (1 - (i2 - i1) / (t2 - t1)), 1) if t2 > t1 else None
    except (OSError, ValueError, IndexError):
        try:
            out = subprocess.run(["ps", "-A", "-o", "%cpu="], capture_output=True, text=True, timeout=10).stdout
            got = round(min(100.0, sum(float(x) for x in out.split()) / (os.cpu_count() or 1)), 1)
        except (OSError, ValueError, subprocess.SubprocessError):
            got = None
    _CPU_BUSY.append(got)
    return got


def loaded_timeout(seconds: float) -> float:
    """One check's SECONDS for this host's CPU (loaded_limit), so a check refuses a hang, not a busy host: on
    2026-11-17 a 2-core lane VM with both cores busy took 133 s of wall time for the single-host fallback checker's
    30 s of CPU, past run()'s fixed 120 s, and refused three pushes in a row with nothing wrong in them."""
    return loaded_limit(seconds, cpu_busy_pct())


def gate_limit() -> float:
    """CMUX_NEXT_GATE_LIMIT_SECONDS as given (a set limit is never scaled), else GATE_LIMIT_SECONDS for this CPU."""
    raw = os.environ.get("CMUX_NEXT_GATE_LIMIT_SECONDS", "").strip()
    try:
        if raw:
            return float(raw)
    except ValueError:
        pass
    return loaded_limit(GATE_LIMIT_SECONDS, cpu_busy_pct())


# The gate's scratch: the base and head trees it checks out (about 200 MB a run) in the temp dir. A `with
# TemporaryDirectory` removed it only on a clean return, so every run the watchdog ended (os._exit), the hook's
# limit stopped (SIGTERM, then SIGKILL) or a terminal closed (SIGHUP) left its copy: 25 of them, 5.1 GB, on one
# Linux host on 2026-11-23, the oldest four days old, with nothing that ever removed them. Now each run removes its
# own on every exit it can see (return, exception, SIGTERM, SIGHUP, the watchdog), and each start sweeps what a run
# it could not see (SIGKILL, a crash) left: handbook a-finished-builds-cache-outlives-it and
# killed-launch-leaves-its-copy.
SCRATCH_PREFIX = "cmux-prepush-"
SCRATCH_NAME = re.compile(r"cmux-prepush-(?:highlights-)?[a-z0-9_]{8}\Z")  # mkdtemp's names for this gate's prefixes only
SCRATCH_OWNER = ".cmux-prepush-owner"  # inside each scratch dir: {"pid", "start"} of the run that made it
# A dir with no owner file (made before this change) is swept by age: older than twice the longest a gate can run
# (GATE_LIMIT_MAX_SECONDS, the watchdog's ceiling on the most loaded host; a normal gate takes under a minute), and
# on Linux only when no process has its cwd, an open file or its path in its command line under it. Without /proc
# (macOS) the age is the only evidence, so the bound is three times longer.
SCRATCH_SWEEP_AGE_SECONDS = 2 * GATE_LIMIT_MAX_SECONDS
SCRATCH_SWEEP_AGE_NO_PROC_SECONDS = 6 * GATE_LIMIT_MAX_SECONDS
SCRATCH_SWEEP_OFF = "CMUX_NEXT_PREPUSH_SCRATCH_SWEEP"  # "0" turns the start-up sweep off; delete on finish stays
_LIVE_SCRATCH: list[str] = []
_SCRATCH_PID = os.getpid()  # the gate's own pid: a forked child never removes its scratch


def _process_start(pid: int) -> str | None:
    """PID's start time in clock ticks since boot (Linux /proc/PID/stat field 22), else None: with the pid it tells
    the run that wrote an owner file from a later process that reuses its pid."""
    try:
        line = Path(f"/proc/{pid}/stat").read_text()
    except OSError:
        return None
    fields = line[line.rfind(")") + 2:].split()
    return fields[19] if len(fields) > 19 else None


def _owner_alive(owner: dict) -> bool:
    pid = owner.get("pid")
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True  # another account's live process: alive
    except OSError:
        return True  # cannot tell: keep it
    start = owner.get("start")
    return start is None or _process_start(pid) in (None, start)


def _remove_scratch(path: str) -> bool:
    """Remove the scratch dir PATH without following a link: a link is never removed through, and rmtree never
    descends one (its fd-based walk). True when it is gone."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return True
    except OSError:
        return False
    if not stat.S_ISDIR(st.st_mode):
        return False
    shutil.rmtree(path, ignore_errors=True)
    return not os.path.lexists(path)


@contextlib.contextmanager
def scratch_dir(prefix: str = SCRATCH_PREFIX):
    """A scratch dir in the temp dir that this run removes however it ends: on return or an exception here, on
    SIGTERM or SIGHUP (remove_live_scratch from the handler) and at the watchdog's exit. Its owner file lets the
    next run's sweep tell a live run's dir from a dead one's."""
    path = tempfile.mkdtemp(prefix=prefix)
    _LIVE_SCRATCH.append(path)
    try:
        try:
            Path(path, SCRATCH_OWNER).write_text(json.dumps({"pid": os.getpid(), "start": _process_start(os.getpid())}))
        except OSError:
            pass  # no owner file: the sweep then judges it by age and holders, as an old one
        yield path
    finally:
        try:
            _LIVE_SCRATCH.remove(path)
        except ValueError:
            pass
        _remove_scratch(path)


def remove_live_scratch() -> None:
    """Remove every scratch dir this run still has (a signal handler's or the watchdog's last step). Only the process
    that made them removes them: a forked child (the crash ratchet's scan pool, which `Pool.terminate` ends with
    SIGTERM) inherits this list and the handler, and once deleted the gate's base and head trees mid-scan, so every
    Rust push big enough for the pool died with FileNotFoundError."""
    if os.getpid() != _SCRATCH_PID:
        return
    for path in list(_LIVE_SCRATCH):
        try:
            _remove_scratch(path)
        except Exception:  # noqa: BLE001 (an exit path: never raise)
            pass


def _proc_holders(paths: list[str], proc: str = "/proc") -> set[str] | None:
    """The PATHS some live process holds: its cwd, its root or an open file under one, or the path in its command
    line. None when there is no /proc to read (macOS)."""
    try:
        pids = [p for p in os.listdir(proc) if p.isdigit()]
    except OSError:
        return None
    if not pids:
        return None
    me = str(os.getpid())
    held: set[str] = set()

    def under(target: str) -> None:
        for path in paths:
            if target == path or target.startswith(path + "/"):
                held.add(path)

    for pid in pids:
        if pid == me:
            continue
        base = f"{proc}/{pid}"
        links = [f"{base}/cwd", f"{base}/root"]
        try:
            links += [f"{base}/fd/{fd}" for fd in os.listdir(f"{base}/fd")]
        except OSError:
            pass
        for link in links:
            try:
                under(os.readlink(link))
            except OSError:
                continue
        try:
            argv = Path(base, "cmdline").read_bytes().decode(errors="replace").split("\0")
        except OSError:
            continue
        for arg in argv:
            for path in paths:
                if path in arg:
                    held.add(path)
    return held


def sweep_scratch(root: str | None = None, now: float | None = None, proc: str = "/proc") -> list[str]:
    """Remove the scratch dirs of ended gate runs directly in ROOT (the temp dir): a dir whose owner file names a
    process that is gone, or one with no owner file older than the bound that no process holds. Kept: a live
    owner's, a held one, a young one, a link, anything not a real dir of this account. Returns what it removed."""
    root = os.path.realpath(root or tempfile.gettempdir())
    now = time.time() if now is None else now
    uid = os.getuid()
    candidates: list[tuple[str, dict | None, float]] = []
    with os.scandir(root) as entries:
        for entry in entries:
            if not SCRATCH_NAME.match(entry.name) or entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                continue
            path = os.path.join(root, entry.name)
            if path in _LIVE_SCRATCH:
                continue
            try:
                st = entry.stat(follow_symlinks=False)
            except OSError:
                continue
            if st.st_uid != uid:
                continue
            owner = None
            try:
                with open(os.path.join(path, SCRATCH_OWNER), "rb", opener=lambda p, f: os.open(p, f | os.O_NOFOLLOW)) as fh:
                    loaded = json.loads(fh.read(4096))
                owner = loaded if isinstance(loaded, dict) else {}
            except (OSError, ValueError):
                owner = None
            if owner is not None and _owner_alive(owner):
                continue  # the run that made it is still going
            newest = st.st_mtime  # the dir and its top entries (base, head, materials): what a run touches as it works
            try:
                with os.scandir(path) as inner:
                    for child in inner:
                        try:
                            newest = max(newest, child.stat(follow_symlinks=False).st_mtime)
                        except OSError:
                            pass
            except OSError:
                continue
            candidates.append((path, owner, now - newest))
    if not candidates:
        return []
    holders = _proc_holders([path for path, _, _ in candidates], proc)
    removed = []
    for path, owner, age in candidates:
        if holders is not None and path in holders:
            continue
        if owner is None:
            bound = SCRATCH_SWEEP_AGE_SECONDS if holders is not None else SCRATCH_SWEEP_AGE_NO_PROC_SECONDS
            if age < bound:
                continue
        if _remove_scratch(path):
            removed.append(path)
    return removed


def sweep_scratch_safely() -> None:
    """sweep_scratch for a push: one line either way, and never an exception into the push."""
    if os.environ.get(SCRATCH_SWEEP_OFF, "").strip() == "0":
        return
    try:
        removed = sweep_scratch()
    except Exception as error:  # noqa: BLE001 (a failed sweep never stops a push)
        safe_print(f"prepush-gate: scratch sweep failed ({type(error).__name__}: {error}); the push goes on",
                   file=sys.stderr)
        return
    if removed:
        safe_print(f"prepush-gate: removed {len(removed)} scratch dir(s) of ended gate runs from "
                   f"{os.path.dirname(removed[0])}", file=sys.stderr)


def remove_scratch_on_signals(signums=(signal.SIGTERM, signal.SIGHUP)) -> None:
    """On SIGNUMS: remove this run's scratch, then die of the same signal (the caller sees what it saw before)."""
    def handler(signum, frame):
        remove_live_scratch()
        signal.signal(signum, signal.SIG_DFL)
        os.kill(os.getpid(), signum)

    for signum in signums:
        try:
            signal.signal(signum, handler)
        except (OSError, ValueError):
            pass


if __name__ == "__main__":
    start_watchdog(gate_limit())
    remove_scratch_on_signals()
    sweep_scratch_safely()
    sys.exit(main())
