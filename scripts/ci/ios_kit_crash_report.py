#!/usr/bin/env python3
"""Print why the simulator's test runner crashed: the crash reports macOS wrote during a kit run.

`xcodebuild -quiet` and the result bundle say only "Crash: xctest at <top symbol>" on every test the dead runner
never finished (ios-kit step 82f6d855d4fb, 2026-12-13: 322 tests of CmuxMobileAgentChatTests failed that way and the
log named neither the test that crashed nor the reason). The crash report has both: the message the process died
with and the crashed thread's frames, which name the test's function.

usage: ios_kit_crash_report.py SECONDS_SINCE_THE_RUN_STARTED [RESULT_BUNDLE [REPORTS_DIR]]
Reads the reports in REPORTS_DIR (default ~/Library/Logs/DiagnosticReports) and, with a result bundle, the bundle's
own diagnostics: the runner's output around its fatal error (the tests that had started and the message with its
file and line) and the crash reports xcodebuild collected (step 6a74509e15a1, 2026-12-13: 366 tests "crashed with
signal trap" and no report was in the reports folder when the run ended).
Prints nothing when the runner did not crash. Never fails the step.
"""
import json
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

FATAL = re.compile(r"Fatal error|Precondition failed|Assertion failed|Terminating app|uncaught exception|Thread \d+ Crashed|"
                   r"Simultaneous accesses|Swift runtime failure|Crashing on exception|freed pointer|malloc: \*\*\*")
BEFORE = 30
AFTER = 12


def output_lines(text: str) -> list[str]:
    """The runner's output around each of its first two fatal lines."""
    rows = text.splitlines()
    out: list[str] = []
    hits = [i for i, row in enumerate(rows) if FATAL.search(row)][:2]
    for hit in hits:
        out += [f"  | {row[:400]}" for row in rows[max(0, hit - BEFORE):hit + AFTER]]
        out.append("  | ...")
    return out


def bundle_lines(bundle: Path) -> list[str]:
    """What the result bundle's diagnostics say: fatal lines of the runner's output, and its crash reports."""
    out: list[str] = []
    with tempfile.TemporaryDirectory() as folder:
        done = subprocess.run(["xcrun", "xcresulttool", "export", "diagnostics", "--path", str(bundle), "--output-path", folder],
                              capture_output=True, text=True, timeout=180, check=False)
        if done.returncode != 0:
            return [f"could not export the result bundle's diagnostics: {done.stderr.strip()[:300]}"]
        files = [path for path in sorted(Path(folder).rglob("*")) if path.is_file()]
        # What the bundle kept, by name: a run whose report said nothing below still shows where to look
        # (step 3601abf3f6fa: 357 tests crashed and no file matched).
        out.append(f"result bundle diagnostics: {len(files)} files")
        out += [f"  {path.relative_to(folder)} ({path.stat().st_size} bytes)" for path in files[:40]]
        for path in files:
            if path.suffix in (".ips", ".crash") or "crash" in path.name.lower():
                out.append(f"crash report {path.name} (result bundle):")
                try:
                    out += lines(read(path))
                except (OSError, ValueError, KeyError, TypeError) as error:
                    out.append(f"  could not read it: {error}")
            elif path.suffix in (".txt", ".log") and path.stat().st_size < 200 << 20:
                text = path.read_text(errors="replace")
                found = output_lines(text)
                if not found and "AgentChat" in text and "StandardOutput" in path.name:
                    # No fatal line: the runner's last words, whatever they were.
                    found = [f"  | {row[:400]}" for row in text.splitlines()[-40:]]
                if found:
                    out.append(f"runner output {path.name}:")
                    out += found
    return out

FRAMES = 40


def read(path: Path) -> dict:
    """An .ips file is a one-line JSON header, then the JSON report."""
    head, _, body = path.read_text(errors="replace").partition("\n")
    report = json.loads(body)
    report["_header"] = json.loads(head)
    return report


def lines(report: dict) -> list[str]:
    out = []
    exception = report.get("exception", {})
    out.append(f"exception: {exception.get('type', '?')} {exception.get('signal', '')} {exception.get('subtype', '')}".rstrip())
    for texts in report.get("asi", {}).values():
        out += [f"message: {text.strip()}" for text in texts]
    images = report.get("usedImages", [])
    for thread in report.get("threads", []):
        if not thread.get("triggered"):
            continue
        out.append(f"crashed thread: {thread.get('queue') or thread.get('name') or thread.get('id')}")
        for index, frame in enumerate(thread.get("frames", [])[:FRAMES]):
            image = images[frame["imageIndex"]].get("name", "?") if frame.get("imageIndex", -1) < len(images) else "?"
            where = f" ({frame['sourceFile']}:{frame.get('sourceLine', '?')})" if frame.get("sourceFile") else ""
            out.append(f"  {index:2} {image}: {frame.get('symbol', hex(frame.get('imageOffset', 0)))}{where}")
    return out


def main(argv: list[str]) -> int:
    since = time.time() - float(argv[1])
    bundle = Path(argv[2]) if len(argv) > 2 and argv[2] else None
    folder = Path(argv[3]) if len(argv) > 3 else Path.home() / "Library/Logs/DiagnosticReports"
    if bundle is not None and bundle.exists():
        try:
            print("\n".join(bundle_lines(bundle)[:400]))
        except (OSError, subprocess.SubprocessError) as error:
            print(f"could not read the result bundle's diagnostics: {error}")
    new = [p for p in folder.glob("*.ips") if p.stat().st_mtime >= since]
    if new:
        print(f"crash reports written during the run in {folder}: {', '.join(sorted(p.name for p in new)[:20])}")
    found = sorted((p for p in new if p.name.startswith("xctest")), key=lambda p: p.stat().st_mtime)
    print(f"crash report: {len(found)} xctest reports since the run started in {folder}")
    for path in found[:3]:
        print(f"crash report {path.name}:")
        try:
            print("\n".join(lines(read(path))))
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(f"  could not read it: {error}")
    if len(found) > 3:
        print(f"... and {len(found) - 3} more xctest crash reports in {folder}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
