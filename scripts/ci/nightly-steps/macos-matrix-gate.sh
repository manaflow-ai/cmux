#!/usr/bin/env bash
# nightly.yml nightly-next-one and verify-final-dmg-nightly: the exact DMG publish would put on the cmux
# NEXT feed, launched in a macOS VM of each supported major before any appcast names it.
#
# usage: macos-matrix-gate.sh DMG
#
# Why (Lawrence, 2026-12-02): NIGHTLY 4690968277401 stopped in dyld before main on every macOS 15 Mac
# (a strong import of os.Logger.isEnabled, 898dc173). The fresh-home launch smoke runs on the nightly
# Mac's own macOS (27), so it could not see it. This gate runs scripts/fuzz/macos-matrix/vm.sh
# --suite basics on the DMG in a Tart VM per major (14, 15, 26, 27 from images.json): launch, Home and
# Chief, a terminal that runs a command, a browser tab that loads a page, Cmd+T and typing in the
# omnibar, a split, Settings, quit and relaunch restores the session, with a screenshot per check.
#
# The VMs run on this nightly Mac (an owned mini; nightlies never use Blacksmith) from a Tart home
# provisioned on it: NIGHTLY_MATRIX_TART_HOME (default /Users/Shared/cmux-macos-matrix/tart-home)
# holding the images.json pins, and Tart from NIGHTLY_MATRIX_TART_BIN, PATH, or
# /Users/Shared/cmux-macos-matrix/tools/tart-*/. A major whose pinned image the host does not hold is
# not checked (a warning names it); it never blocks.
#
#   pass        exit 0: every checked major passed.
#   fail        exit 1: a major failed a check or wrote a crash report, on both of two attempts. The job
#               fails and publish-nightly publishes nothing of the build.
#   cannot-run  exit 0 with a warning: no Tart, no image, a VM that did not boot, a harness error. A
#               smoke never holds a build the infrastructure could not check (Leo, 2026-10-23).
#
# Evidence goes to $RUNNER_TEMP/macos-matrix (attempt-N/<major>/shot-<check>.png, result.json,
# basics.log, crash reports) and the job summary.
set -uo pipefail

dmg="${1:?usage: macos-matrix-gate.sh DMG}"
ci="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
runner="$(cd "$ci/../fuzz/macos-matrix" 2>/dev/null && pwd)"
dir="${RUNNER_TEMP:?}/macos-matrix"
root="${NIGHTLY_MATRIX_ROOT:-/Users/Shared/cmux-macos-matrix}"
home="${NIGHTLY_MATRIX_TART_HOME:-$root/tart-home}"
mkdir -p "$dir"

summary() { printf '%s\n' "$@" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
cannot_run() {
  echo "::warning title=nightly-next macOS matrix::$1; the build is not held"
  summary "### macOS matrix: cannot-run" "" "$1"
  exit 0
}

[ -f "$dmg" ] || cannot_run "no DMG at $dmg"
[ -n "$runner" ] && [ -x "$runner/vm.sh" ] || cannot_run "the matrix tooling has no scripts/fuzz/macos-matrix/vm.sh"
tart="${NIGHTLY_MATRIX_TART_BIN:-$(command -v tart || ls -d "$root"/tools/tart-*/tart.app/Contents/MacOS/tart 2>/dev/null | tail -1)}"
[ -n "$tart" ] && [ -x "$tart" ] || cannot_run "no Tart on this host (provision $root, see scripts/fuzz/macos-matrix/MATRIX.md)"
[ -d "$home" ] || cannot_run "no Tart home at $home on this host (see scripts/fuzz/macos-matrix/MATRIX.md)"

# Bundle code runs only in the guests, but the DMG is opened on this host: no signing keychain may be left.
# shellcheck source=/dev/null
source "$ci/lib/signing-runtime-guard.sh"
cmux_signing_runtime_guard || cannot_run "a signing keychain is still present in this job"

# The majors this host can check: the pinned image is in its Tart cache and the host is new enough.
cached="$(TART_HOME="$home" "$tart" list --source oci --quiet 2>/dev/null)" || cannot_run "tart list failed"
read -r majors skipped < <(python3 -I "$ci/macos_matrix_gate.py" majors --images "$runner/images.json" \
  --host-os "$(sw_vers -productVersion)" --cached-file <(printf '%s\n' "$cached")) || cannot_run "images.json could not be read"
[ "$skipped" = - ] || echo "::warning title=nightly-next macOS matrix::not checked on this host (no cached image or the host is too old): macOS $skipped"
[ "$majors" != - ] || cannot_run "this host holds none of the pinned images in $home"

# The whole check is bounded (NIGHTLY_MATRIX_SECONDS): past it the runs get SIGTERM (vm.sh stops and deletes
# its VM) and the gate is a cannot-run, so a hung VM never fails the nightly by the step's timeout.
deadline=$(( $(date +%s) + ${NIGHTLY_MATRIX_SECONDS:-2400} ))

# One vm.sh run (one VM at a time) over MAJORS into OUT/LANE; at most two at once (the macOS license allows
# two macOS VMs per host), so four majors take about two majors' time.
lane() {  # lane OUT LANE MAJORS
  local work="$1/work-$2"
  TART_HOME="$home" TART_BIN="$tart" FUZZ_HOST_LOCK=none \
    "$runner/vm.sh" --majors "$3" --suite basics --work "$work" "$dmg" > "$1/vm-$2.log" 2>&1 &
  local pid=$!
  perl -e '($s, $p) = @ARGV; sleep $s if $s > 0; kill "TERM", $p; sleep 60; kill "KILL", $p' \
    "$(( deadline - $(date +%s) ))" "$pid" &
  local watchdog=$!
  wait "$pid"
  kill "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  return 0
}

# Two attempts for a failing major: one flaky VM or input drop never holds a build.
todo="$majors"
for attempt in 1 2; do
  out="$dir/attempt-$attempt"
  mkdir -p "$out"
  IFS=, read -r -a list <<<"$todo"
  half=$(( (${#list[@]} + 1) / 2 ))
  a="$(IFS=,; echo "${list[*]:0:$half}")"
  b="$(IFS=,; echo "${list[*]:$half}")"
  lane "$out" a "$a" &
  pa=$!
  [ -n "$b" ] && { lane "$out" b "$b" & pb=$!; }
  wait "$pa"; [ -n "$b" ] && wait "$pb"
  (( $(date +%s) < deadline )) || cannot_run "the matrix ran past ${NIGHTLY_MATRIX_SECONDS:-2400} s and was stopped"
  for part in a b; do
    [ -f "$out/vm-$part.log" ] || continue
    run="$(sed -n 's/^artifacts: //p' "$out/vm-$part.log" | tail -1)"
    [ -n "$run" ] && [ -f "$run/matrix.json" ] || { tail -40 "$out/vm-$part.log"; cannot_run "a matrix run left no matrix.json"; }
    cp "$run/matrix.json" "$out/matrix-$part.json"
    for m in $(ls "$run"); do [ -d "$run/$m" ] && [[ "$m" =~ ^[0-9]+$ ]] && { rm -rf "$run/$m/frames"; cp -R "$run/$m" "$out/$m"; }; done
    grep -E '^[0-9]+ +' "$out/vm-$part.log" || true
  done
  rm -rf "$out"/work-*
  python3 -I -c 'import json, sys
rows = {}
for p in sys.argv[2:]:
    rows.update(json.load(open(p)))
json.dump(rows, open(sys.argv[1], "w"), indent=1)' "$out/matrix.json" "$out"/matrix-*.json
  todo="$(python3 -I "$ci/macos_matrix_gate.py" failed --matrix "$out/matrix.json")"
  [ "$todo" = - ] && break
done

verdict="$(python3 -I "$ci/macos_matrix_gate.py" verdict --dir "$dir" --majors "$majors" --summary "$dir/summary.md")" \
  || cannot_run "the verdict could not be read"
summary "### macOS matrix: $verdict" "" "$(cat "$dir/summary.md" 2>/dev/null)"
case "$verdict" in
  pass) echo "macOS matrix passed: macOS $majors"; exit 0 ;;
  fail)
    echo "::error title=nightly-next macOS matrix::$(head -1 "$dir/summary.md"); the build is not published"
    exit 1 ;;
  *) cannot_run "no verdict on macOS $majors (a VM, image or harness failure; see the macos-matrix evidence)" ;;
esac
