#!/usr/bin/env bash
# Prints the cargo package and target arguments for the cmux_next_ daemon tests
# (cmux-tui-artifacts.yml "cargo test cmux_next_"): one `-p NAME` per workspace
# member whose Rust sources contain `cmux_next_`, then the test targets those
# sources belong to: `--lib --bins` for a file under src/, `--test NAME` for a
# file under tests/ (tests/NAME.rs, or a module of it under tests/NAME/).
# cargo's test filter matches the test path, so a test or a module named with
# cmux_next_ can only live in such a target. Building only those targets skips
# the members' other test binaries: acpmux alone has about 300, and once
# cmux-tui turned on acpmux's hub-carrier feature (#43753) every one of them
# linked the hub carrier, which filled an 8-vCPU runner's disk on every run
# from 171c1fa97a7 ("No space left on device", cmux-tui-artifacts run 43758800604).
# A member with `autotests = false` names its test targets as `[[test]]`
# entries: a file under tests/ goes to the entry whose path is that file, or the
# tests/DIR.rs or tests/DIR/main.rs entry of its folder, else to the member's one
# tests/DIR/main.rs entry that gathers the undeclared files (cmux-tui's `it`,
# #56677). Before that mapping, cmux-tui's `autotests = false` (#56928,
# 2026-11-25 21:42Z) sent the job back to every test target of every member,
# acpmux's ~300 included, and each window's run died "No space left on device"
# on the pool: the feat-cmux-next channel stayed at 2b2b65097 (22:57Z).
# Falls back to the members alone (all their test targets) when a match is in
# a file it cannot place in one target (a tests/ file no target of its own names), and to `--workspace` when a match is
# outside a member it can name.
# Usage (from the repository root or cmux-tui/): scripts/ci/cmux-next-daemon-test-packages.sh [MEMBER_DIR]
# MEMBER_DIR (a member's directory under cmux-tui/, e.g. crates/acpmux) prints that one member's package and
# targets only: the per-member pull request steps of ci/steps.toml (cmux-next-acpmux and the rest) run those.
set -euo pipefail
root="$(git rev-parse --show-toplevel)/cmux-tui"
cd "$root"
member="${1:-}"
if [[ -n "$member" && ! -f "$member/Cargo.toml" ]]; then
  echo "$0: $member is not a member directory under cmux-tui/" >&2
  exit 2
fi
exec python3 -I - "$root" "$member" <<'PY'
from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
member = sys.argv[2]

pattern_arg = f"{member}/*.rs" if member else "*.rs"
proc = subprocess.run(
    ["git", "grep", "-l", "cmux_next_", "--", pattern_arg],
    cwd=root,
    capture_output=True,
    text=True,
)
if proc.returncode not in (0, 1):
    sys.stderr.write(proc.stderr)
    sys.exit(proc.returncode)
matched_files = [line for line in proc.stdout.splitlines() if line]
if not matched_files:
    print("--workspace")
    sys.exit(0)

manifest_cache: dict[str, str | None] = {}
PKG_RE = re.compile(r"^\[package\]", re.M)
WS_RE = re.compile(r"^\[workspace\]", re.M)
NAME_RE = re.compile(r'^name *= *"([^"]*)"', re.M)
AUTOTESTS_FALSE_RE = re.compile(r"^autotests *= *false", re.M)
LIB_SEC_RE = re.compile(r"^\[lib\]", re.M)
BIN_SEC_RE = re.compile(r"^\[\[bin\]\]", re.M)
DECL_TEST_NAME_RE = re.compile(r'^name *= *"([^"]*)"')
DECL_TEST_PATH_RE = re.compile(r'^path *= *"([^"]*)"')
LIB_PATH_RE = re.compile(r"^path *=")
PATH_ATTR_RE = re.compile(r'#\[path *= *"([^"]+)"\]')


def read_manifest(rel_dir: str) -> str | None:
    if rel_dir in manifest_cache:
        return manifest_cache[rel_dir]
    p = root / rel_dir / "Cargo.toml" if rel_dir else root / "Cargo.toml"
    try:
        txt = p.read_text(encoding="utf-8", errors="replace") if p.is_file() else None
    except OSError:
        txt = None
    manifest_cache[rel_dir] = txt
    return txt


declared_tests_cache: dict[str, list[tuple[str, str]]] = {}


def parse_declared_tests(rel_dir: str, txt: str) -> list[tuple[str, str]]:
    cached = declared_tests_cache.get(rel_dir)
    if cached is not None:
        return cached
    entries: list[tuple[str, str]] = []
    inside = False
    name = ""
    path = ""

    def emit() -> None:
        if inside and name:
            entries.append((name, path if path else f"tests/{name}.rs"))

    for line in txt.splitlines():
        if line.startswith("[[test]]"):
            emit()
            inside = True
            name = ""
            path = ""
        elif line.startswith("["):
            emit()
            inside = False
        elif inside:
            mn = DECL_TEST_NAME_RE.match(line)
            if mn:
                name = mn.group(1)
                continue
            mp = DECL_TEST_PATH_RE.match(line)
            if mp:
                path = mp.group(1).removeprefix("./")
    emit()
    declared_tests_cache[rel_dir] = entries
    return entries


def declared_test(rel_dir: str, txt: str, rel: str) -> str:
    top = rel.removeprefix("tests/").split("/", 1)[0].removesuffix(".rs")
    gather = ""
    gathers = 0
    for name, path in parse_declared_tests(rel_dir, txt):
        if path in (rel, f"tests/{top}.rs", f"tests/{top}/main.rs"):
            return name
        if path.startswith("tests/") and path.endswith("/main.rs") and len(path) > len("tests//main.rs"):
            gather = name
            gathers += 1
    return gather if gathers == 1 else ""


sibling_lib_owners_cache: dict[str, list[str]] = {}


def sibling_lib_owners(rel_dir: str) -> list[str]:
    cached = sibling_lib_owners_cache.get(rel_dir)
    if cached is not None:
        return cached
    owners: list[str] = []
    parent_rel = rel_dir.rsplit("/", 1)[0] if "/" in rel_dir else ""
    dir_name = rel_dir.rsplit("/", 1)[-1]
    needle = f'"../{dir_name}/src/'
    parent_path = root / parent_rel if parent_rel else root
    if parent_path.is_dir():
        for child in sorted(parent_path.iterdir()):
            if not child.is_dir():
                continue
            other_rel = f"{parent_rel}/{child.name}" if parent_rel else child.name
            if other_rel == rel_dir:
                continue
            txt = read_manifest(other_rel)
            if not txt or needle not in txt:
                continue
            inside = False
            matched = False
            for line in txt.splitlines():
                if line.startswith("[lib]"):
                    inside = True
                elif line.startswith("["):
                    inside = False
                elif inside and LIB_PATH_RE.match(line) and needle in line:
                    matched = True
                    break
            if matched:
                mn = NAME_RE.search(txt)
                if mn and mn.group(1):
                    owners.append(mn.group(1))
    sibling_lib_owners_cache[rel_dir] = owners
    return owners


test_top_exists_cache: dict[tuple[str, str], bool] = {}
path_target_index_cache: dict[str, dict[str, str]] = {}


def has_test_top(rel_dir: str, top: str) -> bool:
    key = (rel_dir, top)
    cached = test_top_exists_cache.get(key)
    if cached is not None:
        return cached
    tests_dir = root / rel_dir / "tests"
    exists = (tests_dir / f"{top}.rs").is_file() or (tests_dir / top / "main.rs").is_file()
    test_top_exists_cache[key] = exists
    return exists


def _path_target_index(rel_dir: str) -> dict[str, str]:
    cached = path_target_index_cache.get(rel_dir)
    if cached is not None:
        return cached
    index: dict[str, str] = {}
    tests_dir = root / rel_dir / "tests"
    if tests_dir.is_dir():
        stack: list[tuple[Path, str]] = [(tests_dir, "")]
        while stack:
            cur_dir, rel_prefix = stack.pop()
            subdirs: list[tuple[Path, str]] = []
            rs_files: list[tuple[str, Path]] = []
            try:
                with os.scandir(cur_dir) as it:
                    for entry in it:
                        name = entry.name
                        if entry.is_dir(follow_symlinks=False):
                            sub_rel = f"{rel_prefix}{name}/"
                            subdirs.append((Path(entry.path), sub_rel))
                        elif name.endswith(".rs"):
                            rs_files.append((name, Path(entry.path)))
            except OSError:
                continue
            rs_files.sort(key=lambda item: item[0])
            for name, full in rs_files:
                try:
                    body = full.read_text(encoding="utf-8", errors="replace")
                except OSError:
                    continue
                if "#[path" not in body:
                    continue
                rel_under_tests = f"{rel_prefix}{name}"
                top = rel_under_tests.split("/", 1)[0].removesuffix(".rs")
                if not has_test_top(rel_dir, top):
                    continue
                for m in PATH_ATTR_RE.finditer(body):
                    raw_path = m.group(1)
                    index.setdefault(raw_path, top)
                    slash = raw_path.find("/")
                    while slash != -1:
                        tail = raw_path[slash + 1 :]
                        if tail:
                            index.setdefault(tail, top)
                        slash = raw_path.find("/", slash + 1)
            subdirs.sort(key=lambda item: item[1])
            for sub in reversed(subdirs):
                stack.append(sub)
    path_target_index_cache[rel_dir] = index
    return index


def path_target(rel_dir: str, rel: str) -> str:
    sub = rel.removeprefix("tests/")
    return _path_target_index(rel_dir).get(sub, "")


packages: set[str] = set()
flags: set[str] = set()
tests: set[str] = set()
placed = True


def add_src_targets(rel_dir: str, txt: str) -> None:
    if (root / rel_dir / "src/lib.rs").is_file() or LIB_SEC_RE.search(txt):
        flags.add("--lib")
    else:
        for owner in sibling_lib_owners(rel_dir):
            packages.add(owner)
            flags.add("--lib")
    if (
        (root / rel_dir / "src/main.rs").is_file()
        or (root / rel_dir / "src/bin").is_dir()
        or BIN_SEC_RE.search(txt)
    ):
        flags.add("--bins")


for file in matched_files:
    cur = file
    pkg_dir = None
    pkg_txt = None
    while "/" in cur:
        cur = cur.rsplit("/", 1)[0]
        txt = read_manifest(cur)
        if txt is not None and PKG_RE.search(txt):
            pkg_dir = cur
            pkg_txt = txt
            break
    if pkg_dir is None or pkg_txt is None:
        txt = read_manifest("")
        if txt is not None and PKG_RE.search(txt):
            pkg_dir = ""
            pkg_txt = txt
        else:
            print("--workspace")
            sys.exit(0)
    if WS_RE.search(pkg_txt):
        continue
    mn = NAME_RE.search(pkg_txt)
    if not mn or not mn.group(1):
        print("--workspace")
        sys.exit(0)
    packages.add(mn.group(1))
    rel = file[len(pkg_dir) + 1 :] if pkg_dir else file
    if AUTOTESTS_FALSE_RE.search(pkg_txt):
        if rel.startswith("src/"):
            add_src_targets(pkg_dir, pkg_txt)
            continue
        if not rel.startswith("tests/"):
            placed = False
            continue
        tname = declared_test(pkg_dir, pkg_txt, rel)
        if tname:
            tests.add(tname)
        else:
            placed = False
        continue
    if rel.startswith("src/"):
        add_src_targets(pkg_dir, pkg_txt)
    elif rel.startswith("tests/"):
        top = rel.removeprefix("tests/").split("/", 1)[0].removesuffix(".rs")
        if has_test_top(pkg_dir, top):
            tests.add(top)
        else:
            tname = path_target(pkg_dir, rel)
            if tname:
                tests.add(tname)
            else:
                placed = False
    else:
        placed = False

if not packages:
    print("--workspace")
    sys.exit(0)

out_parts: list[str] = []
for p in sorted(packages):
    out_parts.extend(["-p", p])
if placed and (flags or tests):
    for f in sorted(flags):
        out_parts.append(f)
    for t in sorted(tests):
        out_parts.extend(["--test", t])
print(" ".join(out_parts))
PY
