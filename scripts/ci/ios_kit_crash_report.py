#!/usr/bin/env python3
"""Print why the simulator's test runner crashed: the crash reports macOS wrote during a kit run.

`xcodebuild -quiet` and the result bundle say only "Crash: xctest at <top symbol>" on every test the dead runner
never finished (ios-kit step 82f6d855d4fb, 2026-12-13: 322 tests of CmuxMobileAgentChatTests failed that way and the
log named neither the test that crashed nor the reason). The crash report has both: the message the process died
with and the crashed thread's frames, which name the test's function.

usage: ios_kit_crash_report.py SECONDS_SINCE_THE_RUN_STARTED [REPORTS_DIR]
Prints nothing when no xctest report is that new. Never fails the step.
"""
import json
import sys
import time
from pathlib import Path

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
    folder = Path(argv[2]) if len(argv) > 2 else Path.home() / "Library/Logs/DiagnosticReports"
    found = sorted((p for p in folder.glob("xctest*.ips") if p.stat().st_mtime >= since), key=lambda p: p.stat().st_mtime)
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
