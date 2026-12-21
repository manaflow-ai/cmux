#!/usr/bin/env bash
# Verify every Mach-O load command in a macOS app resolves inside the bundle or
# to an operating-system path that Gatekeeper may provide.
set -euo pipefail

if [[ "$#" -ne 1 ]]; then
  echo "usage: $0 <app-bundle>" >&2
  exit 2
fi

APP_PATH="$1"
if [[ ! -d "$APP_PATH/Contents" ]]; then
  echo "error: app bundle not found at $APP_PATH" >&2
  exit 1
fi

APP_ROOT="$(cd "$APP_PATH" && pwd -P)"
OTOOL_TOOL="${OTOOL_TOOL:-/usr/bin/otool}"
FILE_TOOL_EXPLICIT=0
if [[ -n "${FILE_TOOL:-}" ]]; then
  FILE_TOOL_EXPLICIT=1
else
  FILE_TOOL="/usr/bin/file"
fi
if [[ ! -x "$OTOOL_TOOL" ]]; then
  echo "error: otool tool not found or not executable: $OTOOL_TOOL" >&2
  exit 1
fi
if [[ ! -x "$FILE_TOOL" ]]; then
  echo "error: file tool not found or not executable: $FILE_TOOL" >&2
  exit 1
fi

PYTHON_TOOL="${PYTHON_TOOL:-/usr/bin/python3}"
if [[ ! -x "$PYTHON_TOOL" ]]; then
  PYTHON_TOOL="$(command -v python3 || true)"
fi
if [[ -z "$PYTHON_TOOL" || ! -x "$PYTHON_TOOL" ]]; then
  echo "error: python3 not found or not executable" >&2
  exit 1
fi

# otool reads "name(member)" as an archive member, so a path with parentheses
# (CEF's "<app> Helper (GPU).app" helpers) is inspected through a plain alias.
OTOOL_ALIAS_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-load-commands.XXXXXX")"
trap 'rm -rf "$OTOOL_ALIAS_DIR"' EXIT

"$PYTHON_TOOL" - "$APP_PATH" "$APP_ROOT" "$OTOOL_TOOL" "$FILE_TOOL" "$FILE_TOOL_EXPLICIT" "$OTOOL_ALIAS_DIR" <<'PY'
import concurrent.futures
import os
import re
import subprocess
import sys

app_path, app_root, otool_tool, file_tool, file_tool_explicit, alias_dir = sys.argv[1:]
explicit_file_tool = file_tool_explicit == "1"

MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf",
    b"\xbf\xba\xfe\xca",
}
CHECKED_CMDS = {
    "LC_RPATH",
    "LC_LOAD_DYLIB",
    "LC_LOAD_WEAK_DYLIB",
    "LC_REEXPORT_DYLIB",
    "LC_LOAD_UPWARD_DYLIB",
}
VALUE_RE = re.compile(r"^\s+(?:path|name)\s+(.*?)(?:\s+\(offset \d+\).*)?$")
DISALLOWED_SYSTEM_TOKENS = (".xctoolchain", "MetalToolchain", "/System/Library/AssetsV2/")


def has_macho_magic(path):
    try:
        with open(path, "rb") as fh:
            return fh.read(4) in MACHO_MAGICS
    except OSError:
        return False


def file_is_macho_single(path):
    try:
        proc = subprocess.run([file_tool, "-b", path], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return False
    return "Mach-O" in (proc.stdout or "")


def confirm_macho_batch(paths):
    if not paths:
        return []
    confirmed = []
    chunk_size = 128
    for i in range(0, len(paths), chunk_size):
        chunk = paths[i : i + chunk_size]
        try:
            proc = subprocess.run([file_tool, "-b", "--", *chunk], capture_output=True, text=True, timeout=60)
            lines = (proc.stdout or "").splitlines()
        except (OSError, subprocess.SubprocessError):
            lines = []
        if len(lines) == len(chunk):
            for p, desc in zip(chunk, lines):
                if "Mach-O" in desc:
                    confirmed.append(p)
        else:
            for p in chunk:
                if file_is_macho_single(p):
                    confirmed.append(p)
    return confirmed


def relative_load_path_is_inside_bundle(binary, load_path):
    if load_path == "@loader_path" or load_path.startswith("@loader_path/"):
        base_dir = os.path.dirname(binary)
        suffix = load_path[len("@loader_path") :]
    elif load_path == "@executable_path" or load_path.startswith("@executable_path/"):
        base_dir = os.path.join(app_root, "Contents", "MacOS")
        suffix = load_path[len("@executable_path") :]
    else:
        return False
    candidate = os.path.abspath(os.path.join(base_dir, suffix.lstrip("/")))
    try:
        return os.path.commonpath((app_root, candidate)) == app_root
    except ValueError:
        return False


def is_allowed_load_path(binary, load_path):
    if load_path == "@rpath" or load_path.startswith("@rpath/"):
        return True
    if (
        load_path == "@loader_path"
        or load_path.startswith("@loader_path/")
        or load_path == "@executable_path"
        or load_path.startswith("@executable_path/")
    ):
        return relative_load_path_is_inside_bundle(binary, load_path)
    if load_path.startswith("@"):
        return False
    if ".." in load_path.split("/"):
        return False
    if any(tok in load_path for tok in DISALLOWED_SYSTEM_TOKENS):
        return False
    return (
        load_path == "/usr/lib"
        or load_path.startswith("/usr/lib/")
        or load_path == "/System"
        or load_path.startswith("/System/")
    )


def inspect_macho(item):
    idx, binary = item
    inspected = binary
    if "(" in binary or ")" in binary:
        inspected = os.path.join(alias_dir, f"macho-{idx}")
        os.symlink(binary, inspected)
    try:
        proc = subprocess.run(
            [otool_tool, "-arch", "all", "-l", inspected],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
        )
    except (OSError, subprocess.SubprocessError) as err:
        return (f"error: could not inspect Mach-O load commands: {binary}\n{err}",)
    if proc.returncode != 0:
        return (f"error: could not inspect Mach-O load commands: {binary}\n{(proc.stdout or '').rstrip()}",)
    command = ""
    for line in (proc.stdout or "").splitlines():
        stripped = line.lstrip()
        if stripped.startswith("cmd "):
            parts = stripped.split()
            command = parts[1] if len(parts) >= 2 else ""
            continue
        if command in CHECKED_CMDS:
            m = VALUE_RE.match(line)
            if m:
                load_path = m.group(1)
                if load_path and not is_allowed_load_path(binary, load_path):
                    return (
                        f"error: {binary} has {command} outside the app/system roots: {load_path}\n"
                        "  allowed absolute roots: /usr/lib, /System; bundle-internal paths must be @-relative",
                    )
                command = ""
    return None


all_files = []
for dirpath, _dirnames, filenames in os.walk(app_root, followlinks=False):
    for name in filenames:
        full = os.path.join(dirpath, name)
        if not os.path.islink(full) and os.path.isfile(full):
            all_files.append(full)
all_files.sort()

if explicit_file_tool:
    macho_files = [p for p in all_files if file_is_macho_single(p)]
else:
    magic_hits = [p for p in all_files if has_macho_magic(p)]
    macho_files = confirm_macho_batch(magic_hits)

if not macho_files:
    print(f"error: no Mach-O files found under {app_path}", file=sys.stderr)
    raise SystemExit(1)

max_workers = min(8, os.cpu_count() or 4, len(macho_files))
if max_workers <= 1:
    results = [inspect_macho(item) for item in enumerate(macho_files)]
else:
    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
        results = list(pool.map(inspect_macho, enumerate(macho_files)))

for err in results:
    if err is not None:
        print(err[0], file=sys.stderr)
        raise SystemExit(1)

print(f"PASS: Mach-O load commands are distribution-safe ({len(macho_files)} files): {app_path}")
PY
