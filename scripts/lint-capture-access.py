#!/usr/bin/env python3
"""Keep every camera and microphone request behind the device check.

`AVCaptureDevice.requestAccess(for:)` shows macOS's alert even on a Mac with no such device; on an unattended
build Mac nobody answers it (docs/findings/2026-11-30-fleet-mac-microphone-dialog.md). The Mac app asks through
`requestCaptureAccess(_:)` in CmuxNextCompat/CaptureAccess.swift, which answers false without asking when there
is no device.

Fails when a Swift file under Packages/macOS, App or Prototypes calls `AVCaptureDevice.requestAccess`
other than CaptureAccess.swift, or when CaptureAccess.swift loses its device check.

`--self-test` runs the checks against built-in examples.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
HELPER = "Packages/macOS/CmuxNext/Sources/CmuxNextCompat/CaptureAccess.swift"
ROOTS = ("Packages/macOS", "App", "Prototypes")
CALL = re.compile(r"AVCaptureDevice\s*\.\s*requestAccess\b")
GUARD = "guard deviceExists(mediaType) else { return false }"


def code_lines(source: str):
    for n, line in enumerate(source.splitlines(), 1):
        code = line.split("//", 1)[0]
        if code.strip():
            yield n, code


def problems(files: dict[str, str]) -> list[str]:
    out: list[str] = []
    for path, source in sorted(files.items()):
        if path == HELPER:
            continue
        if "AVCaptureDevice" not in source or "requestAccess" not in source:
            continue
        for n, code in code_lines(source):
            if CALL.search(code):
                out.append(f"{path}:{n}: calls AVCaptureDevice.requestAccess; use requestCaptureAccess(_:) "
                           f"from CmuxNextCompat so a Mac with no device is never asked")
    helper = files.get(HELPER)
    if helper is None:
        out.append(f"{HELPER} is gone: camera and microphone requests need the device check")
    elif GUARD not in helper:
        out.append(f"{HELPER}: lost `{GUARD}`")
    return out


def repo_files() -> dict[str, str]:
    listed = subprocess.run(["git", "ls-files", "-z", "--", *[f"{r}/*.swift" for r in ROOTS]],
                            cwd=REPO_ROOT, capture_output=True, check=True).stdout.decode().split("\0")
    return {p: (REPO_ROOT / p).read_text(errors="replace") for p in listed if p and (REPO_ROOT / p).is_file()}


def self_test() -> int:
    good = {HELPER: f"func x() {{ {GUARD} }} AVCaptureDevice.requestAccess(for:)",
            "Packages/macOS/A.swift": "await requestCaptureAccess(.audio)\n// AVCaptureDevice.requestAccess(for: .audio)"}
    cases = [
        ("clean", good, 0),
        ("direct call", {**good, "Packages/macOS/B.swift": "await AVCaptureDevice.requestAccess(for: .audio)"}, 1),
        ("helper gone", {k: v for k, v in good.items() if k != HELPER}, 1),
        ("guard gone", {**good, HELPER: "AVCaptureDevice.requestAccess(for:)"}, 1),
    ]
    failed = 0
    for name, files, want in cases:
        got = len(problems(files))
        if got != want:
            print(f"self-test {name}: want {want} problem(s), got {got}")
            failed += 1
    print("self-test ok" if not failed else f"self-test: {failed} failed")
    return 1 if failed else 0


def _repo_candidate_files() -> dict[str, str]:
    listed = subprocess.run(["git", "ls-files", "-z", "--", *[f"{r}/*.swift" for r in ROOTS]],
                            cwd=REPO_ROOT, capture_output=True, check=True).stdout.decode().split("\0")
    root_str = str(REPO_ROOT)
    out: dict[str, str] = {}
    for p in listed:
        if not p:
            continue
        full = os.path.join(root_str, p)
        if not os.path.isfile(full):
            continue
        with open(full, "rb") as handle:
            raw_b = handle.read()
        if p == HELPER or (b"AVCaptureDevice" in raw_b and b"requestAccess" in raw_b):
            text = raw_b.decode("utf-8", errors="replace")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            out[p] = text
    return out


def main() -> int:
    if "--self-test" in sys.argv[1:]:
        return self_test()
    found = problems(_repo_candidate_files())
    for p in found:
        print(p)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
