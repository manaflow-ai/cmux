#!/usr/bin/env python3
# Reads (scripts/ci/guard_step_inputs.py; check_pool_affected.py --verify --match check-native-scroll-edges.py holds it):
# guard-inputs: Packages/macOS/CmuxNext/Sources/**/*.swift Packages/Shared/**/*.swift Packages/iOS/**/*.swift
# guard-inputs: cmux-next-ios/**/*.swift scripts/cmux-next/native-scroll-edges-baseline.tsv
"""Fails when cmux NEXT's Swift fakes a scroll view's top or bottom scroll edge effect by hand.

Aziz, 2026-12-05: "find every place in cmux-next (iOS and macOS) where a fake scroll edge effect is
used (hand-made gradients, blur/material overlays, masks faking the top/bottom scroll edge) and
replace each with the real native API-backed scroll edge effect ... Add a guard so fake ones can't
come back."

The scroll edge is the system's: UIKit's `UIScrollView.topEdgeEffect` / `bottomEdgeEffect` with a
`UIScrollEdgeElementContainerInteraction` on the bar that floats over the page (`TopBarEdgeShelf`
for a bar drawn in another layer), SwiftUI's `.safeAreaBar` with `.scrollEdgeEffectStyle`, AppKit's
`NSScrollEdgeEffectStyle` on a titlebar or split view item accessory. A fake drifts from the system
look on every OS release (iOS 26's wash, iOS 27's blur), stacks on the native edge where both run,
and costs a full-screen mask or gradient on every scroll frame.

Rules (Swift under the scopes below, test sources excluded, comment lines ignored):
  fade-type       a type, property or function named for a hand-drawn scroll edge:
                  `TopFade`, `BottomFade`, `ScrollFade`, `EdgeFade`, `ScrollEdgeFade`, `EdgeScrim`,
                  `StatusScrim`, `EdgeVeil`, `StuckVeil`, `TopScrim`, `BottomScrim` in its name.
  fade-use        such a type built or applied (`ScrollEdgeFadeView(scrollView:)`, `.scrollEdgeFade()`):
                  a new scroll view behind an existing hand-drawn edge.
  scroll-gradient a gradient or gradient mask (CAGradientLayer, LinearGradient, NSGradient,
                  drawLinearGradient) in a file that reads a scroll position (contentOffset,
                  onScrollGeometryChange, a clip view's boundsDidChangeNotification,
                  scrollViewDidScroll, documentVisibleRect): the shape of a fade that follows the
                  scroll. A gradient that is not a scroll edge (a truncation fade on a capped body,
                  a shimmer, a horizontal key row) goes in the baseline with its reason.
  scroll-mask     a vertical gradient mask (`.mask(LinearGradient(... .top ... .bottom))`, or the same in a
                  `.mask { }` block) in a file with a SwiftUI ScrollView or List: content fading at the
                  scroll view's top or bottom.
  hidden-native   the native top or bottom edge hidden (`topEdgeEffect.isHidden = true`,
                  `bottomEdgeEffect.isHidden = true`, `.scrollEdgeEffectHidden(true, for: .top /
                  .bottom / .vertical / .all)`) in a file that also draws a gradient or a material:
                  the system's edge turned off so a hand-drawn one can take its place.
  material-strip  `.safeAreaInset(edge: .top | .bottom)` in a file that backs a view with `.bar` or a
                  `Material` (in the inset's content or a helper it calls): the pre-iOS 26 way to fake
                  a bar's edge. `.safeAreaBar` gives the scroll view the system's edge under the same
                  content.

Baseline: scripts/cmux-next/native-scroll-edges-baseline.tsv, one `path<TAB>rule<TAB>hits<TAB>why` row per
reviewed exception (a horizontal fade, a truncation fade, a Mac list with no native route yet). A file may
have at most `hits` findings of the rule, so a listed file cannot add another fake under the same rule. It
only shrinks: a row above the file's findings must be lowered (or deleted at 0). The pre-push gate keeps
each tree at the pushed copy's lower rows (RATCHET_BASELINES), and judges only the files a push changed: a
row whose file is not in the tree is not judged there; `--strict` (CI, the whole tree) judges it.

Every push runs it (the pre-push gate); CI runs it in the checks job's background pool, which a pull request
touching only cmux-next-ios/ does not start, so for those the hook is the gate.

Usage: check-native-scroll-edges.py [--strict] [repo-root]
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import threading
from pathlib import Path

SCOPES = (
    "Packages/macOS/CmuxNext/Sources/",
    "Packages/Shared/",
    "Packages/iOS/",
    "cmux-next-ios/",
)
# Test sources may name and measure the fakes they guard against.
EXCLUDED = re.compile(r"(^|/)(Tests|UITests|UITestsShared|FlowSuite)/")
BASELINE = "scripts/cmux-next/native-scroll-edges-baseline.tsv"
RULES = ("fade-type", "fade-use", "scroll-gradient", "scroll-mask", "hidden-native", "material-strip")

FADE_NAME = re.compile(
    r"\b(?:class|struct|enum|actor|protocol|typealias|let|var|func|case)\s+"
    r"(\w*(?:TopFade|BottomFade|ScrollFade|EdgeFade|ScrollEdgeFade|EdgeScrim|StatusScrim|EdgeVeil|StuckVeil|TopScrim|BottomScrim)\w*)",
    re.IGNORECASE,
)
# A hand-drawn edge's type built or applied elsewhere (`ScrollEdgeFadeView(scrollView:)`, `.scrollEdgeFade()`).
FADE_USE = re.compile(
    r"(?:\.|(?<![\w.]))((?:[A-Z]\w*)?(?:TopFade|BottomFade|ScrollFade|EdgeFade|ScrollEdgeFade|EdgeScrim|StatusScrim|EdgeVeil|StuckVeil)\w*)\s*\(",
    re.IGNORECASE,
)
GRADIENT = re.compile(r"\bCAGradientLayer\b|\bLinearGradient\s*\(|\.linearGradient\s*\(|\bNSGradient\s*\(|\bdrawLinearGradient\s*\(")
SCROLL_READ = re.compile(
    r"\bcontentOffset\b|\bonScrollGeometryChange\b|\bboundsDidChangeNotification\b|\bscrollViewDidScroll\b|\bdocumentVisibleRect\b"
)
HIDES_NATIVE = re.compile(
    r"\b(?:top|bottom)EdgeEffect\.isHidden\s*=\s*true\b"
    r"|\.scrollEdgeEffectHidden\(\s*(?:true\s*,\s*)?for:\s*\.(?:top|bottom|vertical|all)\b"
    r"|\.scrollEdgeEffectHidden\(\s*(?:true\s*)?\)"
)
MATERIAL = re.compile(
    r"\.(?:background|fill)\(\s*\.(?:bar|ultraThinMaterial|thinMaterial|regularMaterial|thickMaterial|ultraThickMaterial)\b"
    r"|\bUIVisualEffectView\b|\bNSVisualEffectView\b|\bUIBlurEffect\b"
)
INSET = re.compile(r"\.safeAreaInset\(\s*edge:\s*\.(?:top|bottom)\b")
MASK = re.compile(r"\.mask\s*[({]")
VERTICAL = re.compile(r"startPoint:\s*\.(?:top|bottom)\b|endPoint:\s*\.(?:top|bottom)\b")
SCROLLER = re.compile(r"\bScrollView\s*[({]|\bList\s*[({]")
# How far after `.mask` its gradient may sit.
MASK_WINDOW = 8
# Fast literal pre-filters: FADE_NAME / FADE_USE have leading \w* before an alternation,
# which backtracks across every identifier unless gated by the stem regex first.
FADE_STEM = re.compile(
    r"(?:Top|Bottom|Scroll|Edge|ScrollEdge)Fade|(?:Edge|Status|Top|Bottom)Scrim|(?:Edge|Stuck)Veil",
    re.IGNORECASE,
)
_FADE_SUBSTRS = ("fade", "scrim", "veil")
_ANY_SUBSTRS = ("fade", "scrim", "veil", "gradient", "edgeeffect", "safeareainset")
_ANY_SUBSTRS_B = tuple(s.encode("ascii") for s in _ANY_SUBSTRS)


def code_lines(text: str) -> list[str]:
    """The file's lines with `//` comments blanked (block comments are rare in these files)."""
    out = []
    for line in text.splitlines():
        stripped = line.lstrip()
        if stripped.startswith("//") or stripped.startswith("///") or stripped.startswith("*"):
            out.append("")
            continue
        cut = line.find(" //")
        out.append(line[:cut] if cut >= 0 else line)
    return out


def findings_for(path: str, text: str) -> list[tuple[str, int, str]]:
    """(rule, line, detail) for one file."""
    lower = text.lower()
    if not any(s in lower for s in _ANY_SUBSTRS):
        return []
    lines = code_lines(text)
    code = "\n".join(lines)
    found: list[tuple[str, int, str]] = []

    def line_of(match: re.Match[str]) -> int:
        return code.count("\n", 0, match.start()) + 1

    if any(s in lower for s in _FADE_SUBSTRS) and FADE_STEM.search(code):
        for match in FADE_NAME.finditer(code):
            found.append(("fade-type", line_of(match), match.group(1)))
        declared = {name for _, _, name in found}
        for match in FADE_USE.finditer(code):
            name = match.group(1)
            before = code[max(0, match.start() - 12):match.start()]
            # A declaration (`func updateTopFade(`) is fade-type's; a call of a function the file declares is the file's own.
            if re.search(r"\b(?:func|init)\s*$", before) or name in declared:
                continue
            found.append(("fade-use", line_of(match), name))
    gradient = GRADIENT.search(code)
    if gradient:
        scroll = SCROLL_READ.search(code)
        if scroll:
            for match in GRADIENT.finditer(code):
                found.append(("scroll-gradient", line_of(match),
                              f"{match.group(0).strip('( ')} with {scroll.group(0)} (line {line_of(scroll)})"))
    backing = MATERIAL.search(code)
    drawn = gradient or backing
    if drawn:
        for match in HIDES_NATIVE.finditer(code):
            found.append(("hidden-native", line_of(match), f"{match.group(0).strip()} beside a drawn edge"))
    if "LinearGradient" in code and SCROLLER.search(code):
        for index, line in enumerate(lines):
            if not MASK.search(line):
                continue
            window = "\n".join(lines[index:index + MASK_WINDOW])
            if "LinearGradient" in window and VERTICAL.search(window):
                found.append(("scroll-mask", index + 1, "a vertical gradient mask beside a ScrollView or List"))
    if backing and "safeAreaInset" in code:
        for inset in INSET.finditer(code):
            found.append(("material-strip", line_of(inset), f"safeAreaInset in a file backed by {backing.group(0).strip()} "
                                                            f"(line {line_of(backing)})"))
    return found


def tracked_swift(root: Path) -> list[str]:
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", *[s + "*.swift" for s in SCOPES],
                              *[s + "**/*.swift" for s in SCOPES]],
                             check=True, capture_output=True).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"check-native-scroll-edges: refused: {root} is not a git checkout ({error})")
    return sorted({p for p in out.decode().split("\0") if p and not EXCLUDED.search(p)})


def load_baseline(root: Path) -> dict[tuple[str, str], int]:
    rows: dict[tuple[str, str], int] = {}
    path = root / BASELINE
    if not path.exists():
        return rows
    for number, raw in enumerate(path.read_text().splitlines(), 1):
        if not raw.strip() or raw.startswith("#"):
            continue
        parts = raw.split("\t")
        if len(parts) != 4 or parts[1] not in RULES or not parts[2].isdigit() or not parts[3].strip():
            sys.exit(f"check-native-scroll-edges: {BASELINE}:{number}: want `path<TAB>rule<TAB>hits<TAB>why` with a rule of "
                     f"{', '.join(RULES)}, a count and a reason: {raw!r}")
        rows[(parts[0], parts[1])] = int(parts[2])
    return rows


def _scan_scroll_edges_chunk(
    task: tuple[str, list[str]],
) -> list[tuple[str, list[tuple[str, int, str]]]]:
    root_str, rels = task
    out: list[tuple[str, list[tuple[str, int, str]]]] = []
    join = os.path.join
    needles_b = _ANY_SUBSTRS_B
    for rel in rels:
        try:
            with open(join(root_str, rel), "rb") as handle:
                raw_b = handle.read()
        except OSError:
            continue
        low_b = raw_b.lower()
        if not any(s in low_b for s in needles_b):
            continue
        text = raw_b.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        found = findings_for(rel, text)
        if found:
            out.append((rel, found))
    return out


def check(root: Path, files: list[str] | None = None, strict: bool = False) -> list[str]:
    """Failure lines; empty when clean. STRICT judges rows whose file the tree lacks (CI's whole tree)."""
    files = tracked_swift(root) if files is None else files
    baseline = load_baseline(root)
    counts: dict[tuple[str, str], int] = {}
    failures: list[str] = []
    root_str = str(root)
    scanned: list[tuple[str, list[tuple[str, int, str]]]] = []
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(files) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_scroll_edges_chunk", None) is _scan_scroll_edges_chunk
    ):
        try:
            import multiprocessing
            from concurrent.futures import ProcessPoolExecutor

            chunk_size = max(128, (len(files) + workers * 2 - 1) // (workers * 2))
            chunks = [(root_str, files[i:i + chunk_size]) for i in range(0, len(files), chunk_size)]
            with ProcessPoolExecutor(workers, mp_context=multiprocessing.get_context("fork")) as pool:
                for batch in pool.map(_scan_scroll_edges_chunk, chunks):
                    scanned.extend(batch)
        except (OSError, ValueError):
            scanned = _scan_scroll_edges_chunk((root_str, files))
    else:
        scanned = _scan_scroll_edges_chunk((root_str, files))
    for rel, file_findings in scanned:
        by_rule: dict[str, list[tuple[int, str]]] = {}
        for rule, line, detail in file_findings:
            by_rule.setdefault(rule, []).append((line, detail))
        for rule, hits in by_rule.items():
            allowed = baseline.get((rel, rule), 0)
            counts[(rel, rule)] = len(hits)
            if len(hits) <= allowed:
                continue
            extra = f" ({len(hits)} found, the baseline allows {allowed})" if allowed else ""
            for line, detail in sorted(hits):
                failures.append(f"{rel}:{line}: {rule}: {detail}{extra}")
    for key, allowed in sorted(baseline.items()):
        found = counts.get(key, 0)
        if found >= allowed:
            continue
        # The pre-push gate's trees hold only the files a push changed: a row for a file not in the tree is not judged.
        if not strict and not (root / key[0]).exists():
            continue
        action = f"lower it to {found}" if found else "delete the row"
        failures.append(f"{BASELINE}: row `{key[0]}\t{key[1]}\t{allowed}` is above the {found} finding(s) now: {action}")
    return failures


def main(argv: list[str]) -> int:
    args = argv[1:]
    strict = "--strict" in args
    args = [a for a in args if a != "--strict"]
    root = Path(args[0] if args else Path(__file__).resolve().parents[2])
    failures = check(root, strict=strict)
    if failures:
        print("check-native-scroll-edges: a scroll edge drawn by hand. Use the system's edge instead:")
        print("  UIKit: scrollView.topEdgeEffect / bottomEdgeEffect + UIScrollEdgeElementContainerInteraction on the bar")
        print("         (TopBarEdgeShelf for a bar in another layer); SwiftUI: .safeAreaBar + .scrollEdgeEffectStyle;")
        print("  AppKit: NSScrollEdgeEffectStyle on a titlebar or split view item accessory.")
        print(f"  Not a scroll edge (a truncation fade, a shimmer)? Add a reviewed row to {BASELINE}.")
        for failure in failures:
            print(f"  {failure}")
        return 1
    print("check-native-scroll-edges: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
