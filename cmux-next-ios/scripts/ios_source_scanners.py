#!/usr/bin/env python3
"""Fast Linux runner for the iPhone app's pure Swift source scanners.

Reads the banned string/code rules directly from the Swift test files in
cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileModelTests (single source of truth)
so Linux CI does not spend 4+ minutes setting up Swift or 1.5 minutes compiling
SwiftPM + Swift Testing in Debug mode to scan ~200 Swift source files.

For any scanner listed in SCANNERS that this runner does not implement natively,
pass --swift-needed to print those filenames (one per line) so the workflow can
run them with SwiftPM via scripts/ci/ensure-swift.sh.
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path


KNOWN_SCANNERS = {
    "NoRawTimeoutCopyTests.swift",
    "RemovedChiefStatesTests.swift",
}


def decode_swift_string(raw: str) -> str:
    """Decode a Swift double-quoted string literal body (handles \\u{...} and basic escapes)."""
    out: list[str] = []
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if ch == "\\" and i + 1 < n:
            nxt = raw[i + 1]
            if nxt == "u" and i + 2 < n and raw[i + 2] == "{":
                end = raw.find("}", i + 3)
                if end != -1:
                    out.append(chr(int(raw[i + 3 : end], 16)))
                    i = end + 1
                    continue
            escapes = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "'": "'", "0": "\0"}
            if nxt in escapes:
                out.append(escapes[nxt])
                i += 2
                continue
        out.append(ch)
        i += 1
    return "".join(out)


def extract_swift_string_array(text: str, name: str) -> list[str]:
    """Extract `static let <name> = [ "...", ... ]` from a Swift source file."""
    m = re.search(rf"\bstatic\s+let\s+{re.escape(name)}\s*=\s*\[(.*?)\]", text, re.S)
    if not m:
        raise ValueError(f"could not find `static let {name} = [...]`")
    body = m.group(1)
    cleaned_lines = [line for line in body.splitlines() if not line.lstrip().startswith("//")]
    cleaned = "\n".join(cleaned_lines)
    items = [decode_swift_string(raw) for raw in re.findall(r'"((?:\\.|[^"\\])*)"', cleaned)]
    if not items:
        raise ValueError(f"`static let {name}` extracted an empty list")
    return items


def literals_in_line(line: str) -> list[str]:
    """Exact port of NoRawTimeoutCopyTests.literals(in:)."""
    trimmed = line.strip()
    if trimmed.startswith("//") or trimmed.startswith("*") or trimmed.startswith("/*"):
        return []
    out: list[str] = []
    current: list[str] | None = None
    escaped = False
    previous = " "
    for ch in line:
        if current is not None:
            if escaped:
                escaped = False
                current.append(ch)
                continue
            if ch == "\\":
                escaped = True
                current.append(ch)
                continue
            if ch == '"':
                out.append("".join(current))
                current = None
                continue
            current.append(ch)
        else:
            if ch == "/" and previous == "/":
                break
            if ch == '"':
                current = []
            previous = ch
    if current is not None:
        out.append("".join(current))
    return out


def code_of_line(line: str) -> str:
    """Exact port of RemovedChiefStatesTests.code(of:)."""
    trimmed = line.strip()
    if trimmed.startswith("//") or trimmed.startswith("*") or trimmed.startswith("/*"):
        return ""
    idx = line.find(" //")
    return line if idx == -1 else line[:idx]


def swift_files(root: Path) -> list[Path]:
    out: list[Path] = []
    stack = [str(root)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for ent in it:
                    try:
                        if ent.is_dir(follow_symlinks=False):
                            stack.append(ent.path)
                        elif ent.name.endswith(".swift") and ent.is_file(follow_symlinks=True):
                            out.append(Path(ent.path))
                    except OSError:
                        continue
        except OSError:
            continue
    out.sort()
    return out


def run_no_raw_timeout_copy(ios_root: Path, scanner_file: Path) -> list[str]:
    text = scanner_file.read_text(encoding="utf-8")
    banned = extract_swift_string_array(text, "banned")
    banned_lower = [b.lower() for b in banned]

    # Self-tests mirroring NoRawTimeoutCopyTests.theScannerReadsLiteralsNotComments.
    assert literals_in_line('    let a = "The Mac didn\'t answer." // said') == ["The Mac didn't answer."]
    assert literals_in_line("    /// the Mac didn't answer") == []
    assert literals_in_line('    x = f() // "didn\'t answer"') == []
    assert literals_in_line('    "a \\"b\\" c"') == ['a \\"b\\" c']

    sources = ios_root / "CmuxMobileKit" / "Sources"
    files = swift_files(sources)
    if len(files) <= 100:
        return [f"{scanner_file.name}:1: expected >100 Swift files under {sources}, found {len(files)}"]

    hits: list[str] = []
    for path in files:
        content = path.read_text(encoding="utf-8")
        if '"' not in content:
            continue
        content_lower = content.lower()
        if not any(b in content_lower for b in banned_lower):
            continue
        rel = path.relative_to(sources).as_posix()
        for lineno, line in enumerate(content.split("\n"), start=1):
            if '"' not in line:
                continue
            line_lower = line.lower()
            if not any(b in line_lower for b in banned_lower):
                continue
            for literal in literals_in_line(line):
                lower = literal.lower()
                if any(b in lower for b in banned_lower):
                    hits.append(f"{rel}:{lineno}: {literal}")
    return hits


def run_removed_chief_states(ios_root: Path, scanner_file: Path) -> list[str]:
    text = scanner_file.read_text(encoding="utf-8")
    banned_literals = extract_swift_string_array(text, "bannedLiterals")
    banned_code = extract_swift_string_array(text, "bannedCode")
    banned_filenames = set(re.findall(r'name\s*==\s*"([^"]+\.swift)"', text))
    if not banned_filenames:
        raise ValueError("could not extract banned filenames from RemovedChiefStatesTests.swift")

    # Self-tests mirroring RemovedChiefStatesTests.theMacChiefsOfflineLineIsNotTheCard and theScannerDropsComments.
    offline_line = 'String(localized: "mobile.chief.offline", defaultValue: "Chief is offline.", bundle: .module)'
    assert not [lit for lit in literals_in_line(offline_line) if any(b in lit for b in banned_literals)]
    assert any(any(b in lit for b in banned_literals) for lit in literals_in_line('Text("Chief Is Off")'))
    assert code_of_line("    let a = offCard // was offCard") == "    let a = offCard"
    assert code_of_line("    /// the old ChiefOffCardView") == ""
    assert code_of_line("    x() // ChiefOffCardView") == "    x()"

    kit_sources = ios_root / "CmuxMobileKit" / "Sources"
    app_sources = ios_root / "App"
    hits: list[str] = []
    count = 0
    for root in (kit_sources, app_sources):
        files = swift_files(root)
        count += len(files)
        for path in files:
            name = path.name
            if name in banned_filenames:
                hits.append(f"{name}:1: the file is back")
            content = path.read_text(encoding="utf-8")
            has_lit = '"' in content and any(b in content for b in banned_literals)
            has_code = any(b in content for b in banned_code)
            if not has_lit and not has_code:
                continue
            for lineno, line in enumerate(content.split("\n"), start=1):
                if has_lit and '"' in line and any(b in line for b in banned_literals):
                    where = f"{name}:{lineno}"
                    for literal in literals_in_line(line):
                        for banned in banned_literals:
                            if banned in literal:
                                hits.append(f'{where}: "{banned}"')
                                break
                if has_code and any(b in line for b in banned_code):
                    code = code_of_line(line)
                    if code:
                        where = f"{name}:{lineno}"
                        for banned in banned_code:
                            if banned in code:
                                hits.append(f"{where}: {banned}")
                                break
    if count <= 100:
        hits.append(f"{scanner_file.name}:1: expected >100 Swift files under {kit_sources} and {app_sources}, found {count}")

    # Mirrors RemovedChiefStatesTests.messageChiefHasNoSheetOfItsOwn.
    root_view = kit_sources / "CmuxMobileShell" / "RootView.swift"
    root_text = root_view.read_text(encoding="utf-8")
    if "messagingChief" in root_text:
        hits.append("RootView.swift:1: messagingChief is back")
    if 'navigationTitle("Message Chief")' in root_text:
        hits.append('RootView.swift:1: navigationTitle("Message Chief") is back')

    shell_model = kit_sources / "CmuxMobileShell" / "ShellModel.swift"
    shell_text = shell_model.read_text(encoding="utf-8")
    if "func messageChief(about subject: ChiefMessageAbout)" not in shell_text:
        hits.append("ShellModel.swift:1: missing func messageChief(about subject: ChiefMessageAbout)")
    if "func messageChief(text: String)" not in shell_text:
        hits.append("ShellModel.swift:1: missing func messageChief(text: String)")

    return hits



def find_preinstalled_swift(version: str = "6.2.4") -> str | None:
    """Locate preinstalled Swift <version> on PATH, /opt/swift-6.2, or runner tool cache."""
    import shutil
    import subprocess

    def matches(bin_dir: Path) -> bool:
        exe = bin_dir / "swift"
        if not (exe.is_file() and os.access(exe, os.X_OK)):
            return False
        try:
            out = subprocess.run([str(exe), "--version"], capture_output=True, text=True, timeout=10)
        except OSError:
            return False
        return out.returncode == 0 and f"Swift version {version} " in out.stdout

    candidates: list[Path] = []
    on_path = shutil.which("swift")
    if on_path:
        candidates.append(Path(on_path).resolve().parent)
    candidates.append(Path("/opt/swift-6.2/usr/bin"))
    tool_cache = Path(os.environ.get("RUNNER_TOOL_CACHE") or (Path.home() / ".cache"))
    candidates.append(tool_cache / f"swift-{version}" / "usr" / "bin")
    candidates.append(Path(f"/opt/hostedtoolcache/swift-{version}/usr/bin"))

    seen: set[Path] = set()
    for d in candidates:
        if d in seen:
            continue
        seen.add(d)
        if matches(d):
            return str(d)
    return None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ios-root", default="cmux-next-ios", help="Path to cmux-next-ios directory")
    parser.add_argument("--scanners", nargs="*", help="Scanner filenames (defaults to $SCANNERS)")
    parser.add_argument(
        "--swift-needed",
        action="store_true",
        help="Print scanners present on disk that need SwiftPM fallback, one per line, and exit 0",
    )
    parser.add_argument(
        "--find-swift",
        action="store_true",
        help="Print the bin dir of preinstalled Swift 6.2.4 (PATH, /opt/swift-6.2, or tool cache) and exit 0, else 1",
    )
    args = parser.parse_args(argv)

    if args.find_swift:
        found = find_preinstalled_swift()
        if found:
            print(found)
            return 0
        print("::error title=Swift setup::preinstalled Swift 6.2.4 not found on PATH, /opt/swift-6.2, or tool cache", file=sys.stderr)
        return 1

    scanners = args.scanners
    if not scanners:
        env_scanners = os.environ.get("SCANNERS", "NoRawTimeoutCopyTests.swift RemovedChiefStatesTests.swift")
        scanners = env_scanners.split()

    ios_root = Path(args.ios_root)
    scanner_dir = ios_root / "CmuxMobileKit" / "Tests" / "CmuxMobileModelTests"

    present: list[str] = []
    for name in scanners:
        if (scanner_dir / name).is_file():
            present.append(name)
        elif not args.swift_needed:
            print(f"::warning title=iPhone source scanners::{scanner_dir / name} is not in this tree; skipped")

    if args.swift_needed:
        for name in present:
            if name not in KNOWN_SCANNERS:
                print(name)
        return 0

    if not present:
        print(f"::error title=iPhone source scanners::none of the scanners ({' '.join(scanners)}) is in {scanner_dir}")
        return 1

    runners = {
        "NoRawTimeoutCopyTests.swift": run_no_raw_timeout_copy,
        "RemovedChiefStatesTests.swift": run_removed_chief_states,
    }

    all_hits: list[str] = []
    for name in present:
        fn = runners.get(name)
        if fn is None:
            continue
        hits = fn(ios_root, scanner_dir / name)
        if hits:
            all_hits.extend(hits)
            print(f"FAIL {name}: {len(hits)} hit(s)")
        else:
            print(f"PASS {name}")

    if all_hits:
        for hit in sorted(set(all_hits)):
            print(f"::error title=iPhone source scanner::{hit.replace('%', '%25')}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
