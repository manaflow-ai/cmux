#!/usr/bin/env bash
# seed-derived-data-step.sh [--root N]
#
# The Mac half of .github/workflows/seed-derived-data.yml's `seed` job, run as
# a cmux-ci fleet step (cmuxterm-hq build-fleet/cmd/controller/ci_step.go,
# seedDerivedDataScript) instead of in a runner that holds a whole Mac for
# the job (2026-11-29, Leo: single-label runners must stop taking over entire
# Macs; follow CI v2 / RFD 0030). The worker admits it through the mini's
# capacity ledger, sized as a Release compile, beside other steps.
#
# It builds this checkout's app-host Debug product in canonical root N (1:
# /private/tmp/cmux-ci, N: /private/tmp/cmux-ci-N) on the nearest earlier
# seed, as the runner job did: adopt, record, canonical-build, prune, then
# packs one bundle, the step's only artifact:
#
#   .build/seed-derived-data-step/seed-bundle.tar
#     meta.json                  keys, adoption and build facts (no secrets)
#     seed.tar.zst               the DerivedData in r2-cache.sh's save layout
#
# No app-host product: only decide's publisher pool (a Blacksmith pool, which
# keeps its runner route) publishes it, and its receipt names the run.
# The seed is not per-machine state: consumers restore it from R2 by key
# (width, toolchain, canonical root), so it can be built on any ci-steps mini.
# The step holds no secret and no GitHub token: seed history comes from the
# checkout's own git (CMUX_SEED_GIT_DIR) and seeds from the public bucket.
# The Linux waiter saves the archive to R2.
#
# Exit 0: built (meta.json says whether the seed is saveable). Exit 75: the
# Mac could not be set up (root, Xcode, Rust, GhosttyKit), not the commit's
# fault. Any other status: the build failed.
set -euo pipefail

root_number=1
if [ "${1:-}" = --root ]; then
  case "${2:-}" in [1-9]) root_number="$2" ;; *) echo "usage: $0 [--root 1-9]" >&2; exit 64 ;; esac
  shift 2
fi
[ "$#" -eq 0 ] || { echo "usage: $0 [--root 1-9]" >&2; exit 64; }

workspace="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
cd "$workspace"
head="$(git rev-parse HEAD)"
out="$workspace/.build/seed-derived-data-step"
rm -rf "$out"
mkdir -p "$out/bundle"

setup_failed() {
  echo "::warning::seed-derived-data-step: setup failed ($1); no seed" >&2
  exit 75
}

if [ "$root_number" = 1 ]; then root=/private/tmp/cmux-ci; else root="/private/tmp/cmux-ci-$root_number"; fi
export CMUX_CI_CANONICAL_ROOT="$root"
export CMUX_CI_CANONICAL_SRC="$root/src"
export CMUX_COMPILE_ADMISSION_DERIVED_DATA="$root/derived-data-compile-admission"
export CMUX_COMPILE_ADMISSION_CAS="$root/compile-admission-cas"
export CMUX_SKIP_ZIG_BUILD=1
export CMUX_CI_REQUIRED_MACOS_SDK_MAJOR="${CMUX_CI_REQUIRED_MACOS_SDK_MAJOR:-26}"
export CI=true
# The seed key's runner fields, as compile admission sees them on an owned mini.
export RUNNER_OS=macOS RUNNER_ARCH=ARM64
export CMUX_SEED_GIT_DIR="$workspace/.git"
export CI_CACHE_R2_PUBLIC_URL="${CI_CACHE_R2_PUBLIC_URL:-https://ci-cache.cmux.com}"
unset GITHUB_ENV GITHUB_OUTPUT GH_TOKEN GITHUB_TOKEN CMUX_SEED_LOCAL_CACHE
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
dd="$CMUX_COMPILE_ADMISSION_DERIVED_DATA"

# The canonical root is shared with owned compile admission on this mini: hold
# it, as the runner job did, before clearing it. No helper means no safe root.
helper=/Users/Shared/cmux-build-fleet/bin/glaeda-canonical-root
[ -x "$helper" ] || setup_failed "no $helper to hold $root"
"$helper" take "$root" --wait 1800 >/dev/null || setup_failed "could not hold $root"
release_root() { "$helper" release "$root" >/dev/null 2>&1 || true; }
trap release_root EXIT

for path in ghostty vendor/bonsplit; do
  if ! [ -e "$path/.git" ]; then
    bash scripts/ci/init-submodule.sh "$path" || setup_failed "submodule $path"
  fi
done
git submodule update --init --recursive >/dev/null 2>&1 || setup_failed "submodules"

scripts/ci/clear-dirs.sh "$dd" "$CMUX_COMPILE_ADMISSION_CAS" || setup_failed "clear $root"

xcode_env="$(mktemp "$out/xcode-env.XXXXXX")"
GITHUB_ENV="$xcode_env" ./scripts/select-ci-xcode.sh || setup_failed "select Xcode"
while IFS= read -r assignment; do
  case "$assignment" in DEVELOPER_DIR=*) export "${assignment?}" ;; esac
done < "$xcode_env"
rm -f "$xcode_env"

fingerprint="$(scripts/ci/compile-app-host-test-product.sh canonical-fingerprint "$dd")" || setup_failed "fingerprint"
prefix="admission-derived-data-v1-${RUNNER_OS}-${RUNNER_ARCH}-${fingerprint}-"
scoped="$(python3 scripts/ci/seed_derived_data.py scope "$prefix")"
test -n "$scoped" || setup_failed "seed scope"

./scripts/install-rust-ci.sh || setup_failed "install Rust"
./scripts/download-prebuilt-ghosttykit.sh || setup_failed "download GhosttyKit"
./scripts/build-cmux-cua.sh --source-only || setup_failed "fetch cmux-cua"

json_field() { python3 -c 'import json,sys; print(json.loads(sys.stdin.read().strip().splitlines()[-1]).get(sys.argv[1], ""))' "$1" 2>/dev/null || true; }
scripts/ci/compile-app-host-test-product.sh canonical-resolve "$dd" "$workspace/.ci-source-packages" \
  || setup_failed "resolve Swift packages"

# The runner route bounds adopt with timeout-minutes: 8. macOS ships no GNU
# timeout (Homebrew's is gtimeout); without one adopt runs unbounded, under the
# step's own --timeout, rather than failing into a cold build every time.
adopt_bound=()
for candidate in timeout gtimeout; do
  if "$candidate" --version 2>/dev/null | grep GNU >/dev/null; then adopt_bound=("$candidate" 480); break; fi
done
adopt_json="$(${adopt_bound[@]+"${adopt_bound[@]}"} python3 scripts/ci/seed_derived_data.py adopt "$CMUX_CI_CANONICAL_SRC" "$dd" "$prefix" "$head" || true)"
adopt_hit="$(printf '%s\n' "$adopt_json" | json_field hit)"
python3 scripts/ci/seed_derived_data.py record "$CMUX_CI_CANONICAL_SRC" "$dd"

started="$(date +%s)"
build_status=0
scripts/ci/compile-app-host-test-product.sh canonical-build "$dd" "$workspace/.ci-source-packages" "$CMUX_COMPILE_ADMISSION_CAS" \
  || build_status=$?
build_seconds="$(( $(date +%s) - started ))"
if [ "$adopt_hit" = true ]; then defaults delete com.apple.dt.XCBuild IgnoreFileSystemDeviceInodeChanges >/dev/null 2>&1 || true; fi
[ "$build_status" -eq 0 ] || { echo "seed-derived-data-step: build failed ($build_status)" >&2; exit "$build_status"; }

bound_json="$(python3 scripts/ci/seed_derived_data.py prune "$dd")"
save="$(printf '%s\n' "$bound_json" | json_field save)"
if [ "$save" = true ]; then
  # r2-cache.sh save's exact layout, so the waiter uploads these bytes as is.
  tar -cf - -C "$dd" . | zstd -T0 -3 --long=27 -q -o "$out/bundle/seed.tar.zst"
fi

python3 - "$out/bundle/meta.json" <<EOF
import json, sys
json.dump({"head": "$head", "root": "$root_number", "prefix": "$prefix", "scoped": "$scoped",
           "key": "$scoped$head", "save": "$save",
           "adopt_hit": "$adopt_hit", "build_seconds": "$build_seconds"},
          open(sys.argv[1], "w"), sort_keys=True)
EOF
tar -cf "$out/seed-bundle.tar" -C "$out/bundle" .
rm -rf "$out/bundle"
echo "seed-derived-data-step: root $root_number, $scoped$head, save=$save build=${build_seconds}s"
