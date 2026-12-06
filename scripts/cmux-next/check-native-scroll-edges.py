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

Baseline: scripts/cmux-next/native-scroll-edges-baseline.tsv, one `path<TAB>rule<TAB>why` row per
reviewed exception (a horizontal fade, a truncation fade, a Mac list with no native route yet). It
only shrinks: a row no finding matches is stale and fails, so a fixed file leaves the list (a row whose
file is not in the tree, as in the pre-push gate's trees of changed files, is not judged).

Usage: check-native-scroll-edges.py [repo-root]
"""
from __future__ import annotations

import re
import subprocess
import sys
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
    r"(?<![\w.])(?:\.)?((?:[A-Z]\w*)?(?:TopFade|BottomFade|ScrollFade|EdgeFade|ScrollEdgeFade|EdgeScrim|StatusScrim|EdgeVeil|StuckVeil)\w*)\s*\(",
    re.IGNORECASE,
)
GRADIENT = re.compile(r"\bCAGradientLayer\b|\bLinearGradient\s*\(|\bNSGradient\s*\(|\bdrawLinearGradient\s*\(")
SCROLL_READ = re.compile(
    r"\bcontentOffset\b|\bonScrollGeometryChange\b|\bboundsDidChangeNotification\b|\bscrollViewDidScroll\b|\bdocumentVisibleRect\b"
)
HIDES_NATIVE = re.compile(
    r"\b(?:top|bottom)EdgeEffect\.isHidden\s*=\s*true\b"
    r"|\.scrollEdgeEffectHidden\(\s*(?:true\s*,\s*)?for:\s*\.(?:top|bottom|vertical|all)\b"
    r"|\.scrollEdgeEffectHidden\(\s*(?:true\s*)?\)"
)
MATERIAL = re.compile(
    r"\.background\(\s*\.(?:bar|ultraThinMaterial|thinMaterial|regularMaterial|thickMaterial|ultraThickMaterial)\b"
    r"|\bUIVisualEffectView\b|\bNSVisualEffectView\b|\bUIBlurEffect\b"
)
INSET = re.compile(r"\.safeAreaInset\(\s*edge:\s*\.(?:top|bottom)\b")
MASK = re.compile(r"\.mask\s*[({]")
VERTICAL = re.compile(r"startPoint:\s*\.(?:top|bottom)\b|endPoint:\s*\.(?:top|bottom)\b")
SCROLLER = re.compile(r"\bScrollView\s*[({]|\bList\s*[({]")
# How far after `.mask` its gradient may sit.
MASK_WINDOW = 4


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
    lines = code_lines(text)
    code = "\n".join(lines)
    found: list[tuple[str, int, str]] = []

    def line_of(match: re.Match[str]) -> int:
        return code.count("\n", 0, match.start()) + 1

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
    scroll = SCROLL_READ.search(code)
    if gradient and scroll:
        found.append(("scroll-gradient", line_of(gradient),
                      f"{gradient.group(0).strip('( ')} with {scroll.group(0)} (line {line_of(scroll)})"))
    hides = HIDES_NATIVE.search(code)
    drawn = gradient or MATERIAL.search(code)
    if hides and drawn:
        found.append(("hidden-native", line_of(hides), f"{hides.group(0).strip()} beside a drawn edge"))
    if SCROLLER.search(code):
        for index, line in enumerate(lines):
            if not MASK.search(line):
                continue
            window = "\n".join(lines[index:index + MASK_WINDOW])
            if "LinearGradient" in window and VERTICAL.search(window):
                found.append(("scroll-mask", index + 1, "a vertical gradient mask beside a ScrollView or List"))
                break
    inset = INSET.search(code)
    backing = MATERIAL.search(code)
    if inset and backing:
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


def load_baseline(root: Path) -> dict[tuple[str, str], str]:
    rows: dict[tuple[str, str], str] = {}
    path = root / BASELINE
    if not path.exists():
        return rows
    for number, raw in enumerate(path.read_text().splitlines(), 1):
        if not raw.strip() or raw.startswith("#"):
            continue
        parts = raw.split("\t")
        if len(parts) != 3 or parts[1] not in RULES or not parts[2].strip():
            sys.exit(f"check-native-scroll-edges: {BASELINE}:{number}: want `path<TAB>rule<TAB>why` with a rule of "
                     f"{', '.join(RULES)} and a reason: {raw!r}")
        rows[(parts[0], parts[1])] = parts[2]
    return rows


def check(root: Path, files: list[str] | None = None) -> list[str]:
    """Failure lines; empty when clean."""
    files = tracked_swift(root) if files is None else files
    baseline = load_baseline(root)
    used: set[tuple[str, str]] = set()
    failures: list[str] = []
    for rel in files:
        try:
            text = (root / rel).read_text(errors="replace")
        except OSError:
            continue
        for rule, line, detail in findings_for(rel, text):
            if (rel, rule) in baseline:
                used.add((rel, rule))
                continue
            failures.append(f"{rel}:{line}: {rule}: {detail}")
    for key in sorted(set(baseline) - used):
        # The pre-push gate's trees hold only the files a push changed: a row for a file not in the tree is not judged.
        if not (root / key[0]).exists():
            continue
        failures.append(f"{BASELINE}: stale row `{key[0]}\t{key[1]}`: nothing matches it now; delete the row")
    return failures


def main(argv: list[str]) -> int:
    root = Path(argv[1] if len(argv) > 1 else Path(__file__).resolve().parents[2])
    failures = check(root)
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
