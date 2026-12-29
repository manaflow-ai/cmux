#!/usr/bin/env bash
# Move entry routes: every route that moves a chat to Cloud and back, each timed from the gesture to its first
# visible feedback (the chat's move showing in the app: the row's moving state and the "Moving..." toast are set in
# the same synchronous step, read here through `cloud.place.get`), to its first output (CLI routes) and to done, and
# whether the chat really ended where it was sent. Then each route's refusal (Bring Back Local of a chat already
# here, Move to Cloud of an unknown chat): it must fail loudly (non-zero, a message) and fast.
# Leo, 2026-12-03: "Make sure we have the proper entry routes and they're all blazingly fast and reliable"
# Budget: first feedback <= 200 ms; a silent wait is a bug.
#
# Routes (both directions each):
#   app         control socket `action.run cloudMove|cloudBringBack --target tab:X` with the user origin: the one
#               dispatch the palette (`palette.run` forwards to it), the chat's context menu, the File menu, the
#               keyboard shortcut and the chat header's location picker share
#   cli-move    `cmux move SESSION --to MACHINE|here --json`
#   cli-cloud   `cmux cloud move --target tab:X --machine machine:M` / `cmux cloud bring-back --target tab:X`
#               (the MCP tools app_cloud_move / app_cloud_bring_back are these verbs)
#   chat-move   `cmux chat move SESSION --on cloud|local --json` (acpmux's place, not the app's move)
# Not drivable headless: the sidebar drag (SidebarBridge -> ChatMoveDrop -> the same cloudMove/cloudBringBack).
# No route exists: deeplink.
#
# The rig is chat-move-nightly-readback.sh's: a side copy of a NIGHTLY (or a dev build of a commit), signed in with
# the step's agent session, on a Cloud machine of the run's own, deleted at the end.
#
#   cmux-ci run --class light --os macos --display --sign-in agent \
#     --script scripts/measure/move-entry-routes.sh --ref <sha> \
#     [--arg=rounds=N] [--arg=routes=app,cli-move,cli-cloud,chat-move] [--arg=backend=staging|prod|default] \
#     [--arg=build=VERSION | --arg=dmg=URL | --arg=build-at=SHA] \
#     --artifact .build/move-entry-routes/report.tgz --timeout 3600
# No fleet Mac holds the agent account; from any Mac, the signed-in route is the readback workflow (production):
#   gh workflow run chat-move-nightly-readback.yml --ref feat-cmux-next -f check=move-entry-routes
# Prints MER lines, a table (route, direction, first feedback ms, first output ms, done ms, landed), and
# MOVE_ENTRY_ROUTES {json}; report.tgz holds result.json and summary.md. Exit 0 when every route moved both ways and
# every refusal was loud, 1 otherwise, 3 rig.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/move-entry-routes"
rm -rf "$out" && mkdir -p "$out"
dmg="" build="" build_at="" rounds=2 backend="" routes=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    build-at=*) build_at="${arg#build-at=}" ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    routes=*) routes="${arg#routes=}" ;;
    backend=*) backend="${arg#backend=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || { echo "MER FAIL rig: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent)"; exit 3; }
if [[ -z "$backend" ]]; then
  project="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("project",""))' "$CMUX_CI_SIGNIN_FILE" 2>/dev/null)"
  case "$project" in
    454ecd03-1db2-4050-845e-4ce5b0cd9895) backend=staging ;;
    9790718f-14cd-4f7e-824d-eaf527a82b82) backend=prod ;;
    *) backend=default ;;
  esac
fi
[[ "$rounds" =~ ^[0-9]+$ && "$rounds" -ge 1 && "$rounds" -le 10 ]] || { echo "rounds=N takes 1..10" >&2; exit 2; }
case "$backend" in staging|prod) export CMUX_NEXT_CLOUD_BACKEND="$backend" ;; default) unset CMUX_NEXT_CLOUD_BACKEND ;;
  *) echo "backend= takes staging, prod or default" >&2; exit 2 ;; esac
[[ -z "$build_at" || "$build_at" =~ ^[0-9a-f]{40}$ ]] || { echo "build-at= takes a 40-character commit sha" >&2; exit 2; }
echo "MER host macOS $(sw_vers -productVersion) backend ${CMUX_NEXT_CLOUD_BACKEND:-default} rounds $rounds"

. scripts/measure/remove-scratch.sh
work="$(mktemp -d "${TMPDIR:-/tmp}/move-entry-routes.XXXXXX")"
mkdir -p "$work/side" "$work/chat"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="moveroutes"
cleanup() {
  # Runs under set -u and keeps the step's exit code: every line tolerates an unset name and its own failure.
  if [[ -n "${app:-}" && -n "${config:-}" ]]; then
    python3 scripts/measure/cloud-mvp-nightly-readback.py keychain-end \
      --app "$app" --config "$config" --out "${out:-}" >/dev/null 2>&1 || true
  fi
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  if [[ -n "${mnt:-}" ]]; then measure_detach_dmg "$mnt" || true; fi
  measure_remove_scratch "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$work/app"
if [[ -n "$build_at" ]]; then
  . scripts/measure/app-at-commit.sh
  built="$(measure_app_at_commit "$build_at" "moveroutes${build_at:0:7}" "$work/at")" || { echo "MER FAIL rig: build at $build_at"; exit 3; }
  [[ -d "$built" ]] || { echo "MER FAIL rig: the build at $build_at printed no app"; exit 3; }
  ditto "$built" "$work/app/cmux NIGHTLY.app"
  echo "MER app built at $build_at: $built"
else
  if [[ -n "$build" ]]; then
    [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
    dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
  fi
  if [[ -z "$dmg" ]]; then
    dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  fi
  [[ "$dmg" == https://* ]] || { echo "MER FAIL rig: no nightly DMG in the feed"; exit 3; }
  echo "MER dmg $dmg"
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "MER" || { echo "MER FAIL rig: download failed"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
  ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
  measure_detach_dmg "$mnt"; mnt=""
fi
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux move entry routes" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

# The small folder the chat works in: one file, a git repo, nothing of the Mac's own.
folder="$work/chat/move-routes-demo"
mkdir -p "$folder"
printf '# move routes demo\n\nA small folder for the move entry route timing.\n' >"$folder/README.md"
git -C "$folder" init -q && git -C "$folder" add -A \
  && git -C "$folder" -c user.name=readback -c user.email=readback@example.invalid commit -qm init

python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR /MER /'
[[ ${PIPESTATUS[0]} -eq 0 ]] || exit 3
[[ -s "$out/token-store-path" ]] || { echo "MER FAIL rig: the copy was not signed in"; exit 3; }

eval "$("$side" env "$name")"
eval "$("$side" cli-env "$name")" || exit 3
launch_env=()
[[ -n "${CMUX_NEXT_CLOUD_BACKEND:-}" ]] && launch_env=(--env "CMUX_NEXT_CLOUD_BACKEND=$CMUX_NEXT_CLOUD_BACKEND")
"$side" launch "$name" ${launch_env[@]+"${launch_env[@]}"} -- --skip-onboarding >&2 || exit 3
ready=0; "$side" agents-ready "$name" --timeout 120 2>&1 | tee "$out/agents-ready.log" >&2 || ready=${PIPESTATUS[0]}
if [[ "$ready" == 2 ]]; then
  echo "MER FAIL rig: the copy's CLI dials a daemon the copy did not start: $(tail -n 1 "$out/agents-ready.log")" | tee "$out/run.log"
  status=3
else
  python3 scripts/measure/move-entry-routes.py --app "$app" --folder "$folder" --out "$out" --rounds "$rounds" \
    ${routes:+--routes "$routes"} \
    --control-socket "$("$side" socket "$name")" 2>&1 | tee "$out/run.log"
  status=${PIPESTATUS[0]}
fi
if [[ "$status" != 0 ]]; then
  while IFS= read -r log; do [[ -f "$log" ]] && tail -n 400 "$log" >"$out/$(basename "$log")"; done < <("$side" logs "$name")
fi
rm -f "$out/token-store-path"
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "MER exit=$status"
exit "$status"
