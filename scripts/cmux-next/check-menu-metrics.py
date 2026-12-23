#!/usr/bin/env python3
"""Fail a menu that sets its own row paddings (Leo 2026-10-21, on Lawrence's screenshots of two
menus whose highlights, separators and columns sat at different x).

Every menu's highlight inset, separator inset, icon and text columns and shortcut column come from
the one grid, schemas/menu-metrics/menu-metrics.json (`MenuMetrics` in Swift). A menu surface here
is a Swift type whose name says it builds or draws a menu: a menu, popup or picker (`BrowserDownloadsMenu`),
its row, item, header, separator or strip, the style or layout type that holds a menu's metrics, or an
editor's row. In those files this check fails, also on an expression split over several lines:

- a horizontal metric declared with its own number (`static let inset: CGFloat = 5`, `let padding: CGFloat = 4`):
  names ending in X, or containing inset, padding, leading, trailing, indent or margin, and a row's or
  highlight's radius;
- a highlight drawn at its own inset (`bounds.insetBy(dx: 5`);
- a row laid out at its own x (`NSRect(x: 3`, `NSPoint(x: 10`) or with its own leading or trailing
  constraint constant (`leadingAnchor, constant: Metrics.space3`).

Files still on their own grid are listed in DEBT; the list only shrinks. Every run first checks the rules
against the examples in SELF_TEST, the menus they must fail and the ones they must pass. Run from anywhere:

    python3 scripts/cmux-next/check-menu-metrics.py [ROOT]
"""
import multiprocessing, os, re, sys, threading

SOURCES = "Packages/macOS/CmuxNext/Sources"
# The grid itself (gen-menu-metrics.py --check holds it to the JSON).
GRID = "CmuxNextDesign/MenuMetrics.swift"
# Menus not yet on the grid: each moves to MenuMetrics in its own follow-up and leaves this list.
DEBT = {
    "CmuxNextTabs/Groups/Editor/TabGroupEditorControls.swift",
    "CmuxNextPalette/PaletteActionsMenuView.swift",
    "CmuxNextDesign/Overlay/PopupRowView.swift",
    "CmuxNextDesign/Overlay/WebPopupHost.swift",
    "CmuxNextDesign/PopupStyle.swift",
    "CmuxNextBrowser/UI/ExtensionsMenu/ExtensionsMenuStyle.swift",
}
# Files whose type names read as a menu but whose flagged metrics are not a menu row's: each with why.
NOT_MENUS = {
    # The Mac screen's toggle switch: its knob inset sits in a file that also adds NSMenuItem helpers.
    "CmuxNextMacScreen/MacScreenButtons.swift",
    # The DEBUG `debug.object_menu` capture command: its NSPoint is where it pops the pane's own menu up
    # (80 pt into a pane whose tab bar is hidden), a click location, not a row of a menu it draws.
    "CmuxNextApp/Control/DebugObjectMenu.swift",
    # The Chief's live computer screen over the Messages page: a glass card around a screenshot, with no
    # rows; its inset frames the screen and its ✕ sits in the card's corner.
    "CmuxNextHomeEngine/HomeChiefComputerPopup.swift",
    # The browser profile menu's identity card (a whole item view, not a row): its padding is the plate's interior,
    # and its plate inset is `MenuMetrics.highlightInset`, which CmuxNextActions cannot import (it does not depend on
    # CmuxNextDesign); MenuPaletteParityTests holds the two equal.
    "CmuxNextActions/MenuProfileCardView.swift",
}
# The system menu bar's status item (`MenuBarIcon`) is an icon, not a menu.
NOT_SURFACE = re.compile(r"MenuBar")
SURFACE = re.compile(r"\b(?:class|struct|enum|extension)\s+(\w*(?:Menu|Popup|Picker)s?(?:Row|Item|Header|Separator|Strip|Style|Layout|Metrics)?\w*?\b|\w*EditorRow\w*)(?=[\s:{<])")
NUMBER = r"-?\d+(?:\.\d+)?"
HORIZONTAL = r"\w*(?:[a-z]X|[Ii]nset|[Pp]adding|[Ll]eading|[Tt]railing|[Ii]ndent|[Mm]argin|(?:[Hh]ighlight|[Rr]ow)\w*Radius)\w*"
RULES = [
    (re.compile(r"\b(?:let|var)\s+(" + HORIZONTAL + r")\s*(?::\s*CGFloat)?\s*=\s*" + NUMBER + r"\b"),
     "declares its own horizontal metric"),
    (re.compile(r"\bbounds\.insetBy\(\s*dx:\s*" + NUMBER + r"\b"), "draws its highlight at its own inset"),
    (re.compile(r"\bNS(?:Rect|Point)\(\s*x:\s*(?!0\b)" + NUMBER + r"\b"), "places a row part at its own x"),
    # One constraint call: up to its closing parenthesis, over any line breaks.
    (re.compile(r"(?:leading|trailing)Anchor\b[^)]*?\bconstant:\s*(?![^)]*MenuMetrics)[^\s)]"),
     "lays out a row with its own leading or trailing constant"),
]
# Menus the rules must fail, and ones they must pass.
SELF_TEST = [
    (True, "enum BrowserDownloadsMenu {\n    static let leadingInset: CGFloat = 5\n}"),
    (True, "final class RowView: NSView {}\nstruct ProfileMenuItem {\n    let r = NSRect(\n        x: 3, y: 0, width: 1, height: 1)\n}"),
    (True, "final class EditorRowView {\n    func f() { a.leadingAnchor.constraint(\n        equalTo: b.leadingAnchor,\n        constant: 8) }\n}"),
    (True, "struct PopupStyle2 {\n    func f() { bounds.insetBy(\n        dx: 4, dy: 0) }\n}"),
    (False, "enum BrowserDownloadsMenu {\n    static let leadingInset = MenuMetrics.iconX\n    let r = NSRect(x: 0, y: 0, width: 1, height: 1)\n}"),
    (False, "final class EditorRowView {\n    func f() { a.leadingAnchor.constraint(\n        equalTo: b.leadingAnchor,\n        constant: MenuMetrics.iconX) }\n}"),
    (False, "struct ToolbarButton {\n    static let leadingInset: CGFloat = 5\n}"),
    (False, "enum BrowserDownloadsMenu {\n    // static let leadingInset: CGFloat = 5\n}"),
    (False, "public struct MenuBarIcon {\n    static let glyphRect = NSRect(x: 1.2, y: 1.5, width: 11.6, height: 15.0)\n}"),
]


def strip_comment(line):
    at = line.find("//")
    return line if at < 0 else line[:at]


def violations(text):
    """(line, why) for each rule a menu surface's text breaks; nothing for a file that is not one."""
    if not any(not NOT_SURFACE.search(match.group(1)) for match in SURFACE.finditer(text)):
        return None
    lines = text.splitlines()
    # Comments blanked, line breaks kept, so a match's start gives its line.
    code = "\n".join(strip_comment(line) for line in lines)
    found = []
    for pattern, why in RULES:
        for match in pattern.finditer(code):
            found.append((code.count("\n", 0, match.start()) + 1, why))
    return sorted(found)


def self_test():
    for must_fail, text in SELF_TEST:
        if bool(violations(text)) != must_fail:
            print("check-menu-metrics.py's rules %s this example:\n%s" % ("pass" if must_fail else "fail", text))
            sys.exit(2)


_SURFACE_BYTES_RE = re.compile(rb"Menu|Popup|Picker|EditorRow")


def _usable_cpus():
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _collect_swift(base):
    if not os.path.isdir(base):
        return []
    sep = os.sep
    base_prefix = base.rstrip(sep) + sep
    prefix_len = len(base_prefix)
    items = []
    stack = [base]
    while stack:
        folder = stack.pop()
        try:
            with os.scandir(folder) as it:
                entries = list(it)
        except OSError:
            continue
        for entry in entries:
            try:
                is_dir = entry.is_dir(follow_symlinks=True)
            except OSError:
                continue
            if is_dir:
                try:
                    is_link = entry.is_symlink()
                except OSError:
                    continue
                if not is_link:
                    stack.append(entry.path)
                continue
            name = entry.name
            if not name.endswith(".swift") or name.endswith(".generated.swift"):
                continue
            path = entry.path
            relative = path[prefix_len:] if path.startswith(base_prefix) else os.path.relpath(path, base)
            items.append((relative, path))
    items.sort(key=lambda pair: pair[0])
    return items


def _scan_batch(items):
    surface_b = _SURFACE_BYTES_RE
    seen = []
    failures = []
    for relative, path in items:
        with open(path, "rb") as handle:
            raw = handle.read()
        if surface_b.search(raw) is None:
            continue
        text = raw.decode("utf-8")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        found = violations(text)
        if found is None:
            continue
        seen.append(relative)
        if relative in DEBT or relative in NOT_MENUS or relative == GRID:
            continue
        lines = text.splitlines()
        for number, why in found:
            failures.append("%s/%s:%d: %s; take it from MenuMetrics (schemas/menu-metrics/menu-metrics.json): %s"
                            % (SOURCES, relative, number, why, lines[number - 1].strip()))
    return seen, failures


def _scan_all(items):
    workers = min(_usable_cpus(), 8)
    if (
        len(items) >= 256
        and workers >= 2
        and sys.platform != "win32"
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_batch", None) is _scan_batch
    ):
        chunk_size = max(64, (len(items) + workers * 4 - 1) // (workers * 4))
        chunks = [items[i:i + chunk_size] for i in range(0, len(items), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
        except (OSError, ValueError):
            return _scan_batch(items)
        try:
            parts = pool.map(_scan_batch, chunks)
            pool.close()
            pool.join()
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        seen, failures = [], []
        for s_part, f_part in parts:
            seen.extend(s_part)
            failures.extend(f_part)
        return seen, failures
    return _scan_batch(items)


def main():
    self_test()
    args = [arg for arg in sys.argv[1:] if not arg.startswith("--")]
    root = os.path.abspath(args[0] if args else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
    base = os.path.join(root, SOURCES)
    seen_list, failures = _scan_all(_collect_swift(base))
    seen = set(seen_list)
    stale = sorted((DEBT | NOT_MENUS) - seen)
    for relative in stale:
        failures.append("%s: listed in DEBT or NOT_MENUS but no longer a menu surface; remove it from scripts/cmux-next/check-menu-metrics.py" % relative)
    if failures:
        print("\n".join(failures))
        print("%d menu metric violation(s)" % len(failures))
        sys.exit(1)
    print("menu metrics: %d menu surface file(s) on the grid, %d still in DEBT" % (len(seen - DEBT - NOT_MENUS), len(DEBT & seen)))
    if "--list" in sys.argv[1:]:
        print("\n".join(sorted(seen)))


if __name__ == "__main__":
    main()
