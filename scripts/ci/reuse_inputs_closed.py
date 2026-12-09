#!/usr/bin/env python3
"""Is a job's input list closed: does every file it keys read only files the key also covers?

    reuse_inputs_closed.py --workflow .github/workflows/backend.yml --also-file scripts/ci/backend-reuse-inputs.txt

scripts/ci/paths_tree_key.py keys a job by its workflow's `pull_request.paths` plus the paths in an --also-file.
That key is only as good as the list: a test under backend/ that reads `../../../../cmux-tui/...` keeps the key when
that file changes, so an old green result would stand in for a run that never saw the change
(docs/handbook reuse-key-leaves-out-an-input in HQ). This reads every source file under the keyed paths (git's
index at HEAD), takes each string literal that starts with `../` or `./` (imports, `new URL(...)`, readFileSync
and join arguments) and each workspace entry of a keyed package.json, resolves it against the file's folder, and
lists the targets no keyed path covers. Exit 1 with that list (the caller then gives no key: the job runs, nothing
is reused); exit 0 when the list is closed.

What this cannot see (a path built at run time from pieces, an absolute path, a bare package name that resolves
outside the lockfile) is why the caller still keys the lockfiles and toolchain pins themselves.

Test: tests/test_ci_reuse_inputs_closed.py.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import paths_tree_key  # noqa: E402

# Shell scripts are left out: their relative paths resolve against the working directory, not the script's folder.
SOURCE = re.compile(r"\.(ts|tsx|mts|cts|js|mjs|cjs|jsx|json|jsonc)$")
# An extensionless import resolves as the first of these that exists.
SUFFIXES = ("", ".ts", ".tsx", ".mts", ".js", ".mjs", ".json", "/index.ts", "/index.js")
# A quoted literal that starts with ./ or ../ and holds no interpolation.
LITERAL = re.compile(r"""["'`](\.{1,2}/[^"'`\s$]*)["'`]""")


def covered(path: str, keyed: list[str]) -> bool:
    return any(path == k or path.startswith(k + "/") for k in keyed)


def tracked(paths: list[str], cwd: str | None) -> list[str]:
    done = subprocess.run(["git", "ls-files", "-z", "--", *paths], capture_output=True, check=True, cwd=cwd)
    return [p for p in done.stdout.decode("utf-8", "replace").split("\0") if p]


def outside(keyed: list[str], cwd: str | None = None, skip: list[str] | None = None) -> list[str]:
    """`target <- file` for every relative reference of a keyed source file that leaves the keyed paths. Files under
    SKIP (run only by jobs that never reuse) are not read."""
    root = Path(cwd or ".").resolve()
    found: set[str] = set()
    for rel in tracked(keyed, cwd):
        if covered(rel, skip or []):
            continue
        if not SOURCE.search(rel) or "/node_modules/" in rel or rel.endswith(".lock"):
            continue
        try:
            text = (root / rel).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        refs = [m.group(1) for m in LITERAL.finditer(text)]
        if rel.endswith("package.json"):
            try:
                spaces = json.loads(text).get("workspaces") or []
                refs += [w.rstrip("*").rstrip("/") or "." for w in (spaces.get("packages", []) if isinstance(spaces, dict) else spaces)]
            except (ValueError, AttributeError):
                pass
        for ref in refs:
            target = os.path.normpath(os.path.join(os.path.dirname(rel), ref))
            if target.startswith(".."):
                found.add(f"{ref} (outside the repository) <- {rel}")
            elif target != "." and not any(covered(target + sfx, keyed) for sfx in SUFFIXES):
                found.add(f"{target} <- {rel}")
            elif target != rel and (target.endswith(".test.ts") or target.endswith(".test")):
                # A Vitest shard is keyed by its own test files only (paths_tree_key.py --vitest-shard).
                found.add(f"{target} (a test file another file reads: per-shard keys would miss it) <- {rel}")
    return sorted(found)


def keyed_paths(workflow: str, also_file: str | None, cwd: str | None = None) -> list[str] | None:
    root = Path(cwd or ".")
    patterns = paths_tree_key.pull_request_paths((root / workflow).read_text(encoding="utf-8"))
    if patterns is None:
        return None
    specs = [paths_tree_key.pathspec(p) for p in patterns]
    if any(s is None for s in specs):
        return None
    also = paths_tree_key.also_paths((root / also_file).read_text(encoding="utf-8")) if also_file else []
    if also is None:
        return None
    return sorted(set(specs) | set(also) | {workflow} | ({also_file} if also_file else set()))


def marked(also_file: str | None, mark: str, cwd: str | None = None) -> list[str]:
    """The `MARK PATH` lines of an --also-file. `skip:` names a keyed file no reused job runs (its reads need no
    key); `not-read:` names a target a literal resolves to that no reused job reads (a cwd-relative path)."""
    if not also_file:
        return []
    out = []
    for line in (Path(cwd or ".") / also_file).read_text(encoding="utf-8").splitlines():
        line = line.split("#", 1)[0].strip()
        if line.startswith(mark):
            out.append(line[len(mark):].strip().rstrip("/"))
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--workflow", required=True)
    parser.add_argument("--also-file")
    args = parser.parse_args(argv)
    keyed = keyed_paths(args.workflow, args.also_file)
    if keyed is None:
        print("reuse_inputs_closed: the workflow's pull_request.paths cannot be read whole", file=sys.stderr)
        return 1
    leaks = outside(keyed + marked(args.also_file, "not-read:"), skip=marked(args.also_file, "skip:"))
    if args.also_file:
        listed = paths_tree_key.also_paths(Path(args.also_file).read_text(encoding="utf-8")) or []
        leaks += [f"{p} (listed, but not in the tree: a stale entry)" for p in listed if not Path(p).exists()]
    if leaks:
        print(f"reuse_inputs_closed: {len(leaks)} file(s) read outside the keyed paths; no reuse until "
              f"{args.also_file or 'the key'} lists them:", file=sys.stderr)
        for leak in leaks:
            print(f"  {leak}", file=sys.stderr)
        return 1
    print(f"reuse_inputs_closed: closed over {len(keyed)} keyed paths")
    return 0


if __name__ == "__main__":
    sys.exit(main())
