#!/usr/bin/env bash
# prism-cas-seed.sh: store each pinned nightly source input in Prism's content-addressed store, then read it back
# through the same path the nightly takes (prism-cas.sh git-get), so a seed that cannot be read fails here, not in
# a nightly. Run from a full checkout of feat-cmux-next (.github/workflows/prism-cas-seed.yml).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cas() { bash "$root/scripts/ci/prism-cas.sh" "$@"; }
# shellcheck source=scripts/cmux-next/lib/rbh-source.sh
source "$root/scripts/cmux-next/lib/rbh-source.sh"

pin="$root/scripts/cmux-next/remote-browser-host.pin.json"
read -r rev tree < <(python3 -c 'import json, sys
p = json.load(open(sys.argv[1])); print(p["source_commit"], p["crate_tree"])' "$pin")
git -C "$root" cat-file -e "$rev^{commit}" 2>/dev/null \
  || git -C "$root" fetch --no-recurse-submodules --quiet origin "refs/tags/cmux-rbh-src-${rev:0:11}" \
  || git -C "$root" fetch --no-recurse-submodules --quiet origin "$rev"
[[ "$(git -C "$root" rev-parse "$rev:cmux-tui/crates/cmux-remote-browser-host")" == "$tree" ]] \
  || { echo "error: $rev's crate is not the pin's crate_tree $tree" >&2; exit 1; }

key="$(cas git-key "$rev" "${RBH_CAS_PATHS[@]}")"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
if ! cas git-get "$rev" "$work/check" "${RBH_CAS_PATHS[@]}"; then
  cas git-pack "$root" "$rev" "${RBH_CAS_PATHS[@]}" "$work/src.pack"
  cas put "$key" "$work/src.pack"
  # The CDN may answer a just-written object a little later; read it back for up to a minute.
  for i in 1 2 3 4 5 6; do
    cas git-get "$rev" "$work/check" "${RBH_CAS_PATHS[@]}" && break
    [[ $i -lt 6 ]] || { echo "error: $key was stored but does not read back" >&2; exit 1; }
    sleep 10
  done
fi
[[ "$(git -C "$work/check" rev-parse "$rev:cmux-tui/crates/cmux-remote-browser-host")" == "$tree" ]] \
  || { echo "error: the stored $key does not hold the pin's crate_tree" >&2; exit 1; }
echo "prism-cas-seed: $key holds the remote browser host source at ${rev:0:11} (crate_tree ${tree:0:11})"
