#!/usr/bin/env python3
"""The crate globs of ios-link-ffi-linux.yml's route (scripts/ci/pr_router.json), generated from the Cargo.toml files.

Usage: ios_rust_route.py check | write

cmux-tui is the joined Cargo workspace for the Mac and iPhone Rust. The iPhone linkage job compiles the whole workspace,
including the phone crates. A
change to one of them is checked before the merge only when ios-link-ffi-linux.yml's `paths` and `affects` in
pr_router.json name it. That list was kept by hand: cmux-cloud-handlers joined it only after #65536 (a pub field on
`Hint`) broke the iPhone TestFlight archive (run 46190211573), and on 2026-11-29 ten crates the workspace builds
(cmux-deadline, cmux-fault, cmux-json, cmux-rd-engine, ...) and three of its own members were still missing.

The crates are the workspace's members and every crate they use by path (normal and build dependencies further
down; dev dependencies of the members too, since the job checks --all-targets), `workspace = true` resolved against
each crate's own workspace. `write` sets the crate globs of both lists to exactly those (other entries are kept);
`check` fails when they differ, so a new path dependency cannot fall out of the route and a dropped one leaves it.
tests/test_ci_ios_link_ffi_route.py runs `check`.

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
WORKSPACE = "cmux-tui"
KEYS = ("paths", "affects")
# A glob of one crate: `<dir>/**` under one of these roots.
CRATE_ROOTS = ("cmux-tui/", "cmux-next-ios/rust/crates/")


def _workspace_deps(crate: Path) -> dict:
    for parent in (crate, *crate.parents):
        manifest = parent / "Cargo.toml"
        if manifest.is_file():
            data = tomllib.loads(manifest.read_text(encoding="utf-8"))
            workspace = data.get("workspace")
            if isinstance(workspace, dict):
                return {"root": parent, "deps": workspace.get("dependencies", {})}
            if isinstance(workspace, str):
                root = (parent / workspace).resolve()
                root_data = tomllib.loads((root / "Cargo.toml").read_text(encoding="utf-8"))
                root_workspace = root_data.get("workspace")
                if isinstance(root_workspace, dict):
                    return {"root": root, "deps": root_workspace.get("dependencies", {})}
        if parent == ROOT:
            break
    return {"root": crate, "deps": {}}


def path_deps(crate: Path, dev: bool = False) -> set[Path]:
    """CRATE's path dependencies (normal and build, any target, dev too with DEV; `workspace = true` resolved)."""
    data = tomllib.loads((crate / "Cargo.toml").read_text(encoding="utf-8"))
    ws = _workspace_deps(crate)
    sections = ("dependencies", "build-dependencies", *(("dev-dependencies",) if dev else ()))
    out = set()
    for table in [data, *data.get("target", {}).values()]:
        for section in sections:
            for name, spec in table.get(section, {}).items():
                if not isinstance(spec, dict):
                    continue
                if "path" in spec:
                    out.add((crate / spec["path"]).resolve())
                elif spec.get("workspace"):
                    shared = ws["deps"].get(spec.get("package", name), {})
                    if isinstance(shared, dict) and "path" in shared:
                        out.add((ws["root"] / shared["path"]).resolve())
    return out


def closure(starts: list[Path], dev: bool = False) -> list[str]:
    """STARTS and every crate they use by path, transitively, as repo-relative dirs (DEV: the starts' dev ones too)."""
    seen: set[Path] = set()
    pending = [p.resolve() for p in starts]
    for start in pending[:]:
        pending.extend(path_deps(start, dev=dev))
    while pending:
        crate = pending.pop()
        if crate not in seen:
            seen.add(crate)
            pending.extend(path_deps(crate))
    return sorted(os.path.relpath(c, ROOT) for c in seen)


def members(root: Path = ROOT / WORKSPACE) -> list[Path]:
    data = tomllib.loads((root / "Cargo.toml").read_text(encoding="utf-8"))
    found: list[Path] = [root] if (root / "Cargo.toml").is_file() and "package" in data else []
    for pattern in data["workspace"].get("members", []):
        found += [p for p in sorted(root.glob(pattern)) if (p / "Cargo.toml").is_file()]
    # Keep the generator runnable on the base before RFD 0240 lands. Once the phone anchor names cmux-tui, the
    # joined workspace already supplied these members and this compatibility branch is empty.
    phone_root = ROOT / "cmux-next-ios/rust"
    phone_manifest = phone_root / "Cargo.toml"
    phone_data = tomllib.loads(phone_manifest.read_text(encoding="utf-8")) if phone_manifest.is_file() else {}
    if isinstance(phone_data.get("workspace"), dict):
        for pattern in phone_data["workspace"].get("members", []):
            found += [p for p in sorted(phone_root.glob(pattern)) if (p / "Cargo.toml").is_file()]
    return found


def crates() -> list[str]:
    """Every crate a `cargo check --workspace --all-targets` of cmux-tui compiles from this repository."""
    return [c for c in closure(members(), dev=True) if c.startswith(CRATE_ROOTS)]


def is_crate_glob(glob: str) -> bool:
    return glob.endswith("/**") and glob.startswith(CRATE_ROOTS) and (ROOT / glob[:-3] / "Cargo.toml").is_file()


def wanted(config: dict, key: str, names: list[str]) -> list[str]:
    kept = [g for g in config.get(key, []) if not is_crate_glob(g)
            and g != "cmux-next-ios/rust/Cargo.lock"]
    for required in ("cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml"):
        if required not in kept:
            kept.append(required)
    covered = [g for g in kept if g.endswith("/**")]
    return kept + [f"{c}/**" for c in names if not any(c == g[:-3] or c.startswith(g[:-2]) for g in covered)]


def diff(manifest: Path = MANIFEST) -> dict[str, dict[str, list[str]]]:
    """{key: {"missing": [...], "extra": [...]}} of the route's crate globs against the generated ones."""
    config = json.loads(manifest.read_text(encoding="utf-8"))["callees"][CALLEE]
    names = crates()
    out = {}
    for key in KEYS:
        have, want = set(config.get(key, [])), set(wanted(config, key, names))
        missing, extra = sorted(want - have), sorted(have - want)
        if missing or extra:
            out[key] = {"missing": missing, "extra": extra}
    return out


def write(manifest: Path = MANIFEST) -> int:
    data = json.loads(manifest.read_text(encoding="utf-8"))
    config = data["callees"][CALLEE]
    names = crates()
    for key in KEYS:
        config[key] = wanted(config, key, names)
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
