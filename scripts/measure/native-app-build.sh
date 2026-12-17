#!/usr/bin/env bash
# Exclusive macOS fleet step. Measures the CmuxNextApp package compile check.
set -euo pipefail
[[ "$(uname -s)" == Darwin && -n "${CMUX_CI_STEP_KEY:-}" ]] || {
  echo "native-app-build: use an exclusive macOS fleet step" >&2
  exit 2
}
cd "$(git rev-parse --show-toplevel)"
configuration="${1:-}"
case "$configuration" in
  debug) flags=(--debug) ;;
  release) flags=() ;;
  nightly) flags=(--nightly) ;;
  *) echo "usage: native-app-build.sh debug|release|nightly" >&2; exit 2 ;;
esac

file=Packages/macOS/CmuxNext/Sources/CmuxNextControl/Routing/LiveCodeProbe.swift
git diff --quiet HEAD -- "$file" || { echo "$file has local changes" >&2; exit 2; }
source scripts/cmux-next/lib/build-scratch.sh
scratch="$(cmux_next_build_scratch_dir cmux-next-native-app-build)"
out="$PWD/.build/native-app-build"
edited=0
cleanup() {
  if (( edited )); then cp -p "$scratch/fixture.swift" "$file"; fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "${out%/*}"
mkdir "$out"
cp -p "$file" "$scratch/fixture.swift"

export LC_ALL=C
# Keep compilation caching disabled in this local-incrementality experiment.
# Fleet CAS uses canonical paths and needs a separate experiment with its wrapper.
# Whole-output restoration is independent of Xcode's compiler cache.
unset CMUX_COMPILE_CACHE_HELPER CMUX_COMPILE_CACHE_EXECUTION_SPEC
export CMUX_CI_DISABLE_COMPILATION_CACHE=1
export CMUX_NEXT_RELEASE_XCODE_SETTINGS=COMPILATION_CACHE_ENABLE_CACHING=NO
printf 'configuration\tphase\tresult\twall_s\tcpu_s\tmax_rss_bytes\tproducer\tcache_policy\n' > "$out/measurements.tsv"
printf 'commit=%s\nhost=%s\nlogical_cores=%s\nphysical_memory_bytes=%s\n' \
  "$(git rev-parse HEAD)" "$(hostname)" "$(sysctl -n hw.logicalcpu)" "$(sysctl -n hw.memsize)" | tee "$out/host.txt"

build() {
  local phase="$1" derived="$2" status=0
  local logs="$out/$phase"
  mkdir -p "$logs"
  uptime >> "$out/host.txt"
  CMUX_BUILD_METRICS_DIR="$logs" CMUX_BUILD_METRICS_OUTPUT="$logs/metrics.json" \
    /usr/bin/time -lp -o "$logs/resources.txt" scripts/cmux-next/check-release-compile.sh \
    ${flags[@]+"${flags[@]}"} "$derived" || status=$?
  # Even an unchanged build must have invoked xcodebuild; a real no-op is valid.
  local producer=unverified
  if [[ "$status" == 0 ]]; then
    if grep -Fq '** BUILD SUCCEEDED **' "$logs"/xcodebuild-attempt-*.log &&
       ! grep -Fq 'compile-output-cache: hit' "$logs"/xcodebuild-attempt-*.log; then
      producer=xcodebuild
    else
      echo "native-app-build: no verified xcodebuild success for $phase" >&2
      status=1
    fi
  fi
  # A missing timer record cannot become a zero time.
  awk -v config="$configuration" -v phase="$phase" -v status="$status" -v producer="$producer" '
    /^real [0-9]+[.][0-9]+$/ { wall = $2; user = sys = rss = "" }
    /^user [0-9]+[.][0-9]+$/ { user = $2 }
    /^sys [0-9]+[.][0-9]+$/ { sys = $2 }
    /^[[:space:]]*[0-9]+[[:space:]]+maximum resident set size$/ { rss = $1 }
    END {
      cpu = (user != "" && sys != "") ? sprintf("%.2f", user + sys) : ""
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\tdisabled\n", config, phase, status, wall, cpu, rss, producer
      if (wall == "" || cpu == "" || rss == "") exit 1
    }
  ' "$logs/resources.txt" | tee -a "$out/measurements.tsv" || return 1
  if [[ "$status" == 0 ]]; then
    find "$derived/Build/Products" -type f \
      \( -name CmuxNextApp -o -name libCmuxNextApp.dylib \) \
      -exec stat -f '%z %N' {} + | tee "$logs/binary-sizes.txt"
  fi
  return "$status"
}

derived="$scratch/cmux-next-baseline"
build cold "$derived"
build no-change "$derived"
edited=1
python3 - "$file" <<'PY'
from pathlib import Path
import sys

source = Path(sys.argv[1])
original = source.read_bytes()
before = b'func liveCodeProbe() -> String { "built" }'
after = b'func liveCodeProbe() -> String { "built for compilation benchmark" }'
if original.count(before) != 1:
    raise SystemExit("native-app-build: update the Swift edit fixture")
source.write_bytes(original.replace(before, after))
PY
build incremental "$derived"
cp -p "$scratch/fixture.swift" "$file"
edited=0
build warm-dependencies "$scratch/cmux-next-warm"
