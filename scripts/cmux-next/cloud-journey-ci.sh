#!/usr/bin/env bash
# The Cloud journey in CI (backend.yml journey-* jobs, cmux-platform's deploys): TARGET is a
# cloud-journey.ts --backend name (preview-N, staging, prod). Runs it as the agent test account's own
# team, then as PRODUCT_TEAM when set (the never-pause path a product team takes), and writes each
# run's step table to the job summary. No agent test account in this environment (an empty pair: a missing or
# misnamed secret, as backend.yml journey-preview's CMUX_JOURNEY_DEV_STACK_* was, cmuxterm-hq#8702) is an
# error and exit 1, verdict not-run: a journey never skips silently. A baseline (below) still exits 0.
#
# Around a deploy (cmux-vm.yml; cloud-machine-channel-journey.yml for the Cloud machine
# channel): JOURNEY_PHASE=baseline before it (never fails the job), then
# JOURNEY_PHASE=after: exit 3 when a step that passed on the baseline fails now (the deploy's own red,
# which rolls the Worker back), 1 for a red that was already red before, 0 when green.
#
# A run that fails is run once more, about 15 s later, on a new machine, and the second run's steps
# are the ones judged: staging's VM API answers 502 vm_unavailable / 503 for a minute or two at a time
# (cmux-vm.yml runs 42598365007, 42595583910, 42576481526: the baseline green 90 s earlier, no step of the
# deploy's own), and each such blip rolled a good Worker back and left its deploy unproven. A real
# regression fails both runs and still rolls back. Two runs of about 70 s fit the 5 min the gate allows.
# The first run's failure stays in the summary and in a warning, so a flake is never silent.
#
# Every run but a baseline ends with one annotation titled "Cloud journey verdict", message
# `target=TARGET result=pass|red|regressed|not-run`: NOW's cloud_deploy_gate (cmuxterm-hq
# tools/fleet-reconcilers/now_cloud_deploy_gate.py) counts a deploy as proven only by a pass verdict in
# its run, because a step's own conclusion is green on "not run" and on an old red.
set -euo pipefail
: "${TARGET:?TARGET is a cloud-journey.ts --backend name}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="${RUNNER_TEMP:-$(mktemp -d)}/cloud-journey"
summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
verdict() { # result
  [ "${JOURNEY_PHASE:-}" = baseline ] && return 0
  echo "::notice title=Cloud journey verdict::target=$TARGET result=$1"
  # The same verdict as step outputs, for cmux-vm.yml's journey-proof-<env> jobs (cloud-journey-proof-record.sh).
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "verdict=$1"; echo "verdict_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } >> "$GITHUB_OUTPUT"
  fi
}
if [ -z "${CMUX_DOGFOOD_STACK_EMAIL:-}" ] || [ -z "${CMUX_DOGFOOD_STACK_PASSWORD:-}" ]; then
  echo "::error title=Cloud journey cannot run::this job's environment holds no agent test account: CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD are empty (a missing or misnamed secret, or an environment that does not hold the pair)"
  printf 'Cloud journey on `%s` not run: no agent test account in this environment (a missing or misnamed secret).\n' "$TARGET" >> "$summary"
  verdict not-run
  # A baseline never fails its job; the run after the deploy fails on the same empty pair.
  [ "${JOURNEY_PHASE:-}" = baseline ] && exit 0
  exit 1
fi
phase="${JOURNEY_PHASE:-}"
# The cmux-platform commit this journey ran against: its machines are created and claimed by the platform behind
# cloud-api. cmux-platform#3529 (cmux#75518, cmux#75520) deleted every platform-side journey, so this verdict is the
# only one left on a platform commit; NOW's cloud_deploy_gate reads it from LIVE_TITLE ("Cloud journey live commit",
# `target=T commit=<sha|unknown>`), the same annotation journey-live.yml wrote. Read before and after the run;
# `unknown` when they differ (a platform deploy landed mid-run) or health did not answer.
platform_health() {
  case "$TARGET" in
    staging) echo https://cmux-platform-staging.debussy.workers.dev/v1/health ;;
    prod) echo https://cmux-platform-production.debussy.workers.dev/v1/health ;;
  esac
}
platform_commit() {
  local url; url="$(platform_health)"
  [ -n "$url" ] || return 0
  curl -s -m 10 -o /dev/null -D - "$url" 2>/dev/null | tr -d '\r' \
    | awk -F': *' 'tolower($1) == "x-cmux-commit" && $2 ~ /^[0-9a-f]+$/ && length($2) == 40 { print $2; exit }' || true
}
platform_before=""
if [ "$phase" != baseline ]; then platform_before="$(platform_commit)"; fi
platform_live() {
  [ "$phase" = baseline ] && return 0
  [ -n "$(platform_health)" ] || return 0
  local after; after="$(platform_commit)"
  local commit=unknown
  if [ -n "$platform_before" ] && [ "$platform_before" = "$after" ]; then commit="$after"; fi
  echo "::notice title=Cloud journey live commit::target=$TARGET commit=$commit"
}
status=0
regressed=0
# Set when a failed run's final attempt has a red that is not capacity (cloud-journey.ts --capacity-only): a run the
# platform only turned away (the team's machines all in use by other journeys, a create refused at the cap, a rate
# limit) says nothing about the deploy, so the verdict is not-run, which NOW's cloud_deploy_gate skips, not red,
# which outweighs every older pass (cmux-vm.yml run 46001354720: quota_headroom 5/5 on both attempts while
# cmux-platform's deploy journeyed on the same team). cmux-platform journey-after-deploy.sh reads the same codes so.
own_red=0
# JOURNEY_DEADLINE_EPOCH (backend.yml journey-staging: its job's start plus 47 min): the epoch second the whole
# script must be done by, so a slow run ends as a red with its summary and verdict instead of a step-timeout kill
# with neither. Each journey run is stopped (SIGTERM, which runs its cleanup) JOURNEY_TAIL_S before it, and a
# failed run is run again only when the time left holds another run as long as the first one: run 45874526877's
# first pass took 1702 s of a 32 min step, and its retry was killed 3 min in, with no verdict. Unset, no bound.
tail_s="${JOURNEY_TAIL_S:-120}"
left_s() { echo $(( JOURNEY_DEADLINE_EPOCH - $(date +%s) - tail_s )); }
bounded() { # command... (under the deadline when one is set)
  if [ -z "${JOURNEY_DEADLINE_EPOCH:-}" ]; then "$@"; return; fi
  local left; left="$(left_s)"
  if [ "$left" -le 0 ]; then echo "::warning title=Cloud journey::no time left before the job's deadline; not run"; return 124; fi
  timeout --signal=TERM --kill-after=90 "$left" "$@"
}
room_for_retry() { # first run's seconds; true when another run that long fits before the deadline
  [ -z "${JOURNEY_DEADLINE_EPOCH:-}" ] && return 0
  local need=$(( $1 + ${JOURNEY_RETRY_DELAY_S:-15} )) left; left="$(left_s)"
  if [ "$left" -lt "$need" ]; then
    echo "::warning title=Cloud journey not retried::$TARGET ${phase:+$phase }$2: the first run took $1 s and $left s are left before the job's deadline; judged on the first run"
    return 1
  fi
}
# JOURNEY_RUST=1 (backend.yml journey-staging): the journey's core again on the shipped client,
# `cmux cloud journey` in CMUX_PATH (cmux-tui cli/cloud_journey.rs; cmuxterm-hq ARCHITECTURE-2026-11 M1b):
# create machine, running, first exec, model stub, pass Claude login, start agent, send chat, reply,
# delete. Its red is the job's red, retried once like the TS run. The rest of the journey (listed, pause
# and resume, carrier, later turns, daemon restart, clean room, gateway, GitHub) is still the TS script's.
# The summary ends with both drivers' times for the steps they share, from the same job and runner.
rust_run() { # label, ts dir, extra args...
  local label="$1" ts="$2"; shift 2
  local dir="$ts-rust"
  local args=(cloud journey --backend "$TARGET" --out "$dir")
  if [ "${JOURNEY_MODEL:-}" = stub ]; then args+=(--model-stub "$here/../../tests/fixtures/model-stub/model_stub.py"); fi
  local t0; t0="$(date +%s)"
  if ! bounded "$CMUX_PATH" "${args[@]}" "$@"; then
    if ! room_for_retry $(( $(date +%s) - t0 )) "$label (Rust driver)"; then
      status=1; own_red=1
    else
      { printf '### %s%s, Rust driver (first run, failed; run again)\n\n' "${phase:+$phase: }" "$label"; cat "$dir/summary.md" 2>/dev/null || echo "(no summary written)"; echo; } >> "$summary"
      echo "::warning title=Cloud journey retried::$TARGET ${phase:+$phase }$label (Rust driver) failed once; running it again"
      rm -rf "$dir.first" && mv "$dir" "$dir.first" && mkdir -p "$dir"
      sleep "${JOURNEY_RETRY_DELAY_S:-15}"
      if bounded "$CMUX_PATH" "${args[@]}" "$@"; then :; else status=1; own_red=1; fi
    fi
  fi
  { printf '### %s%s, Rust driver (cmux cloud journey)\n\n' "${phase:+$phase: }" "$label"; cat "$dir/summary.md" 2>/dev/null || echo "(no summary written)"; echo; } >> "$summary"
  python3 -I - "$ts/journey.json" "$dir/journey.json" >> "$summary" 2>/dev/null <<'PY' || true
import json, sys
ts, rs = (json.load(open(p))["steps"] for p in sys.argv[1:3])
t = {s["step"]: s for s in ts}
rows, tt, rt = [], 0, 0
for s in rs:
    o = t.get(s["step"])
    if not o or s["status"] != "pass" or o["status"] != "pass" or s["step"] == "sign in (agent test account)":
        continue
    rows.append(f"| {s['step']} | {o['ms']} | {s['ms']} |")
    tt += o["ms"]; rt += s["ms"]
print("Driver times, the steps both passed (same job, same runner):\n\n| step | TS ms | Rust ms |\n|---|---:|---:|")
print("\n".join(rows)); print(f"| **total** | **{tt}** | **{rt}** |\n")
PY
}
# Each failed step of a run's final attempt as an error annotation on the run page, so the red's cause is one click
# from the NOW red and the deploy gate (cmuxterm-hq now_cloud_deploy_gate.py) instead of a 20 min log: run
# 45708085975 (cmux-vm staging unproven, 2026-11-25) showed only "Process completed with exit code 1", and its
# three causes (a create never settled, a turn after resume not signed in, prod quota full) sat in the log.
# At most three steps, each detail cut at 300 characters. Reading journey.json never fails the journey.
annotate_failed() { # label, run dir
  python3 -I - "$TARGET" "${phase:+$phase }$1" "$2/journey.json" 2>/dev/null <<'PY' || true
import json, sys
target, label, path = sys.argv[1:4]
esc = lambda t: t.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
try:
    steps = json.load(open(path, encoding="utf-8")).get("steps") or []
except Exception:
    steps = []
failed = [s for s in steps if isinstance(s, dict) and s.get("status") == "fail"]
if not failed:
    print(f"::error title=Cloud journey failed::target={target} {esc(label)}: no failed step recorded (journey.json missing or unread; see the job summary)")
for s in failed[:3]:
    detail = " ".join(str(s.get("detail") or "").split())[:300]
    print(f"::error title=Cloud journey failed::target={target} {esc(label)}: {esc(str(s.get('step')))} :: {esc(detail)}")
if len(failed) > 3:
    print(f"::error title=Cloud journey failed::target={target} {esc(label)}: {len(failed) - 3} more failed step(s) in the job summary")
PY
}
run() { # label, extra args...
  local label="$1"; shift
  local dir="$out/${phase:+$phase-}$label"
  mkdir -p "$dir"
  local args=(--backend "$TARGET" --out "$dir")
  # The credentialed staging job supplies a Linux cmux-tui so the link path is exercised.
  # Keep the existing sync skip for app-less jobs, and let the caller select the model used
  # by the guest chat (the staging smoke uses the local model stub, never a real credential).
  # JOURNEY_SKIP (comma list, cloud-journey.ts --skip): cells the caller leaves out. One --skip: the journey reads the
  # first, so the sync skip joins it. A deploy gate can pass keys: the clean-room walk is report-only there (no verdict
  # reads it) yet takes minutes of each journey; the scheduled journeys still walk it.
  local skip="${JOURNEY_SKIP:-}"
  if [ -n "${CMUX_PATH:-}" ]; then args+=(--cmux "$CMUX_PATH"); else skip="sync${skip:+,$skip}"; fi
  if [ -n "$skip" ]; then args+=(--skip "$skip"); fi
  if [ -n "${JOURNEY_MODEL:-}" ]; then args+=(--model "$JOURNEY_MODEL"); fi
  # JOURNEY_LIVE: the live window (cloud-journey.ts --live-until), e.g. "image-roll 780": a chat kept turning until the
  # backend's boot image changes, at most that many seconds. Unset: no live window, as before.
  if [ -n "${JOURNEY_LIVE:-}" ]; then
    read -r live_until live_max <<< "$JOURNEY_LIVE"
    args+=(--live-until "$live_until" --live-max "${live_max:-780}")
  fi
  # cmux-autocloud (RFD 0139) chats over the carrier after the journey's own dial; needs --cmux.
  if [ -n "${AUTOCLOUD_TUI_PATH:-}" ] && [ -n "${CMUX_PATH:-}" ]; then args+=(--autocloud-tui "$AUTOCLOUD_TUI_PATH"); fi
  local t0 failed=0; t0="$(date +%s)"
  if ! bounded bun "$here/cloud-journey.ts" "${args[@]}" "$@"; then
    if ! room_for_retry $(( $(date +%s) - t0 )) "$label"; then
      status=1; failed=1
    else
      { printf '### %s%s (first run, failed; run again)\n\n' "${phase:+$phase: }" "$label"; cat "$dir/summary.md" 2>/dev/null || echo "(no summary written)"; echo; } >> "$summary"
      echo "::warning title=Cloud journey retried::$TARGET ${phase:+$phase }$label failed once; running it again (first run's steps in the job summary)"
      rm -rf "$dir.first" && mv "$dir" "$dir.first" && mkdir -p "$dir"
      sleep "${JOURNEY_RETRY_DELAY_S:-15}"  # sleep-ok: backoff before the one retry
      if bounded bun "$here/cloud-journey.ts" "${args[@]}" "$@"; then :; else status=1; failed=1; fi
    fi
  fi
  if [ "$failed" = 1 ]; then
    annotate_failed "$label" "$dir"
    if bun "$here/cloud-journey.ts" --capacity-only "$dir/journey.json"; then
      echo "::warning title=Cloud journey not run::$TARGET ${phase:+$phase }$label: every red is capacity (the team had no room or was rate limited), not this commit's"
    else
      own_red=1
    fi
  fi
  { printf '### %s%s\n\n' "${phase:+$phase: }" "$label"; cat "$dir/summary.md" 2>/dev/null || echo "(no summary written)"; echo; } >> "$summary"
  # The send's Chrome trace (Perfetto), where journey-live uploads it: $RUNNER_TEMP/<target>/send-trace.json for the
  # test team's run, send-trace-<phase-label>.json for the others. Tracing never fails the journey.
  if [ -f "$dir/send-trace.json" ] && [ -n "${RUNNER_TEMP:-}" ]; then
    local name=send-trace.json
    [ "${phase:+$phase-}$label" = test-team ] || name="send-trace-${phase:+$phase-}$label.json"
    { mkdir -p "$RUNNER_TEMP/$TARGET" && cp "$dir/send-trace.json" "$RUNNER_TEMP/$TARGET/$name"; } || true
  fi
  if [ "${JOURNEY_RUST:-}" = 1 ] && [ -n "${CMUX_PATH:-}" ]; then rust_run "$label" "$dir" "$@"; fi
  if [ "$phase" = after ]; then
    # Only exit 3 is a proven green-to-red step. Exit 4 is a capacity-only red (no machine available, or rate
    # limited: cloud-journey.ts capacityOnly), the platform's load and never the deploy's; any other nonzero exit
    # is the compare itself failing. Neither rolls the deploy back.
    # No baseline, no rollback: "regressed" means a step green on the baseline is red now, and with no baseline
    # nothing was seen green. The verdict is then red (never proven), not regressed. The channel's baseline job
    # cancels in progress per ref, so under steady pushes it almost never finishes: run 46207725851 (26579025,
    # 2026-11-29) had none, its reply step went red on "No cmux inference gateway is online for this team" (the
    # test team's setup, red on any build), and the settle moved the Cloud machine channel back 25 commits for
    # 8 min (01:28-01:36Z), past the 60 min merge-to-channel bound.
    local rc=0
    if [ ! -s "$out/baseline-$label/journey.json" ]; then
      rc=5
      echo "no baseline journey for $label: a red here is red, not regressed (no rollback)" > "$dir/compare.txt"
    else
      bun "$here/cloud-journey.ts" --compare "$out/baseline-$label/journey.json" "$dir/journey.json" > "$dir/compare.txt" 2>&1 || rc=$?
    fi
    cat "$dir/compare.txt" >> "$summary"
    if [ "$rc" = 3 ]; then regressed=1
    elif [ "$rc" = 5 ]; then echo "::warning title=Cloud journey::$label has no baseline journey; a red is not a regression, not rolling back"
    elif [ "$rc" = 4 ]; then echo "::warning title=Cloud journey::capacity-only red (no machine available or rate limited); not rolling back"
    elif [ "$rc" != 0 ]; then echo "::warning title=Cloud journey::compare failed (exit $rc); not rolling back"; fi
  fi
}
# Production in the cmux-next-cloud-journey environment (cmux-vm.yml journey-production): the production probe account's
# sweep (cloud-test-sweep.ts, the same run cloud-prod-test-sweep.yml dispatches: machines paused or idle past 6 h)
# before the first run, the way the HQ app-chat probe sweeps before its first row. Run 48857611300 (2026-12-11) went
# red on both attempts at the capacity preflight, quota_machines held 80/80 with 0 leaving soon: Cloud chat leases
# left on the account, which only that manual workflow deletes. A sweep that fails is a warning, never the journey's
# red; it is bounded so a hung sweep cannot eat the journey's time.
if [ "$TARGET" = prod ] && [ "${CMUX_SWEEP_ENVIRONMENT:-}" = cmux-next-cloud-journey ]; then
  sweep_bound=()
  if command -v timeout >/dev/null 2>&1; then sweep_bound=(timeout --signal=TERM --kill-after=15 "${JOURNEY_SWEEP_TIMEOUT_S:-180}"); fi
  if ${sweep_bound[@]+"${sweep_bound[@]}"} bun "$here/cloud-test-sweep.ts" --backend prod --production-probe-account --min-age-hours 6 --out "$out/sweep"; then
    { printf '### probe account sweep (before the journey)\n\n'; cat "$out/sweep/summary.md" 2>/dev/null || echo "(no summary written)"; echo; } >> "$summary"
  else
    echo "::warning title=Cloud journey sweep::the production probe account's sweep failed (exit $?); the journey runs anyway, and its capacity preflight says what is held"
  fi
fi
run test-team
if [ -n "${PRODUCT_TEAM:-}" ]; then
  run product-team --team "$PRODUCT_TEAM"
fi
if [ "$phase" = baseline ]; then exit 0; fi
platform_live
if [ "$regressed" = 1 ]; then verdict regressed; exit 3; fi
if [ "$status" = 0 ]; then verdict pass; elif [ "$own_red" = 0 ]; then verdict not-run; else verdict red; fi
exit "$status"
