#!/usr/bin/env python3
"""The `cmux/ui-proof` commit status: a pull request that changes what a desktop user sees (the Mac app, cmux NEXT's
GUI, its webviews) lands only with a proof record at its current head, a look at the change running in a copy of
NIGHTLY with its screens diffed against NIGHTLY's (scripts/cmux-next/hot-verify.py look --record).

Leo, 2026-11-27: "obviously for visuals we'll need to do better before getting them in but you know". On new
visible UI: "it can potentially just not ship until we get a proper handle and shell of it and/or build". On why
the loops were skipped: "we prev didn't really have good enough fast enough stuff so i just bypassed a bunch of
stuff / but now we have 10 more m5 pro mac minis and etc".

Why a gate (the data, cmuxterm-hq docs/findings/ui-regressions.md): 25 desktop UI pull requests merged into
feat-cmux-next from 2026-10-16 to 11-27 were reverted or fixed forward, median 0 days from merge; 10 of them were
never seen running before merge (no shot, no video, "Not run" in the body), 8 put new visible UI or a default on
that nobody asked for, 5 landed half of a feature. Every one of the 25 touched a path this gate calls visual, and
none carried a look at its head (tests/test_ci_ui_proof_verdict.py RevertedHistoryTest holds the list).

The state, for a head:

  success  the head changes nothing a user sees: docs, copy (strings catalogs), tests, scripts, CI, Rust that
           renders nothing, iOS (cmux/ios-fast has it). Posted by the router at once, so a ruleset can require it
  success  the title says it is a fix (`fix:`, `fix(area):`, "Fix ...") and it adds no new view: no look needed
           (Leo, 2026-11-28: "you dont need to be waiting for screenshots in these cases if logically it shoul go as
           you expect"). A failed record at the head still fails
  success  every visual path it changes is the committed output of a checked generator (CHECKED_OUTPUTS) and it
           changes not that generator: a regeneration. CI holds those bytes to the generator's own output, and its
           inputs are judged as themselves. No look can run on such a file anyway: cmux#78596 (2026-12-09) regenerated
           the Chief memory inspector page alone, hot-verify planned a build for it and refused --record, and the
           nightly's publish waited on a look that could not happen
  success  the body says `Visual: none (WHY)`: a refactor or logging change under a visual path with no output
           change. Counted as a bypass by `report`
  success  a trusted `math-proof` record (or a passing visual record carrying a valid `math_proof` payload) at this
           head where every invariant passed, on an existing surface (or `Visible-UI: none`): passes without a
           display-Mac `video.mp4` or NIGHTLY diff. Brand-new visible UI still requires 3+ gallery captures and video
  pending  a fix with no look (above) and no video in its body: every visual change carries a video (NO_VIDEO)
  failure  a passing record at this head with no video.mp4, and no video in the body (NO_VIDEO). Leo, 2026-12-14,
           on cmux#83132 reaching him with stills only: "83132 doesn't have any vids/gifs! also, id like to have
           120hz vids/gifs". A video in the body is a link to an .mp4/.mov/.webm/.gif, a <video> tag, or a GitHub
           upload alone on its line (how GitHub embeds a video) (BODY_VIDEO)
  pending  visual, and no passing record of an accepted suite at this head whose screens were diffed against
           NIGHTLY's (`visual.diffed`). A new push needs a new look
  pending  the head adds new visible UI (a new view or component file, excluding a component or Swift view
           moved out of a file the PR changes) and the passing diffed record has fewer than 3 captures (3 gallery
           variants) without `Visible-UI: none (WHY)`. A passing diffed look with 3+ captures and a video proves
           completeness automatically (`Visible-UI: complete` remains accepted for backwards compatibility). Until
           then it stays on its branch: `cmux app try N` puts it in NIGHTLY, `cmux customize use pr:N` loads its
           web half, scripts/cmux-next/try-pr.sh N runs it beside
  failure  the record at this head failed
  failure  the look could not run (`UI look could not run: REASON`): the fleet cancelled it (no Mac took it within
           the controller's 3 h queue bound), lost its out.tar, its worker planned a build, or no look result came
           within STALE_HOURS of the pending post (`sweep`). Never an endless pending: on 2026-11-27 cmux#61289,
           #61543 and #61546 sat pending 4 h+ while their looks were cancelled twice ("no fleet Mac took the look
           within 3h0m0s") and nothing said so. Leo, 2026-11-27: "we need to be fixing reds as they come instead of
           just waving them off". A later passing record still turns it to success (the gate is rerun)

Accepted suites (ci/proof-record/README.md): a webviews-only change takes web-flows, gui-flows or mac-flows; a
change to the app's Swift, resources or assets takes gui-flows or mac-flows (a Linux web gallery never ran the
Swift). Switch: vars.CI_UI_PROOF=0 posts success everywhere (counted by `report` too).

    ui_proof_verdict.py affects FILE...           whether these paths are visual, and which suites prove them
    ui_proof_verdict.py gate                      env REPO PR SHA GH_TOKEN [ADDED_FILE]: print STATE<TAB>DESC
    ui_proof_verdict.py status STATE DESCRIPTION  env REPO SHA TOKENS [RUN_URL]: post cmux/ui-proof (never fails)
    ui_proof_verdict.py look-failed --pr N --reason R [--again]
                                                  env REPO SHA TOKENS [RUN_URL]: post the failure of a look that
                                                  could not run (the hot-verify result run)
    ui_proof_verdict.py sweep [--hours 6]         env REPO TOKENS: every open PR whose cmux/ui-proof has been
                                                  pending past HOURS gets the failure, with that reason
    ui_proof_verdict.py record --out DIR --pr N --repo R --head SHA [--suite S] [--post]
                                                  the proof record of a hot-verify look's DIR
    ui_proof_verdict.py report [--days 7]         env REPO GH_TOKEN: merged PRs, how each passed this gate, and
                                                  every bypass with its reason (the weekly count), and the
                                                  push-to-proof time of each proved head per look suite

Stdlib only.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import fnmatch
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from bisect import bisect_left
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import gh_http  # noqa: E402
import gate_read  # noqa: E402
import proof_record  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

STATUS_CONTEXT = "cmux/ui-proof"
GATE_JOB = "ui proof status"
MIN_GALLERY = 3
MATH_PROOF_SUITE = "math-proof"

# What a desktop user sees. iOS (cmux-next-ios, Packages/iOS) is cmux/ios-fast's.
WEB_VISUAL = ("webviews/src/", "webviews/index.html", "webviews/*-page.html")
APP_VISUAL = ("Packages/macOS/", "Packages/Shared/", "Native/", "Resources/", "Assets.xcassets/", "AppIcon.icon/",
              "App/",
              # Rust that decides what a person sees in a browser tab: which tab an agent drives, the tab group it
              # opens (name, colour). cmux#81424 and #81426 changed these and passed as "touches nothing a user sees".
              "cmux-tui/crates/cmux-browser-host/*", "cmux-tui/crates/cmux-tui/src/cli/frontend_browser*",
              "cmux-tui/crates/cmux-tui/src/cli/wire*", "cmux-tui/crates/cmux-tui/src/cli/mcp/transport.rs",
              "cmux-tui/crates/cmux-tui-platform/src/browser_host_socket.rs")
# Under a visual root, still nothing a user sees: tests, fixtures, benches, docs, copy (Leo's tier 0 keeps copy fast).
NOT_VISUAL = ("*_tests.rs", "*/tests.rs", "*/Tests/*", "*Tests.swift", "*/test/*", "*/tests/*", "*/__tests__/*", "*.test.*", "*.spec.*",
              "*/bench/*", "*.bench.*", "*/fixtures/*", "*.md", "*.xcstrings", "*.strings", "*/dev-server/*",
              "Resources/Info.plist", "*.entitlements", "Packages/macOS/CmuxNext/app-ffi-pin.json", "Native/**/*.rs")
# app-ffi-pin.json is the release bot's FFI pin roll (app-ffi-release.yml): its Rust already merged in the PRs that
# changed it (Rust is not visual here; hot-verify looks at it on that PR), and no look can run on the roll itself
# (hot-verify needs a build for an xcframework), so the bot's pin PR stayed pending: cmux#60965 from 14:56Z 11-27,
# the FFI pin 600 min behind main. The pin PR's Package.swift imports only PackageDescription.
# A Swift file whose every import is one of these has no way to draw (no SwiftUI, AppKit, CoreGraphics, Metal, WebKit,
# GhosttyKit or a Cmux module that might re-export them), so changing it changes no pixels. A file with no import at
# all, an unread one, or one that dropped a UI import (its base text is checked too) stays visual.
NON_UI_IMPORTS = frozenset({"Foundation", "Combine", "os", "OSLog", "Darwin", "Dispatch", "Observation", "CryptoKit",
                            "Security", "Network", "XCTest", "Testing", "PackageDescription", "Synchronization",
                            "System", "UniformTypeIdentifiers", "SwiftData", "RegexBuilder", "Accelerate",
                            "CoreFoundation", "IOKit", "Compression", "SystemConfiguration", "Glibc", "MetricKit",
                            "Atomics", "Crypto", "ObjectiveC", "MachO", "XPC", "FoundationNetworking"})
# An access level counts too: `public import AppKit` beside `import Foundation` read as Foundation alone.
SWIFT_IMPORT = re.compile(r"^[ \t]*(?:@\w+(?:\([^)]*\))?[ \t]+)*(?:(?:public|package|internal|fileprivate|private)[ \t]+)?"
                          r"import[ \t]+(?:\w+[ \t]+)?(?P<mod>[A-Za-z_]\w*)", re.M)
NEW_UI_EXT = (".tsx", ".css", ".swift")
SWIFT_VIEW = re.compile(r":\s*(?:some\s+)?(?:View|NSView|NSViewController|NSWindowController|NSPanel)\b|"
                        r"\bvar body:\s*some View\b")
# A markdown list marker or bold/italic wrap around the label ("**Visual:** none", "- *Visual: none*") is the same
# declaration: cmux#68796's "**Visual:** none (...)" read as undeclared and stopped its land twice (2026-11-30).
_MD = r"^\s*(?:[-*+]\s+)?[*_]{0,2}"
# The reason is on the declaration's own line: a bare "Visual: none" took the body's next line for it, the PR footer
# with its robot emoji, and GitHub refuses that status (HTTP 422), so the check stayed pending (cmux#88618, #88719).
DECLARED_NONE = re.compile(_MD + r"Visual:[*_]{0,2}[ \t]*none(?![A-Za-z0-9])[*_]{0,2}[ \t:(—-]*(?P<why>[^\r\n]*)", re.M | re.I)
DECLARED_COMPLETE = re.compile(_MD + r"Visible-UI:[*_]{0,2}\s*complete(?![A-Za-z0-9])", re.M | re.I)
# Leo, 2026-11-28 (ask c-601949839a): don't wait for screenshots when a fix logically does what you expect, and
# don't hold a fix as "UI". A PR titled as a fix that adds no new view lands without a look; a failed look still fails.
# An area before the fix counts too ("Update cards: fix ...", "Gallery health fix: ..."): cmux#60966 and #65178 are
# fixes to an existing surface that the bare form held for a look.
FIX_TITLE = re.compile(r"^\s*(?:fix|hotfix|bugfix)(?:\([^)]*\))?!?:|^\s*fix(?:es|ed)?\b"
                       r"|^[^:\n]{1,60}:\s*(?:fix|hotfix|bugfix)(?:es|ed)?\b|^[^:\n]{1,60}\b(?:fix|hotfix|bugfix):", re.I)
FIX_NO_LOOK = "Fix to an existing surface, no new UI: lands without a look (Leo 2026-11-28)"
DECLARED_NOT_NEW = re.compile(_MD + r"Visible-UI:[*_]{0,2}\s*none(?![A-Za-z0-9])", re.M | re.I)
LOOK_CMD = "cmux-ci hot-verify {pr} --look --record"  # works from any host; exit 3 = a look is already queued
PREVIEW = "preview: cmux app try {pr} | cmux customize use pr:{pr} | try-pr.sh {pr}"
# A look that could not run is a failure with its reason, never a pending that waits for ever.
LOOK_FAILED = "UI look could not run"
NO_LOOK = "Visual change, no look at this head"
# Leo, 2026-12-14: "83132 doesn't have any vids/gifs! also, id like to have 120hz vids/gifs". A visual change shows
# itself moving: the look's video.mp4 (the fleet look records one: hot_verify_look.go Video true) or one in the body.
NO_VIDEO = "Visual change, no video"
BODY_VIDEO = re.compile(r"https?://\S+?\.(?:mp4|mov|m4v|webm|gif)(?:[?#][^\s)\]\"'>]*)?(?=$|[\s)\]\"'>])|<video\b|"
                        r"^\s*<?https://github\.com/user-attachments/assets/[0-9a-fA-F-]{8,}>?\s*$", re.I | re.M)


def body_video(body: str | None) -> bool:
    """Whether BODY carries a video or GIF (BODY_VIDEO)."""
    return bool(BODY_VIDEO.search(body or ""))
LOOK_WAIT = "Visual change, "
# The failures a newer trusted record can answer: a look that could not run, and a record's own failure (verdict()).
# The stale sweep reruns the gate over a record posted after any of them, so the newest record at the head decides.
RECORD_FAILED = ("UI proof at this head failed", "UI proof failed: ")
ANSWERABLE_FAILURES = (LOOK_FAILED, *RECORD_FAILED)
# A look that could not run for the fleet's own reasons, not the change's: the display Mac's Screen Recording refused
# (screencapture: "could not create image from window"), or the controller down (503, timeout, restarting). Its
# record says the look did not run (run result "error") and the gate stays a LOOK_WAIT pending, never failure: the
# next look answers, and the stale sweep still bounds a pending no look answers. cmux#78138 (2026-12-10): a display
# Mac without Screen Recording posted a fail record and turned cmux/ui-proof red on a change it never looked at.
# Only an error that starts with the fleet's own words matches (re.match after INFRA_WRAP's prefixes): a product
# step's text that quotes them ("text 'controller returned HTTP 503' not found", "SettingsWindowController ... timed
# out", "text 'Screen Recording denied' not found") is the change's failure and stays one. A search anywhere in the
# text misread those three times in review. A refused capture's knock-on errors (a flow whose steps never ran, "1 of
# 3 steps ran") follow the fault and do not make it the change's (INFRA_FOLLOWS).
INFRA_LOOK = (
    # screencapture (hot-verify's shot), the window screenshot helper, media/record-window.swift's preflight, and
    # `cmux computer-use status`.
    ("no screen capture", re.compile(r"(?:LookError: )?(?:screencapture\b[^:\n]{0,80}: could not create image from "
                                     r"(?:window|display)\b|window screenshot exit \d+: (?:the )?window server gave no "
                                     r"image\b|the window recording (?:did not start|wrote nothing): (?:[\w./-]{1,40}: )?"
                                     r"(?:error: )?(?:message\(\")?no screen recording grant\b|"
                                     r"computer-use: screen_capture\b[\"']?\s*"
                                     r"[:=]?\s*[\"']?(?:denied|not[ _]granted)\b)", re.I)),
    # cmux-ci's own outage words, and the controller's look_result when its 5xx/429/no-answer retries outlast the
    # submit window (cmuxterm-hq hot_verify_look.go keep: "the step could not be queued within 30m0s: HTTP 503 ...").
    # A bare "controller returned HTTP 503" has no fleet producer: it is the app's own RPC error and stays the change's.
    ("controller down", re.compile(r"(?:cmux-ci: controller unavailable\b|cmux-ci: the controller is restarting\b|"
                                   r"the step could not be queued within [0-9hms.]+: )", re.I)),
    # The look's own engine (hot-verify-step's work/engine copy: the tool, not the change) could not run a file of
    # its own. cmux#85321 (2026-12-16 11:02Z, step 90d200f4c467): web-overlay.sh had lost its exec bit on the base
    # (#85378, fixed by #85611), every web look stopped with "PermissionError: [Errno 13] Permission denied:
    # '.../work/engine/scripts/cmux-next/web-overlay.sh'" before one frame of the change, and the record's "fail"
    # turned cmux/ui-proof red on a change no look had seen.
    ("look engine could not run", re.compile(r"PermissionError: \[Errno 13\] Permission denied: '[^'\n]*/work/engine/")),
    # A freshly launched side copy on a busy fleet Mac whose control socket or theme RPC timed out while still
    # alive (not crashed: running False or crash: stays the change's failure).
    ("control socket timeout", re.compile(
        r"(?!.*(?:\bapp launch: running False\b|\bcrash:))"
        r"(?:LookError: )?(?:settings\.set appearance\.(?:theme|mode)\b[^:\n]{0,40}: timed out\b|"
        r"the copy's control socket: nothing within [0-9.]+ s\b)", re.I | re.S)),
)
# The prefixes put before an error that is passed on: hot-verify's "flow: ", "flow NAME step N (STEP): ", "video: ",
# "before (NIGHTLY's copy, not the change): ", a step's answer {"error": "..."} (cut at 200 characters, so read as a
# prefix, not parsed), and hot-verify-ci's look_result reason "step ID STATE (exit N) after S s in the queue: ".
INFRA_WRAP = re.compile(r'^(?:flow: |video: |flow [^:\n]{1,80}?(?: step \d+ \([^()\n]{0,80}\)| video| steps)?: |'
                        r'\{"error": "|before \(NIGHTLY\'s copy, not the change\): |'
                        r'step (?:[0-9a-f]{1,64}|none) (?:done|failed|cancelled|unsubmitted)(?: \(exit -?\d+\))?'
                        r'(?: after \d+ s in the queue)?: )')
INFRA_FOLLOWS = re.compile(r"^flow: flow [^:]{1,80}: (?:its steps never ran\b|\d+ of \d+ steps ran$)")
INFRA_REASON = "infra: "
LOOK_INFRA = f"{LOOK_WAIT}look could not run (infra: "
POST_REFUSED = "record built, not posted"
# A refused record post leaves cmux/ui-proof pending, never failure: the proof was built, and only GitHub refused the
# comment. cmux#77777 (run 48198573697, 2026-12-09 01:09Z): the cmux-bot App's installation had spent its hour ("API
# rate limit exceeded for installation ID ...", reset 01:23Z) on both cmux-bot tokens, the two pool tokens can never
# comment ("Resource not accessible by integration": pull_requests read only), and the status turned red naming only
# the last token's refusal, which hid the spent hour. The sweep reruns the post once the hour has reset.
POST_WAIT_MAX_S = 150  # a reset this close is waited out inside the step's 5 min
POST_RETRY_AFTER_S = 20 * 60  # the sweep reruns a refused post this long after it was refused
# The longest a look can take and still answer: two looks (the first, and one more when it returns no out.tar), each
# bounded by the controller (cmuxterm-hq build-fleet/cmd/controller/hot_verify_look.go: submit 30 min, queue 3 h,
# run 45 min). A pending older than this has no look coming: the controller never saw the request or never reported.
STALE_HOURS = 6
# When verdict()'s rules last changed (bump it with them). A pending posted before it was judged by older rules and
# nothing re-judges an unchanged head: cmux#62573 ("Fix New Tab first-use refresh ...", no new view) sat pending
# "Visual change, no look" from 16:01Z on 2026-11-28 though FIX_NO_LOOK (18:26Z) passes it, and the sweep would only
# have turned it a look failure at 6 h. The sweep reruns such a gate once (rerun_gate_rest's AFTER skips a gate job
# that completed after RULES_AT), REJUDGE_MAX per pass, newest-updated PRs first.
RULES_AT = "2026-12-21T10:00:00Z"  # mathematical/invariant math-proof records
REJUDGE_MAX = 25


# Committed files a generator writes whose bytes CI holds equal to a fresh run of it. A pull request that changes such
# an output and not its generator is a regeneration: what it shows is what the generator makes from inputs that are
# judged on their own (a webviews source is visual itself), so it needs no look. A changed generator keeps the output
# visual: new generator code can change pixels and nothing else would look at them.
# Each entry: outputs (globs), generator, check (the command that exits non-zero when the committed output differs
# from a fresh run), ci (the file under scripts/ci or .github/workflows that runs that check on every base push).
# tests/test_ci_ui_proof_verdict.py CheckedOutputsTest holds every entry to its check and its CI.
# tests/test_ui_proof_checked_outputs.py holds the rule with a patched-in entry. The Chief memory inspector page
# (cmux#78596's case) left the list with cmux#78641: it is ignored build output (RFD 0048), so no pull request
# changes it.
CHECKED_OUTPUTS: tuple = ()
REGENERATED = "Regenerated output a CI check holds to its generator, no look needed"


def regenerated(paths) -> list[str]:
    """The PATHS that are checked generator outputs (CHECKED_OUTPUTS) whose generator is not among PATHS."""
    paths = list(paths)
    out = []
    for p in paths:
        entry = next((e for e in CHECKED_OUTPUTS if any(fnmatch.fnmatchcase(p, g) for g in e["outputs"])), None)
        if entry is not None and entry["generator"] not in paths:
            out.append(p)
    return out


def _match(path: str, patterns) -> bool:
    return any(path.startswith(p) if p.endswith("/") else fnmatch.fnmatchcase(path, p) for p in patterns)


def kind(path: str) -> str:
    """'web', 'app' or '' (nothing a desktop user sees)."""
    if _match(path, NOT_VISUAL):
        return ""
    if _match(path, WEB_VISUAL):
        return "web"
    if _match(path, APP_VISUAL):
        return "app"
    return ""


def swift_draws(texts, path: str = "", modules: "SwiftModules | None" = None) -> bool:
    """Whether Swift TEXTS (a file's head and base text) can change pixels: no import, or any import outside
    NON_UI_IMPORTS. With MODULES (this tree's SwiftPM targets), a file that imports one of our own modules draws only
    when SwiftModules.file_draws says so: it imports a framework that draws, or names something in our modules (its
    own included) that can draw. Without MODULES, or for a file outside every target, any such import draws."""
    own = modules.module_of(path) if modules is not None and path else None
    if len(texts) == 2 and same_code(*texts):
        return False
    for text in texts:
        mods = {m.group("mod") for m in SWIFT_IMPORT.finditer(re.sub(r"/\*.*?\*/", "", text, flags=re.S))}
        if mods and mods <= NON_UI_IMPORTS:
            continue
        if not mods or own is None or modules.file_draws(text, own):
            return True
    return False


# Our own Swift modules: a module counts as drawing only if it can draw. Leo, 2026-11-30, on cmux#70551 (SwiftUI views
# refreshing less often, no pixel changed) being held for a look: "if it didnt need it why did it have a look at ui
# check???". Its DeviceHub.swift imports only CmuxNextWakeups and os, its RetryWake.swift CmuxNextCompat, Darwin,
# Dispatch and Foundation; any import of a Cmux module counted as drawing. Which of our modules can draw is read from
# the tree, never listed by hand: every Package.swift's targets give each module's sources, and a module's file can
# draw when it imports a framework outside NON_UI_IMPORTS (SwiftUI, AppKit, UIKit, QuartzCore, Metal, WebKit, ...), an
# unreadable module (a binary or C target, an FFI header, a third-party package), or names something declared in a
# file of one of our modules that can draw, transitively (its own module's files too). A module at the bottom of the
# graph (Compat, Wakeups) mixes both kinds: Wakeups' FrameScheduler imports AppKit and its Backoff does not, so a
# module-wide answer (a target draws if it or a dependency imports AppKit) would make every module above them draw,
# DeviceHub and RetryWake included. The names are the types and top-level functions and values a file declares (and,
# for a file extending a type from elsewhere, its member names); a file that uses one names it (or names a type whose
# member it calls), so a reference to a drawing declaration is a token of its name in the file's code (comments
# dropped). Name clashes only add drawing. A file whose own imports are all NON_UI_IMPORTS keeps the rule above (not
# visual). A file outside every SwiftPM target (the Xcode app's App/) is judged by its imports alone. Not read: code a
# build-tool plugin generates from data files; those data files are visual paths themselves.
# A top-level declaration (unindented): its kind and name; an extension's name is the type it extends.
_SWIFT_TOP = re.compile(r"^(?:@\w+(?:\([^)\n]*\))?[ \t]+|@\w+(?:\([^)\n]*\))?\n)*(?:(?:public|package|internal|fileprivate|"
                        r"private|open|nonisolated|final|indirect|dynamic|lazy)[ \t]+)*(?P<kind>class|struct|enum|actor|"
                        r"protocol|typealias|extension|func|let|var|macro)[ \t]+`?(?P<name>[A-Za-z_]\w*)", re.M)
# A member one indentation level in: a top-level extension's own functions and properties, not their locals.
_SWIFT_MEMBER = re.compile(r"^(?: {4}|\t)(?:@\w+(?:\([^)\n]*\))?[ \t]+)*(?:(?:public|package|internal|fileprivate|private|"
                           r"open|nonisolated|final|static|class|override|mutating|dynamic|lazy|convenience|required|"
                           r"@objc)[ \t]+)*(?:func|var|let)[ \t]+`?([A-Za-z_]\w*)", re.M)
_SWIFT_IDENT = re.compile(r"[A-Za-z_]\w*")
_SWIFT_DOT = re.compile(r"\.[ \t]*([A-Za-z_]\w*)")


def names_hit(names, refs: set[str]) -> bool:
    """Whether REFS (swift_refs) names any of NAMES: a name, or a (type, member) pair whose type and `.member` both
    appear (foreign_members)."""
    if not names.isdisjoint(refs):
        return True
    return any(type(n) is tuple and n[0] in refs and n[1] in refs for n in names)


def swift_refs(code: str) -> set[str]:
    """The names CODE uses: every identifier, and `.name` for each member it reaches through a dot."""
    return set(_SWIFT_IDENT.findall(code)) | {"." + n for n in _SWIFT_DOT.findall(code)}


def foreign_members(code: str, own: set[str]) -> set[tuple[str, str]]:
    """(type, `.member`) for each member CODE's top-level extensions of types not declared in its module (OWN) add:
    `extension Bundle { func warmIcons() }` gives (Bundle, .warmIcons). A caller reaches it as `Bundle.main.warmIcons()`,
    never naming the file's own types; a bare member name alone (`.item`, `.count`) is too common to count, so the
    caller must name the type too."""
    out = set()
    for m in _SWIFT_TOP.finditer(code):
        if m.group("kind") != "extension" or m.group("name") in own:
            continue
        start = code.find("{", m.end())
        if start < 0:
            continue
        depth, i = 1, start + 1
        while i < len(code) and depth:
            depth += {"{": 1, "}": -1}.get(code[i], 0)
            i += 1
        out |= {(m.group("name"), "." + x.group(1)) for x in _SWIFT_MEMBER.finditer(code[start + 1:i])}
    return out
_SWIFT_EXPORTED = re.compile(r"^[ \t]*@_exported[ \t]+(?:\w+[ \t]+)*import[ \t]+(?:\w+[ \t]+)?(?P<mod>[A-Za-z_]\w*)\b",
                             re.M)
# C modules: a module map's `module NAME { header "H" }`, and build-app-ffi.sh's "HEADER.h:MODULE" pairs (the modules
# CCmuxAppFFI's xcframework carries; their headers are in the tree). A C module can draw when a header it reads
# includes a framework outside NON_UI_IMPORTS (`#import <QuartzCore/QuartzCore.h>`); a C library header (<stdint.h>)
# cannot.
_MODULEMAP = re.compile(r"(?P<fw>\bframework\s+)?\bmodule\s+(?P<name>[A-Za-z_]\w*)[^{]*\{(?P<body>[^}]*)\}", re.S)
_MODULEMAP_HEADER = re.compile(r"\b(?:umbrella\s+)?header\s+\"([^\"]+)\"")
_FFI_HEADER = re.compile(r"\"\$crates/([^\":]+\.h):([A-Za-z_]\w*)\"")
APP_FFI_SCRIPT = "scripts/cmux-next/build-app-ffi.sh"
_C_INCLUDE = re.compile(r"^[ \t]*#[ \t]*(?:include|import)[ \t]*(?:<(?P<sys>[^>]+)>|\"(?P<local>[^\"]+)\")", re.M)
_PKG_TARGET = re.compile(r"\.(target|executableTarget|testTarget|binaryTarget|systemLibrary|macro)\(")
_PKG_NAME = re.compile(r"\bname:\s*\"([^\"]+)\"")
_PKG_PATH = re.compile(r"\bpath:\s*\"([^\"]+)\"")


_CODE: dict[str, str] = {}  # a file's text -> swift_code(text), for a process that judges many heads (a replay)


def same_code(head: str, base: str) -> bool:
    """Whether HEAD and BASE (one Swift file's two texts) differ only in comments and trailing spaces: no pixel can
    change. cmux#80531 added only trailing `// timeout:` reasons to five CmuxNext files; the gate read them as a visual
    change, a look shot Chief Home and failed, and the red held the PR and the PRs queued behind it (2026-12-11)."""
    def norm(text: str) -> list[str]:
        return [line.rstrip() for line in swift_code(text).splitlines()]
    return head != base and norm(head) == norm(base)


def swift_code(text: str) -> str:
    """TEXT without its comments (string literals kept: a name inside one only adds drawing)."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif c == "/" and text.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if text.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            out.append(" ")
        elif c == '"':
            close = '"""' if text.startswith('"""', i) else '"'
            j = i + len(close)
            while j < n and not text.startswith(close, j):
                j += 2 if text[j] == "\\" else 1
            out.append(text[i:j + len(close)])
            i = j + len(close)
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _balanced(text: str, start: int) -> str:
    """TEXT from START (just past an opening paren) to its closing paren, strings skipped."""
    depth, i = 1, start
    while i < len(text) and depth:
        c = text[i]
        if c == '"':
            i = text.find('"', i + 1)
            if i < 0:
                break
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        i += 1
    return text[start:i - 1]


def package_targets(manifest: str, pkg_dir: str) -> list[tuple[str, str, str]]:
    """(kind, module, sources folder) of each target a Package.swift declares; PKG_DIR is its folder ('' at the root)."""
    code = swift_code(manifest)
    out = []
    for m in _PKG_TARGET.finditer(code):
        body = _balanced(code, m.end())
        name = _PKG_NAME.search(body)
        if not name:
            continue
        path = _PKG_PATH.search(body)
        rel = path.group(1) if path else ("Tests/" if m.group(1) == "testTarget" else "Sources/") + name.group(1)
        folder = os.path.normpath(os.path.join(pkg_dir, rel)).replace(os.sep, "/")
        out.append((m.group(1), name.group(1), folder.rstrip("/") + "/"))
    return out


class SwiftModules:
    """This tree's SwiftPM modules and what in them can draw. PATHS: every path in the tree; READ(path): its text, or
    OSError; PREFETCH(paths), when given, is told a module's files before they are read. Modules are read on demand: a
    check reads the modules the file imports, and theirs, transitively."""

    def __init__(self, paths, read, prefetch=None):
        self.read, self.prefetch = read, prefetch
        self.paths = sorted(paths)
        self.folders: dict[str, list[str]] = {}  # module -> its sources folders (a name in two packages: both)
        self.opaque: set[str] = set()  # binary or system-library targets
        self.headers: dict[str, list[str]] = {}  # C module -> its headers (paths in the tree)
        known = set(self.paths)
        for p in self.paths:
            if p.endswith(".modulemap") or p == APP_FFI_SCRIPT:
                try:
                    text = read(p)
                except OSError:
                    continue
                base = os.path.dirname(p)
                if p == APP_FFI_SCRIPT:
                    pairs = [("cmux-tui/crates/" + m.group(1), m.group(2)) for m in _FFI_HEADER.finditer(text)]
                else:
                    pairs = []
                    for m in _MODULEMAP.finditer(swift_code(text)):
                        hs = _MODULEMAP_HEADER.findall(m.group("body"))
                        if m.group("fw") or not hs:
                            continue  # a framework or umbrella-folder module: unread, so drawing
                        pairs += [(os.path.normpath(os.path.join(base, h)).replace(os.sep, "/"), m.group("name"))
                                  for h in hs]
                for h, mod in pairs:
                    self.headers.setdefault(mod, []).append(h if h in known else "")
        for p in self.paths:
            if p == "Package.swift" or p.endswith("/Package.swift"):
                try:
                    manifest = read(p)
                except OSError:
                    continue
                for k, mod, folder in package_targets(manifest, os.path.dirname(p)):
                    if k in ("binaryTarget", "systemLibrary"):
                        self.opaque.add(mod)
                    else:
                        self.folders.setdefault(mod, []).append(folder)
        self._names: dict[str, frozenset | None] = {}
        self._exported: dict[str, set[str]] = {}
        self._c: dict[str, bool] = {}

    def module_of(self, path: str) -> str | None:
        best = None
        for mod, folders in self.folders.items():
            for f in folders:
                if path.startswith(f) and (best is None or len(f) > len(best[1])):
                    best = (mod, f)
        return best[0] if best else None

    def _files(self, mod: str) -> list[str]:
        out = []
        for f in self.folders.get(mod, []):
            lo = bisect_left(self.paths, f)
            while lo < len(self.paths) and self.paths[lo].startswith(f):
                if self.paths[lo].endswith(".swift"):
                    out.append(self.paths[lo])
                lo += 1
        return out

    def _imports(self, code: str) -> set[str]:
        mods = {m.group("mod") for m in SWIFT_IMPORT.finditer(code)}
        todo = [m for m in mods if m in self.folders]
        while todo:  # an @_exported import comes with the module that exports it
            for e in self._exported_by(todo.pop()):
                if e not in mods:
                    mods.add(e)
                    todo.append(e)
        return mods

    def _exported_by(self, mod: str) -> set[str]:
        if mod not in self._exported:
            self.draw_names(mod)
        return self._exported.get(mod, set())

    def _import_draws(self, mod: str, own: str, refs: set[str]) -> bool:
        if mod in NON_UI_IMPORTS or mod == own:
            return False
        if mod in self.headers:
            return self.c_draws(mod)
        if mod not in self.folders:
            return True  # a framework that draws, or a module nothing here can read
        names = self.draw_names(mod)
        return names is None or names_hit(names, refs)

    def draw_names(self, mod: str) -> frozenset | None:
        """The names declared in MOD's files that can draw; None when MOD has no readable Swift (a C target)."""
        if mod in self._names:
            return self._names[mod]
        self._names[mod] = None  # a cycle (SwiftPM has none) reads as unreadable, so drawing
        files = []
        exported: set[str] = set()
        paths = self._files(mod)
        if self.prefetch is not None:
            self.prefetch(paths)
        for p in paths:
            try:
                text = self.read(p)
            except OSError:
                return None
            code = _CODE.get(text)
            if code is None:
                code = _CODE[text] = swift_code(text)
            exported |= {m.group("mod") for m in _SWIFT_EXPORTED.finditer(code)}
            files.append(code)
        self._exported[mod] = exported
        if not files:
            return None
        tops = [[(m.group("kind"), m.group("name")) for m in _SWIFT_TOP.finditer(code)] for code in files]
        own = {name for t in tops for k, name in t if k != "extension"}
        parsed = []
        for code, t in zip(files, tops):
            # An extension of a type from elsewhere (Bundle, NSWindow, another module's) adds members, not the type:
            # a caller names the member (`Bundle.main.warmIcons()`), so the file's member names count instead.
            decls = {name for k, name in t if k != "extension" or name in own}
            decls |= foreign_members(code, own)
            parsed.append((decls, swift_refs(code), {m.group("mod") for m in SWIFT_IMPORT.finditer(code)}))
        draws = [any(self._import_draws(i, mod, refs) for i in imports) for _, refs, imports in parsed]
        names = set().union(*(d for (d, _, _), x in zip(parsed, draws) if x))
        grew = True
        while grew:
            grew = False
            for k, (decls, refs, _) in enumerate(parsed):
                if not draws[k] and names_hit(names, refs):
                    draws[k], grew = True, True
                    names |= decls
        self._names[mod] = frozenset(names)
        return self._names[mod]

    def c_draws(self, mod: str) -> bool:
        """Whether C module MOD's headers include anything that can draw (an unread header can)."""
        if mod not in self._c:
            self._c[mod] = True
            todo, seen = list(self.headers.get(mod, [])), set()
            if self.prefetch is not None:
                self.prefetch(todo)
            draws = not todo
            while todo and not draws:
                h = todo.pop()
                if not h:
                    draws = True
                    break
                if h in seen:
                    continue
                seen.add(h)
                try:
                    text = self.read(h)
                except OSError:
                    draws = True
                    break
                for m in _C_INCLUDE.finditer(text):
                    if m.group("sys"):
                        # <Framework/Header.h> names a framework; <stdint.h>, <sys/types.h>, <mach/...> are C libraries.
                        fw = m.group("sys").split("/", 1)
                        if len(fw) == 2 and fw[0][:1].isupper() and fw[0] not in NON_UI_IMPORTS:
                            draws = True
                    else:
                        todo.append(os.path.normpath(os.path.join(os.path.dirname(h), m.group("local")))
                                    .replace(os.sep, "/"))
            self._c[mod] = draws
        return self._c[mod]

    def file_draws(self, text: str, own: str) -> bool:
        """Whether a file of module OWN with TEXT can draw."""
        code = swift_code(text)
        refs = swift_refs(code)
        direct = {m.group("mod") for m in SWIFT_IMPORT.finditer(code)}
        # A framework that draws answers before any module of ours is read.
        if any(i not in NON_UI_IMPORTS and i != own and i not in self.folders and i not in self.headers for i in direct):
            return True
        if any(self._import_draws(i, own, refs) for i in self._imports(code)):
            return True
        names = self.draw_names(own)
        return names is None or names_hit(names, refs)


class GitTree:
    """A revision's paths and texts through one `git cat-file --batch`; a partial clone's missing blobs are fetched
    in one request first (one fetch per blob would take minutes)."""

    def __init__(self, rev: str = "HEAD", timeout: float = 120):
        self.rev, self.deadline = rev, time.monotonic() + timeout
        out = run_bounded(["git", "ls-tree", "-r", "-z", "--full-tree", rev], check=True, capture_output=True,
                             timeout=timeout).stdout.decode("utf-8", "replace")
        self.blobs = {}
        for entry in out.split("\0"):
            if "\t" in entry:
                meta, path = entry.split("\t", 1)
                parts = meta.split()
                if len(parts) == 3 and parts[1] == "blob":
                    self.blobs[path] = parts[2]
        self.paths = list(self.blobs)
        self._proc = None
        self._fetched: set[str] = set()

    def prefetch(self, paths) -> None:
        oids = sorted({self.blobs[p] for p in paths if p in self.blobs} - self._fetched)
        self._fetched.update(oids)
        if not oids:
            return
        env = dict(os.environ, GIT_NO_LAZY_FETCH="1")
        try:
            check = run_bounded(["git", "cat-file", "--batch-check"], input="\n".join(oids) + "\n", env=env,
                                   capture_output=True, text=True, timeout=self._left()).stdout
            missing = [line.split()[0] for line in check.splitlines() if line.endswith(" missing")]
            if missing:
                run_bounded(["git", "-c", "fetch.negotiationAlgorithm=noop", "fetch", "origin", "--no-tags",
                                "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none", "--stdin"],
                               input="\n".join(missing) + "\n", capture_output=True, text=True, timeout=self._left())
        except (OSError, subprocess.SubprocessError):
            pass

    def _left(self) -> float:
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise OSError("module graph read past its bound")
        return left

    def read(self, path: str) -> str:
        oid = self.blobs.get(path)
        if oid is None:
            raise OSError(path)
        self._left()
        if self._proc is None:
            self._proc = subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
        self._proc.stdin.write(oid.encode() + b"\n")
        self._proc.stdin.flush()
        header = self._proc.stdout.readline().split()
        if len(header) != 3:
            raise OSError(path)
        data = self._proc.stdout.read(int(header[2]) + 1)[:-1]
        return data.decode("utf-8", "replace")


def tree_modules(rev: str = "HEAD") -> SwiftModules | None:
    """REV's SwiftModules (its Package.swift files fetched at once, then each module's files when it is read); None
    when the tree is unread (then every Cmux import counts as drawing, as before)."""
    try:
        tree = GitTree(rev)
        tree.prefetch(p for p in tree.paths if p == "Package.swift" or p.endswith(("/Package.swift", ".modulemap"))
                      or p == APP_FFI_SCRIPT)
        return SwiftModules(tree.paths, tree.read, tree.prefetch)
    except (OSError, subprocess.SubprocessError):
        return None


def affects(paths, read=None, modules: SwiftModules | None = None) -> str:
    """'' when PATHS change nothing a user sees; 'web' when only webviews; 'app' when any Swift that can draw, resource
    or asset. READ(path) gives a Swift file's texts (head and base, whichever exist) or raises OSError (unread = draws);
    without READ every Swift file under a visual root counts. MODULES: the tree's SwiftModules (swift_draws). A
    regenerated checked output (regenerated()) counts as nothing a user sees."""
    paths = list(paths)
    regen = set(regenerated(paths))
    kinds = set()
    for p in paths:
        if p in regen:
            continue
        k = kind(p)
        if k == "app" and read is not None and p.endswith(".swift"):
            try:
                if not swift_draws(read(p), p, modules):
                    continue
            except OSError:
                pass
        kinds.add(k)
    kinds -= {""}
    return "app" if "app" in kinds else ("web" if kinds else "")


def suites_for(need: str) -> tuple[str, ...]:
    return {"web": ("web-flows", "gui-flows", "mac-flows", MATH_PROOF_SUITE),
            "app": ("gui-flows", "mac-flows", MATH_PROOF_SUITE)}.get(need, ())


# A top-level export of a .tsx file, and a definition of that name in the base text of the files a PR changes.
TS_EXPORT = re.compile(r"^export\s+(?:default\s+)?(?:abstract\s+)?(?:async\s+)?(?:function\*?|class|const|let)\s+"
                       r"([A-Za-z_$][\w$]*)", re.M)
TS_SOURCE_EXT = (".tsx", ".ts", ".jsx", ".js")


def moved_component(text: str, before: str) -> bool:
    """Whether every export of TEXT (a new .tsx) was already defined in BEFORE, the base text of the files the PR
    changes: a component moved out of a file into its own, not new UI. cmux#81628 (2026-12-12) moved the existing
    `BeforeCommit` class out of useListFolds.tsx for Fast Refresh, and the gate waited on the author for new UI."""
    names = set(TS_EXPORT.findall(text or ""))
    return bool(names and before) and all(
        re.search(rf"(?:function\*?|class|const|let)\s+{re.escape(n)}(?![\w$])", before) for n in names)


# A top-level Swift view declaration (class/struct/extension conforming to View/NSView/...) and a matching
# class/struct definition in the base text of the PR's changed Swift files.
_SWIFT_MODS = r"(?:@\w+(?:\([^)]*\))?[ \t]+|(?:open|public|package|internal|fileprivate|private|final|nonisolated)[ \t]+)*"
SWIFT_VIEW_DECL = re.compile(
    r"^" + _SWIFT_MODS + r"(?:class|struct|extension)[ \t]+([A-Za-z_]\w*)"
    r"(?:[ \t]*<[^>{}]*>)?"
    r"[ \t]*:(?:(?!\bwhere\b)[^{])*?\b(?:View|NSView|NSViewController|NSWindowController|NSPanel)\b",
    re.M,
)


def moved_swift_view(text: str, before: str) -> bool:
    """Whether every top-level Swift view declaration in TEXT (a new .swift) was already defined as a class or
    struct in BEFORE, the base text of the files the PR changes: an existing view extracted into its own file, not
    new UI. cmux#87480 (2026-12-21) extracted `SidebarNowPlayingScrubber` out of `SidebarNowPlayingCardView.swift`,
    and the gate waited on the author for new UI."""
    names = set(SWIFT_VIEW_DECL.findall(text or ""))
    return bool(names and before) and all(
        re.search(rf"^[ \t]*{_SWIFT_MODS}(?:class|struct)[ \t]+{re.escape(n)}\b", before, re.M)
        for n in names
    )


def new_ui(added: list[str], read=None, before: str = "") -> list[str]:
    """The ADDED paths that are new visible UI: a new component or stylesheet under webviews/src, or a new Swift file
    under a visual root that declares a view (READ(path) gives its text; unread Swift counts). A .tsx whose exports or
    a .swift whose top-level view declarations BEFORE (the base text of the PR's changed source files) already
    defined is a move, not new UI; unread counts."""
    out = []
    for path in added:
        if kind(path) == "" or not path.endswith(NEW_UI_EXT):
            continue
        if path.endswith(".tsx") and read is not None and before:
            try:
                if moved_component(read(path), before):
                    continue
            except OSError:
                pass
        if path.endswith(".swift"):
            text = None
            if read is not None:
                try:
                    text = read(path)
                except OSError:
                    text = None
            if text is not None and not SWIFT_VIEW.search(text):
                continue
            if text is not None and before and moved_swift_view(text, before):
                continue
        out.append(path)
    return out


FLOW_AFTER = "flow/after-"


def frame_failures(captures: list[dict], before: dict) -> list[str]:
    """A change in one theme cannot excuse a duplicate in the other.

    A look whose flow ran (hot-verify.py flow_pass: flow/before-NAME.png and flow/after-NAME.png) is judged by the
    flow's pairs: they are the screens the change shows, and after/ is the launch screen the flow starts from. The
    look fails when every flow pair is unchanged, never because the launch screen is. cmux#74932 (2026-12-14): its
    chat-snapshot flow drove the changed screen, the verdict diffed only Chief Home and failed "before/after dark.png
    unchanged" (Leo asked that such looks be caught before they land).

    Step shots with a NIGHTLY pair (before/steps/NAME.png: hot-verify.py look runs the steps on both copies) judge
    the look the same way: the click-through leaves the window on the change's screen, which the theme pair is not.
    cmux#83006 (2026-12-15): steps/appearance-theme.png showed the new tiles, and the look failed "before/after
    dark.png unchanged" and posted nothing."""
    failures = []
    after = {}
    flow = [c for c in captures if str(c.get("name") or "").startswith(FLOW_AFTER)]
    steps = [c for c in captures if str(c.get("name") or "").startswith("steps/")
             and c.get("verdict") in ("same", "changed")]
    for cap in captures:
        name = cap.get("name")
        if not isinstance(name, str) or not name.startswith("after/"):
            continue
        frame = name.removeprefix("after/")
        after[frame] = cap.get("sha256")
        if cap.get("verdict") == "same" and not flow and not steps:
            failures.append(f"before/after {frame} unchanged")
    paired = [c for c in flow if c.get("verdict") in ("same", "changed")]
    if flow and not paired:
        failures.append("look flow: no flow shot has a before to compare")
    elif paired and all(c["verdict"] == "same" for c in paired):
        names = ", ".join(str(c["name"]).removeprefix(FLOW_AFTER) for c in paired)
        failures.append(f"look flow: every before/after flow shot unchanged ({names})")
    if steps and not flow and all(c["verdict"] == "same" for c in steps):
        names = ", ".join(str(c["name"]).removeprefix("steps/") for c in steps)
        failures.append(f"steps: every before/after step shot unchanged ({names})")
    for stage, hashes in (("before", before), ("after", after)):
        if hashes.get("light.png") and hashes["light.png"] == hashes.get("dark.png"):
            failures.append(f"{stage} light/dark identical")
    return failures


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _format_math_value(value: object, unit: str = "") -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return value
    return f"{value}{unit}"


def _format_failed_assertion(assertion: dict) -> str:
    name = str(assertion.get("name") or "").strip()
    unit = str(assertion.get("unit") or "").strip()
    has_actual = "actual" in assertion and assertion["actual"] is not None
    has_expected = "expected" in assertion and assertion["expected"] is not None
    op = str(assertion.get("op") or "").strip()
    if has_actual and has_expected and op:
        actual = _format_math_value(assertion["actual"], unit)
        expected = _format_math_value(assertion["expected"], unit)
        return f"{name} ({actual}, expected {op} {expected})"
    if has_actual:
        return f"{name} ({_format_math_value(assertion['actual'], unit)})"
    return f"{name} failed"


def _valid_math_renders(record: dict) -> list[dict]:
    mp = record.get("math_proof") if isinstance(record, dict) else None
    renders = mp.get("renders") if isinstance(mp, dict) else None
    if not isinstance(renders, list):
        return []
    out = []
    for r in renders:
        if not isinstance(r, dict):
            continue
        name, path = r.get("name"), r.get("path")
        if not (isinstance(name, str) and name.strip() and isinstance(path, str) and path.strip()):
            continue
        w, h = r.get("width"), r.get("height")
        if (w is not None and (not _is_int(w) or w <= 0)) or (h is not None and (not _is_int(h) or h <= 0)):
            continue
        out.append(r)
    return out


def has_math_proof(record: object) -> bool:
    return isinstance(record, dict) and (record.get("suite") == MATH_PROOF_SUITE or record.get("math_proof") is not None)


def math_proof_failures(record: dict) -> list[str]:
    """Strict validation of RECORD's `math_proof` payload (empty when every mathematical invariant passed cleanly).
    Rejects missing, empty, malformed, inconsistent, or partially-failing `math_proof` payloads, as well as failed
    frame/load checks when captures or run notes are also present."""
    if not isinstance(record, dict):
        return ["math_proof record is not an object"]
    mp = record.get("math_proof")
    if not isinstance(mp, dict):
        return ["math_proof missing or not an object"]
    failures: list[str] = []
    if "schema_version" in mp and (not _is_int(mp["schema_version"]) or mp["schema_version"] != 1):
        failures.append("math_proof schema_version is not 1")
    checked = mp.get("checked")
    failed = mp.get("failed")
    assertions = mp.get("assertions")
    failed_assertions: list[str] = []
    if not isinstance(assertions, list) or not assertions:
        failures.append("math_proof has no assertions")
    else:
        for i, a in enumerate(assertions):
            if not isinstance(a, dict):
                failures.append(f"math_proof assertions[{i}] is not an object")
                continue
            name = a.get("name")
            if not isinstance(name, str) or not name.strip():
                failures.append(f"math_proof assertions[{i}] missing name")
                continue
            passed = a.get("passed")
            if passed is False:
                failed_assertions.append(_format_failed_assertion(a))
            elif passed is not True:
                failures.append(f"math_proof assertion {name.strip()} missing boolean passed")
    failures.extend(failed_assertions)
    if not _is_int(checked) or checked < 1:
        failures.append("math_proof checked must be >= 1")
    elif isinstance(assertions, list) and len(assertions) != checked:
        failures.append(f"math_proof checked ({checked}) != assertions count ({len(assertions)})")
    if not _is_int(failed) or failed < 0:
        failures.append("math_proof failed must be a non-negative integer")
    elif failed != len(failed_assertions):
        if failed > 0 and not failed_assertions:
            failures.append(f"math_proof reports {failed} failed assertion(s)")
        else:
            failures.append(f"math_proof failed ({failed}) != failing assertions ({len(failed_assertions)})")
    if mp.get("passed") is not True and not failures:
        failures.append("math_proof passed is not true")
    captures = record.get("captures") or []
    if isinstance(captures, list) and captures:
        failures.extend(frame_failures(captures, (record.get("baseline") or {}).get("themes") or {}))
    for run in record.get("runs") or []:
        if not isinstance(run, dict):
            continue
        note = run.get("note")
        if isinstance(note, str) and note:
            hit = load_failure_of(note.splitlines())
            if hit:
                failures.append(f"load failure ({hit[0]}): {hit[1]}")
    return failures


def _math_success_desc(record: dict) -> str:
    """Crisp <=140-char commit-status description for a passing math_proof record."""
    suite = record.get("suite") or MATH_PROOF_SUITE
    mp = record["math_proof"]
    assertions = mp["assertions"]
    checked = mp["checked"]
    passed = sum(1 for a in assertions if isinstance(a, dict) and a.get("passed") is True)
    took = (record.get("timing") or {}).get("push_to_proof_s")
    tail = f", {int(took)}s push to proof" if took else ""
    head = f"{suite} at this head: {passed}/{checked} invariants passed"
    items = []
    for a in assertions:
        name = str(a["name"]).strip()
        if "actual" in a and a["actual"] is not None:
            unit = str(a.get("unit") or "").strip()
            items.append(f"{name}={_format_math_value(a['actual'], unit)}")
        else:
            items.append(name)
    budget = 140 - len(head) - len(tail) - 3
    shown: list[str] = []
    for i, item in enumerate(items):
        more = i + 1 < len(items)
        cand = ", ".join([*shown, item])
        if len(cand) + (len(", ...") if more else 0) <= budget:
            shown.append(item)
        else:
            break
    if shown:
        detail = ", ".join(shown) + (", ..." if len(shown) < len(items) else "")
        return f"{head} ({detail}){tail}"[:140]
    return f"{head}{tail}"[:140]


def verdict(need: str, body: str, records: dict[str, dict | None], added_ui: list[str], pr: str | int = "N",
            off: bool = False, title: str = "") -> tuple[str, str]:
    """The (state, description) for a head. RECORDS: suite -> the newest trusted record at the head (proof_record.find)."""
    if off:
        return "success", "UI proof is off (vars.CI_UI_PROOF=0)"
    if not need:
        return "success", "Touches nothing a user sees (docs, copy, tests, CI, iOS has cmux/ios-fast)"
    m = DECLARED_NONE.search(body or "")
    if m:
        why = m.group("why").strip(" )") or "no reason given"
        return "success", f"{DECLARED_PREFIX}: {why}"[:140]
    preview = PREVIEW.format(pr=pr)
    got = [r for s in suites_for(need) if (r := records.get(s))]
    # A rerun can read a pass posted by an older engine. Check the evidence it actually recorded.
    checked = []
    for r in got:
        failures = list(frame_failures(r.get("captures") or [], (r.get("baseline") or {}).get("themes") or {}))
        if r.get("math_proof") is not None or (r.get("suite") == MATH_PROOF_SUITE and r.get("verdict") == "pass"):
            for f in math_proof_failures(r):
                if f not in failures:
                    failures.append(f)
        checked.append((r, failures))
    passing = [r for r, failures in checked if r.get("verdict") == "pass" and not failures]
    if got and not passing:
        for _, failures in checked:
            if failures:
                return "failure", f"UI proof failed: {'; '.join(failures)}"[:140]
        if label := record_infra(got):
            return look_infra(label, pr)
        failed = [x["name"] for x in got[0].get("runs", []) if x.get("result") in ("fail", "error")]
        return "failure", f"UI proof at this head failed: {', '.join(failed) or 'see the record'}"[:140]
    diffed = [r for r in passing if (r.get("visual") or {}).get("diffed")]
    math_passing = [r for r in passing if has_math_proof(r)]
    video = body_video(body) or any((r.get("visual") or {}).get("video") or r.get("video") for r in passing)
    new_visible = bool(added_ui and not DECLARED_NOT_NEW.search(body or ""))
    if math_passing and not new_visible:
        best_math = max(math_passing, key=lambda r: (r["math_proof"]["checked"], len(r.get("captures") or [])))
        return "success", _math_success_desc(best_math)
    if not diffed and math_passing and new_visible:
        best_math = max(math_passing,
                        key=lambda r: (max(len(r.get("captures") or []), len(_valid_math_renders(r))),
                                       r["math_proof"]["checked"]))
        visual_shots = max(len(best_math.get("captures") or []), len(_valid_math_renders(best_math)))
        if visual_shots < MIN_GALLERY:
            return "pending", f"New visible UI needs {MIN_GALLERY}+ gallery captures at this head; {preview}"[:140]
        if not video:
            return "failure", (f"{NO_VIDEO}: the look at this head recorded none and the body has none; "
                               f"{LOOK_CMD.format(pr=pr)} --video, or put one in the body")[:140]
        return "success", _math_success_desc(best_math)
    if not diffed:
        for r, failures in checked:
            if has_math_proof(r) and (r.get("verdict") != "pass" or failures) and not record_infra([r]):
                if failures:
                    return "failure", f"UI proof failed: {'; '.join(failures)}"[:140]
                failed = [x["name"] for x in r.get("runs", []) if x.get("result") in ("fail", "error")]
                return "failure", f"UI proof at this head failed: {', '.join(failed) or 'see the record'}"[:140]
    if not diffed and not added_ui and FIX_TITLE.search(title or ""):
        if video:
            return "success", FIX_NO_LOOK
        # The look (with its video) still comes; the sweep turns this into a look failure past STALE_HOURS.
        return "pending", (f"{NO_VIDEO}: a fix lands without a look but not without a video (body or look); "
                           f"{LOOK_CMD.format(pr=pr)}")[:140]
    if not diffed:
        what = "no screens diffed against NIGHTLY" if passing else "no look at this head"
        return "pending", f"Visual change, {what}: {LOOK_CMD.format(pr=pr)}; {preview}"[:140]
    best = max(diffed, key=lambda r: len(r.get("captures") or []))
    if new_visible:
        # A passing diffed look with MIN_GALLERY+ captures and a video proves completeness automatically: no manual
        # `Visible-UI: complete` line is required (DECLARED_COMPLETE stays recognized for backwards compatibility,
        # and `Visible-UI: none (WHY)` remains the escape hatch when an added file is not new visible UI).
        if len(best.get("captures") or []) < MIN_GALLERY:
            return "pending", f"New visible UI needs {MIN_GALLERY}+ gallery captures at this head; {preview}"[:140]
    if not video:
        return "failure", (f"{NO_VIDEO}: the look at this head recorded none and the body has none; "
                           f"{LOOK_CMD.format(pr=pr)} --video, or put one in the body")[:140]
    v = best.get("visual") or {}
    took = (best.get("timing") or {}).get("push_to_proof_s")
    return "success", (f"{best['suite']} at this head: {v.get('screens', 0)} screens, {v.get('changed', 0)} changed "
                       f"vs NIGHTLY" + (f", {int(took)}s push to proof" if took else ""))[:140]


# --- PNG pixel diff (8-bit RGB or RGBA, not interlaced: what screencapture writes) --------------------------------

def png_rgba(data: bytes) -> tuple[int, int, int, bytes] | None:
    """(width, height, channels, raw rows unfiltered) or None for a PNG this reader does not decode."""
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return None
    at, idat, ihdr = 8, [], None
    while at + 8 <= len(data):
        size = int.from_bytes(data[at:at + 4], "big")
        tag = data[at + 4:at + 8]
        chunk = data[at + 8:at + 8 + size]
        if tag == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", chunk)
        elif tag == b"IDAT":
            idat.append(chunk)
        at += 12 + size
    if not ihdr:
        return None
    w, h, depth, color, _, _, interlace = ihdr
    channels = {2: 3, 6: 4}.get(color)
    if depth != 8 or channels is None or interlace:
        return None
    raw = zlib.decompress(b"".join(idat))
    stride = w * channels
    out = bytearray(h * stride)
    prev = bytearray(stride)
    pos = 0
    for y in range(h):
        f = raw[pos]
        line = bytearray(raw[pos + 1:pos + 1 + stride])
        pos += 1 + stride
        if f == 1:
            for i in range(channels, stride):
                line[i] = (line[i] + line[i - channels]) & 255
        elif f == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 255
        elif f == 3:
            for i in range(stride):
                left = line[i - channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 255
        elif f == 4:
            for i in range(stride):
                a = line[i - channels] if i >= channels else 0
                b = prev[i]
                c = prev[i - channels] if i >= channels else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                line[i] = (line[i] + pred) & 255
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return w, h, channels, bytes(out)


def diff_ratio(before: bytes, after: bytes, tolerance: int = 8) -> float | None:
    """The share of pixels whose colour moved past TOLERANCE in any channel (1.0 when the sizes differ); None when
    either is a PNG this reader does not decode (the capture is then compared by its digest only)."""
    a, b = png_rgba(before), png_rgba(after)
    if a is None or b is None:
        return None
    if a[:2] != b[:2]:
        return 1.0
    w, h = a[0], a[1]
    ca, cb, pa, pb = a[2], b[2], a[3], b[3]
    changed = 0
    for i in range(w * h):
        x, y = pa[i * ca:i * ca + 3], pb[i * cb:i * cb + 3]
        if x != y and max(abs(x[0] - y[0]), abs(x[1] - y[1]), abs(x[2] - y[2])) > tolerance:
            changed += 1
    return round(changed / (w * h), 6) if w * h else 0.0


# --- the record of a hot-verify look -------------------------------------------------------------------------------

# --- load failures: a shot that shows the app's error screen, not the change ----------------------------------------
# One list. Each entry is (name, regex) matched against a line of text the run read off a shot (the worker's OCR,
# text.json) or off the page (the DOM snapshot's text, the console). To add one: append the marker as the page or
# the dev server prints it, with a test in tests/test_ci_ui_proof_verdict.py that feeds it a line. Keep them
# specific: a word a healthy screen can hold ("error" in a settings label) is not a marker.
LOAD_FAILURE_MARKERS = (
    ("vite import error", re.compile(r"Failed to resolve import\b", re.I)),
    ("vite error overlay", re.compile(r"\[plugin:vite[:\]]|vite-error-overlay|Internal server error", re.I)),
    ("module load failure", re.compile(r"Failed to fetch dynamically imported module|error loading dynamically imported "
                                       r"module|Importing a module script failed|Unexpected token '<'", re.I)),
    ("unhandled page error", re.compile(r"Uncaught (?:\w*Error|SyntaxError|ReferenceError)|Unhandled (?:Runtime )?"
                                        r"(?:Error|Rejection)|Application error: a client-side exception", re.I)),
    ("error boundary", re.compile(r"Something went wrong\b.*(?:reload|try again)|Minified React error|"
                                  r"The above error occurred in", re.I)),
    ("page did not load", re.compile(r"ERR_CONNECTION_REFUSED|This site can.t be reached|Could not load the (?:agent )?pane|"
                                     r"Failed to load the page", re.I)),
)


def load_failure_of(lines) -> tuple[str, str] | None:
    """(marker name, the line) of the first LOAD_FAILURE_MARKERS hit in LINES, else None."""
    for line in lines:
        text = str(line)
        for name, pattern in LOAD_FAILURE_MARKERS:
            if pattern.search(text):
                return name, " ".join(text.split())[:160]
    return None


def read_json(path: Path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


def load_check(out: Path) -> tuple[list[str], list[str]]:
    """(failures, unverified) of the look's shots in OUT, from what the run itself read: text.json (the worker's
    OCR of each PNG and of the video's frames: {file: {text: [lines] | null}}), each shot's DOM snapshot
    (OUT/<shot>.dom.json, the page's text) and the page console (page/console.jsonl, marker lines only, not every
    error: a healthy page logs some). A failure names the shot and the marker. A shot nothing could read is
    unverified, which does not fail the look: a look run by hand has no text reader, and a missing reader is not
    evidence of a broken page. It is said in the record's note, so a reader sees it was not checked."""
    texts = read_json(out / "text.json")
    texts = texts if isinstance(texts, dict) else {}
    failures, unverified = [], []
    for shot in sorted([*(out / "after").glob("*.png"), *(out / "steps").glob("*.png"),
                        *(out / "flow").glob("after-*.png"), *(out / "flows").glob("*.png")]):
        name = f"{shot.parent.name}/{shot.name}"
        read, hit = False, None
        entry = texts.get(name)
        if isinstance(entry, dict) and isinstance(entry.get("text"), list):
            read, hit = True, load_failure_of(entry["text"])
        dom = read_json(shot.with_suffix(".dom.json"))
        if isinstance(dom, dict) and isinstance(dom.get("text"), str):
            read = True
            hit = hit or load_failure_of(dom["text"].splitlines() or [dom["text"]])
        if hit:
            failures.append(f"{name} shows a load failure ({hit[0]}): {hit[1]}")
        elif not read:
            unverified.append(name)
    for name, entry in sorted(texts.items()):
        if name.endswith(".mp4") and isinstance(entry, dict) and isinstance(entry.get("text"), list):
            hit = load_failure_of(entry["text"])
            if hit:
                failures.append(f"{name} shows a load failure ({hit[0]}): {hit[1]}")
    console = out / "page" / "console.jsonl"
    try:
        lines = [json.loads(l) for l in console.read_text().splitlines() if l.strip()]
    except (OSError, ValueError):
        lines = []
    hit = load_failure_of(json.dumps(l.get("args") or l.get("text") or l.get("message") or l) for l in lines)
    if hit:
        failures.append(f"the page console logged a load failure ({hit[0]}): {hit[1]}")
    return failures, unverified


def chief_only(receipt: dict) -> str | None:
    """Why the look's shots are the Chief intro screen and not the change's (scripts/ci/ui_shot_check.py), or None.
    Only a look that knew the `cmux ui goto` routes (its receipt has `route`) is held to it: an older hot-verify never
    tried to open the screen. Leo, 2026-12-08: "you guys need to be able to directly go form one place to the other."
    """
    if not isinstance(receipt, dict) or "route" not in receipt:
        return None
    # Imported here: the gate, status and sweep jobs check out only this file and its helpers (pr-router.yml's
    # sparse lists); `record` (hot-verify's publish job) has ui_shot_check, ui_routes and the routes table too.
    import ui_shot_check  # noqa: PLC0415
    try:
        return ui_shot_check.problem(list((receipt.get("plan") or {}).get("changed") or []), receipt)
    except ui_shot_check.ui_routes.RouteError:
        return None


# What a look that could not reach the change's Settings page says next (scripts/cmux-next/ui_routes.py SURFACE_NEXT).
SURFACE_NEXT = "next step: add click-through steps (state64) or `Visual: none (WHY)`"


def shot_text(out: Path, name: str) -> str | None:
    """The text read off shot NAME (the worker's OCR in text.json, else the shot's DOM snapshot), None unread."""
    texts = read_json(out / "text.json")
    entry = texts.get(name) if isinstance(texts, dict) else None
    if isinstance(entry, dict) and isinstance(entry.get("text"), list):
        return "\n".join(str(line) for line in entry["text"])
    dom = read_json((out / name).with_suffix(".dom.json"))
    return dom["text"] if isinstance(dom, dict) and isinstance(dom.get("text"), str) else None


def surface_problem(receipt: dict, out: Path, captures: list[dict]) -> str | None:
    """Why a look at a Settings page (receipt route.surface, hot-verify.py settings_route) is no look at the change,
    or None. Never a silent pending: a page no one could name, a page the look did not get to, a shot that does not
    show the page's row, and before and after shots of that page that are the same pixels each fail the record with
    their reason. Leo, 2026-12-15, on cutting the gate's noise (cmux#83006, #83948, #84001: Settings opened on General, the
    shots matched, and nothing was posted)."""
    route = receipt.get("route") if isinstance(receipt, dict) else None
    surface = route.get("surface") if isinstance(route, dict) else None
    if not isinstance(surface, dict):
        return None
    name = surface.get("name") or "the change's Settings page"
    if route.get("unreached"):
        return str(route["unreached"])
    if not route.get("arrived"):
        why = route.get("note") or "the step that opens it did not answer"
        return f"{LOOK_FAILED}: could not reach {name} ({why}); {SURFACE_NEXT}"
    row = str(surface.get("row") or "")
    shown = shot_text(out, "after/light.png")
    if row and shown is not None and row.lower() not in " ".join(shown.split()).lower():
        return (f"{LOOK_FAILED}: could not reach {name} (after/light.png does not show its row {row!r}); "
                f"{SURFACE_NEXT}")
    pairs = [c for c in captures if c.get("verdict") in ("same", "changed")]
    if pairs and all(c["verdict"] == "same" for c in pairs):
        return (f"the change is not visible on {name}: before and after are the same pixels "
                f"({', '.join(c['name'] for c in pairs)}); show it with click-through steps (state64), or say "
                "`Visual: none (WHY)`")
    return None


def suite_of(plan: dict | None) -> str:
    """gui-flows when the look put Rust in (NEXT's daemon and GUI), web-flows for a web-only layer, else mac-flows. A
    look that built the head app for its Swift (plan "build") shot that app: mac-flows, though its hot-swap layers
    read ["web"]; as web-flows a Swift change's gate, which reads only gui-flows and mac-flows, never saw it (#61705)."""
    layers = (plan or {}).get("layers") or []
    if "rust" in layers:
        return "gui-flows"
    if (plan or {}).get("build"):
        return "mac-flows"
    return "web-flows" if layers == ["web"] else "mac-flows"


def build_record(out: Path, *, repo: str, pr: int, head: str, suite: str | None = None, base_sha: str = "",
                 pushed_at: float | None = None, now: float | None = None) -> dict:
    """The proof record of hot-verify.py look's --out DIR (receipt.json, before/, after/, steps/, video.mp4). Any
    capture that writes the same layout counts: a Swift change, which the look cannot hot-swap, shoots NIGHTLY into
    before/ and the PR's build into after/ (no receipt.json then: pass --suite mac-flows)."""
    path = out / "receipt.json"
    receipt = json.loads(path.read_text()) if path.is_file() else {}
    plan = receipt.get("plan") or {}
    captures, baselined, changed = [], 0, 0
    # Keep both before hashes even when a corresponding after shot is missing.
    themes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
              for p in (out / "before/light.png", out / "before/dark.png") if p.is_file()}
    shots = sorted((out / "after").glob("*.png")) + sorted((out / "steps").glob("*.png"))
    # A look flow's own screens, each against its before pass (frame_failures judges a flow look by these).
    shots += sorted((out / "flow").glob("after-*.png"))
    for shot in shots:
        data = shot.read_bytes()
        name = f"{shot.parent.name}/{shot.name}"
        before = (out / "before" / shot.name if shot.parent.name == "after"
                  else shot.with_name("before-" + shot.name.removeprefix("after-")) if shot.parent.name == "flow"
                  # A step shot's pair: the same step on NIGHTLY's copy (hot-verify.py look runs the steps on both).
                  else out / "before" / "steps" / shot.name
                  if shot.parent.name == "steps" and (out / "before" / "steps" / shot.name).is_file()
                  else None)
        cap = {"name": name, "sha256": hashlib.sha256(data).hexdigest(), "verdict": "unbaselined", "diff_ratio": None}
        if before is not None and before.is_file():
            baselined += 1
            baseline = before.read_bytes()
            ratio = diff_ratio(baseline, data)
            same = (ratio == 0.0) if ratio is not None else (baseline == data)
            cap["diff_ratio"] = ratio
            cap["verdict"] = "same" if same else "changed"
            changed += 0 if same else 1
        elif before is not None:
            cap["verdict"] = "new"
        captures.append(cap)
    math_path = out / "math-proof.json"
    math_proof = read_json(math_path) if math_path.is_file() else receipt.get("math_proof")
    math_only = suite == MATH_PROOF_SUITE or (suite is None and isinstance(math_proof, dict) and not shots)
    errors = list(receipt.get("errors") or [])
    # Every error the look reported is a fleet fault: the look did not run, which is no verdict on the change.
    labels = [infra_reason(str(e)) for e in errors if not INFRA_FOLLOWS.search(str(e))]
    infra = labels[0] if labels and all(labels) else ""
    step_pairs = any(c["name"].startswith("steps/") and c["verdict"] in ("same", "changed") for c in captures)
    if not math_only and not (out / "after" / "light.png").is_file() and not step_pairs:
        # Name the file and the layout the gate reads: a fail with no note sends the reader into the CI log.
        found = ", ".join(sorted(p.name for p in (out / "after").glob("*.png"))) or "none"
        errors.insert(0, f"missing after/light.png (after/ has: {found}); expected layout: before/{{light,dark}}.png, "
                         "after/{light,dark}.png, optional steps/*.png, video.mp4, receipt.json")
    broken, unverified = load_check(out)
    broken.extend(frame_failures(captures, themes))
    if math_proof is not None or math_only:
        for mf in math_proof_failures({"math_proof": math_proof, "captures": captures, "baseline": {"themes": themes}}):
            if mf not in broken:
                broken.append(mf)
    stuck = chief_only(receipt)
    if stuck:
        broken.append(stuck)
    unseen = surface_problem(receipt, out, captures)
    if unseen:
        broken.insert(0, unseen)
    errors = broken + errors  # the load failure first: the note is cut at 300 characters
    looked = (True if math_only else bool(shots)) and not errors
    # With no shot taken, a load failure read off the look's own screen recording is the desktop the fleet fault
    # left (no page was ever served), not the change's page: cmux#85321's recording read "This site can't be reached"
    # after the engine never started the web overlay.
    knock_on = not shots and all(b.startswith(".recording-") for b in broken)
    infra = "" if looked or (broken and not knock_on) else infra
    run_name = MATH_PROOF_SUITE if math_only else "look"
    runs = [{"name": run_name, "result": "pass" if looked else "error" if infra else "fail",
             "mode": ",".join(plan.get("layers") or []), "seconds": (receipt.get("phases") or {}).get("total"),
             **({"reason": INFRA_REASON + infra} if infra else {}),
             **({"note": "; ".join(errors)[:300]} if errors else
                {"note": f"unverified, no text read off: {', '.join(unverified)}"[:300]} if unverified else {})}]
    for step in receipt.get("steps") or []:
        if isinstance(step, dict) and step.get("name"):
            ok = step.get("ok", not step.get("error"))
            why = str(step.get("error") or step.get("answer") or "")
            # A shot screencapture refused (its answer holds the LookError) did not run; any other failure is a fail.
            # Only a shot step's answer is hot-verify's own: an rpc, action or cmux step's is the app's, whatever
            # words it quotes, so the step's recorded kind decides (hot-verify run_steps writes it).
            fault = "" if ok or step.get("kind") != "shot" else infra_reason(why)
            runs.append({"name": f"step {step['name']}", "result": "pass" if ok else "error" if fault else "fail",
                         **({"reason": INFRA_REASON + fault} if fault else {}),
                         **({"note": why[:200]} if why and not ok else {})})
    # The look's video.mp4, else a flow's own (flow/after.mp4, flow/before.mp4) or a steps clip (clips/NAME.mp4).
    films = [p for p in [out / "video.mp4", *sorted((out / "flow").glob("*.mp4")), *sorted((out / "clips").glob("*.mp4"))]
             if p.is_file() and p.stat().st_size > 0]
    video = bool(films)
    now = time.time() if now is None else now
    timing = {"proof_at": dt.datetime.fromtimestamp(now, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
    if pushed_at:
        timing["pushed_at"] = dt.datetime.fromtimestamp(pushed_at, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        timing["push_to_proof_s"] = round(now - pushed_at, 1)
    record = {
        "kind": proof_record.KIND, "version": proof_record.VERSION,
        "suite": suite or (MATH_PROOF_SUITE if math_only else suite_of(plan)), "repo": repo,
        "pr": int(pr), "head_sha": head, "base_sha": base_sha or plan.get("base") or "", "merged_base": False,
        "selection": {"flows": [c["name"] for c in captures], "layers": plan.get("layers") or []},
        "runs": runs, "captures": captures,
        "baseline": {"source": "nightly", "themes": themes, "sha": (receipt.get("app") or {}).get("commit") or "",
                     "version": (receipt.get("app") or {}).get("version") or ""},
        "visual": {"screens": len(captures), "baselined": baselined, "changed": changed, "video": video,
                   "diffed": baselined > 0},
        "video": films[0].relative_to(out).as_posix() if films else None,
        "verdict": "pass" if all(r["result"] == "pass" for r in runs) else "fail",
        "timing": timing, "tool": "scripts/cmux-next/hot-verify.py look --record",
    }
    if math_proof is not None:
        record["math_proof"] = math_proof
    cov = _proof_coverage(receipt, captures, runs)
    if cov is not None:
        record["coverage"] = cov
    bad = proof_record.problems(record)
    if bad:
        raise ValueError("; ".join(bad))
    return record


def _load_proof_relevance():
    """Optional proof-relevance helper from scripts/cmux-next/proof_relevance.py (None in sparse jobs)."""
    cmux_next = HERE.parent / "cmux-next"
    if not (cmux_next / "proof_relevance.py").is_file():
        return None
    if str(cmux_next) not in sys.path:
        sys.path.insert(0, str(cmux_next))
    try:
        import proof_relevance  # noqa: PLC0415
    except ImportError:
        return None
    return proof_relevance


def _proof_coverage(receipt: dict, captures: list[dict], runs: list[dict]) -> dict | None:
    """Advisory proof-relevance coverage (None when unavailable or receipt has no plan.changed)."""
    plan = receipt.get("plan") if isinstance(receipt, dict) else None
    if not isinstance(plan, dict) or not isinstance(plan.get("changed"), list):
        return None
    mod = _load_proof_relevance()
    return mod.analyze_proof(None, receipt, captures, runs) if mod is not None else None


def _coverage_line(record: dict) -> str:
    cov = record.get("coverage")
    if not isinstance(cov, dict):
        return ""
    mod = _load_proof_relevance()
    if mod is not None:
        line = mod.format_coverage_markdown(cov)
        return f"\n\n{line}" if line else ""
    status = str(cov.get("status") or "")
    if status in ("", "unknown", "no-visual-changes"):
        return ""
    summary_text = str(cov.get("summary") or "").strip()
    badge = f"**{status}**" if status in ("unchanged-generic-smoke", "generic-fallback") else f"`{status}`"
    line = f"Proof coverage: {badge} — {summary_text}" if summary_text else f"Proof coverage: {badge}"
    return f"\n\n{line}"


def _md_cell(value: object) -> str:
    return " ".join(str(value).replace("|", "\\|").split())


def _math_table(mp: dict) -> str:
    assertions = mp.get("assertions")
    if not isinstance(assertions, list) or not assertions:
        return ""
    rows = []
    for a in assertions:
        if not isinstance(a, dict):
            continue
        name = _md_cell(a.get("name") or "")
        unit = str(a.get("unit") or "").strip()
        actual = _md_cell(_format_math_value(a["actual"], unit)) if "actual" in a and a["actual"] is not None else ""
        op = str(a.get("op") or "").strip()
        if "expected" in a and a["expected"] is not None:
            expected = _md_cell(f"{op} {_format_math_value(a['expected'], unit)}".strip())
        else:
            expected = _md_cell(op)
        res = "pass" if a.get("passed") is True else "fail" if a.get("passed") is False else "unknown"
        rows.append(f"| `{name}` | `{actual}` | `{expected}` | {res} |")
    if not rows:
        return ""
    return "| invariant | actual | expected | result |\n|---|---|---|---|\n" + "\n".join(rows)


def summary(record: dict) -> str:
    mp = record.get("math_proof") if isinstance(record.get("math_proof"), dict) else None
    captures = record.get("captures") or []
    notes = "; ".join(str(r["note"]) for r in record.get("runs") or [] if r.get("note") and r.get("result") != "pass")
    if mp is not None and not captures:
        assertions = mp.get("assertions") if isinstance(mp.get("assertions"), list) else []
        checked = mp.get("checked", len(assertions))
        failed = mp.get("failed", 0)
        passed = sum(1 for a in assertions if isinstance(a, dict) and a.get("passed") is True)
        runner = str(mp.get("runner") or "").strip()
        runner_note = f" (runner: `{runner}`)" if runner else ""
        failures = math_proof_failures(record)
        if label := record_infra([record]):
            head = f"did not run ({INFRA_REASON}{label}, not the change): {notes}; rerun `{LOOK_CMD.format(pr=record['pr'])}`"
        elif record.get("verdict") != "pass" or failures:
            head = f"fail: {'; '.join(failures) or notes or 'a run failed'}"
        else:
            head = "pass"
        counts = f"{passed}/{checked} invariants passed" + (f", {failed} failed" if failed else "") + runner_note
        table = _math_table(mp)
        body = f"**UI proof** ({record['suite']}) at `{record['head_sha'][:12]}`: {head}\n\n{counts}."
        if table:
            body += f"\n\n{table}"
        return f"{body}{_coverage_line(record)}"
    v = record.get("visual") or {"screens": len(captures), "baselined": 0, "changed": 0, "video": False}
    rows = "\n".join(f"| `{c['name']}` | {c['verdict']} | {'' if c.get('diff_ratio') is None else c['diff_ratio']} |"
                     for c in captures)
    unverified = next((str(r["note"]) for r in record.get("runs") or [] if str(r.get("note", "")).startswith("unverified")), "")
    if label := record_infra([record]):
        # The fleet could not look: say so first, so no reader takes it for the change's failure.
        head = f"did not run ({INFRA_REASON}{label}, not the change): {notes}; rerun `{LOOK_CMD.format(pr=record['pr'])}`"
        counts = f"{v['screens']} screens taken"
    elif record["verdict"] != "pass":
        # A failing proof says why in its first line: the shots below are what was taken, not evidence the change works.
        head = f"fail: {notes or 'a run failed'}"
        counts = f"{v['screens']} screens taken, none to be read as the change"
    else:
        head = "pass"
        counts = (f"{v['screens']} screens, {v['baselined']} diffed against NIGHTLY "
                  f"{(record.get('baseline') or {}).get('sha', '')[:12]}, {v['changed']} changed")
    math_section = f"\n\n{table}" if mp is not None and (table := _math_table(mp)) else ""
    return (f"**UI proof** ({record['suite']}) at `{record['head_sha'][:12]}`: {head}\n\n{counts}"
            f"{', video' if v['video'] else ''}.{' (' + unverified + ')' if unverified else ''}\n\n"
            f"| capture | vs NIGHTLY | pixels changed |\n|---|---|---|\n{rows}{math_section}{_coverage_line(record)}")


# --- GitHub ---------------------------------------------------------------------------------------------------------

def api(path: str, token: str, method: str = "GET", body: dict | None = None):
    req = urllib.request.Request(f"https://api.github.com/{path.lstrip('/')}", method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                                          "X-GitHub-Api-Version": "2022-11-28"})
    # gh_http asks a read again after a refusal that can change; a write is sent once (its rule).
    _, raw, _ = gh_http.request(req, 20, raise_errors=True)
    return json.loads(raw or b"null")


def post_status(state: str, description: str, repo: str, sha: str, tokens: list[str], target_url: str = "") -> bool:
    # GitHub refuses a description with a character past U+FFFF ("doesn't accept 4-byte Unicode").
    description = " ".join(re.sub(r"[^\u0000-\uffff]", "", description).split())
    body = {"state": state, "context": STATUS_CONTEXT, "description": description[:140],
            **({"target_url": target_url} if target_url else {})}
    # A rate limit refuses before the call runs, so asking again cannot double the post (the rule of
    # gh_http.request_through_rate_limit; this file is checked out alone and cannot import it): when every token in a
    # round was rate limited, wait the limit out (a minute a round, ten minutes in all) instead of leaving the
    # status pending, which a land then waits on for hours (cmux#60053's cmux/ios-fast).
    # A token GitHub answers 401 (revoked or expired) is dead for the whole run: it is dropped, named by its slot in
    # TOKENS (never its value) in a ::warning:: so the dead secret gets rotated, and never counted as rate limited.
    # Tonight 2 of 3 tokens 401'd and the round never counted as "all limited", so the post gave up early.
    names = [n for n in os.environ.get("TOKEN_NAMES", "").split()]
    live = list(enumerate(tokens))
    limited_rounds = 0
    attempt = 0
    while live and attempt < 3 + limited_rounds and limited_rounds < 10:
        limited = 0
        for slot, token in list(live):
            try:
                api(f"repos/{repo}/statuses/{sha}", token, "POST", body)
                return True
            except urllib.error.HTTPError as e:
                why = ""
                try:  # the refusal's own words: "Forbidden" alone hid a spent hour
                    why = " " + e.read().decode("utf-8", "replace")[:200]
                except Exception:  # noqa: BLE001
                    pass
                print(f"{STATUS_CONTEXT}: post refused (HTTP {e.code}){why}", file=sys.stderr)
                if e.code == 401:
                    live.remove((slot, token))
                    name = names[slot] if slot < len(names) else f"TOKENS[{slot}]"
                    print(f"::warning title=Dead GitHub token::{name} answered 401 (revoked or expired); "
                          f"dropped for this run, rotate it", file=sys.stderr)
                    continue
                if e.code in (403, 429) and (e.headers.get("retry-after") or e.headers.get("x-ratelimit-remaining") == "0"
                                             or e.code == 429):
                    limited += 1
            except Exception as e:  # noqa: BLE001 - the next token, then the next round
                print(f"{STATUS_CONTEXT}: post refused ({type(e).__name__}: {e})", file=sys.stderr)
        if not live:
            break
        if limited == len(live):
            limited_rounds += 1
            time.sleep(60)
        else:
            time.sleep(5 * (attempt + 1))
        attempt += 1
    return False


def added_files() -> list[str]:
    """The paths the merge commit adds against its first parent (the base tip); [] when unread."""
    try:
        out = subprocess.run(["git", "diff", "--name-only", "--no-renames", "--diff-filter=A", "-z", "HEAD^1", "HEAD"],
                             check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return []
    return [p for p in out.split("\0") if p]


def _git_show_batch(specs: list[str], *, timeout: int = 60) -> dict[str, str] | None:
    """Read many `<rev>:<path>` git blobs in one `git cat-file --batch` call."""
    if not specs or any("\n" in s or "\r" in s for s in specs):
        return None
    payload = "".join(f"{s}\n" for s in specs).encode("utf-8")
    try:
        proc = run_bounded(["git", "cat-file", "--batch"], input=payload, capture_output=True, timeout=timeout)
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    stdout = proc.stdout if isinstance(proc.stdout, (bytes, bytearray)) else proc.stdout.encode("utf-8", errors="replace")
    out: dict[str, str] = {}
    pos = 0
    n = len(stdout)
    obj_types = (b"blob", b"tree", b"commit", b"tag")
    for s in specs:
        if pos >= n:
            break
        nl = stdout.find(b"\n", pos)
        if nl < 0:
            break
        header = stdout[pos:nl]
        pos = nl + 1
        parts = header.split(b" ")
        if len(parts) == 3 and parts[1] in obj_types and parts[2].isdigit():
            size = int(parts[2])
            body = stdout[pos:pos + size]
            pos += size + 1
            if parts[1] == b"blob":
                out[s] = body.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
    return out


def base_source(added: list[str]) -> str:
    """The first parent's text of each web or Swift source file the merge commit changes or deletes (not ADDED),
    joined; the place a component or Swift view a PR moves into its own file came from. "" when unread."""
    added_set = set(added)
    need_web = any(p.endswith(".tsx") and kind(p) == "web" for p in added)
    need_swift = any(p.endswith(".swift") and kind(p) == "app" for p in added)
    if not (need_web or need_swift):
        return ""
    targets = []
    for path in changed_files() or []:
        if path in added_set:
            continue
        is_web = need_web and path.startswith("webviews/") and path.endswith(TS_SOURCE_EXT)
        is_swift = need_swift and path.endswith(".swift") and kind(path) == "app"
        if not (is_web or is_swift):
            continue
        targets.append(path)
    if not targets:
        return ""
    specs = [f"HEAD^1:{path}" for path in targets]
    batched = _git_show_batch(specs, timeout=60) if len(targets) > 1 else None
    if batched is not None:
        return "\n".join(batched[s] for s in specs if s in batched)
    texts = []
    for s in specs:
        try:
            texts.append(run_bounded(["git", "show", s], check=True, capture_output=True, text=True,
                                     errors="replace", timeout=60).stdout)
        except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
            continue
    return "\n".join(texts)


def changed_files() -> list[str] | None:
    try:
        out = subprocess.run(["git", "diff", "--name-only", "--no-renames", "-z", "HEAD^1", "HEAD"],
                             check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return [p for p in out.split("\0") if p]


def show(path: str) -> str:
    """PATH's text at HEAD (a sparse checkout has not got it on disk; the blob filter fetches it)."""
    try:
        return run_bounded(["git", "show", f"HEAD:{path}"], check=True, capture_output=True, text=True,
                              errors="replace", timeout=60).stdout
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
        raise OSError(str(e)) from e


def show_both(path: str) -> list[str]:
    """PATH's texts at HEAD and at its first parent, whichever exist; OSError when neither is readable."""
    out = []
    for rev in ("HEAD", "HEAD^1"):
        try:
            out.append(run_bounded(["git", "show", f"{rev}:{path}"], check=True, capture_output=True, text=True,
                                      errors="replace", timeout=60).stdout)
        except subprocess.CalledProcessError:
            continue  # absent at that rev: added or deleted
        except subprocess.TimeoutExpired as e:
            raise OSError(str(e)) from e
    if not out:
        raise OSError(path)
    return out


def infra_reason(text: str | None) -> str:
    """The short name of the fleet fault TEXT (a look error or a could-not-run reason) reports, "" when none."""
    text, answered = (text or "").strip(), False
    for _ in range(4):
        wrap = INFRA_WRAP.match(text)
        if not wrap:
            break
        answered = answered or wrap.group().startswith('{"error": "')
        text = text[wrap.end():]
    # An app RPC answer holds a shot's LookError when screencapture refused; no controller outage ever reaches one,
    # so there the controller's or cmux-ci's words are the app's own.
    return next((name for name, pattern in INFRA_LOOK if pattern.match(text)
                 and not (answered and name != "no screen capture")), "")


def answer_record(comments: list[dict], suite: str, sha: str, bots=(), can_write=None) -> dict | None:
    """proof_record.find, except that a look the fleet could not run (record_infra) answers only when nothing else
    at SHA does: a newer infra record must not hide the suite's earlier product failure, nor its pass."""
    answers = [c for c in comments if not record_infra([proof_record.parse(c.get("body") or "") or {}])]
    return (proof_record.find(answers, suite, sha, bots, can_write)
            or proof_record.find(comments, suite, sha, bots, can_write))


def record_infra(records: list[dict]) -> str:
    """The fleet fault (infra_reason's name) behind RECORDS when every run they hold that did not pass is a look
    that did not run for it (result "error", reason "infra: ..."); "" when any is the change's own failure."""
    unpassed = [x for r in records for x in r.get("runs") or [] if x.get("result") != "pass"]
    if unpassed and all(x.get("result") == "error" and str(x.get("reason") or "").startswith(INFRA_REASON)
                        for x in unpassed):
        return str(unpassed[0]["reason"])[len(INFRA_REASON):]
    return ""


def look_infra(label: str, pr: str | int = "N") -> tuple[str, str]:
    """The (pending, description) of a look the fleet could not run (LABEL: infra_reason's name)."""
    return "pending", f"{LOOK_INFRA}{label}, not the change); {LOOK_CMD.format(pr=pr)}"[:140]


def look_failed(reason: str, pr: str | int = "N", again: bool = False) -> tuple[str, str]:
    """The (state, description) of a look that could not run: failure, with its reason and the next step; a fleet
    fault (infra_reason) is pending instead, since it says nothing about the change."""
    if label := infra_reason(reason):
        return look_infra(label, pr)
    why = " ".join((reason or "no reason given").split())
    then = "one more look is queued" if again else LOOK_CMD.format(pr=pr)
    # A look that could not run is no verdict on the PR. With one more look started, that look answers: the status
    # stays pending (the land waits, the stale sweep bounds it at 6 h); the second look's own result run, which
    # starts no third, posts the failure. Without one, nothing is coming and the failure stands.
    return ("pending" if again else "failure"), f"{LOOK_FAILED}: {why}; {then}"[:140]


def look_failed_unless_declared(body: str | None, reason: str, pr: str | int = "N",
                                again: bool = False) -> tuple[str, str]:
    """A look that could not run, unless the body says `Visual: none (WHY)`: that head needs no look, so the
    gate's own success stands. cmux#39287 declared none, yet a look queued before the line sat 3 h with no fleet
    Mac and its failure turned the gate red and stopped the land (2026-11-28)."""
    if DECLARED_NONE.search(body or ""):
        return verdict("web", body or "", {}, [], pr)
    return look_failed(reason, pr, again)


def pr_body(repo: str, pr: str | int, tokens: list[str]) -> str | None:
    """The PR's body over the first token that reads it; None when none does (the failure then posts as before)."""
    for token in tokens:
        try:
            return (api(f"repos/{repo}/pulls/{pr}", token) or {}).get("body") or ""
        except Exception:  # noqa: BLE001 - the next token
            continue
    return None


def look_reason(env) -> str:
    """Why a result run made no record, from the publish job's step outputs (env names as in the workflow)."""
    reason = " ".join(env.get("REASON", "").split())
    if env.get("RESULT_OUTCOME") == "failure":
        return "the look's result was not read"
    if env.get("TAR") == "false":
        return reason or "the fleet sent no result"
    if env.get("NEEDS_BUILD") == "true":
        return "the look needs a build of this head first"
    if env.get("NOTHING") == "true":
        return "the look drew nothing"
    if env.get("NO_RECEIPT") == "true":
        return "the look's pictures came without a receipt"
    if env.get("STAGE_OUTCOME") == "failure":
        # Why the stage stopped, when it said (`hot-verify-ci.py`'s worker_stop: e.g. the fleet refused to build a
        # head that does not compile, #78469 2026-12-09); the pictures were never made, so "not unpacked" misled.
        stop = " ".join(env.get("STOP", "").split()).removeprefix("hot-verify-ci: ")
        return stop[:400] if stop else "the look's pictures were not unpacked"
    return reason or "the look made no record"


def settled_success(status: dict | None) -> bool:
    """Whether cmux/ui-proof already reads success at this head (the router's UI-free success, a `Visual: none`
    bypass, or a passing record). A look that could not run answers a question a success has closed: it must not
    turn that success into failure (cmux#64036: router success 04:43Z, then "no fleet Mac took the look" 07:45Z,
    "queue was full" 08:03Z, "pictures came without a receipt" 09:49Z; the newest status won and refused the merge).
    A pending or absent status is not settled: the look failure still bounds a real UI PR's unanswered look."""
    return bool(status and status.get("state") == "success")


DECLARED_PREFIX = "Declared no visual change"


def keeps_declared(state: str, status: dict | None) -> bool:
    """Whether a route `pending` for this head must not be posted: the head's cmux/ui-proof already reads the PR
    body's declared no visual change. The route's pending (pr_router.ui_status) is posted on every event, and the
    gate job after it reposts the verdict, so the declared success flapped success -> pending -> success within
    ~60 s on cmux#80531 (334fde8736ab, 23:41Z 2026-12-11) and land-judge read the pending: red_not_excused. The
    gate job still runs after the route and rewrites the status if the declaration was removed."""
    return bool(state == "pending" and status and status.get("state") == "success"
                and (status.get("description") or "").startswith(DECLARED_PREFIX))


def kept_look_failure(status: dict | None) -> tuple[str, str] | None:
    """A look failure already posted at this head (STATUS: the combined status' cmux/ui-proof entry), which a gate
    rerun with no record keeps: a body edit must not turn it back into a pending nothing will answer."""
    if status and status.get("state") == "failure" and (status.get("description") or "").startswith(LOOK_FAILED):
        return "failure", status["description"]
    return None


def current_status(repo: str, sha: str, token: str) -> dict | None:
    got = api(f"repos/{repo}/commits/{sha}/status?per_page=100", token) or {}
    return next((s for s in got.get("statuses") or [] if s.get("context") == STATUS_CONTEXT), None)


def stale_pending(prs: list[dict], now: dt.datetime, hours: float = STALE_HOURS) -> list[dict]:
    """The open PRs (PRS: graphql nodes, number, headRefOid, the head's cmux/ui-proof context) whose cmux/ui-proof
    has been pending longer than HOURS."""
    out = []
    for pr in prs:
        ctx = (((pr.get("commits") or {}).get("nodes") or [{}])[0].get("commit") or {}).get("status") or {}
        ctx = ctx.get("context") or {}
        # Only a pending that waits on a look: "Visual change, ...", or a look that could not run while one more look
        # runs (look_failed(again=True)); "say Visible-UI: complete" waits on the author. cmux#77485 (2026-12-12): the
        # second look sat queued with no display worker free, and its "UI look could not run" pending had no bound.
        desc = str(ctx.get("description") or "")
        if ctx.get("state") != "PENDING" or not ctx.get("createdAt") or \
                not (desc.startswith(LOOK_WAIT) or desc.startswith(LOOK_FAILED)):
            continue
        at = dt.datetime.fromisoformat(ctx["createdAt"].replace("Z", "+00:00"))
        if now - at > dt.timedelta(hours=hours):
            out.append({"pr": pr["number"], "sha": pr["headRefOid"], "since": ctx["createdAt"],
                        "description": ctx.get("description") or ""})
    return out


def refused_posts(prs: list[dict], now: dt.datetime, after_s: int = POST_RETRY_AFTER_S) -> list[dict]:
    """The open PRs (as stale_pending reads them) whose cmux/ui-proof is a pending POST_REFUSED older than AFTER_S:
    their look built a record GitHub refused to take, and rerunning the run that built it posts it."""
    out = []
    for pr in prs:
        ctx = (((pr.get("commits") or {}).get("nodes") or [{}])[0].get("commit") or {}).get("status") or {}
        ctx = ctx.get("context") or {}
        if ctx.get("state") != "PENDING" or not ctx.get("createdAt") or \
                not str(ctx.get("description") or "").startswith(POST_REFUSED):
            continue
        run = re.search(r"/actions/runs/(\d+)", ctx.get("targetUrl") or "")
        at = dt.datetime.fromisoformat(ctx["createdAt"].replace("Z", "+00:00"))
        if run and now - at > dt.timedelta(seconds=after_s):
            out.append({"pr": pr["number"], "sha": pr["headRefOid"], "since": ctx["createdAt"], "run": run.group(1),
                        "description": ctx.get("description") or ""})
    return out


POST_RERUNS_MAX = 3  # past this many reruns of one run the post is failure, saying so: a token is broken, not spent


def rerun_run(repo: str, run: str, tokens: list[str]) -> str:
    """Rerun every job of RUN (the result run that built a record it could not post) with the first token allowed;
    "gave up" once RUN has run 1 + POST_RERUNS_MAX times."""
    try:
        attempt = int(proof_record.with_tokens(lambda t: api(f"repos/{repo}/actions/runs/{run}", t), tokens)
                      .get("run_attempt") or 1)
    except Exception as e:  # noqa: BLE001 - unread: the next sweep asks again
        return f"run {run} unread ({type(e).__name__})"
    if attempt > POST_RERUNS_MAX:
        return f"gave up: run {run} refused its post on {attempt} attempts"
    for token in tokens:
        try:
            api(f"repos/{repo}/actions/runs/{run}/rerun", token, "POST", {})
            return f"reran run {run}"
        except Exception as e:  # noqa: BLE001 - the next token
            print(f"{STATUS_CONTEXT}: rerun of run {run} refused ({refusal(e)[0][:200]})", file=sys.stderr)
    return f"run {run} not rerun"


def answered_failures(prs: list[dict]) -> list[dict]:
    """The open PRs (as stale_pending reads them) whose cmux/ui-proof is a look failure (LOOK_FAILED) or a record's
    failure (RECORD_FAILED): a record posted after it answers it, and only a gate rerun reads that record.
    2026-12-14, cmux#81988 (fde3a4199f): the gate posted "UI proof at this head failed: look" at 22:45Z over a failing
    web-flows record, a hot-verify look passed and its trusted record landed at 23:38Z, and nothing reran the gate:
    the sweep reread only look failures, so the older record's failure stood over the newer pass.
    Only a PR updated after its failure is read: a record is a comment, and a comment moves the PR's updatedAt. Every
    open PR's record failure read the comments each pass and ran the sweep past its job's 5 min (2026-12-15).
    2026-11-28, cmux#63752: the sweep posted
    "no look result within 6 h" at 11:25Z, a fleet look passed and its record landed at 11:37Z, and the gate was
    never rerun (the record was posted by hand after the look's own post queued); the sweep reread only pendings, so
    the failure stood and land-judge refused the merge with every other check green."""
    out = []
    for pr in prs:
        ctx = (((pr.get("commits") or {}).get("nodes") or [{}])[0].get("commit") or {}).get("status") or {}
        ctx = ctx.get("context") or {}
        if ctx.get("state") == "FAILURE" and ctx.get("createdAt") and \
                str(ctx.get("description") or "").startswith(ANSWERABLE_FAILURES) and \
                (pr.get("updatedAt") or "9") > ctx["createdAt"]:
            out.append({"pr": pr["number"], "sha": pr["headRefOid"], "since": ctx["createdAt"],
                        "description": ctx.get("description") or ""})
    return out


SWEEP_QUERY = """query($owner: String!, $name: String!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: OPEN, baseRefName: "feat-cmux-next", first: 100, after: $after,
                 orderBy: {field: UPDATED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      nodes { number headRefOid updatedAt
        commits(last: 1) { nodes { commit { status { context(name: "cmux/ui-proof") {
          state description createdAt targetUrl } } } } } }
    }
  }
}"""


# Pages of 100 the sweep reads. feat-cmux-next holds thousands of open PRs (4859 on 2026-11-28); a 10-page cap in
# oldest-first order read only the first 1000, so no newer PR's pending was ever swept. Newest-updated first, every
# page: a PR whose pending is fresh is updated recently, and the cap only bounds a runaway cursor.
SWEEP_MAX_PAGES = 100


def open_prs(repo: str, token: str, max_pages: int = SWEEP_MAX_PAGES) -> list[dict]:
    owner, name = repo.split("/", 1)
    nodes, after = [], None
    for _ in range(max_pages):
        got = api("graphql", token, "POST", {"query": SWEEP_QUERY,
                                             "variables": {"owner": owner, "name": name, "after": after}})
        if got.get("errors"):
            raise RuntimeError(f"graphql: {got['errors'][0].get('message')}")
        page = got["data"]["repository"]["pullRequests"]
        nodes += page["nodes"]
        if not page["pageInfo"]["hasNextPage"]:
            break
        after = page["pageInfo"]["endCursor"]
    else:
        print(f"cmux/ui-proof sweep: page cap {max_pages} reached; the least recently updated PRs were not read",
              file=sys.stderr)
    return nodes


def record_at(repo: str, pr: int, sha: str, token: str, bots: list[str]) -> str:
    """When the newest trusted proof record at SHA was posted on PR (any look suite, "" for none)."""
    comments = proof_record.pr_comments(repo, pr, token)
    when = {c.get("html_url", ""): c.get("created_at") or "" for c in comments}
    can_write = proof_record.writer_check(repo, [token])
    found = [answer_record(comments, suite, sha, bots, can_write) for suite in proof_record.SUITES]
    # A look the fleet could not run answers nothing: rerunning the gate over it reposts the infra pending and
    # restarts the sweep's 6 h clock, so the bound would never end.
    return max((when.get(r.get("_comment", ""), "") for r in found if r and not record_infra([r])), default="")


def rerun_gate_rest(repo: str, sha: str, tokens: list[str], after: str = "") -> str:
    """rerun_gate over REST with TOKENS (the sweep has no gh): rerun the completed ui proof status job at SHA.
    AFTER (a record's time): a gate job that completed after it has read that record, so it is not rerun again (a
    record the gate does not pass keeps the look failure; without this every sweep would rerun it)."""
    def read(token):
        runs = api(f"repos/{repo}/actions/workflows/pr-router.yml/runs?head_sha={sha}&per_page=5", token) or {}
        for run in runs.get("workflow_runs") or []:
            for j in (api(f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100", token) or {}).get("jobs") or []:
                if j["name"] == GATE_JOB and j.get("status") == "completed" and j.get("conclusion") != "skipped":
                    return j["id"], j.get("completed_at") or ""
        return None
    try:
        got = proof_record.with_tokens(read, tokens)
    except Exception as e:  # noqa: BLE001 - unread: the next sweep asks again
        return f"gate not rerun: jobs unread ({type(e).__name__})"
    if got is None:
        return "gate job has not run yet: it reads the record when it does"
    job, done = got
    if after and done and done > after:
        return f"gate job {job} already read the record (completed {done})"
    for token in tokens:
        try:
            api(f"repos/{repo}/actions/jobs/{job}/rerun", token, "POST", {})
            return f"reran {GATE_JOB} (job {job})"
        except Exception as e:  # noqa: BLE001 - the next token
            print(f"{STATUS_CONTEXT}: rerun of job {job} refused ({type(e).__name__}: {e})", file=sys.stderr)
    return f"gate not rerun: every token refused job {job}"


def sweep(repo: str, tokens: list[str], hours: float, now: dt.datetime | None = None, post=None,
          answered=None, rerun=None, rules_at: str = RULES_AT, rerun_post=None) -> list[dict]:
    """Every open PR whose cmux/ui-proof waits on a look: a trusted record posted after the pending re-runs the gate
    (the look answered, the gate never read it); else a pending past HOURS turns the look failure. A look failure
    with a trusted record posted after it re-runs the gate too (answered_failures).
    2026-11-28: cmux#62379 held a passing web-flows record from 22:16Z and sat pending 12 h; the post's own
    rerun_gate had not reached the gate, and nothing asked again."""
    post = post or post_status
    bots = [b for b in os.environ.get("PROOF_RECORD_BOTS", proof_record.DEFAULT_BOTS).split(",") if b]
    answered = answered or (lambda pr, sha: proof_record.with_tokens(
        lambda token: record_at(repo, pr, sha, token, bots), tokens))
    rerun = rerun or (lambda sha, after="": rerun_gate_rest(repo, sha, tokens, after))
    now = now or dt.datetime.now(dt.timezone.utc)
    prs = proof_record.with_tokens(lambda token: open_prs(repo, token), tokens)
    out, rejudged = [], 0
    for s in stale_pending(prs, now, 0):
        # Judged by older rules (RULES_AT): the gate judges it again first, once, before any look failure.
        if rules_at and s["since"] < rules_at and rejudged < REJUDGE_MAX:
            why = rerun(s["sha"], rules_at)
            if why.startswith("reran"):
                rejudged += 1
                s["rerun"], s["rejudged"] = why, True
                out.append(s)
                continue
        try:
            at = answered(s["pr"], s["sha"])
        except Exception as e:  # noqa: BLE001 - an unread record is no record: the bound still holds
            print(f"#{s['pr']}: records unread ({type(e).__name__})", file=sys.stderr)
            at = ""
        if at and at > s["since"]:
            s["rerun"] = rerun(s["sha"])
            out.append(s)
        elif now - dt.datetime.fromisoformat(s["since"].replace("Z", "+00:00")) > dt.timedelta(hours=hours):
            state, desc = look_failed(f"no look result within {hours:g} h of the pending post", s["pr"])
            s["posted"] = post(state, desc, repo, s["sha"], tokens, os.environ.get("RUN_URL", ""))
            out.append(s)
    for s in refused_posts(prs, now):
        s["rerun"] = (rerun_post or (lambda run: rerun_run(repo, run, tokens)))(s["run"])
        if s["rerun"].startswith("gave up"):
            s["posted"] = post("failure", f"{s['rerun']}: {s['description'][len(POST_REFUSED) + 2:]}"[:140], repo,
                               s["sha"], tokens, os.environ.get("RUN_URL", ""))
        out.append(s)
    failures = answered_failures(prs)
    if len(failures) > 1:
        def _check_answered(item: dict) -> tuple[dict, str | None, BaseException | None]:
            try:
                return item, answered(item["pr"], item["sha"]), None
            except Exception as err:  # noqa: BLE001 - unread: the failure stands until the next sweep reads it
                return item, None, err

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(failures))) as pool:
            checked_failures = list(pool.map(_check_answered, failures))
    else:
        checked_failures = []
        for s in failures:
            try:
                checked_failures.append((s, answered(s["pr"], s["sha"]), None))
            except Exception as err:  # noqa: BLE001 - unread: the failure stands until the next sweep reads it
                checked_failures.append((s, None, err))
    for s, at, err in checked_failures:
        if err is not None:
            print(f"#{s['pr']}: records unread ({type(err).__name__})", file=sys.stderr)
            continue
        if at and at > s["since"]:
            s["rerun"] = rerun(s["sha"], at)
            out.append(s)
    return out


# A look carries across base merges alone. The merge train's update-branch (and cmux-bot's hourly base merge) moves a
# PR's head with no change of its own, and before this every such head was "no look at this head" again: a 2 h look
# per move (light-class queue p90 ~98 min), and land-judge refused the land at the new head on the old look's status
# (cmux#46235, 2026-11-28: looked at 0bbdc46b, base-merged to cca4e6ce by the train at 12:48Z and again to 4abda3b6,
# refused "its status links run 46146803376, which tested d0e92049e172"). A trusted record at an earlier head R counts
# at HEAD when (1) every first-parent step from HEAD back to R is a merge commit (a push of the PR's own is not), and
# (2) every file the PR changes at HEAD (the merge commit's diff against the base tip) has the same blob at R and at
# HEAD. Then HEAD is the base tip outside the PR's files and R's text inside them: what the look saw, on a newer base.
# (2') a file whose blob moved still counts when the PR's own patch to it is unchanged: the base merge rewrote lines
# the PR does not touch (cmux#65423, 2026-11-29: looked at 76b57638, the train merged #65784's ComputerIcon edit into
# ComposerContext.tsx, a file the PR also edits, and the head 95a67abc waited for a new Mac look with its own diff
# byte-identical). Own patch: the PR's diff against its base, read as the compare of R against the first merged base
# commit (three dots: from R's fork point) and of HEAD against the last merged one; equal per file once hunk headers
# (line numbers alone) are dropped, as git patch-id does. A conflict resolution inside the PR's own hunks changes the
# patch and carries nothing. Both compares are PR-sized: the base side is the merge-base, never the base's history.
# Reads are the small Git-data and directory listings (a compare of a base merge 246 commits back is over 2 MB).
# Anything unread or past the caps carries nothing: the head waits for its own look, as before. land-judge's iOS
# carry (leo-workspace tools/land_judge/engine.py ios_proven_carry) holds the same two conditions for a SHIP.
# One small Git-data read per merge, and the two compares read only the first and last merged base, so the walk costs
# nothing per merge beyond its own read. 6 was too few (cmux#39685, 2026-11-29: looked at e6768a42, then 7 base merges
# in 11 h, "not within 6 first-parent merges", and the head waited in the look queue again).
CARRY_MAX_MERGES = 40
CARRY_MAX_DIRS = 25
CARRIED = "carried from {sha} (base merges only)"
_RECORD_SHA = re.compile(r"<!--\s*" + re.escape(proof_record.KIND) + r"\s+\S+\s+([0-9a-f]{40})\s*-->")


def _blobs(repo: str, ref: str, files: list[str], token: str, call) -> dict[str, str | None]:
    """path -> its blob sha at REF (None: absent), read one directory listing per directory."""
    out: dict[str, str | None] = {}
    dirs: dict[str, list[str]] = {}
    for f in files:
        dirs.setdefault(f.rpartition("/")[0], []).append(f)

    def _read_dir(item: tuple[str, list[str]]) -> dict[str, str | None]:
        d, paths = item
        try:
            listing = call(f"repos/{repo}/contents/{urllib.parse.quote(d)}?ref={ref}", token) or []
        except urllib.error.HTTPError as e:
            if e.code != 404:
                raise
            listing = []  # the directory is absent at REF: so is every file in it
        if not isinstance(listing, list):
            raise ValueError(f"{d or '/'} at {ref[:12]} is not a directory")
        have = {e.get("path"): e.get("sha") for e in listing}
        return {p: have.get(p) for p in paths}

    items = list(dirs.items())
    if len(items) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(items))) as pool:
            parts = list(pool.map(_read_dir, items))
    else:
        parts = [_read_dir(item) for item in items]
    for part in parts:
        out.update(part)
    return out


def base_merge_carry(repo: str, older: str, head: str, files: list[str], token: str, call=None) -> str:
    """"" when a look at OLDER carries to HEAD (see above), else why not. FILES: the PR's changed files at HEAD."""
    call = call or api
    if not (older and head and files):
        return "unread: an older head, the head and the PR's files are all needed"
    at, merges, bases = head, 0, []
    while at != older:
        parents = [p.get("sha") for p in (call(f"repos/{repo}/git/commits/{at}", token) or {}).get("parents") or []]
        if len(parents) != 2:
            return f"{at[:12]} is not a merge commit"
        merges += 1
        if merges > CARRY_MAX_MERGES:
            return f"{older[:12]} is not within {CARRY_MAX_MERGES} first-parent merges of {head[:12]}"
        bases.append(parents[1])
        at = parents[0]
    if len({f.rpartition("/")[0] for f in files}) > CARRY_MAX_DIRS:
        return f"the PR's files span more than {CARRY_MAX_DIRS} directories"
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        then_fut = pool.submit(_blobs, repo, older, files, token, call)
        now_fut = pool.submit(_blobs, repo, head, files, token, call)
        then, now = then_fut.result(), now_fut.result()
    moved = [f for f in files if then.get(f) != now.get(f)]
    if moved:
        changed = own_patch_changed(repo, older, bases[-1], head, bases[0], moved, token, call)
        if changed:
            return f"the PR's own changes differ from {older[:12]}: {', '.join(changed[:3])}"
    return ""


_HUNK = re.compile(r"^@@ .*$", re.M)


def _own_patches(repo: str, base: str, ref: str, token: str, call) -> dict[str, str | None]:
    """path -> the PR's own patch to it at REF (compare BASE...REF: from their merge-base), None when GitHub sent
    no patch text (binary, or past its size cap)."""
    out = call(f"repos/{repo}/compare/{base}...{ref}", token) or {}
    return {f.get("filename"): (None if f.get("patch") is None else _HUNK.sub("@@", f["patch"]))
            for f in out.get("files") or []}


def own_patch_changed(repo: str, older: str, older_base: str, head: str, head_base: str, files: list[str],
                      token: str, call) -> list[str]:
    """FILES whose own patch at HEAD (against HEAD_BASE) is not the one at OLDER (against OLDER_BASE's merge-base
    with OLDER); unread or patchless counts as changed."""
    try:
        then = _own_patches(repo, older_base, older, token, call)
        now = _own_patches(repo, head_base, head, token, call)
    except Exception:  # noqa: BLE001 - unread carries nothing
        return list(files)
    return [f for f in files if then.get(f) is None or then.get(f) != now.get(f)]


def carried_records(repo: str, sha: str, comments: list[dict], suites, bots: list[str], can_write, files,
                    token: str, call=None) -> tuple[str, dict[str, dict | None]]:
    """(older head, its records) for the newest older head whose trusted records carry to SHA, else ("", {})."""
    older = []
    for c in reversed(comments):
        for m in _RECORD_SHA.findall(c.get("body") or ""):
            if m != sha and m not in older:
                older.append(m)
    for r in older:
        records = {s: proof_record.find(comments, s, r, bots, can_write) for s in suites}
        if not any(records.values()):
            continue
        try:
            why = base_merge_carry(repo, r, sha, list(files or []), token, call)
        except Exception as e:  # noqa: BLE001 - unread carries nothing
            why = f"unread ({type(e).__name__})"
        print(f"{STATUS_CONTEXT}: look at {r[:12]} " + (f"does not carry: {why}" if why else "carries"),
              file=sys.stderr)
        if not why:
            return r, records
    return "", {}


def _modules_for(files: list[str]) -> SwiftModules | None:
    """The head's SwiftModules when a changed Swift file under a visual root would need them; else None."""
    return tree_modules("HEAD") if any(kind(p) == "app" and p.endswith(".swift") for p in files) else None


def gate_now(repo: str, pr: str, sha: str, token: str, bots: list[str]) -> tuple[str, str]:
    if os.environ.get("CI_UI_PROOF", "").strip() == "0":
        return verdict("", "", {}, [], pr, off=True)
    files = changed_files()
    need = "app" if files is None else affects(files, read=show_both, modules=_modules_for(files))
    if not need:
        regen = regenerated(files or [])
        if regen and any(kind(p) for p in regen):
            return "success", f"{REGENERATED}: {', '.join(regen)}"[:140]
        return verdict(need, "", {}, [], pr)
    pull = api(f"repos/{repo}/pulls/{pr}", token) or {}
    body, title = pull.get("body") or "", pull.get("title") or ""
    comments = proof_record.pr_comments(repo, pr, token)
    can_write = proof_record.writer_check(repo, proof_record.read_tokens() or [token])
    records = {s: answer_record(comments, s, sha, bots, can_write) for s in suites_for(need)}
    added = added_files()
    ui = new_ui(added, read=show, before=base_source(added))
    state, desc = verdict(need, body, records, ui, pr, title=title)
    if state == "pending" and desc.startswith(NO_LOOK) and files:
        older, carried = carried_records(repo, sha, comments, suites_for(need), bots, can_write, files, token)
        if older:
            c_state, c_desc = verdict(need, body, carried, ui, pr, title=title)
            if c_state == "success":
                return c_state, c_desc.replace("at this head", CARRIED.format(sha=older[:12]), 1)[:140]
    # An infra record's pending, like no record's, must not undo the stale sweep's failure at this head: a body edit
    # would restart the sweep's 6 h clock on every rerun.
    if state == "pending" and (desc.startswith(NO_LOOK) or desc.startswith(LOOK_INFRA)):
        try:
            kept = kept_look_failure(current_status(repo, sha, token))
        except Exception:  # noqa: BLE001 - an unread status keeps the pending; the sweep still bounds it
            kept = None
        return kept or (state, desc)
    return state, desc


def refusal(e: Exception) -> tuple[str, int | None]:
    """A post's refusal: (its own words, the epoch its rate limit resets at, or None when it is no rate limit)."""
    why = f"{type(e).__name__}: {e}"
    reset = None
    if isinstance(e, urllib.error.HTTPError):
        try:
            why += " " + e.read().decode("utf-8", "replace")[:200]
        except Exception:  # noqa: BLE001
            pass
        h = e.headers or {}
        if e.code in (403, 429) and (h.get("x-ratelimit-remaining") == "0" or h.get("retry-after") or e.code == 429
                                     or "rate limit" in why.lower()):
            try:
                reset = int(h.get("x-ratelimit-reset") or 0) or int(time.time()) + int(h.get("retry-after") or 60)
            except ValueError:
                reset = int(time.time()) + 60
    return why, reset


def post_record(repo: str, pr: int, body: str, tokens: list[str], sleep=time.sleep,
                now=time.time) -> tuple[bool, str, int | None]:
    """Comment BODY on PR with each token in turn: (posted, why it was not, the earliest rate-limit reset seen). The
    gate trusts only a record from a repository writer or a listed bot App (proof_record.DEFAULT_BOTS), so the tokens
    are those Apps'. A rate limit is the reason named over a token that cannot comment at all (it says when a post
    can pass); a reset within POST_WAIT_MAX_S is waited out and the limited tokens asked once more.
    2026-11-28, cmux#62400: the CI pool's one token (pull_requests: read) was refused ("Resource not accessible by
    integration") with nothing after it, the step's continue-on-error read it as success, and cmux/ui-proof sat
    pending on a look that had run."""
    why, limited_why, reset, limited = "no token", "", None, []
    for token in tokens:
        try:
            api(f"repos/{repo}/issues/{pr}/comments", token, "POST", {"body": body})
            return True, "", None
        except Exception as e:  # noqa: BLE001 - the next token
            why, at = refusal(e)
            print(f"{STATUS_CONTEXT}: record post refused ({why})", file=sys.stderr)
            if at is not None:
                limited.append(token)
                limited_why = limited_why or why
                reset = at if reset is None else min(reset, at)
    if reset is not None and 0 <= reset - now() <= POST_WAIT_MAX_S:
        sleep(max(0, reset - now()) + 2)
        for token in limited:
            try:
                api(f"repos/{repo}/issues/{pr}/comments", token, "POST", {"body": body})
                return True, "", None
            except Exception as e:  # noqa: BLE001
                print(f"{STATUS_CONTEXT}: record post refused after the reset ({refusal(e)[0]})", file=sys.stderr)
    return False, limited_why or why, reset


def rerun_gate(repo: str, sha: str) -> str:
    """Rerun the PR's ui proof status job at SHA (gh, the brokered CLI on a fleet host) so it reads a new record."""
    def gh(*args):
        return json.loads(subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout or "null")
    try:
        runs = gh("api", f"repos/{repo}/actions/workflows/pr-router.yml/runs?head_sha={sha}&per_page=5")
        for run in (runs or {}).get("workflow_runs", []):
            for j in gh("api", f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100").get("jobs", []):
                if j["name"] == GATE_JOB and j.get("status") == "completed" and j.get("conclusion") != "skipped":
                    how = proof_record.rerun_gate_job(repo, run["id"], j["id"])
                    return f"reran {GATE_JOB} (job {j['id']}; {how})"
    except subprocess.CalledProcessError as e:
        return f"gate not rerun: {e}: {e.stderr or ''}".rstrip(": ")
    except (OSError, ValueError) as e:
        return f"gate not rerun: {e}"
    return "gate job has not run yet: it reads the record when it does"


# --- the weekly count of bypasses ----------------------------------------------------------------------------------

def classify_merge(status: dict | None, merged_by_override: bool = False) -> tuple[str, str]:
    """How a merged head passed this gate: (proved | untouched | declared | off | bypass, reason)."""
    if status is None:
        return "bypass", "no cmux/ui-proof status at the merged head"
    desc = status.get("description") or ""
    if status.get("state") != "success":
        return "bypass", f"merged at {status.get('state')}: {desc}"
    if desc.startswith("Touches nothing"):
        return "untouched", desc
    if desc.startswith("Declared"):
        return "declared", desc
    if desc.startswith("UI proof is off"):
        return "off", desc
    return "proved", desc


def push_to_proof(comments: list[dict], sha: str) -> list[dict]:
    """The proof records at SHA among a PR's COMMENTS: {suite, s} with s = push to the record on the PR (seconds).
    The record's own push_to_proof_s stops at the look's end; the gate reads the comment, so a record posted late
    (11-29 10-12Z: 12 ios-flows records waited up to 157 min to post) counts its wait too."""
    out = []
    for c in comments:
        body = c.get("body") or ""
        m = proof_record.MARKER.search(body)
        if not m or m.group("sha") != sha:
            continue
        rec = proof_record.parse(body) or {}
        timing = rec.get("timing") or {}
        took = timing.get("push_to_proof_s")
        try:
            pushed = dt.datetime.fromisoformat(timing["pushed_at"].replace("Z", "+00:00"))
            posted = dt.datetime.fromisoformat(c["created_at"].replace("Z", "+00:00"))
            took = max(took or 0, (posted - pushed).total_seconds())
        except (KeyError, TypeError, ValueError, AttributeError):
            pass
        if took is not None:
            out.append({"suite": rec.get("suite") or m.group("suite"), "s": round(float(took), 1)})
    return out


def time_summary(rows: list[dict], target_s: float = 300) -> dict:
    """Per suite (and "all"): n, p50 and p90 minutes, and how many came within TARGET_S (the 5-minute goal)."""
    by: dict[str, list[float]] = {}
    for r in rows:
        by.setdefault(r["suite"], []).append(r["s"])
        by.setdefault("all", []).append(r["s"])
    out = {}
    for suite, v in sorted(by.items()):
        v = sorted(v)
        out[suite] = {"n": len(v), "p50_min": round(v[len(v) // 2] / 60, 1),
                      "p90_min": round(v[min(len(v) - 1, int(len(v) * 0.9))] / 60, 1),
                      "within_5_min": sum(x <= target_s for x in v)}
    return out


def report(repo: str, token: str, days: int, base: str = "feat-cmux-next") -> dict:
    since = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)).strftime("%Y-%m-%d")
    q = urllib.parse.quote(f"repo:{repo} is:pr is:merged base:{base} merged:>={since}")
    counts: dict[str, int] = {}
    bypasses = []
    times: list[dict] = []
    for page in range(1, 11):
        got = api(f"search/issues?q={q}&per_page=100&page={page}", token).get("items", [])
        for item in got:
            pr = api(f"repos/{repo}/pulls/{item['number']}", token)
            sha = pr["head"]["sha"]
            statuses = api(f"repos/{repo}/commits/{sha}/statuses?per_page=100", token) or []
            mine = next((s for s in statuses if s.get("context") == STATUS_CONTEXT), None)
            how, why = classify_merge(mine)
            counts[how] = counts.get(how, 0) + 1
            if how == "proved":
                try:
                    times += push_to_proof(proof_record.pr_comments(repo, item["number"], token), sha)
                except Exception as e:  # noqa: BLE001 - an unread PR leaves the count, not the time
                    print(f"#{item['number']}: proof records unread ({type(e).__name__})", file=sys.stderr)
            if how in ("bypass", "declared", "off"):
                bypasses.append({"pr": item["number"], "how": how, "why": why, "title": item["title"][:80]})
        if len(got) < 100:
            break
    return {"since": since, "counts": counts, "bypasses": bypasses, "push_to_proof": time_summary(times)}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("affects")
    a.add_argument("paths", nargs="*")
    sub.add_parser("gate")
    lf = sub.add_parser("look-failed")
    lf.add_argument("--pr", required=True)
    lf.add_argument("--reason", default="")
    lf.add_argument("--again", action="store_true", help="one more look was started")
    sub.add_parser("look-reason")
    sw = sub.add_parser("sweep")
    sw.add_argument("--hours", type=float, default=STALE_HOURS)
    s = sub.add_parser("status")
    s.add_argument("state")
    s.add_argument("description")
    r = sub.add_parser("record")
    r.add_argument("--out", required=True)
    r.add_argument("--pr", required=True, type=int)
    r.add_argument("--repo", default="manaflow-ai/cmux")
    r.add_argument("--head", required=True)
    r.add_argument("--suite", choices=proof_record.SUITES)
    r.add_argument("--pushed-at", type=float)
    r.add_argument("--post", action="store_true", help="gh pr comment the record, then rerun the gate job")
    pr_ = sub.add_parser("post-record", help="comment a built record on POST_TOKENS in turn; on refusal post failure")
    pr_.add_argument("--file", required=True)
    pr_.add_argument("--pr", required=True, type=int)
    w = sub.add_parser("report")
    w.add_argument("--days", type=int, default=7)
    w.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    if args.cmd == "affects":
        need = affects(args.paths)
        print(json.dumps({"need": need, "suites": list(suites_for(need)),
                          "visual": [p for p in args.paths if kind(p)]}))
        return 0
    if args.cmd == "status":
        tokens = [t for t in os.environ.get("TOKENS", "").split() if t]
        if args.state == "pending":
            for token in tokens:
                try:
                    current = current_status(os.environ.get("REPO", ""), os.environ.get("SHA", ""), token)
                except Exception:  # noqa: BLE001 - an unread status posts the pending as before
                    continue
                if keeps_declared(args.state, current):
                    print(f"{STATUS_CONTEXT}: keeps success ({current.get('description')}); the pending is not posted")
                    return 0
                break
        ok = post_status(args.state, args.description, os.environ.get("REPO", ""), os.environ.get("SHA", ""), tokens,
                         os.environ.get("RUN_URL", ""))
        print(f"{STATUS_CONTEXT}: {args.state}: {args.description}" + ("" if ok else " (NOT posted)"))
        return 0
    if args.cmd == "look-failed":
        tokens = [t for t in os.environ.get("TOKENS", "").split() if t]
        body = pr_body(os.environ.get("REPO", ""), args.pr, tokens)
        state, desc = look_failed_unless_declared(body, args.reason, args.pr, args.again)
        repo, sha = os.environ.get("REPO", ""), os.environ.get("SHA", "")
        read = False
        for token in tokens:
            try:
                current = current_status(repo, sha, token)
            except Exception:  # noqa: BLE001 - an unread status posts the failure: the bound stays
                continue
            read = True
            if settled_success(current):
                print(f"{STATUS_CONTEXT}: already success at {sha[:12]} ({current.get('description')}); "
                      f"the look's failure ({desc}) is not posted")
                return 0
            # A fleet fault's pending must not undo a failure already posted at this head: the sweep's bound, or a
            # product failure an earlier look's record posted. A look that did not run answers neither.
            if desc.startswith(LOOK_INFRA) and current and current.get("state") == "failure":
                print(f"{STATUS_CONTEXT}: keeps failure at {sha[:12]} ({current.get('description')}); "
                      "the infra pending is not posted")
                return 0
            break
        if desc.startswith(LOOK_INFRA) and not read:
            # Unlike a real look failure, the infra pending is never needed to bound anything: unread, the status
            # at this head stays whatever the gate posted.
            print(f"{STATUS_CONTEXT}: no status read at {sha[:12]}; the infra pending ({desc}) is not posted")
            return 0
        ok = post_status(state, desc, os.environ.get("REPO", ""), os.environ.get("SHA", ""), tokens,
                         os.environ.get("RUN_URL", ""))
        print(f"{STATUS_CONTEXT}: {state}: {desc}" + ("" if ok else " (NOT posted)"))
        return 0 if ok else 1
    if args.cmd == "look-reason":
        print(look_reason(os.environ))
        return 0
    if args.cmd == "sweep":
        tokens = proof_record.read_tokens()
        stale = sweep(os.environ.get("REPO", "manaflow-ai/cmux"), tokens, args.hours)
        for s in stale:
            print(f"#{s['pr']} {s['sha'][:12]} pending since {s['since']}: "
                  + (f"record found, {s['rerun']}" if "rerun" in s else f"failure posted={s['posted']}"))
        failed = [s for s in stale if "posted" in s]
        again = sum(1 for s in stale if s.get("rejudged"))
        print(f"{STATUS_CONTEXT} sweep: {len(failed)} pending past {args.hours:g} h, {len(stale) - len(failed)} re-gated"
              f" ({again} judged by rules older than {RULES_AT})")
        return 0 if all(s["posted"] for s in failed) else 1
    if args.cmd == "gate":
        repo, pr, sha = os.environ.get("REPO", ""), os.environ.get("PR", ""), os.environ.get("SHA", "")
        tokens = proof_record.read_tokens()
        bots = [b for b in os.environ.get("PROOF_RECORD_BOTS", proof_record.DEFAULT_BOTS).split(",") if b]
        if not (repo and pr and sha and tokens):
            print("error\tUI proof not read: REPO, PR, SHA and GH_TOKEN are needed")
            return 0
        try:
            state, desc = gate_read.read(
                lambda: proof_record.with_tokens(lambda token: gate_now(repo, pr, sha, token, bots), tokens),
                what="the UI proof", describe=gate_read.kind)
        except gate_read.Unread as e:  # unknown: pending, never a pass and never a red (gate_read.py)
            print(proof_record.unread_line("UI proof", e))
            return 0
        print(f"{state}\t{desc}")
        return 0
    if args.cmd == "record":
        out = Path(args.out)
        record = build_record(out, repo=args.repo, pr=args.pr, head=args.head, suite=args.suite,
                              pushed_at=args.pushed_at)
        text = proof_record.render(record, summary(record))
        (out / "proof-record.md").write_text(text)
        print(text)
        if args.post:
            posted = proof_record.gh_run(["gh", "pr", "comment", str(args.pr), "--repo", args.repo, "--body-file",
                                          str(out / "proof-record.md")])
            if posted.returncode:
                # The record is kept, never dropped: it is in OUT, and the printed command posts it.
                print(f"ui proof: the record was not posted ({posted.returncode}): {posted.stderr.strip()[-400:]}\n"
                      f"post it with: gh pr comment {args.pr} --repo {args.repo} --body-file {out / 'proof-record.md'}",
                      file=sys.stderr)
                return 5
            print(rerun_gate(args.repo, args.head), file=sys.stderr)
        if label := record_infra([record]):
            # No verdict on the change: the look did not run. The record says so and the gate stays pending.
            print(f"ui proof: the look did not run ({INFRA_REASON}{label}), not the change; rerun "
                  f"`{LOOK_CMD.format(pr=args.pr)}`", file=sys.stderr)
            return 0
        return 0 if record["verdict"] == "pass" else 1
    if args.cmd == "post-record":
        repo, sha = os.environ.get("REPO", ""), os.environ.get("SHA", "")
        posters = [t for t in os.environ.get("POST_TOKENS", "").split() if t]
        ok, why, reset = post_record(repo, args.pr, Path(args.file).read_text(), posters)
        if ok:
            print(rerun_gate(repo, sha))
            return 0
        retry = max(reset or 0, int(time.time()) + POST_RETRY_AFTER_S)
        then = dt.datetime.fromtimestamp(retry, dt.timezone.utc).strftime("%H:%MZ")
        why = re.sub(r"\s+", " ", why)
        said = re.search(r'"message"\s*:\s*"([^"]+)"', why)  # GitHub's own words, without the request id
        short = re.sub(r"\. If you reach out.*", "", said.group(1)) if said else why
        desc = f"{POST_REFUSED}: {short[:70]}; the sweep reposts after {then}"
        # A warning, not an error: the proof was built; a refused comment is GitHub's, and the sweep answers it.
        print(f"::warning title=cmux/ui-proof::{POST_REFUSED}: {why[:400]}")
        tokens = [t for t in os.environ.get("TOKENS", "").split() if t]
        for token in tokens:
            try:
                if settled_success(current_status(repo, sha, token)):
                    print(f"{STATUS_CONTEXT}: already success at {sha[:12]}; the refused post changes nothing")
                    return 0
            except Exception:  # noqa: BLE001 - unread: post the pending, the sweep or a later record answers it
                continue
            break
        posted = post_status("pending", desc, repo, sha, tokens, os.environ.get("RUN_URL", ""))
        print(f"{STATUS_CONTEXT}: pending: {desc}" + ("" if posted else " (NOT posted)"))
        return 0
    if args.cmd == "report":
        got = report(os.environ.get("REPO", "manaflow-ai/cmux"), os.environ.get("GH_TOKEN", ""), args.days)
        if args.json:
            print(json.dumps(got, indent=1))
        else:
            print(f"cmux/ui-proof since {got['since']}: " + ", ".join(f"{k} {v}" for k, v in sorted(got["counts"].items())))
            for b in got["bypasses"]:
                print(f"  #{b['pr']} {b['how']}: {b['why']}  ({b['title']})")
            for suite, t in got["push_to_proof"].items():
                print(f"  push to proof {suite}: n {t['n']}, p50 {t['p50_min']} min, p90 {t['p90_min']} min, "
                      f"{t['within_5_min']} within 5 min")
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
