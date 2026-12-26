#!/usr/bin/env bash
# Fails when cmux-next code styles a scrollbar outside the one shared style (spec
# SCROLLBARS-THIN): every scroller is thin and stays hidden until the user
# scrolls, also for the macOS "Show scroll bars" setting "Always". The style
# lives in SystemScrollers.swift (native) and webviews/src/scrollers.ts (web).
#
# Swift (Packages/macOS/CmuxNext/Sources, Packages/Shared/CmuxMessagesLab/Sources):
#   - no `scrollerStyle = .legacy` / `.overlay` (call SystemScrollers.follow or
#     SystemScrollers.observe; only SystemScrollers.swift sets a style);
#   - no `showsIndicators: false`, `.scrollIndicators(.never)`, `(.hidden)` or
#     `(.visible)` (visible keeps an overlay scroller on screen at rest);
#   - no `autohidesScrollers = false` (an empty track when everything fits);
#   - a SwiftUI ScrollView takes `.thinScrollers()` on its content, a List on its rows (CmuxNext only).
# Web (webviews/src, tests excluded; CSS comments ignored):
#   - no `overflow: scroll` (use `auto`), also as a Tailwind class
#     (`overflow-y-scroll`) or a React style (`overflowY: "scroll"`);
#   - no `scrollbar-width`, `scrollbar-color` or `::-webkit-scrollbar` (each
#     turns WebKit's overlay scroller into a custom one), also as React styles
#     (`scrollbarWidth`) and Tailwind arbitrary properties; libraries with
#     their own scrollers follow the host through webviews/src/scrollers.ts;
#   - no `scrollbar-gutter: stable` (an empty gutter for "Always" when
#     everything fits).
# Exceptions are listed below with their reason: a whole file (ALLOWED) or one
# rule in one file (ALLOWED_RULES).
#
# SCROLLBARS_WARN_MAX=N (CI sets it) is the warning tier: up to N hits are
# ratchet debt `::warning title=ratchet debt::` annotations and pass; more fail.
#
# Usage: scripts/cmux-next/check-scrollbars.sh [repo-root]
set -euo pipefail
root="${1:-$(git rev-parse --show-toplevel)}"
exec python3 - "$root" <<'PY'
from __future__ import annotations

import contextlib
import multiprocessing
import os
import re
import sys
import threading

root = sys.argv[1]

SWIFT_ROOTS = ["Packages/macOS/CmuxNext/Sources", "Packages/Shared/CmuxMessagesLab/Sources"]
WEB_ROOTS = ["webviews/src"]

# path suffix -> reason
ALLOWED = {
    # The one place that sets a native scroller style (SystemScrollers.nativeStyle).
    "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/SystemScrollers.swift": "applies the shared native style",
    # The Home transcript (vendored MessagesLab): rows are drawn under the scroller across the
    # full width, so a legacy scroller would cover them. Overlay, as SCROLLBARS-THIN asks.
    "Packages/Shared/CmuxMessagesLab/Sources/MessagesLabHome/Vendor/appkit-native/NativeScroll.swift": "Home transcript, vendored",
    # The shared rules for library scrollers (strings, not page CSS).
    "webviews/src/scrollers.ts": "library scroller rules",
}

# path suffix -> {rule id -> reason}: one rule off in one file.
ALLOWED_RULES = {
    # The compact session rail's list scrolls itself once its ticks outgrow its height, and its
    # scrollbar never draws (design/session-rail.md "Height and overflow": never a second visible
    # scrollbar beside the transcript's). `scrollbar-width: none` and `::-webkit-scrollbar
    # { display: none }` hide it in both engines; no thumb, track or colour is styled.
    "webviews/src/agent-session/acpmux/threadMinimap/threadMinimap.css": {"custom": "rail list scrollbar hidden"},
    # Session Info's body scrolls with no scrollbar at all, as Claude Code's panel (Leo, 2026-11-03:
    # "there's literally no scrollbar in claude code it's just scrollable"); its edge fades show
    # overflow. Hidden the same way as the rail list; the gallery's comparison frame draws the old thumb.
    "webviews/src/agent-session/acpmux/session-info/sessionInfo.css": {"custom": "Session Info body scrollbar hidden"},
    "webviews/src/agent-session/acpmux/session-info/SessionInfo.gallery.tsx": {"custom": "gallery comparison frame with the old thumb"},
    # The updated card's preview list shows the card scroller's thumb while more rows than fit,
    # in place of the edge fade that dimmed its last row; it colours the thumb only, with the
    # shared `--cmux-scroller-thumb` token.
    "webviews/src/pages/changelog/updateSurfaces.css": {"custom": "updated card list shows the shared thumb"},
    # `overflow: "scroll"` here is the @pierre/diffs option for unwrapped code rows, not CSS; the
    # rows' scroller follows the host through PIERRE_DIFFS_SCROLLER_CSS.
    # EditDiffHunks and HighlightedCode load after the first frame (#19974); EditDiff and CodeBlock
    # no longer set the option.
    # The model picker's Model column is a card scroller (CARD_SCROLLER_CSS: a custom scroller on
    # no track, its thumb drawn only while it scrolls). Under `auto` WebKit adds that scroller's
    # lane over rows laid out without it, so a row's trailing 8 px took no press (cmuxterm-hq#7707);
    # `scroll` keeps the lane, as MINIMAL_SCROLLER_CSS does, and draws nothing at rest.
    # Its harness rail scrolls with no scrollbar (Lucas 2026-11-22): the system scroller drew a wide
    # track over the tiles on hover. Hidden the same way as the session rail's list.
    "webviews/src/agent-session/acpmux/quickModelColumns.css": {
        "overflow": "card scroller keeps its lane",
        "custom": "harness rail scrollbar hidden",
    },
    "webviews/src/agent-session/acpmux/conversation/EditDiffHunks.tsx": {"overflow-style": "@pierre/diffs option"},
    "webviews/src/agent-session/acpmux/conversation/usePierreCode.ts": {"overflow-style": "@pierre/diffs option"},
    "webviews/src/agent-session/acpmux/conversation/CodeToolbarButtons.gallery.tsx": {"overflow-style": "@pierre/diffs option"},
    "webviews/src/pages/github/GitHubFileDiff.tsx": {"overflow-style": "@pierre/diffs option"},
    # The thumbnail grid links system frameworks only, so it pins overlay with its own twin of
    # OverlayScrollView (FileGridScrollView).
    "Packages/macOS/CmuxNext/Sources/CmuxNextFileGrid/FileGridView.swift": {"style": "OverlayScrollView twin, system frameworks only", "scroll-view": "is the OverlayScrollView twin"},
    # The terminal's scroller pins overlay in its own scrollerStyle override (the first such pin).
    # As an OverlayScrollView subclass its nonisolated deinit and its clip observer's weak self
    # failed Swift 6's sending check, so it stays an NSScrollView with the same override.
    "Packages/macOS/CmuxNext/Sources/CmuxNextTerminal/TerminalScroller.swift": {"scroll-view": "pins overlay with its own override"},
    # The vendored MessagesLab compose box, overlay as SCROLLBARS-THIN asks (as NativeScroll.swift).
    "Packages/Shared/CmuxMessagesLab/Sources/MessagesLabHome/Vendor/appkit-native/Compose.swift": {"style": "Home compose, vendored"},
    # Gallery only (PathPicker parity, #19533): a fixed gutter keeps the field's width the same
    # across folder sizes so frames compare. The shipped picker keeps the shared style.
    "webviews/src/viewer-empty/PathPicker.gallery.css": {"overflow": "gallery parity frames", "gutter": "gallery parity frames"},
    "webviews/src/pierre-options.ts": {
        "overflow-style": "@pierre/diffs option",
        # The @pierre/trees list draws its own scroller in this gutter; the gutter width is 0 for
        # overlay and 6px only for "Always" (--trees-scrollbar-gutter-override in styles.css).
        "gutter": "@pierre/trees gutter, sized by the host style",
    },
}

SWIFT_RULES = [
    ("style", re.compile(r"\bscrollerStyle\s*=\s*\.(legacy|overlay)\b"), "forced scroller style; use SystemScrollers.follow/observe"),
    ("indicators", re.compile(r"showsIndicators\s*:\s*false"), "hidden scroll indicators; drop it (the system decides)"),
    ("indicators", re.compile(r"\.scrollIndicators\(\s*\.(never|hidden)"), "hidden scroll indicators; use .automatic"),
    ("indicators", re.compile(r"\.scrollIndicators\(\s*\.visible"), "always-visible scroll indicators; use .automatic"),
    ("autohide", re.compile(r"\bautohidesScrollers\s*=\s*false\b"), "an empty scroller track; use SystemScrollers.follow"),
]
# CmuxNext only: a scroll view is an OverlayScrollView (SystemScrollers.swift), whose style AppKit
# cannot reset to legacy when a mouse comes or goes (Universal Control): a legacy style takes the
# scroller's width from the clip and every row reflows (handbook: layout-width-depends-on-scroller-style).
NEXT_SWIFT_RULES = [
    ("scroll-view", re.compile(r"(?<![\w.])NSScrollView\s*\((?:\)|frame:)"), "a plain NSScrollView reflows on a scroller-style flip; use OverlayScrollView"),
    ("scroll-view", re.compile(r"\bclass\s+\w+\s*:\s*NSScrollView\b"), "a scroll view subclass of NSScrollView reflows on a scroller-style flip; subclass OverlayScrollView"),
]
WEB_RULES = [
    ("overflow", re.compile(r"overflow(-[xy])?\s*:\s*scroll\b"), "overflow: scroll; use auto"),
    ("overflow", re.compile(r"(?<![\w-])overflow-(x-|y-)?scroll(?![\w-])"), "Tailwind overflow-scroll; use overflow-auto"),
    ("overflow-style", re.compile(r"\boverflow[XY]?\s*:\s*[\"'`]scroll[\"'`]"), "a React overflow: \"scroll\" style; use \"auto\""),
    ("custom", re.compile(r"scrollbar-width\s*:"), "scrollbar-width makes a custom scrollbar"),
    ("custom", re.compile(r"scrollbar-color\s*:"), "scrollbar-color makes a custom scrollbar"),
    ("custom", re.compile(r"\bscrollbar(Width|Color)\s*:"), "a React scrollbarWidth/Color style makes a custom scrollbar"),
    ("custom", re.compile(r"::-webkit-scrollbar"), "::-webkit-scrollbar makes a custom scrollbar"),
    ("gutter", re.compile(r"scrollbar-gutter\s*:\s*stable"), "scrollbar-gutter: stable leaves an empty gutter for \"Always\""),
    ("gutter", re.compile(r"\bscrollbarGutter\s*:"), "a React scrollbarGutter style leaves an empty gutter"),
]
WEB_EXT = (".css", ".ts", ".tsx", ".html", ".mjs", ".js")
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)
BLOCK_COMMENT_B = re.compile(rb"/\*.*?\*/", re.S)
_SKIP_DIRS = frozenset(("node_modules", "generated", "dist", ".build"))


def _strip_comment_b(match):
    chunk = match.group(0)
    return b"\n" * chunk.count(b"\n") if b"\n" in chunk else b""


def _strip_comment(match):
    chunk = match.group(0)
    return "\n" * chunk.count("\n") if "\n" in chunk else ""


def files(base, exts):
    top = os.path.join(root, base)
    if not os.path.isdir(top):
        return
    rel_top = os.path.relpath(top, root)
    stack = [(top, "" if rel_top == "." else rel_top)]
    skip_dirs = _SKIP_DIRS
    while stack:
        cur, rel_cur = stack.pop()
        subdirs = []
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    rel = f"{rel_cur}/{name}" if rel_cur else name
                    if is_dir:
                        if name not in skip_dirs and not entry.is_symlink():
                            subdirs.append((entry.path, rel))
                    elif name.endswith(exts) and ".test." not in name:
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        yield rel, entry.path
        except OSError:
            continue
        if subdirs:
            stack.extend(reversed(subdirs))


_SWIFT_RULE_NEEDLES = ("scrollerStyle", "showsIndicators", "scrollIndicators", "autohidesScrollers")
_NEXT_SWIFT_NEEDLES = ("NSScrollView",)
_WEB_RULE_NEEDLES = ("overflow", "scrollbar")


def scan_text(rel, text, rules, strip, needles=None):
    if strip and "/*" in text:
        # Keep line numbers: replace each comment by its newlines.
        text = BLOCK_COMMENT.sub(_strip_comment, text)
    if needles is not None and not any(n in text for n in needles):
        return []
    off = ALLOWED_RULES.get(rel, {})
    active = [(rule, pattern, why) for rule, pattern, why in rules if rule not in off and pattern.search(text)]
    if not active:
        return []
    is_swift = rel.endswith(".swift")
    out = []
    for number, line in enumerate(text.splitlines(), 1):
        code = line.split("//", 1)[0] if is_swift else line
        for rule, pattern, why in active:
            if pattern.search(code):
                out.append(f"{rel}:{number}: {why}: {line.strip()}")
    return out


# A SwiftUI ScrollView takes the shared thin scroller on its content, and a List on its rows
# (`.thinScrollers()`); a file needs at least one per ScrollView or List. Only a file that imports SwiftUI
# can name SwiftUI's (no CmuxNext module re-exports it), so `List(expectedMachineID:)` in a Foundation-only
# file (AgentCLIIntentLedger's own List request) is not one.
SWIFTUI_SCROLL = re.compile(r"(?<![A-Za-z])(?:ScrollView|List)\s*[({]")
SWIFTUI_IMPORT = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+"
    r"(?:(?:struct|class|enum|protocol|typealias|func|var|let)\s+)?SwiftUI\b",
    re.M,
)
STRING = re.compile(r'"(?:[^"\\\n]|\\.)*"')


def swiftui_scrolls_text(rel, text):
    if "SwiftUI" not in text or ("ScrollView" not in text and "List" not in text):
        return []
    if not SWIFTUI_IMPORT.search(text):
        return []
    lines = [STRING.sub('""', line).split("//", 1)[0] for line in text.splitlines()]
    scrolls = [number for number, code in enumerate(lines, 1) if SWIFTUI_SCROLL.search(code)]
    if len(scrolls) <= sum(code.count(".thinScrollers()") for code in lines):
        return []
    return [f"{rel}:{number}: a SwiftUI ScrollView or List without .thinScrollers(): {lines[number - 1].strip()}"
            for number in scrolls]


@contextlib.contextmanager
def _managed_fork_pool(workers):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


_SCROLLBAR_WORK = []


def _scan_scrollbars_slice(bounds):
    start, end = bounds
    work = _SCROLLBAR_WORK
    out = []
    for idx in range(start, end):
        mode, rel, path = work[idx]
        try:
            with open(path, "rb") as fh:
                raw = fh.read()
        except OSError:
            continue
        if mode == 2:
            has_ov_sb = b"overflow" in raw or b"scrollbar" in raw
            if not has_ov_sb:
                if b"/*" not in raw or b"*/" not in raw:
                    continue
                stripped_b = BLOCK_COMMENT_B.sub(_strip_comment_b, raw)
                if b"overflow" not in stripped_b and b"scrollbar" not in stripped_b:
                    continue
                if raw.isascii():
                    out.extend(scan_text(rel, stripped_b.decode("ascii"), WEB_RULES, strip=False, needles=None))
                    continue
            text = raw.decode("utf-8", errors="replace")
            if b"/*" in raw:
                out.extend(scan_text(rel, text, WEB_RULES, strip=True, needles=_WEB_RULE_NEEDLES))
            else:
                out.extend(scan_text(rel, text, WEB_RULES, strip=False, needles=None))
        elif mode == 1:
            has_swift = (
                b"scrollerStyle" in raw
                or b"showsIndicators" in raw
                or b"scrollIndicators" in raw
                or b"autohidesScrollers" in raw
            )
            has_swiftui = b"SwiftUI" in raw and (b"ScrollView" in raw or b"List" in raw)
            has_next = b"NSScrollView" in raw
            if not (has_swift or has_swiftui or has_next):
                continue
            text = raw.decode("utf-8", errors="replace")
            if has_swift:
                out.extend(scan_text(rel, text, SWIFT_RULES, strip=False, needles=None))
            if has_swiftui:
                out.extend(swiftui_scrolls_text(rel, text))
            if has_next:
                out.extend(scan_text(rel, text, NEXT_SWIFT_RULES, strip=False, needles=None))
        else:
            if (
                b"scrollerStyle" not in raw
                and b"showsIndicators" not in raw
                and b"scrollIndicators" not in raw
                and b"autohidesScrollers" not in raw
            ):
                continue
            text = raw.decode("utf-8", errors="replace")
            out.extend(scan_text(rel, text, SWIFT_RULES, strip=False, needles=None))
    return out


work_items = []
for base in SWIFT_ROOTS:
    mode = 1 if base == "Packages/macOS/CmuxNext/Sources" else 0
    for rel, path in files(base, (".swift",)):
        if rel not in ALLOWED:
            work_items.append((mode, rel, path))
for base in WEB_ROOTS:
    for rel, path in files(base, WEB_EXT):
        if rel not in ALLOWED:
            work_items.append((2, rel, path))

_SCROLLBAR_WORK = work_items
problems = []
n_items = len(work_items)
workers = min(os.cpu_count() or 1, 8)
if (
    n_items >= 256
    and workers >= 2
    and threading.active_count() == 1
    and getattr(sys.modules.get(__name__), "_scan_scrollbars_slice", None) is _scan_scrollbars_slice
):
    chunk_size = max(128, (n_items + workers * 2 - 1) // (workers * 2))
    slices = [(i, min(i + chunk_size, n_items)) for i in range(0, n_items, chunk_size)]
    try:
        with _managed_fork_pool(workers) as pool:
            for batch in pool.map(_scan_scrollbars_slice, slices):
                if batch:
                    problems.extend(batch)
    except (OSError, ValueError):
        problems = _scan_scrollbars_slice((0, n_items))
else:
    problems = _scan_scrollbars_slice((0, n_items))

warn_max = int(os.environ.get("SCROLLBARS_WARN_MAX") or 0)
if problems and len(problems) <= warn_max:
    for p in problems:
        print(f"::warning title=ratchet debt::{p}")
    print(f"check-scrollbars: {len(problems)} hits are ratchet debt (ceiling {warn_max})")
    sys.exit(0)
if problems:
    if warn_max:
        print(f"check-scrollbars: {len(problems)} hits are over the hard ceiling of {warn_max}")
    print("check-scrollbars: scrollbars use the one shared style (SCROLLBARS-THIN)")
    for p in problems:
        print("  " + p)
    sys.exit(1)
print("check-scrollbars: ok")
PY
