#!/usr/bin/env python3
"""Refuse a `/usr/bin/security` call in the Rust daemon or CLI with no locked-keychain check before it.

On a Mac whose login keychain is locked (an unattended build Mac after a reboot, a fresh test HOME), every
`/usr/bin/security` read, write or delete raises macOS's SecurityAgent unlock prompt. Nobody answers it; when the
caller is killed, the orphaned `security` child keeps the prompt up, one per run (cmuxterm-hq
docs/handbook/prompt-on-an-unattended-screen.md). The fix is to fail fast: `acpmux::vault::store::keychain_locked()`
asks the Security framework with user interaction off and never prompts.

Each line that names "/usr/bin/security" in non-test sources under cmux-tui/crates must have `keychain_locked` within
the WINDOW lines above it, or a `keychain-guard: <reason>` comment on it or the line above (a caller guarded
elsewhere, or one that only checks the binary exists). `--self-test` runs the detector against its own examples.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
NEEDLE = '"/usr/bin/security"'
WINDOW = 60


def violations(text: str) -> list[int]:
    lines = text.splitlines()
    bad = []
    for i, line in enumerate(lines):
        if NEEDLE not in line or line.lstrip().startswith("//"):
            continue
        if ".exists()" in line:
            continue
        near = lines[max(0, i - 1) : i + 1]
        if any("keychain-guard:" in n for n in near):
            continue
        if any("keychain_locked" in n for n in lines[max(0, i - WINDOW) : i + 1]):
            continue
        bad.append(i + 1)
    return bad


def is_test(path: str) -> bool:
    return "/tests/" in path or path.endswith("_tests.rs") or path.endswith("/tests.rs")


def scanned() -> list[str]:
    out = subprocess.run(
        ["git", "grep", "-l", NEEDLE, "--", "cmux-tui/crates/*.rs"],
        cwd=REPO_ROOT, capture_output=True, text=True,
    ).stdout.split()
    return [p for p in out if not is_test(p)]


def self_test() -> int:
    unguarded = 'fn f() {\n    let c = Command::new("/usr/bin/security");\n}\n'
    guarded = 'fn f() {\n    if keychain_locked() { return; }\n    let c = Command::new("/usr/bin/security");\n}\n'
    tagged = 'fn f() {\n    // keychain-guard: run_status checks it\n    vec!["/usr/bin/security".into()]\n}\n'
    exists = 'let k = Path::new("/usr/bin/security").exists();\n'
    far = "if keychain_locked() {}\n" + "\n" * (WINDOW + 2) + 'Command::new("/usr/bin/security");\n'
    cases = [(unguarded, [2]), (guarded, []), (tagged, []), (exists, []), (far, [WINDOW + 4])]
    for text, want in cases:
        got = violations(text)
        if got != want:
            print(f"self-test failed: want {want}, got {got} for:\n{text}", file=sys.stderr)
            return 1
    assert all(is_test(p) for p in ["a/tests/x.rs", "a/src/byo_endpoint_tests.rs"])
    print("lint-security-keychain-locked self-test: ok")
    return 0


def main() -> int:
    if "--self-test" in sys.argv[1:]:
        return self_test()
    failed = 0
    for path in scanned():
        for n in violations((REPO_ROOT / path).read_text()):
            print(f"::error file={path},line={n}::/usr/bin/security with no keychain_locked() check before it "
                  "raises the unlock prompt on a locked keychain (scripts/lint-security-keychain-locked.py)")
            failed += 1
    if failed:
        return 1
    print("lint-security-keychain-locked: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
