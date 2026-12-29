#!/usr/bin/env bash
# Stamps an app FFI xcframework with deterministic UTC git commit times before
# the release zips it (cx-vqwl).
#
#   scripts/cmux-next/stamp-app-ffi-mtimes.sh <xcframework dir> <source commit>
#
# Run inside the git checkout that holds <source commit>. One commit always
# gives the same mtimes, so a rerun gives the same zip bytes.
#
# Non-header artifacts (libcmux_app_ffi.dylib, dSYMs, Info.plist) get <source
# commit>'s commit time. Each shipped C header under Headers/<Module>/<name>.h
# (and its sibling module.modulemap / <Module> directory) gets the commit time
# of the last commit at or before <source commit> that touched that header
# source file (falling back to <source commit> when no matching source header
# is tracked in git). That way:
#   - a commit that changes a header gives that header and its module map a new
#     mtime, so warm trees rebuild its Clang .pcm instead of reusing a stale
#     one (cx-4ncv);
#   - a Rust-only FFI commit leaves every unchanged header and module map at
#     its previous mtime, so warm SwiftPM/Xcode trees keep Clang .pcm caches
#     and avoid recompiling Swift modules whose C interfaces did not change.
set -euo pipefail

xcf="${1:?usage: stamp-app-ffi-mtimes.sh <xcframework dir> <source commit>}"
commit="${2:?usage: stamp-app-ffi-mtimes.sh <xcframework dir> <source commit>}"
[[ -d "$xcf" ]] || { echo "error: $xcf is not a directory" >&2; exit 1; }

python3 -I - "$xcf" "$commit" <<'PY'
from __future__ import annotations
import datetime
import os
import re
import subprocess
import sys
from pathlib import Path

xcf = Path(sys.argv[1])
commit = sys.argv[2]


def git_out(*args: str, check: bool = True) -> str:
    res = subprocess.run(["git", *args], capture_output=True, text=True)
    if check and res.returncode != 0:
        sys.stderr.write(res.stderr)
        raise SystemExit(res.returncode)
    return res.stdout


raw_epoch = git_out("log", "-1", "--format=%ct", commit).strip()
if not re.fullmatch(r"[0-9]+", raw_epoch):
    print(f"error: no commit time for {commit}", file=sys.stderr)
    raise SystemExit(1)
commit_epoch = int(raw_epoch)


def build_header_map() -> tuple[dict[tuple[str, str], str], dict[str, list[str]]]:
    """Map (Module, header_basename) -> repo path from build-app-ffi.sh headers_in,
    plus basename -> [repo paths] from tracked *.h files at COMMIT as fallback."""
    explicit: dict[tuple[str, str], str] = {}
    script = git_out("show", f"{commit}:scripts/cmux-next/build-app-ffi.sh", check=False)
    if not script:
        local = Path("scripts/cmux-next/build-app-ffi.sh")
        if local.is_file():
            script = local.read_text(encoding="utf-8", errors="replace")
    if script:
        m = re.search(r"^headers_in=\((.*?)\)\s*$", script, re.S | re.M)
        if m:
            for rel, mod in re.findall(r'"\$crates/([^":]+):([A-Za-z0-9_]+)"', m.group(1)):
                repo_path = f"cmux-tui/crates/{rel}"
                explicit[(mod, os.path.basename(rel))] = repo_path

    by_name: dict[str, list[str]] = {}
    tracked = git_out("ls-tree", "-r", "--name-only", commit, check=False)
    for line in tracked.splitlines():
        if line.endswith(".h"):
            by_name.setdefault(os.path.basename(line), []).append(line)
    return explicit, by_name


def resolve_header_epochs(src_paths: set[str]) -> dict[str, int]:
    """Single-pass git log lookup for the latest commit timestamp of each path at or before COMMIT."""
    if not src_paths:
        return {}
    remaining = set(src_paths)
    found: dict[str, int] = {}
    proc = subprocess.Popen(
        ["git", "log", "--format=COMMIT %ct", "--name-only", commit, "--", *sorted(src_paths)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc.stdout is not None
    cur_ts: int | None = None
    try:
        for raw in proc.stdout:
            line = raw.strip()
            if not line:
                continue
            if line.startswith("COMMIT "):
                parts = line.split()
                if len(parts) == 2 and parts[1].isdigit():
                    cur_ts = int(parts[1])
            elif line in remaining and cur_ts is not None:
                found[line] = cur_ts
                remaining.remove(line)
                if not remaining:
                    break
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            proc.stdout.close()
        except OSError:
            pass
        proc.wait()
    return found


explicit_map, by_name = build_header_map()

# Discover shipped Headers/<Module>/*.h under any slice of the xcframework.
header_files: list[tuple[Path, str]] = []  # (xcf_file, repo_path)
headers_roots: list[Path] = []
for dirpath, dirnames, _filenames in os.walk(xcf):
    if os.path.basename(dirpath) == "Headers":
        headers_roots.append(Path(dirpath))
        dirnames.sort()
        for mod in dirnames:
            mod_dir = Path(dirpath) / mod
            for entry in sorted(mod_dir.iterdir()):
                if entry.is_file() and entry.suffix == ".h":
                    src = explicit_map.get((mod, entry.name))
                    if src is None:
                        cands = by_name.get(entry.name, [])
                        if len(cands) == 1:
                            src = cands[0]
                    if src is not None:
                        header_files.append((entry, src))

src_epochs = resolve_header_epochs({src for _, src in header_files})
path_epochs: dict[Path, int] = {}
for xcf_file, src in header_files:
    path_epochs[xcf_file] = src_epochs.get(src, commit_epoch)

for hroot in headers_roots:
    root_max: list[int] = []
    for child in sorted(hroot.iterdir()):
        if not child.is_dir():
            continue
        mod_epochs = [
            path_epochs.get(f, commit_epoch)
            for f in child.iterdir()
            if f.is_file() and f.suffix == ".h"
        ]
        mod_ts = max(mod_epochs) if mod_epochs else commit_epoch
        root_max.append(mod_ts)
        for f in child.iterdir():
            if f.is_file() and f.suffix != ".h":
                path_epochs[f] = mod_ts
        path_epochs[child] = mod_ts
    if root_max:
        path_epochs[hroot] = max(root_max)

# Stamp bottom-up so touching children never overwrites a parent directory's mtime.
for dirpath, dirnames, filenames in os.walk(xcf, topdown=False):
    dpath = Path(dirpath)
    for name in filenames:
        p = dpath / name
        ts = path_epochs.get(p, commit_epoch)
        os.utime(p, (ts, ts), follow_symlinks=False)
    for name in dirnames:
        p = dpath / name
        ts = path_epochs.get(p, commit_epoch)
        os.utime(p, (ts, ts), follow_symlinks=False)
os.utime(xcf, (commit_epoch, commit_epoch), follow_symlinks=False)

stamp = datetime.datetime.fromtimestamp(commit_epoch, tz=datetime.timezone.utc).strftime("%Y%m%d%H%M.%S")
print(f"app FFI mtimes: {xcf} stamped {stamp} UTC (commit {commit})")
PY
