#!/usr/bin/env python3
"""Reject a Swift test that opens a URL, file or app for real through NSWorkspace.

On 2026-11-30 a CoreServicesUIAgent alert ("There is no application set to open the URL
vscode://auth?code=1") sat on the unattended screens of cmux17 and cmuxs-mac-mini-6: a CmuxNext test
reached Launch Services on a CI Mac. On a Mac nobody watches, an open with no app for it leaves an
alert up until someone presses OK, and one with an app starts that app (Safari, Mail, VS Code).

Two guards, one class:
  * at run time, CmuxNextCompat's `NSWorkspace.openInBackground` / `openInForeground` refuse in a test
    process (`NSWorkspace.refusesOpensInTestProcess`), so code under test that opens through them
    opens nothing;
  * here, statically: no file under a Swift package's `Tests/` calls NSWorkspace's open, reveal or
    launch calls itself. A test injects an opener (as `BrowserExternalApps(opener:)`) and asserts on
    the URL it recorded.

A line may opt out with `// test-open-allow: <reason>` (a test that proves the refusal, say).

    python3 scripts/lint-test-workspace-opens.py [ROOT]
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

OPEN_CALL = re.compile(
    r"NSWorkspace\s*\.\s*shared\s*\.\s*(?:open|openInBackground|openInForeground|openApplication|"
    r"openFile|launchApplication|activateFileViewerSelecting|selectFile|revealInBackground)\s*\("
    r"|\bworkspace\s*\.\s*open\s*\(\s*\[?\s*URL"
)
ALLOW = re.compile(r"//\s*test-open-allow:\s*\S")
LINE_COMMENT = re.compile(r"^\s*//")


def test_files(root: Path) -> list[Path]:
    listed = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", "*.swift"],
                            capture_output=True, text=True, check=True).stdout.split("\0")
    return [root / name for name in listed if name and "/Tests/" in f"/{name}"]


def hits_in(text: str) -> list[tuple[int, str]]:
    hits = []
    for number, line in enumerate(text.splitlines(), 1):
        if LINE_COMMENT.match(line) or ALLOW.search(line):
            continue
        code = line.split("//", 1)[0] if "://" not in line else line
        if OPEN_CALL.search(code):
            hits.append((number, line.strip()))
    return hits


def main(argv: list[str]) -> int:
    root = Path(argv[1]) if len(argv) > 1 else Path(__file__).resolve().parent.parent
    failures = []
    for path in test_files(root):
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        failures += [f"{path.relative_to(root)}:{n}: {line}" for n, line in hits_in(text)]
    if failures:
        print("A test opens a URL, file or app for real through NSWorkspace: on an unattended CI Mac that\n"
              "leaves a CoreServicesUIAgent alert or starts an app. Inject an opener and assert on the URL\n"
              "(BrowserExternalApps(opener:)), or mark a deliberate line `// test-open-allow: <reason>`.")
        print("\n".join(failures))
        return 1
    print("lint-test-workspace-opens: no test target opens through NSWorkspace")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
