#!/usr/bin/env bash
# Xcode "Bundle CLI resources" phase of the cmux-next target: copies the
# helper scripts in Resources/bin (profiling helpers) into
# <app>/Contents/Resources/bin, beside the `cmux` binary that
# bundle-cmux-tui.sh installs. The CLI itself is the cmux-tui binary
# (plans/cmux-next/cli.md).
set -euo pipefail

bin="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/bin"
dest="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
src="${SRCROOT:?}"

mkdir -p "$bin"
# Track files owned by this phase and remove any obsolete ones at the end so
# deleting or renaming a helper cannot leave an obsolete executable in a
# reused DerivedData bundle, while preserving mtimes of unchanged files.
# The cmux-tui outputs are owned by another phase.
owned_bins=(
  cmux-code-mode-mcp cmux-code-mode-run start-cmux-profiling submit-cmux-profile
  cmux-code-mode-runner cmux-code-mode-sandbox cmux-code-mode-unpack cmux-dev-shim-install
  cmux-code-mode-macos-profile
  cmux-open-url open xdg-open
)
installed_bins=" "
sync_file_if_changed() {
  local s="$1" d="$2"
  if [[ -f "$d" && ! -L "$d" ]] &&
    { [[ -x "$s" && -x "$d" ]] || [[ ! -x "$s" && ! -x "$d" ]]; } &&
    cmp -s "$s" "$d"; then
    return 0
  fi
  rm -f "$d"
  rsync -a "$s" "$d"
}
install_exec_if_changed() {
  local s="$1" d="$2"
  if [[ -f "$d" && ! -L "$d" && -x "$d" ]] && cmp -s "$s" "$d"; then
    return 0
  fi
  rm -f "$d"
  install -m 755 "$s" "$d"
}
# Provider executables (codex, claude, ...) are rejected by the "Reject
# Bundled Provider Binaries" phase, never copied from here.
for file in "$src/Resources/bin/"*; do
  [[ -f "$file" ]] || continue
  base="${file##*/}"
  sync_file_if_changed "$file" "$bin/$base"
  installed_bins="${installed_bins}${base} "
done

# Bun code-mode resources stay beside the CLI so `cmux run` can locate the
# runner from current_exe without relying on PATH. They are staged here and
# shipped as one xz tar, Resources/code-mode.tar.xz (3.5 MB in 54 files, about
# 0.3 MB packed; CMUX-570): bin/cmux-code-mode-unpack unpacks it into the
# user's cache on the first `cmux run` or code-mode MCP start.
compact_json="$src/scripts/cmux-next/compact-json.py"
pack_code_mode="$src/scripts/cmux-next/pack-code-mode.py"
code_mode_cache=""
if [[ -n "${TARGET_TEMP_DIR:-}" ]]; then
  # Single-process code-mode cache key: replaces ~12 find/sort/xargs/shasum/awk
  # forks on every warm incremental build with one python3 -I pass.
  code_mode_key="$(
    python3 -I - "${BASH_SOURCE[0]}" "$src" <<'PY'
import hashlib
import os
import sys

script_path, src = sys.argv[1], sys.argv[2]


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


h = hashlib.sha256()
h.update(f"v2\nscript {sha_file(script_path)}\n".encode())
fixed = (
    "scripts/cmux-next/compact-json.py",
    "scripts/cmux-next/pack-code-mode.py",
    "cmux-tui/spec/resource-operations-v2.json",
    "backend/catalog/cloud-operations.json",
    "backend/catalog/cloud-relay-operations.json",
)
for rel in fixed:
    h.update(f"{sha_file(os.path.join(src, rel))}  {rel}\n".encode())

ts_root = os.path.join(src, "cmux-tui", "bindings", "typescript")
ts_files = []
for top in ("src", "code-mode"):
    top_path = os.path.join(ts_root, top)
    if not os.path.isdir(top_path):
        continue
    stack = [(top, top_path)]
    while stack:
        rel_dir, abs_dir = stack.pop()
        with os.scandir(abs_dir) as it:
            for entry in it:
                rel = f"{rel_dir}/{entry.name}"
                if entry.is_dir(follow_symlinks=False):
                    stack.append((rel, entry.path))
                elif entry.is_file(follow_symlinks=False) and not entry.name.endswith(".test.mjs"):
                    ts_files.append((rel, entry.path))
ts_files.sort()
for rel, full_path in ts_files:
    h.update(f"{sha_file(full_path)}  {rel}\n".encode("utf-8", "surrogateescape"))
print(h.hexdigest())
PY
  )"
  code_mode_cache_dir="$TARGET_TEMP_DIR/code-mode-cache"
  code_mode_cache="$code_mode_cache_dir/code-mode-$code_mode_key.tar.xz"
fi

if [[ -n "$code_mode_cache" && ! -L "$code_mode_cache" && -s "$code_mode_cache" ]]; then
  if ! cmp -s "$code_mode_cache" "$dest/code-mode.tar.xz" 2>/dev/null; then
    cp -c "$code_mode_cache" "$dest/code-mode.tar.xz" 2>/dev/null || cp "$code_mode_cache" "$dest/code-mode.tar.xz"
  fi
else
  stage="${TARGET_TEMP_DIR:-${TMPDIR:-/tmp}}/cmux-code-mode-stage.$$"
  rm -rf "$stage"
  trap 'rm -rf "$stage"' EXIT
  code_mode="$stage/code-mode"
  mkdir -p "$code_mode/sdk"
  rsync -a --delete "$src/cmux-tui/bindings/typescript/src/" "$code_mode/sdk/src/"
  rsync -a --delete "$src/cmux-tui/bindings/typescript/code-mode/" "$code_mode/sdk/code-mode/"
  cp "$src/cmux-tui/bindings/typescript/code-mode/mcp.mjs" "$code_mode/mcp.mjs"
  cp "$src/cmux-tui/bindings/typescript/code-mode/proxy.mjs" "$code_mode/sdk/code-mode/proxy.mjs"
  # Keep source catalogs reviewable, but ship compact JSON. Code mode parses these
  # catalogs during runner startup, so this removes whitespace without changing the
  # operation set or adding decompression work to the first request.
  python3 "$compact_json" "$src/cmux-tui/spec/resource-operations-v2.json" "$code_mode/resource-operations-v2.json"
  python3 "$compact_json" "$src/backend/catalog/cloud-operations.json" "$code_mode/cloud-operations.json"
  python3 "$compact_json" "$src/backend/catalog/cloud-relay-operations.json" "$code_mode/cloud-relay-operations.json"
  # The SDK's own tests are not run from the app.
  find "$code_mode" -name '*.test.mjs' -delete
  python3 "$pack_code_mode" "$code_mode" "$dest/code-mode.tar.xz"
  if [[ -n "$code_mode_cache" ]]; then
    mkdir -p "$code_mode_cache_dir"
    rm -f "$code_mode_cache_dir"/code-mode-*.tar.xz
    { cp -c "$dest/code-mode.tar.xz" "$code_mode_cache.tmp.$$" 2>/dev/null || cp "$dest/code-mode.tar.xz" "$code_mode_cache.tmp.$$"; } && mv -f "$code_mode_cache.tmp.$$" "$code_mode_cache"
  fi
fi
# An unpacked folder from an older build of this bundle would shadow the archive.
rm -rf "$dest/code-mode"
for helper in cmux-code-mode-runner cmux-code-mode-sandbox cmux-code-mode-unpack cmux-code-mode-macos-profile; do
  install_exec_if_changed "$src/scripts/cmux-next/$helper" "$bin/$helper"
  installed_bins="${installed_bins}${helper} "
done
# The managed dev shim, from its one source: tools that open this build
# refresh a user's managed `cmux` shim from it (plans/cmux-next/version-skew.md).
install_exec_if_changed "$src/scripts/lib/cmux-dev-shim-install" "$bin/cmux-dev-shim-install"
installed_bins="${installed_bins}cmux-dev-shim-install "
# The URL opener a terminal's BROWSER names and its `open` / `xdg-open` shims
# (BundledCLIEnvironment, TerminalLinkOpener). Only this app's bin dir, which
# only its terminals put on PATH: never Resources/bin, which classic shares.
for shim in cmux-open-url open xdg-open; do
  install_exec_if_changed "$src/scripts/cmux-next/url-open/$shim" "$bin/$shim"
  installed_bins="${installed_bins}${shim} "
done
for name in "${owned_bins[@]}"; do
  case "$installed_bins" in
    *" $name "*) ;;
    *) rm -f "$bin/$name" ;;
  esac
done

# Rust and Zig standard library notices for every bundled binary that links
# them (cmux-tui/build-support/notices/toolchains; check_bundle_notices.py
# rust-std and zig-std). Fails when a stored text does not match its sha256.
python3 "$src/cmux-tui/build-support/notices/toolchains/toolchain_notices.py" install --resources "$dest"

echo "bundled CLI resources into $dest"
