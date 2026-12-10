#!/usr/bin/env python3
"""A rustup home of our own with the wasm target, for a host whose shared rust toolchain cannot take it.

webviews/scripts/gen-github-refs-wasm.mjs builds cmux-tui crate cmux-github-refs for wasm32 and runs `rustup target
add` when the toolchain lacks the target. On Macs whose ~/.rustup/toolchains/<channel>-<host> links into the
shared toolchain volume, that add fails: "Read-only file system" on a slot Mac (loop.py, 2026-12-10), "Cross-device
link (os error 18)" (Nightly job 149127232336, 2026-12-10), and cargo then failed E0463. Such a host gets the
cmux-tui channel and the target installed once into HOME given here, and builds with RUSTUP_HOME=HOME.

Used by scripts/cmux-next/loop.py (slot_rustup_home) and, as a command, by gen-github-refs-wasm.mjs:

    python3 -I scripts/cmux-next/rustup_home.py --toolchain-file cmux-tui/rust-toolchain.toml --home DIR

prints DIR once it has the target, else exits 1 with rustup's reason.
Tests: scripts/cmux-next/tests/test_loop_rustup_home.py, tests/test_github_refs_wasm_sparse.py.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

WASM_TARGET = "wasm32-unknown-unknown"


def channel(toolchain_file: Path) -> str | None:
    """The channel rust-toolchain.toml pins, or None."""
    try:
        text = Path(toolchain_file).read_text(encoding="utf-8")
    except OSError:
        return None
    m = re.search(r'(?m)^channel\s*=\s*"([^"]+)"', text)
    return m.group(1) if m else None


def has_target(home: Path, chan: str, target: str = WASM_TARGET) -> bool:
    """Whether HOME holds CHANNEL (for any host triple) with TARGET's standard library."""
    return any((t / "lib" / "rustlib" / target / "lib").is_dir() for t in (Path(home) / "toolchains").glob(f"{chan}-*"))


def rustup_path() -> str:
    return shutil.which("rustup") or str(Path.home() / ".cargo/bin/rustup")


def install(home: Path, chan: str, target: str = WASM_TARGET, components: tuple[str, ...] = ()) -> str | None:
    """Install CHANNEL with TARGET into HOME unless it is there. Returns None when HOME has it, else the reason."""
    if has_target(home, chan, target):
        return None
    env = dict(os.environ, RUSTUP_HOME=str(home))
    rustup = rustup_path()
    argv = [rustup, "toolchain", "install", chan, "--profile", "minimal"]
    for component in components:
        argv += ["--component", component]
    argv += ["--target", target, "--no-self-update"]
    try:
        done = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=1800)
        if done.returncode == 0:
            subprocess.run([rustup, "default", chan], env=env, capture_output=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as failure:
        return f"rustup toolchain install {chan} into {home}: {failure}"
    if done.returncode:
        return f"rustup toolchain install {chan} into {home} failed: {(done.stderr or done.stdout or '').strip()[-600:]}"
    if not has_target(home, chan, target):
        return f"rustup toolchain install {chan} into {home} exited 0 but {target} is not there"
    return None


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--toolchain-file", required=True)
    ap.add_argument("--home", required=True)
    ap.add_argument("--target", default=WASM_TARGET)
    args = ap.parse_args(argv)
    chan = channel(Path(args.toolchain_file))
    if not chan:
        print(f"rustup_home: no channel in {args.toolchain_file}", file=sys.stderr)
        return 1
    home = Path(args.home).resolve()
    print(f"rustup_home: installing {chan} with {args.target} into {home}", file=sys.stderr)
    failure = install(home, chan, args.target)
    if failure:
        print(f"rustup_home: {failure}", file=sys.stderr)
        return 1
    print(home)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
