#!/usr/bin/env python3
"""Test only the cmux-tui crates a change touches, and say how long it should take.

    scripts/cmux-next/rust-loop.py                 # crates changed against origin/feat-cmux-next (and uncommitted)
    scripts/cmux-next/rust-loop.py --plan          # print the cargo commands and the expected time, run nothing
    scripts/cmux-next/rust-loop.py --dependents    # also `cargo check` the other crates CI would select
    scripts/cmux-next/rust-loop.py -p acpmux -- delivery   # name the crates yourself; after `--`, a test filter

Why: an agent that changed one file ran `cargo test -p acpmux` or `cargo test --workspace` and waited for every
integration test binary of the crate to link (acpmux has a few hundred, about 300 MB each): on a fleet
host, 2026-12-01, `cargo test -p acpmux --no-run` from an empty target took 23 minutes, while `cargo test
-p acpmux-core` took 30 s cold and 14 s after a one-line edit.

What runs, per changed crate: its unit tests (`--lib --bins`) and only the integration tests whose own file
changed (`--test NAME` for a changed tests/NAME.rs). A change under a crate's tests/ folder that is not a test
file (a shared helper) runs all of that crate's integration tests. A change outside every crate (Cargo.lock, the
workspace manifest, .cargo/config.toml) selects no test here: say `-p`, or let CI run the workspace. CI's own
selection (scripts/ci/cargo_affected.py: the changed crates and everything that depends on them) is wider; with
--dependents those other crates are compiled with `cargo check --all-targets`, not tested.

The time: each finished run is recorded per selection in ~/.cache/cmux-rust-loop/times.tsv, and the next run of
the same selection prints the last three as "expected". No history prints the crate count instead. Cargo is the
one on PATH, so a fleet host's shared target and compiler cache are used as they are.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKSPACE = ROOT / "cmux-tui"
HISTORY = Path(os.environ.get("CMUX_RUST_LOOP_HISTORY", Path.home() / ".cache/cmux-rust-loop/times.tsv"))


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True, check=False).stdout


def changed_files(base: str) -> list[str]:
    merge_base = git("merge-base", base, "HEAD").strip() or base
    names = set(git("diff", "--name-only", merge_base, "HEAD").splitlines())
    names |= set(git("diff", "--name-only", "HEAD").splitlines())
    names |= set(git("ls-files", "--others", "--exclude-standard").splitlines())
    return sorted(n for n in names if n)


def metadata() -> dict:
    out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--locked", "--offline"], cwd=WORKSPACE,
                         capture_output=True, text=True, check=False)
    if out.returncode != 0:
        out = subprocess.run(["cargo", "metadata", "--format-version", "1"], cwd=WORKSPACE, capture_output=True,
                             text=True, check=True)
    return json.loads(out.stdout)


def select(meta: dict, files: list[str], root: Path = ROOT) -> dict[str, dict]:
    """{crate: {"tests": [names] or None for all, "lib": bool}} for the workspace crates FILES touch."""
    members = set(meta["workspace_members"])
    crates = []
    for package in meta["packages"]:
        if package["id"] not in members:
            continue
        folder = Path(package["manifest_path"]).parent
        try:
            relative = folder.resolve().relative_to(root.resolve()).as_posix()
        except ValueError:
            continue
        tests = {t["name"]: Path(t["src_path"]).resolve() for t in package["targets"] if "test" in t["kind"]}
        crates.append((relative, package["name"], tests))
    crates.sort(key=lambda c: -len(c[0]))  # the deepest folder owns a file
    picked: dict[str, dict] = {}
    for name in files:
        owner = next((c for c in crates if name == c[0] or name.startswith(c[0] + "/")), None)
        if owner is None:
            continue
        relative, crate, tests = owner
        entry = picked.setdefault(crate, {"tests": [], "lib": False})
        path = (root / name).resolve()
        hit = [t for t, source in tests.items() if source == path]
        inside = name[len(relative) + 1:]
        if hit:
            if entry["tests"] is not None:
                entry["tests"] = sorted(set(entry["tests"]) | set(hit))
        elif inside.startswith("tests/"):
            entry["tests"] = None  # a shared test helper: every integration test of the crate
        else:
            entry["lib"] = True
    return picked


def dependents(meta: dict, crates: set[str]) -> list[str]:
    members = set(meta["workspace_members"])
    by_id = {p["id"]: p["name"] for p in meta["packages"]}
    uses: dict[str, set[str]] = {}
    for node in (meta.get("resolve") or {}).get("nodes", []):
        if node["id"] in members:
            uses[by_id[node["id"]]] = {by_id[d] for d in node["dependencies"] if d in members}
    found, grew = set(crates), True
    while grew:
        grew = False
        for crate, needs in uses.items():
            if crate not in found and needs & found:
                found.add(crate)
                grew = True
    return sorted(found - crates)


def affected(files: list[str]) -> list[str]:
    """Every crate CI would select for FILES (scripts/ci/cargo_affected.py: the changed crates, their dependents,
    and its whole-workspace rules); ["--workspace"] when the change reaches every crate."""
    out = subprocess.run([sys.executable, str(ROOT / "scripts/ci/cargo_affected.py"), "--changed", *files,
                          "--format", "lines"], capture_output=True, text=True, check=False)
    lines = [line.strip() for line in out.stdout.splitlines() if line.strip()]
    return ["--workspace"] if any(line == "--workspace" for line in lines) else lines


def commands(picked: dict[str, dict], also_check: list[str], filter_args: list[str]) -> list[list[str]]:
    out = []
    for crate in sorted(picked):
        entry = picked[crate]
        command = ["cargo", "test", "--locked", "-p", crate]
        if entry["tests"] is not None:
            if entry["lib"] or not entry["tests"]:
                command += ["--lib", "--bins"]
            for test in entry["tests"]:
                command += ["--test", test]
        out.append(command + (["--", *filter_args] if filter_args else []))
    if also_check == ["--workspace"]:
        out.append(["cargo", "check", "--locked", "--all-targets", "--workspace"])
    elif also_check:
        command = ["cargo", "check", "--locked", "--all-targets"]
        for crate in also_check:
            command += ["-p", crate]
        out.append(command)
    return out


def expected(key: str) -> list[float]:
    try:
        rows = [line.split("\t") for line in HISTORY.read_text().splitlines()]
    except OSError:
        return []
    return [float(r[2]) for r in rows if len(r) >= 3 and r[1] == key][-3:]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", default="origin/feat-cmux-next")
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--dependents", action="store_true")
    parser.add_argument("-p", "--package", action="append", default=[])
    parser.add_argument("filter", nargs="*")
    args = parser.parse_args()

    meta = metadata()
    files: list[str] = []
    if args.package:
        picked = {name: {"tests": [], "lib": True} for name in args.package}
    else:
        files = changed_files(args.base)
        picked = select(meta, files)
    also: list[str] = []
    if args.dependents:
        # The crate graph CI routes by, so the check covers what CI will; with -p, the workspace's own graph.
        also = [c for c in affected(files) if c not in picked] if files else dependents(meta, set(picked))
    if not picked and not also:
        print("rust-loop: no cmux-tui crate is touched by this change; nothing to run (name one with -p, or pass "
              "--dependents to check what CI would select)")
        return 0
    plan = commands(picked, also, args.filter)
    key = hashlib.sha256(json.dumps(plan).encode()).hexdigest()[:16]
    past = expected(key)
    middle = sorted(past)[len(past) // 2] if past else 0.0
    for command in plan:
        print("rust-loop: " + " ".join(command))
    if past:
        print(f"rust-loop: expected about {middle:.0f} s on this host "
              f"(the last {len(past)} runs of this selection: {', '.join(f'{p:.0f} s' for p in past)})")
    else:
        print(f"rust-loop: no earlier run of this selection on this host; {len(picked)} crate(s) to test"
              + (f", {len(also)} dependent(s) to check" if also else ""))
    if args.plan:
        return 0
    started, status = time.monotonic(), 0
    for command in plan:
        status = subprocess.run(command, cwd=WORKSPACE, check=False).returncode or status
    took = time.monotonic() - started
    print(f"rust-loop: took {took:.0f} s" + (f" (expected about {middle:.0f} s)" if past else ""))
    if status == 0:
        try:
            HISTORY.parent.mkdir(parents=True, exist_ok=True)
            with HISTORY.open("a") as handle:
                handle.write(f"{int(time.time())}\t{key}\t{took:.1f}\t{' '.join(sorted(picked))}\n")
        except OSError:
            pass
    return status


if __name__ == "__main__":
    sys.exit(main())
