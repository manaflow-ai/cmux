#!/usr/bin/env bash
# NIGHTLY_NEXT_TREE_AT_INSTALL (nightly.yml): a NEXT nightly that starts before
# its tree is published.
#   scripts/cmux-next/await-tree-client.sh picks the commit whose attested
#   manifest the build installs: the tree's publisher once the tree is published,
#   before that the first candidate (oldest first) whose manifest is uploaded; it
#   fails fast when no artifacts run builds the tree, and at its limit otherwise.
#   scripts/ci/nightly-steps/await-tree-marker.sh lets publish-nightly run only
#   once the build commit's marker names the build's tree and the installed
#   client's commit as its publisher.
#   scripts/ci/nightly-steps/resolve-tree-pending.sh reports tree_pending and the
#   candidates only for a clean 404, and the newest published tree as fallback=.
#   scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh installs the build
#   commit's tree when one look finds it, else the fallback tree right away
#   (RFD 0021 row 1), and the marker gate accepts that fallback tree's publisher.
# No network: a curl shim serves the CDN from files, the GitHub API is file://.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
source "$ROOT/scripts/cmux-next/tests/lib/fake-clock.sh"
fake_clock_install "$TMP/clock"
fail=0
check() { if eval "$1"; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
# git_q, and no background git maintenance in the scratch repositories.
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"

# A repository with three commits: base, then `own` changes the tree, then `app` keeps it.
git_q init "$TMP/src"
mkdir -p "$TMP/src/cmux-tui" "$TMP/src/scripts/cmux-next" "$TMP/src/scripts/ci/nightly-steps"
cp "$ROOT/scripts/cmux-next/pin-cmux-tui.sh" "$ROOT/scripts/cmux-next/await-tree-client.sh" \
  "$ROOT/scripts/cmux-next/tree-commit-marker.sh" "$ROOT/scripts/cmux-next/cmux-tui-tree-inputs.txt" \
  "$TMP/src/scripts/cmux-next/"
cp "$ROOT/scripts/ci/cmux_tui_tree_key.py" "$TMP/src/scripts/ci/"
cp "$ROOT/scripts/ci/nightly-steps/await-tree-marker.sh" "$ROOT/scripts/ci/nightly-steps/resolve-tree-pending.sh" \
  "$ROOT/scripts/ci/nightly-steps/recover-tree-marker-ok.sh" \
  "$TMP/src/scripts/ci/nightly-steps/"
echo reducer > "$TMP/src/scripts/cmux-next/build-layout-reducer-ffi.sh"
"$ROOT/scripts/cmux-next/tests/lib/tree-inputs-fixture.sh" "$TMP/src"
echo one > "$TMP/src/cmux-tui/a"
# The daemon source and the app's capability list nightly_fallback_covers.py reads: `own` adds
# language-packs-v1 to both, the way #45928 did, so the client of `base` lacks it.
caps_json() { printf '{"required": ["identify-v1"], "optional": [%s], "unservedByBundledDaemon": []}\n' "$1" \
  > "$TMP/src/plans/cmux-next/daemon-capabilities.json"; }
mkdir -p "$TMP/src/cmux-tui/crates/cmux-tui-core/src/server" "$TMP/src/plans/cmux-next"
printf '[workspace]\nmembers = ["crates/cmux-tui-core"]\n' > "$TMP/src/cmux-tui/Cargo.toml"
printf '[package]\nname = "cmux-tui-core"\n' > "$TMP/src/cmux-tui/crates/cmux-tui-core/Cargo.toml"
printf 'pub const LIST: &[&str] = &["identify-v1", "history-v1"];\n' > "$TMP/src/cmux-tui/crates/cmux-tui-core/src/server/capabilities.rs"
caps_json '"history-v1"'
git_q -C "$TMP/src" add -A; git_q -C "$TMP/src" commit -m base
base=$(git -C "$TMP/src" rev-parse HEAD)
echo two > "$TMP/src/cmux-tui/a"
printf 'pub(crate) const CAPABILITY: &str = "language-packs-v1";\n' > "$TMP/src/cmux-tui/crates/cmux-tui-core/src/language_packs.rs"
caps_json '"history-v1", "language-packs-v1"'
git_q -C "$TMP/src" add -A; git_q -C "$TMP/src" commit -m own
own=$(git -C "$TMP/src" rev-parse HEAD)
echo app > "$TMP/src/app.swift"
git_q -C "$TMP/src" add -A; git_q -C "$TMP/src" commit -m app
app=$(git -C "$TMP/src" rev-parse HEAD)
echo takeover > "$TMP/src/takeover.swift"
git_q -C "$TMP/src" add -A; git_q -C "$TMP/src" commit -m takeover
takeover=$(git -C "$TMP/src" rev-parse HEAD)
key=$(cd "$TMP/src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 HEAD)
[[ "$(cd "$TMP/src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 "$own")" == "$key" ]] || { echo "fixture: own and app differ" >&2; exit 1; }
[[ "$(cd "$TMP/src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 "$base")" != "$key" ]] || { echo "fixture: base has the key" >&2; exit 1; }

# The CDN: https://cdn.test/cmux-tui/<path> serves $TMP/cdn/<path>; -f makes a miss exit 22,
# -w '%{http_code}' prints 200 or 404.
mkdir -p "$TMP/bin" "$TMP/cdn"
real_curl=$(command -v curl)
cat > "$TMP/bin/curl" <<SHIM
#!/usr/bin/env bash
out=""; url=""; code=""; fail=""; args=("\$@")
for ((i = 0; i < \${#args[@]}; i++)); do
  case "\${args[i]}" in
    -o) out="\${args[i+1]}" ;;
    -w) code=1 ;;
    -f*|-*f) [[ "\${args[i]}" == -* && "\${args[i]}" != --* && "\${args[i]}" == *f* ]] && fail=1 ;;
    https://cdn.test/*) url="\${args[i]}" ;;
  esac
done
# A head_sha= runs query reads runs-<sha> beside the runs list (none when it is absent),
# the way the API filters by commit.
for a in "\$@"; do
  if [[ "\$a" == file://*head_sha=* ]]; then
    want="\${a##*head_sha=}"; want="\${want%%&*}"; f="\${a%%\\?*}"; f="\${f#file://}-\$want"
    if [[ -f "\$f" ]]; then cat "\$f"; else echo '{"total_count":0,"workflow_runs":[]}'; fi
    exit 0
  fi
done
if [[ -z "\$url" ]]; then exec "$real_curl" "\$@"; fi
path="$TMP/cdn/\${url#https://cdn.test/cmux-tui/}"; path="\${path%%\\?*}"
if [[ ! -f "\$path" ]]; then
  [[ -n "\$fail" ]] && exit 22
  [[ -n "\$code" ]] && printf 404
  exit 0
fi
if [[ -n "\$out" ]]; then cp "\$path" "\$out"; else cat "\$path"; fi
[[ -n "\$code" ]] && printf 200
exit 0
SHIM
chmod +x "$TMP/bin/curl"
runs_dir="$TMP/api/repos/o/r/actions/workflows/cmux-tui-artifacts.yml"
mkdir -p "$runs_dir"
set_runs() { printf '%s\n' "$1" > "$runs_dir/runs"; }
no_runs='{"total_count":0,"workflow_runs":[]}'
active_run="{\"total_count\":1,\"workflow_runs\":[{\"id\":1,\"status\":\"in_progress\",\"head_sha\":\"$own\",\"head_branch\":\"feat-cmux-next\"}]}"
sha_of() { printf '%s' "$1" | sha256sum | awk '{print $1}'; }
# publish_manifest <commit>: the commit-addressed manifest of <commit> with the darwin binary.
publish_manifest() {
  mkdir -p "$TMP/cdn/$1"
  printf '{"commit":"%s","binaries":{"cmux-tui-aarch64-apple-darwin":"%s"}}\n' "$1" "$(sha_of bin)" > "$TMP/cdn/$1/manifest.json"
}
# publish_tree <publisher>: tree $key published by <publisher>.
publish_tree() {
  mkdir -p "$TMP/cdn/tree/$key"
  printf '%s  cmux-tui-aarch64-apple-darwin\n' "$(sha_of bin)" > "$TMP/cdn/tree/$key/cmux-tui-aarch64-apple-darwin.sha256"
  printf '{"commit":"%s","key":"%s"}\n' "$1" "$key" > "$TMP/cdn/tree/$key/source.json"
}
reset_cdn() { rm -rf "$TMP/cdn"; mkdir -p "$TMP/cdn"; }
env_common=(PATH="$TMP/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_API_URL="file://$TMP/api" GH_TOKEN=t
  CMUX_TUI_PIN_BASE=https://cdn.test/cmux-tui CMUX_TUI_DOWNLOAD_ATTEMPTS=1)
client() { # <candidates...> -> out, status, took
  local started; started=$(date +%s); status=0
  out=$(cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=600 CMUX_TUI_TREE_CLIENT_POLL_SECONDS=20 \
    CMUX_TUI_TREE_CLIENT_RUN_CHECK_SECONDS=120 bash scripts/cmux-next/await-tree-client.sh "$key" "$@" 2>"$TMP/err") || status=$?
  took=$(( $(date +%s) - started ))
}

base_key=$(cd "$TMP/src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 "$base")
# WAIT_SECONDS) finds; STUB_LATE_EXACT what only a second wait finds (after a refused fallback);
# STUB_INSTALL_FAIL a commit the installer refuses. Every wait has a set WAIT_SECONDS: the step's one
# budget (CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS), never await-tree-client.sh's own 2700 s default.
B="$TMP/bundle"; mkdir -p "$B/scripts/ci/nightly-steps" "$B/scripts/cmux-next" "$B/build-universal/Build/Products/Release/cmux.app"
cp "$ROOT/scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh" "$B/scripts/ci/nightly-steps/"
cp "$ROOT/scripts/ci/timeout.sh" "$B/scripts/ci/"
cat > "$B/scripts/cmux-next/await-tree-client.sh" <<'STUB'
#!/usr/bin/env bash
echo "await wait=${CMUX_TUI_TREE_CLIENT_WAIT_SECONDS:-default} unreadable=${CMUX_TUI_TREE_CLIENT_UNREADABLE_CHECKS:-unset} rebuild_ends=${CMUX_TUI_TREE_CLIENT_REBUILD_ENDS:-unset} $*" >> "$STUB_LOG"
w="${CMUX_TUI_TREE_CLIENT_WAIT_SECONDS:-default}"
[[ -z "${STUB_DISCOVERY_SLEEP:-}" ]] || sleep "$STUB_DISCOVERY_SLEEP"
if [[ "$w" == 0 ]]; then [[ -n "${STUB_EXACT:-}" ]] && { echo "$STUB_EXACT"; exit 0; }; exit 1; fi
found="${STUB_EXACT:-${STUB_WAIT_EXACT:-}}"
[[ -z "$found" && $(grep -c '^await ' "$STUB_LOG") -ge 2 ]] && found="${STUB_LATE_EXACT:-}"
[[ -n "$found" ]] && { echo "$found"; exit 0; }; exit 1
STUB
cat > "$B/scripts/install-cmux-tui-client.sh" <<'STUB'
#!/usr/bin/env bash
while (( $# )); do [[ "$1" == --expected-commit ]] && c="$2"; shift; done
echo "install $c" >> "$STUB_LOG"; [[ "$c" != "${STUB_INSTALL_FAIL:-none}" ]]
STUB
printf '#!/usr/bin/env bash\necho "version $*" >> "$STUB_LOG"\n' > "$B/scripts/cmux-next/write-cmux-tui-version.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$B/scripts/strip-release-bundle.sh"
# STUB_CAPS_FAIL: a commit whose client lacks a capability the app needs (the last install is checked).
cat > "$B/scripts/cmux-next/check-daemon-capabilities.sh" <<'STUB'
#!/usr/bin/env bash
c=$(grep '^install ' "$STUB_LOG" | tail -1); echo "caps ${c#install }" >> "$STUB_LOG"; [[ "${c#install }" != "${STUB_CAPS_FAIL:-none}" ]]
STUB
# The contract check (scripts/ci/app_client_contract.py) passes: these cases are about the wait.
mkdir -p "$B/scripts/ci"
printf 'import sys\nif sys.argv[1] == "digest": print("d" * 64)\n' > "$B/scripts/ci/app_client_contract.py"
chmod +x "$B/scripts/cmux-next/"*.sh "$B/scripts/"*.sh
bundle() { # [VAR=value...] -> status; outputs in $TMP/bundle-out, calls in $TMP/bundle-log
  : > "$TMP/bundle-out"; : > "$TMP/bundle-log"; status=0
  (cd "$B" && env -u STUB_EXACT RUNNER_TEMP="$TMP/rt" GITHUB_OUTPUT="$TMP/bundle-out" GITHUB_STEP_SUMMARY="$TMP/bundle-summary" \
    STUB_LOG="$TMP/bundle-log" CMUX_TUI_CLIENT_COMMIT="" CMUX_TUI_CLIENT_KEY="$key" CMUX_TUI_CLIENT_CACHE="$TMP/rt/cache" \
    TREE_PENDING=true TREE_CANDIDATES="$own $app" TREE_FALLBACK="$base $base_key" "$@" \
    bash scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh >"$TMP/bundle-stdout" 2>&1) || status=$?
}
bundle STUB_EXACT="$own"
check '[[ $status == 0 ]] && grep -qx "commit=$own" "$TMP/bundle-out" && grep -qx "key=$key" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && grep -q "^await wait=240 " "$TMP/bundle-log" && ! grep -q "await wait=default" "$TMP/bundle-log"' \
  "the bundle installs the build commit's tree when it is already published"
bundle
check '[[ $status == 0 ]] && grep -qx "commit=$base" "$TMP/bundle-out" && grep -qx "key=$base_key" "$TMP/bundle-out" && grep -qx "tree=fallback" "$TMP/bundle-out" && grep -qx "version build-universal/Build/Products/Release/cmux.app $base $base_key" "$TMP/bundle-log" && grep -q "^await wait=240 unreadable=2 " "$TMP/bundle-log" && ! grep -q "await wait=default" "$TMP/bundle-log" && grep -q "bundling the newest published tree" "$TMP/bundle-stdout"' \
  "a tree still unpublished after the bounded wait bundles the fallback tree, and says which"
# Run 45825165164 (cec1e3c, 2026-11-26): the tip's tree published 24 min after the one look, and the
# NIGHTLY shipped a client 75 commits behind its app. A tree that publishes within the bounded wait ships.
bundle STUB_WAIT_EXACT="$app"
check '[[ $status == 0 ]] && grep -qx "commit=$app" "$TMP/bundle-out" && grep -qx "key=$key" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && ! grep -q "install $base" "$TMP/bundle-log"' \
  "a tree published within the bounded wait is bundled instead of the fallback (run 45825165164)"
bundle STUB_WAIT_EXACT="$app" CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS=0
check '[[ $status == 0 ]] && grep -qx "tree=fallback" "$TMP/bundle-out" && grep -q "^await wait=0 " "$TMP/bundle-log"' \
  "CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS=0 keeps the single look"
bundle CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS=soon
check '[[ $status == 2 ]]' "a fallback wait that is not whole seconds is refused"
# With no fallback tree in hand an unreadable runs list keeps the wait going inside the step's budget
# (unreadable=0, no bound; #70953): NIGHTLY 46565402781 (2026-12-01) failed after two 403 reads while its
# own commit's artifacts run was building the tree. The two-unreadable bound is only for a wait that has a
# fallback tree to bundle.
bundle TREE_FALLBACK="" STUB_WAIT_EXACT="$app"
check '[[ $status == 0 ]] && grep -qx "commit=$app" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && grep -Eq "^await wait=(1800|179[0-9]) unreadable=0 rebuild_ends=unset " "$TMP/bundle-log" && ! grep -q "await wait=default" "$TMP/bundle-log"' \
  "with no fallback tree the bundle waits for the build commit's tree within the step's budget and checks"
# NIGHTLY 46157002388 (2026-11-28) held the signing Mac past 50 min in this step: the no-fallback wait
# used await-tree-client.sh's own bound. With no tree in the step's 1800 s budget, none to fall back to
# and no publisher it could request, it fails.
bundle TREE_FALLBACK=""
check '[[ $status == 1 ]] && grep -Eq "^await wait=(1800|179[0-9]) unreadable=0 " "$TMP/bundle-log" && ! grep -q "await wait=default" "$TMP/bundle-log"' \
  "with no fallback tree and no tree in the budget the step fails instead of waiting on"
bundle CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS=0 STUB_LATE_EXACT="$app" STUB_INSTALL_FAIL="$base"
check '[[ $status == 1 ]] && [[ $(grep -c "^await wait=0 " "$TMP/bundle-log") == 2 ]] && ! grep -q "^await wait=[1-9]" "$TMP/bundle-log"' \
  "a spent budget leaves every later wait one look"
bundle CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS=later
check '[[ $status == 2 ]]' "a wait budget that is not whole seconds is refused"
bundle CMUX_TUI_TREE_CLIENT_FALLBACK=off STUB_WAIT_EXACT="$app"
check '[[ $status == 0 ]] && grep -qx "tree=exact" "$TMP/bundle-out" && ! grep -q "await wait=0 " "$TMP/bundle-log"' "CMUX_TUI_TREE_CLIENT_FALLBACK=off keeps the wait"
bundle STUB_LATE_EXACT="$app" STUB_INSTALL_FAIL="$base"
check '[[ $status == 0 ]] && grep -qx "commit=$app" "$TMP/bundle-out" && grep -qx "key=$key" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && grep -qx "install $base" "$TMP/bundle-log" && grep -qx "install $app" "$TMP/bundle-log" && ! grep -q "await wait=default" "$TMP/bundle-log"' \
  "a fallback tree the installer refuses falls back to waiting for the build commit's tree"
bundle STUB_LATE_EXACT="$app" STUB_CAPS_FAIL="$base"
check '[[ $status == 0 ]] && grep -qx "commit=$app" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && grep -qx "caps $base" "$TMP/bundle-log" && grep -qx "install $app" "$TMP/bundle-log" && grep -qx "caps $app" "$TMP/bundle-log"' \
  "a fallback tree missing a capability the app needs (run 44975559258) falls back to waiting for the build commit's tree"
bundle TREE_FALLBACK="" STUB_EXACT="$own"
check '[[ $status == 0 ]] && grep -qx "commit=$own" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && [[ $(grep -c "^await " "$TMP/bundle-log") == 1 ]] && grep -q "^await wait=0 " "$TMP/bundle-log"' \
  "an exact tree that lands during compile wins before any fallback search"
mkdir -p "$TMP/rt/cmux-tui-prefetch"
printf '%s %s\n' "$key" "$own" >"$TMP/rt/cmux-tui-prefetch/exact.out"
bundle TREE_FALLBACK=""
check '[[ $status == 0 ]] && grep -qx "commit=$own" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && ! grep -q "^await " "$TMP/bundle-log" && grep -qx "install $own" "$TMP/bundle-log"' \
  "verified prefetch receipt bypasses discovery but still installs the exact client"
bundle TREE_FALLBACK="" STUB_INSTALL_FAIL="$own"
check '[[ $status != 0 ]] && grep -qx "install $own" "$TMP/bundle-log"' "prefetch receipt cannot bypass the installer"
printf '%s %s\n' "$base_key" "$own" >"$TMP/rt/cmux-tui-prefetch/exact.out"
bundle STUB_EXACT="$app"
check '[[ $status == 0 ]] && grep -qx "commit=$app" "$TMP/bundle-out" && grep -q "^await " "$TMP/bundle-log"' "a receipt for another key is ignored"
printf '%s %s\n' "$key" "bad-commit" >"$TMP/rt/cmux-tui-prefetch/exact.out"
bundle STUB_EXACT="$app"
check '[[ $status == 0 ]] && grep -qx "commit=$app" "$TMP/bundle-out" && grep -q "^await " "$TMP/bundle-log"' "a malformed receipt is ignored"
rm -f "$TMP/rt/cmux-tui-prefetch/exact.out"
bundle CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS=1 STUB_DISCOVERY_SLEEP=10
check '[[ $status == 0 ]] && grep -qx "tree=fallback" "$TMP/bundle-out" && grep -q "tree discovery exceeded 1s" "$TMP/bundle-stdout"' "a stalled probe cannot overrun the discovery budget"
echo "--- st:"; cat "$TMP/bundle-stdout"; cat "$TMP/bundle-out" "$TMP/bundle-log"
exit $fail