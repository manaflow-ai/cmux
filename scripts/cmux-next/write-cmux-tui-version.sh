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
#
# CMUX_TUI_TREE_FROM ("<commit> <commits> <hours>", nightly.yml's tree_from): the app's own commit's tree
# was not published, so it bundles this older commit's tree (older-tree-for-tip.sh); recorded as tree_from=.
#
# Usage: write-cmux-tui-version.sh <app> <commit> [<tree-key> [<manifest-name> [<verified-arm> <verified-intel>]]]
set -euo pipefail
app="${1:?usage: write-cmux-tui-version.sh <app> <commit>}"
commit="${2:?usage: write-cmux-tui-version.sh <app> <commit>}"
key="${3:-}"
manifest_name="${4:-manifest.json}"
arm_producer="${5:-}"
intel_producer="${6:-}"
case "$manifest_name" in
  manifest.json|manifest-universal.json) ;;
  *) echo "error: invalid cmux-tui manifest name: $manifest_name" >&2; exit 1 ;;
esac
bin="$app/Contents/Resources/bin/cmux-tui"
[[ -x "$bin" ]] || { echo "error: $bin is missing" >&2; exit 1; }
version_line="$("$bin" --version 2>/dev/null | head -n 1 || true)"
# A commit whose cmux-tui tree another commit already published has a manifest that adopts that build
# (scripts/ci/adopt_cmux_tui_commit.py, adoptedFrom): the bytes the installer verified against this commit's
# attested manifest are the publisher's build, so the binary reports the publisher. RC run 49676790002
# (rc/v2.0.0-latest 7aca6513865c, 2026-12-16) installed 7aca6513865c's manifest, which adopts 4432ff7517b1's
# build of tree 0f56d051, and failed here. Accept the adopted publisher when this commit's manifest names it
# (and, with a key, for this tree); record it as adopted_from=.
adopted_from=""
if [[ -n "${4:-}" ]]; then
  # The installer saved the exact bytes it authenticated. A second CDN read
  # can return another manifest, especially after an Intel supplement.
  adopted_from="$(python3 -I - "$bin-ssh/manifest.json" "$commit" "$key" "$version_line" "$arm_producer" "$intel_producer" <<'PYTHON'
import json, re, sys
path, commit, key, line, arm, intel = sys.argv[1:]
with open(path) as f:
    manifest = json.load(f)
if manifest.get("commit") != commit or not re.fullmatch(r"[0-9a-f]{40}", key):
    sys.exit(f"error: expected verified cmux-tui manifest for {commit} and tree {key}")
match = re.match(r"^cmux(?:-tui)? [^()]+ \(([0-9a-f]{40})[;)]", line)
if not match:
    sys.exit(f"error: cannot identify installed cmux-tui producer in {line!r}")
reported = match[1]
if "adoptedFrom" in manifest:
    a = manifest["adoptedFrom"]
    if not isinstance(a, dict) or a.get("treeKey") != key or a.get("commit") != reported:
        sys.exit(f"error: {line} disagrees with adoption for tree {key}")
    print(reported)
elif reported not in ({arm, intel} if arm or intel else {commit}):
    sys.exit(f"error: {line} has no verified producer for {commit} and tree {key}")
PYTHON
)"
elif [[ "$version_line" != *"$commit"* ]]; then
  manifest_url="${CMUX_TUI_MANIFEST_BASE:-https://files.cmux.com/cmux-tui}/$commit/manifest.json"
  adopted_from="$(curl -fsSL --retry 3 --connect-timeout 20 --max-time 60 "$manifest_url" 2>/dev/null | python3 -I -c '
import json, re, sys
commit, key = sys.argv[1], sys.argv[2]
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
a = d.get("adoptedFrom") if isinstance(d, dict) and d.get("commit") == commit else None
if isinstance(a, dict) and re.fullmatch(r"[0-9a-f]{40}", str(a.get("commit"))) and (not key or a.get("treeKey") == key):
    print(a["commit"])
' "$commit" "$key" || true)"
  if [[ -z "$adopted_from" || "$version_line" != *"$adopted_from"* ]]; then
    echo "error: $bin reports '$version_line', not commit $commit${adopted_from:+ nor $adopted_from, whose build its manifest adopts}" >&2
    exit 1
  fi
  echo "cmux-tui manifest of $commit adopts the build of $adopted_from${key:+ (tree $key)}; the binary reports it"
fi
{
  if [[ -n "$key" ]]; then printf 'mode=tree\n'; else printf 'mode=pin\n'; fi
  printf 'key=%s\n' "$key"
  printf 'commit=%s\n' "$commit"
  printf 'source=release-manifest\n'
  printf 'sha256=%s\n' "$(shasum -a 256 "$bin" | awk '{print $1}')"
  printf 'run=\n'
  printf 'url=https://files.cmux.com/cmux-tui/%s/%s\n' "$commit" "$manifest_name"
  [[ -z "$arm_producer" ]] || printf 'producer_arm64=%s\n' "$arm_producer"
  [[ -z "$intel_producer" ]] || printf 'producer_x86_64=%s\n' "$intel_producer"
  printf 'version=%s\n' "$version_line"
  [[ -z "$adopted_from" ]] || printf 'adopted_from=%s\n' "$adopted_from"
  [[ -z "${CMUX_TUI_TREE_FROM:-}" ]] || printf 'tree_from=%s\n' "$CMUX_TUI_TREE_FROM"
} > "$bin.version"
echo "cmux-tui.version: $commit${key:+ (tree $key)} ($(lipo -archs "$bin"))"
"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/write-daemon-capabilities.sh" "$app/Contents/Resources/bin"
