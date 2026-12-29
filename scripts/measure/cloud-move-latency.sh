#!/usr/bin/env bash
# Cloud move latency: Move to Cloud and Bring Back Local, each timed from its start to the first reply at the new
# place, RUNS times each, with the app's own per-step split (preflight, machine, sync, freeze, carry, commit, attach,
# release) and p50/p95 per phase against RFD 0058's budget (p95 10 s).
# Leo, 2026-12-02: "what else do we need for moving to cloud and back to work?"
#
# The rig is chat-move-nightly-readback.sh's: a published NIGHTLY (or a dev build of a commit) copied into a side
# instance (its own bundle id, data, daemon and config; the Mac's own apps are untouched), signed in with the step's
# agent session (cmux-ci run --sign-in agent; cloud-mvp-nightly-readback.py prepare puts its refresh token in the
# copy's own token store, never argv, environment or logs). scripts/measure/cloud-move-latency.py then drives the
# copy's bundled `cmux`: `cmux move SESSION --to cloud|here --timings --json` and the next prompt there.
#
#   cmux-ci run --class light --os macos --display --sign-in agent \
#     --script scripts/measure/cloud-move-latency.sh --ref <sha> \
#     [--arg=runs=N] [--arg=backend=staging|prod|default] [--arg=machine=own|reuse] \
#     [--arg=build=VERSION | --arg=dmg=URL | --arg=build-at=SHA] \
#     --artifact .build/cloud-move-latency/report.tgz --timeout 3600
#   runs=N          round trips (L->C then C->L), default 10
#   backend=NAME    the copy's Cloud backend (CMUX_NEXT_CLOUD_BACKEND, read by the app, its CLI and prepare alike):
#                   staging, prod, or default (the copy's own). Unset: the step's sign-in session decides, since the
#                   copy can only use a session of its backend's Stack project: the dev project's is staging (cmux-ci's
#                   default --sign-in agent), the production project's (CMUX_SIGNIN_STACK_PROJECT=9790718f-..., as
#                   chat-move-nightly-readback.yml signs in) is prod
#   machine=own     a machine of this run's own (`cmux cloud new-machine`), deleted at the end (default);
#                   reuse: the account's one machine (refused unless it has exactly one)
#   build=VERSION   a NIGHTLY build number (CFBundleVersion): its DMG on files-next.cmux.com
#   dmg=URL         any NIGHTLY DMG (default: the newest in the NEXT feed)
#   build-at=SHA    no NIGHTLY: build the app at commit SHA (scripts/measure/app-at-commit.sh, that commit's
#                   reload.sh) and measure a side copy of that build, for an after-number of an unreleased change
# Prints CML lines, the p50/p95 table, and CLOUD_MOVE_LATENCY {json}; report.tgz holds result.json, summary.md,
# summary.json, runs/*.json and every CLI answer. Exit 0 when every run measured, 1 when a move or turn failed, 3 rig.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/cloud-move-latency"
rm -rf "$out" && mkdir -p "$out"
dmg="" build="" build_at="" runs=10 backend="" machine=own
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    build-at=*) build_at="${arg#build-at=}" ;;
    runs=*) runs="${arg#runs=}" ;;
    backend=*) backend="${arg#backend=}" ;;
    machine=own|machine=reuse) machine="${arg#machine=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || { echo "CML FAIL rig: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent)"; exit 3; }
if [[ -z "$backend" ]]; then
  project="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("project",""))' "$CMUX_CI_SIGNIN_FILE" 2>/dev/null)"
  case "$project" in
    454ecd03-1db2-4050-845e-4ce5b0cd9895) backend=staging ;;
    9790718f-14cd-4f7e-824d-eaf527a82b82) backend=prod ;;
    *) backend=default ;;
  esac
fi
[[ "$runs" =~ ^[0-9]+$ && "$runs" -ge 1 && "$runs" -le 30 ]] || { echo "runs=N takes 1..30" >&2; exit 2; }
case "$backend" in staging|prod) export CMUX_NEXT_CLOUD_BACKEND="$backend" ;; default) unset CMUX_NEXT_CLOUD_BACKEND ;;
  *) echo "backend= takes staging, prod or default" >&2; exit 2 ;; esac
[[ -z "$build_at" || "$build_at" =~ ^[0-9a-f]{40}$ ]] || { echo "build-at= takes a 40-character commit sha" >&2; exit 2; }
echo "CML host macOS $(sw_vers -productVersion) backend ${CMUX_NEXT_CLOUD_BACKEND:-default} runs $runs"

work="$(mktemp -d "${TMPDIR:-/tmp}/cloud-move-latency.XXXXXX")"
mkdir -p "$work/side" "$work/chat"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="movelat"
cleanup() {
  [[ -n "${app:-}" && -n "${config:-}" ]] && python3 scripts/measure/cloud-mvp-nightly-readback.py keychain-end \
    --app "$app" --config "$config" --out "$out" >/dev/null 2>&1
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && measure_detach_dmg "$mnt"
  # Always measure_remove_scratch: with build-at= the folder holds a build (read-only Go cache), and the helper
  # is a plain rm -rf otherwise (scripts/measure/tests/build-tree-removal.test.py).
  . "$root/scripts/measure/remove-scratch.sh"; measure_remove_scratch "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$work/app"
if [[ -n "$build_at" ]]; then
  . scripts/measure/app-at-commit.sh
  built="$(measure_app_at_commit "$build_at" "movelat${build_at:0:7}" "$work/at")" || { echo "CML FAIL rig: build at $build_at"; exit 3; }
  [[ -d "$built" ]] || { echo "CML FAIL rig: the build at $build_at printed no app"; exit 3; }
  ditto "$built" "$work/app/cmux NIGHTLY.app"
  echo "CML app built at $build_at: $built"
else
  if [[ -n "$build" ]]; then
    [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
    dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
  fi
  if [[ -z "$dmg" ]]; then
    dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  fi
  [[ "$dmg" == https://* ]] || { echo "CML FAIL rig: no nightly DMG in the feed"; exit 3; }
  echo "CML dmg $dmg"
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "CML" || { echo "CML FAIL rig: download failed"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
  ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
  measure_detach_dmg "$mnt"; mnt=""
fi
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux move latency" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

# The small folder the chat works in: one file, a git repo, nothing of the Mac's own.
folder="$work/chat/move-latency-demo"
mkdir -p "$folder"
printf '# move latency demo\n\nA small folder for the Move to Cloud / Bring Back Local timing.\n' >"$folder/README.md"
git -C "$folder" init -q && git -C "$folder" add -A \
  && git -C "$folder" -c user.name=readback -c user.email=readback@example.invalid commit -qm init

python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR /CML /'
[[ ${PIPESTATUS[0]} -eq 0 ]] || exit 3
[[ -s "$out/token-store-path" ]] || { echo "CML FAIL rig: the copy was not signed in"; exit 3; }

eval "$("$side" env "$name")"
eval "$("$side" cli-env "$name")" || exit 3
launch_env=()
[[ -n "${CMUX_NEXT_CLOUD_BACKEND:-}" ]] && launch_env=(--env "CMUX_NEXT_CLOUD_BACKEND=$CMUX_NEXT_CLOUD_BACKEND")
"$side" launch "$name" ${launch_env[@]+"${launch_env[@]}"} -- --skip-onboarding >&2 || exit 3
ready=0; "$side" agents-ready "$name" --timeout 120 2>&1 | tee "$out/agents-ready.log" >&2 || ready=${PIPESTATUS[0]}
if [[ "$ready" == 2 ]]; then
  echo "CML FAIL rig: the copy's CLI dials a daemon the copy did not start: $(tail -n 1 "$out/agents-ready.log")" | tee "$out/run.log"
  status=3
else
  python3 scripts/measure/cloud-move-latency.py --app "$app" --folder "$folder" --out "$out" --runs "$runs" --machine "$machine" \
    --control-socket "$("$side" socket "$name")" 2>&1 | tee "$out/run.log"
  status=${PIPESTATUS[0]}
fi
if [[ "$status" != 0 ]]; then
  while IFS= read -r log; do [[ -f "$log" ]] && tail -n 400 "$log" >"$out/$(basename "$log")"; done < <("$side" logs "$name")
fi
rm -f "$out/token-store-path"
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "CML exit=$status"
exit "$status"
