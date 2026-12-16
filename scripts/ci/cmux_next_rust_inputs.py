#!/usr/bin/env python3
"""The Rust the cmux-next Swift compiles read, for cmux_next_route.py: the CCmuxAppFFI crates and the files
the app scheme's build phases name.

Split out of cmux_next_route.py, which re-exports every name here, to keep that router under its
tests/test_ci_routers_ratchet.py budget."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Iterable

CMUX_TUI = "cmux-tui/"
APP_FFI_CRATE = "cmux-tui/crates/cmux-app-ffi"
APP_PROJECT = "cmux.xcodeproj/project.pbxproj"
CARGO_PATH = re.compile(r'path\s*=\s*"([^"]+)"')
CARGO_WORKSPACE_DEP = re.compile(r'^\s*([A-Za-z0-9_-]+)\s*(?:\.workspace\s*=\s*true|=\s*\{[^}\n]*\bworkspace\s*=\s*true)', re.M)
PHASE_INPUT = re.compile(r'"\$\(SRCROOT\)/(cmux-tui/[^"]+)"')


def app_ffi_inputs(root: Path, job_inputs: Iterable[str] = ()) -> list[str]:
    """The CCmuxAppFFI sources, the only Rust the Swift compiles link: cmux-app-ffi and every crate it
    reaches through Cargo path dependencies (its own or the workspace's), the toolchain and the build
    script, as scripts/cmux-next/check-app-ffi-pin.sh derives them, plus the cmux-tui paths among `job_inputs`
    (cmux_next_route.py passes the swift test job's). A
    change to one also needs a new pin (app-ffi-pin.json, which runs every tier)."""
    workspace: dict[str, str] = {}
    try:
        manifest = (root / "cmux-tui/Cargo.toml").read_text(encoding="utf-8")
        for line in manifest.splitlines():
            named = re.match(r'\s*([A-Za-z0-9_-]+)\s*=\s*\{[^}]*\bpath\s*=\s*"([^"]+)"', line)
            if named:
                workspace[named.group(1)] = "cmux-tui/" + named.group(2).strip("/")
    except OSError:
        pass
    seen: set[str] = set()
    pending = [APP_FFI_CRATE]
    while pending:
        crate = pending.pop()
        if crate in seen or not (root / crate / "Cargo.toml").is_file():
            continue
        seen.add(crate)
        text = (root / crate / "Cargo.toml").read_text(encoding="utf-8")
        found = [(Path(crate) / dep).as_posix() for dep in CARGO_PATH.findall(text)]
        found += [workspace[name] for name in CARGO_WORKSPACE_DEP.findall(text) if name in workspace]
        for dep in found:
            resolved = (root / dep).resolve()
            try:
                relative = resolved.relative_to(root.resolve()).as_posix()
            except ValueError:
                continue
            if (resolved / "Cargo.toml").is_file():
                pending.append(relative)
    prefixes = {crate + "/" for crate in seen}
    prefixes |= {p for p in job_inputs if p.startswith(CMUX_TUI)}
    prefixes |= {"cmux-tui/rust-toolchain.toml", "scripts/cmux-next/build-app-ffi.sh"}
    return sorted(prefixes)


def _scheme_phase_rust_inputs(root: Path) -> list[str]:
    """The cmux-tui files and directories the app scheme's build phases name as inputs (the diff sidecar,
    the mobile host, the CLI resources). The Bundle cmux-tui phase names the whole tree: it bundles the
    same-tree build the daemon tier makes, so that entry adds nothing here."""
    try:
        text = (root / APP_PROJECT).read_text(encoding="utf-8")
    except OSError:
        return [CMUX_TUI]
    found = set()
    for entry in PHASE_INPUT.findall(text):
        found.add(entry + "/" if (root / entry).is_dir() else entry)
    return sorted(found)
