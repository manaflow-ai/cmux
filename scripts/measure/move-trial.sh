#!/usr/bin/env bash
# Move trial: build cmux NEXT at one commit (the app, its bundled cmux-tui and acpmux, all from that commit), run it
# as a side copy (its own bundle id: no NIGHTLY is replaced), sign it in from the Mac's signed-in NIGHTLY, and time
# Move to Cloud and Bring Back Local per harness (scripts/measure/cloud-move-latency.py). Everything the run makes is
# tagged with its run id and removed when it ends, passes, fails or is cancelled; a reaper takes what an older run left.
# Leo, 2026-12-05: "i feel like you guys can make a build for this? to try and build against / like use [a shared Mac] to
# build and have that run just make sure you have good workflows to clean up after yourselves"
#
#   move-trial.sh run [--ref SHA] [--harness codex,claude] [--runs N] [--must-contain SHA]... [--config release|debug]
#                     [--keep]
#       on a shared Mac whose NIGHTLY is signed in to Cloud. Prints MT lines and the harness's CML lines;
#       the run's folder is $MOVE_TRIAL_ROOT/<run id> (default ~/Library/Caches/cmux-move-trial). --keep keeps the
#       built app (not the Cloud machines or chats) for another look; the reaper removes it after a day.
#   move-trial.sh build [--ref SHA] [--must-contain SHA]... [--config release|debug]
#       the build and its version check only, kept for reuse (run takes a kept build of the same commit).
#   move-trial.sh reap [--older-than HOURS]
#       every run folder older than HOURS (default 24) whose run no longer runs: its Cloud machines (named <run id>-...),
#       its side copy and its build go. Runs at every run's start too.
#   move-trial.sh list
#       what move-trial left: run folders, side copies, Cloud machines named mt-*. Exit 1 when any is left.
#
# The build (one commit, three binaries): a detached worktree of --ref (default origin/feat-cmux-next) from this
# checkout; build-cmux-tui-client.sh builds that worktree's cmux-tui client set and build-acpmux.sh its acpmux (Cargo,
# allowed by CMUX_FLEET_BUILD_TAG), handed to reload.sh as CMUX_TUI_CLIENT_LOCAL and CMUX_NEXT_ACPMUX_BIN, so no
# published tree of an older commit is bundled (NIGHTLY 8e1a9c6 bundled cmux-tui and acpmux of 1755554b3, which lacked
# cmux#74401). It fails unless the app's CMUXCommit, `cmux-tui --version`, `cmux --version` and `acpmux --version`
# all name --ref, and --ref contains every --must-contain commit. DerivedData and Cargo targets are kept warm under
# the root (shared/), removed after 7 days unused.
#
# Sign-in: `cmux auth handoff mint` in the Mac's NIGHTLY, `redeem` in the copy (a new session of the same account,
# never a copied token). Agent logins: the copy's chats use the Mac account's own harness logins, as any app there
# would; nothing is proxied. A harness with no login answers its sign-in error, recorded as reply_kind error_text.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
root="${MOVE_TRIAL_ROOT:-$HOME/Library/Caches/cmux-move-trial}"
nightly="${MOVE_TRIAL_NIGHTLY:-/Applications/cmux NIGHTLY.app}"
say() { echo "MT $*"; }
die() { echo "MT FAIL $*"; exit "${2:-3}"; }

cmd="${1:-}"; [[ -n "$cmd" ]] || { sed -n '2,40p' "$0"; exit 2; }; shift
[[ "$cmd" == -h || "$cmd" == --help ]] && { sed -n '2,40p' "$0"; exit 0; }
ref="" harnesses="codex,claude" runs=10 config=release keep=0 older=24 must=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref) ref="$2"; shift 2 ;;
    --harness) harnesses="$2"; shift 2 ;;
    --runs) runs="$2"; shift 2 ;;
    --must-contain) must+=("$2"); shift 2 ;;
    --config) config="$2"; shift 2 ;;
    --keep) keep=1; shift ;;
    --older-than) older="$2"; shift 2 ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "move-trial: unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$config" in release|debug) ;; *) die "--config is release or debug" 2 ;; esac
[[ "$runs" =~ ^[0-9]+$ && "$runs" -ge 1 && "$runs" -le 30 ]] || die "--runs takes 1..30" 2
mkdir -p "$root/shared"
root="$(cd "$root" && pwd -P)"
side="$repo/scripts/cmux-next/side-instance.sh"
ncli="$nightly/Contents/Resources/bin/cmux"

# --- what a run leaves, and its removal -------------------------------------------------------------------------
# A run folder holds: run.pid (the run's shell), src/ (its worktree), app/ (the built app), side/ (its side copy's
# root), out/ (the receipts), machines (every Cloud machine id it made, one per line, written before anything else
# can fail). The Cloud machines are named <run id>-<pid> (mt-...), so a machine whose id never reached the file is still found.

copy_cli_env() { # RUNDIR: the side copy's CLI environment, eval'ed in a subshell
  CMUX_SIDE_ROOT="$1/side" "$side" cli-env trial 2>/dev/null
}

cloud_machines_named() { # PREFIX: ids of the account's machines whose name starts with PREFIX, through the NIGHTLY
  "$ncli" --json cloud list-machines 2>/dev/null | python3 -I -c '
import json, sys
try:
    body = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
body = body.get("result", body) if isinstance(body, dict) else {}
for m in body.get("machines") or []:
    if isinstance(m, dict) and str(m.get("name") or "").startswith(sys.argv[1]):
        print(m.get("machine_id") or m.get("id"))' "$1"
}

kill_machine() { # ID
  "$ncli" --json cloud kill-machine --target "machine:$1" --yes >/dev/null 2>&1 \
    || "$ncli" --json cloud kill-machine --target "machine:$1" --confirm >/dev/null 2>&1
}

clean_run() { # RUNDIR: remove everything RUNDIR's run made; returns non-zero when something stayed
  local dir="$1" id status=0 m
  id="$(basename "$dir")"
  # Cloud first: a machine left running costs money and holds the account's quota.
  { cat "$dir/machines" 2>/dev/null; cloud_machines_named "$id-"; } | sort -u | while read -r m; do
    [[ -n "$m" ]] || continue
    kill_machine "$m" && echo "MT reap $id: deleted Cloud machine $m" || echo "MT reap $id: Cloud machine $m NOT deleted"
  done
  if [[ -d "$dir/side" ]]; then
    CMUX_SIDE_ROOT="$dir/side" "$side" stop trial >/dev/null 2>&1 || true
    CMUX_SIDE_ROOT="$dir/side" "$side" remove trial >/dev/null 2>&1 || true
  fi
  if [[ -d "$dir/src" ]]; then
    git -C "$repo" worktree remove --force "$dir/src" >/dev/null 2>&1 || true
  fi
  if [[ "$keep" == 1 && -d "$dir/app" && "$dir" == "${run_dir:-}" ]]; then
    rm -rf "$dir/side" "$dir/src"
    say "kept the build at $dir/app (the reaper removes it after ${older} h)"
  else
    . "$repo/scripts/measure/remove-scratch.sh"
    measure_remove_scratch "$dir" || status=1
  fi
  git -C "$repo" worktree prune 2>/dev/null || true
  return "$status"
}

reap() { # remove run folders older than $older hours whose run is gone, and shared caches unused for 7 days
  local dir pid
  for dir in "$root"/mt-*; do
    [[ -d "$dir" && "$dir" != "${run_dir:-}" ]] || continue
    pid="$(cat "$dir/run.pid" 2>/dev/null || true)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then continue; fi
    if [[ -n "$(find "$dir" -maxdepth 0 -mmin "+$((older * 60))" 2>/dev/null)" || ! -f "$dir/run.pid" ]]; then
      clean_run "$dir" >/dev/null 2>&1 || true
      [[ -e "$dir" ]] && echo "MT reap: $dir still there" || echo "MT reap: removed $(basename "$dir")"
    fi
  done
  find "$root/shared" -mindepth 1 -maxdepth 1 -mtime +7 -exec bash -c '. "$0"; measure_remove_scratch "$@"' \
    "$repo/scripts/measure/remove-scratch.sh" {} + 2>/dev/null || true
}

list_left() { # prints what move-trial left; exit 1 when anything
  local left=0 dir n
  for dir in "$root"/mt-*; do
    [[ -e "$dir" ]] || continue
    echo "MT left: run folder $dir"; left=$((left + 1))
  done
  n="$(cloud_machines_named "mt-" | grep -c . || true)"
  echo "MT left: $n Cloud machines named mt-*"
  left=$((left + n))
  n="$(pgrep -fl "cmux-move-trial/mt-" 2>/dev/null | grep -v -e "move-trial.sh" -e pgrep | grep -c . || true)"
  echo "MT left: $n processes of a run folder"
  left=$((left + n))
  echo "MT leftovers $left"
  [[ "$left" == 0 ]]
}

case "$cmd" in
  reap) reap; list_left; exit $? ;;
  list) list_left; exit $? ;;
  build|run) ;;
  *) echo "move-trial: unknown command $cmd" >&2; exit 2 ;;
esac

# --- one run ----------------------------------------------------------------------------------------------------
[[ -x "$ncli" ]] || die "no NIGHTLY at $nightly (MOVE_TRIAL_NIGHTLY names another signed-in app)"
if [[ -z "$ref" ]]; then
  git -C "$repo" fetch -q --no-tags --no-recurse-submodules origin feat-cmux-next || die "cannot fetch feat-cmux-next"
  ref="$(git -C "$repo" rev-parse FETCH_HEAD)"
fi
git -C "$repo" cat-file -e "$ref^{commit}" 2>/dev/null || git -C "$repo" fetch -q --no-tags --no-recurse-submodules origin "$ref" \
  || die "cannot fetch $ref"
ref="$(git -C "$repo" rev-parse "$ref^{commit}")"
for c in "${must[@]+"${must[@]}"}"; do
  git -C "$repo" merge-base --is-ancestor "$c" "$ref" || die "$ref does not contain $c"
done
run_id="mt-$(date -u +%Y%m%d-%H%M%S)-${ref:0:7}"
run_dir="$root/$run_id"
mkdir -p "$run_dir/out"
echo $$ >"$run_dir/run.pid"
: >"$run_dir/machines"
export MOVE_TRIAL_RUN_ID="$run_id" MOVE_TRIAL_LEDGER="$run_dir/machines"
say "run $run_id ref $ref host $(hostname -s) config $config harness $harnesses runs $runs"
reap

finish() {
  local status=$?
  trap - EXIT INT TERM HUP
  say "cleanup $run_id (exit $status)"
  clean_run "$run_dir" || say "cleanup: something of $run_id stayed"
  list_left || true
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# --- build: the app, cmux-tui and acpmux of one commit ------------------------------------------------------------
build_at() {
  local src="$run_dir/src" tag="mt${ref:0:7}" log="$run_dir/out/build.log" sub client acp
  mkdir -p "$run_dir/app"
  git -C "$repo" worktree prune
  git -C "$repo" worktree add -q --detach "$src" "$ref" || return 1
  if [[ "$(git -C "$src" config --bool core.sparseCheckout 2>/dev/null)" == true ]]; then
    git -C "$src" sparse-checkout disable || return 1
  fi
  for sub in ghostty ghostty-next; do
    grep -q "path = $sub\$" "$src/.gitmodules" 2>/dev/null || continue
    git -C "$src" submodule update --init --depth 1 "$sub" >>"$log" 2>&1 || return 1
  done
  if [[ ! -f "$src/GhosttyKit.xcframework/Info.plist" && -x "$src/scripts/download-prebuilt-ghosttykit.sh" ]]; then
    (cd "$src" && ./scripts/download-prebuilt-ghosttykit.sh) >>"$log" 2>&1 || return 1
  fi
  export CMUX_FLEET_BUILD_TAG="move-trial" CMUX_TUI_CLIENT_TARGET_DIR="$root/shared/cargo-client"
  export CMUX_NEXT_ACPMUX_TARGET_DIR="$root/shared/cargo-acpmux"
  # The web bundles need node 22.18+; a shared Mac's ssh or nohup shell may have none on PATH (the first run on
  # 2026-12-05 failed there after 40 min). The repo's own .node-version goes into the run root's tool cache
  # (ensure-setup-node.sh: nodejs.org tarball checked against SHASUMS256.txt), never into the Mac's own PATH.
  if ! command -v node >/dev/null 2>&1 \
    || ! node -e 'const [a, b] = process.versions.node.split(".").map(Number); process.exit(a > 22 || (a === 22 && b >= 18) ? 0 : 1)'; then
    local nv nodebin
    nv="$(cat "$src/.node-version")"
    nodebin="$(RUNNER_TOOL_CACHE="$root/shared/tool-cache" GITHUB_PATH="$run_dir/out/node-path" \
      "$src/scripts/ci/ensure-setup-node.sh" "$nv" >>"$log" 2>&1 && tail -n 1 "$run_dir/out/node-path")" || return 1
    export PATH="$nodebin:$PATH"
    say "node $(node --version) from $nodebin"
  fi
  say "building the cmux-tui client set at ${ref:0:12}"
  client="$(cd "$src" && nice -n 10 ./scripts/cmux-next/build-cmux-tui-client.sh --print-path 2>>"$log")" || return 1
  say "building acpmux at ${ref:0:12}"
  (cd "$src" && nice -n 10 ./scripts/cmux-next/build-acpmux.sh) >>"$log" 2>&1 || return 1
  acp="$(cd "$src" && ./scripts/cmux-next/build-acpmux.sh --cached-only --print-path 2>>"$log")" || return 1
  say "building the app at ${ref:0:12} ($config)"
  local cfg=(); [[ "$config" == release ]] && cfg=(--release)
  (cd "$src" && CMUX_TUI_CLIENT_LOCAL="$client" CMUX_NEXT_ACPMUX_BIN="$acp" CMUX_DEV_BACKEND_MODE=local \
    CMUX_STRINGS_BEST_EFFORT=1 CMUX_RELOAD_NATIVE_ARCH=1 CMUX_RELOAD_NO_GLOBAL_CLI_LINKS=1 \
    nice -n 10 ./scripts/reload.sh --tag "$tag" --prod-auth ${cfg[@]+"${cfg[@]}"} --no-global-cli-links \
    --build-only --keep-app "$run_dir/app/cmux move trial.app" \
    --derived-data "$root/shared/DerivedData-$config") >>"$log" 2>&1 || return 1
  [[ -d "$run_dir/app/cmux move trial.app" ]]
}

verify_versions() { # APP: every version surface names $ref
  local app="$1" bin commit ok=0 line
  bin="$app/Contents/Resources/bin"
  commit="$(/usr/bin/plutil -extract CMUXCommit raw -o - "$app/Contents/Info.plist" 2>/dev/null)"
  say "version app CMUXCommit=$commit"
  [[ -n "$commit" && "$ref" == "$commit"* ]] || ok=1
  for b in cmux cmux-tui acpmux; do
    line="$("$bin/$b" --version 2>&1 | head -1)"
    say "version $b: $line"
    [[ "$line" == *"${ref:0:9}"* ]] || ok=1
  done
  for c in "${must[@]+"${must[@]}"}"; do say "contains $c: yes"; done
  return "$ok"
}

# The build needs about 15 GiB (DerivedData, Cargo targets); on a shared Mac it waits rather than fill the disk.
free_gib="$(df -Pk "$HOME" | awk 'NR==2{print int($4/1048576)}')"
[[ "$free_gib" -ge "${MOVE_TRIAL_MIN_FREE_GIB:-20}" ]] \
  || die "only $free_gib GiB free on $(hostname -s) (floor ${MOVE_TRIAL_MIN_FREE_GIB:-20} GiB): reclaim first (cmux-disk keepup --apply)" 3
if ! build_at; then
  tail -n 60 "$run_dir/out/build.log" | sed 's/^/MT build: /'
  die "build at $ref" 3
fi
app="$run_dir/app/cmux move trial.app"
verify_versions "$app" || die "the built app's version surfaces do not all name ${ref:0:12}" 3
say "build ok: $app"
[[ "$cmd" == build ]] && { keep=1; exit 0; }

# --- the side copy, signed in by handoff ---------------------------------------------------------------------------
export CMUX_SIDE_ROOT="$run_dir/side"
"$side" make trial --from "$app" --label "cmux move trial $run_id" --neutral-shell >>"$run_dir/out/side.log" 2>&1 \
  || die "side-instance make"
copy="$("$side" path trial)"
CMUX_SIDE_PLACEMENT=parked "$side" launch trial --env CMUX_NEXT_CLOUD_BACKEND=prod -- --skip-onboarding \
  >>"$run_dir/out/side.log" 2>&1 || die "side-instance launch"
"$side" agents-ready trial --timeout 180 >>"$run_dir/out/side.log" 2>&1 || say "agents-ready: $(tail -n 1 "$run_dir/out/side.log")"
signed=0
for attempt in $(seq 1 12); do  # the copy's Cloud client can take a minute after launch
  code="$("$ncli" auth handoff mint --device "$run_id" --json 2>/dev/null \
    | python3 -I -c 'import json,sys; b=json.load(sys.stdin); b=b.get("result",b); print(b.get("code",""))' 2>/dev/null)"
  [[ -n "$code" ]] || { sleep 5; continue; }
  if (eval "$(copy_cli_env "$run_dir")"; printf '%s\n' "$code" | "$copy/Contents/Resources/bin/cmux" auth handoff redeem \
      --device "$run_id" --json) >"$run_dir/out/handoff.json" 2>&1; then
    signed=1; break
  fi
  sleep 10
done
unset code
[[ "$signed" == 1 ]] || die "sign-in by handoff: $(tail -c 400 "$run_dir/out/handoff.json" 2>/dev/null)" 3
say "copy signed in by handoff"

# --- the moves, per harness -----------------------------------------------------------------------------------------
folder="$run_dir/chat/move-trial-demo"
mkdir -p "$folder"
printf '# move trial\n\nA small folder for Move to Cloud and Bring Back Local.\n' >"$folder/README.md"
git -C "$folder" init -q && git -C "$folder" add -A \
  && git -C "$folder" -c user.name=move-trial -c user.email=move-trial@example.invalid commit -qm init
status=0
IFS=',' read -r -a hs < <(printf '%s\n' "$harnesses")
for h in "${hs[@]}"; do
  say "harness $h: $runs round trips"
  ( eval "$(copy_cli_env "$run_dir")"
    CML_HARNESS="$h" CML_SIGNED_IN=1 python3 "$repo/scripts/measure/cloud-move-latency.py" --app "$copy" \
      --folder "$folder" --out "$run_dir/out/$h" --runs "$runs" --machine own \
      --control-socket "$("$side" socket trial)" ) 2>&1 | tee "$run_dir/out/$h.log"
  s=${PIPESTATUS[0]}
  [[ "$s" == 0 ]] || status=$s
  mkdir -p "$root/receipts/$run_id" && cp -R "$run_dir/out/$h" "$root/receipts/$run_id/" 2>/dev/null || true
done
exit "$status"
