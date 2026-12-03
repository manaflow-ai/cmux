#!/usr/bin/env bash
# nightly.yml nightly-next-one, verify-final-dmg-nightly and verify-recovered-nightly-next: the exact DMG
# publish would put on the cmux NEXT feed, launched in a macOS VM of each supported major before any
# appcast names it.
#
# usage: macos-matrix-gate.sh DMG
#
# Why (Lawrence, 2026-12-02): NIGHTLY 4690968277401 stopped in dyld before main on every macOS 15 Mac
# (a strong import of os.Logger.isEnabled, 898dc173). The fresh-home launch smoke runs on the nightly
# Mac's own macOS (27), so it could not see it. This gate runs scripts/fuzz/macos-matrix/vm.sh
# --suite basics on the DMG in a Tart VM per major (14, 15, 26, 27 and the 14.0 floor, from images.json): launch, Home and
# Chief, a terminal that runs a command, a browser tab that loads a page, Cmd+T and typing in the
# omnibar, a split, Settings, quit and relaunch restores the session, with a screenshot per check.
#
# The VMs run on this nightly Mac (an owned mini; nightlies never use Blacksmith) from a Tart home
# provisioned on it: NIGHTLY_MATRIX_TART_HOME (default /Users/Shared/cmux-macos-matrix/tart-home)
# holding the images.json pins, and Tart from NIGHTLY_MATRIX_TART_BIN, PATH, or the newest
# /Users/Shared/cmux-macos-matrix/tools/tart-*/.
#
# A host that holds that Tart home is a gate host, and there the check blocks (Lawrence, 2026-12-03:
# "a blocking check, not a warning"): anything but a pass of every pinned major fails the job, so
# publish-nightly publishes nothing of the build. A host without the Tart home is not a gate host: it
# warns and holds nothing, so no nightly stops on a Mac nobody provisioned.
#
#   pass        exit 0: every pinned major passed.
#   fail        exit 1: a major failed a check or wrote a crash report, on both of two attempts. A fail
#               wins over any other major's cannot-run.
#   cannot-run  a gate host: exit 1 (a pinned image it does not hold, a VM that did not boot, a harness
#               error, the time bound). Not a gate host: exit 0 with a warning (no Tart home, no Tart).
#
# The whole check is bounded by NIGHTLY_MATRIX_SECONDS (default 2400): the runs are stopped (their
# process group: vm.sh, Tart, the harness and its ssh) and their VM clones deleted, so no process of
# this step outlives it (refuse_stray_processes.py runs before the Sparkle key).
#
# Evidence goes to $RUNNER_TEMP/macos-matrix (attempt-N/<major>/shot-<check>.png, result.json,
# basics.log, crash reports; nightly.yml uploads it) and the job summary.
set -uo pipefail

dmg="${1:?usage: macos-matrix-gate.sh DMG}"
ci="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
runner="$(cd "$ci/../fuzz/macos-matrix" 2>/dev/null && pwd)"
dir="${RUNNER_TEMP:?}/macos-matrix"
root="${NIGHTLY_MATRIX_ROOT:-/Users/Shared/cmux-macos-matrix}"
home="${NIGHTLY_MATRIX_TART_HOME:-$root/tart-home}"
deadline=$(( $(date +%s) + ${NIGHTLY_MATRIX_SECONDS:-2400} ))
mkdir -p "$dir"

summary() { printf '%s\n' "$@" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
# Delete this step's VM clones (vm.sh names them fuzz-<major>-<its pid>), stopped or not.
reap_vms() {
  [ -n "${tart:-}" ] && [ -d "$home" ] || return 0
  local vm
  for vm in $(TART_HOME="$home" bounded 30 "$tart" list --source local --quiet 2>/dev/null | grep -E '^fuzz-[0-9.]+-[0-9]+$'); do
    TART_HOME="$home" bounded 60 "$tart" stop "$vm" --timeout 20 >/dev/null 2>&1
    TART_HOME="$home" bounded 60 "$tart" delete "$vm" >/dev/null 2>&1
  done
}
gate_host=""  # set once this host holds the Tart home: from then on a cannot-run holds the build
cannot_run() {
  reap_vms
  if [ -n "$gate_host" ]; then
    echo "::error title=nightly-next macOS matrix::$1; this is a gate host ($home), so the build is not published"
    summary "### macOS matrix: cannot-run (blocking: gate host)" "" "$1"
    exit 1
  fi
  echo "::warning title=nightly-next macOS matrix::$1; this host holds no Tart home ($home), so the build is not held"
  summary "### macOS matrix: cannot-run (not a gate host)" "" "$1"
  exit 0
}
# bounded SECONDS CMD...: CMD in a process group of its own; past SECONDS the group gets SIGTERM, then
# SIGKILL 60 s later (vm.sh stops and deletes its VM on TERM). Exit 124 when it was cut.
bounded() {
  /usr/bin/perl -e 'my $s = shift; my $pid = fork; if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 }
    my $ok = eval { local $SIG{ALRM} = sub { die "t\n" }; alarm($s > 0 ? $s : 1); waitpid($pid, 0); alarm 0; 1 };
    if (!$ok) { kill "TERM", -$pid; my $g = eval { local $SIG{ALRM} = sub { die "t\n" }; alarm 60; waitpid($pid, 0); alarm 0; 1 };
      if (!$g) { kill "KILL", -$pid; waitpid($pid, 0) } exit 124 }
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"
}

[ -d "$home" ] || cannot_run "no Tart home at $home on this host (see scripts/fuzz/macos-matrix/MATRIX.md)"
gate_host=1
tart="${NIGHTLY_MATRIX_TART_BIN:-$(command -v tart || ls -d "$root"/tools/tart-*/tart.app/Contents/MacOS/tart 2>/dev/null | sort -V | tail -1)}"
[ -n "$tart" ] && [ -x "$tart" ] || { tart=""; cannot_run "no Tart on this gate host (provision $root, see scripts/fuzz/macos-matrix/MATRIX.md)"; }
[ -f "$dmg" ] || cannot_run "no DMG at $dmg"
[ -n "$runner" ] && [ -x "$runner/vm.sh" ] || cannot_run "the matrix tooling has no scripts/fuzz/macos-matrix/vm.sh"

# Bundle code runs only in the guests, but the DMG is opened on this host: no signing keychain may be left.
# shellcheck source=/dev/null
source "$ci/lib/signing-runtime-guard.sh"
cmux_signing_runtime_guard || cannot_run "a signing keychain is still present in this job"

# The majors this host can check: the pinned image is in its Tart cache and the host is new enough.
cached="$(TART_HOME="$home" bounded 60 "$tart" list --source oci --quiet 2>/dev/null)" || cannot_run "tart list failed"
read -r majors skipped < <(python3 -I "$ci/macos_matrix_gate.py" majors --images "$runner/images.json" \
  --host-os "$(sw_vers -productVersion)" --cached-file <(printf '%s\n' "$cached")) || cannot_run "images.json could not be read"
[ "$skipped" = - ] || cannot_run "this gate host cannot check macOS $skipped (no cached pinned image in $home, or the host is older than the guest; pull the pins as scripts/fuzz/macos-matrix/MATRIX.md says)"

# The app is copied out of the DMG once: two lanes that each attach the same image race on its mount.
zip="$dir/app.zip"
mnt="$(mktemp -d)"
if bounded 120 hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$dmg" >/dev/null; then
  app="$(ls -d "$mnt"/*.app 2>/dev/null | head -1)"
  [ -n "$app" ] && bounded 300 ditto -c -k --keepParent "$app" "$zip"
  bounded 60 hdiutil detach -quiet "$mnt" || bounded 60 hdiutil detach -force -quiet "$mnt"
fi
rmdir "$mnt" 2>/dev/null
[ -s "$zip" ] || cannot_run "the app could not be copied out of $dmg"

# One vm.sh run (one VM at a time) over MAJORS into OUT, bounded by the deadline.
lane() {  # lane OUT NAME MAJORS
  TART_HOME="$home" TART_BIN="$tart" FUZZ_HOST_LOCK=none \
    bounded "$(( deadline - $(date +%s) ))" "$runner/vm.sh" --majors "$3" --suite basics --work "$1/work-$2" "$zip" \
    > "$1/vm-$2.log" 2>&1
}

# Two attempts for a failing major: one flaky VM or input drop never holds a build. Two lanes at a time
# (the macOS license allows two macOS VMs per host), so four majors take about two majors' time.
todo="$majors"
for attempt in 1 2; do
  out="$dir/attempt-$attempt"
  mkdir -p "$out"
  IFS=, read -r -a list < <(printf '%s\n' "$todo")
  half=$(( (${#list[@]} + 1) / 2 ))
  part_a="$(IFS=,; echo "${list[*]:0:$half}")"
  part_b="$(IFS=,; echo "${list[*]:$half}")"
  lane "$out" a "$part_a" &
  pid_a=$!
  pid_b=""
  if [ -n "$part_b" ]; then lane "$out" b "$part_b" & pid_b=$!; fi
  wait "$pid_a"
  [ -n "$pid_b" ] && wait "$pid_b"
  reap_vms
  for part in a b; do
    lane_majors="part_$part"; lane_majors="${!lane_majors}"
    [ -n "$lane_majors" ] || continue
    run="$(sed -n 's/^artifacts: //p' "$out/vm-$part.log" 2>/dev/null | tail -1)"
    if [ -n "$run" ] && [ -f "$run/matrix.json" ]; then
      cp "$run/matrix.json" "$out/matrix-$part.json"
      for m in ${lane_majors//,/ }; do [ -d "$run/$m" ] && { rm -rf "$run/$m/frames"; cp -R "$run/$m" "$out/$m"; }; done
      grep -E '^[0-9]+ +' "$out/vm-$part.log" || true
    else
      # A lane that left no verdict (cut by the deadline, a vm.sh error): its majors are NO-VERDICT, and the
      # other lane's rows still count (a FAIL there still holds the build).
      echo "macOS matrix: lane $part ($lane_majors) left no matrix.json; its end:"; tail -20 "$out/vm-$part.log" 2>/dev/null
      python3 -I "$ci/macos_matrix_gate.py" no-verdict --majors "$lane_majors" --reason "the run left no verdict" \
        > "$out/matrix-$part.json"
    fi
  done
  rm -rf "$out"/work-*
  python3 -I "$ci/macos_matrix_gate.py" merge --out "$out/matrix.json" "$out"/matrix-*.json || cannot_run "the lane verdicts could not be merged"
  todo="$(python3 -I "$ci/macos_matrix_gate.py" failed --matrix "$out/matrix.json")"
  [ "$todo" = - ] && break
  (( $(date +%s) < deadline )) || break
done
rm -f "$zip"

verdict="$(python3 -I "$ci/macos_matrix_gate.py" verdict --dir "$dir" --majors "$majors" --summary "$dir/summary.md")" \
  || cannot_run "the verdict could not be read"
summary "### macOS matrix: $verdict" "" "$(cat "$dir/summary.md" 2>/dev/null)"
case "$verdict" in
  pass) echo "macOS matrix passed: macOS $majors"; exit 0 ;;
  fail)
    echo "::error title=nightly-next macOS matrix::$(head -1 "$dir/summary.md"); the build is not published"
    exit 1 ;;
  *) cannot_run "no verdict on every major of macOS $majors (a VM, image, harness or time-bound failure; see the macos-matrix evidence)" ;;
esac
