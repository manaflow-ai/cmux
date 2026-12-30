#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/strip-release-bundle.sh <path-to-cmux.app>

Strips cmux-owned Release Mach-O binaries before codesigning: executables fully,
plug-ins and libraries down to their global symbols. Compiled .strings tables
under Contents/Resources become binary property lists.
The dSYM UUID is preserved, so Sentry symbol upload continues to match crashes.
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  usage
  exit 0
fi

if [ "$#" -ne 1 ]; then
  usage >&2
  exit 2
fi

APP_PATH="$1"
if [ ! -d "$APP_PATH/Contents" ]; then
  echo "error: app bundle not found: $APP_PATH" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# cmux NEXT's code is Contents/Frameworks/CmuxNextApp.framework behind a stub
# Contents/MacOS/cmux (Packages/macOS/CmuxNext/Package.swift, CMUX-629); a live
# code build links it into the executable. That image exports only the stub's
# entry point (the static executable: nothing, -no_exported_symbols), so the
# strip below removes every function name. Keep them in
# Resources/cmux-symbols.bin first: hang records and exception traces name app
# frames through it.
APP_CODE="$APP_PATH/Contents/MacOS/cmux"
for candidate in \
  "$APP_PATH/Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp" \
  "$APP_PATH/Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp"; do
  if [ -f "$candidate" ] && [ ! -L "$candidate" ]; then
    APP_CODE="$candidate"
    break
  fi
done
# Xcode has already stripped the framework's Swift names while building it
# (STRIP_SWIFT_SYMBOLS: `strip -D -S -T` after GenerateDSYMFile), so the map
# takes its names from the dSYM beside the app (the same UUID; the writer
# ignores another build's): nightly 4611085251001 mapped 388,720 functions,
# none Swift, from the framework, and 1,047,237 (658,523 Swift) from its dSYM.
# CMUX_APP_DSYM names another dSYM binary.
APP_DSYM="${CMUX_APP_DSYM:-}"
if [ -z "$APP_DSYM" ]; then
  app_code_name="${APP_CODE##*/}"
  app_parent="${APP_PATH%/*}"
  if [ "$app_parent" = "$APP_PATH" ]; then
    app_parent="."
  fi
  case "$APP_CODE" in
    */CmuxNextApp.framework/*) APP_DSYM="${app_parent}/CmuxNextApp.framework.dSYM/Contents/Resources/DWARF/${app_code_name}" ;;
    *) APP_DSYM="$APP_PATH.dSYM/Contents/Resources/DWARF/${app_code_name}" ;;
  esac
fi
if [ -f "$APP_CODE" ]; then
  python3 -I "$SCRIPT_DIR/write-app-symbol-map.py" \
    --names-from "$APP_DSYM" "$APP_CODE" "$APP_PATH/Contents/Resources/cmux-symbols.bin"
fi
# bin/cmux is the Rust cmux-tui binary (cmux-tui, its host and acpmux). Its
# release build leaves every Rust function global (thin LTO, cmux#43411), so
# -S -x kept 62,017 names: 6.9 MB of 143.4 MB (nightly 4413904924501). Keep
# them in Resources/cmux-tui-symbols.bin, 0.8 MB, then strip fully: its panic
# logs and crash sidecars name frames through the map (cmux-panic-log), and
# its macOS crash reports go to Sentry as image offsets, which the binary's
# cmux-tui.dSYM (same UUID) resolves to functions and lines: the tree build
# uploads it (cmux-tui-artifacts.yml sentry-dsyms), the fast nightly client too.
# --reader: a nightly can bundle a fallback tree's client that predates the
# CMXSYM2 map format (app-bundle-cmux-tui-client.sh); its map is then CMXSYM1.
if [ -f "$APP_PATH/Contents/Resources/bin/cmux" ] && [ ! -L "$APP_PATH/Contents/Resources/bin/cmux" ]; then
  python3 -I "$SCRIPT_DIR/write-app-symbol-map.py" \
    --reader "$APP_PATH/Contents/Resources/bin/cmux" "$APP_PATH/Contents/Resources/bin/cmux" "$APP_PATH/Contents/Resources/cmux-tui-symbols.bin"
fi

# Unified discovery + Mach-O 4-byte magic check + parallel strip + LC_ATOM_INFO
# removal + parallel .strings binary plist conversion in one python3 -I process.
# Replaces 9 find + 5 sort -z + N*(file + grep) + 2 extra Python invocations.
exec python3 -I - "$APP_PATH" "$APP_CODE" "$SCRIPT_DIR" "${CMUX_FILE_TOOL:-}" "${CMUX_STRIP_TOOL:-strip}" "${CMUX_STRIP_TOOL:+1}" "${CMUX_STRIP_JOBS:-}" <<'PY'
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import fnmatch
import importlib.util
import os
import plistlib
import subprocess
import sys
import tempfile

app_path, app_code, script_dir, file_tool_override, strip_tool, strip_overridden, jobs_env = sys.argv[1:8]

MACHO_MAGICS = frozenset({
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64
    b"\xce\xfa\xed\xfe",  # MH_MAGIC
    b"\xfe\xed\xfa\xcf",  # MH_CIGAM_64
    b"\xfe\xed\xfa\xce",  # MH_CIGAM
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC
    b"\xbe\xba\xfe\xca",  # FAT_CIGAM
    b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
    b"\xbf\xba\xfe\xca",  # FAT_CIGAM_64
})


def is_macho(path: str) -> bool:
    if file_tool_override:
        res = subprocess.run([file_tool_override, path], capture_output=True, text=True)
        return res.returncode == 0 and "Mach-O" in res.stdout
    try:
        with open(path, "rb") as fh:
            return fh.read(4) in MACHO_MAGICS
    except OSError:
        return False


def is_strippable_file(path: str, require_exec: bool = True) -> bool:
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    if require_exec and not os.access(path, os.X_OK):
        return False
    return is_macho(path)


def scandir_files(base: str, max_depth: int | None, pattern: str | None = None) -> list[str]:
    """Recursive os.scandir returning sorted non-symlink regular files matching fnmatch pattern."""
    if not os.path.isdir(base):
        return []
    found: list[str] = []
    stack: list[tuple[str, int]] = [(base, 1)]
    while stack:
        cur, depth = stack.pop()
        try:
            with os.scandir(cur) as it:
                entries = list(it)
        except OSError:
            continue
        for entry in entries:
            if entry.is_symlink():
                continue
            try:
                if entry.is_dir(follow_symlinks=False):
                    if max_depth is None or depth < max_depth:
                        stack.append((entry.path, depth + 1))
                elif entry.is_file(follow_symlinks=False):
                    if pattern is None or fnmatch.fnmatchcase(entry.path, pattern):
                        found.append(entry.path)
            except OSError:
                continue
    found.sort()
    return found


# Collect (path, mode, label) strip jobs in deterministic order.
# mode: "full" -> [strip_tool, path]; "keep_globals" -> [strip_tool, "-S", "-x", path]
jobs: list[tuple[str, str, str]] = []


def add_if_macho(path: str, mode: str = "keep_globals", require_exec: bool = True, label: str = "stripping release binary") -> None:
    if is_strippable_file(path, require_exec=require_exec):
        jobs.append((path, mode, label))


contents = os.path.join(app_path, "Contents")
main_exe = os.path.join(contents, "MacOS", "cmux")
add_if_macho(main_exe, mode="full")
if app_code != main_exe:
    add_if_macho(app_code, mode="keep_globals")

full_bin_paths = {
    os.path.join(contents, "Resources", "bin", name)
    for name in ("cmux", "cmux-diff-sidecar", "cmux-holder", "cmux-launch-preread")
}
for name in ("cmux", "cmux-diff-sidecar", "cmux-holder", "cmux-launch-preread"):
    add_if_macho(os.path.join(contents, "Resources", "bin", name), mode="full")

for helper_dir in ("bin", "libexec"):
    for path in scandir_files(os.path.join(contents, "Resources", helper_dir), max_depth=1):
        if path in full_bin_paths:
            continue
        add_if_macho(path, mode="keep_globals")

ssh_dir = os.path.join(contents, "Resources", "bin", "cmux-tui-ssh")
for path in scandir_files(ssh_dir, max_depth=1):
    if fnmatch.fnmatchcase(os.path.basename(path), "cmux-tui-*-apple-darwin"):
        add_if_macho(path, mode="keep_globals", require_exec=False, label="stripping cmux-tui SSH payload")

for path in scandir_files(os.path.join(contents, "PlugIns"), max_depth=None, pattern="*/Contents/MacOS/*"):
    add_if_macho(path, mode="keep_globals")

frameworks_dir = os.path.join(contents, "Frameworks")
atom_targets: list[str] = []
if os.path.isdir(frameworks_dir):
    atom_script = os.path.join(script_dir, "find-atom-info-macho.py")
    spec = importlib.util.spec_from_file_location("_find_atom_info_macho", atom_script)
    assert spec is not None and spec.loader is not None
    atom_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(atom_mod)
    atom_targets = atom_mod.iter_atom_info_macho(frameworks_dir)
    atom_target_set = set(atom_targets)
    for path in scandir_files(frameworks_dir, max_depth=1):
        if fnmatch.fnmatchcase(os.path.basename(path), "libcmux_*.dylib"):
            add_if_macho(path, mode="keep_globals")
    add_if_macho(
        os.path.join(frameworks_dir, "MediaRemoteAdapter.framework", "Versions", "A", "MediaRemoteAdapter"),
        mode="keep_globals",
    )
    # Sentry.framework may arrive without LC_ATOM_INFO (pre-stripped mergeable
    # metadata or non-mergeable build) while still carrying ~525 KiB/arch of
    # non-global local symbols. Strip it with -S -x unless the LC_ATOM_INFO pass
    # below already handles it in a single pass.
    for sentry_bin in (
        os.path.join(frameworks_dir, "Sentry.framework", "Versions", "A", "Sentry"),
        os.path.join(frameworks_dir, "Sentry.framework", "Sentry"),
    ):
        if os.path.isfile(sentry_bin) and not os.path.islink(sentry_bin):
            if sentry_bin not in atom_target_set:
                add_if_macho(sentry_bin, mode="keep_globals_nocodesig")
            break
    for path in scandir_files(frameworks_dir, max_depth=4, pattern="*/cmux Helper*.app/Contents/MacOS/*"):
        add_if_macho(path, mode="keep_globals")

helpers_dir = os.path.join(contents, "Helpers")
if os.path.isdir(helpers_dir):
    for path in scandir_files(helpers_dir, max_depth=7, pattern="*/cmux-remote-browser-host*.app/Contents/MacOS/*"):
        if "/Contents/Frameworks/" in path:
            add_if_macho(path, mode="keep_globals")
        else:
            add_if_macho(path, mode="full")

library_dir = os.path.join(contents, "Library")
if os.path.isdir(library_dir):
    for path in scandir_files(library_dir, max_depth=4, pattern="*/Contents/Library/* Helper.app/Contents/MacOS/cmux-screen-sharing"):
        add_if_macho(path, mode="full")
add_if_macho(os.path.join(library_dir, "RemoteLayerSample", "cmux-remote-layer-sample"), mode="full")

for path in scandir_files(os.path.join(library_dir, "SystemExtensions"), max_depth=None, pattern="*/Contents/MacOS/*"):
    add_if_macho(path, mode="keep_globals")


def run_strip_job(item: tuple[str, str, str]) -> str:
    path, mode, label = item
    if mode == "full":
        cmd = [strip_tool, path]
    elif mode == "keep_globals_nocodesig":
        cmd = [strip_tool, "-S", "-x", "-no_code_signature_warning", path]
    else:
        cmd = [strip_tool, "-S", "-x", path]
    subprocess.run(cmd, check=True)
    return f"{label}: {path}"


# Parallelize real Apple `strip` across independent binaries; stay sequential when
# CMUX_STRIP_TOOL is overridden by a test stub that appends to an unguarded log.
if jobs_env:
    strip_workers = max(1, int(jobs_env))
elif strip_overridden:
    strip_workers = 1
else:
    strip_workers = min(8, os.cpu_count() or 4)

if strip_workers > 1 and len(jobs) > 1:
    with ThreadPoolExecutor(max_workers=strip_workers) as pool:
        for line in pool.map(run_strip_job, jobs):
            print(line)
else:
    for item in jobs:
        print(run_strip_job(item))

# Mergeable frameworks (Sentry.framework) carry LC_ATOM_INFO, data that only a
# static link into another image reads, never dyld. Remove it, debug stabs (-S),
# and non-global local symbols (-x) while keeping all global exports and LC_UUID.
for binary in atom_targets:
    print(f"removing LC_ATOM_INFO: {binary}")
    subprocess.run([strip_tool, "-S", "-x", "-no_atom_info", "-no_code_signature_warning", binary], check=True)

# Compiled String Catalogs ship as binary property lists (os.scandir + parallel conversion).
resources_dir = os.path.join(contents, "Resources")
_NESTED_BUNDLE_EXTS = (".app", ".appex", ".framework", ".plugin", ".xpc")


def table_of(data: bytes):
    """The XML property list in data, or None (binary, old-style text, unreadable)."""
    if data.startswith(b"bplist"):
        return None
    try:
        return plistlib.loads(data, fmt=plistlib.FMT_XML)
    except Exception:
        pass
    if data[:2] not in (b"\xff\xfe", b"\xfe\xff"):
        return None
    try:
        return plistlib.loads(data.decode("utf-16").encode("utf-8"), fmt=plistlib.FMT_XML)
    except Exception:
        return None


def convert_strings_file(path: str) -> tuple[int, int, int, str | None]:
    with open(path, "rb") as f:
        data = f.read()
    table = table_of(data)
    if table is None:
        text = data.lstrip(b"\xef\xbb\xbf\xff\xfe").replace(b"\x00", b"").lstrip()
        if text.startswith((b"<?xml", b"<!DOCTYPE", b"<plist")):
            return (0, 0, 0, f"warning: kept unreadable XML strings table as is: {path}")
        return (0, 0, 0, None)
    binary = plistlib.dumps(table, fmt=plistlib.FMT_BINARY)
    dirpath = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(dir=dirpath, prefix=".strings-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(binary)
        os.chmod(tmp, os.stat(path).st_mode & 0o7777)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return (1, len(data), len(binary), None)


strings_paths: list[str] = []
if os.path.isdir(resources_dir):
    stack_r = [resources_dir]
    while stack_r:
        cur = stack_r.pop()
        try:
            with os.scandir(cur) as it:
                entries = list(it)
        except OSError:
            continue
        for entry in entries:
            if entry.is_symlink():
                continue
            try:
                if entry.is_dir(follow_symlinks=False):
                    if not entry.name.endswith(_NESTED_BUNDLE_EXTS):
                        stack_r.append(entry.path)
                elif entry.name.endswith(".strings") and entry.is_file(follow_symlinks=False):
                    strings_paths.append(entry.path)
            except OSError:
                continue

count = before = after = 0
if strings_paths:
    strings_workers = min(8, os.cpu_count() or 4)
    if strings_workers > 1 and len(strings_paths) > 4:
        with ThreadPoolExecutor(max_workers=strings_workers) as pool:
            results = list(pool.map(convert_strings_file, strings_paths))
    else:
        results = [convert_strings_file(p) for p in strings_paths]
    for c, b, a, warn in results:
        if warn:
            print(warn, file=sys.stderr)
        count += c
        before += b
        after += a

if count:
    print(f"binary strings tables: {count} files, {before / 1048576:.2f} -> {after / 1048576:.2f} MiB")
PY
