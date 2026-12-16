#!/usr/bin/env bash
# Cua Driver Bench v2 in a macOS 26 VM (HQ#7146 G3a; scripts/measure/cu-driver-eval/README.md,
# "Bench"). This first stage brings the VM up and reports what the guest has. It takes the pinned
# Lume and the pinned trycua/macos-tahoe-cua image (macOS 26.5.2 with SIP off, the image Cua's
# registered runs used), clones it for this run (an APFS clone: the base image is never changed),
# sets 6 CPUs, 12 GB and a 1920x1080 display, boots it headless, and over SSH records the guest's
# macOS, display, SIP, Xcode tools, Homebrew, Python, Node, git, and whether it reaches the model route.
# Then it stops and deletes the clone. Run it alone on a macOS 26 worker with room for the image
# (about 23 GB to pull, 160 GB sparse on disk):
#   cmux-ci run --class exclusive --measurement --label measure --label macos-26 \
#     --script scripts/measure/cu-driver-bench.sh --ref SHA --artifact artifacts/cu-driver-bench.tgz \
#     [--target-worker aws-m4pro-8] [--arg=base_url=http://HOST:PORT] --timeout 7200
# base_url= is the team's Claude route (as scripts/measure/team-eval.sh takes it), reached from this
# worker; the step checks it answers before anything else and stops when it does not. Output: CU-DRIVER-BENCH lines and artifacts/cu-driver-bench.tgz
# (cu-driver-bench/vm.json and the Lume logs). Exit 0 when vm.json was written, else 4.
#
# suite=input-ab [reps=N] [drivers=a,b] then runs the input A/B (cu-driver-eval.sh) in the guest,
# where SIP is off, so the A/B's own executables can be granted Accessibility, event posting and
# screen capture (cu-driver-eval/tcc-grant.sh); no fleet worker's step holds those grants. It runs in
# the guest user's login session, as a LaunchAgent, so its windows are real windows on the guest's
# 1920x1080 display. Its artifact is then artifacts/cu-driver-eval.tgz, as on a console Mac, with
# vm.json added; its exit status is the A/B's.
#
# suite=route base_url=http://HOST:PORT gives the guest's Claude Code that route, the way the bench's
# agent will reach its model: the guest stays off the team's network, and an `ssh -R` from this worker
# makes the guest's 127.0.0.1:4016 the route (nothing on the worker listens beyond its loopback). It
# installs the pinned Claude Code in the guest, writes ANTHROPIC_BASE_URL and the route's placeholder
# token into the clone's managed Claude Code settings (read whatever --setting-sources says; never in
# the image, never logged), and runs one `claude -p` with the bench's scrubbed environment. A 529 or
# overloaded answer is retried with backoff and counted apart (vm.json route.retries). Exit 0 when the
# guest's claude answered, else 4.
#
# suite=bench-v2 base_url=... gives the guest that route, then runs Cua Driver Bench v2 (trycua/cua
# libs/cua-driver-bench, from its pinned source) in the guest's session with the drivers, through
# cu-driver-eval.sh bench=: bench=preflight (the default) or bench=run, condition=background|foreground,
# reps= runs per task, tasks=A,B, and waive=REGEX[;REGEX] (no spaces) for preflight checks that fit
# only the bench's own builds. Its artifact and exit status are cu-driver-eval's, as for input-ab.
#
# suite=arena base_url=... runs the computer-use arena (cu-driver-eval/arena/README.md): every engine
# (arms=cmux-cua,cua-driver-0.38.0,cu-fast,cu-rewrite,chief-desktop) with every harness model
# (harness=claude:claude-opus-5-5,codex:gpt-6-astra) on its task suite (arena_tasks=a,b; all by
# default), reps= runs per task. The engines that exist only as open PRs are built on this worker
# first, at the commits pins.json arena.engines names (or cu_fast=SHA cu_rewrite=SHA
# chief_desktop=SHA), and copied into the guest with the pinned Claude Code and Codex. budget_s=
# is the step's --timeout, so the guest's run ends in time for its results to come back.
#
# suite=latency runs the per-call latency bench (cu-bench/README.md) in the same guest, on the same
# engines the arena assembles (arms=, cu_fast=, cu_rewrite=), with no model and no route: reps=
# rounds of every op against Calculator.
#
# suite=pull stops after the image stage: it fetches the pinned Lume and pulls the pinned image into this
# worker's Lume home when the checked base is missing (vm.json image.pull_s; 0 when the base was already
# there), then exits 0 with no VM booted. A lane host that runs suite=cueval pre-pulls with it off the
# eval's clock (cmux-infra tools/cu_eval_daily.py prepull): a cold pull took 4692 s on 2026-12-16.
#
# hold_s=N keeps the guest up for up to N seconds after the suite, for an agent that does the agent tier
# itself by computer use (cmux-infra tools/cu_eval_daily.py: the helper is the agent). hold.env beside
# the run's log names the guest's IP and the run's key; touching hold.release ends the hold early.
# suite=cueval base_url=... runs the CU hill-climb suite (evals/computer-use, its macOS prereg: 20 tasks
# x reps=3 trials, arm cmux-cu, claude opus) against the newest NEXT Nightly installed in the guest
# (cu-driver-eval/cueval-guest.sh); arena_tasks=a,b or another reps= runs it unregistered. The
# artifact cu-driver-eval.tgz holds cueval/results.jsonl and calls.jsonl (cmuxterm-hq
# tools/fleet-reconcilers/cu_suite_ondemand.py runs and summarizes it). cu_cli=SHA (a full sha) builds
# acpmux at that commit on this worker (arena/build-engines.sh cu-cli) and the agent's Computer Use MCP
# server is its `computer-use-mcp` instead of the Nightly's `cmux computer-use mcp`: the same bridge, which
# answers tools/list from the catalog compiled into it (cmux-computer-use src/tools.rs), so a tool
# description change at SHA reaches the agent. Calls still run in the Nightly's worker (cmux Helper.app's
# cmux-screen-sharing links the engine), so an engine behaviour change needs a Nightly that has it.
# Before the agent tier, the guest runs cueval's no-model tiers (tools: every tool case, the agent cursor
# on screen among them; multi-agent: leases, waiting and parallel-no-thrash) against the same Nightly,
# into cueval/tool-tier.jsonl and multi-agent.jsonl. A route that does not answer stops only the agent
# tier: the no-model tiers still run, and vm.json keeps the route's reason as "blocked" (exit 4).
set -uo pipefail
started_at=$(date +%s)
base_url="" suite=probe reps=3 drivers="cmux-cua,cua-driver-0.38.0" bench=preflight condition=background tasks="" waive=""
arms="" harness="" arena_tasks="" cu_fast="" cu_rewrite="" chief_desktop="" cu_cli="" budget_s=7200
for arg in "$@"; do
  case "$arg" in
    base_url=*) base_url="${arg#base_url=}" ;;
    suite=*) suite="${arg#suite=}" ;;
    reps=*) reps="${arg#reps=}" ;;
    drivers=*) drivers="${arg#drivers=}" ;;
    bench=*) bench="${arg#bench=}" ;;
    condition=*) condition="${arg#condition=}" ;;
    tasks=*) tasks="${arg#tasks=}" ;;
    waive=*) waive="${arg#waive=}" ;;
    arms=*) arms="${arg#arms=}" ;;
    harness=*) harness="${arg#harness=}" ;;
    arena_tasks=*) arena_tasks="${arg#arena_tasks=}" ;;
    cu_fast=*) cu_fast="${arg#cu_fast=}" ;;
    cu_rewrite=*) cu_rewrite="${arg#cu_rewrite=}" ;;
    chief_desktop=*) chief_desktop="${arg#chief_desktop=}" ;;
    cu_cli=*) cu_cli="${arg#cu_cli=}" ;;
    budget_s=*) budget_s="${arg#budget_s=}" ;;
    hold_s=*) hold_s="${arg#hold_s=}" ;;
    *) echo "cu-driver-bench.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ "$suite" == probe || "$suite" == input-ab || "$suite" == route || "$suite" == bench-v2 || "$suite" == arena || "$suite" == latency || "$suite" == cueval || "$suite" == pull ]] || { echo "cu-driver-bench.sh: suite= is probe, input-ab, route, bench-v2, arena, latency, cueval or pull" >&2; exit 2; }
[[ "$arms" =~ ^[a-z0-9.,-]*$ && "$arena_tasks" =~ ^[a-z0-9,-]*$ && "$harness" =~ ^[a-z0-9.,:-]*$ ]] || { echo "cu-driver-bench.sh: arms=, arena_tasks= and harness= are comma lists" >&2; exit 2; }
for sha in "$cu_fast" "$cu_rewrite" "$chief_desktop" "$cu_cli"; do [[ -z "$sha" || "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "cu-driver-bench.sh: an engine commit is a full sha" >&2; exit 2; }; done
[[ -z "$cu_cli" || "$suite" == cueval ]] || { echo "cu-driver-bench.sh: cu_cli= is for suite=cueval" >&2; exit 2; }
[[ "$budget_s" =~ ^[0-9]{4,5}$ ]] || { echo "cu-driver-bench.sh: budget_s= is the step's timeout in seconds" >&2; exit 2; }
[[ "$bench" == preflight || "$bench" == run ]] || { echo "cu-driver-bench.sh: bench= is preflight or run" >&2; exit 2; }
[[ "$condition" == background || "$condition" == foreground ]] || { echo "cu-driver-bench.sh: condition= is background or foreground" >&2; exit 2; }
[[ "$tasks" =~ ^[A-Z0-9,-]*$ ]] || { echo "cu-driver-bench.sh: tasks= is a comma list of task ids" >&2; exit 2; }
[[ "$waive" =~ ^[^[:space:]\'\"]*$ ]] || { echo "cu-driver-bench.sh: waive= has no spaces or quotes" >&2; exit 2; }
[[ "$reps" =~ ^[1-9][0-9]?$ ]] || { echo "cu-driver-bench.sh: reps= is 1..99" >&2; exit 2; }
[[ "$drivers" =~ ^[a-z0-9.,-]*$ ]] || { echo "cu-driver-bench.sh: drivers= is a comma list of names" >&2; exit 2; }
[[ -z "$base_url" || "$base_url" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || { echo "cu-driver-bench.sh: base_url=http://HOST[:PORT]" >&2; exit 2; }
# The guest reaches the route through a TCP forward to a plain http:// URL on its own loopback.
# suite=cueval with no base_url runs only the no-model tiers: the daily eval's agent tier is done by a helper
# that drives the held guest itself (hold_s=), so it needs no model route.
[[ ( "$suite" != route && "$suite" != bench-v2 && "$suite" != arena && "$suite" != cueval ) || ( "$suite" == cueval && -z "$base_url" ) || "$base_url" =~ ^http://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || { echo "cu-driver-bench.sh: suite=$suite needs base_url=http://HOST[:PORT]" >&2; exit 2; }
root="$(git rev-parse --show-toplevel)"
cd "$root"
here="$root/scripts/measure/cu-driver-eval"
out="$root/artifacts/cu-driver-bench"
rm -rf "$out" "$root/artifacts/cu-driver-bench.tgz" "$root/artifacts/cu-driver-eval" "$root/artifacts/cu-driver-eval.tgz"
mkdir -p "$out"
# Lume's own home (its image cache and VMs) persists across runs on this worker, so the image is
# pulled once; only this run's clone is made and deleted. A step has its own HOME, so the cache lives
# on the AWS minis' work volume, else in /Users/Shared.
if [[ -n "${CU_DRIVER_BENCH_HOME:-}" ]]; then
  lume_home="$CU_DRIVER_BENCH_HOME"
elif [[ -d /Volumes/ephemeral0/cmux-agent-work && -w /Volumes/ephemeral0/cmux-agent-work ]]; then
  lume_home=/Volumes/ephemeral0/cmux-agent-work/cu-driver-bench
else
  lume_home=/Users/Shared/cu-driver-bench
fi
mkdir -p "$lume_home/bin" "$lume_home/tmp" "$lume_home/.config"
pin() { python3 -I -c 'import functools, json, sys; print(functools.reduce(lambda d, k: d[k], sys.argv[2:], json.load(open(sys.argv[1]))))' "$here/pins.json" "$@"; }
facts="{}"
note() { echo "CU-DRIVER-BENCH $*"; }
finish() {
  python3 -I - "$out/vm.json" "$facts" "${1:-}" <<'EOF'
import json, sys
facts = json.loads(sys.argv[2])
if sys.argv[3]:
    facts["blocked"] = sys.argv[3]
open(sys.argv[1], "w").write(json.dumps(facts, indent=2, sort_keys=True) + "\n")
EOF
  cat "$out/vm.json"
  tar -czf "$root/artifacts/cu-driver-bench.tgz" -C "$root/artifacts" cu-driver-bench
  # input-ab's artifact is cu-driver-eval.tgz; a run stopped before the A/B still leaves one.
  if [[ ( "$suite" == input-ab || "$suite" == bench-v2 || "$suite" == arena || "$suite" == latency || "$suite" == cueval ) && ! -d "$root/artifacts/cu-driver-eval" ]]; then
    mkdir -p "$root/artifacts/cu-driver-eval"
    cp "$out/vm.json" "$root/artifacts/cu-driver-eval/"
    [[ -f "$out/start.log" ]] && cp "$out/start.log" "$root/artifacts/cu-driver-eval/" # the blocked reason names it
    tar -czf "$root/artifacts/cu-driver-eval.tgz" -C "$root/artifacts" cu-driver-eval
  fi
}

if [[ -n "$base_url" ]]; then
  # First, before the VM: this worker must reach the route itself. Any HTTP answer will do. Three tries of
  # 10 s: a relayed network path took 3.7 s for its first answer (2026-12-15), and one 5 s try called
  # that reachable route unreachable and ended the pass with exit 4.
  route_http=""
  for _ in 1 2 3; do
    route_http=$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "$base_url/" 2>/dev/null)
    [[ -n "$route_http" && "$route_http" != 000 ]] && break
    sleep 5
  done
  facts=$(python3 -I -c 'import json, sys; print(json.dumps({"route": {"host_http": sys.argv[1]}}))' "${route_http:-000}")
  note "route from this worker: HTTP ${route_http:-000}"
  if [[ -z "$route_http" || "$route_http" == 000 ]]; then
    finish "this worker does not reach the model route (no HTTP answer in three tries of 10 s)"
    exit 4
  fi
fi

engines_out="$lume_home/arena/engines"
if [[ "$suite" == arena || "$suite" == latency || -n "$cu_cli" ]]; then
  # The engines that are open PRs, built here (Xcode and Rust live on the worker, not the guest).
  note "STAGE engines"
  rm -rf "$engines_out"
  mkdir -p "$engines_out" "$lume_home/arena/cache"
  specs=()
  [[ ",$arms," == *,cu-fast,* ]] && specs+=("cu-fast=${cu_fast:-$(pin arena engines cu-fast)}")
  [[ ",$arms," == *,cu-rewrite,* ]] && specs+=("cu-rewrite=${cu_rewrite:-$(pin arena engines cu-rewrite)}")
  [[ ",$arms," == *,chief-desktop,* ]] && specs+=("chief-desktop=${chief_desktop:-$(pin arena engines chief-desktop)}")
  [[ -n "$cu_cli" ]] && specs+=("cu-cli=$cu_cli")
  (( ${#specs[@]} )) && bash "$here/arena/build-engines.sh" "$engines_out" "$lume_home/arena/cache" ${specs[@]+"${specs[@]}"} 2>&1 | tee "$out/engines.log"
fi

note "STAGE lume"
lume_sum=$(pin lume sha256)
lume_tgz="$lume_home/bin/$lume_sum.tar.gz"
if [[ ! -s "$lume_tgz" ]]; then
  curl -fsSL --retry 3 --retry-all-errors -o "$lume_tgz.part" "$(pin lume url)" && mv "$lume_tgz.part" "$lume_tgz"
fi
if [[ "$(shasum -a 256 "$lume_tgz" 2>/dev/null | awk '{print $1}')" != "$lume_sum" ]]; then
  rm -f "$lume_tgz"
  finish "could not fetch the pinned Lume"
  exit 4
fi
lume_dir="$lume_home/bin/$lume_sum"
[[ -x "$lume_dir/lume" ]] || { mkdir -p "$lume_dir" && tar -xzf "$lume_tgz" -C "$lume_dir"; }
[[ -x "$lume_dir/lume" ]] || { rm -rf "$lume_dir"; finish "could not unpack the pinned Lume"; exit 4; }
# Foundation takes the home directory from CFFIXED_USER_HOME, not HOME, and Lume assembles a pull in
# TMPDIR: all three point into the cache, so the image, the clones and the pull's scratch live there.
lume_env=(env HOME="$lume_home" CFFIXED_USER_HOME="$lume_home" XDG_CONFIG_HOME="$lume_home/.config" TMPDIR="$lume_home/tmp/"
  LUME_TELEMETRY_ENABLED=0 LUME_LOG_LEVEL=error "$lume_dir/lume")
lume() { "${lume_env[@]}" "$@"; }
note "lume home $lume_home"
# Every base or clone this script deletes goes to deletes.log beside it, with the time, the run and the reason. On one
# bench Mac (2026-12-16) the 23 GB base went between 06:41Z and 06:46Z and no log named the deleter.
lume_delete() {
  printf '%s pid=%s suite=%s delete %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$$" "$suite" "$1" "$2" >>"$lume_home/deletes.log"
  note "deleting $1: $2"
  lume delete "$1" --force >/dev/null 2>&1
}
# One run at a time reads, pulls, deletes or clones the base. Without the lock, a second run that found the base
# mid-pull (provisioning) or mid-clone took it for a cut-short pull and deleted it under the first.
# The lock is held on fd 8 from here until the clone exists; Lume's run of the clone does not inherit it.
exec 8>>"$lume_home/base.lock"
note "waiting for the base lock ($lume_home/base.lock)"
perl -MFcntl=:flock -e 'open(my $fh, ">&=", 8) or die "base lock: $!"; flock($fh, LOCK_EX) or die "base lock: $!"' ||
  { finish "could not take the base lock $lume_home/base.lock"; exit 4; }

note "STAGE image"
image_name=$(pin image name)
image_tag=$(pin image tag)
image_digest=$(pin image digest)
base="cu-bench-base-${image_tag//./-}"
# A pull that was cut short leaves a base Lume still calls provisioning: delete it and pull again.
base_status_now() {
  lume get "$base" -f json 2>>"$out/lume-get.log" | python3 -I -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    data = None
row = data[0] if isinstance(data, list) and data else data
print(row.get("status", "") if isinstance(row, dict) else "")' 2>/dev/null
}
base_status=$(base_status_now)
# An empty answer means "pull" only when the base is not on disk. One `lume get` that answered nothing
# while the base's folder was there started a 23 GB pull over a good base (2026-12-15), and the base
# was gone. A base on disk that Lume will not read after three tries stops the run instead.
for _ in 1 2; do
  [[ -z "$base_status" && -d "$lume_home/.lume/$base" ]] || break
  sleep 5
  base_status=$(base_status_now)
done
if [[ -z "$base_status" && -d "$lume_home/.lume/$base" ]]; then
  tail -5 "$out/lume-get.log" 2>/dev/null
  finish "lume get does not read the base $base on disk (lume-get.log); it was not pulled again"
  exit 4
fi
# A base counts only with the digest file this script writes after checking what Lume pulled.
base_digest_file="$lume_home/$base.digest"
if [[ "$base_status" == running ]]; then
  # Only something outside this script boots the base itself; deleting it would take that VM's disk.
  finish "the base $base is running outside this script; it was not deleted or pulled again"
  exit 4
fi
if [[ -n "$base_status" && ( "$base_status" != stopped || "$(cat "$base_digest_file" 2>/dev/null)" != "$image_digest" ) ]]; then
  note "base $base is $base_status without a checked $image_digest; pulling it again"
  lume_delete "$base" "status $base_status, digest file $(cat "$base_digest_file" 2>/dev/null || echo missing), pin $image_digest" || true
  base_status=""
fi
pull_s=0
if [[ -z "$base_status" ]]; then
  # The tag must still name the pinned digest; a moved tag is refused, never pulled. Only a pull asks
  # ghcr.io: a base with its checked digest file already holds the pin, and a run that asked anyway was
  # blocked by one failed TLS connect on 2026-12-16 with the base on disk.
  token=$(curl -fsSL --retry 3 --retry-all-errors "https://ghcr.io/token?scope=repository:$image_name:pull" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["token"])') ||
    { finish "could not get a ghcr.io pull token for $image_name"; exit 4; }
  accept="application/vnd.oci.image.manifest.v1+json,application/vnd.oci.image.index.v1+json"
  accept+=",application/vnd.docker.distribution.manifest.v2+json,application/vnd.docker.distribution.manifest.list.v2+json"
  live=$(curl -fsSI --retry 3 --retry-all-errors -H "Authorization: Bearer $token" -H "Accept: $accept" \
    "https://ghcr.io/v2/$image_name/manifests/$image_tag" | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" {print $2}')
  if [[ "$live" != "$image_digest" ]]; then
    finish "ghcr.io/$image_name:$image_tag is ${live:-unreadable}, not the pinned $image_digest"
    exit 4
  fi
  rm -f "$base_digest_file"
  rm -rf "$lume_home/tmp/"* # a cut-short pull's scratch; this folder is only this script's
  started=$(date +%s)
  # Lume pulls by tag only, and the tag can move after the check above. With --verbose it logs the
  # Docker-Content-Digest of the manifest it fetched (manifest_id=sha256_HEX, Lume 0.6.1) and checks
  # each layer against that manifest, so the logged digest is what the base holds.
  # A cold pull is long (4692 s on 2026-12-16) and logged only to pull.log, so the run log said nothing past
  # STAGE image for an hour and a watcher could not tell a pull from a hang. Lume's own counter ("290/300 done |
  # 19.4 GB/21.5 GB | 1h 34m") goes to the run log every 5 min, and a pull whose bytes stop moving for
  # pull_stall_s (900 by default) is stopped with a verdict instead of waiting on silence.
  # Lume's own command, not the lume() function: $! is then Lume's pid (env execs it), so the kill below stops it.
  "${lume_env[@]}" pull --verbose "${image_name#*/}:$image_tag" "$base" --organization "${image_name%%/*}" >"$out/pull.log" 2>&1 &
  pull_pid=$!
  pull_stall_s="${CU_DRIVER_BENCH_PULL_STALL_S:-900}"
  pull_done="" pull_moved=$started pull_said=$started pull_stalled=""
  while kill -0 "$pull_pid" 2>/dev/null; do
    sleep 15
    progress=$(tr '\r' '\n' <"$out/pull.log" | sed $'s/\x1b\\[[0-9;]*[A-Za-z]//g' | grep -E '^[0-9]+/[0-9]+ done \|' | tail -1)
    now=$(date +%s)
    # The bytes part only ("290/300 done | 19.4 GB/21.5 GB"): the elapsed time at the end always changes.
    if [[ -n "$progress" && "${progress% |*}" != "$pull_done" ]]; then pull_done="${progress% |*}" pull_moved=$now; fi
    if (( now - pull_said >= 300 )); then note "pull: ${progress:-no progress line yet} ($(( now - started )) s)"; pull_said=$now; fi
    if (( now - pull_moved >= pull_stall_s )); then pull_stalled=1; kill "$pull_pid" 2>/dev/null; break; fi
  done
  wait "$pull_pid"
  pull_status=$?
  if [[ -n "$pull_stalled" ]]; then
    tail -20 "$out/pull.log"
    lume_delete "$base" "its pull moved no bytes for $pull_stall_s s" || true
    finish "lume pull moved no bytes for $pull_stall_s s (last: ${pull_done:-none}; pull.log); stopped and the base deleted"
    exit 4
  fi
  (( pull_status == 0 )) || { tail -20 "$out/pull.log"; finish "lume pull failed (pull.log)"; exit 4; }
  pulled=$(sed -n 's/.*DEBUG: Pulling image .*manifest_id=\(sha256_[0-9a-f]*\).*/\1/p' "$out/pull.log" | head -1)
  if [[ "${pulled/sha256_/sha256:}" != "$image_digest" ]]; then
    lume_delete "$base" "it pulled ${pulled:-an unlogged manifest}, not the pin $image_digest" || true
    finish "lume pulled ${pulled:-an unlogged manifest}, not the pinned $image_digest; the base was deleted"
    exit 4
  fi
  echo "$image_digest" >"$base_digest_file"
  pull_s=$(( $(date +%s) - started ))
  note "pulled $image_digest in $pull_s s"
  # The pull is setup, not the run: budget_s counts from here, so a cold pull (4692 s on 2026-12-16)
  # never eats the trials' time.
  started_at=$(( started_at + pull_s ))
fi
if [[ "$suite" == pull ]]; then
  facts=$(python3 -I -c 'import json, sys; d = json.loads(sys.argv[1]); d["image"] = {"digest": sys.argv[2], "pull_s": int(sys.argv[3])}; print(json.dumps(d))' "$facts" "$image_digest" "$pull_s")
  note "base $base holds $image_digest (pull_s $pull_s)"
  finish
  exit 0
fi

note "STAGE boot"
# A clone an earlier run could not delete (its step was killed) is removed first.
if [[ -s "$lume_home/leftover" ]]; then
  still=()
  while read -r old; do
    # A clone only: the base's name (cu-bench-base-*) also starts with cu-bench-.
    [[ "$old" == cu-bench-* && "$old" != cu-bench-base-* ]] || continue
    lume stop "$old" >/dev/null 2>&1 || true
    lume_delete "$old" "a clone an earlier run left (leftover)" || still+=("$old")
  done <"$lume_home/leftover"
  printf '%s\n' ${still[@]+"${still[@]}"} >"$lume_home/leftover"
fi
vm="cu-bench-$(date +%s)-$$"
echo "$vm" >>"$lume_home/leftover"
run_pid=""
cleanup() {
  lume stop "$vm" >/dev/null 2>&1 || true
  if [[ -n "$run_pid" ]]; then
    kill "$run_pid" 2>/dev/null || true
    wait "$run_pid" 2>/dev/null || true
  fi
  lume_delete "$vm" "this run's clone, at its exit" && grep -v -x "$vm" "$lume_home/leftover" >"$lume_home/leftover.new" 2>/dev/null
  [[ -f "$lume_home/leftover.new" ]] && mv "$lume_home/leftover.new" "$lume_home/leftover"
}
trap cleanup EXIT
lume clone "$base" "$vm" >"$out/clone.log" 2>&1 || { finish "lume clone failed (clone.log)"; exit 4; }
exec 8>&- # the clone exists: the next run may read the base
lume set "$vm" --cpu 6 --memory 12GB --display 1920x1080 >"$out/set.log" 2>&1 || { finish "lume set failed (set.log)"; exit 4; }
# One boot that never answers SSH used to void the whole suite run (step 462455435aa3, 11-27): the clone gets a
# second boot before the step gives up, and each failed try records whether Lume's run was alive and how many VM
# processes the host had, as macos-cu-density.sh does.
booted=0
for try in 1 2; do
  # exec, so $! is Lume's own process, not a subshell around it.
  ( exec "${lume_env[@]}" run "$vm" --no-display ) >"$out/run.log" 2>&1 &
  run_pid=$!
  for _ in $(seq 1 90); do
    kill -0 "$run_pid" 2>/dev/null || break
    if lume ssh "$vm" -t 10 true >/dev/null 2>&1; then booted=1; break; fi
    sleep 5 # bounded wait for the guest's SSH (7.5 min)
  done
  [[ $booted == 1 ]] && break
  run_state=$(kill -0 "$run_pid" 2>/dev/null && echo alive || echo exited)
  vms=$(pgrep -f com.apple.Virtualization.VirtualMachine 2>/dev/null | wc -l | tr -d ' ')
  cp "$out/run.log" "$out/run-try$try.log" 2>/dev/null || true
  note "boot try $try: the guest's SSH never answered; lume run $run_state, $vms VM process(es) on the host"
  lume stop "$vm" >/dev/null 2>&1 || true
  kill "$run_pid" 2>/dev/null || true
  wait "$run_pid" 2>/dev/null || true
  run_pid=""
done
[[ $booted == 1 ]] || { tail -20 "$out/run.log"; finish "the guest's SSH never answered on 2 boots: lume run $run_state, $vms VM process(es) on the host (run-try1.log, run-try2.log)"; exit 4; }

note "STAGE guest"
probe='
printf "macos=%s\n" "$(sw_vers -productVersion) ($(sw_vers -buildVersion))"
printf "display=%s\n" "$(system_profiler SPDisplaysDataType 2>/dev/null | sed -n "s/^ *Resolution: //p" | head -1)"
printf "sip=%s\n" "$(csrutil status 2>/dev/null | head -1)"
printf "xcode_tools=%s\n" "$(xcode-select -p 2>/dev/null)"
printf "swiftc=%s\n" "$(xcrun --find swiftc 2>/dev/null)"
printf "brew=%s\n" "$(command -v brew || ls /opt/homebrew/bin/brew 2>/dev/null)"
printf "python=%s\n" "$( (/opt/homebrew/bin/python3 --version || python3 --version) 2>&1 | head -1)"
printf "node=%s\n" "$( (/opt/homebrew/bin/node --version || node --version) 2>&1 | head -1)"
printf "git=%s\n" "$(git --version 2>&1 | head -1)"
printf "free=%s\n" "$(df -h / | tail -1 | awk "{print \$4}")"
printf "console_user=%s\n" "$(stat -f %Su /dev/console)"
'
# The image logs lume in on its own, a little after ssh answers: a probe that ran first saw root at the
# login window and blocked a full run (2026-12-16). Probe again, up to 120 s, until the session is up.
for attempt in $(seq 1 12); do
  probe_status=0
  lume ssh "$vm" -t 120 "$probe" >"$out/guest.txt" 2>"$out/guest.err" || probe_status=$?
  [[ $probe_status != 0 ]] || grep -q '^console_user=lume$' "$out/guest.txt" && break
  (( attempt < 12 )) && sleep 10
done
cat "$out/guest.txt"
facts=$(python3 -I - "$out/guest.txt" "$(sw_vers -productVersion)" "$(scutil --get ComputerName 2>/dev/null || hostname)" "$image_name:$image_tag" "$image_digest" "$lume_sum" "$(git rev-parse HEAD)" "$facts" <<'EOF'
import json, sys
KEYS = {"macos", "display", "sip", "xcode_tools", "swiftc", "brew", "python", "node", "git", "free", "console_user"}
guest = {}
for line in open(sys.argv[1]):
    key, _, value = line.rstrip("\n").partition("=")
    if key in KEYS:  # Lume writes its own log lines to this stream too
        guest[key] = value
print(json.dumps({**json.loads(sys.argv[8]), "schema": "cmux.cu-driver-bench.vm/1", "host": sys.argv[3],
                  "host_macos": sys.argv[2], "image": sys.argv[4], "digest": sys.argv[5], "lume_sha256": sys.argv[6],
                  "rev": sys.argv[7], "vm": {"cpu": 6, "memory_gb": 12, "display": "1920x1080"}, "guest": guest}))
EOF
)
if [[ $probe_status != 0 ]] || ! grep -q '^console_user=' "$out/guest.txt"; then
  finish "the guest probe did not complete (exit $probe_status; guest.err)"
  exit 4
fi
[[ "$suite" == probe ]] && { finish; exit 0; }
# The A/B's windows and the bench's need the image's auto-login session of lume.
if ! grep -q '^console_user=lume$' "$out/guest.txt"; then
  finish "the guest's console user is not lume ($(sed -n 's/^console_user=//p' "$out/guest.txt")): no login session for the A/B's windows"
  exit 4
fi

note "STAGE ssh"
# lume ssh takes a password and no stdin, so it installs a key for this run once; plain ssh and its
# pipes do the rest. The key lives in this run's scratch and is removed with the clone.
keydir="$lume_home/tmp/key-$vm"
mkdir -p "$keydir" && chmod 700 "$keydir"
trap 'rm -rf "$keydir"; cleanup' EXIT
ssh-keygen -q -t ed25519 -N "" -C "$vm" -f "$keydir/id" || { finish "ssh-keygen failed"; exit 4; }
ip=$(lume get "$vm" -f json 2>/dev/null | python3 -I -c '
import json, sys
data = json.load(sys.stdin)
row = data[0] if isinstance(data, list) else data
print(row.get("ipAddress") or "")' 2>/dev/null)
[[ "$ip" =~ ^[0-9.]+$ ]] || { finish "lume reported no guest IP"; exit 4; }
# The image's user is lume, password lume, with sudo; this throwaway clone gets passwordless sudo.
pubkey=$(cat "$keydir/id.pub")
setup="mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '$pubkey' >>~/.ssh/authorized_keys"
setup+=" && echo lume | sudo -S sh -c 'echo \"lume ALL=(ALL) NOPASSWD: ALL\" >/etc/sudoers.d/cu-eval && chmod 440 /etc/sudoers.d/cu-eval'"
lume ssh "$vm" -t 60 "$setup" >"$out/key.log" 2>&1 || { finish "could not install the run's key in the guest (key.log)"; exit 4; }
# -n everywhere but the copy, which reads the archive from stdin: ssh must not eat the step's stdin.
# A guest that stops answering ends a call within about 40 s instead of hanging past the deadline.
ssh_opts=(-i "$keydir/id" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=error
  -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=2)
guest() { ssh "${ssh_opts[@]}" "lume@$ip" "$@"; }
guest_n() { ssh -n "${ssh_opts[@]}" "lume@$ip" "$@"; }
guest_n true || { finish "ssh with the run's key failed"; exit 4; }
# setfact GROUP KEY VALUE: VALUE as JSON when it parses (a number, true), else as a string.
setfact() {
  facts=$(python3 -I -c '
import json, sys
f = json.loads(sys.argv[1])
try:
    value = json.loads(sys.argv[4])
except ValueError:
    value = sys.argv[4]
f.setdefault(sys.argv[2], {})[sys.argv[3]] = value
print(json.dumps(f))' "$facts" "$@")
}

if [[ "$suite" == route || "$suite" == bench-v2 || "$suite" == arena || ( "$suite" == cueval && -n "$base_url" ) ]]; then
  note "STAGE route"
  # The guest's 127.0.0.1:4016 becomes the route, through this worker. Only this ssh is killed on exit.
  route_hostport=${base_url#http://}
  [[ "$route_hostport" == *:* ]] || route_hostport+=":80"
  forward_pid=""
  trap '[[ -n "$forward_pid" ]] && kill "$forward_pid" 2>/dev/null; rm -rf "$keydir"; cleanup' EXIT
  ssh -N "${ssh_opts[@]}" -o ExitOnForwardFailure=yes -R "127.0.0.1:4016:$route_hostport" "lume@$ip" </dev/null >"$out/forward.log" 2>&1 &
  forward_pid=$!
  forwarded=0
  for _ in $(seq 1 15); do
    kill -0 "$forward_pid" 2>/dev/null || break
    guest_n 'nc -z 127.0.0.1 4016' 2>/dev/null && { forwarded=1; break; }
    sleep 2
  done
  [[ $forwarded == 1 ]] || { cat "$out/forward.log"; finish "the forward of the route into the guest did not come up (forward.log)"; exit 4; }
  # The pinned Claude Code, fetched once into the worker's cache and copied in, where the bench expects it.
  # The arena pins its own Claude Code (one that knows the models it runs); the bench keeps the bench's.
  cc_pin=(claude_code)
  [[ "$suite" == arena ]] && cc_pin=(arena claude_code)
  cc_version=$(pin "${cc_pin[@]}" version) cc_sum=$(pin "${cc_pin[@]}" sha256)
  cc_bin="$lume_home/bin/claude-$cc_sum"
  if [[ "$(shasum -a 256 "$cc_bin" 2>/dev/null | awk '{print $1}')" != "$cc_sum" ]]; then
    curl -fsSL --retry 3 --retry-all-errors -o "$cc_bin.part" "$(pin "${cc_pin[@]}" url)" && mv "$cc_bin.part" "$cc_bin"
  fi
  [[ "$(shasum -a 256 "$cc_bin" 2>/dev/null | awk '{print $1}')" == "$cc_sum" ]] || { rm -f "$cc_bin"; finish "could not fetch the pinned Claude Code"; exit 4; }
  guest 'sudo -n mkdir -p /opt/homebrew/bin && sudo -n chown "$(id -un)" /opt/homebrew/bin && cat >/opt/homebrew/bin/claude && chmod 755 /opt/homebrew/bin/claude' <"$cc_bin" ||
    { finish "could not copy Claude Code into the guest"; exit 4; }
  setfact route claude_code "$(guest_n '/opt/homebrew/bin/claude --version' 2>/dev/null | head -1)"
  # Managed settings are read whatever --setting-sources a run passes, so the bench's scrubbed claude
  # gets the route too. Sent on stdin: the file's text never reaches an argv or a log. The token is the
  # route's shared placeholder; the route authorizes by network.
  printf '{"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:4016", "ANTHROPIC_AUTH_TOKEN": "subrouter2"}}\n' |
    guest 'sudo -n mkdir -p "/Library/Application Support/ClaudeCode" && sudo -n tee "/Library/Application Support/ClaudeCode/managed-settings.json" >/dev/null' ||
    { finish "could not write the guest's managed Claude Code settings"; exit 4; }
  # One call as the bench makes them (its claude_env(): an allowlist environment, project settings
  # only), bounded at 150 s. A 529 or an overloaded answer is the route's load, not the guest's. So is
  # "Your account can't receive replies": the route picks one of its pooled accounts per call, and one
  # flagged account stopped a cueval run at this probe on 2026-12-16 while four probes a minute apart
  # all answered OK. Both are retried; only an answer the retries never get stops the run.
  retries=0 answered=0 started=$(date +%s)
  for wait_s in 15 30 60 0; do
    guest_n 'cd /tmp && env -i HOME="$HOME" USER="$USER" LANG=en_US.UTF-8 PATH=/opt/homebrew/bin:/usr/bin:/bin \
      perl -e "\$t=shift; defined(\$p=fork) or die qq(fork \$!); if(!\$p){setpgrp; exec @ARGV or die qq(exec \$ARGV[0]: \$!)} \$SIG{\$_}=sub{kill KILL=>-\$p,\$p; exit 142} for qw(ALRM INT TERM HUP); alarm \$t; waitpid \$p,0; exit(\$?&127 ? 128+(\$?&127) : \$?>>8)" 150 /opt/homebrew/bin/claude -p --model claude-haiku-4-5 --setting-sources project \
      --strict-mcp-config --tools "" --no-session-persistence --max-turns 1 "Reply with the word OK."' >"$out/route-probe.txt" 2>&1
    if grep -qiw ok "$out/route-probe.txt" && ! grep -qiE 'error|529|overloaded' "$out/route-probe.txt"; then answered=1; break; fi
    grep -qiE "529|overloaded|account can.t receive replies" "$out/route-probe.txt" || break
    (( wait_s > 0 )) || break
    retries=$(( retries + 1 ))
    note "the route is overloaded or gave a refused account ($(grep -oiE "529|overloaded|account can.t receive replies" "$out/route-probe.txt" | head -1)); retry $retries in $wait_s s"
    sleep "$wait_s"
  done
  setfact route retries "$retries"
  setfact route probe_s "$(( $(date +%s) - started ))"
  setfact route answered "$([[ $answered == 1 ]] && echo true || echo false)"
  route_blocked=""
  if [[ $answered != 1 ]]; then
    head -c 2000 "$out/route-probe.txt"
    # cueval's tool and multi-agent tiers call no model: they run anyway, the agent tier does not.
    [[ "$suite" == cueval ]] || { finish "the guest's claude -p did not answer through the route (route-probe.txt)"; exit 4; }
    route_blocked="the guest's claude -p did not answer through the route (route-probe.txt); the no-model tiers ran, the agent tier did not"
    note "the route did not answer: running cueval's no-model tiers only"
  fi
  note "the guest's Claude Code $cc_version answered through the route"
  if [[ "$suite" == arena && ",$harness," == *,codex:* ]]; then
    # The pinned Codex, its native binaries; its route is given per run on the command line (arena.py).
    codex_sum=$(pin arena codex sha256)
    codex_tgz="$lume_home/bin/codex-$codex_sum.tar.gz"
    if [[ "$(shasum -a 256 "$codex_tgz" 2>/dev/null | awk '{print $1}')" != "$codex_sum" ]]; then
      curl -fsSL --retry 3 --retry-all-errors -o "$codex_tgz.part" "$(pin arena codex url)" && mv "$codex_tgz.part" "$codex_tgz"
    fi
    [[ "$(shasum -a 256 "$codex_tgz" 2>/dev/null | awk '{print $1}')" == "$codex_sum" ]] || { rm -f "$codex_tgz"; finish "could not fetch the pinned Codex"; exit 4; }
    # codex finds its code-mode host next to itself, as npm lays them out.
    for codex_bin in codex codex-code-mode-host; do
      tar -xzOf "$codex_tgz" "$(pin arena codex bin_dir)/$codex_bin" |
        guest "cat >/opt/homebrew/bin/$codex_bin && chmod 755 /opt/homebrew/bin/$codex_bin && (codesign -v /opt/homebrew/bin/$codex_bin 2>/dev/null || codesign -s - -f /opt/homebrew/bin/$codex_bin)" ||
        { finish "could not copy $codex_bin into the guest"; exit 4; }
    done
    setfact route codex "$(guest_n '/opt/homebrew/bin/codex --version' 2>/dev/null | head -1)"
  fi
  if [[ "$suite" == route ]]; then
    finish
    exit 0
  fi
fi

note "STAGE $suite"
rev=$(git rev-parse HEAD)
# The eval's arguments after reps and drivers: Bench v2's mode and selection (no Electron target).
# Quoted for the guest's shell: a waive= regex may hold ; | ( or *.
eval_args=""
[[ "$suite" == bench-v2 ]] && eval_args=$(printf ' %q' electron=0 "bench=$bench" "condition=$condition" "tasks=$tasks" "waive=$waive")
# The arena stops starting trials in time to write its summary: the step's budget, less what the boot
# took, the guest's setup (about 10 minutes) and the 5 minutes the results need to come back.
arena_budget=$(( started_at + budget_s - 300 - 600 - $(date +%s) ))
[[ "$suite" == arena ]] && eval_args=$(printf ' %q' electron=0 arena=run "arms=$arms" "harness=$harness" "arena_tasks=$arena_tasks" "arena_budget=$arena_budget")
[[ "$suite" == latency ]] && eval_args=$(printf ' %q' electron=0 arena=latency "arms=$arms" "reps=$reps" "arena_budget=$arena_budget")
# cueval reads the engine's default deny list from policy.rs (cueval/arms.py default_denied_apps).
runner="" cueval_paths=()
if [[ "$suite" == cueval ]]; then
  agent_tier=1
  [[ -n "${route_blocked:-}" || -z "$base_url" ]] && agent_tier=0
  eval_args=$(printf ' %q' "trials=$reps" "tasks=$arena_tasks" ${cu_cli:+"cu_cli=$cu_cli"} "agent=$agent_tier")
  runner="CU_EVAL_RUNNER=scripts/measure/cu-driver-eval/cueval-guest.sh "
  cueval_paths=(evals/computer-use cmux-tui/crates/cmux-computer-use/src/policy.rs)
fi
# The legacy cmux-cua arm's sources (build-cmux-cua.sh, skills/cmux-cua) left the tree with #37003, and
# git archive refuses a pathspec the rev lacks: send each optional path only where the rev has it.
archive_paths=(scripts/measure/cu-driver-eval.sh scripts/measure/cu-driver-eval scripts/measure/cu-bench)
for p in scripts/build-cmux-cua.sh skills/cmux-cua ${cueval_paths[@]+"${cueval_paths[@]}"}; do
  git cat-file -e "$rev:$p" 2>/dev/null && archive_paths+=("$p")
done
# A step's checkout is a partial clone whose promisor is the step's source bundle, and git archive reads every
# blob through it: on 2026-11-29 (step 59151033ab92) the bundle no longer read as a repository by the time the
# 31-minute image pull ended, so git archive died on a missing blob and the run went invalid. The files are on disk
# in the checkout; when git archive fails, tar the same tracked paths from the working tree instead.
ab_tar="$out/ab.tar"
if ! git archive -o "$ab_tar" "$rev" "${archive_paths[@]}" 2>"$out/ab-archive.err"; then
  note "git archive failed ($(tail -1 "$out/ab-archive.err")); copying the A/B from the checkout's working tree"
  git ls-files -z -- "${archive_paths[@]}" | tar -c -f "$ab_tar" --null -T - ||
    { finish "could not copy the A/B into the guest"; exit 4; }
fi
guest 'rm -rf ~/cu-eval && mkdir -p ~/cu-eval && tar -x -C ~/cu-eval' <"$ab_tar" || { finish "could not copy the A/B into the guest"; exit 4; }
if [[ ( "$suite" == arena || "$suite" == latency || -n "$cu_cli" ) && -d "$engines_out" ]]; then
  tar -c -C "$engines_out" . | guest 'mkdir -p ~/cu-eval/engines && tar -x -C ~/cu-eval/engines' || { finish "could not copy the engines into the guest"; exit 4; }
fi
start_ab() { guest_n "${runner}bash ~/cu-eval/scripts/measure/cu-driver-eval/guest-start.sh $rev $reps '$drivers'$eval_args" >>"$out/start.log" 2>&1; }
start_status=0
start_ab || start_status=$?
if [[ $start_status == 5 ]]; then
  # guest-start.sh found no login session after 5 minutes (2026-11-27: a fresh clone on a loaded host
  # sat at loginwindow and the whole suite run was lost). The clone keeps its disk, the copied tree and
  # the run's key, so one restart of the VM is a fresh auto-login; the guest may come back on a new IP.
  cat "$out/start.log"
  note "no login session in the guest: restarting the VM once"
  setfact vm restarted "no login session"
  lume stop "$vm" >/dev/null 2>&1 || true
  kill "$run_pid" 2>/dev/null || true
  wait "$run_pid" 2>/dev/null || true
  ( exec "${lume_env[@]}" run "$vm" --no-display ) >>"$out/run.log" 2>&1 &
  run_pid=$!
  booted=0
  for _ in $(seq 1 90); do
    kill -0 "$run_pid" 2>/dev/null || break
    if lume ssh "$vm" -t 10 true >/dev/null 2>&1; then booted=1; break; fi
    sleep 5
  done
  [[ $booted == 1 ]] || { tail -20 "$out/run.log"; finish "the guest's SSH never answered after the restart (run.log)"; exit 4; }
  ip=$(lume get "$vm" -f json 2>/dev/null | python3 -I -c '
import json, sys
data = json.load(sys.stdin)
row = data[0] if isinstance(data, list) else data
print(row.get("ipAddress") or "")' 2>/dev/null)
  [[ "$ip" =~ ^[0-9.]+$ ]] || { finish "lume reported no guest IP after the restart"; exit 4; }
  start_status=0
  start_ab || start_status=$?
fi
[[ $start_status == 0 ]] || { cat "$out/start.log"; finish "could not start the A/B in the guest's session (start.log)"; exit 4; }
cat "$out/start.log"
note "the A/B is running in the guest"
finished=0
# Up to 90 minutes for its builds, downloads and trials (the arena: until its budget_s), ending 5
# minutes before the step's budget runs out (a first pull and the boot spend some of it), so the
# results still come back.
deadline=$(( started_at + budget_s - 300 ))
[[ "$suite" != arena && "$suite" != cueval ]] && (( deadline > $(date +%s) + 5400 )) && deadline=$(( $(date +%s) + 5400 ))
# A progress line every 5 minutes: the guest's eval.log stays in the guest until it ends, and the
# controller stops a measurement that prints nothing for 45 minutes (CMUX_CI_MEASURE_SILENT_MAX).
next_progress=$(( $(date +%s) + 300 ))
while (( $(date +%s) < deadline )); do
  guest_n 'test -f ~/cu-eval/eval.status' 2>/dev/null && { finished=1; break; }
  if (( $(date +%s) >= next_progress )); then
    next_progress=$(( $(date +%s) + 300 ))
    note "still running: $(guest_n 'n=$(cat ~/cu-eval/artifacts/cu-driver-eval/arena/trials.jsonl ~/cu-eval/.build/cueval/out/results.jsonl 2>/dev/null | wc -l | tr -d " "); echo "$n trials; $(tail -1 ~/cu-eval/eval.log 2>/dev/null | cut -c1-160)"' 2>/dev/null)"
  fi
  sleep 10
done
guest_n 'cat ~/cu-eval/eval.log' >"$out/eval.log" 2>/dev/null
tail -40 "$out/eval.log"
[[ $finished == 1 ]] || { finish "the A/B did not finish in the guest in the time left (eval.log)"; exit 4; }
eval_status=$(guest_n 'cat ~/cu-eval/eval.status' 2>/dev/null | tr -dc '0-9')
[[ -n "$eval_status" ]] || eval_status=4
facts=$(python3 -I -c 'import json, sys; f = json.loads(sys.argv[1]); f["input_ab_exit"] = int(sys.argv[2]); print(json.dumps(f))' "$facts" "$eval_status")
finish
if guest_n 'cat ~/cu-eval/artifacts/cu-driver-eval.tgz' >"$out/guest-eval.tgz" 2>/dev/null && tar -xzf "$out/guest-eval.tgz" -C "$root/artifacts"; then
  cp "$out/vm.json" "$out/eval.log" "$root/artifacts/cu-driver-eval/"
  tar -czf "$root/artifacts/cu-driver-eval.tgz" -C "$root/artifacts" cu-driver-eval
  cat "$root/artifacts/cu-driver-eval/summary.md" 2>/dev/null
else
  note "the guest wrote no cu-driver-eval.tgz"
  eval_status=4
fi
if [[ "${hold_s:-0}" =~ ^[0-9]+$ ]] && (( ${hold_s:-0} > 0 )); then
  printf 'ip=%s\nkey=%s\nvm=%s\nuntil=%s\n' "$ip" "$keydir/id" "$vm" "$(( $(date +%s) + hold_s ))" >"$out/hold.env"
  note "holding the guest for up to $hold_s s: $out/hold.env (touch $out/hold.release to end it)"
  hold_end=$(( $(date +%s) + hold_s ))
  while (( $(date +%s) < hold_end )) && [[ ! -e "$out/hold.release" ]] && guest_n true 2>/dev/null; do sleep 10; done
  rm -f "$out/hold.env"
  note "hold over"
fi
if [[ -n "${route_blocked:-}" ]]; then
  finish "$route_blocked"
  [[ -d "$root/artifacts/cu-driver-eval" ]] && cp "$out/vm.json" "$root/artifacts/cu-driver-eval/" && tar -czf "$root/artifacts/cu-driver-eval.tgz" -C "$root/artifacts" cu-driver-eval
  exit 4
fi
exit "$eval_status"
