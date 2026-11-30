#!/usr/bin/env bash
# request-tree-publish.sh: a nightly whose tree has no publisher requests one (tree-request first, then an
# artifacts dispatch on feat-cmux-next when nothing starts); a published or actively published tree dispatches
# nothing. No network: gh and the pin script are stubs. Also checks the bundle step is wired to it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'EOF2'
#!/usr/bin/env bash
if [[ "$1 $2" == "workflow run" ]]; then
  echo "$*" >> "$STUB/dispatched"
  # a successful tree-request starts a publisher when the stub says so
  [[ "$3" == cmux-tui-tree-request.yml && -f "$STUB/request-starts-run" ]] && touch "$STUB/active"
  [[ ! -f "$STUB/refuse" ]]; exit
fi
echo "unexpected gh $*" >&2; exit 2
EOF2
cat > "$TMP/pin.sh" <<'EOF2'
#!/usr/bin/env bash
case "$1" in
  verify-key) [[ -f "$STUB/published" ]] ;;
  active-publisher) [[ -f "$STUB/active" ]] && echo 0123456789abcdef0123456789abcdef01234567; exit 0 ;;
esac
EOF2
chmod +x "$TMP/bin/gh" "$TMP/pin.sh"
key=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
run_case() { # <name> [flag files...]
  local stub="$TMP/$1"; mkdir -p "$stub"; shift
  local f; for f in "$@"; do touch "$stub/$f"; done
  status=0
  out=$(PATH="$TMP/bin:$PATH" STUB="$stub" GITHUB_REPOSITORY=o/r CMUX_TUI_PIN_SCRIPT="$TMP/pin.sh" \
    CMUX_TUI_TREE_REQUEST_GRACE_SECONDS=1 CMUX_TUI_TREE_REQUEST_POLL_SECONDS=1 \
    bash "$ROOT/scripts/cmux-next/request-tree-publish.sh" "$key" "$commit" 2>&1) || status=$?
  dispatched=$(cat "$stub/dispatched" 2>/dev/null || true)
}
fail() { printf '%s (exit %s):\n%s\ndispatched: %s\n' "$1" "$status" "$out" "$dispatched" >&2; exit 1; }

run_case published published
[[ "$status" == 0 && -z "$dispatched" ]] || fail "a published tree dispatches nothing"
run_case active active
[[ "$status" == 0 && -z "$dispatched" ]] || fail "an active publisher dispatches nothing"
run_case requested request-starts-run
[[ "$status" == 0 && "$dispatched" == "workflow run cmux-tui-tree-request.yml --repo o/r --ref feat-cmux-next -f commit=$commit" ]] \
  || fail "a missing tree with no publisher requests it through cmux-tui-tree-request.yml only"
run_case never-ran
[[ "$status" == 0 ]] && grep -q "^workflow run cmux-tui-artifacts.yml --repo o/r --ref feat-cmux-next$" <<<"$dispatched" \
  && grep -q "^workflow run cmux-tui-tree-request.yml" <<<"$dispatched" \
  || fail "no publisher after the request: one artifacts dispatch on feat-cmux-next"
run_case refused refuse
[[ "$status" == 1 ]] || fail "both dispatches refused: exit 1"
run_case bad-args
status=0; bash "$ROOT/scripts/cmux-next/request-tree-publish.sh" nope nope >/dev/null 2>&1 || status=$?
[[ "$status" == 2 ]] || fail "bad arguments exit 2"

bundle="$ROOT/scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh"
grep -q 'request-tree-publish.sh' "$bundle" && grep -q 'request_own_tree || exit 1' "$bundle" \
  || fail "the bundle step must request the tree when it has neither tree nor fallback"
echo "request-tree-publish: ok"
