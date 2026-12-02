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
# its requests with an error (its last word "cmux-ci: controller HTTP NNN: ...", a 4xx or a 5xx other than the busy
# codes, which exit 69) and when the client itself gave up (a bad argument, an unreadable answer): at the submit,
# where nothing ran, or while following a step, before it read the step's end. So:
#   linux (`cmux-ci run`): exit 1 is red only when cmux-ci read the step's end ("cmux-ci: step ID STATE on
#     WORKER") or a line starts with a compile error (rustc's "error[E...]: " or "error: "); else no verdict.
#   app (`cmux-ci compile-check`, which prints no step end and turns a refused submit into 69 itself): exit 1 is
#     red unless cmux-ci's last word is a controller HTTP 4xx or 5xx answer.
# On 2026-12-02 from 17:04Z the controller refused every `feat-parity-check.sh head-check BASE` at the submit (HTTP
# 400, invalid ci-step), this read each refusal as "linux red", and cmux-tui-compile-beside.sh cancelled every
# feat-cmux-next tree run's Linux build legs: no cmux-tui tree was published and the NIGHTLY promoted nothing for
# hours (cmux-tui artifacts run 46937633476; fixed in #73020).
#
# Env: CMUX_CI_CLIENT (default ~/.local/bin/cmux-ci); HEAD_COMPILE_QUEUE_TIMEOUT (1800 s);
# HEAD_COMPILE_TIMEOUT (2400 s, from the claim).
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
if [[ ",$checks," == *,app,* ]]; then
  "$client" compile-check --ref "$sha" --app --release --tests --timeout "$limit" --queue-timeout "$queue" \
    > "$dir/app.log" 2>&1 &
  pids+=($!) legs+=(app)
fi
if [[ ",$checks," == *,linux,* ]]; then
  "$client" run --class light --script scripts/ci/feat-parity-check.sh --ref "$sha" --arg head-check --arg "$base" \
    --timeout "$limit" --queue-timeout "$queue" --reason "head compile ${sha:0:12} (cmux-next-head-compile.yml)" \
    > "$dir/linux.log" 2>&1 &
  pids+=($!) legs+=(linux)
fi
[ "${#pids[@]}" -gt 0 ] || { echo "head-compile: no check named in '$checks'"; exit 2; }
red=0 unknown=0
for i in "${!pids[@]}"; do
  code=0
  wait "${pids[$i]}" || code=$?
  leg="${legs[$i]}"
  echo "=== ${leg} (${sha:0:12}): exit ${code}"
  cat "$dir/$leg.log"
  # cmux-ci's own last word, its warnings aside: "cmux-ci: controller HTTP NNN: ..." when a request was refused.
  last="$(grep -E '^cmux-ci: ' "$dir/$leg.log" | grep -vE '^cmux-ci: warning: ' | tail -n 1)"
  if [[ "$code" == 1 ]]; then
    why="" refused=""
    [[ "$last" =~ ^cmux-ci:\ controller\ HTTP\ [45][0-9][0-9]:\  ]] \
      && refused="the build controller refused a request (${last#cmux-ci: })"
    if [[ "$leg" == linux ]]; then
      # A read step end (matched anywhere in a line: a step's output with no final newline runs into it) or a
      # compile error rustc named at a line's start (never cmux-ci's own words, which start "cmux-ci: ") makes the
      # exit the step's own.
      if ! grep -qE 'cmux-ci: step [^ ]+ [a-z_]+ on |^error(\[E[0-9]+\])?: ' "$dir/$leg.log"; then
        why="${refused:-cmux-ci gave up${last:+ (${last#cmux-ci: })}} and never read the step's end"
      fi
    else
      why="$refused"
    fi
    if [[ -n "$why" ]]; then
      unknown=1
      echo "head-compile: ${leg} gave no verdict at ${sha}: ${why}; a refusal or a lost step is never a compile error"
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
