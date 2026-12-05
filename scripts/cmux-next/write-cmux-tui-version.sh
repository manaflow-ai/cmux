#!/usr/bin/env bash
# Rewrites <app>/Contents/Resources/bin/cmux-tui.version after a release or
# nightly job replaced the arm64 client the Xcode "Bundle cmux-tui" phase
# bundled with a universal client from an attested commit manifest
# (scripts/install-cmux-tui-client.sh). Same keys as bundle-cmux-tui.sh.
# Release and nightly jobs pass the commit that published their tree and the
# tree key (mode=tree); without a key it records the commit as mode=pin.
# It also rewrites bin/daemon-capabilities.json from that client
# (write-daemon-capabilities.sh). Not required: a nightly ships the newest
# published tree, which can predate `capabilities`; then the bundle has none.
# Refreshes acpmux.version from this final client too: the root compile may
# have recorded another checkout or companion ref before this client arrived.
#
# CMUX_TUI_TREE_FROM ("<commit> <commits> <hours>", nightly.yml's tree_from): the app's own commit's tree
# was not published, so it bundles this older commit's tree (older-tree-for-tip.sh); recorded as tree_from=.
#
# Usage: write-cmux-tui-version.sh <app> <commit> [<tree-key>]
set -euo pipefail
app="${1:?usage: write-cmux-tui-version.sh <app> <commit>}"
commit="${2:?usage: write-cmux-tui-version.sh <app> <commit>}"
key="${3:-}"
bin="$app/Contents/Resources/bin/cmux-tui"
[[ -x "$bin" ]] || { echo "error: $bin is missing" >&2; exit 1; }
version_line="$("$bin" --version 2>/dev/null | head -n 1 || true)"
[[ "$version_line" == *"$commit"* ]] || {
  echo "error: $bin reports '$version_line', not commit $commit" >&2
  exit 1
}
{
  if [[ -n "$key" ]]; then printf 'mode=tree\n'; else printf 'mode=pin\n'; fi
  printf 'key=%s\n' "$key"
  printf 'commit=%s\n' "$commit"
  printf 'source=release-manifest\n'
  printf 'sha256=%s\n' "$(shasum -a 256 "$bin" | awk '{print $1}')"
  printf 'run=\n'
  printf 'url=https://files.cmux.com/cmux-tui/%s/manifest.json\n' "$commit"
  printf 'version=%s\n' "$version_line"
  [[ -z "${CMUX_TUI_TREE_FROM:-}" ]] || printf 'tree_from=%s\n' "$CMUX_TUI_TREE_FROM"
} > "$bin.version"
echo "cmux-tui.version: $commit${key:+ (tree $key)} ($(lipo -archs "$bin"))"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/lib/acpmux-alias.sh"
# The final manifest, not the compile-time CMUX_NEXT_ACPMUX_BIN.ref, owns this
# metadata. Keep the bridge untouched and repair the alias before probing it.
cmux_write_acpmux_alias "$app/Contents/Resources/bin" "$commit"
"$script_dir/write-daemon-capabilities.sh" "$app/Contents/Resources/bin"
