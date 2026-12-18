#!/usr/bin/env bash
# Guards scripts/ci/nightly-steps/require-app-cmux-tui-tree.sh, the publish gate
# prepare-require-cmux-tui-client.sh runs: a Nightly bundles the cmux-tui tree of
# its own app commit, or it fails. NIGHTLY 4633054079301 bundled an older tree
# (tree_from=) that lacked `cmux carrier supervise-hub`.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
repo="$TMP/repo"
mkdir -p "$repo/scripts/ci/nightly-steps" "$repo/scripts/cmux-next" "$repo/cmux-tui"
cp "$ROOT/scripts/ci/cmux_tui_tree_key.py" "$ROOT/scripts/ci/ci_process_tree.py" "$repo/scripts/ci/"
cp "$ROOT/scripts/ci/nightly-steps/require-app-cmux-tui-tree.sh" "$repo/scripts/ci/nightly-steps/"
printf "tree cmux-tui\nblob scripts/ci/cmux_tui_tree_key.py\n" > "$repo/scripts/cmux-next/cmux-tui-tree-inputs.txt"
git -C "$repo" init -q
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
echo one > "$repo/cmux-tui/a"; git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "tui one"
old=$(git -C "$repo" rev-parse HEAD)
echo two > "$repo/cmux-tui/a"; git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "tui two"
echo app > "$repo/App.swift"; git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "app only"
tip=$(git -C "$repo" rev-parse HEAD)
key() { python3 "$repo/scripts/ci/cmux_tui_tree_key.py" --version "${2:-v2}" "$1"; }
app="$TMP/cmux.app"; mkdir -p "$app/Contents/Resources/bin"
version="$app/Contents/Resources/bin/cmux-tui.version"
gate() { (cd "$repo" && bash scripts/ci/nightly-steps/require-app-cmux-tui-tree.sh "$app" "$@") >"$TMP/out" 2>&1; }
write() { printf 'mode=tree\nkey=%s\ncommit=%s\n%s' "$1" "$2" "${3:-}" > "$version"; }

[[ "$(key "$tip")" != "$(key "$old")" ]] || fail "fixture: the old and tip trees must differ"
# The tip's own tree, published by an earlier commit with the same tree: passes.
write "$(key "$tip")" "$(git -C "$repo" rev-parse HEAD~1)"
gate "$tip" || fail "the app's own tree must pass: $(cat "$TMP/out")"
# An older tree (the 4633054079301 shape): fails.
write "$(key "$old")" "$old"
! gate "$tip" || fail "an older commit's tree must fail: $(cat "$TMP/out")"
grep -q "is not app $tip's tree" "$TMP/out" || fail "the failure must name the app commit: $(cat "$TMP/out")"
# tree_from= on the bundle: fails, even with a matching key.
write "$(key "$tip")" "$tip" "tree_from=$old 28 0
"
! gate "$tip" || fail "a bundle with tree_from= must fail: $(cat "$TMP/out")"
# A pin (no key): fails; it cannot be proved the app's tree.
write "" "$tip"
! gate "$tip" || fail "a bundle with no key must fail: $(cat "$TMP/out")"
# A v1 key of the app's tree is still the app's tree.
write "$(key "$tip" v1)" "$tip"
gate "$tip" || fail "the app's v1 key must pass: $(cat "$TMP/out")"
# No version file: fails.
rm -f "$version"
! gate "$tip" || fail "a missing cmux-tui.version must fail"
# HEAD is the default app commit.
write "$(key "$tip")" "$tip"
(cd "$repo" && bash scripts/ci/nightly-steps/require-app-cmux-tui-tree.sh "$app" >/dev/null) || fail "HEAD must be the default app commit"
# The contract's proof (the bundle step asked the binary `cmux --contract` and wrote contract_serves=): an older
# tree whose version file names the digest of the app commit's own list passes, with or without tree_from=;
# another list's digest, or an app commit that has no list, does not.
cp "$ROOT/scripts/ci/app_client_contract.py" "$repo/scripts/ci/"
export NIGHTLY_TREE_MATCH=off
write "$(key "$old")" "$old" "contract_serves=$(printf x | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
"
! gate "$tip" || fail "contract_serves= must fail at an app commit that has no list: $(cat "$TMP/out")"
unset NIGHTLY_TREE_MATCH
mkdir -p "$repo/cmux-tui/spec"
printf '{"contract_version": 1, "commands": ["carrier supervise-hub"], "commands_built": [], "not_client": []}\n' > "$repo/cmux-tui/spec/app-client-contract.json"
git -C "$repo" add -A; git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "the contract list"
listed=$(git -C "$repo" rev-parse HEAD)
proof="$(python3 "$repo/scripts/ci/app_client_contract.py" digest --repo "$repo" --rev "$listed")"
[[ "$proof" =~ ^[0-9a-f]{64}$ ]] || fail "fixture: no digest of the list: $proof"
[[ "$(key "$listed")" != "$(key "$old")" ]] || fail "fixture: the listed and old trees must differ"
write "$(key "$old")" "$old" "contract_serves=$proof
"
# NIGHTLY_TREE_MATCH on (the default): the proof is no exemption. NIGHTLY 8e1a9c6 (run 47451759537) passed
# on it with cmux-tui, acpmux and the browser host of 1755554b, without its app's fix.
! gate "$listed" || fail "NIGHTLY_TREE_MATCH on: an older tree must fail even with the proof: $(cat "$TMP/out")"
grep -q "NIGHTLY_TREE_MATCH on" "$TMP/out" || fail "the failure must name NIGHTLY_TREE_MATCH: $(cat "$TMP/out")"
write "$(key "$listed")" "$listed" "contract_serves=$proof
"
gate "$listed" || fail "NIGHTLY_TREE_MATCH on: the app's own tree must pass: $(cat "$TMP/out")"
export NIGHTLY_TREE_MATCH=off
write "$(key "$old")" "$old" "contract_serves=$proof
"
gate "$listed" || fail "an older tree with the app list's contract_serves= must pass: $(cat "$TMP/out")"
grep -q "serves every cmux subcommand" "$TMP/out" || fail "the pass must say why: $(cat "$TMP/out")"
write "$(key "$old")" "$old" "tree_from=$old 28 0
contract_serves=$proof
"
gate "$listed" || fail "tree_from= with the proof must pass: $(cat "$TMP/out")"
write "$(key "$old")" "$old" "contract_serves=${proof%?}0
"
if [[ "${proof%?}0" != "$proof" ]]; then ! gate "$listed" || fail "another list's digest must fail: $(cat "$TMP/out")"; fi
write "$(key "$old")" "$old"
! gate "$listed" || fail "an older tree with no proof must fail: $(cat "$TMP/out")"
unset NIGHTLY_TREE_MATCH
# The workflow's gate step runs it.
grep -q 'require-app-cmux-tui-tree.sh build-universal/Build/Products/Release/cmux.app HEAD' \
  "$ROOT/scripts/ci/nightly-steps/prepare-require-cmux-tui-client.sh" || fail "prepare-require-cmux-tui-client.sh must run the gate"
# The nightly-next resolver has no older-tree path; only non-prepare runs with tree matching off may fall back.
resolver_code="$(grep -v '^[[:space:]]*#' "$ROOT/scripts/ci/nightly-steps/resolve-cmux-tui-client-commit.sh")"
[[ "$resolver_code" != *older-tree-for-tip* ]] \
  || fail "the nightly resolver must not pick an older tree"
! grep -q 'request_older_tree' "$ROOT/scripts/cmux-next/request-nightly-next.sh" || fail "the tick must not promote on an older tree"
python3 - "$ROOT/.github/workflows/nightly.yml" <<'PY' || fail "nightly.yml's Bundle the cmux-tui client step must allow fallback only outside RC preparation with NIGHTLY_TREE_MATCH off (default on), with a 120 s bound, and never set CMUX_TUI_TREE_FROM"
import sys, re
s = open(sys.argv[1]).read()
if "NIGHTLY_TREE_MATCH: ${{ vars.NIGHTLY_TREE_MATCH || 'on' }}" not in s: sys.exit(1)
i = s.index("name: Bundle the cmux-tui client\n")
step = s[i:s.index("run: bash scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh", i)]
sys.exit(0 if "CMUX_TUI_TREE_CLIENT_FALLBACK: ${{ needs.decide.outputs.rc_prepare == '' && env.NIGHTLY_TREE_MATCH == 'off' && 'on' || 'off' }}" in step and re.search(r'CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS: "120"', step) and "CMUX_TUI_TREE_FROM" not in step else 1)
PY
grep -q 'install_client && static_capabilities && client_contract' "$ROOT/scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh" \
  || fail "the bundle step must ask a fallback tree's binary --contract before it keeps it"
# RFD 0021's in-run tree (Leo, 2026-12-10: "ok in these cases i hope you're just building off the latest"): the
# tip builds with its own tree or the client set the run builds from it. The older resolver built the newest commit
# with its own tree (NIGHTLY_TREE_MATCH); either keeps the app on its own commit's tree.
grep -qE 'NIGHTLY_TREE_MATCH:-on|in-run tree' "$ROOT/scripts/ci/nightly-steps/resolve-tree-pending.sh" \
  || fail "resolve-tree-pending.sh must build the tip with its in-run tree (or the newest commit with its own tree) when the tip's tree is not published"
echo "PASS: a Nightly bundles its own app commit's cmux-tui tree (or, with NIGHTLY_TREE_MATCH=off, one that serves every subcommand the app spawns), or fails"
