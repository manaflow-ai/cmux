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
#   candidates; with the in-run tree (RFD 0021) the tip whenever its tree is not
#   published, never an older commit (the older resolver: see resolver_check).
#   scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh installs the build
#   commit's tree when one look finds it, else the fallback tree right away
#   (RFD 0021 row 1), and the marker gate accepts that fallback tree's publisher.
# No network: a curl shim serves the CDN from files, the GitHub API is file://.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
BASE_TMP="$TMP"
source "$ROOT/scripts/cmux-next/tests/lib/fake-clock.sh"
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
cp "$ROOT/scripts/ci/cmux_tui_tree_key.py" "$ROOT/scripts/ci/ci_process_tree.py" "$TMP/src/scripts/ci/"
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
base_key=$(cd "$TMP/src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 "$base")
# Snapshot post-app_again repo state (HEAD == $app, $app_again in git objects) for later groups.
cp -R "$BASE_TMP/src" "$BASE_TMP/src_post"
echo another-app > "$BASE_TMP/src_post/app.swift"
git_q -C "$BASE_TMP/src_post" add app.swift; git_q -C "$BASE_TMP/src_post" commit -m app-again
app_again=$(git -C "$BASE_TMP/src_post" rev-parse HEAD)
git_q -C "$BASE_TMP/src_post" checkout "$app"

real_curl=$(command -v curl)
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
set_runs() { printf '%s\n' "$1" > "$runs_dir/runs"; }
client() { # <candidates...> -> out, status, took
  local started; started=$(date +%s); status=0
  out=$(cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=600 CMUX_TUI_TREE_CLIENT_POLL_SECONDS=20 \
    CMUX_TUI_TREE_CLIENT_RUN_CHECK_SECONDS=120 bash scripts/cmux-next/await-tree-client.sh "$key" "$@" 2>"$TMP/err") || status=$?
  took=$(( $(date +%s) - started ))
}
ago() { date -u -d "@$(( $(awk '{ printf "%d", $1 }' "$FAKE_CLOCK_FILE") - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
jobs_file() { mkdir -p "$TMP/api/repos/o/r/actions/runs/$1"; printf '%s\n' "$2" > "$TMP/api/repos/o/r/actions/runs/$1/jobs"; }
own_run() { printf '%s\n' "{\"total_count\":1,\"workflow_runs\":[{\"id\":$2,\"status\":\"in_progress\",\"run_attempt\":${3:-1},\"head_sha\":\"$1\",\"head_branch\":\"feat-cmux-next\",\"created_at\":\"2023-11-14T22:00:00Z\"}]}" > "$runs_dir/runs-$1"; }
failed_jobs='{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"in_progress","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"},{"name":"build-linux / build aarch64-unknown-linux-musl","status":"completed","conclusion":"failure","runner_name":"bs-1","created_at":"2023-11-14T22:00:00Z"}]}'
preflight_failed='{"jobs":[{"name":"cmux-tui tree preflight","status":"completed","conclusion":"failure","runner_name":"linux-1","created_at":"2023-11-14T22:00:00Z"}]}'
completed_run() {
  own_run "$1" "$2" "${3:-3}"
  python3 - "$runs_dir/runs-$1" <<'JSON'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["workflow_runs"][0].update(status="completed", conclusion="failure")
with open(p, "w") as f:
    json.dump(d, f)
JSON
}

# Isolate each worker group with its own fake clock, CDN, API files, and src copy so
# independent cases can run side by side while replaying stdout in exact original order.
init_worker() {
  TMP="$1"
  mkdir -p "$TMP/bin" "$TMP/cdn" "$TMP/api"
  cp -R "$2" "$TMP/src"
  fake_clock_install "$TMP/clock"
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
for a in "\$@"; do
  if [[ "\$a" == file://*head_sha=* ]]; then
    want="\${a##*head_sha=}"; want="\${want%%&*}"; f="\${a%%\?*}"; f="\${f#file://}-\$want"
    if [[ -f "\$f" ]]; then cat "\$f"; else echo '{"total_count":0,"workflow_runs":[]}'; fi
    exit 0
  fi
done
if [[ -z "\$url" ]]; then exec "$real_curl" "\$@"; fi
path="$TMP/cdn/\${url#https://cdn.test/cmux-tui/}"; path="\${path%%\?*}"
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
  env_common=(PATH="$TMP/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_API_URL="file://$TMP/api" GH_TOKEN=t
    CMUX_TUI_PIN_BASE=https://cdn.test/cmux-tui CMUX_TUI_DOWNLOAD_ATTEMPTS=1)
  fail=0
}

available_cpus() {
  if [[ -r /sys/fs/cgroup/cpu.max ]]; then
    local quota period
    read -r quota period < /sys/fs/cgroup/cpu.max || true
    if [[ "${quota:-}" != "max" && "${quota:-0}" =~ ^[0-9]+$ && "${period:-0}" =~ ^[0-9]+$ && "${period:-0}" -gt 0 ]]; then
      local c=$(( (quota + period - 1) / period ))
      (( c < 1 )) && c=1
      echo "$c"
      return
    fi
  fi
  (nproc || sysctl -n hw.ncpu) 2>/dev/null || echo 4
}

group_1() {
  init_worker "$BASE_TMP/w1" "$BASE_TMP/src"
# 1. The tree is published: its publisher, whatever the candidates say.
reset_cdn; set_runs "$no_runs"; publish_tree "$own"; publish_manifest "$own"; publish_manifest "$app"
client "$own" "$app"
check '[[ $status == 0 && $out == "$own" ]]' "a published tree installs its publisher's client"

# 2. Not published yet; the manifest of the oldest candidate appears 90 s in.
reset_cdn; set_runs "$active_run"
fake_clock_at 90 "mkdir -p '$TMP/cdn/$own' && printf '{\"commit\":\"$own\",\"binaries\":{}}' > '$TMP/cdn/$own/manifest.json'"
client "$own" "$app"
check '[[ $status == 0 && $out == "$own" && $took -ge 90 && $took -lt 200 ]]' "an uploaded candidate manifest ends the wait (took $took s)"

# 3. Candidates are tried oldest first: only the newer one has a manifest, so it is taken.
reset_cdn; set_runs "$active_run"; publish_manifest "$app"
client "$own" "$app"
check '[[ $status == 0 && $out == "$app" ]]' "a later candidate's manifest is taken when the earlier has none"

# 4. Nothing published and no active artifacts run with the tree: fails at the second check.
reset_cdn; set_runs "$no_runs"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 120 && $took -lt 300 ]] && grep -q "nothing will publish it" "$TMP/err"' "no publisher fails fast (took $took s)"

# 5. An active run that never uploads: fails at the limit, not before.
reset_cdn; set_runs "$active_run"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "after 10 min" "$TMP/err"' "an active run that never uploads fails at the limit (took $took s)"

# 5b. The runs list is crowded by other commits, but a candidate's own run is active:
# the wait goes on to the limit instead of failing fast.
reset_cdn; set_runs "$no_runs"
printf '%s\n' "{\"total_count\":1,\"workflow_runs\":[{\"id\":2,\"status\":\"queued\",\"head_sha\":\"$own\"}]}" > "$runs_dir/runs-$own"
mkdir -p "$TMP/api/repos/o/r/actions/runs/2"
printf '%s\n' '{"jobs":[{"name":"cmux-tui tree preflight","status":"in_progress","runner_name":"linux-2"}]}' > "$TMP/api/repos/o/r/actions/runs/2/jobs"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "a candidate's own active run counts as a publisher (took $took s)"
rm -f "$runs_dir/runs-$own"

# 5c-5f. The wait follows the publisher's jobs, not only "active" (2026-11-18: nightly
# 44243166776 waited blind on owner 44240874997, whose Linux build had failed, and on a
# takeover run whose Linux builds sat queued on Blacksmith with no runner).
# Job times are relative to the fake clock, which earlier cases advanced: ago <seconds>.
ago() { date -u -d "@$(( $(awk '{ printf "%d", $1 }' "$FAKE_CLOCK_FILE") - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
jobs_file() { mkdir -p "$TMP/api/repos/o/r/actions/runs/$1"; printf '%s\n' "$2" > "$TMP/api/repos/o/r/actions/runs/$1/jobs"; }
# own_run <commit> <run id> [attempt]: an in-progress artifacts run of <commit>.
own_run() { printf '%s\n' "{\"total_count\":1,\"workflow_runs\":[{\"id\":$2,\"status\":\"in_progress\",\"run_attempt\":${3:-1},\"head_sha\":\"$1\",\"head_branch\":\"feat-cmux-next\",\"created_at\":\"2023-11-14T22:00:00Z\"}]}" > "$runs_dir/runs-$1"; }
failed_jobs='{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"in_progress","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"},{"name":"build-linux / build aarch64-unknown-linux-musl","status":"completed","conclusion":"failure","runner_name":"bs-1","created_at":"2023-11-14T22:00:00Z"}]}'
reset_cdn; set_runs "$no_runs"; own_run "$own" 3 3; jobs_file 3 "$failed_jobs"
client "$own" "$app"
check '[[ $status == 1 && $took -lt 120 ]] && grep -q "making progress" "$TMP/err" && grep -q "failed build-linux" "$TMP/err"' "a publisher whose build failed on its last attempt fails fast, at its first check, not at the limit (took $took s)"

# Before the last attempt cmux-tui-artifacts-retry re-runs the failed job (tree 453a2f94
# published on such a retry): the wait goes on.
reset_cdn; set_runs "$no_runs"; own_run "$own" 7 1; jobs_file 7 "$failed_jobs"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "a failed build that a retry will re-run keeps the wait (took $took s)"

  return "$fail"
}

group_2() {
  init_worker "$BASE_TMP/w2" "$BASE_TMP/src"
# A failed primary macOS leg is rebuilt by build-darwin-fallback: not final either.
reset_cdn; set_runs "$no_runs"; own_run "$own" 8 3
jobs_file 8 '{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"completed","conclusion":"failure","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"}]}'
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "a failed primary macOS leg (the fallback rebuilds it) keeps the wait (took $took s)"
check '[[ $took -ge 1800 ]] && grep -q "rebuilding its failed primary macOS leg" "$TMP/err" && grep -q "after 30 min" "$TMP/err"' "a rebuilding publisher extends the limit by the rebuild grace, then fails (took $took s)"

# 2026-11-27 (NIGHTLY 46057516701): the rebuilt tree's manifest landed 6 min past the limit.
# A rebuilding publisher's manifest past the limit but inside the grace is installed.
reset_cdn; set_runs "$no_runs"; own_run "$own" 8 1
jobs_file 8 '{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"completed","conclusion":"failure","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"},{"name":"build-darwin-fallback / build aarch64-apple-darwin","status":"in_progress","runner_name":"linux-1","created_at":"2023-11-14T22:00:00Z"}]}'
fake_clock_at 960 "mkdir -p '$TMP/cdn/$own' && printf '{\"commit\":\"$own\",\"binaries\":{}}' > '$TMP/cdn/$own/manifest.json'"
client "$own" "$app"
check '[[ $status == 0 && $out == "$own" && $took -ge 960 && $took -lt 1100 ]] && grep -q "waiting up to 20 min more" "$TMP/err"' "a rebuilding publisher's manifest inside the grace is installed (took $took s)"

# With CMUX_TUI_TREE_CLIENT_REBUILD_ENDS=1 (the signer's bundle step, fallback tree in hand) the first
# "rebuilding" answer ends the wait: that rebuild lands the tree about 30 min late (NIGHTLY 46123570780
# held the signing Mac 1869 s for one, then bundled the fallback tree anyway).
reset_cdn; set_runs "$no_runs"; own_run "$own" 8 1
jobs_file 8 '{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"completed","conclusion":"failure","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"},{"name":"build-darwin-fallback / build aarch64-apple-darwin","status":"in_progress","runner_name":"linux-1","created_at":"2023-11-14T22:00:00Z"}]}'
started=$(date +%s); status=0
out=$(cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=600 CMUX_TUI_TREE_CLIENT_POLL_SECONDS=20 \
  CMUX_TUI_TREE_CLIENT_RUN_CHECK_SECONDS=120 CMUX_TUI_TREE_CLIENT_REBUILD_ENDS=1 \
  bash scripts/cmux-next/await-tree-client.sh "$key" "$own" "$app" 2>"$TMP/err") || status=$?
took=$(( $(date +%s) - started ))
check '[[ $status == 1 && $took -lt 120 ]] && grep -q "not holding this job for it" "$TMP/err"' "a rebuilding publisher ends the wait at once when CMUX_TUI_TREE_CLIENT_REBUILD_ENDS=1 (took $took s)"
status=0; (cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_REBUILD_ENDS=yes bash scripts/cmux-next/await-tree-client.sh "$key" "$own" 2>/dev/null) || status=$?
check '[[ $status == 2 ]]' "a malformed rebuild-ends switch is a usage error"

  return "$fail"
}

group_3() {
  init_worker "$BASE_TMP/w3" "$BASE_TMP/src"
# With CMUX_TUI_TREE_CLIENT_FAILED_ENDS=1 (the signer's bundle step, fallback tree in hand) a completed
# run that failed on an earlier attempt ends the wait at its first check, not a second one for a retry
# (NIGHTLY 46146914237 held the signing Mac 254 s for that second look). Without it, two checks.
completed_failed_run() { printf '%s\n' "{\"total_count\":1,\"workflow_runs\":[{\"id\":$2,\"status\":\"completed\",\"conclusion\":\"failure\",\"run_attempt\":1,\"head_sha\":\"$1\",\"head_branch\":\"feat-cmux-next\",\"created_at\":\"2023-11-14T22:00:00Z\"}]}" > "$runs_dir/runs-$1"; }
completed_failed_jobs='{"jobs":[{"name":"build-linux / build aarch64-unknown-linux-musl","status":"completed","conclusion":"failure","runner_name":"bs-1","created_at":"2023-11-14T22:00:00Z"}]}'
reset_cdn; set_runs "$no_runs"; completed_failed_run "$own" 9; jobs_file 9 "$completed_failed_jobs"
started=$(date +%s); status=0
out=$(cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=600 CMUX_TUI_TREE_CLIENT_POLL_SECONDS=20 \
  CMUX_TUI_TREE_CLIENT_RUN_CHECK_SECONDS=120 CMUX_TUI_TREE_CLIENT_FAILED_ENDS=1 \
  bash scripts/cmux-next/await-tree-client.sh "$key" "$own" "$app" 2>"$TMP/err") || status=$?
took=$(( $(date +%s) - started ))
check '[[ $status == 1 && $took -lt 120 ]] && grep -q "(check 1 of 1)" "$TMP/err"' "a failed publisher ends the wait at its first check when CMUX_TUI_TREE_CLIENT_FAILED_ENDS=1 (took $took s)"
reset_cdn; set_runs "$no_runs"; completed_failed_run "$own" 9; jobs_file 9 "$completed_failed_jobs"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 120 ]] && grep -q "(check 2 of 2)" "$TMP/err"' "a failed publisher takes two checks without CMUX_TUI_TREE_CLIENT_FAILED_ENDS (took $took s)"
status=0; (cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_FAILED_ENDS=yes bash scripts/cmux-next/await-tree-client.sh "$key" "$own" 2>/dev/null) || status=$?
check '[[ $status == 2 ]]' "a malformed failed-ends switch is a usage error"

# With CMUX_TUI_TREE_CLIENT_COMPILING_ENDS=1 (the signer's bundle step, fallback tree in hand) a publisher
# still compiling ends the wait at its first check: the tree is a build and a publish away (NIGHTLY
# 46207768934 held the signing Mac 256 s on artifacts run 46207769022, compiling, later failed). A
# publisher whose builds are done (publishing) keeps the wait, and its manifest is installed.
compiling_wait() { # [VAR=value...] -> out, status, took
  started=$(date +%s); status=0
  out=$(cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=600 CMUX_TUI_TREE_CLIENT_POLL_SECONDS=20 \
    CMUX_TUI_TREE_CLIENT_RUN_CHECK_SECONDS=120 "$@" \
    bash scripts/cmux-next/await-tree-client.sh "$key" "$own" "$app" 2>"$TMP/err") || status=$?
  took=$(( $(date +%s) - started ))
}
compiling_jobs='{"jobs":[{"name":"cmux-tui tree preflight","status":"completed","conclusion":"success","runner_name":"bs-0","created_at":"2023-11-14T22:00:00Z"},{"name":"build / build aarch64-apple-darwin","status":"in_progress","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"},{"name":"build-linux / build aarch64-unknown-linux-musl","status":"completed","conclusion":"success","runner_name":"bs-1","created_at":"2023-11-14T22:00:00Z"}]}'
publishing_jobs='{"jobs":[{"name":"cmux-tui tree preflight","status":"completed","conclusion":"success","runner_name":"bs-0","created_at":"2023-11-14T22:00:00Z"},{"name":"build / build aarch64-apple-darwin","status":"completed","conclusion":"success","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"},{"name":"build-linux / build aarch64-unknown-linux-musl","status":"completed","conclusion":"success","runner_name":"bs-1","created_at":"2023-11-14T22:00:00Z"},{"name":"build-darwin-fallback","status":"completed","conclusion":"skipped","runner_name":null,"created_at":"2023-11-14T22:00:00Z"},{"name":"publish to R2","status":"in_progress","runner_name":"bs-2","created_at":"2023-11-14T22:00:00Z"}]}'
reset_cdn; set_runs "$no_runs"; own_run "$own" 10 1; jobs_file 10 "$compiling_jobs"
compiling_wait CMUX_TUI_TREE_CLIENT_COMPILING_ENDS=1
check '[[ $status == 1 && $took -lt 120 ]] && grep -q "is still compiling tree" "$TMP/err"' "a compiling publisher ends the wait at its first check when CMUX_TUI_TREE_CLIENT_COMPILING_ENDS=1 (took $took s)"
reset_cdn; set_runs "$no_runs"; own_run "$own" 10 1; jobs_file 10 "$compiling_jobs"
compiling_wait
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err" && ! grep -q "still compiling" "$TMP/err"' "a compiling publisher keeps the plain limit without CMUX_TUI_TREE_CLIENT_COMPILING_ENDS (took $took s)"
reset_cdn; set_runs "$no_runs"; own_run "$own" 11 1; jobs_file 11 "$publishing_jobs"
fake_clock_at 90 "mkdir -p '$TMP/cdn/$own' && printf '{\"commit\":\"$own\",\"binaries\":{}}' > '$TMP/cdn/$own/manifest.json'"
compiling_wait CMUX_TUI_TREE_CLIENT_COMPILING_ENDS=1
check '[[ $status == 0 && $out == "$own" && $took -ge 90 && $took -lt 200 ]] && grep -q "is building tree" "$TMP/err"' "a publishing publisher keeps the wait under CMUX_TUI_TREE_CLIENT_COMPILING_ENDS=1, and its manifest is installed (took $took s)"
: > "$FAKE_CLOCK_EVENTS"
rm -f "$runs_dir/runs-$own"
status=0; (cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_COMPILING_ENDS=yes bash scripts/cmux-next/await-tree-client.sh "$key" "$own" 2>/dev/null) || status=$?
check '[[ $status == 2 ]]' "a malformed compiling-ends switch is a usage error"

# A publisher building normally gets no grace: the same late manifest misses the limit.
reset_cdn; set_runs "$no_runs"; own_run "$own" 8 1
jobs_file 8 '{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"in_progress","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"}]}'
fake_clock_at 960 "mkdir -p '$TMP/cdn/$own' && printf '{\"commit\":\"$own\",\"binaries\":{}}' > '$TMP/cdn/$own/manifest.json'"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 && $took -lt 700 ]] && ! grep -q "waiting up to" "$TMP/err"' "a publisher with no rebuild keeps the plain limit (took $took s)"
: > "$FAKE_CLOCK_EVENTS"  # the 960 s upload this wait never reached must not land in a later case
rm -f "$runs_dir/runs-$own"

  return "$fail"
}

group_4() {
  init_worker "$BASE_TMP/w4" "$BASE_TMP/src"
reset_cdn; set_runs "$no_runs"; own_run "$own" 4
jobs_file 4 '{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"in_progress","runner_name":"mac-1","created_at":"'"$(ago 1000)"'"},{"name":"build / build aarch64-unknown-linux-musl","status":"queued","runner_name":null,"labels":["blacksmith-16vcpu-ubuntu-2404"],"created_at":"'"$(ago 1000)"'"}]}'
client "$own" "$app"
check '[[ $status == 1 && $took -ge 120 && $took -lt 300 ]] && grep -Eq "queued 1[6-9] min for blacksmith-16vcpu-ubuntu-2404" "$TMP/err"' "a publisher whose build has no runner past the stall bound fails fast (took $took s)"

reset_cdn; set_runs "$no_runs"; own_run "$own" 5
jobs_file 5 '{"jobs":[{"name":"build / build aarch64-unknown-linux-musl","status":"queued","runner_name":null,"labels":["blacksmith-16vcpu-ubuntu-2404"],"created_at":"'"$(ago 0)"'"}]}'
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "a build queued under the stall bound keeps the wait (took $took s)"

# A job that does not hold the tree back (a shadow) may queue past the bound.
reset_cdn; set_runs "$no_runs"; own_run "$own" 9
jobs_file 9 '{"jobs":[{"name":"build / build aarch64-unknown-linux-musl","status":"in_progress","runner_name":"bs-2","created_at":"'"$(ago 1000)"'"},{"name":"macOS cross-compile shadow (Linux, compare only)","status":"queued","runner_name":null,"labels":["blacksmith-16vcpu-ubuntu-2404"],"created_at":"'"$(ago 1000)"'"}]}'
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "a queued job that holds no tree back keeps the wait (took $took s)"

# Preflight gates every build: the incident had only this job, queued without a runner.
reset_cdn; set_runs "$no_runs"; own_run "$own" 10
jobs_file 10 '{"jobs":[{"name":"cmux-tui tree preflight","status":"queued","runner_name":null,"labels":["cmux-need-l"],"created_at":"'"$(ago 1000)"'"}]}'
client "$own" "$app"
check '[[ $status == 1 && $took -ge 120 && $took -lt 300 ]] && grep -q "stalled cmux-tui tree preflight queued" "$TMP/err" && grep -q "cmux-need-l" "$TMP/err" && grep -q "/actions/runs/10" "$TMP/err"' "a preflight with no runner past the stall bound fails fast with its state and run (took $took s)"

preflight_failed='{"jobs":[{"name":"cmux-tui tree preflight","status":"completed","conclusion":"failure","runner_name":"linux-1","created_at":"2023-11-14T22:00:00Z"}]}'
reset_cdn; set_runs "$no_runs"; own_run "$own" 11 3; jobs_file 11 "$preflight_failed"
client "$own" "$app"
check '[[ $status == 1 && $took -lt 120 ]] && grep -q "failed cmux-tui tree preflight" "$TMP/err" && grep -q "/actions/runs/11" "$TMP/err"' "a terminal preflight failure fails fast with its state and run (took $took s)"

# A completed workflow must retain the preflight error, not only an active workflow.
completed_run() {
  own_run "$1" "$2" "${3:-3}"
  python3 - "$runs_dir/runs-$1" <<'JSON'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["workflow_runs"][0].update(status="completed", conclusion="failure")
with open(p, "w") as f:
    json.dump(d, f)
JSON
}
reset_cdn; set_runs "$no_runs"; completed_run "$own" 11; jobs_file 11 "$preflight_failed"
client "$own" "$app"
check '[[ $status == 1 && $took -lt 120 ]] && grep -q "failed cmux-tui tree preflight" "$TMP/err" && grep -q "/actions/runs/11" "$TMP/err"' "a completed publisher retains its terminal preflight failure (took $took s)"

# Let the automatic retry become active between the two idle observations.
reset_cdn; set_runs "$no_runs"; completed_run "$own" 12 1; jobs_file 12 "$preflight_failed"
cp "$runs_dir/runs-$own" "$TMP/completed-run"
own_run "$own" 12 2; cp "$runs_dir/runs-$own" "$TMP/active-retry"
cp "$TMP/completed-run" "$runs_dir/runs-$own"
fake_clock_at 60 "cp '$TMP/active-retry' '$runs_dir/runs-$own'"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "an active retry clears a completed preflight failure during grace (took $took s)"

  return "$fail"
}

group_5() {
  init_worker "$BASE_TMP/w5" "$BASE_TMP/src"
for attempt in 1 2; do
  reset_cdn; set_runs "$no_runs"; own_run "$own" 12 "$attempt"; jobs_file 12 "$preflight_failed"
  client "$own" "$app"
  check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "a preflight failure with active retry grace keeps the wait on attempt $attempt (took $took s)"
done

reset_cdn; set_runs "$no_runs"; own_run "$own" 13
jobs_file 13 '{"jobs":[{"name":"cmux-tui tree preflight","status":"queued","runner_name":null,"labels":["cmux-need-l"],"created_at":"'"$(ago 0)"'"}]}'
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "is building tree" "$TMP/err"' "a preflight queued under the stall bound keeps the wait (took $took s)"

# The failed owner is passed over for another same-key run that is building.
reset_cdn; own_run "$own" 3 3; jobs_file 3 "$failed_jobs"
set_runs "{\"total_count\":2,\"workflow_runs\":[{\"id\":3,\"status\":\"in_progress\",\"head_sha\":\"$own\",\"head_branch\":\"feat-cmux-next\"},{\"id\":6,\"status\":\"in_progress\",\"head_sha\":\"$app\",\"head_branch\":\"feat-cmux-next\"}]}"
own_run "$app" 6
jobs_file 6 '{"jobs":[{"name":"cmux-tui tree preflight","status":"in_progress","runner_name":"linux-6"}]}'
client "$own"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "run of ${app:0:12} is building tree" "$TMP/err"' "a failed owner is passed over for a same-key run that builds (took $took s)"
rm -f "$runs_dir/runs-$own" "$runs_dir/runs-$app"; rm -rf "$TMP/api/repos/o/r/actions/runs"

  return "$fail"
}

group_6() {
  init_worker "$BASE_TMP/w6" "$BASE_TMP/src"
# A stalled first alternate must not hide a second publisher that is building.
echo another-app > "$TMP/src/app.swift"
git_q -C "$TMP/src" add app.swift; git_q -C "$TMP/src" commit -m app-again
app_again=$(git -C "$TMP/src" rev-parse HEAD)
reset_cdn; own_run "$app" 10; own_run "$app_again" 14
jobs_file 10 '{"jobs":[{"name":"cmux-tui tree preflight","status":"queued","runner_name":null,"created_at":"'"$(ago 1000)"'"}]}'
jobs_file 14 '{"jobs":[{"name":"cmux-tui tree preflight","status":"in_progress","runner_name":"linux-2"}]}'
set_runs "{\"workflow_runs\":[{\"id\":10,\"status\":\"in_progress\",\"head_sha\":\"$app\",\"head_branch\":\"feat-cmux-next\"},{\"id\":14,\"status\":\"in_progress\",\"head_sha\":\"$app_again\",\"head_branch\":\"feat-cmux-next\"}]}"
client "$own"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "run of ${app_again:0:12} is building tree" "$TMP/err"' "a stalled alternate is passed over for a progressing same-key publisher (took $took s)"
rm -f "$runs_dir/runs-$app" "$runs_dir/runs-$app_again"; rm -rf "$TMP/api/repos/o/r/actions/runs"
set_runs "$no_runs"
git_q -C "$TMP/src" checkout "$app"

# A stuck same-key publisher found in the full runs list is passed over for a later
# same-key publisher too; a single active-publisher lookup must not abort while a
# viable takeover run exists.
reset_cdn; own_run "$app" 10 3; own_run "$takeover" 11 1
jobs_file 10 "$failed_jobs"
jobs_file 11 '{"jobs":[{"name":"build / build aarch64-apple-darwin","status":"in_progress","runner_name":"mac-1","created_at":"2023-11-14T22:00:00Z"}]}'
set_runs "{\"total_count\":2,\"workflow_runs\":[{\"id\":10,\"status\":\"in_progress\",\"head_sha\":\"$app\",\"head_branch\":\"feat-cmux-next\"},{\"id\":11,\"status\":\"in_progress\",\"head_sha\":\"$takeover\",\"head_branch\":\"feat-cmux-next\"}]}"
client "$own"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "run of ${takeover:0:12} is building tree" "$TMP/err"' "a stuck publisher is passed over for a later same-key run (took $took s)"
rm -f "$runs_dir/runs-$app" "$runs_dir/runs-$takeover"; rm -rf "$TMP/api/repos/o/r/actions/runs"

# 5h. The runs cannot be read (2026-11-28, NIGHTLY 46105117438: github.token's budget was spent,
# five "could not all be read" checks held the signing Mac 1568 s for the full limit). With no
# limit set an unreadable answer keeps waiting; with CMUX_TUI_TREE_CLIENT_UNREADABLE_CHECKS=2
# (what the nightly bundle step sets when it has a fallback tree) it fails at the second check.
reset_cdn; set_runs "not json"; printf 'not json\n' > "$runs_dir/runs-$own"; printf 'not json\n' > "$runs_dir/runs-$app"
client "$own" "$app"
check '[[ $status == 1 && $took -ge 600 ]] && grep -q "could not all be read" "$TMP/err"' "unreadable runs keep waiting when no limit is set (took $took s)"
started=$(date +%s); status=0
out=$(cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=600 CMUX_TUI_TREE_CLIENT_POLL_SECONDS=20 \
  CMUX_TUI_TREE_CLIENT_RUN_CHECK_SECONDS=120 CMUX_TUI_TREE_CLIENT_UNREADABLE_CHECKS=2 \
  bash scripts/cmux-next/await-tree-client.sh "$key" "$own" "$app" 2>"$TMP/err") || status=$?
took=$(( $(date +%s) - started ))
check '[[ $status == 1 && $took -ge 120 && $took -lt 300 ]] && grep -q "could not be read 2 checks in a row" "$TMP/err"' "unreadable runs end the wait at the set limit (took $took s)"
status=0; (cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_CLIENT_UNREADABLE_CHECKS=two bash scripts/cmux-next/await-tree-client.sh "$key" "$own" 2>/dev/null) || status=$?
check '[[ $status == 2 ]]' "a malformed unreadable-checks limit is a usage error"
rm -f "$runs_dir/runs-$own" "$runs_dir/runs-$app"; set_runs "$no_runs"

# 6. Bad usage.
status=0; (cd "$TMP/src" && bash scripts/cmux-next/await-tree-client.sh nope "$own" 2>/dev/null) || status=$?
check '[[ $status == 2 ]]' "a malformed key is a usage error"

# 7. CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=0 looks once and never waits or reads a runs list.
client_once() { # <candidates...> -> out, status, took
  local started; started=$(date +%s); status=0
  out=$(cd "$TMP/src" && env "${env_common[@]}" GITHUB_API_URL="file://$TMP/no-api" CMUX_TUI_TREE_CLIENT_WAIT_SECONDS=0 \
    bash scripts/cmux-next/await-tree-client.sh "$key" "$@" 2>"$TMP/err") || status=$?
  took=$(( $(date +%s) - started ))
}
reset_cdn; set_runs "$active_run"
client_once "$own" "$app"
check '[[ $status == 1 && $took -lt 20 ]] && grep -q "looked once" "$TMP/err"' "one look at an unpublished tree misses at once (took $took s)"
reset_cdn; publish_manifest "$app"
client_once "$own" "$app"
check '[[ $status == 0 && $out == "$app" ]]' "one look takes an uploaded candidate manifest"
reset_cdn; publish_tree "$own"; publish_manifest "$own"
client_once "$own" "$app"
check '[[ $status == 0 && $out == "$own" ]]' "one look takes a published tree's publisher"

  return "$fail"
}

group_7() {
  init_worker "$BASE_TMP/w7" "$BASE_TMP/src_post"
# The marker gate.
marker() { # <commit> <key> <publishedBy>
  mkdir -p "$TMP/cdn/tree-commits"
  printf '{"commit":"%s","key":"%s","publishedBy":"%s","markedBy":"https://example.test/run/1"}\n' "$1" "$2" "$3" \
    > "$TMP/cdn/tree-commits/$1.json"
}
gate() { # <installed> -> status, took
  local started; started=$(date +%s); status=0
  (cd "$TMP/src" && env "${env_common[@]}" BUILD_SHA="$app" KEY="$key" INSTALLED="$1" \
    CMUX_TREE_MARKER_WAIT_SECONDS=300 bash scripts/ci/nightly-steps/await-tree-marker.sh >"$TMP/out" 2>&1) || status=$?
  took=$(( $(date +%s) - started ))
}
reset_cdn; marker "$app" "$key" "$own"; gate "$own"
check '[[ $status == 0 ]]' "a marker naming the installed client's commit lets publication run"
reset_cdn; marker "$app" "$key" "$app"; gate "$own"
check '[[ $status == 1 ]] && grep -q "installed the client of" "$TMP/out"' "a marker naming another publisher refuses"
reset_cdn; marker "$app" "$(printf 'e%.0s' {1..40})" "$own"; gate "$own"
check '[[ $status == 1 ]] && grep -q "not the build" "$TMP/out"' "a marker naming another tree refuses"
reset_cdn; fake_clock_at 60 "mkdir -p '$TMP/cdn/tree-commits' && printf '{\"commit\":\"$app\",\"key\":\"$key\",\"publishedBy\":\"$own\",\"markedBy\":\"u\"}' > '$TMP/cdn/tree-commits/$app.json'"
gate "$own"
check '[[ $status == 0 && $took -ge 60 && $took -lt 120 ]]' "the gate waits for a marker written later (took $took s)"
reset_cdn; gate "$own"
check '[[ $status == 1 && $took -ge 300 ]] && grep -q "not written in time" "$TMP/out"' "no marker fails at the limit"

# tree-commit-marker.sh ready: the marker when present, else the build commit's own Rust-input digest
# (its v2 key, from git objects) and tree/<key> itself, verified against its publisher's manifest.
ready_of() { # <commit> [env...] -> status, out
  local c="$1"; shift; status=0
  out=$(cd "$TMP/src" && env "${env_common[@]}" "$@" bash scripts/cmux-next/tree-commit-marker.sh ready "$c" 2>"$TMP/err") || status=$?
}
reset_cdn; ready_of "$app"
check '[[ $status == 1 ]]' "ready: no marker and no published tree is not ready"
reset_cdn; publish_tree "$own"; publish_manifest "$own"; ready_of "$app"
check '[[ $status == 0 ]] && grep -qx "key=$key" < <(printf "%s\n" "$out") && grep -qx "publishedBy=$own" < <(printf "%s\n" "$out") && grep -qx "via=digest" < <(printf "%s\n" "$out")' "ready: with no marker, the commit's tree is found by its input digest"
reset_cdn; publish_tree "$own"; ready_of "$app"
check '[[ $status != 0 ]] && ! grep -q "via=" < <(printf "%s\n" "$out")' "ready: a tree whose publisher's manifest does not verify is not ready"
reset_cdn; publish_tree "$own"; publish_manifest "$own"; ready_of "$app" CMUX_TREE_READY_BY_DIGEST=0
check '[[ $status == 1 ]]' "ready: CMUX_TREE_READY_BY_DIGEST=0 reads the marker only"
reset_cdn; marker "$app" "$key" "$own"; ready_of "$app"
check '[[ $status == 0 ]] && grep -qx "publishedBy=$own" < <(printf "%s\n" "$out") && grep -qx "via=marker" < <(printf "%s\n" "$out")' "ready: a marker answers first"
reset_cdn; publish_tree "$own"; publish_manifest "$own"; ready_of "$base"
check '[[ $status == 1 ]]' "ready: another commit's published tree does not make a commit with other Rust inputs ready"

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
check '[[ $status == 0 && $took -lt 20 ]] && grep -q "fallback tree" "$TMP/out"' "a fallback tree published by the installed commit passes at once, with no build-commit marker"
reset_cdn; publish_tree_as "$base_key" "$own"; gate_fallback "$base" "$base_key"
check '[[ $status == 1 ]] && grep -q "installed the client of" "$TMP/out"' "a fallback tree published by another commit refuses"
reset_cdn; gate_fallback "$base" "$base_key"
check '[[ $status == 1 && $took -lt 20 ]] && grep -q "is not published" "$TMP/out"' "an unpublished fallback tree refuses"
# #75168: an installed tree equal to the build's own passes on that verified tree, with no marker wait;
# a marker alone no longer stands in for it.
reset_cdn; publish_tree_as "$key" "$own"; gate_fallback "$own" "$key"
check '[[ $status == 0 && $took -lt 20 ]]' "INSTALLED_KEY equal to the build's tree passes on its verified tree, with no marker wait"
reset_cdn; marker "$app" "$key" "$own"; gate_fallback "$own" "$key"
check '[[ $status == 1 ]] && grep -q "is not published" "$TMP/out"' "INSTALLED_KEY equal to the build's tree refuses when that tree is not published"

# The resolver's pending step.
# RFD 0021's in-run tree (Leo, 2026-12-10: "ok in these cases i hope you're just building off the latest"):
# resolve-tree-pending.sh never picks an older commit or tree. With the tip's tree unpublished, unreadable,
# or its publisher ended or stuck, the tip stays pending with no fallback; the bundle step installs the
# tree if it publishes in time, else the client set the run built from the tip. Until cmux-infra's
# ci-stable carries that resolver, this test also accepts the older one, by what the script says.
in_run=0; grep -q "in-run tree" "$ROOT/scripts/ci/nightly-steps/resolve-tree-pending.sh" && in_run=1
resolver_check() { # OLD_EXPR NAME: the older resolver's answer, or the in-run resolver's: the tip pending, no fallback
  if (( in_run )); then
    check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "source_commit=$app" "$TMP/gh-output" && grep -qx "fallback=" "$TMP/gh-output"' \
      "$2 (in-run tree: the tip stays pending, never an older commit)"
  else
    check "$1" "$2"
  fi
}
pending() { # [VAR=value...] -> status, output file
  : > "$TMP/gh-output"; : > "$TMP/summary"; status=0
  (cd "$TMP/src" && env "${env_common[@]}" CMUX_TUI_TREE_FALLBACK_AT_RESOLVE=1 "$@" TIP_SHA="$app" GITHUB_OUTPUT="$TMP/gh-output" GITHUB_STEP_SUMMARY="$TMP/summary" \
    bash scripts/ci/nightly-steps/resolve-tree-pending.sh >/dev/null 2>&1) || status=$?
}
# NIGHTLY_TREE_MATCH (#74821, default on): with the tip's tree unpublished the resolver builds the newest
# commit whose own tree is published, so the app and its binaries match; nothing is left pending.
reset_cdn; publish_tree_as "$base_key" "$base"; pending
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output" && grep -q "NIGHTLY_TREE_MATCH" "$TMP/summary"' \
  "NIGHTLY_TREE_MATCH builds the newest commit whose own tree is published"
# The older-tree fallback below is NIGHTLY_TREE_MATCH=off's.
# By default the fallback search runs beside the compile, not in the build's gate.
reset_cdn; publish_tree_as "$base_key" "$base"; pending NIGHTLY_TREE_MATCH=off CMUX_TUI_TREE_FALLBACK_AT_RESOLVE=
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "fallback=" "$TMP/gh-output" && grep -q "searched beside the compile" "$TMP/summary"' \
  "the resolver leaves the fallback search to the build job"
reset_cdn; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "candidates=$own $app" "$TMP/gh-output" && grep -qx "key=$key" "$TMP/gh-output"' \
  "an unpublished tip is built with its same-key candidates, oldest first"
check 'grep -qx "fallback=" "$TMP/gh-output"' "with no published tree in the history there is no fallback"
reset_cdn; publish_tree_as "$base_key" "$base"; pending NIGHTLY_TREE_MATCH=off
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "fallback=$base $base_key" "$TMP/gh-output" && grep -q "fallback client" "$TMP/summary"' \
  "an unpublished tip names the newest published tree as its fallback"
# The newest published tree past the first look's window (base is 3 commits back; run 45097887921's was 87).
reset_cdn; publish_tree_as "$base_key" "$base"; pending NIGHTLY_TREE_MATCH=off CMUX_TUI_TREE_SEARCH_COMMITS=2
resolver_check '[[ $status == 0 ]] && grep -qx "fallback=$base $base_key" "$TMP/gh-output"' \
  "a published tree past the first look's window is still the fallback"
reset_cdn; publish_tree_as "$base_key" "$base"; pending NIGHTLY_TREE_MATCH=off CMUX_TUI_TREE_SEARCH_COMMITS=2 CMUX_TUI_TREE_FALLBACK_SEARCH_COMMITS=2
check '[[ $status == 0 ]] && grep -qx "fallback=" "$TMP/gh-output"' "past the wider look's window there is no fallback"
# The capability reader is not in this copy until here: could not tell keeps the fallback (above).
# With it, base's client lacks language-packs-v1, which the tip's app lists: run 44975559258
# (2026-11-22) failed 20 min in on exactly that. The fallback is dropped at resolve time instead.
cp "$ROOT/scripts/ci/nightly_fallback_covers.py" "$TMP/src/scripts/ci/"
# check-daemon-capabilities-fresh.py loads gen-daemon-capabilities.py since #57018 (base run 46008833629).
cp "$ROOT/scripts/cmux-next/check-app-capability-references.py" "$ROOT/scripts/cmux-next/check-daemon-capabilities-fresh.py" \
  "$ROOT/scripts/cmux-next/gen-daemon-capabilities.py" "$ROOT/scripts/cmux-next/daemon_capability_needs.py" "$TMP/src/scripts/cmux-next/"
pending NIGHTLY_TREE_MATCH=off
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output" && grep -qx "fallback=" "$TMP/gh-output" && grep -q "lacks .language-packs-v1." "$TMP/summary"' \
  "a fallback whose client lacks a capability the tip's app lists is dropped at resolve time"
reset_cdn; publish_tree "$own"; publish_manifest "$own"; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output"' "a published tip leaves it to the resolver"
reset_cdn; mkdir -p "$TMP/cdn/tree/$key"; echo garbage > "$TMP/cdn/tree/$key/cmux-tui-aarch64-apple-darwin.sha256"; pending
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output"' "an unverifiable tree is not taken as pending"
# Nothing will publish the tip's tree (its publisher ended without it, no same-key run is active):
# the resolver picks the newest published tree instead of a build that fails 45 min in (2026-11-09).
ended_run="{\"total_count\":1,\"workflow_runs\":[{\"id\":3,\"status\":\"completed\",\"conclusion\":\"failure\",\"head_sha\":\"$own\",\"html_url\":\"u3\"}]}"
reset_cdn; set_runs "$no_runs"; jobs_file 3 "$preflight_failed"; printf '%s\n' "$ended_run" > "$runs_dir/runs-$own"; pending
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output" && grep -q "nothing will publish" "$TMP/summary"' \
  "a tree whose publisher ended unpublished leaves it to the resolver"
building_jobs='{"jobs":[{"name":"cmux-tui tree preflight","status":"in_progress","runner_name":"linux-active"}]}'
own_run "$app" 30; jobs_file 30 "$building_jobs"; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output"' "a candidate's active run keeps the tip pending"
# A distinct same-tree commit is active; the failed candidate remains completed.
rm -f "$runs_dir/runs-$app"; own_run "$app_again" 31; jobs_file 31 "$building_jobs"
set_runs "{\"total_count\":1,\"workflow_runs\":[{\"id\":31,\"status\":\"in_progress\",\"head_sha\":\"$app_again\",\"head_branch\":\"feat-cmux-next\"}]}"; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output"' "an active same-key run keeps the tip pending"
rm -f "$runs_dir/runs-$own" "$runs_dir/runs-$app_again"; set_runs "$no_runs"
# The resolver reads the publisher's jobs the way await-tree-client.sh does (2026-11-18: owner
# 44223233076's build jobs sat queued 2 h with no runner; the nightly retries 44232805509 and
# 44235456054 each took the tip as pending, and 44235456054 waited the full 45 min on it).
# An active run that is not making progress publishes nothing in time: the resolver builds the
# newest published tree instead.
own_list() { set_runs "{\"total_count\":1,\"workflow_runs\":[{\"id\":$1,\"status\":\"in_progress\",\"head_sha\":\"$own\",\"head_branch\":\"feat-cmux-next\"}]}"; }
stalled_jobs() { printf '{"jobs":[{"name":"build / build x86_64-unknown-linux-musl","status":"queued","runner_name":null,"labels":["blacksmith-32vcpu-ubuntu-2404"],"created_at":"%s"}]}' "$(ago "$1")"; }
reset_cdn; own_run "$own" 11; own_list 11; jobs_file 11 "$(stalled_jobs 6000)"; pending
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output" && grep -q "making progress" "$TMP/summary" && grep -q "blacksmith-32vcpu-ubuntu-2404" "$TMP/summary"' \
  "a tree whose only publisher has no runner past the stall bound leaves it to the resolver"
own_run "$own" 12 3; own_list 12; jobs_file 12 "$failed_jobs"; pending
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output" && grep -q "failed build-linux" "$TMP/summary"' \
  "a tree whose only publisher failed on its last attempt leaves it to the resolver"
own_run "$own" 13; own_list 13; jobs_file 13 "$(stalled_jobs 0)"; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output"' "a publisher queued under the stall bound keeps the tip pending"
own_run "$own" 14 1; own_list 14; jobs_file 14 "$failed_jobs"; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output"' "a failed build a retry will re-run keeps the tip pending"
# Preflight is a required publisher stage on both resolver and wait surfaces.
own_run "$own" 16; own_list 16
jobs_file 16 '{"jobs":[{"name":"cmux-tui tree preflight","status":"queued","runner_name":null,"labels":["cmux-need-l"],"created_at":"'"$(ago 1000)"'"}]}'
pending
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output" && grep -q "cmux-tui tree preflight queued" "$TMP/summary"' "a stalled preflight leaves the tip to the resolver with its state"
completed_run "$own" 17; set_runs "$no_runs"; jobs_file 17 "$preflight_failed"; pending
resolver_check '[[ $status == 0 ]] && grep -qx "tree_pending=false" "$TMP/gh-output" && grep -q "failed cmux-tui tree preflight" "$TMP/summary"' "a completed preflight failure leaves the tip to the resolver with its state"
own_run "$own" 17 2; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output"' "an active preflight retry keeps the tip pending"
# A stuck owner is passed over for a same-key run that builds: still pending.
own_run "$own" 11; jobs_file 11 "$(stalled_jobs 6000)"; own_run "$app" 15
set_runs "{\"total_count\":2,\"workflow_runs\":[{\"id\":11,\"status\":\"in_progress\",\"head_sha\":\"$own\",\"head_branch\":\"feat-cmux-next\"},{\"id\":15,\"status\":\"in_progress\",\"head_sha\":\"$app\",\"head_branch\":\"feat-cmux-next\"}]}"
jobs_file 15 "$building_jobs"; pending
check '[[ $status == 0 ]] && grep -qx "tree_pending=true" "$TMP/gh-output"' "a stuck owner passed over for a same-key run that builds keeps the tip pending"
rm -f "$runs_dir/runs-$own" "$runs_dir/runs-$app"; rm -rf "$TMP/api/repos/o/r/actions/runs"; set_runs "$no_runs"

# Recovery: a run's await-nightly-tree-marker must have passed (or not exist).
mkdir -p "$TMP/ghbin"
cat > "$TMP/ghbin/gh" <<'GH'
#!/usr/bin/env bash
case "$GH_MODE" in
  ok) echo success ;; skipped) echo skipped ;; none) ;; failed) echo failure ;; running) echo pending ;;
  unreadable) exit 1 ;;
esac
GH
chmod +x "$TMP/ghbin/gh"
for mode in ok skipped none failed running unreadable; do
  status=0
  why=$(cd "$TMP/src" && PATH="$TMP/ghbin:$PATH" GH_MODE=$mode GITHUB_REPOSITORY=o/r bash scripts/ci/nightly-steps/recover-tree-marker-ok.sh 123 2>&1) || status=$?
  case "$mode" in
    ok|skipped|none) check '[[ $status == 0 ]]' "recovery allows a run whose marker check is $mode" ;;
    *) check '[[ $status == 1 && -n $why ]]' "recovery refuses a run whose marker check is $mode ($why)" ;;
  esac
done

  return "$fail"
}

group_8() {
  init_worker "$BASE_TMP/w8" "$BASE_TMP/src_post"
# The bundle step's choice (app-bundle-cmux-tui-client.sh), with the installer and the wait stubbed:
# STUB_EXACT is what one look (WAIT_SECONDS=0) finds; STUB_WAIT_EXACT what a bounded wait (a set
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
# The real sleep: the virtual clock's `sleep` returns at once, so the probe would never stall.
[[ -z "${STUB_DISCOVERY_SLEEP:-}" ]] || command -p sleep "$STUB_DISCOVERY_SLEEP"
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
check '[[ $status == 0 ]] && grep -qx "commit=$app" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && grep -Eq "^await wait=(1800|179[0-9]|5400|539[0-9]) unreadable=0 rebuild_ends=1 " "$TMP/bundle-log" && ! grep -q "await wait=default" "$TMP/bundle-log"' \
  "with no fallback tree the bundle waits for the build commit's tree within the step budget and checks"
# NIGHTLY 46157002388 (2026-11-28) held the signing Mac past 50 min in this step: the no-fallback wait
# used await-tree-client.sh's own bound. With no tree in the live-producer budget (5400 s), none to fall back to
# and no publisher it could request, it fails.
bundle TREE_FALLBACK=""
check '[[ $status == 1 ]] && grep -Eq "^await wait=(1800|179[0-9]|5400|539[0-9]) unreadable=0 " "$TMP/bundle-log" && ! grep -q "await wait=default" "$TMP/bundle-log"' \
  "with no fallback tree and no tree in the budget the step fails instead of waiting on"
bundle CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS=0 STUB_LATE_EXACT="$app" STUB_INSTALL_FAIL="$base"
check '[[ $status == 1 ]] && [[ $(grep -c "^await wait=0 " "$TMP/bundle-log") == 2 ]] && ! grep -q "^await wait=[1-9]" "$TMP/bundle-log"' \
  "a spent budget leaves every later wait one look"
bundle CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS=later
check '[[ $status == 2 ]]' "a wait budget that is not whole seconds is refused"
bundle CMUX_TUI_TREE_CLIENT_FALLBACK=off STUB_WAIT_EXACT="$app"
check '[[ $status == 0 ]] && grep -qx "tree=exact" "$TMP/bundle-out" && ! grep -q "await wait=0 " "$TMP/bundle-log"' "CMUX_TUI_TREE_CLIENT_FALLBACK=off keeps the wait"
# NIGHTLY 48196219702 (2026-12-09, tree match on = CMUX_TUI_TREE_CLIENT_FALLBACK=off, no TREE_FALLBACK) waited the
# full 1799 s on a tree whose producer had failed, then failed. A tree miss falls back to the newest published
# tree (RFD 0021 option 4) and the wait ends at the first failed or rebuilding producer answer.
printf '#!/usr/bin/%s\necho "pin $*" >> "$STUB_LOG"; echo "commit=%s"; echo "key=%s"\n' env "$base" "$base_key" > "$B/scripts/cmux-next/pin-cmux-tui.sh"
sed -i.bak '1s|.*|#!/usr/bin/env bash|' "$B/scripts/cmux-next/pin-cmux-tui.sh"; chmod +x "$B/scripts/cmux-next/pin-cmux-tui.sh"
bundle CMUX_TUI_TREE_CLIENT_FALLBACK=off TREE_FALLBACK=""
check '[[ $status == 0 ]] && grep -qx "commit=$base" "$TMP/bundle-out" && grep -qx "tree=fallback" "$TMP/bundle-out" && grep -q "^await wait=[0-9]* unreadable=0 rebuild_ends=1 " "$TMP/bundle-log"' \
  "tree match on: a tree miss bundles the newest published tree, and the wait ends at a failed or rebuilding producer"
rm -f "$B/scripts/cmux-next/pin-cmux-tui.sh" "$B/scripts/cmux-next/pin-cmux-tui.sh.bak"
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
bundle TREE_PENDING=false CMUX_TUI_CLIENT_COMMIT="$own"
check '[[ $status == 0 ]] && grep -qx "commit=$own" "$TMP/bundle-out" && grep -qx "tree=exact" "$TMP/bundle-out" && ! grep -q "^await" "$TMP/bundle-log"' "a resolved tree installs without any wait"

# A fallback stops only the pending client prefetch; other background helpers (webview-checks) live on.
state="$TMP/rt/nightly-helper-builds"; rm -rf "$state"
python3 "$ROOT/scripts/ci/background_build.py" start --state "$state" cmux-tui-client -- python3 -c "import time; time.sleep(300)" >/dev/null
python3 "$ROOT/scripts/ci/background_build.py" start --state "$state" webview-checks -- python3 -c "import time; time.sleep(300)" >/dev/null
cp "$ROOT/scripts/ci/background_build.py" "$B/scripts/ci/"
bundle
other=$(cat "$state/webview-checks.pid")
check '[[ $status == 0 ]] && grep -qx "tree=fallback" "$TMP/bundle-out" && kill -0 "$other" 2>/dev/null && grep -q "cmux-tui-client" "$TMP/bundle-stdout" && ! grep -q "to webview-checks" "$TMP/bundle-stdout"' \
  "a fallback stops only the client prefetch, not other helpers"
python3 "$ROOT/scripts/ci/background_build.py" stop --state "$state" >/dev/null

# The bound counts from the prefetch's start, beside the compile, not from the bundle step inside the
# signing slot (NIGHTLY 46210843601 waited 230 s there after a 560 s compile, then shipped the fallback).
prefetch_started() { # SECONDS_AGO: a running client prefetch that started that long ago
  rm -rf "$state"; mkdir -p "$TMP/rt/cmux-tui-prefetch"
  python3 "$ROOT/scripts/ci/background_build.py" start --state "$state" cmux-tui-client -- python3 -c "import time; time.sleep(300)" >/dev/null
  echo $(( $(date +%s) - $1 )) > "$TMP/rt/cmux-tui-prefetch/started_epoch"
}
prefetch_started 600; bundle
check '[[ $status == 0 ]] && grep -qx "tree=fallback" "$TMP/bundle-out" && grep -q "^await wait=0 " "$TMP/bundle-log" && grep -q "to cmux-tui-client" "$TMP/bundle-stdout"' \
  "a compile longer than the bound leaves one look in the signing slot"
prefetch_started 100; bundle
check '[[ $status == 0 ]] && grep -qE "^await wait=1(3[5-9]|40) " "$TMP/bundle-log"' \
  "a shorter compile leaves the rest of the bound"
rm -rf "$state"; bundle STUB_EXACT="$own"
check '[[ $status == 0 ]] && grep -q "^await wait=240 " "$TMP/bundle-log"' \
  "a started_epoch without a running prefetch keeps the whole bound"
rm -rf "$TMP/rt/cmux-tui-prefetch"

  return "$fail"
}

groups=(group_1 group_2 group_3 group_4 group_5 group_6 group_7 group_8)
max_jobs=$(available_cpus)
[[ "$max_jobs" =~ ^[1-9][0-9]*$ ]] || max_jobs=4
(( max_jobs > ${#groups[@]} )) && max_jobs=${#groups[@]}
(( max_jobs > 8 )) && max_jobs=8
if [[ "${NIGHTLY_TREE_AT_INSTALL_SERIAL:-0}" == "1" ]]; then
  max_jobs=1
fi

if (( max_jobs <= 1 )); then
  for g in "${groups[@]}"; do
    set +e
    ( "$g" )
    rc=$?
    set -e
    (( rc != 0 )) && fail=1
  done
else
  # Bash 3.2 compatible bounded parallelism (no wait -n, no associative arrays).
  pids=()
  rc_all=0
  for idx in 0 1 2 3 4 5 6 7; do
    g="${groups[$idx]}"
    ( "$g" ) >"$BASE_TMP/$g.out" 2>"$BASE_TMP/$g.err" &
    pids+=("$!")
    while (( ${#pids[@]} >= max_jobs )); do
      set +e
      wait "${pids[0]}"
      rc=$?
      set -e
      (( rc != 0 )) && rc_all=1
      pids=("${pids[@]:1}")
    done
  done
  for p in "${pids[@]}"; do
    set +e
    wait "$p"
    rc=$?
    set -e
    (( rc != 0 )) && rc_all=1
  done
  for g in "${groups[@]}"; do
    [[ -f "$BASE_TMP/$g.out" ]] && cat "$BASE_TMP/$g.out"
    [[ -s "$BASE_TMP/$g.err" ]] && cat "$BASE_TMP/$g.err" >&2
  done
  (( rc_all != 0 )) && fail=1
fi

(( fail == 0 )) && echo "PASS: nightly tree at install" || { echo "FAIL: nightly tree at install"; exit 1; }
