#!/usr/bin/env python3
"""Run the cmux-tui-lib unit tests of the modules a change touches.

The cmux_tui library (package cmux-tui-lib) is built from another crate's folder,
cmux-tui/crates/cmux-tui/src ([lib] path = "../cmux-tui/src/main.rs"), and its #[cfg(test)]
modules only exist in that package. Before this, no check ran before the merge: clippy compiled
them (--all-targets) and the cargo tier is deferred to the feat-cmux-next push run, so two
cloud_start_chat tests went red on feat-cmux-next unseen and cmux#67177's own new test failed only
on a hand-run fleet test (2026-11-29). Leo: "when these things happen, we need to fix them at teh
cause, always".

It runs only when a changed .rs file is one the library builds, and only the tests whose module
path holds that file's module path (src/cli/cloud_start_chat/fresh_tests.rs selects every test
under cli::...::cloud_start_chat::...::fresh). The test binary is the one the frame work contracts
step before it builds (cargo test -p cmux-tui-lib --lib), so it costs the run, not a build.

    python3 -I scripts/ci/cmux_tui_lib_changed_tests.py --repo . --base SHA [--deadline EPOCH]
    python3 -I scripts/ci/cmux_tui_lib_changed_tests.py filters --list-file L CHANGED...
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time
import tomllib
from pathlib import Path, PurePosixPath
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

WORKSPACE = "cmux-tui"
PACKAGE = "cmux-tui-lib"
MANIFEST = f"{WORKSPACE}/crates/{PACKAGE}/Cargo.toml"
SHA = re.compile(r"^[0-9a-f]{40}$")


def library_root(repo: Path) -> PurePosixPath | None:
    """The library's root file, repo-relative (cmux-tui/crates/cmux-tui/src/main.rs), or None in a tree
    from before the cmux-tui-lib split (#60340)."""
    manifest = repo / MANIFEST
    if not manifest.is_file():
        return None
    lib = tomllib.loads(manifest.read_text()).get("lib", {})
    path = PurePosixPath(MANIFEST).parent / lib.get("path", "src/lib.rs")
    parts: list[str] = []
    for part in path.parts:
        if part == "..":
            parts.pop()
        elif part != ".":
            parts.append(part)
    return PurePosixPath(*parts)


def module_of(root: PurePosixPath, changed: str) -> list[str] | None:
    """The module path a changed file is part of ([] for the library root), or None when the library
    does not build it (outside its folder, not .rs, or a src/bin binary)."""
    path = PurePosixPath(changed)
    if path.suffix != ".rs":
        return None
    try:
        relative = path.relative_to(root.parent)
    except ValueError:
        return None
    if relative.parts[0] == "bin" or path == root:
        return [] if path == root else None
    parts = list(relative.with_suffix("").parts)
    if parts[-1] == "mod":
        parts.pop()
    # foo_tests.rs is foo's `#[path] mod tests` (or a tests::foo module): name it by foo.
    if parts and parts[-1].endswith("_tests"):
        parts[-1] = parts[-1][: -len("_tests")]
    return [part for part in parts if part]


def holds(name: list[str], module: list[str]) -> bool:
    """Whether a test's module path holds the module's names in order (cli::cloud_start_chat::tests::
    fresh::x holds cli, cloud_start_chat, fresh): a #[path] module sits under its own names."""
    at = 0
    for part in name:
        if at < len(module) and part == module[at]:
            at += 1
    return at == len(module)


def filters(root: PurePosixPath, changed: list[str], tests: list[str]) -> tuple[list[str] | None, list[str]]:
    """libtest filters for the changed files' tests: None for every test (the root changed), else the
    distinct module prefixes of the selected tests. Also the changed files no test covers."""
    modules: list[tuple[str, list[str]]] = []
    for path in changed:
        module = module_of(root, path)
        if module == []:
            return None, []
        if module is not None:
            modules.append((path, module))
    prefixes: set[str] = set()
    untested: list[str] = []
    split = [(test, test.split("::")) for test in tests]
    for path, module in modules:
        hits = [test for test, parts in split if holds(parts[:-1], module)]
        if not hits and len(module) > 1:
            # A file whose tests live in its parent's tests module (foo/bar.rs tested in foo_tests.rs).
            hits = [test for test, parts in split if holds(parts[:-1], module[:-1])]
        if not hits:
            untested.append(path)
        prefixes.update(test.rsplit("::", 1)[0] + "::" for test in hits)
    return sorted(prefixes), untested


def listed(text: str) -> list[str]:
    return [line[: -len(": test")] for line in text.splitlines() if line.endswith(": test")]


def summary(line: str) -> None:
    print(line)
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a") as out:
            out.write(line + "\n")


def cargo(repo: Path, args: list[str], deadline: float | None, log: Path | None = None) -> tuple[int, str]:
    left = None if deadline is None else max(1.0, deadline - time.time())
    command = ["cargo", "test", "--locked", "-p", PACKAGE, "--lib", *args]
    print("+", " ".join(command), flush=True)
    try:
        ran = run_bounded(command, cwd=repo / WORKSPACE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True, timeout=left)
    except subprocess.TimeoutExpired as expired:
        out = expired.stdout or ""
        out = out.decode(errors="replace") if isinstance(out, bytes) else out
        sys.stdout.write(out)
        return 124, out
    sys.stdout.write(ran.stdout)
    if log:
        log.write_text(ran.stdout)
    return ran.returncode, ran.stdout


def run(repo: Path, base: str, deadline: float | None) -> int:
    title = "cmux-tui-lib tests of the changed modules"
    root = library_root(repo)
    if root is None:
        summary(f"{title}: no {MANIFEST} in this tree; skipped.")
        return 0
    if not SHA.match(base):
        summary(f"{title}: no base commit; skipped (the feat-cmux-next push run's cargo tier runs them).")
        return 0
    changed = subprocess.run(["git", "diff", "--no-renames", "--name-only", base, "HEAD"], cwd=repo,
                             check=True, stdout=subprocess.PIPE, text=True).stdout.split()
    if not any(module_of(root, path) is not None for path in changed):
        summary(f"{title}: no .rs file the library builds changed; skipped.")
        return 0
    rc, out = cargo(repo, ["--", "--list"], deadline)
    if rc != 0:
        reason = "ran out of the job's time budget" if rc == 124 else f"could not build or list (exit {rc})"
        print(f"::error title={title}::the test binary {reason}")
        return 1
    selected, untested = filters(root, changed, listed(out))
    if untested:
        summary(f"{title}: no test names these changed files' modules: {', '.join(untested)}")
    if selected == []:
        summary(f"{title}: no test in the changed modules; nothing to run.")
        return 0
    summary(f"{title}: running {'every test (the library root changed)' if selected is None else ' '.join(selected)}")
    start = time.time()
    rc, out = cargo(repo, ["--", *(selected or [])], deadline)
    summary(f"{title}: {time.time() - start:.0f} s, exit {rc}")
    if rc == 124:
        print(f"::error title={title}::ran out of the job's time budget")
        return 1
    if rc != 0:
        failed = re.findall(r"^test (\S+) \.\.\. FAILED$", out, re.M)
        print(f"::error title={title}::{len(failed)} failed: {' '.join(failed[:10])}")
        return 1
    if not re.search(r"test result: ok\. [1-9][0-9]* passed", out):
        print(f"::error title={title}::the filters selected no test")
        return 1
    return 0


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["filters"]:
        parser = argparse.ArgumentParser(prog="cmux_tui_lib_changed_tests.py filters")
        parser.add_argument("--repo", type=Path, default=Path.cwd())
        parser.add_argument("--list-file", type=Path, required=True)
        parser.add_argument("changed", nargs="*")
        args = parser.parse_args(argv[1:])
        root = library_root(args.repo)
        if root is None:
            return 2
        selected, untested = filters(root, args.changed, listed(args.list_file.read_text()))
        print("ALL" if selected is None else "\n".join(selected))
        for path in untested:
            print(f"untested: {path}", file=sys.stderr)
        return 0
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--base", default="")
    parser.add_argument("--deadline", type=float, default=None, help="epoch seconds the run stops at")
    args = parser.parse_args(argv)
    return run(args.repo, args.base, args.deadline)


if __name__ == "__main__":
    sys.exit(main())
