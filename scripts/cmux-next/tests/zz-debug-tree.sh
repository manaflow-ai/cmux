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

client_once "$own" "$app"

# The marker gate.
marker() { # <commit> <key> <publishedBy>
  mkdir -p "$TMP/cdn/tree-commits"
  printf '{"commit":"%s","key":"%s","publishedBy":"%s","markedBy":"https://example.test/run/1"}\n' "$1" "$2" "$3" \
    > "$TMP/cdn/tree-commits/$1.json"
}
gate() { # <installed> -> status, took
  local started; started=$(date +%s); status=0
  (cd "$TMP/src" && env "${env_common[@]}" BUILD_SHA="$app" KEY="$key" INSTALLED="$1" \
# A build that bundled the newest published tree (base's) instead of its own.
base_key=$(cd "$TMP/src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 "$base")
# publish_tree_as <key> <publisher>: tree <key> published by <publisher>, with its manifest.
publish_tree_as() {
  mkdir -p "$TMP/cdn/tree/$1"
  printf '%s  cmux-tui-aarch64-apple-darwin\n' "$(sha_of bin)" > "$TMP/cdn/tree/$1/cmux-tui-aarch64-apple-darwin.sha256"
  printf '{"commit":"%s","key":"%s"}\n' "$2" "$1" > "$TMP/cdn/tree/$1/source.json"
  publish_manifest "$2"
}
gate_fallback() { # <installed> <installed key> -> status, took
  local started; started=$(date +%s); status=0
  (cd "$TMP/src" && env "${env_common[@]}" BUILD_SHA="$app" KEY="$key" INSTALLED="$1" INSTALLED_KEY="$2" \
    CMUX_TREE_MARKER_WAIT_SECONDS=300 bash scripts/ci/nightly-steps/await-tree-marker.sh >"$TMP/out" 2>&1) || status=$?
  took=$(( $(date +%s) - started ))
}
reset_cdn; publish_tree_as "$base_key" "$base"; gate_fallback "$base" "$base_key"
check '[[ $status == 0 && $took -lt 20 ]] && grep -q "fallback tree" "$TMP/out"' "a fallback tree published by the installed commit passes at once, with no build-commit marker"; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
reset_cdn; publish_tree_as "$base_key" "$own"; gate_fallback "$base" "$base_key"
check '[[ $status == 1 ]] && grep -q "installed the client of" "$TMP/out"' "a fallback tree published by another commit refuses"; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
reset_cdn; gate_fallback "$base" "$base_key"
check '[[ $status == 1 && $took -lt 20 ]] && grep -q "is not published" "$TMP/out"' "an unpublished fallback tree refuses"; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
reset_cdn; marker "$app" "$key" "$own"; gate_fallback "$own" "$key"
check '[[ $status == 0 ]]' "INSTALLED_KEY equal to the build's tree keeps the marker gate"; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8

# The resolver's pending step.
pending() { # [VAR=value...] -> status, output file
  : > "$TMP/gh-output"; : > "$TMP/summary"; status=0
  (cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_FALLBACK_AT_RESOLVE=1 "$@" TIP_SHA="$app" GITHUB_OUTPUT="$TMP/gh-output" GITHUB_STEP_SUMMARY="$TMP/summary" \
    bash scripts/ci/nightly-steps/resolve-tree-pending.sh >/dev/null 2>&1) || status=$?
}
# By default the fallback search runs beside the compile, not in the build's gate.
reset_cdn; publish_tree_as "$base_key" "$base"; pending CMUX_TUI_TREE_FALLBACK_AT_RESOLVE=
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "fallback=" "$TMP/gh-output" && grep -q "searched beside the compile" "$TMP/summary"' \; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
  "the resolver leaves the fallback search to the build job"
reset_cdn; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "candidates=$own $app" "$TMP/gh-output" && grep -qx "key=$key" "$TMP/gh-output"' \; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
  "an unpublished tip is built with its same-key candidates, oldest first"
check 'grep -qx "fallback=" "$TMP/gh-output"' "with no published tree in the history there is no fallback"; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
reset_cdn; publish_tree_as "$base_key" "$base"; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "fallback=$base $base_key" "$TMP/gh-output" && grep -q "fallback client" "$TMP/summary"' \; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
  "an unpublished tip names the newest published tree as its fallback"
# The newest published tree past the first look's window (base is 3 commits back; run 45097887921's was 87).
reset_cdn; publish_tree_as "$base_key" "$base"; pending CMUX_TUI_TREE_SEARCH_COMMITS=2
check '[[ $status == 0 ]] && grep -qx "fallback=$base $base_key" "$TMP/gh-output"' \; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
  "a published tree past the first look's window is still the fallback"
reset_cdn; publish_tree_as "$base_key" "$base"; pending CMUX_TUI_TREE_SEARCH_COMMITS=2 CMUX_TUI_TREE_FALLBACK_SEARCH_COMMITS=2
check '[[ $status == 0 ]] && grep -qx "fallback=" "$TMP/gh-output"' "past the wider look's window there is no fallback"; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
# The capability reader is not in this copy until here: could not tell keeps the fallback (above).
# With it, base's client lacks language-packs-v1, which the tip's app lists: run 44975559258
# (2026-11-22) failed 20 min in on exactly that. The fallback is dropped at resolve time instead.
cp "$ROOT/scripts/ci/nightly_fallback_covers.py" "$TMP/src/scripts/ci/"
# check-daemon-capabilities-fresh.py loads gen-daemon-capabilities.py since #57018 (base run 46008833629).
cp "$ROOT/scripts/cmux-next/check-app-capability-references.py" "$ROOT/scripts/cmux-next/check-daemon-capabilities-fresh.py" \
  "$ROOT/scripts/cmux-next/gen-daemon-capabilities.py" "$ROOT/scripts/cmux-next/daemon_capability_needs.py" "$TMP/src/scripts/cmux-next/"
pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "fallback=" "$TMP/gh-output" && grep -q "lacks .language-packs-v1." "$TMP/summary"' \; echo "--- out:"; cat "$TMP/out" "$TMP/summary" "$TMP/gh-output" 2>/dev/null | tail -8
  "a fallback whose client lacks a capability the tip's app lists is dropped at resolve time"
exit $fail
