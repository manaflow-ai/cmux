#!/usr/bin/env python3
"""A keep-git mirror checkout honors non-cone sparse patterns (`/*`, `!/dir/`), as its actions/checkout fallback does.

./.github/actions/mirror-checkout with `sparse` and `keep-git: true` ran `git sparse-checkout set --cone` on every
pattern list. nightly-next train passes `/*` and `!/cmux-next-ios/verify/` (non-cone, its fallback sets
`sparse-checkout-cone-mode: false`); cone mode read `/*` as a directory named `*` and checked out only the top-level
files, so runs 47942703072 and 48034302120 failed: scripts/ci/nightly_next_train_drive.py: No such file or directory.
This test runs the action's own sparse step on a scratch repository and checks the files land.
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ACTION = ROOT / ".github/actions/mirror-checkout/action.yml"


def sparse_block() -> str:
    """The action's `if [ -n "$MC_SPARSE" ]; then ... fi` block inside its keep-git branch, as shell text."""
    text = ACTION.read_text()
    start = text.index('          if [ -n "$MC_SPARSE" ]; then\n', text.index("git init -q"))
    lines, depth = [], 0
    for line in text[start:].splitlines():
        s = line.strip()
        if re.match(r"if ", s):
            depth += 1
        lines.append(line)
        if s == "fi":
            depth -= 1
            if depth == 0:
                break
    return "\n".join(l[10:] for l in lines)


def run_sparse(patterns: str, d: Path) -> set[str]:
    src, dest = d / "src", d / "dest"
    for rel in ("top.txt", "scripts/ci/drive.py", "cmux-next-ios/verify/big.bin", "cmux-next-ios/keep.txt"):
        (src / rel).parent.mkdir(parents=True, exist_ok=True)
        (src / rel).write_text(rel)
    git = ["git", "-c", "user.name=t", "-c", "user.email=t@t"]
    subprocess.run(git + ["init", "-q", str(src)], check=True)
    subprocess.run(git + ["-C", str(src), "add", "-A"], check=True)
    subprocess.run(git + ["-C", str(src), "commit", "-qm", "x"], check=True)
    sha = subprocess.run(["git", "-C", str(src), "rev-parse", "HEAD"], capture_output=True, text=True,
                         check=True).stdout.strip()
    script = ("set -uo pipefail\nfail() { echo \"FAIL $1\"; exit 1; }\n"
              f"git init -q \"$dest\"\necho \"$src/.git/objects\" > \"$dest/.git/objects/info/alternates\"\n"
              + sparse_block() + "\ngit -C \"$dest\" -c advice.detachedHead=false checkout -q --detach \"$sha\"\n")
    r = subprocess.run(["bash", "-c", script], env={"PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
                       "MC_SPARSE": patterns, "dest": str(dest), "src": str(src), "sha": sha},
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return {str(p.relative_to(dest)) for p in dest.rglob("*") if p.is_file() and ".git" not in p.parts}


def test_noncone_patterns_keep_scripts_and_drop_the_negated_dir():
    with tempfile.TemporaryDirectory() as d:
        got = run_sparse("/*\n!/cmux-next-ios/verify/\n", Path(d))
    assert "scripts/ci/drive.py" in got, got
    assert "cmux-next-ios/keep.txt" in got, got
    assert "cmux-next-ios/verify/big.bin" not in got, got


def test_plain_directories_stay_cone_mode():
    with tempfile.TemporaryDirectory() as d:
        got = run_sparse("scripts/ci\n", Path(d))
    assert got == {"top.txt", "scripts/ci/drive.py"}, got


if __name__ == "__main__":
    import unittest

    suite = unittest.TestSuite(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                               if n.startswith("test_") and callable(f))
    sys.exit(0 if unittest.TextTestRunner().run(suite).wasSuccessful() else 1)
