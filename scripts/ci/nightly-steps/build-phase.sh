# shellcheck shell=bash
# Sourced by app-build-release.sh: one line per phase of the NIGHTLY Release build step in the run log,
#   nightly build phase: NAME took N s (at M s)
# N is the seconds since the previous phase ended, M the seconds since this file was sourced (the step's start).
# Every run is its own profile of where the step's time goes (Leo, 2026-12-10: "can this go even faster? can't we
# incrementally build that?"; "well that's the de facto time to build"). Run 48480828376's step took 298 s: 131 s
# before xcodebuild started, which no line split until now, and 161 s in xcodebuild, of which 74 s resolved the
# package graph. Whole seconds (date +%s): the signing Mac parses these scripts with /bin/bash 3.2, which has no
# EPOCHREALTIME.
nightly_phase_start="$(date +%s)"
nightly_phase_last="$nightly_phase_start"
nightly_phase() { # NAME
  local now
  now="$(date +%s)"
  echo "nightly build phase: $1 took $((now - nightly_phase_last)) s (at $((now - nightly_phase_start)) s)" >&2
  nightly_phase_last="$now"
}
