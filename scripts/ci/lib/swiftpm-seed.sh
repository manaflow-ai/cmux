# shellcheck shell=bash
# swiftpm_seed_package_cache ROOT PACKAGE_CACHE: link every pinned binary artifact of ROOT's CmuxNext package
# graph from the host's checksum-keyed store into PACKAGE_CACHE/artifacts, the directory xcodebuild reads when it
# is given -packageCachePath PACKAGE_CACHE (never the account's default SwiftPM cache). Hard links, so a warm
# host downloads nothing; what the store lacks is fetched with curl and checked against its manifest checksum
# (swiftpm_prefetch_binary_artifacts.py). It never fails: the resolve fetches whatever the seed missed, and the
# xcodebuild wrapper retries that fetch when it times out (run-xcodebuild-with-diagnostics.sh).
#
# Every script that passes -packageCachePath seeds through here (tests/test_swiftpm_seed_package_cache.py). The
# golden compile seeded the default cache instead, so on a seed miss xcodebuild downloaded every binary target
# from GitHub and the compile failed when Sentry's and GhosttyNextKit's downloads timed out (run 48471380662,
# 2026-12-09); the nightly Release build had the same bug once (run 47487073551).
# CMUX_SWIFTPM_SKIP_SEED=1 skips it.
swiftpm_seed_package_cache() {
  local root="$1" package_cache="$2"
  local seed="$root/scripts/ci/swiftpm_prefetch_binary_artifacts.py"
  [[ "$(uname -s)" == Darwin && "${CMUX_SWIFTPM_SKIP_SEED:-0}" != 1 ]] || return 0
  [[ -f "$seed" && -d "$root/Packages/macOS/CmuxNext" ]] || return 0
  echo "==> Seeding SwiftPM's package cache ($package_cache/artifacts) from the host's artifact store"
  CMUX_SWIFTPM_PIN_CHECKOUTS="$(dirname "$package_cache")/checkouts" \
    python3 -I "$seed" --package-path "$root/Packages/macOS/CmuxNext" --cache "$package_cache/artifacts" \
    || echo "::warning title=Swift package artifacts::seeding $package_cache/artifacts failed; SwiftPM fetches what it lacks"
  return 0
}
