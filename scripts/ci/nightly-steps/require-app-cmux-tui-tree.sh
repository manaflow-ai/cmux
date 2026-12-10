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
# Another commit's tree publishes only with the contract's proof: the bundle step
# (app-bundle-cmux-tui-client.sh) asked the bundled binary `cmux --contract`, it has
# every subcommand the app commit spawns (scripts/ci/app_client_contract.py), and the
# step wrote contract_serves=<sha256 of the app commit's list> to the version file.
# Without that line, or with another list's digest, it does not publish.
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
serves="$(sed -n 's/^contract_serves=//p' "$version" | head -n 1)"
# NIGHTLY_TREE_MATCH (nightly.yml env, repository variable; default on): no exemption, the app ships only its
# own tree's binaries. The cmux-tui client and its companions (acpmux, the browser and app hosts, the agent
# screen detector, the launch reader) install from that one tree key, so its key proves them all. NIGHTLY
# 8e1a9c6 (run 47451759537) passed here on the contract's proof with every binary from 1755554b, without
# the app's own fix (#74401). NIGHTLY_TREE_MATCH=off accepts the contract's proof again.
contract_proved() {
  local want
  [[ "${NIGHTLY_TREE_MATCH:-on}" == off ]] || return 1
  [[ "$serves" =~ ^[0-9a-f]{64}$ && -f "$root/scripts/ci/app_client_contract.py" ]] || return 1
  want="$(python3 -I "$root/scripts/ci/app_client_contract.py" digest --repo "$root" --rev "$app_commit" 2>/dev/null)" || return 1
  [[ "$want" == "$serves" ]]
}
[[ -z "$from" ]] || contract_proved || fail "the bundled cmux-tui is an older commit's tree (tree_from=$from), not app ${app_commit:0:12}'s own, and the version file has no contract_serves= proof for this app's list"
[[ "$key" =~ ^[0-9a-f]{40}$ ]] || fail "the bundled cmux-tui names no tree key (key=$key); cannot prove it is app ${app_commit:0:12}'s tree"
want=()
for v in v2 v2-legacy v1; do
  k="$(python3 "$root/scripts/ci/cmux_tui_tree_key.py" --version "$v" "$app_commit")" \
    || fail "cmux_tui_tree_key.py --version $v $app_commit failed"
  want+=("$k")
  [[ "$k" != "$key" ]] || { echo "cmux-tui tree: bundled tree $key (client of ${commit:0:12}) is app ${app_commit:0:12}'s own ($v)"; exit 0; }
done
if contract_proved; then
  echo "cmux-tui tree: bundled tree $key (client of ${commit:0:12}) is not app ${app_commit:0:12}'s own; it serves every cmux subcommand that app spawns (contract_serves=${serves:0:12}, cmux --contract)"
  exit 0
fi
[[ "${NIGHTLY_TREE_MATCH:-on}" == off ]] || fail "the bundled cmux-tui tree $key (client of ${commit:-?}) is not app $app_commit's tree (v2 ${want[0]}); with NIGHTLY_TREE_MATCH on, a Nightly ships only its own commit's cmux-tui and companions"
fail "the bundled cmux-tui tree $key (client of ${commit:-?}) is not app $app_commit's tree (v2 ${want[0]}) and has no contract_serves= proof for that app's list; a Nightly ships another commit's cmux-tui only when it serves every subcommand the app spawns"
