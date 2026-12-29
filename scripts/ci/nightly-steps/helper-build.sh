#!/usr/bin/env bash
# nightly.yml build-nightly-ghostty-cli-helper: "Build Ghostty CLI helper". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
mkdir -p nightly-helper
if [[ "$NIGHTLY_COMPILE_ARCHS" == "arm64" ]]; then
  target=(--target aarch64-macos)
  archs=(arm64)
else
  target=(--universal)
  archs=(arm64 x86_64)
fi

build_helper() {
  local output="$1"
  shift
  ./scripts/build-ghostty-cli-helper.sh "${target[@]}" --output "$output" "$@" || return
  # One arch per -verify_arch call: on the cv2 VM images lipo is llvm-lipo, which reads a second arch as an
  # input file, so the cmux Release job's two-arch call failed a good universal helper (cmux runs
  # 48169577968, 48193442812). Apple lipo takes the same form (tests/test_ci_lipo_verify_arch_one_per_call.py).
  local arch
  for arch in "${archs[@]}"; do lipo "$output" -verify_arch "$arch" || return; done
}

if [[ "${1:-}" == "--cache-only" ]]; then
  cached_helper="$(mktemp nightly-helper/.ghostty.XXXXXX)"
  trap 'rm -f "$cached_helper"' EXIT
  if ! build_helper "$cached_helper" --cache-only || ! strip -S -x "$cached_helper"; then
    echo "No usable local Ghostty CLI helper cache"
    exit 0
  fi
  mv -f "$cached_helper" nightly-helper/ghostty
  echo "NIGHTLY_LOCAL_HELPER_HIT=true" >> "$GITHUB_ENV"
  echo "ghostty-cli-helper-build=$(git rev-parse HEAD)"
  exit 0
fi

echo "Ghostty CLI helper cache: ${HELPER_CACHE_HIT:-false}" | tee -a "$GITHUB_STEP_SUMMARY"
# A helper build that misses every cache has Zig fetch Ghostty's packages itself, and Zig's own HTTPS client
# failed on the macOS 27 nightly Mac ("unable to connect to server: TlsInitializationFailed" for glslang,
# nightly-next run 45594076083, 2026-11-25) when its Zig package cache had missed too. Seed the cache from our
# mirror with curl first (scripts/ci/seed-zig-package-archives.sh, as zig-fetch-all.sh does for the source
# archive): Zig then unpacks each package from p/<hash>.tar.gz with no network, and checks its hash. Best effort:
# a package the seed cannot place is left for Zig, as before.
# NEXT's helper performs verified local cache lookup before it fetches packages on a real miss.
# Older main/build-source snapshots do not contain that implementation. Retain their eager seed
# and the caller's explicit prefetch-disable fallback; never assume the overlay implies a new helper.
helper_prefetches=false
if [[ "${CMUX_GHOSTTY_HELPER_PREFETCH:-1}" != 0 ]] &&
  grep -Fq 'prefetch_ghostty_packages "$zig_bin"' scripts/build-ghostty-cli-helper.sh; then
  helper_prefetches=true
fi
if [[ "$helper_prefetches" != true && "${HELPER_CACHE_HIT:-false}" != true && "${CMUX_ZIG_SEED:-1}" != 0 ]]; then
  zig_cache="${ZIG_GLOBAL_CACHE_DIR:-}"
  if [[ -z "$zig_cache" ]]; then
    zig_cache="$("${CMUX_ZIG:-zig}" env 2>/dev/null | sed -n 's/.*global_cache_dir"\{0,1\} *[:=] *"\([^"]*\)".*/\1/p' | head -1)" || zig_cache=""
  fi
  if [[ -n "$zig_cache" ]]; then
    mkdir -p "$zig_cache/p" "$zig_cache/tmp"
    bash scripts/ci/seed-zig-package-archives.sh "$zig_cache" ghostty || echo "::warning title=Ghostty CLI helper::seeding Zig's package cache from the mirror failed; Zig fetches what is missing"
  fi
fi
scratch="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nightly-ghostty-helper.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
build_log="$scratch/build.log"
if build_helper nightly-helper/ghostty 2>&1 | tee "$build_log"; then
  :
else
  status=$?
  # Zig can still have a cache manifest for a compiler-runtime archive that
  # has disappeared. Retry the helper once with empty generated caches.
  # Its existing package prefetch seeds the retry from the verified mirror.
  if [[ "$helper_prefetches" != true || -z "${ZIG_GLOBAL_CACHE_DIR:-}" ]] ||
      ! grep -Fq 'error: failed to parse archive: FileNotFound' "$build_log" ||
      ! grep -F "note: while parsing ${ZIG_GLOBAL_CACHE_DIR%/}/o/" "$build_log" |
        grep -E '/lib(compiler_rt|ubsan_rt)\.a$' >/dev/null; then
    exit "$status"
  fi
  echo "::warning title=Ghostty CLI helper::Zig runtime archive missing from the shared cache; retrying once in job scratch"
  ZIG_GLOBAL_CACHE_DIR="$scratch/global" ZIG_LOCAL_CACHE_DIR="$scratch/local" build_helper nightly-helper/ghostty
fi
# The provenance line resolve-nightly-ghostty-cli-helper reads later.
echo "ghostty-cli-helper-build=$(git rev-parse HEAD)"
