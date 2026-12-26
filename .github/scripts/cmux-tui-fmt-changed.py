#!/usr/bin/env python3
"""Run `cargo fmt --check` on each cmux-tui package a change touches.

Usage: cmux-tui-fmt-changed.py [--repo ROOT] [--base SHA]

PR CI never runs cmux-tui.yml (dispatch only), so #18706 landed unformatted
Rust and broke base `cargo fmt --check`. This checks the tracked packages
under cmux-tui/ owning a changed .rs file or Cargo.toml between --base and
HEAD; with no usable base, or when a rustfmt config or the toolchain pin
changes, it checks every tracked package. Vendored crates (cmux-tui/vendor/)
keep their upstream formatting and are never checked. rustfmt reads metadata only
(`--no-deps`), so nothing builds and no dependency downloads. Every touched
package is checked even after one fails, and each red one is named.

Each file rustfmt would change gets a workflow annotation on its first changed
line: `::warning file=` when CMUX_NEXT_STYLE_GUARDS=warn (pull requests into
feat-cmux-next, where the job only warns), else `::error file=`. A red package
whose output names no file is annotated on its Cargo.toml.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys


ROOT = "cmux-tui"
VENDOR = f"{ROOT}/vendor/"
EVERYTHING = frozenset({"rustfmt.toml", ".rustfmt.toml", "rust-toolchain.toml"})
# `cargo fmt --check`'s header for each hunk: `Diff in /abs/file.rs:12:` (rustfmt 1.6+) or `... at line 12:`.
DIFF = re.compile(r"^Diff in (?P<path>.+?\.rs)(?::| at line )(?P<line>\d+):?\s*$")


def diff_files(output: str, repo: Path) -> list[tuple[str, int]]:
    """(repository path, first changed line) of each file `cargo fmt --check` OUTPUT shows a diff for, in order."""
    found: dict[str, int] = {}
    for line in output.splitlines():
        match = DIFF.match(line.strip())
        if not match:
            continue
        path = Path(match.group("path"))
        try:
            rel = str(path.resolve().relative_to(repo)) if path.is_absolute() else str(PurePosixPath(ROOT) / path)
        except ValueError:
            rel = str(path)
        found.setdefault(rel, int(match.group("line")))
    return list(found.items())


def annotation(level: str, path: str, line: int | None, message: str) -> str:
    where = f"file={path}" + (f",line={line}" if line else "")
    title = "cmux-tui rustfmt" + (" (warn-only)" if level == "warning" else "")
    return f"::{level} {where},title={title}::{message}"


def git(repo: Path, *args: str) -> str:
    # errors="replace": a diff can carry a file git takes for text that is not UTF-8 (a fuzz corpus or
    # crash input under cmux-tui/), and that must not crash the fmt and clippy gates (#84380).
    return subprocess.run(
        ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True, errors="replace"
    ).stdout


def it_test_files(repo: Path, package: str) -> list[str]:
    """The tests/*.rs files of PACKAGE when they are modules of its one `it` test binary (tests/it/main.rs,
    #56677): a generated list reaches them, which cargo fmt cannot follow, so they are named to rustfmt."""
    tests = os.path.join(str(repo), package, "tests")
    if not os.path.isfile(os.path.join(tests, "it", "main.rs")):
        return []
    try:
        with os.scandir(tests) as it:
            return sorted(entry.path for entry in it if entry.name.endswith(".rs"))
    except OSError:
        return []


def packages(repo: Path) -> set[str]:
    """Tracked package directories (a Cargo.toml with a [package] table) under cmux-tui/."""
    found = set()
    repo_str = str(repo)
    for path in git(repo, "ls-files", "-z", "--", ROOT).split("\0"):
        if not (path.endswith("/Cargo.toml") or path == "Cargo.toml") or path.startswith(VENDOR):
            continue
        try:
            with open(os.path.join(repo_str, path), "rb") as fh:
                raw = fh.read()
        except OSError:
            continue
        if b"[package]" not in raw:
            continue
        if any(line.strip() == b"[package]" for line in raw.splitlines()):
            found.add(path[:-11] if len(path) > 10 else ".")
    return found


def changed(repo: Path, base: str) -> list[str] | None:
    """Paths under cmux-tui/ changed since `base`, or None when there is no usable base."""
    if not base or set(base) == {"0"}:
        return None
    try:
        git(repo, "cat-file", "-e", f"{base}^{{commit}}")
    except subprocess.CalledProcessError:
        print(f"cmux-tui-fmt-changed: base {base} is not in this checkout; checking every package")
        return None
    return [path for path in git(repo, "diff", "--name-only", "-z", base, "HEAD", "--", ROOT).split("\0") if path]


def manifest_dirs(repo: Path, base: str) -> set[str]:
    """Directories with a Cargo.toml at `base` or tracked now: a deleted package's files stop there."""
    listed = git(repo, "ls-tree", "-r", "-z", "--name-only", base, "--", ROOT).split("\0")
    listed += git(repo, "ls-files", "-z", "--", ROOT).split("\0")
    return {path[:-11] if len(path) > 10 else "." for path in listed
            if path.endswith("/Cargo.toml") or path == "Cargo.toml"}


def touched(paths: list[str], known: set[str], boundaries: set[str]) -> set[str]:
    """The current packages owning changed Rust sources or manifests (the nearest Cargo.toml up)."""
    owners = set()
    for path in paths:
        if path.startswith(VENDOR):
            continue
        if not ((path.endswith(".rs") and path != ".rs" and not path.endswith("/.rs"))
                or path.endswith("/Cargo.toml") or path == "Cargo.toml"):
            continue
        idx = path.rfind("/")
        owner = None
        while True:
            parent = path[:idx] if idx != -1 else "."
            if parent in boundaries:
                owner = parent
                break
            if idx == -1:
                break
            idx = parent.rfind("/")
        if owner in known:
            owners.add(owner)
    return owners


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path)
    parser.add_argument("--base", default="")
    args = parser.parse_args(argv)
    repo = (args.repo or Path(git(Path.cwd(), "rev-parse", "--show-toplevel").strip())).resolve()
    known = packages(repo)
    paths = changed(repo, args.base.strip())
    if paths is None or any(PurePosixPath(path).name in EVERYTHING for path in paths):
        selected = known
    else:
        selected = touched(paths, known, manifest_dirs(repo, args.base.strip()))
    if not selected:
        print("cmux-tui-fmt-changed: no cmux-tui package changed")
        return 0
    level = "warning" if os.environ.get("CMUX_NEXT_STYLE_GUARDS") == "warn" else "error"
    red: list[tuple[str, list[tuple[str, int]]]] = []
    for package in sorted(selected):
        manifest = repo / package / "Cargo.toml"
        print(f"cargo fmt --check --manifest-path {package}/Cargo.toml", flush=True)
        # From cmux-tui/ so rustup uses its rust-toolchain.toml pin. Its diff is read for the files it names.
        extra = it_test_files(repo, package)
        result = subprocess.run(["cargo", "fmt", "--check", "--manifest-path", str(manifest),
                                 *(["--", *extra] if extra else [])], cwd=repo / ROOT,
                                stdout=subprocess.PIPE, text=True)
        sys.stdout.write(result.stdout)
        sys.stdout.flush()
        if result.returncode:
            red.append((package, diff_files(result.stdout, repo)))
    for package, files in red:
        fix = f"run `cargo fmt --manifest-path {package}/Cargo.toml` from the repository root and commit the result"
        for path, line in files:
            print(annotation(level, path, line, f"{path} is not rustfmt-clean; {fix}"))
        if not files:
            print(annotation(level, f"{package}/Cargo.toml", None, f"{package} is not rustfmt-clean; {fix}"))
    print(f"cmux-tui-fmt-changed: {len(selected) - len(red)}/{len(selected)} packages rustfmt-clean")
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(main())
