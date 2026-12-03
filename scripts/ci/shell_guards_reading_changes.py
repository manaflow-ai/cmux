#!/usr/bin/env python3
"""Run the shell guards that read a file this change edits: shell_guards_reading_changes.py [--paths-file F] [--list]

ci-guards.yml runs 79 shell guards (tests/test_*.sh) a feat-cmux-next pull request never ran: they live in its
workflow-guard-tests and workflow-guard-cli-scripts jobs, which reach such a pull request only through
cmux-next-guards.yml's ci-guard-group, a pull_request_skip job (scripts/ci/affected-jobs.json). A change to a file
one of them checks (a workflow, a setup script it greps) merged green and the guard went red on the next push.
python_tests_reading_changes.py closes this for the linux-guard Python tests; this is its shell twin.

A guard reads: itself, every tracked file it spells as a repo-relative path (and one under tests/, scripts/, ci/ or
.github/ that is not tracked yet, so the change that adds it routes here) (`scripts/ci/install-zig.sh`,
`"$ROOT/.github/workflows/nightly.yml"`), and, through every tests/ or scripts/ shell file it spells, what that file
spells in turn. A guard whose path in a spelled file is built from a variable is not followed; its own file and
whatever else it spells still route it.

The change comes from $CI_PATHS_FILE (ci/run sets it), --paths-file, or the merge commit's diff against its first
parent. Nothing selected is a pass. --write regenerates INPUTS (the step's `inputs_from`);
tests/test_shell_guards_reading_changes.py fails when it drifts from the guards.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ".github/workflows/ci-guards.yml"
INPUTS = "ci/shell-guard-reads.txt"
GUARD = re.compile(r"tests/test_[A-Za-z0-9_]+\.sh")
# A repo-relative path: two or more segments. A leading $ROOT/, ${REPO_ROOT}/, "$DIR"/ or ./ is cut by the caller.
PATH = re.compile(r"(?<![\w./-])(?:\.?/)?((?:[A-Za-z0-9_.-]+/)+[A-Za-z0-9_.-]+)")
VAR_PREFIX = re.compile(r"\$\{?[A-Za-z_][A-Za-z0-9_]*\}?\"?/")
FOLLOWED = (".sh", ".bash")
# One guard may not eat the step: a hang fails that guard, and the rest still run.
GUARD_TIMEOUT = int(os.environ.get("SHELL_GUARD_TIMEOUT", "240"))


def tracked(root: Path) -> set[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True).stdout
    return {p for p in out.decode("utf-8", "replace").split("\0") if p}


def regular_path(root: Path, path: str) -> bool:
    """Inputs in a PR tree must resolve to their own path, including parent directories."""
    candidate = root.resolve() / path
    try:
        return candidate.resolve() == candidate and not candidate.is_symlink()
    except (OSError, RuntimeError):
        return False


def guards(root: Path = ROOT) -> list[str]:
    """The shell guards ci-guards.yml runs."""
    if not regular_path(root, WORKFLOW):
        raise ValueError(f"{WORKFLOW} must be a regular file in the repository")
    text = (root / WORKFLOW).read_text(encoding="utf-8")
    return sorted({g for g in GUARD.findall(text) if regular_path(root, g) and (root / g).is_file()})


# A spelled path no file has yet still counts under these trees, when it names a file (an extension): the pull
# request that adds it then routes the step, and its drift test, on its own run. Before, only tracked paths
# counted, so a change that made a spelled path real changed the map with no step to say so (cmux#70115 and
# #70777 landed a minute apart on 2026-12-01; the map missed scripts/ci/check_runs_on_pools.py and every
# pull request's Linux checks went red).
PENDING_TREES = ("tests/", "scripts/", "ci/", ".github/")
PENDING_NAME = re.compile(r"/[A-Za-z0-9_-][A-Za-z0-9_.-]*\.[A-Za-z0-9]+$")


def spelled(text: str, files: set[str]) -> set[str]:
    """The files a shell source spells as repo-relative paths: tracked ones, and ones not tracked yet under
    PENDING_TREES that name a file."""
    text = VAR_PREFIX.sub(" ", text)
    return {m.group(1) for m in PATH.finditer(text)
            if m.group(1) in files or (m.group(1).startswith(PENDING_TREES) and PENDING_NAME.search(m.group(1))
                                       and "*" not in m.group(1))}


def reads(root: Path = ROOT, files: set[str] | None = None) -> dict[str, set[str]]:
    """Per guard: itself and every tracked file it spells, following the shell files it spells."""
    files = tracked(root) if files is None else files
    cache: dict[str, set[str]] = {}

    def of(path: str) -> set[str]:
        if path not in cache:
            source = root / path
            cache[path] = (spelled(source.read_text(encoding="utf-8", errors="replace"), files)
                           if regular_path(root, path) and source.is_file() else set())
        return cache[path]

    out: dict[str, set[str]] = {}
    for guard in guards(root):
        seen, todo = {guard}, [guard]
        while todo:
            for found in of(todo.pop()):
                if found not in seen:
                    seen.add(found)
                    if found.endswith(FOLLOWED) and found.startswith(("tests/", "scripts/")):
                        todo.append(found)
        out[guard] = seen
    return out


def render(root: Path = ROOT) -> str:
    paths = sorted(set().union(*reads(root).values()))
    return ("# Generated by scripts/ci/shell_guards_reading_changes.py --write: every file a shell guard of\n"
            "# .github/workflows/ci-guards.yml reads. ci/steps.toml's shell-guards-reading-changes routes on it\n"
            "# (`inputs_from`); tests/test_shell_guards_reading_changes.py fails when it drifts from the guards.\n"
            + "".join(f"{p}\n" for p in paths))


def select(changed: list[str], root: Path = ROOT) -> list[tuple[str, list[str]]]:
    """(guard, the changed files it reads) for each guard a change reaches."""
    want = set(changed)
    return [(g, sorted(r & want)) for g, r in sorted(reads(root).items()) if r & want]


def changed_paths(paths_file: str | None) -> list[str]:
    if paths_file and Path(paths_file).is_file():
        return sorted({line.strip() for line in Path(paths_file).read_text().splitlines() if line.strip()})
    out = subprocess.run(["git", "-C", str(ROOT), "diff", "--name-only", "HEAD^1", "HEAD"],
                         capture_output=True, text=True, check=True).stdout
    return sorted({line for line in out.splitlines() if line})


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--paths-file", default=os.environ.get("CI_PATHS_FILE"))
    parser.add_argument("--root", type=Path, default=ROOT, help="repository to regenerate with --write")
    parser.add_argument("--write", action="store_true", help=f"regenerate {INPUTS} from the guards")
    parser.add_argument("--list", action="store_true", help="print the selection, run nothing")
    args = parser.parse_args(argv)
    if args.write:
        output = args.root / INPUTS
        if not regular_path(args.root, INPUTS):
            parser.error(f"{INPUTS} must be a regular file in the repository")
        rendered = render(args.root)
        if not output.is_file() or output.read_text(encoding="utf-8") != rendered:
            output.write_text(rendered, encoding="utf-8")
        return 0
    files = changed_paths(args.paths_file)
    chosen = select(files)
    for guard, why in chosen:
        print(f"{guard}  <- {', '.join(why[:3])}{' ...' if len(why) > 3 else ''}")
    print(f"{len(files)} changed path(s) select {len(chosen)} shell guard(s)")
    if args.list:
        return 0
    status = 0
    for guard, _ in chosen:
        print(f"::group::{guard}", flush=True)
        try:
            code = subprocess.run(["bash", guard], cwd=ROOT, timeout=GUARD_TIMEOUT).returncode
        except subprocess.TimeoutExpired:
            print(f"{guard} ran past {GUARD_TIMEOUT}s", flush=True)
            code = 124
        print("::endgroup::", flush=True)
        if code:
            print(f"FAILED {guard} (exit {code})", flush=True)
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
