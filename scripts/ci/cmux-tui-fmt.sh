#!/usr/bin/env bash
# cargo fmt for the cmux-tui workspace: run from cmux-tui/, extra args (--check) go to cargo fmt.
#
# A crate whose tests/ files are modules of one `it` binary (tests/it/main.rs, #56677) reaches them
# through a generated list cargo fmt cannot follow, so they are named to rustfmt. They must be run
# with their crate's own edition: `cargo fmt --all -- FILES` appends FILES to every edition's
# rustfmt run, so 2021 crates parsed 2024 files and failed on let chains, which stopped the base
# autofix before it pushed any repair (#56928).
#
# In read-only --check mode, when `cargo metadata --no-deps` reports every workspace member's
# targets + editions and `rustfmt` is on PATH, both workspace target roots and `tests/*.rs` are
# checked in one parallel `rustfmt --edition <ed>` pass grouped by (edition, rustfmt.toml dir)
# instead of serial `cargo fmt --all --check` (~3x faster on large workspaces with identical diff
# coverage). Falls back to `cargo fmt --all` + `tests/*.rs` in write mode, when target/edition
# metadata or rustfmt is unavailable, or when cargo-specific flags are passed.
set -euo pipefail

meta_json="$(mktemp "${TMPDIR:-/tmp}/cmux-tui-fmt-meta.XXXXXX")"
all_log=""
all_pid=""
cleanup() {
  rm -f "$meta_json" ${all_log:+"$all_log"}
}
trap cleanup EXIT

check_only=0
for arg in "$@"; do
  if [[ "$arg" == "--check" ]]; then
    check_only=1
    break
  fi
done

if [[ "$check_only" -eq 1 ]]; then
  # Read metadata first (~0.3s): when full target+edition metadata is present we run every
  # workspace target root and `tests/*.rs` in parallel via `rustfmt`, avoiding serial `cargo fmt --all`.
  cargo metadata --no-deps --format-version 1 > "$meta_json"
else
  # In write mode (no --check), overlap only read-only `cargo metadata` with `cargo fmt --all`
  # so two formatters never race to rewrite files concurrently.
  cargo metadata --no-deps --format-version 1 > "$meta_json" &
  meta_pid=$!
  all_rc=0
  cargo fmt --all "$@" || all_rc=$?
  meta_rc=0
  wait "$meta_pid" || meta_rc=$?
  if [[ "$meta_rc" -ne 0 ]]; then
    exit "$meta_rc"
  fi
fi

all_rc="${all_rc:-0}"
it_rc=0
python3 - "$meta_json" "$check_only" "$@" << "ENDPY" || it_rc=$?
import concurrent.futures
import glob
import json
import os
import re
import shutil
import subprocess
import sys

meta_path = sys.argv[1]
check_only = sys.argv[2] == "1"
extra_args = sys.argv[3:]

with open(meta_path, encoding="utf-8") as fh:
    meta = json.load(fh)
packages = meta.get("packages", [])
ws_root = os.path.abspath(meta.get("workspace_root") or os.getcwd())

# The workspace's own packages, as cargo names them. A crate can sit in crates/ and belong elsewhere:
# a [workspace] of its own (cmux-app-ffi) or `workspace = "../cmux-app-ffi"` (cmux-layout-reducer-ffi).
# `cargo fmt -p` on such a crate exits 1, which stopped the base autofix before it pushed any repair,
# once for each of these two (2026-12-21, 2026-12-25).
editions = {}
for pkg in packages:
    name = pkg.get("name")
    if isinstance(name, str) and name:
        ed = pkg.get("edition")
        editions[name] = ed if isinstance(ed, str) and ed else ""

pkg_re = re.compile(r"^name\s*=\s*\"([^\"]+)\"")
section_re = re.compile(r"^\[")

def read_package_name(toml_path: str) -> str:
    in_pkg = False
    with open(toml_path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if section_re.match(line):
                in_pkg = line == "[package]"
                continue
            if in_pkg:
                m = pkg_re.match(line)
                if m:
                    return m.group(1)
    return ""

matched = []
for it_main in sorted(glob.glob("crates/*/tests/it/main.rs")):
    if not os.path.isfile(it_main):
        continue
    crate = it_main[:-len("/tests/it/main.rs")]
    toml_path = os.path.join(crate, "Cargo.toml")
    pkg = read_package_name(toml_path)
    if not pkg:
        sys.stderr.write(f"cmux-tui-fmt: no [package] name in {toml_path}\n")
        sys.exit(1)
    if pkg not in editions:
        continue
    files = sorted(glob.glob(os.path.join(crate, "tests", "*.rs")))
    if not files:
        continue
    matched.append((pkg, editions[pkg], files))

safe_rustfmt_args = {
    "--check",
    "-l",
    "--files-with-diff",
    "--color=always",
    "--color=never",
    "--color=auto",
}
rustfmt_bin = shutil.which("rustfmt")
force_cargo = os.environ.get("CMUX_TUI_FMT_FORCE_CARGO", "0") == "1"
args_safe_for_rustfmt = all(a in safe_rustfmt_args for a in extra_args)

jobs_env = os.environ.get("CMUX_TUI_FMT_JOBS", "")
try:
    max_workers = int(jobs_env) if jobs_env else min(8, os.cpu_count() or 4)
except ValueError:
    max_workers = min(8, os.cpu_count() or 4)
max_workers = max(1, max_workers)

def config_dir_for(path: str) -> str:
    d = os.path.dirname(os.path.abspath(path))
    while True:
        if os.path.isfile(os.path.join(d, "rustfmt.toml")) or os.path.isfile(os.path.join(d, ".rustfmt.toml")):
            return d
        if d == ws_root or d == os.path.dirname(d):
            return ws_root
        d = os.path.dirname(d)

# Full parallel check path: replace serial `cargo fmt --all --check` when every workspace package
# carries target src_path + edition metadata and rustfmt can run directly.
workspace_targets = []
can_parallel_all = (
    check_only
    and not force_cargo
    and bool(rustfmt_bin)
    and args_safe_for_rustfmt
    and bool(packages)
)
if can_parallel_all:
    for pkg in packages:
        pkg_ed = pkg.get("edition")
        targets = pkg.get("targets")
        if not isinstance(targets, list) or not targets:
            can_parallel_all = False
            break
        for tgt in targets:
            src = tgt.get("src_path") if isinstance(tgt, dict) else None
            ed = (tgt.get("edition") if isinstance(tgt, dict) else None) or pkg_ed
            if not (isinstance(src, str) and src and isinstance(ed, str) and ed):
                can_parallel_all = False
                break
            if os.path.isfile(src):
                workspace_targets.append((ed, os.path.abspath(src)))
        if not can_parallel_all:
            break

if can_parallel_all:
    by_key: dict[tuple[str, str], set[str]] = {}
    for ed, src in workspace_targets:
        by_key.setdefault((ed, config_dir_for(src)), set()).add(src)
    for _, ed, files in matched:
        for f in files:
            abs_f = os.path.abspath(f)
            by_key.setdefault((ed, config_dir_for(abs_f)), set()).add(abs_f)
    commands = []
    chunk_size = 16
    for (ed, _cfg_dir), paths in sorted(by_key.items()):
        ordered = sorted(paths)
        for i in range(0, len(ordered), chunk_size):
            commands.append([rustfmt_bin, "--edition", ed, *extra_args, *ordered[i : i + chunk_size]])

    def run_one(cmd: list[str]) -> tuple[int, str, str]:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return proc.returncode, proc.stdout, proc.stderr

    rc = 0
    workers = min(max_workers, len(commands))
    if workers <= 1:
        results = [run_one(cmd) for cmd in commands]
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            results = list(pool.map(run_one, commands))
    for code, out, err in results:
        if out:
            sys.stdout.write(out)
        if err:
            sys.stderr.write(err)
        if code != 0 and rc == 0:
            rc = code
    sys.exit(rc)

# Fallback: in --check mode run `cargo fmt --all` overlapped with the `tests/*.rs` pass;
# in write mode `cargo fmt --all` already finished above.
all_proc = None
if check_only:
    all_proc = subprocess.Popen(
        ["cargo", "fmt", "--all", *extra_args],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )

use_direct_rustfmt = (
    not force_cargo
    and bool(rustfmt_bin)
    and all(ed for _, ed, _ in matched)
    and args_safe_for_rustfmt
)

commands = []
if use_direct_rustfmt:
    by_edition: dict[str, list[str]] = {}
    for _, ed, files in matched:
        by_edition.setdefault(ed, []).extend(files)
    chunk_size = 64
    for ed in sorted(by_edition):
        all_files = by_edition[ed]
        for i in range(0, len(all_files), chunk_size):
            chunk = all_files[i : i + chunk_size]
            commands.append([rustfmt_bin, "--edition", ed, *extra_args, *chunk])
else:
    for pkg, _, files in matched:
        commands.append(["cargo", "fmt", "-p", pkg, *extra_args, "--", *files])

def run_one(cmd: list[str]) -> tuple[int, str, str]:
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return proc.returncode, proc.stdout, proc.stderr

rc = 0
if commands:
    workers = min(max_workers, len(commands))
    if workers <= 1:
        results = [run_one(cmd) for cmd in commands]
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            results = list(pool.map(run_one, commands))
    for code, out, err in results:
        if out:
            sys.stdout.write(out)
        if err:
            sys.stderr.write(err)
        if code != 0 and rc == 0:
            rc = code

if all_proc is not None:
    all_out, _ = all_proc.communicate()
    if all_out:
        sys.stdout.write(all_out)
    if all_proc.returncode != 0:
        rc = all_proc.returncode

sys.exit(rc)
ENDPY

if [[ "$all_rc" -ne 0 ]]; then
  exit "$all_rc"
fi
exit "$it_rc"
