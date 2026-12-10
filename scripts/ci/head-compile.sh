#!/usr/bin/env bash
# One commit's compile verdict for scripts/ci/head_compile.py (its --check command), on the build fleet.
#
#   head-compile.sh SHA BASE CHECKS
#
# CHECKS is head_compile.py plan's list, comma-separated: "app" submits `cmux-ci compile-check --ref SHA --app
# --release --tests` (the cmux-next app, the FFI it links, and the macOS cmux-tui crates it bundles with their test
# targets, on the Linux pool); "linux" submits `feat-parity-check.sh head-check BASE` (every Cargo.lock in sync,
# then `cargo check --workspace --all-targets --locked` of cmux-tui on Linux). Both run at once; each log is
# printed. Exit 0 when every leg passed, 1 when any leg found a compile error, 75 when no leg was red but one gave
# no verdict (a busy or unreachable fleet: cmux-ci's 3, 69, 75, 76, 124 and the step's own 3), so a busy fleet is
# never a red head.
#
# A refusal is no verdict too. cmux-ci exits 1 for a step that ran red, but also when the controller answered one of
# its requests with an error (a 4xx or 5xx other than the busy 429, 502, 503 and 504, which exit 69), when the
# client itself gave up (a RuntimeError, ValueError or OSError: these handlers end on a "Repair: " line), for a
# cancelled step, and for a step that failed with no exit code (a worker fault): at the submit, where nothing ran,
# or while following a step.
# So:
#   linux (`cmux-ci run ... feat-parity-check.sh head-check BASE`): red only when this run's log holds the script's own
#     verdict, finish's "feat-parity-check: RED (first red step exit 1)", whatever cmux-ci's exit, and only on positive
#     evidence: a source error (rustc's) or a stale Cargo.lock (cargo-locks' "stale:" line; with HEAD_COMPILE_LOCKS
#     set, only a lock it names: cmux-tui-compile-beside.sh asks about the locks the Linux build legs read). A RED with
#     neither is a runner fault (a killed or out-of-memory rustc, a full disk, a broken build cache, the network, the
#     compiler wrapper) or a check that crashed or could not judge: no verdict, as in the build legs, which call a
#     failure a compile error only on a rustc error (cmux_tui_linux_retry_plan.py compile_error). A real error with no
#     source line is a missed red the build legs still catch. A step that failed on the overflow pool is read from its
#     GitHub job log (`cmux-ci wait ID --full-log`, else `cmux-ci log ID`, each bounded).
#   app (`cmux-ci compile-check`, which prints its own verdict and turns a refused submit into 69 itself): exit 1 is
#     red unless the log ends on cmux-ci's "Repair: " line or holds a Python traceback.
# On 2026-12-02 from 17:04Z the controller refused every `feat-parity-check.sh head-check BASE` at the submit (HTTP
# 400, invalid ci-step), this read each refusal as "linux red", and cmux-tui-compile-beside.sh cancelled every
# feat-cmux-next tree run's Linux build legs: no cmux-tui tree was published and the NIGHTLY promoted nothing for
# hours (cmux-tui artifacts run 46937633476; fixed in #73020).
#
# Env: CMUX_CI_CLIENT (default ~/.local/bin/cmux-ci); HEAD_COMPILE_PRIORITY (pr); HEAD_COMPILE_URGENT (1);
# HEAD_COMPILE_QUEUE_TIMEOUT (1800 s);
# HEAD_COMPILE_TIMEOUT (2400 s, from the claim); HEAD_COMPILE_SPILL_WAIT (120 s for each read of a spilled step's
# log: cmux-tui-compile-beside.sh runs this inside a 25-minute job; 0 reads none); HEAD_COMPILE_LOCKS (the
# Cargo.lock files, repo paths separated by spaces, whose staleness is a linux red; unset or empty, every one. A
# stale lock outside it is a pass when cargo check passed, else no verdict. cmux-tui-compile-beside.sh names the
# locks the Linux build legs read).
set -uo pipefail
sha="${1:?sha}" base="${2:?base}" checks="${3:?checks}"
client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
queue="${HEAD_COMPILE_QUEUE_TIMEOUT:-1800}"
limit="${HEAD_COMPILE_TIMEOUT:-2400}"
[[ "$sha" =~ ^[0-9a-f]{40}$ && "$base" =~ ^[0-9a-f]{40}$ ]] || { echo "head-compile: SHA and BASE are full commit ids" >&2; exit 2; }
if ! [ -x "$client" ]; then
  echo "head-compile: $client is not installed on ${RUNNER_NAME:-this host}; no verdict"
  exit 75
fi
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
pids=() legs=()
# The app leg asks for the pr class (HEAD_COMPILE_PRIORITY): a merged head's verdict ranks with PR builds, never
# behind every agent's own checks. At the default agent class, run 47454505784's app check for da4853672b6 sat
# 42 min in the Linux pool's queue (00:28 to 01:10Z), ran 8 min, and the client's limit cancelled it: no verdict.
# It is also urgent (HEAD_COMPILE_URGENT=0 drops it): on 2026-12-06 from 17:38Z every head compile's app leg sat its
# whole 30-minute queue bound behind hundreds of queued tip checks for the same 4 workers and was cancelled
# unstarted, so the NIGHTLY had no compile verdict for over 4 hours. The workflow runs one head at a time
# (its concurrency group), so this is at most one urgent compile in the pool.
urgent=()
[ "${HEAD_COMPILE_URGENT:-1}" = 0 ] \
  || urgent=(--urgent --reason "feat-cmux-next head compile ${sha:0:12}: the NIGHTLY's compile verdict")
if [[ ",$checks," == *,app,* ]]; then
  "$client" compile-check --ref "$sha" --app --release --tests --timeout "$limit" --queue-timeout "$queue" \
    --priority "${HEAD_COMPILE_PRIORITY:-pr}" ${urgent[@]+"${urgent[@]}"} > "$dir/app.log" 2>&1 &
  pids+=($!) legs+=(app)
fi
if [[ ",$checks," == *,linux,* ]]; then
  "$client" run --class light --script scripts/ci/feat-parity-check.sh --ref "$sha" --arg head-check --arg "$base" \
    --timeout "$limit" --queue-timeout "$queue" --reason "head compile ${sha:0:12} (cmux-next-head-compile.yml)" \
    > "$dir/linux.log" 2>&1 &
  pids+=($!) legs+=(linux)
fi
[ "${#pids[@]}" -gt 0 ] || { echo "head-compile: no check named in '$checks'"; exit 2; }
# linux_verdict LOG: feat-parity-check.sh head-check's verdict in LOG, from cmux-ci's last "the step restarted" line
# on (a GitHub job log's timestamps stripped). Exit 10: red, finish's "feat-parity-check: RED (...)" with a source
# error or a stale lock HEAD_COMPILE_LOCKS names. 11: no RED line. 12: a RED with neither. 13: a RED whose only
# evidence is a stale lock outside HEAD_COMPILE_LOCKS, with finish's summary saying cargo check passed and no other step
# failed; it prints those locks. Any other exit (awk's own 2) is an unreadable log. POSIX awk only: this runs on macOS's awk in
# compile-check-fleet, and ci/steps.d/head-compile-verdicts-macos.toml runs the tests there.
# A source error is cargo --message-format=short's "path:line:col: error..." or a coded rustc error with no span
# ("error[E0601]: ..."), but not the build legs' RUNNER_CODES (rustc's metadata errors, a broken warm target:
# cmux_tui_linux_retry_plan.py). A stale lock is cargo-locks' own "stale: ...Cargo.lock: does not match its
# manifests" line; its exit 1 alone is not, since an uncaught exception exits 1 too.
linux_verdict() {
  # The list comes from ENVIRON, not -v: macOS awk refuses a newline in a -v value ("newline in string", exit 2).
  awk 'BEGIN { locks = " " ENVIRON["HEAD_COMPILE_LOCKS"] " "; gsub(/[[:space:]]+/, " ", locks) }
    { sub(/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]*Z /, "") }
    /^cmux-ci: the step restarted; its log starts again$/ {
      red = source = stale = summary = failed = checked = 0; elsewhere = ""
    }
    /^feat-parity-check: RED / { red = 1 }
    /^=== feat-parity-check summary / { summary = 1 }
    summary && / FAIL \(exit [0-9]+\) +[0-9]+$/ && !/^every Cargo\.lock matches its manifests / { failed = 1 }
    summary && /^cargo check .* pass +[0-9]+$/ { checked = 1 }
    /error\[E0(46[0-4]|514|519|523|786)\]/ { next }
    /^[^ :]+:[0-9]+:[0-9]+: error/ || /(^|[^A-Za-z0-9_])error\[E[0-9][0-9][0-9][0-9]\]/ { source = 1 }
    /^stale: ([^ ]*\/)?Cargo\.lock: does not match its manifests/ {
      lock = $2
      sub(/:$/, "", lock)
      if (locks == " " || index(locks, " " lock " ")) stale = 1
      else elsewhere = elsewhere " " lock
    }
    END {
      if (!red) exit 11
      if (source || stale) exit 10
      if (elsewhere != "" && checked && !failed) { print substr(elsewhere, 2); exit 13 }
      exit 12
    }' "$1"
}
red=0 unknown=0
for i in "${!pids[@]}"; do
  code=0
  wait "${pids[$i]}" || code=$?
  leg="${legs[$i]}"
  echo "=== ${leg} (${sha:0:12}): exit ${code}"
  cat "$dir/$leg.log"
  # cmux-ci's own last word, its warnings aside: "cmux-ci: controller HTTP NNN: ..." when a request was refused.
  last="$(grep -E '^cmux-ci: ' "$dir/$leg.log" | grep -vE '^cmux-ci: warning: ' | tail -n 1)"
  refused=""
  [[ "$last" =~ ^cmux-ci:\ controller\ HTTP\ [45][0-9][0-9]:\  ]] \
    && refused="the build controller refused a request (${last#cmux-ci: })"
  if [[ "$leg" == linux && "$code" != 0 ]]; then
    # Red only on the step's own verdict, whatever cmux-ci's exit (a 69 or 124 after the RED was read is still red);
    # a refusal, a give-up, a cancel, a worker fault and head-check's own setup failure (exit 3, before finish) never
    # print it, and a RED is red only beside a source error or a stale lock (linux_verdict).
    log="$dir/$leg.log" v=0
    elsewhere="$(linux_verdict "$log")" || v=$?
    # A step spilled to the overflow pool streams only the controller's lines: its output is its GitHub job log,
    # which `cmux-ci wait ID --full-log` writes once the controller has stored it (no gh needed), else `cmux-ci log ID`
    # prints or reads through gh. Only a step that failed: the controller stores no log for a cancelled one
    # (step_spill_full_log.go), and the wait would sit its whole 600 s. Each read is bounded (perl's alarm: macOS has
    # no timeout(1)).
    spill="$(grep -oE 'cmux-ci: step [^ ]+ failed on (pool|blacksmith)-step-overflow' "$log" | tail -n 1 | cut -d' ' -f3)"
    bound="${HEAD_COMPILE_SPILL_WAIT:-120}"
    if [[ "$v" == 11 && -n "$spill" && ! "$bound" =~ ^0+$ ]]; then
      perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' "$bound" "$client" wait "$spill" --full-log "$dir/$leg.spill.log" > /dev/null 2>&1 || true
      [[ -s "$dir/$leg.spill.log" ]] \
        || perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' "$bound" "$client" log "$spill" > "$dir/$leg.spill.log" 2>&1 || true
      echo "=== ${leg}: step ${spill} ran on the overflow pool; its log"
      cat "$dir/$leg.spill.log"
      v=0
      elsewhere="$(linux_verdict "$dir/$leg.spill.log")" || v=$?
    elif [[ "$v" == 11 && -n "$spill" ]]; then
      echo "=== ${leg}: step ${spill} ran on the overflow pool; HEAD_COMPILE_SPILL_WAIT=0, so its log is not read"
    fi
    case "$v" in
      10) red=1; echo "head-compile: ${leg} red at ${sha}"; continue ;;
      11) ;;
      13)
        echo "head-compile: ${leg} compiles at ${sha}: the only red is a stale lock outside HEAD_COMPILE_LOCKS (${elsewhere}), which this check was not asked about"
        continue
        ;;
      12)
        unknown=1
        echo "head-compile: ${leg} gave no verdict at ${sha}: feat-parity-check said RED, but its log shows no source error and no stale Cargo.lock asked about, so what failed was a runner fault (a killed or out-of-memory rustc, a full disk, a broken build cache, the network, the compiler wrapper) or a check that crashed or could not judge; only a source error or a stale lock is a compile red"
        continue
        ;;
      *)
        unknown=1
        echo "head-compile: ${leg} gave no verdict at ${sha}: its log could not be read (awk exit ${v})"
        continue
        ;;
    esac
    if [[ "$code" == 1 ]]; then
      unknown=1
      echo "head-compile: ${leg} gave no verdict at ${sha}: ${refused:-the step printed no feat-parity-check verdict${last:+ (the last word of cmux-ci: ${last#cmux-ci: })}}; a refusal or a lost step is never a compile error"
      continue
    fi
  elif [[ "$leg" == app && "$code" == 1 ]]; then
    # `cmux-ci compile-check` prints its own verdict; only cmux-ci's top-level error handlers (a controller HTTP
    # error, a RuntimeError, ValueError or OSError) end on a "Repair: " line, and an uncaught error on a traceback.
    if grep -qE '^Traceback \(most recent call last\):' "$dir/$leg.log" \
       || [[ "$(grep -vE '^[[:space:]]*$' "$dir/$leg.log" | tail -n 1)" == "Repair: "* ]]; then
      unknown=1
      echo "head-compile: ${leg} gave no verdict at ${sha}: ${refused:-cmux-ci gave up${last:+ (its last word: ${last#cmux-ci: })}}; a refusal or a lost step is never a compile error"
      continue
    fi
  fi
  case "$code" in
    0) ;;
    1) red=1; echo "head-compile: ${leg} red at ${sha}" ;;
    *) unknown=1; echo "head-compile: ${leg} gave no verdict at ${sha} (exit ${code})" ;;
  esac
done
[ "$red" -eq 0 ] || exit 1
[ "$unknown" -eq 0 ] || exit 75
exit 0
