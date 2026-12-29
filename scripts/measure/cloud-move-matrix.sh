#!/usr/bin/env bash
# Cloud move scenario matrix: Move to Cloud and Bring Back Local through the app's own CLI, scenario by scenario
# (clean, dirty, detached HEAD, unpushed branch, a large folder, moving twice, moving during a turn, a paused machine,
# a dropped link mid-move, both sides editing, Codex with the Mac's link gone), on a side copy of a NIGHTLY or of a
# dev build of any commit, so a change is tried in minutes without waiting for a nightly.
# Leo, 2026-12-05: "can we test thru cli and whatnot? to keep testing out various scenarios without needing to wait
# for nightly/build?"
#
# The rig is cloud-move-latency.sh's: a side instance (its own bundle id, data, daemon and config; the Mac's own apps
# are untouched), signed in with the step's agent session. scripts/measure/cloud-move-matrix.py drives the copy's
# bundled `cmux` as a person's shell would, one throwaway chat and folder per scenario, on a machine of its own that it
# deletes at the end.
#
#   cmux-ci run --class light --os macos --display --sign-in agent \
#     --script scripts/measure/cloud-move-matrix.sh --ref <sha> \
#     [--arg=scenarios=clean,dirty-carry,...|light|all] [--arg=harness=claude|codex|claude,codex] \
#     [--arg=backend=staging|prod|default] [--arg=build=VERSION | --arg=dmg=URL | --arg=build-at=SHA] \
#     --artifact .build/cloud-move-matrix/report.tgz --timeout 5400
#   scenarios=LIST  comma list of scenario names (`cloud-move-matrix.py --list`), light, or all; default light
#   machine=NAME    an existing Cloud machine of the signed-in account to use (not deleted); default: make one
#   harness=LIST    the agents to run each scenario on; default claude,codex
#   large-mib=N     the large scenario's folder size in MiB (1-360, under the 384 MiB carry cap); default 360
#   build-at=SHA    no NIGHTLY: build the app (its daemon and acpmux too) at commit SHA, e.g. an unmerged PR's head
#   backend, build, dmg: as cloud-move-latency.sh
# Prints CMM lines and the matrix table; report.tgz holds matrix.json, matrix.md and every CLI answer per scenario.
# Exit 0 when every scenario passed (or was skipped), 1 when one failed, 3 for the rig.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/cloud-move-matrix"
rm -rf "$out" && mkdir -p "$out"
claude_model=stub
dmg="" build="" build_at="" backend="" machine="" scenarios=light harness=claude,codex
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    build-at=*) build_at="${arg#build-at=}" ;;
    scenarios=*) scenarios="${arg#scenarios=}" ;;
    harness=*) harness="${arg#harness=}" ;;
    backend=*) backend="${arg#backend=}" ;;
    machine=*) machine="${arg#machine=}" ;;
    laps=*) export CMM_LAPS="${arg#laps=}" ;;
    claude-model=*) claude_model="${arg#claude-model=}" ;;
    large-mib=*)
      large_mib="${arg#large-mib=}"
      [[ "$large_mib" =~ ^[0-9]{1,3}$ ]] && (( large_mib >= 1 && large_mib <= 360 )) || { echo "large-mib takes 1-360" >&2; exit 2; }
      export CMM_LARGE_MIB="$large_mib" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || { echo "CMM FAIL rig: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent)"; exit 3; }
if [[ -z "$backend" ]]; then
  project="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("project",""))' "$CMUX_CI_SIGNIN_FILE" 2>/dev/null)"
  case "$project" in
    454ecd03-1db2-4050-845e-4ce5b0cd9895) backend=staging ;;
    9790718f-14cd-4f7e-824d-eaf527a82b82) backend=prod ;;
    *) backend=default ;;
  esac
fi
[[ "$scenarios" =~ ^[a-z,-]+$ ]] || { echo "scenarios= takes a comma list of names" >&2; exit 2; }
[[ "${CMM_LAPS:-5}" =~ ^[0-9]{1,3}$ ]] || { echo "laps= takes a number" >&2; exit 2; }
[[ "$claude_model" =~ ^(stub|real)$ ]] || { echo "claude-model= takes stub or real" >&2; exit 2; }
[[ -z "$machine" || "$machine" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "machine= takes a Cloud machine name" >&2; exit 2; }
[[ "$harness" =~ ^(claude|codex)(,(claude|codex))?$ ]] || { echo "harness= takes claude, codex or both" >&2; exit 2; }
case "$backend" in staging|prod) export CMUX_NEXT_CLOUD_BACKEND="$backend" ;; default) unset CMUX_NEXT_CLOUD_BACKEND ;;
  *) echo "backend= takes staging, prod or default" >&2; exit 2 ;; esac
[[ -z "$build_at" || "$build_at" =~ ^[0-9a-f]{40}$ ]] || { echo "build-at= takes a 40-character commit sha" >&2; exit 2; }
echo "CMM host macOS $(sw_vers -productVersion) backend ${CMUX_NEXT_CLOUD_BACKEND:-default} scenarios $scenarios harness $harness"

work="$(mktemp -d "${TMPDIR:-/tmp}/cloud-move-matrix.XXXXXX")"
mkdir -p "$work/side" "$work/chat"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="movematrix"
cleanup() {
  [[ -n "${codex_stub_pid:-}" ]] && kill "$codex_stub_pid" >/dev/null 2>&1
  [[ -n "${claude_stub_pid:-}" ]] && kill "$claude_stub_pid" >/dev/null 2>&1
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
  built="$(measure_app_at_commit "$build_at" "movematrix${build_at:0:7}" "$work/at")" || { echo "CMM FAIL rig: build at $build_at"; exit 3; }
  [[ -d "$built" ]] || { echo "CMM FAIL rig: the build at $build_at printed no app"; exit 3; }
  ditto "$built" "$work/app/cmux NIGHTLY.app"
  echo "CMM app built at $build_at: $built"
else
  if [[ -n "$build" ]]; then
    [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
    dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
  fi
  if [[ -z "$dmg" ]]; then
    dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  fi
  [[ "$dmg" == https://* ]] || { echo "CMM FAIL rig: no nightly DMG in the feed"; exit 3; }
  echo "CMM dmg $dmg"
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "CMM" || { echo "CMM FAIL rig: download failed"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
  ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
  measure_detach_dmg "$mnt"; mnt=""
fi
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux move matrix" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR /CMM /'
[[ ${PIPESTATUS[0]} -eq 0 ]] || exit 3
[[ -s "$out/token-store-path" ]] || { echo "CMM FAIL rig: the copy was not signed in"; exit 3; }

eval "$("$side" env "$name")"
eval "$("$side" cli-env "$name")" || exit 3
# Each requested agent installed for the copy before its app starts, through the copy's own CLI and so the
# copy's acpmux home: a fleet Mac has no Codex (baseline run 47499008826: every codex row 'unknown harness "codex"
# ... not installed here'). Codex is cmux's managed runtime (pinned release, SHA-256 checked); Claude Code is
# installed only when no `claude` is on this host, since its installer downloads a full native build.
# Before the launch: the copy's daemon finds its agents when it starts, and a reload after did not reach it (run
# 47583277018: "daemonReloaded":false after agents-ready, every codex row 'unknown harness "codex"').
cli="$app/Contents/Resources/bin/cmux" install_fail=""
for h in ${harness//,/ }; do
  if [[ "$h" == claude ]] && { command -v claude >/dev/null || [[ -x "$HOME/.local/bin/claude" ]]; }; then continue; fi
  if ! "$cli" acp harness install "$h" --json >"$out/harness-install-$h.log" 2>&1; then
    install_fail="harness install $h: $(tail -n 1 "$out/harness-install-$h.log")"; break
  fi
  echo "CMM harness $h installed: $(tail -n 1 "$out/harness-install-$h.log")"
done
# Codex's Cloud sign-in, before the copy's daemon starts: the stub's made-up ChatGPT login imported into the copy's
# acpmux home as a Cloud-serving connection (codex-stub-home.py cloud-login). Without it run 48257106572 refused 9 of
# 10 Codex moves to Cloud "team unreachable ... not signed in". A refusal is printed and the rows run on as before.
if [[ ",$harness," == *",codex,"* && -z "$install_fail" ]]; then
  # The copy's acpmux home: cli-env names it only for a --fresh copy; otherwise it is the one the launched app's daemon
  # uses, ~/.acpmux/builds/BUNDLE-ID under the account's own home. Not the step's $HOME: a fleet step's HOME is its
  # work folder, which the launched app never sees and whose .acpmux/builds carries the work folder's writable ACL,
  # so acpmux refused it (run 48315826475: "cloud-login refused codex.import_daemon ... builds has a writable
  # extended ACL", and the first Codex move to Cloud failed "Codex is not signed in").
  login_home="${ACPMUX_HOME:-}"
  if [[ -z "$login_home" ]]; then
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)"
    account_home="$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
    [[ -n "$bundle_id" && -d "$account_home" ]] && login_home="$account_home/.acpmux/builds/$bundle_id"
  fi
  echo "CMM codex Cloud login (home ${login_home:-none}): $(ACPMUX_HOME="$login_home" python3 scripts/measure/codex-stub-home.py cloud-login "$app" 2>&1 | tail -n 1)"
fi
launch_env=()
[[ -n "${CMUX_NEXT_CLOUD_BACKEND:-}" ]] && launch_env=(--env "CMUX_NEXT_CLOUD_BACKEND=$CMUX_NEXT_CLOUD_BACKEND")
"$side" launch "$name" ${launch_env[@]+"${launch_env[@]}"} -- --skip-onboarding >&2 || exit 3
# Claude Code's model sign-in without a key on the worker: a fleet Mac has no Claude login (baseline run 47499008826:
# every claude row "Not logged in"), and none may be copied there. A "cmux models" profile runs Claude Code against
# cmux's model router, its apiKeyHelper the copy's own `cmux auth token`, so the copy's cmux sign-in (the dogfood
# account, whose team has Claude attached) signs each call. The claude rows run on it; when the add is refused, they
# run on plain claude and the refusal is in the report.
# A codex profile naming the installed program: the managed install wrote codex-runtime/current/codex under the
# copy's acpmux home and reported installed:true, yet the copy's daemon never offered a codex family (run 47602200406:
# every codex row 'unknown harness "codex"; families: chief, claude, unii; profiles: chief, claude, cmm-claude, unii').
# The copy does read its harness profiles (cmm-claude was offered), so the profile points --harness codex at the program.
if [[ ",$harness," == *",codex,"* && -s "$out/harness-install-codex.log" ]]; then
  codex_bin="$(tail -n 1 "$out/harness-install-codex.log" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("path") or "")' 2>/dev/null || true)"
  if [[ -x "$codex_bin" ]]; then
    # No real model and no real login in CI (Leo, 11-30): the codex rows answer from the model stub, as in
    # cloud-journey's --model stub. Here: a stub on this Mac and the profile's CODEX_HOME (below);
    # cloud-move-matrix.py --codex-stub sets up the same on the machine it makes.
    # A move reads and restores a Codex transcript under $HOME/.codex/sessions (cloud-ts move-git.ts findTranscript),
    # not under the profile's CODEX_HOME: run 48225688660 failed every codex move "no codex transcript for session
    # ... under $HOME" with the stub's Codex in $work/codex-home. A cmux-ci step's HOME is its own folder, so the
    # stub's Codex goes in $HOME/.codex there; a HOME whose ~/.codex holds a login or config (a person's Mac) keeps
    # it, and the stub gets the run's own folder (its moves then fail the same way, said in the report).
    # codex-stub-home.py pick-home: an earlier run's stub sign-in there is reused, a real one never touched.
    codex_home="$(python3 -I scripts/measure/codex-stub-home.py pick-home "$HOME" "$work")" || codex_home="$work/codex-home"
    echo "CMM codex home: $codex_home"
    codex_home_arg=()
    if stub="$(python3 -I scripts/measure/codex-stub-home.py local "$codex_home" "$out" 2>"$out/codex-stub.err")"; then
      codex_stub_pid="${stub##* }"
      codex_home_arg=(--home "$codex_home")
      echo "CMM codex stub: $stub"
    else
      echo "CMM codex stub refused: $(tail -n 1 "$out/codex-stub.err")"
    fi
    # The codex example is codex-acp's argv; the installed program is the codex CLI, which acpmux bridges only
    # as `codex app-server` (bare, it is the TUI: "Error: stdin is not a terminal", run 47638093411).
    if "$cli" acp harness add codex --example codex --command "$codex_bin" --arg app-server ${codex_home_arg[@]+"${codex_home_arg[@]}"} --force >"$out/codex-profile.log" 2>&1; then
      echo "CMM codex profile: $codex_bin"
    else
      echo "CMM codex profile refused: $(tail -n 1 "$out/codex-profile.log")"
    fi
  fi
fi
claude_profile=()
# cmux models is a cmux platform's /v1/inference (acpmux byo_endpoint::is_cmux_models_url); the add moves it to the
# platform that issued the copy's token. Any other URL is a plain endpoint with no key (run 47583277018: "no key",
# then every claude row "Not logged in").
cmux_models="https://cmux-platform-production.debussy.workers.dev/v1/inference"
claude_stub_arg=()
# Leo, 2026-12-08: "i have told you all to ffucking stub shit forever". The claude rows answer from the same model stub
# as the codex rows (Anthropic Messages): a profile whose endpoint is the stub on this Mac, and on the machine the
# Claude Code settings the python rig writes (--claude-stub). claude-model=real keeps the cmux models profile.
# The models are Claude Code's own aliases, which the stub answers like any name: a move sets the chat's model on the
# Cloud machine, and Claude Code checks a name it does not know with a model call there, which went to the team model
# plane and 403'd ("could not set model stub-sonnet: API error: 403 verify this Mac", runs 48225688660, 48239098361).
# An alias is taken without a call; the laps run no turn in Cloud.
if [[ ",$harness," == *",claude,"* && "$claude_model" == stub ]]; then
  if cstub="$(python3 -I scripts/measure/codex-stub-home.py local "$work/claude-home" "$out" 2>"$out/claude-stub.err")"; then
    claude_stub_pid="${cstub##* }"; claude_port="$(printf "%s\n" "$cstub" | sed -n 's/^port \([0-9]*\) .*/\1/p')"
    if printf 'cmm-stub-key\n' | "$cli" acp harness add cmm-claude --example anthropic-endpoint --base-url "http://127.0.0.1:$claude_port" \
        --model sonnet,sonnet,haiku --name "Claude (stub)" --key --force >"$out/claude-stub-profile.log" 2>&1; then
      claude_profile=(--claude-profile cmm-claude); claude_stub_arg=(--claude-stub)
      echo "CMM claude runs on the model stub (profile cmm-claude, port $claude_port)"
    else
      echo "CMM claude stub profile refused: $(tail -n 1 "$out/claude-stub-profile.log")"
    fi
  else
    echo "CMM claude stub refused: $(tail -n 1 "$out/claude-stub.err")"
  fi
fi
if [[ ",$harness," == *",claude,"* && "$claude_model" == real ]]; then
  # The add needs a model (run 47558204361: "cmux acp: model is required"); the three fill Claude Code's
  # Opus, Sonnet and Haiku slots, the first the default. They must be ids of the router's catalog
  # (cmux-platform src/server/inference/Catalog.ts): claude-* ids are 404 model.not_found there, and the
  # doctor's prompt never ended (run 47638093411, "turn did not end in 90 s").
  # No --command: an endpoint example takes id, displayName, baseUrl, model and keychainItem only (acpmux
  # harness_admin.rs add_endpoint), and refused the add with --command (run 47726671988: no profile, so every
  # claude row ran on plain claude, "Not logged in"). The profile runs the claude family's program, which the
  # same run's doctor found by PATH discovery (/Users/cmux/.local/bin/claude).
  if "$cli" acp harness add cmm-claude --example anthropic-endpoint --base-url "$cmux_models" \
      --model deepseek/deepseek-v4-flash,z-ai/glm-5.3,qwen/qwen3.7-flash \
      --name "Claude (cmux models)" >"$out/claude-cmux-models.log" 2>&1; then
    # A profile without the apiKeyHelper is a plain keyless endpoint: every turn "Not logged in" (run 47583277018).
    prof="$(sed -n 's/^wrote //p' "$out/claude-cmux-models.log" | head -n 1)"
    if [[ -n "$prof" ]] && grep -q apiKeyHelper "$prof"; then
      claude_profile=(--claude-profile cmm-claude)
      echo "CMM claude runs on cmux models (profile cmm-claude, $(grep -m1 ANTHROPIC_BASE_URL "$prof"))"
    else
      echo "CMM claude cmux models: the add wrote no cmux models profile, plain claude: $(tail -n 2 "$out/claude-cmux-models.log" | tr '\n' ' ')"
    fi
  else
    echo "CMM claude cmux models refused, plain claude: $(tail -n 1 "$out/claude-cmux-models.log")"
  fi
fi
ready=0; "$side" agents-ready "$name" --timeout 120 2>&1 | tee "$out/agents-ready.log" >&2 || ready=${PIPESTATUS[0]}
# The installs and the add above race the copy's daemon start: run 47558204361 installed Codex with
# "daemonReloaded":false and every codex row then failed 'unknown harness "codex"'. Once the daemon is up it
# reads the harness profiles again, so what was installed is offered.
echo "CMM harness reload: $("$cli" acp harness reload --json 2>&1 | tail -n 1)"
# One real prompt per agent before any row (`cmux harness doctor`: the handshake and a prompt, each step with its fix,
# never an env value). Run 47618105643 spent 300 s on every row's first turn (claude: the model API's 403, codex: no
# answer) and never said why; the doctor's own words name it, and an agent that cannot answer here is reported not
# started instead of taking the other agent's time.
harness_down=()
if [[ -z "$install_fail" && "$ready" != 2 ]]; then
  for h in ${harness//,/ }; do
    id="$h"; [[ "$h" == claude && ${#claude_profile[@]} -gt 0 ]] && id=cmm-claude
    doc_rc=0
    python3 -I -c 'import subprocess,sys
try: sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired: print("doctor: no answer in", sys.argv[1], "s"); sys.exit(124)' \
      240 "$cli" acp harness doctor "$id" --timeout 90 </dev/null >"$out/doctor-$h.log" 2>&1 || doc_rc=$?
    while IFS= read -r line; do echo "CMM doctor $h: $line"; done < <(grep -v '^[[:space:]]*$' "$out/doctor-$h.log" | tail -n 12)
    # The codex profile runs `codex app-server`, which the daemon bridges to ACP itself (codex_app_server::is_launch);
    # the doctor speaks ACP straight to the program and answers `unknown variant session/new`, and its own hint says
    # so. That is the bridge case, not a down agent: the rows are the real test.
    if [[ "$doc_rc" != 0 && "$h" == codex ]] && grep -q "not the acpmux bridge" "$out/doctor-$h.log"; then
      echo "CMM doctor $h: app-server profile, the daemon bridges it; the doctor cannot speak to it, going on"
      doc_rc=0
    fi
    if [[ "$doc_rc" != 0 ]]; then
      why="$(grep -E '^FAIL|^doctor: no answer' "$out/doctor-$h.log" | head -n 1 | tr -s ' ' | cut -c1-300)"
      harness_down+=(--harness-down "$h=${why:-doctor exit $doc_rc}")
    fi
  done
fi
if [[ -n "$install_fail" ]]; then
  echo "CMM FAIL rig: $install_fail" | tee "$out/run.log"
  status=3
elif [[ "$ready" == 2 ]]; then
  echo "CMM FAIL rig: the copy's CLI dials a daemon the copy did not start: $(tail -n 1 "$out/agents-ready.log")" | tee "$out/run.log"
  status=3
else
  python3 scripts/measure/cloud-move-matrix.py --app "$app" --control-socket "$("$side" socket "$name")" \
    --scenario "$scenarios" --harness "$harness" ${machine:+--machine "$machine"} ${claude_profile[@]+"${claude_profile[@]}"} \
    ${harness_down[@]+"${harness_down[@]}"} ${codex_stub_pid:+--codex-stub} ${claude_stub_arg[@]+"${claude_stub_arg[@]}"} --work "$work/matrix" --out "$out" 2>&1 | tee "$out/run.log"
  status=${PIPESTATUS[0]}
fi
if [[ "$status" != 0 ]]; then
  # The app's logs and the copy's agent daemon's (`side-instance.sh logs`): why a turn never ended or a move was
  # refused. The daemon's keeps more lines: a lap's moves and turns are hundreds of them.
  kept=" "
  while IFS= read -r log; do
    [[ -f "$log" ]] || continue
    case "$(basename "$log")" in
      daemon.log*) tail -n 6000 "$log" >"$out/acpmux-$(basename "$log")"; kept+="$log " ;;
      *) tail -n 400 "$log" >"$out/$(basename "$log")" ;;
    esac
  done < <("$side" logs "$name")
  # A daemon log `logs` did not name: a cmux-ci step's HOME is its own folder, but the app keeps its acpmux home under
  # the account's (side-instance.sh cli-env): run 48264688618 globbed only "$HOME" and kept no daemon log.
  account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
  for log in "$HOME"/.acpmux/builds/*"$name"*/daemon.log "$account"/.acpmux/builds/*"$name"*/daemon.log \
    ${ACPMUX_HOME:+"$ACPMUX_HOME/daemon.log"}; do
    if [[ -f "$log" && "$kept" != *" $log "* ]]; then
      tail -n 6000 "$log" >"$out/acpmux-$(basename "$(dirname "$log")").log"
    fi
  done
fi
rm -f "$out/token-store-path"
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "CMM exit=$status"
exit "$status"
