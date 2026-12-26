#!/usr/bin/env python3
"""Check the parity inventory. --require-green additionally enforces acceptance."""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import runpy
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
ANDROID = ROOT / "cmux-next-android"
IOS = ROOT / "cmux-next-ios"
MATRIX = ROOT / "docs/android-parity/ios-parity-matrix.md"
CAPTURES = {"android": ROOT / "artifacts/android-parity", "ios": ROOT / "artifacts/ios-parity/evidence"}
STATUS = ("Green", "In progress", "Open")
# A dropped row must fail even when every remaining row is green.
SECTIONS = {
    "Launch, identity, onboarding and shell": {"LA": 12},
    "Workspaces, tabs and navigation": {"WS": 14},
    "Terminal": {"TE": 11},
    "Agent chat and transcript": {"AC": 10},
    "Chief, Home and cloud": {"CH": 10},
    "Feed, artifacts and diff": {"FE": 3, "AR": 3, "DI": 1},
    "Browser, simulator and screen sharing": {"BR": 4, "SI": 1, "SH": 2},
    "Settings and account": {"SE": 11},
    "Shared model, protocol and persistence parity": {"RU": 10},
    "Gesture and accessibility parity checklist": {"GE": 10},
}
EXPECTED = {
    f"{prefix}-{n:02}": name
    for name, counts in SECTIONS.items()
    for prefix, count in counts.items()
    for n in range(1, count + 1)
}
# Screenshots can show a resting state. A gesture needs a recording, even if
# the reviewer accidentally omits the interaction flag for these contracts.
INTERACTIONS = {key for key in EXPECTED if key.startswith("GE-")} | {
    "WS-09", "WS-10", "TE-06", "FE-03", "BR-02", "SH-02",
}
VARIANTS = "Variant matrix required for final evidence"
FLOW_SECTION = "FlowSuite coverage"
DIMENSIONS = (
    "iOS and Android", "dark and light", "phone compact and wide/folded layout",
    "signed-in and signed-out", "online/reconnecting/offline", "empty/loading/error/loaded",
    "keyboard hidden/visible", "small and large Dynamic Type", "reduce motion on/off",
    "portrait/landscape", "narrow/wide content", "direct/relay transport", "permission/refusal",
)


@dataclass(frozen=True)
class MatrixRow:
    row_id: str
    surface: str
    required: str
    source: str
    android: str
    line: int


def inventory(path: Path) -> tuple[dict[str, MatrixRow], dict[str, tuple[str, str]], list[str]]:
    rows, flows, errors = {}, {}, []
    section = ""
    variant_lines = []
    seen_headers = set()
    header_line = 0
    separators = set()
    for line, text in enumerate(path.read_text().splitlines(), 1):
        if text.startswith("## "):
            section = text[3:].strip()
            continue
        if section == VARIANTS:
            variant_lines.append(text)
        if not text.strip().startswith("|"):
            continue
        cells = [part.strip() for part in text.strip().strip("|").split("|")]
        flow = section == FLOW_SECTION
        size = 3 if flow else 5
        if len(cells) != size or not text.rstrip().endswith("|"):
            errors.append(f"line {line}: expected {size} cells")
            continue
        if all(re.fullmatch(r":?-{3,}:?", cell) for cell in cells):
            if line != header_line + 1 or section not in seen_headers or section in separators:
                errors.append(f"line {line}: unexpected table separator in {section}")
            separators.add(section)
            continue
        if cells[0] == ("iOS flow" if flow else "ID"):
            if section in seen_headers:
                errors.append(f"line {line}: duplicate header in {section}")
            seen_headers.add(section)
            header_line = line
            continue
        if any(value in ("", "-", "—") for value in cells):
            errors.append(f"line {line}: empty cell in {cells[0]}")
        key = cells[0].strip("`")
        if flow:
            if key in flows:
                errors.append(f"line {line}: duplicate flow {key}")
            flows[key] = (cells[1], cells[2].strip("`"))
            continue
        if key in rows:
            errors.append(f"line {line}: duplicate ID {key}")
        if EXPECTED.get(key) != section:
            errors.append(f"line {line}: unknown or misplaced ID {key}")
        row = MatrixRow(key, *cells[1:], line)
        rows[key] = row
        if row.android not in STATUS:
            errors.append(f"line {line}: invalid status for {key}: {row.android!r}")
        refs = re.findall(r"`([^`]+)`", row.source)
        if not refs or row.source.count("`") != len(refs) * 2:
            errors.append(f"line {line}: expected source references for {key}")
        for ref in refs:
            base = (ROOT if ref.startswith(("Packages/iOS/", "cmux-tui/crates/"))
                    else IOS / "CmuxMobileKit/Sources" if ref.startswith("CmuxMobile") else IOS)
            if Path(ref).is_absolute() or ".." in Path(ref).parts or not (base / ref).exists():
                errors.append(f"line {line}: stale source {ref} in {key}")
    errors.extend(f"missing table: {name}" for name in sorted((SECTIONS.keys() | {FLOW_SECTION}) - seen_headers))
    errors.extend(f"missing table separator: {name}" for name in sorted(seen_headers - separators))
    errors.extend(f"missing contract {code}" for code in sorted(EXPECTED.keys() - rows.keys()))
    variants = " ".join(" ".join(variant_lines).split()).replace("/ ", "/")
    errors.extend(f"missing variant: {item}" for item in DIMENSIONS if item not in variants)
    return rows, flows, errors


def ios_flows() -> set[str]:
    # Use the selector's array + folder loader, without selecting against Git history.
    manifest = runpy.run_path(str(IOS / "FlowSuite/select_flows.py"))["load_manifest"]()
    ids = [flow["id"] for flow in manifest["flows"]]
    if not ids or len(set(ids)) != len(ids) or not all(ids):
        raise ValueError("empty or duplicate iOS FlowSuite ID")
    for name, key in manifest.get("flow_files", []):
        if name != f"{key}.json":
            raise ValueError(f"FlowSuite filename {name} does not match {key}")
    return set(ids)


_TEST_FUN_RE = re.compile(r"(?m)^\s*@Test\s+fun\s+(\w+)\s*\(")


def _iter_files_matching(root: Path, *, prefix: str = "", suffix: str = "") -> list[Path]:
    if not root.is_dir():
        return []
    found: list[Path] = []
    stack = [str(root)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif (
                            (not prefix or name.startswith(prefix))
                            and (not suffix or name.endswith(suffix))
                            and entry.is_file(follow_symlinks=True)
                        ):
                            found.append(Path(entry.path))
                    except OSError:
                        continue
        except OSError:
            continue
    return found


def android_tests() -> set[str]:
    methods = set()
    findall = _TEST_FUN_RE.findall
    for suite in ("test", "androidTest"):
        for path in _iter_files_matching(ANDROID / "app/src" / suite, suffix=".kt"):
            raw = path.read_bytes()
            if b"@Test" not in raw:
                continue
            text = raw.decode("utf-8")
            stem = path.stem
            if stem not in text or not re.search(rf"\bclass\s+{re.escape(stem)}\b", text):
                continue
            for name in findall(text):
                methods.add(f"{stem}#{name}")
    return methods


def passed_tests(paths: list[Path]) -> set[str]:
    """One failed or skipped occurrence prevents a pass across variants."""
    passed, failed = set(), set()
    for root in paths:
        for path in _iter_files_matching(root, prefix="TEST-", suffix=".xml"):
            for case in ET.parse(path).iter("testcase"):
                owner = case.get("classname", "")
                if not owner.startswith("dev.cmux.android."):
                    continue
                method = f"{owner.split('.')[-1]}#{case.get('name')}"
                skipped = case.get("status", "run") != "run"
                bad = any(child.tag in ("skipped", "failure", "error") for child in case)
                (failed if skipped or bad else passed).add(method)
    return passed - failed


def check_evidence(
    entries: list[dict],
    green: set[str],
    passed: set[str],
    complete: bool,
    required_keys: set[str] | None = None,
) -> list[str]:
    """Accept explicit, reviewed comparisons only. Prefix matches are navigation aids."""
    errors = []
    covered = defaultdict(set)
    for entry in entries:
        ids = entry["contracts"]
        if not isinstance(ids, list) or not set(ids) <= EXPECTED.keys():
            errors.append(f"{entry['key']}: invalid evidence contract IDs")
            continue
        relevant = green.intersection(ids)
        if not relevant and not complete:
            continue
        methods = entry["test"].split()
        if entry["status"] != "verified" or not ids or not methods or not set(methods) <= passed:
            errors.append(f"{entry['key']}: missing verified comparison, contract or passing test")
            continue
        if not all("image" in entry["media"].get(os, {}) for os in CAPTURES):
            errors.append(f"{entry['key']}: missing paired screenshots")
            continue
        # The report checks media hashes and validates platform-specific time
        # ranges when a longer recording covers multiple interactions.
        videos = sum("video" in entry["media"][os] for os in CAPTURES)
        interaction = entry.get("interaction", False)
        if not isinstance(interaction, bool):
            errors.append(f"{entry['key']}: interaction must be a boolean")
            continue
        if (interaction or entry.get("recording") or INTERACTIONS.intersection(ids) or videos) and videos != 2:
            errors.append(f"{entry['key']}: missing paired recordings")
            continue
        for key in relevant:
            if not entry.get("variant"):
                covered[key].add(entry["mode"])
    for key in sorted(green):
        if not {"dark", "light"} <= covered[key]:
            errors.append(f"{key}: missing reviewed dark and light evidence")
    if complete and required_keys is not None:
        observed = {entry["key"] for entry in entries}
        for key in sorted(required_keys - observed):
            errors.append(f"{key}: missing reviewed evidence")
    return errors


def validate(path: Path, require_green: bool = False, *, roots=None, review=None, results=None):
    rows, flows, errors = inventory(path)
    current = ios_flows()
    tests = android_tests()
    errors.extend(f"unmapped iOS flow {fid}" for fid in sorted(current - flows.keys()))
    errors.extend(f"stale iOS flow {fid}" for fid in sorted(flows.keys() - current))
    green = {key for key, row in rows.items() if row.android == "Green"}
    complete = green == EXPECTED.keys()
    inspect_results = results is not None or bool(green)
    passed = set()
    if inspect_results:
        build = ANDROID / "app/build"
        passed = tests & passed_tests(results or [build / "test-results", build / "outputs/androidTest-results"])
    if green:
        roots = roots or CAPTURES
        review = review or roots["android"] / "review.json"
        if not review.is_file():
            errors.append("Green requires reviewed screenshots and recordings in review.json")
        else:
            # Recompute hashes, reject duplicate captures and include all planned variants.
            try:
                report_tools = runpy.run_path(str(ROOT / "scripts/android-parity-report.py"))
                discover = report_tools["discover"]
                annotations = json.loads(review.read_text())
                required_keys = None
                if complete:
                    # Omitting a size or accessibility pass from the review file must
                    # never make the full inventory look complete.
                    variants = runpy.run_path(str(ANDROID / "scripts/capture-scenes.py"))["VARIANTS"]
                    for variant in variants:
                        if variant != "default":
                            annotations.setdefault("variants", {})[variant] = "*"
                entries, _ = discover(roots, annotations, review.parent)
                if complete:
                    # The report intentionally materializes every expected scene, including
                    # missing rows. Require each planned scene and variant to be verified.
                    routes = report_tools["SCENES"]
                    required_keys = {f"{route}-{mode}" for route in routes for mode in ("dark", "light")}
                    for variant, selected in annotations.get("variants", {}).items():
                        selected_routes = routes if selected == "*" else selected
                        required_keys.update(
                            f"{route}-{mode}-{variant}"
                            for route in selected_routes
                            for mode in ("dark", "light")
                        )
                    required_keys.update(annotations.get("expected", []))
                errors.extend(check_evidence(entries, green, passed, complete, required_keys))
            except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
                errors.append(f"invalid parity evidence: {exc}")
    missing = []
    linked = {}
    for fid, (key, links) in flows.items():
        if key not in rows:
            errors.append(f"{fid}: unknown contract {key}")
        methods = set(links.split())
        if links == "Missing":
            missing.append(fid)
        elif not methods:
            errors.append(f"{fid}: empty Android test reference")
        else:
            linked[fid] = methods
            errors.extend(f"{fid}: stale Android test {method}" for method in sorted(methods - tests))
        if key in green and not methods <= passed:
            errors.append(f"{fid}: no passing Android test for {key}")
    if require_green:
        errors.extend(f"{key} is {rows[key].android}" for key in sorted(rows.keys() - green))
    counts = Counter(row.android for row in rows.values())
    referenced = set().union(*linked.values())
    junit = None
    if inspect_results:
        pending = {fid: sorted(methods - passed) for fid, methods in linked.items() if methods - passed}
        junit = {"passedMethods": len(referenced & passed), "allLinkedTestsPassed": len(linked) - len(pending),
                 "unconfirmedTestsByFlow": pending}
    return {
        "matrix": str(path), "rows": len(rows), "uniqueIds": len(rows),
        "status": {status: counts[status] for status in STATUS},
        "iosFlows": len(current), "mappedFlows": len(current & flows.keys()),
        "linkedFlows": len(linked), "linkedTests": len(referenced), "junit": junit,
        "missingTests": sorted(missing),
        "missingTestsByContract": dict(Counter(flows[fid][0] for fid in missing)),
        "green": complete and not errors,
    }, errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("matrix", nargs="?", type=Path, default=MATRIX)
    parser.add_argument("--require-green", action="store_true")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--review", type=Path, help="Review JSON used to generate the report")
    parser.add_argument("--results", action="append", type=Path, help="JUnit XML directory (repeatable)")
    for name, default in CAPTURES.items():
        parser.add_argument("--" + name, type=Path, default=default)
    args = parser.parse_args()
    try:
        report, errors = validate(args.matrix, args.require_green, review=args.review, results=args.results,
                                  roots={"android": args.android, "ios": args.ios})
    except (OSError, KeyError, ValueError, ET.ParseError) as exc:
        print(f"Invalid inventory: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps({**report, "errors": errors}, indent=2, sort_keys=True))
    else:
        print(f"{report['rows']} contracts · {report['status']}")
        print(f"{report['mappedFlows']}/{report['iosFlows']} iOS flows mapped · "
              f"{report['linkedFlows']} with Android tests · {len(report['missingTests'])} missing")
        if report["junit"] is not None:
            junit = report["junit"]
            print(f"{junit['passedMethods']}/{report['linkedTests']} linked methods passed · "
                  f"{junit['allLinkedTestsPassed']}/{report['linkedFlows']} flows with all linked methods passing")
        print("Parity verified" if report["green"] else "Parity incomplete")
        for error in errors:
            print(error, file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
