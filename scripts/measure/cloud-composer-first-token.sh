#!/usr/bin/env bash
# The composer's Cloud start, Send to first token, on a fleet Mac with a console session, against Austin's budget
# (2026-12-04): machine ready 2 s, then Claude's first token 3 s, so Send to first token 5 s. The rig is
# cloud-move-latency.sh's: a dev build of a commit (build-at=SHA, Debug: the composer's debug.agent_pane verbs) copied
# into a side instance (its own bundle id, data, daemon and config; the Mac's own apps are untouched), signed in with
# the step's agent session (cmux-ci run --sign-in agent; cloud-mvp-nightly-readback.py prepare puts its refresh token
# in the copy's own token store, never argv, environment or logs). scripts/measure/cloud-composer-first-token.py then
# drives the copy's composer: new chat, folder pick, Trust, Cloud, think time, Return, and reads the app's own
# `cloud send to first token:` line.
#
#   cmux-ci run --class light --os macos --display --sign-in agent \
#     --script scripts/measure/cloud-composer-first-token.sh --ref <landed sha> \
#     --arg=build-at=<sha> [--arg=runs=N] [--arg=think=S] [--arg=backend=staging|prod|default] \
#     --artifact .build/cloud-composer-first-token/report.tgz --timeout 5400
#   A/B: the same step with build-at= the base commit and the head commit (two steps, the same host if pinned).
# Prints CCFT lines and the summary; report.tgz holds runs.jsonl and summary.md. Exit 0 when every run met every
# budget, 1 when a run missed one or failed, 3 rig. Every machine its runs made is deleted.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/cloud-composer-first-token"
rm -rf "$out" && mkdir -p "$out"
build_at="" runs=5 think=10 backend=""
for arg in "$@"; do
  case "$arg" in
    build-at=*) build_at="${arg#build-at=}" ;;
    runs=*) runs="${arg#runs=}" ;;
    think=*) think="${arg#think=}" ;;
    backend=*) backend="${arg#backend=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || { echo "CCFT FAIL rig: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent)"; exit 3; }
[[ "$build_at" =~ ^[0-9a-f]{40}$ ]] || { echo "build-at= takes a 40-character commit sha (a Debug build answers the composer verbs)" >&2; exit 2; }
[[ "$runs" =~ ^[0-9]+$ && "$runs" -ge 1 && "$runs" -le 20 ]] || { echo "runs=N takes 1..20" >&2; exit 2; }
[[ "$think" =~ ^[0-9]+$ && "$think" -le 120 ]] || { echo "think=S takes 0..120 seconds" >&2; exit 2; }
if [[ -z "$backend" ]]; then
  project="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("project",""))' "$CMUX_CI_SIGNIN_FILE" 2>/dev/null)"
  case "$project" in
    454ecd03-1db2-4050-845e-4ce5b0cd9895) backend=staging ;;
    9790718f-14cd-4f7e-824d-eaf527a82b82) backend=prod ;;
    *) backend=default ;;
  esac
fi
case "$backend" in staging|prod) export CMUX_NEXT_CLOUD_BACKEND="$backend" ;; default) unset CMUX_NEXT_CLOUD_BACKEND ;;
  *) echo "backend= takes staging, prod or default" >&2; exit 2 ;; esac
echo "CCFT host macOS $(sw_vers -productVersion) backend ${CMUX_NEXT_CLOUD_BACKEND:-default} build $build_at runs $runs think ${think}s load $(sysctl -n vm.loadavg)"

work="$(mktemp -d "${TMPDIR:-/tmp}/cloud-composer-first-token.XXXXXX")"
mkdir -p "$work/side" "$work/app"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="ccft"
cleanup() {
  [[ -n "${app:-}" && -n "${config:-}" ]] && python3 scripts/measure/cloud-mvp-nightly-readback.py keychain-end \
    --app "$app" --config "$config" --out "$out" >/dev/null 2>&1
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  . scripts/measure/remove-scratch.sh; measure_remove_scratch "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

. scripts/measure/app-at-commit.sh
built="$(measure_app_at_commit "$build_at" "ccft${build_at:0:7}" "$work/at")" || { echo "CCFT FAIL rig: build at $build_at"; exit 3; }
[[ -d "$built" ]] || { echo "CCFT FAIL rig: the build at $build_at printed no app"; exit 3; }
ditto "$built" "$work/app/cmux NIGHTLY.app"
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux composer first token" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR /CCFT /'
[[ ${PIPESTATUS[0]} -eq 0 ]] || exit 3
[[ -s "$out/token-store-path" ]] || { echo "CCFT FAIL rig: the copy was not signed in"; exit 3; }

eval "$("$side" env "$name")"
eval "$("$side" cli-env "$name")" || exit 3
launch_env=()
[[ -n "${CMUX_NEXT_CLOUD_BACKEND:-}" ]] && launch_env=(--env "CMUX_NEXT_CLOUD_BACKEND=$CMUX_NEXT_CLOUD_BACKEND")
"$side" launch "$name" ${launch_env[@]+"${launch_env[@]}"} -- --skip-onboarding >&2 || exit 3
python3 scripts/measure/cloud-composer-first-token.py --cli "$app/Contents/Resources/bin/cmux" \
  --socket "$("$side" socket "$name")" --runs "$runs" --think "$think" --out "$out" 2>&1 | tee "$out/run.log"
status=${PIPESTATUS[0]}
if [[ "$status" != 0 ]]; then
  while IFS= read -r log; do [[ -f "$log" ]] && tail -n 400 "$log" >"$out/$(basename "$log")"; done < <("$side" logs "$name")
fi
rm -f "$out/token-store-path"
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "CCFT exit=$status"
exit "$status"
