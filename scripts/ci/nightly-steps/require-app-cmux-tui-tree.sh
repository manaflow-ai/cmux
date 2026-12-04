#!/usr/bin/env bash
# scripts/ci/nightly-steps/require-app-cmux-tui-tree.sh (prepare-require-cmux-tui-client.sh runs it; in nightly-steps so
# CMUX_TUI_TREE_SAME_PATHS keeps it at every build commit): <app> [<rev>]: fail unless the app's bundled cmux-tui
# (bin/cmux-tui.version key=) is the cmux-tui tree of <rev> (default HEAD, the app's
# build commit), by any key version scripts/ci/cmux_tui_tree_key.py computes, and the
# bundle names no tree_from= (an older commit's tree).
#
# Why: NIGHTLY 4633054079301 built app e0381fe but bundled cmux-tui f02f04ed, an older
# tree with the same daemon-capabilities.json (older-tree-for-tip.sh). That binary
# predates `cmux carrier supervise-hub` (https://github.com/manaflow-ai/cmux/pull/66520),
# answered the app with bad_request and exit 64, and no Cloud machine connected. A
# capability check cannot see every CLI subcommand the app spawns; the same tree can.
# No fallback: a Nightly whose tree is not the app's own does not publish.
set -euo pipefail
app="${1:?usage: require-app-cmux-tui-tree.sh <app> [<rev>]}"
rev="${2:-HEAD}"
version="$app/Contents/Resources/bin/cmux-tui.version"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
fail() {
  echo "::error title=cmux-tui tree::$*" >&2
  [[ ! -f "$version" ]] || cat "$version" >&2
  exit 1
}
[[ -f "$version" ]] || fail "$version is missing"
key="$(sed -n 's/^key=//p' "$version" | head -n 1)"
commit="$(sed -n 's/^commit=//p' "$version" | head -n 1)"
from="$(sed -n 's/^tree_from=//p' "$version" | head -n 1)"
app_commit="$(git -C "$root" rev-parse --verify "$rev^{commit}")" || fail "cannot resolve the app commit $rev"
[[ -z "$from" ]] || fail "the bundled cmux-tui is an older commit's tree (tree_from=$from), not app ${app_commit:0:12}'s own"
[[ "$key" =~ ^[0-9a-f]{40}$ ]] || fail "the bundled cmux-tui names no tree key (key=$key); cannot prove it is app ${app_commit:0:12}'s tree"
want=()
for v in v2 v2-legacy v1; do
  k="$(python3 "$root/scripts/ci/cmux_tui_tree_key.py" --version "$v" "$app_commit")" \
    || fail "cmux_tui_tree_key.py --version $v $app_commit failed"
  want+=("$k")
  [[ "$k" != "$key" ]] || { echo "cmux-tui tree: bundled tree $key (client of ${commit:0:12}) is app ${app_commit:0:12}'s own ($v)"; exit 0; }
done
fail "the bundled cmux-tui tree $key (client of ${commit:-?}) is not app $app_commit's tree (v2 ${want[0]}); a Nightly never ships another commit's cmux-tui"
