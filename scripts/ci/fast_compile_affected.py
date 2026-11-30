#!/usr/bin/env python3
"""The compile checks for the workspaces no other fast-gates compile job covers.

    fast_compile_affected.py route --changed-files FILE      # prints the affected workspace names, one per line
    fast_compile_affected.py check --base REV [--only NAME]... [--summary FILE]

Leo, 2026-11-29: "you guys absolutely need to be rushing to fix compile breaks man and compile breaking logic needs
to be part of fast-guards absolutely".

Before this, cmux-next/fast-gates compiled the Swift app and its test targets (compile-swift, compile-swift-tests),
the cmux-tui crates (compile-rust), cmux-next-ios/rust (compile-ios-rust) and webviews' type check (the fast-gates
job). A TypeScript workspace with its own `typecheck` script, or a cargo workspace outside cmux-tui, merged with no
compile at all. This is the rest: each workspace below whose files the change touches is compiled on the merge (TS:
its `typecheck` script, cargo: `cargo check --locked --workspace --all-targets`).

Only a red the pull request adds fails. A workspace red on the merge is compiled again at the base (a worktree of
REV), and a base that is red too is base debt: a warning naming it, never charged to the pull request. The base
compile runs only after a merge red, so a green change pays for one compile per workspace it reaches.
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Workspace:
    name: str
    root: str  # the directory whose files reach it (prefix match)
    kind: str  # "bun", "npm" or "cargo"
    install_dir: str = ""  # where the lockfile lives (bun, npm); defaults to root
    extra: tuple[str, ...] = ()  # more prefixes that reach it


# Each workspace with a `typecheck` package script or its own Cargo workspace that no other fast-gates job compiles.
# webviews (fast-gates' typecheck), cmux-tui (compile-rust) and cmux-next-ios/rust (compile-ios-rust) are not here.
WORKSPACES: tuple[Workspace, ...] = (
    Workspace("mux", "mux/", "bun"),
    Workspace("web", "web/", "bun"),
    Workspace("backend/db", "backend/db/", "bun", install_dir="backend", extra=("backend/package.json", "backend/bun.lock")),
    Workspace("workers/ci-artifacts", "workers/ci-artifacts/", "npm"),
    Workspace("cmux-next-ios/backend", "cmux-next-ios/backend/", "bun"),
    Workspace("cmux-screen", "cmux-screen/", "cargo"),
    Workspace("Native/DiffSidecar", "Native/DiffSidecar/", "cargo"),
    Workspace("services/iroh-relay-minter", "services/iroh-relay-minter/", "cargo"),
)

# A cargo workspace also reads the repository's cargo config.
CARGO_SHARED = (".cargo/config.toml",)

# Files under a workspace that never change what it compiles.
IGNORED_SUFFIXES = (".md", ".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".ico", ".txt")


def affected(changed: list[str]) -> list[str]:
    names: list[str] = []
    for ws in WORKSPACES:
        prefixes = (ws.root, *ws.extra, *(CARGO_SHARED if ws.kind == "cargo" else ()))
        for path in changed:
            if path.endswith(IGNORED_SUFFIXES):
                continue
            if any(path == p or path.startswith(p) for p in prefixes):
                names.append(ws.name)
                break
    return names


def by_name(name: str) -> Workspace:
    for ws in WORKSPACES:
        if ws.name == name:
            return ws
    raise SystemExit(f"unknown workspace {name!r}")


def commands(ws: Workspace) -> list[tuple[str, list[str]]]:
    """(directory relative to the tree, argv) steps, install first."""
    install = ws.install_dir or ws.root.rstrip("/")
    root = ws.root.rstrip("/")
    if ws.kind == "bun":
        return [(install, ["bun", "install", "--frozen-lockfile", "--ignore-scripts"]),
                (root, ["bun", "run", "typecheck"])]
    if ws.kind == "npm":
        return [(install, ["npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund"]),
                (root, ["npm", "run", "typecheck"])]
    if ws.kind == "cargo":
        return [(root, ["cargo", "check", "--locked", "--workspace", "--all-targets", "--message-format", "short"])]
    raise SystemExit(f"unknown kind {ws.kind!r}")


def compile_at(tree: Path, ws: Workspace) -> tuple[bool, str]:
    log: list[str] = []
    for rel, argv in commands(ws):
        where = tree / rel
        if not where.is_dir():
            # The workspace does not exist in this tree (the change adds or removes it): nothing to compile there.
            return True, f"{rel}: absent\n"
        env = dict(os.environ)
        if ws.kind == "cargo":
            # One target per workspace in the runner's home, kept between jobs: a pool VM is persistent, so the
            # next pull request's check starts warm (cargo locks the directory against a concurrent job).
            env.setdefault("CARGO_TARGET_DIR", str(Path.home() / ".cache/cmux-fast-compile" / ws.name.replace("/", "-")))
            env.setdefault("CARGO_TERM_COLOR", "never")
            env.setdefault("CARGO_INCREMENTAL", "0")
        result = subprocess.run(argv, cwd=where, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        log.append(f"$ (cd {rel} && {' '.join(argv)})\n{result.stdout}")
        if result.returncode != 0:
            return False, "\n".join(log)
    return True, "\n".join(log)


def base_tree(repo: Path, base: str) -> Path:
    where = Path(tempfile.mkdtemp(prefix="fast-compile-base-", dir=os.environ.get("RUNNER_TEMP")))
    subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", "--force", str(where), base],
                   check=True, stdout=subprocess.DEVNULL)
    return where


def tail(text: str, lines: int = 60) -> str:
    return "\n".join(text.rstrip().splitlines()[-lines:])


def check(repo: Path, base: str, names: list[str], summary: Path | None) -> int:
    rows: list[str] = []
    failed: list[str] = []
    base_root: Path | None = None
    for name in names:
        ws = by_name(name)
        start = time.monotonic()
        ok, log = compile_at(repo, ws)
        took = time.monotonic() - start
        if ok:
            print(f"{name}: compiles on the merge ({took:.0f} s)")
            rows.append(f"- {name}: compiles ({took:.0f} s)")
            continue
        print(f"::group::{name}: the merge's compile log")
        print(tail(log, 400))
        print("::endgroup::")
        if base_root is None:
            base_root = base_tree(repo, base)
        base_ok, base_log = compile_at(base_root, ws)
        if not base_ok:
            print(f"::warning title=Compile ({name})::{name} does not compile at the base {base[:12]} either: base debt, "
                  "not this pull request's")
            rows.append(f"- {name}: red at the base too (base debt, a warning)")
            continue
        first = next((ln for ln in log.splitlines() if "error" in ln.lower()), "see the log above")
        print(f"::error title=Compile ({name})::{name} compiles at the base and not with this pull request merged: "
              f"{first.strip()[:300]}")
        rows.append(f"- {name}: **does not compile** with this pull request merged (the base does)")
        failed.append(name)
    if summary:
        with summary.open("a") as out:
            out.write("### Compile (changed workspaces)\n" + ("\n".join(rows) or "- none reached") + "\n")
    if base_root is not None:
        subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(base_root)], check=False)
        shutil.rmtree(base_root, ignore_errors=True)
    return 1 if failed else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("route")
    r.add_argument("--changed-files", type=Path, required=True)
    c = sub.add_parser("check")
    c.add_argument("--repo", type=Path, default=Path.cwd())
    c.add_argument("--base", required=True)
    c.add_argument("--only", action="append", default=[])
    c.add_argument("--summary", type=Path)
    args = parser.parse_args(argv)
    if args.cmd == "route":
        changed = [ln.strip() for ln in args.changed_files.read_text().splitlines() if ln.strip()]
        for name in affected(changed):
            print(name)
        return 0
    names = args.only or [ws.name for ws in WORKSPACES]
    return check(args.repo.resolve(), args.base, names, args.summary)


if __name__ == "__main__":
    sys.exit(main())
