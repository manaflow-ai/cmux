#!/usr/bin/env bash
# Xcode "Bundle acpmux" phase for cmux-next. The binary is built by CI or
# supplied from the commit-addressed fleet cache. This phase only copies it into
# the app, so an ordinary local Xcode build never starts a Cargo build.
set -euo pipefail

repo_root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
dest_dir="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/bin"
dest="$dest_dir/acpmux"

# cmux-tui is the canonical multi-call binary. bundle-cmux-tui.sh installs it
# at bin/cmux and creates both bin/cmux-tui and bin/acpmux as relative aliases.
# Do not copy the separately cached acpmux component here: that replaces the
# relocatable alias and violates the bundle contract.
mkdir -p "$dest_dir"
if [[ "$(readlink "$dest" 2>/dev/null || true)" != cmux ]]; then
  rm -rf "$dest"
  ln -s cmux "$dest"
fi

source_kind="$(awk -F= '$1 == "source" { print $2; exit }' "$dest_dir/cmux-tui.version" 2>/dev/null || true)"
commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$dest_dir/cmux-tui.version" 2>/dev/null || true)"
[[ -n "$source_kind" ]] || source_kind="alias"
[[ -n "$commit" ]] || commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
src="${CMUX_NEXT_ACPMUX_BIN:-}"
if [[ -n "$src" && -f "$src.ref" ]]; then
  commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$src.ref" 2>/dev/null || true)"
  source_kind="$(awk -F= '$1 == "source" { print $2; exit }' "$src.ref" 2>/dev/null || true)"
  [[ -n "$source_kind" ]] || source_kind="alias"
fi
version_file="$dest_dir/acpmux.version"
version_text="commit=$commit
source=$source_kind
mode=alias-to-cmux"
if [[ ! -f "$version_file" || -L "$version_file" || "$(cat "$version_file" 2>/dev/null || true)" != "$version_text" ]]; then
  rm -f "$version_file"
  printf '%s\n' "$version_text" > "$version_file"
fi
echo "bundled acpmux as relative alias to bin/cmux (${commit:-unknown})"

# The Cloud v2 bridge goes beside the daemon as bin/cmux-cloud-v2-bridge: the daemon offers
# Cloud only when it finds that sibling of its own executable (cmux-tui acpmux
# config/discover.rs). It is its own build, not part of cmux-tui's:
# CMUX_NEXT_CLOUD_V2_BRIDGE_BIN names one to bundle, else the one
# scripts/cmux-next/build-cloud-v2-bridge.sh built from this checkout (every app build path
# runs it with the web bundles; built here when bun is on this phase's PATH). A build with
# neither bundles none, removes one left by another build, and says so: that app has no Cloud.
# CMUX_NEXT_CLOUD_V2_BRIDGE_REQUIRED=1 makes that an error.
bridge_dest="$dest_dir/cmux-cloud-v2-bridge"
bridge_build="$repo_root/scripts/cmux-next/build-cloud-v2-bridge.sh"
bridge_src="${CMUX_NEXT_CLOUD_V2_BRIDGE_BIN:-}"
if [[ -n "$bridge_src" && ! -f "$bridge_src" ]]; then
  echo "error: CMUX_NEXT_CLOUD_V2_BRIDGE_BIN $bridge_src does not exist" >&2
  exit 1
fi
if [[ -z "$bridge_src" && -x "$bridge_build" ]]; then
  if "$bridge_build" --verify >/dev/null 2>&1 || { command -v bun >/dev/null 2>&1 && "$bridge_build"; }; then
    bridge_src="$("$bridge_build" --path)"
  fi
fi
if [[ -n "$bridge_src" ]]; then
  if ! { [[ -x "$bridge_dest" ]] && cmp -s "$bridge_src" "$bridge_dest"; }; then
    # Remove first, like cmux-tui: an in-place overwrite breaks the signature.
    rm -f "$bridge_dest"
    cp "$bridge_src" "$bridge_dest"
    chmod 755 "$bridge_dest"
  fi
  echo "bundled cmux-cloud-v2-bridge from $bridge_src"
else
  rm -f "$bridge_dest"
  if [[ "${CMUX_NEXT_CLOUD_V2_BRIDGE_REQUIRED:-0}" == 1 ]]; then
    echo "error: no Cloud v2 bridge to bundle; run scripts/cmux-next/build-cloud-v2-bridge.sh (needs bun)" >&2
    exit 1
  fi
  echo "warning: no Cloud v2 bridge to bundle (run scripts/cmux-next/build-cloud-v2-bridge.sh); this app offers no Cloud"
fi
