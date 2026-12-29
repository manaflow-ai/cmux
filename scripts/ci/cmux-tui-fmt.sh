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
# instead of serial `cargo fmt --all --check`. Large multi-module crates (e.g. `acpmux`, ~3,900
# files) are further expanded across their static `mod` graph and checked in parallel using
# `RUSTC_BOOTSTRAP=1 rustfmt --config unstable_features=true,skip_children=true`, with per-file
# fallback to recursive `rustfmt` on any `include!`, non-module nested `mod`, unresolved `#[path]`,
# or `rustfmt.toml` `ignore` config (~3-5x faster on cmux-tui with identical diff coverage).
# Falls back to `cargo fmt --all` + `tests/*.rs` in write mode, when target/edition metadata or
# rustfmt is unavailable, or when cargo-specific flags are passed.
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
ws_root = os.path.realpath(meta.get("workspace_root") or os.getcwd())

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
budget_env = os.environ.get("CMUX_CI_CPU_BUDGET", "")
default_cpus = os.cpu_count() or 4
if budget_env.isdigit() and int(budget_env) > 0:
    default_cpus = min(default_cpus, int(budget_env))
try:
    max_workers = int(jobs_env) if jobs_env else min(12, default_cpus)
except ValueError:
    max_workers = min(12, default_cpus)
max_workers = max(1, max_workers)

_config_dir_cache: dict[str, str] = {}
def config_dir_for(path: str) -> str:
    d = os.path.dirname(os.path.realpath(path))
    cached = _config_dir_cache.get(d)
    if cached is not None:
        return cached
    cur = d
    while True:
        if os.path.isfile(os.path.join(cur, "rustfmt.toml")) or os.path.isfile(os.path.join(cur, ".rustfmt.toml")):
            _config_dir_cache[d] = cur
            return cur
        if cur == ws_root or cur == os.path.dirname(cur):
            _config_dir_cache[d] = ws_root
            return ws_root
        cur = os.path.dirname(cur)

_IGNORE_KEY_RE = re.compile(r"(?m)^\s*ignore\s*=")
def config_has_ignore(cfg_dir: str) -> bool:
    for name in ("rustfmt.toml", ".rustfmt.toml"):
        p = os.path.join(cfg_dir, name)
        if os.path.isfile(p):
            try:
                if _IGNORE_KEY_RE.search(open(p, encoding="utf-8").read()):
                    return True
            except OSError:
                return True
    return False

_TOKEN_RE = re.compile(
    r"//[^\n]*"
    r"|/\*(?:[^*]|\*(?!/))*\*/"
    r'|r(#*)"[\s\S]*?"\1'
    r'|"(?:\\.|[^"\\])*"',
)
_ATTR_PATH_RE = re.compile(r'#\[\s*path\s*=\s*"([^"]+)"\s*\]')
_RUSTFMT_SKIP_RE = re.compile(r"rustfmt::skip")
_MOD_DECL_RE = re.compile(r"^(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*;")
_INLINE_MOD_RE = re.compile(r"^(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{")

def _clean_rust(src: str) -> str:
    def repl(m: re.Match[str]) -> str:
        s = m.group(0)
        if s.startswith('"') and "\n" not in s and "{" not in s and "}" not in s and "mod " not in s and "include!" not in s:
            return s
        return "\n" * s.count("\n")
    if "/*" in src:
        out: list[str] = []
        i, n = 0, len(src)
        while i < n:
            if src[i : i + 2] == "/*":
                depth = 1
                i += 2
                while i < n and depth > 0:
                    if src[i : i + 2] == "/*":
                        depth += 1
                        i += 2
                    elif src[i : i + 2] == "*/":
                        depth -= 1
                        i += 2
                    else:
                        if src[i] == "\n":
                            out.append("\n")
                        i += 1
            else:
                j = src.find("/*", i)
                if j == -1:
                    out.append(src[i:])
                    break
                out.append(src[i:j])
                i = j
        src = "".join(out)
    return _TOKEN_RE.sub(repl, src)

def _expand_target_root(root_file: str) -> tuple[list[str], list[str]]:
    """Walk static `mod` declarations from root_file.

    Returns (skip_children_files, recursive_files): clean nodes are formatted in parallel with
    `skip_children=true`, while any node containing `include!`, a non-module nested `mod`, or an
    unresolved `#[path]` is returned in recursive_files so `rustfmt` traverses its subtree itself.
    """
    skip_files: list[str] = []
    rec_files: list[str] = []
    seen: set[str] = set()
    stack: list[tuple[str, bool]] = [(root_file, True)]
    while stack:
        fpath, is_dir_anchor = stack.pop()
        if fpath in seen or not os.path.isfile(fpath):
            continue
        seen.add(fpath)
        try:
            with open(fpath, encoding="utf-8") as fh:
                raw = fh.read()
        except OSError:
            rec_files.append(fpath)
            continue
        if "mod " not in raw and "include!" not in raw and "mod\t" not in raw and "mod\n" not in raw:
            skip_files.append(fpath)
            continue
        cleaned = _clean_rust(raw)
        if "include!" in cleaned:
            rec_files.append(fpath)
            continue
        base_dir = os.path.dirname(fpath)
        mod_dir = base_dir if is_dir_anchor else os.path.join(base_dir, os.path.splitext(os.path.basename(fpath))[0])
        depth = 0
        inline_mods: list[tuple[int, str, bool]] = []
        pending_attrs: list[str] = []
        children: list[tuple[str, bool]] = []
        node_bail = False
        for line in cleaned.splitlines():
            s = line.strip()
            if s.startswith("#["):
                pending_attrs.append(s)
            elif not s:
                pass
            else:
                m = _MOD_DECL_RE.match(s)
                im = _INLINE_MOD_RE.match(s)
                if m:
                    if depth != len(inline_mods):
                        node_bail = True
                        break
                    if any(sk for _, _, sk in inline_mods):
                        pending_attrs.clear()
                        continue
                    attrs_blob = "\n".join(pending_attrs)
                    if _RUSTFMT_SKIP_RE.search(attrs_blob):
                        pending_attrs.clear()
                        continue
                    cur_dir = mod_dir
                    for _, dname, _ in inline_mods:
                        cur_dir = os.path.join(cur_dir, dname)
                    pm = _ATTR_PATH_RE.search(attrs_blob)
                    if pm:
                        rel_p = pm.group(1)
                        cands = [os.path.abspath(os.path.join(base_dir, rel_p))]
                        if cur_dir != base_dir:
                            cands.insert(0, os.path.abspath(os.path.join(cur_dir, rel_p)))
                        hit = next((c for c in cands if os.path.isfile(c)), None)
                        if hit:
                            children.append((hit, os.path.basename(hit) == "mod.rs"))
                        else:
                            node_bail = True
                            break
                    else:
                        name = m.group(1)
                        c1 = os.path.join(cur_dir, f"{name}.rs")
                        c2 = os.path.join(cur_dir, name, "mod.rs")
                        if os.path.isfile(c1):
                            children.append((c1, False))
                        elif os.path.isfile(c2):
                            children.append((c2, True))
                        elif cur_dir != base_dir:
                            node_bail = True
                            break
                elif im and depth == len(inline_mods):
                    attrs_blob = "\n".join(pending_attrs)
                    sk = bool(_RUSTFMT_SKIP_RE.search(attrs_blob))
                    pm = _ATTR_PATH_RE.search(attrs_blob)
                    dname = pm.group(1) if pm else im.group(1)
                    inline_mods.append((depth + 1, dname, sk))
                pending_attrs.clear()
            depth += line.count("{") - line.count("}")
            while inline_mods and depth < inline_mods[-1][0]:
                inline_mods.pop()
        if node_bail:
            rec_files.append(fpath)
        else:
            skip_files.append(fpath)
            stack.extend(children)
    return skip_files, rec_files

def _rustfmt_supports_skip_children(bin_path: str) -> bool:
    if os.environ.get("CMUX_TUI_FMT_SPLIT_MODULES", "1") == "0":
        return False
    env = {**os.environ, "RUSTC_BOOTSTRAP": "1"}
    try:
        proc = subprocess.run(
            [bin_path, "--config", "unstable_features=true,skip_children=true", "--version"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return proc.returncode == 0 and proc.stdout.startswith("rustfmt ")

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
                workspace_targets.append((ed, os.path.realpath(src)))
        if not can_parallel_all:
            break

if can_parallel_all:
    by_key: dict[tuple[str, str], set[str]] = {}
    skip_by_key: dict[tuple[str, str], set[str]] = {}
    try:
        split_min = int(os.environ.get("CMUX_TUI_FMT_SPLIT_MIN_FILES", "24"))
    except ValueError:
        split_min = 24
    split_min = max(2, split_min)

    unique_targets = sorted({(ed, config_dir_for(src), src) for ed, src in workspace_targets})
    ignore_by_cfg = {cfg: config_has_ignore(cfg) for _, cfg, _ in unique_targets}
    def _has_mod_decl(path: str) -> bool:
        try:
            text = open(path, encoding="utf-8").read()
        except OSError:
            return False
        return "mod " in text or "mod\t" in text or "mod\n" in text
    candidates = [item for item in unique_targets if not ignore_by_cfg[item[1]] and _has_mod_decl(item[2])]
    can_split = bool(candidates) and _rustfmt_supports_skip_children(rustfmt_bin)
    cand_set = set(candidates) if can_split else set()
    to_expand = [item for item in unique_targets if item in cand_set]
    unsplit = [item for item in unique_targets if item not in cand_set]
    for ed, cfg_dir, src in unsplit:
        by_key.setdefault((ed, cfg_dir), set()).add(src)

    if to_expand:
        walk_workers = min(max_workers, len(to_expand))
        if walk_workers <= 1:
            walked = [_expand_target_root(src) for _, _, src in to_expand]
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=walk_workers) as pool:
                walked = list(pool.map(lambda it: _expand_target_root(it[2]), to_expand))
        for (ed, cfg_dir, src), (sf, rf) in zip(to_expand, walked):
            if len(sf) + len(rf) >= split_min and sf:
                for f in sf:
                    skip_by_key.setdefault((ed, config_dir_for(f)), set()).add(f)
                for f in rf:
                    by_key.setdefault((ed, config_dir_for(f)), set()).add(f)
            else:
                by_key.setdefault((ed, cfg_dir), set()).add(src)

    for _, ed, files in matched:
        for f in files:
            abs_f = os.path.realpath(f)
            by_key.setdefault((ed, config_dir_for(abs_f)), set()).add(abs_f)

    # Any file scheduled for recursive formatting must not also run under skip_children.
    for key in list(skip_by_key):
        if key in by_key:
            skip_by_key[key] -= by_key[key]

    skip_env = {**os.environ, "RUSTC_BOOTSTRAP": "1"}
    commands: list[tuple[list[str], dict[str, str] | None]] = []
    for (ed, _cfg_dir), paths in sorted(skip_by_key.items()):
        ordered = sorted(paths)
        for i in range(0, len(ordered), 96):
            commands.append((
                [
                    rustfmt_bin,
                    "--config",
                    "unstable_features=true,skip_children=true",
                    "--edition",
                    ed,
                    *extra_args,
                    *ordered[i : i + 96],
                ],
                skip_env,
            ))
    chunk_size = 16
    for (ed, _cfg_dir), paths in sorted(by_key.items()):
        ordered = sorted(paths)
        for i in range(0, len(ordered), chunk_size):
            commands.append(([rustfmt_bin, "--edition", ed, *extra_args, *ordered[i : i + chunk_size]], None))

    def run_one(item: tuple[list[str], dict[str, str] | None]) -> tuple[int, str, str]:
        cmd, env = item
        proc = subprocess.run(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return proc.returncode, proc.stdout, proc.stderr

    rc = 0
    workers = min(max_workers, len(commands))
    if workers <= 1:
        results = [run_one(item) for item in commands]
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

commands_fb = []
if use_direct_rustfmt:
    by_edition: dict[str, list[str]] = {}
    for _, ed, files in matched:
        by_edition.setdefault(ed, []).extend(files)
    chunk_size = 64
    for ed in sorted(by_edition):
        all_files = by_edition[ed]
        for i in range(0, len(all_files), chunk_size):
            chunk = all_files[i : i + chunk_size]
            commands_fb.append([rustfmt_bin, "--edition", ed, *extra_args, *chunk])
else:
    for pkg, _, files in matched:
        commands_fb.append(["cargo", "fmt", "-p", pkg, *extra_args, "--", *files])

def run_one_fb(cmd: list[str]) -> tuple[int, str, str]:
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return proc.returncode, proc.stdout, proc.stderr

rc = 0
if commands_fb:
    workers = min(max_workers, len(commands_fb))
    if workers <= 1:
        results = [run_one_fb(cmd) for cmd in commands_fb]
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            results = list(pool.map(run_one_fb, commands_fb))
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
