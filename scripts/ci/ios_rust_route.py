#!/usr/bin/env python3
"""The crate globs of ios-link-ffi-linux.yml's route (scripts/ci/pr_router.json), generated from the Cargo.toml files.

Usage: ios_rust_route.py check | write

ios-link-ffi-linux.yml compiles the iPhone Rust crates under cmux-next-ios/rust/ (cmux-mobile-link-ffi for the Linux
Swift linkage check and cmux-mobile-host for the nightly pair-skew dial) and their transitive path dependencies in
cmux-tui/crates/* and cmux-tui/vendor/*. A change to one of those crates is checked before the merge only when
ios-link-ffi-linux.yml's `paths` and `affects` in pr_router.json name it. Unrelated cmux-tui workspace members
(such as acpmux, cmux-customize, or cmux-tui) are not compiled by ios-link-ffi-linux.yml and must not trigger it,
both before and after RFD 0240 joins cmux-next-ios/rust into cmux-tui's workspace.

The crates are the phone crates under cmux-next-ios/rust and every crate they reach by path (normal and build
dependencies transitively, dev dependencies of the phone crates themselves, `workspace = true` resolved against each
crate's owning workspace, and `[patch.*]` path overrides referenced by any reached crate). `write` sets the crate
globs of both lists to exactly those (other entries are kept); `check` fails when they differ, so a new path
dependency cannot fall out of the route and a dropped one leaves it. tests/test_ci_ios_link_ffi_route.py runs `check`.

Leo, 2026-11-29: "clearly, we need to design the codebase better. look at what broke and why and what instructions
we have for agents and what kind of things they work in"
"""
from __future__ import annotations

import json
import os
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = ROOT / "scripts/ci/pr_router.json"
CALLEE = "ios-link-ffi-linux.yml"
WORKSPACE = "cmux-next-ios/rust"
KEYS = ("paths", "affects")
# A glob of one crate: `<dir>/**` under one of these roots.
CRATE_ROOTS = ("cmux-tui/crates/", "cmux-tui/vendor/", "cmux-next-ios/rust/crates/")


def _load(manifest: Path) -> dict:
    return tomllib.loads(manifest.read_text(encoding="utf-8"))


def _workspace_info(crate: Path, root: Path = ROOT) -> dict:
    for parent in (crate, *crate.parents):
        manifest = parent / "Cargo.toml"
        if manifest.is_file():
            data = _load(manifest)
            workspace = data.get("workspace")
            if isinstance(workspace, dict):
                return {"root": parent, "deps": workspace.get("dependencies", {}), "patch": data.get("patch", {})}
            pkg_ws = (data.get("package") or {}).get("workspace")
            if not isinstance(workspace, str) and isinstance(pkg_ws, str):
                workspace = pkg_ws
            if isinstance(workspace, str):
                joined = (parent / workspace).resolve()
                joined_manifest = joined / "Cargo.toml"
                if joined_manifest.is_file():
                    joined_data = _load(joined_manifest)
                    joined_ws = joined_data.get("workspace")
                    if isinstance(joined_ws, dict):
                        return {
                            "root": joined,
                            "deps": joined_ws.get("dependencies", {}),
                            "patch": joined_data.get("patch", {}),
                        }
        if parent == root:
            break
    return {"root": crate, "deps": {}, "patch": {}}


def _patch_paths(patch_table: dict, ws_root: Path) -> dict[str, Path]:
    out: dict[str, Path] = {}
    for entries in (patch_table or {}).values():
        if not isinstance(entries, dict):
            continue
        for name, spec in entries.items():
            if isinstance(spec, dict) and isinstance(spec.get("path"), str):
                pkg_name = spec.get("package", name)
                resolved = (ws_root / spec["path"]).resolve()
                out[name] = resolved
                out[pkg_name] = resolved
    return out


def path_deps(crate: Path, dev: bool = False, root: Path = ROOT, extra_patches: dict[str, Path] | None = None) -> set[Path]:
    """CRATE's path dependencies (normal and build, any target, dev too with DEV; `workspace = true` and `[patch.*]` resolved)."""
    data = _load(crate / "Cargo.toml")
    ws = _workspace_info(crate, root=root)
    patches = dict(extra_patches or {})
    patches.update(_patch_paths(ws["patch"], ws["root"]))
    sections = ("dependencies", "build-dependencies", *(("dev-dependencies",) if dev else ()))
    out: set[Path] = set()
    for table in [data, *(t for t in data.get("target", {}).values() if isinstance(t, dict))]:
        for section in sections:
            for name, spec in (table.get(section) or {}).items():
                pkg_name = spec.get("package", name) if isinstance(spec, dict) else name
                if pkg_name in patches:
                    out.add(patches[pkg_name])
                if name in patches:
                    out.add(patches[name])
                if not isinstance(spec, dict):
                    continue
                if isinstance(spec.get("path"), str):
                    out.add((crate / spec["path"]).resolve())
                elif spec.get("workspace"):
                    shared = ws["deps"].get(pkg_name, ws["deps"].get(name, {}))
                    if isinstance(shared, dict) and isinstance(shared.get("path"), str):
                        out.add((ws["root"] / shared["path"]).resolve())
    return out


def closure(starts: list[Path], dev: bool = False, root: Path = ROOT) -> list[str]:
    """STARTS and every crate they use by path, transitively, as repo-relative dirs (DEV: the starts' dev ones too)."""
    root = root.resolve()
    patches: dict[str, Path] = {}
    for start in starts:
        ws = _workspace_info(start.resolve(), root=root)
        patches.update(_patch_paths(ws["patch"], ws["root"]))
    seen: set[Path] = set()
    pending = [p.resolve() for p in starts]
    for start in pending[:]:
        pending.extend(path_deps(start, dev=dev, root=root, extra_patches=patches))
    while pending:
        crate = pending.pop()
        if crate not in seen and (crate / "Cargo.toml").is_file():
            seen.add(crate)
            pending.extend(path_deps(crate, dev=False, root=root, extra_patches=patches))
    return sorted(os.path.relpath(c, root) for c in seen)


def members(root: Path | None = None) -> list[Path]:
    """The iPhone Rust crates under cmux-next-ios/rust (works standalone or joined into cmux-tui per RFD 0240)."""
    repo_root = ROOT if root is None else root.resolve()
    phone_root = (repo_root / WORKSPACE).resolve() if root is None or (root / WORKSPACE / "Cargo.toml").is_file() else root.resolve()
    manifest = phone_root / "Cargo.toml"
    if not manifest.is_file():
        return []
    data = _load(manifest)
    found: set[Path] = set()
    if "package" in data:
        found.add(phone_root)
    workspace = data.get("workspace")
    if not isinstance(workspace, (dict, str)):
        pkg_ws = (data.get("package") or {}).get("workspace")
        if isinstance(pkg_ws, str):
            workspace = pkg_ws
    if isinstance(workspace, dict):
        for pattern in workspace.get("members", []):
            for p in sorted(phone_root.glob(pattern)):
                if (p / "Cargo.toml").is_file():
                    found.add(p.resolve())
    elif isinstance(workspace, str):
        joined = (phone_root / workspace).resolve()
        joined_manifest = joined / "Cargo.toml"
        if joined_manifest.is_file():
            joined_data = _load(joined_manifest)
            joined_ws = joined_data.get("workspace")
            if isinstance(joined_ws, dict):
                for pattern in joined_ws.get("members", []):
                    for p in sorted(joined.glob(pattern)):
                        rp = p.resolve()
                        if (rp / "Cargo.toml").is_file() and (rp == phone_root or phone_root in rp.parents):
                            found.add(rp)
    crates_dir = phone_root / "crates"
    if crates_dir.is_dir():
        for p in sorted(crates_dir.iterdir()):
            if (p / "Cargo.toml").is_file():
                found.add(p.resolve())
    return sorted(found)


def crates(root: Path = ROOT) -> list[str]:
    """Every repository crate compiled by the iPhone Rust crates under cmux-next-ios/rust."""
    repo_root = root.resolve()
    phone_root = repo_root / WORKSPACE
    return [c for c in closure(members(phone_root), dev=True, root=repo_root) if c.startswith(CRATE_ROOTS)]


def is_crate_glob(glob: str) -> bool:
    return glob.endswith("/**") and glob.startswith(CRATE_ROOTS)


def wanted(config: dict, key: str, names: list[str], root: Path = ROOT) -> list[str]:
    kept = [g for g in config.get(key, []) if not is_crate_glob(g)
            and g != "cmux-next-ios/rust/Cargo.lock"]
    if key == "affects" and (root / "cmux-next-ios/rust/Cargo.lock").is_file():
        kept.insert(0, "cmux-next-ios/rust/Cargo.lock")
    for required in ("cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml"):
        if required not in kept:
            kept.append(required)
    covered = [g for g in kept if g.endswith("/**")]
    return kept + [f"{c}/**" for c in names if not any(c == g[:-3] or c.startswith(g[:-2]) for g in covered)]


def diff(manifest: Path = MANIFEST, root: Path = ROOT) -> dict[str, dict[str, list[str]]]:
    """{key: {"missing": [...], "extra": [...]}} of the route's crate globs against the generated ones."""
    config = json.loads(manifest.read_text(encoding="utf-8"))["callees"][CALLEE]
    names = crates(root=root)
    out = {}
    for key in KEYS:
        have, want = set(config.get(key, [])), set(wanted(config, key, names, root=root))
        missing, extra = sorted(want - have), sorted(have - want)
        if missing or extra:
            out[key] = {"missing": missing, "extra": extra}
    return out


def write(manifest: Path = MANIFEST, root: Path = ROOT) -> int:
    data = json.loads(manifest.read_text(encoding="utf-8"))
    config = data["callees"][CALLEE]
    names = crates(root=root)
    for key in KEYS:
        config[key] = wanted(config, key, names, root=root)
    text = json.dumps(data, indent=1, ensure_ascii=False) + "\n"
    manifest.write_text(text, encoding="utf-8")
    return len(names)


def main(argv: list[str]) -> int:
    command = argv[0] if argv else "check"
    if command == "write":
        print(f"ios_rust_route: {CALLEE} routes the {write()} crates {WORKSPACE} compiles")
        return 0
    if command != "check":
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    gaps = diff()
    for key, sides in gaps.items():
        for side, globs in sides.items():
            for glob in globs:
                print(f"::error file=scripts/ci/pr_router.json::{CALLEE} {key} {side}: {glob}")
    if gaps:
        print("ios_rust_route: run `python3 scripts/ci/ios_rust_route.py write` (the list is generated)")
        return 1
    print(f"ios_rust_route: {CALLEE} routes exactly the {len(crates())} crates {WORKSPACE} compiles")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
