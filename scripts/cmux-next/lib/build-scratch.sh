# shellcheck shell=bash
# Where a script puts large, throwaway build output (a DerivedData, a step's work tree).
#
# A build-fleet step's TMPDIR is a short per-step /tmp directory (short for macOS's 104-byte socket paths)
# that is the mount point of a small disk image of its own, a few GB at most, so a step's scratch cannot
# outlive the step or fill the host. The fleet admits a step by the free space of the worker's work volume
# instead. A Release DerivedData in TMPDIR outgrew the image: SwiftPM's xcframework extract failed with
# "No space left on device" while the work volume had almost 1 TB free (four Release compile steps on
# 2026-12-02).
#
# So in a fleet step (CI_JOB_DIR set) the directory goes in the step's own job directory, which is on the
# work volume and is removed with the step: CI_JOB_DIR itself, or its tmp/ where the step's user cannot
# write CI_JOB_DIR (a step that runs as another user than the worker). Elsewhere (a GitHub runner, a run
# outside the fleet) it stays in TMPDIR. Never put sockets here: their paths must stay short.
#
# Usage: dir="$(cmux_next_build_scratch_dir <name>)"  -> a new empty directory <base>/<name>.XXXXXX.
# The caller owns it and removes it.
cmux_next_build_scratch_dir() {
  local name=${1:?cmux_next_build_scratch_dir: name required} base=${TMPDIR:-/tmp} candidate
  if [[ "${CI_JOB_DIR:-}" == /* && -d "$CI_JOB_DIR" ]]; then
    for candidate in "$CI_JOB_DIR" "${CI_JOB_DIR%/}/tmp"; do
      if [[ -d "$candidate" && -w "$candidate" ]]; then
        base="$candidate"
        break
      fi
    done
    [[ "$base" != "${TMPDIR:-/tmp}" ]] \
      || echo "warning: neither $CI_JOB_DIR nor its tmp/ is writable; $name goes in $base" >&2
  fi
  mktemp -d "${base%/}/$name.XXXXXX"
}

# cmux_next_free_space_line PATH: "<free> free on <mount>" for PATH, or for its nearest existing parent when
# PATH does not exist yet (a caller's DerivedData path before the build makes it).
cmux_next_free_space_line() {
  local probe=$1
  while [[ -n "$probe" && "$probe" != / && ! -d "$probe" ]]; do probe=$(dirname -- "$probe"); done
  df -Ph -- "${probe:-/}" 2>/dev/null | awk 'NR == 2 { print $4 " free on " $6 }'
}
