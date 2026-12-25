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

# After the package guard and any cache reset, once before the first attempt.
# Record local state available to the build, independent of subsequent task hits.
# A cache-only scheme build deliberately removes its build.db. Use the same
# presence test as dev_cas_seed.py in that case. Never scan the tree for size.
cmux_next_record_build_start() {
  case "${GITHUB_JOB:-}" in release-compile|cmux-scheme-compile) ;; *) return 0 ;; esac
  [[ -n "${RUNNER_TEMP:-}" && -n "${GITHUB_RUN_ID:-}" && -n "${GITHUB_RUN_ATTEMPT:-}" ]] || return 0
  python3 -I - "$1" "$2" <<'PY'
import json
import os
from pathlib import Path
import sys
import tempfile

root = Path(sys.argv[1])
if sys.argv[2] == "1":
    source = "xcode_cas"
    cas = root / "CompilationCache.noindex"
    warm = cas.is_dir() and not cas.is_symlink() and any(cas.iterdir())
    reason = "kept cache" if warm else "no local cache"
else:
    source = "derived_data"
    db = root / "Build/Intermediates.noindex/XCBuildData/build.db"
    warm = db.is_file() and not db.is_symlink() and db.stat().st_size > 0
    reason = "kept build database" if warm else "no build database"
# The receipt requires integer bytes. As with base seeds, 0 when uncounted.
payload = {"bytes": 0, "schema": "cmux-warm-start/v1", "run_id": os.environ["GITHUB_RUN_ID"],
           "run_attempt": os.environ["GITHUB_RUN_ATTEMPT"], "source": source,
           "state": "warm" if warm else "cold", "reason": reason + (" (size unmeasured)" if warm else "")}

def publish(target):
    stage = tempfile.NamedTemporaryFile(dir=target.parent, mode="w", delete=False)
    try:
        with stage:
            json.dump(payload, stage)
            stage.write("\n")
        os.replace(stage.name, target)
    finally:
        Path(stage.name).unlink(missing_ok=True)


# The runner reads one job-level file. Keep each invocation with its own
# timing artifact too, so a later DEV build cannot replace the scheme evidence.
targets = [Path(os.environ["RUNNER_TEMP"]) / "glaeda-warm-start.json"]
metrics = os.environ.get("CMUX_BUILD_METRICS_DIR")
if metrics:
    targets.append(Path(metrics) / "warm-start.json")
for target in targets:
    try:
        publish(target)
    except OSError as exc:
        print(f"warning: could not write {target.name} (errno {exc.errno})", file=sys.stderr)
PY
}
