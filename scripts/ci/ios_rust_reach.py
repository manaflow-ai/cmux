#!/usr/bin/env python3
"""Whether a change can break the iPhone app's Rust crates under cmux-next-ios/rust (CmuxMobileLinkFFI).

Before RFD 0240, the phone was a second Cargo workspace beside cmux-tui's: it reached cmux-tui/crates/* by path
(cmux-braid-path, cmux-cloud-handlers, cmux-wg, ...), and no pull request's own compile built it, so a cmux-tui PR
that added a struct field, or two PRs each green on their own base, broke only the TestFlight archive (lane
ios-compile-breaks-design, part 1: #65536 `Hint`, #59215 `RacePolicy`, #54075 + #50638 `dial::Connected`, #58500 +
#56625 the `url` dependency, #60612 a duplicate manifest key; 9 TestFlight runs, 11-22..11-29).

The reach is every path the phone crates under cmux-next-ios/rust compile: cmux-next-ios/rust itself, every phone crate
under it (both standalone and once RFD 0240 joins it into cmux-tui), every crate they reach by path dependencies (a
`workspace = true` entry resolved against the workspace that crate belongs to, plus `[patch.*]` path overrides
referenced by any reached crate), each reached workspace's root Cargo.toml and Cargo.lock, the toolchain pin, the
cargo config, and every file outside those crates that one of them compiles in (include_str!/include_bytes! of a
literal path). Unrelated cmux-tui workspace members (acpmux, cmux-customize, cmux-tui, ...) are excluded.
Read from the files on disk (the merge checkout), tomllib only.

    ios_rust_reach.py [--root R] --base REV [--head REV]   prints true or false (exit 0); the reached
                                                           changed files on stderr
    ios_rust_reach.py [--root R] --list                    prints the reach, one path a line
Exit 2: a manifest of the reach does not load (that is itself a break: cargo would refuse it, so the
caller compiles).
"""
from __future__ import annotations

import argparse
import posixpath
import re
import subprocess
import sys
import tomllib
from pathlib import Path

WORKSPACE = "cmux-next-ios/rust"
ALWAYS = (".cargo/config.toml", "cmux-tui/rust-toolchain.toml", "cmux-next-ios/rust/rust-toolchain.toml")
DEP_TABLES = ("dependencies", "dev-dependencies", "build-dependencies")
TRANSITIVE_DEP_TABLES = ("dependencies", "build-dependencies")
# A file a reached crate compiles in from outside itself (cmux-region-pick reads cmux-next-ios/backend/src/placement.ts,
# others schemas/*/vectors.json): a literal path, relative to the file or to CARGO_MANIFEST_DIR.
INCLUDE = re.compile(r'include_(?:str|bytes)!\s*\(\s*(concat!\s*\(\s*env!\s*\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*,\s*)?"([^"]+)"')


class Unloadable(Exception):
    pass


def load(root: Path, manifest: str) -> dict:
    try:
        return tomllib.loads((root / manifest).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except (tomllib.TOMLDecodeError, UnicodeDecodeError) as error:
        raise Unloadable(f"{manifest}: {error}") from error


def workspace_of(root: Path, crate: str, cache: dict[str, dict]) -> str | None:
    directory = crate
    while directory not in ("", "."):
        manifest = posixpath.join(directory, "Cargo.toml")
        data = cache.setdefault(manifest, load(root, manifest))
        workspace = data.get("workspace")
        if isinstance(workspace, dict):
            return directory
        pkg_ws = (data.get("package") or {}).get("workspace")
        if not isinstance(workspace, str) and isinstance(pkg_ws, str):
            workspace = pkg_ws
        if isinstance(workspace, str):
            joined = posixpath.normpath(posixpath.join(directory, workspace))
            joined_manifest = posixpath.join(joined, "Cargo.toml")
            joined_data = cache.setdefault(joined_manifest, load(root, joined_manifest))
            if isinstance(joined_data.get("workspace"), dict):
                return joined
        directory = posixpath.dirname(directory)
    return None


def _patch_paths(root: Path, ws_root: str | None, cache: dict[str, dict]) -> dict[str, str]:
    if not ws_root:
        return {}
    ws = cache.setdefault(posixpath.join(ws_root, "Cargo.toml"), load(root, posixpath.join(ws_root, "Cargo.toml")))
    out: dict[str, str] = {}
    for entries in (ws.get("patch") or {}).values():
        if not isinstance(entries, dict):
            continue
        for key, spec in entries.items():
            if isinstance(spec, dict) and isinstance(spec.get("path"), str):
                target = posixpath.normpath(posixpath.join(ws_root, spec["path"]))
                out[key] = target
                pkg_name = spec.get("package")
                if isinstance(pkg_name, str):
                    out[pkg_name] = target
    return out


def _phone_starts(root: Path, cache: dict[str, dict]) -> list[str]:
    """Phone crates under cmux-next-ios/rust (works standalone or joined into cmux-tui)."""
    starts: list[str] = []
    phone_manifest = posixpath.join(WORKSPACE, "Cargo.toml")
    if (root / phone_manifest).is_file():
        starts.append(WORKSPACE)
        data = cache.setdefault(phone_manifest, load(root, phone_manifest))
        workspace = data.get("workspace")
        if not isinstance(workspace, (dict, str)):
            pkg_ws = (data.get("package") or {}).get("workspace")
            if isinstance(pkg_ws, str):
                workspace = pkg_ws
        if isinstance(workspace, dict):
            for m in workspace.get("members") or []:
                if isinstance(m, str) and "*" not in m:
                    starts.append(posixpath.normpath(posixpath.join(WORKSPACE, m)))
        elif isinstance(workspace, str):
            joined = posixpath.normpath(posixpath.join(WORKSPACE, workspace))
            joined_data = cache.setdefault(posixpath.join(joined, "Cargo.toml"),
                                           load(root, posixpath.join(joined, "Cargo.toml")))
            joined_ws = joined_data.get("workspace")
            if isinstance(joined_ws, dict):
                for m in joined_ws.get("members") or []:
                    if isinstance(m, str) and "*" not in m:
                        member = posixpath.normpath(posixpath.join(joined, m))
                        if member == WORKSPACE or member.startswith(WORKSPACE + "/"):
                            starts.append(member)
    crates_dir = root / WORKSPACE / "crates"
    if crates_dir.is_dir():
        for p in sorted(crates_dir.iterdir()):
            if (p / "Cargo.toml").is_file():
                starts.append(posixpath.join(WORKSPACE, "crates", p.name))
    return sorted(set(starts))


def path_deps(root: Path, crate: str, cache: dict[str, dict], include_dev: bool = True,
              extra_patches: dict[str, str] | None = None) -> list[str]:
    manifest = posixpath.join(crate, "Cargo.toml")
    data = cache.setdefault(manifest, load(root, manifest))
    tables = [data, *(t for t in (data.get("target") or {}).values() if isinstance(t, dict))]
    workspace = data.get("workspace") if isinstance(data.get("workspace"), dict) else None
    ws_root = workspace_of(root, crate, cache)
    patches = dict(extra_patches or {})
    patches.update(_patch_paths(root, ws_root, cache))
    dep_tables = DEP_TABLES if include_dev else TRANSITIVE_DEP_TABLES
    out: list[str] = []
    for table in tables:
        for kind in dep_tables:
            for key, spec in (table.get(kind) or {}).items():
                pkg_name = spec.get("package", key) if isinstance(spec, dict) else key
                if pkg_name in patches:
                    out.append(patches[pkg_name])
                if key in patches:
                    out.append(patches[key])
                if not isinstance(spec, dict):
                    continue
                if isinstance(spec.get("path"), str):
                    out.append(posixpath.normpath(posixpath.join(crate, spec["path"])))
                elif spec.get("workspace") is True:
                    if not ws_root:
                        continue
                    ws = cache.setdefault(posixpath.join(ws_root, "Cargo.toml"),
                                          load(root, posixpath.join(ws_root, "Cargo.toml")))
                    shared_deps = (ws.get("workspace") or {}).get("dependencies") or {}
                    shared = shared_deps.get(pkg_name) if pkg_name in shared_deps else shared_deps.get(key)
                    if isinstance(shared, dict) and isinstance(shared.get("path"), str):
                        out.append(posixpath.normpath(posixpath.join(ws_root, shared["path"])))
    if workspace and (crate == WORKSPACE or crate.startswith(WORKSPACE + "/")):
        members = workspace.get("members") or []
        out += [posixpath.normpath(posixpath.join(crate, m)) for m in members if isinstance(m, str) and "*" not in m]
    return out


def reach(root: Path) -> list[str]:
    """Directories (with a trailing /) and files whose change can change what cmux-next-ios/rust compiles."""
    cache: dict[str, dict] = {}
    # Validate cmux-tui/Cargo.toml if present (an unloadable workspace manifest fails closed).
    if (root / "cmux-tui/Cargo.toml").is_file():
        cache.setdefault("cmux-tui/Cargo.toml", load(root, "cmux-tui/Cargo.toml"))
    starts = _phone_starts(root, cache)
    root_patches: dict[str, str] = {}
    for start in starts:
        root_patches.update(_patch_paths(root, workspace_of(root, start, cache), cache))
    seen: set[str] = set()
    phone_set = set(starts)
    todo = list(starts)
    while todo:
        crate = todo.pop()
        if crate in seen or not (root / crate / "Cargo.toml").is_file():
            continue
        seen.add(crate)
        is_phone = crate in phone_set or crate == WORKSPACE or crate.startswith(WORKSPACE + "/")
        todo += path_deps(root, crate, cache, include_dev=is_phone, extra_patches=root_patches)
    out = {f"{crate}/" for crate in seen}
    for crate in seen:
        ws = workspace_of(root, crate, cache)
        if ws:
            out.update({f"{ws}/Cargo.toml", f"{ws}/Cargo.lock", f"{ws}/rust-toolchain.toml"})
    out.update(ALWAYS)
    out.update(included(root, seen))
    # A crate inside another reached crate's folder is covered by it.
    dirs = sorted(p for p in out if p.endswith("/"))
    kept = [d for d in dirs if not any(d != o and d.startswith(o) for o in dirs)]
    return sorted(kept + [p for p in out if not p.endswith("/") and not any(p.startswith(d) for d in kept)])


def included(root: Path, crates: set[str]) -> set[str]:
    """Files outside CRATES that their .rs sources include_str!/include_bytes! by a literal path."""
    out: set[str] = set()
    for crate in crates:
        for file in (root / crate).rglob("*.rs"):
            if "target" in file.relative_to(root / crate).parts:
                continue
            try:
                text = file.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            for match in INCLUDE.finditer(text):
                start = crate if match.group(1) else posixpath.dirname(str(file.relative_to(root)))
                target = posixpath.normpath(posixpath.join(start, match.group(2)))
                if not target.startswith("../") and not any(target.startswith(c + "/") for c in crates):
                    out.add(target)
    return out


def reached(paths: list[str], changed: list[str]) -> list[str]:
    return [c for c in changed if any(c.startswith(p) if p.endswith("/") else c == p for p in paths)]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--base")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args(argv)
    root = args.root.resolve()
    try:
        paths = reach(root)
    except Unloadable as error:
        print(f"ios_rust_reach: a manifest cargo cannot load: {error}", file=sys.stderr)
        print("true")
        return 2
    if args.list:
        print("\n".join(paths))
        return 0
    if not args.base:
        parser.error("--base or --list")
    done = subprocess.run(["git", "-C", str(root), "diff", "--no-renames", "--name-only", args.base, args.head],
                          capture_output=True, text=True, check=False)
    if done.returncode != 0:
        print(f"ios_rust_reach: git diff failed ({done.stderr.strip()}); compiling", file=sys.stderr)
        print("true")
        return 0
    hits = reached(paths, done.stdout.split())
    for hit in hits[:20]:
        print(f"reaches {WORKSPACE}: {hit}", file=sys.stderr)
    print("true" if hits else "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
