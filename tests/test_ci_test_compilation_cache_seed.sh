#!/usr/bin/env bash
# Regression test for the app-host test build that nightly's DerivedData seeder
# and the pull request compile admission job share. Neither restores or saves
# the Debug compilation cache (xcode-compilation-test-*): nothing read it.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CI_FILE="$ROOT_DIR/.github/workflows/ci-macos.yml"
# nightly.yml with its scripts/ci/nightly-steps/ step scripts inline (tests/nightly_workflow_text.py).
SCRIPT="$ROOT_DIR/scripts/ci/compile-app-host-test-product.sh"
BASE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/cmux-compile-cache-seed.XXXXXX")"
trap 'rm -rf "$BASE_TMP"' EXIT

setup_stub_dir() {
  TMP_DIR="$BASE_TMP/$1"
mkdir -p "$TMP_DIR/bin" "$TMP_DIR/work"
cat > "$TMP_DIR/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "-version" ]; then
  echo "Xcode ${STUB_XCODE_VERSION:-26.3}"
  exit 0
fi
printf '%s\n' "$@" >> "$STUB_XCODEBUILD_ARGS"
echo "---" >> "$STUB_XCODEBUILD_ARGS"
# Resolution fails for the first STUB_RESOLVE_FAILS_UNTIL attempts, then reports
# success, and writes the binary artifacts only from the attempt named by
# STUB_RESOLVE_ARTIFACTS_FROM.
packages=""
scheme=""
resolving=0
skip_updates=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -scheme) scheme="$2"; shift ;;
    -clonedSourcePackagesDirPath) packages="$2"; shift ;;
    -resolvePackageDependencies) resolving=1 ;;
    -skipPackageUpdates) skip_updates=1 ;;
  esac
  shift
done
if [ -n "$scheme" ]; then echo "build output for $scheme"; fi
if [ "$resolving" -eq 1 ]; then
  echo x >> "$STUB_RESOLVE_ATTEMPTS"
  # A package cache missing a pinned revision fails an offline resolve.
  if [ "$skip_updates" -eq 1 ] && [ -n "${STUB_SKIP_UPDATES_FAILS:-}" ]; then
    exit 74
  fi
  if [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -le "${STUB_RESOLVE_FAILS_UNTIL:-0}" ]; then
    # A failed resolve that leaves a partial clone behind.
    mkdir -p "$packages/checkouts/partial-clone"
    exit 74
  fi
  if [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ge "${STUB_RESOLVE_ARTIFACTS_FROM:-1}" ]; then
    mkdir -p "$packages/artifacts/sparkle/Sparkle/Sparkle.xcframework" \
      "$packages/artifacts/sentry-cocoa/Sentry/Sentry.xcframework"
  fi
fi
STUB
chmod +x "$TMP_DIR/bin/xcodebuild"
export STUB_RESOLVE_ATTEMPTS="$TMP_DIR/resolve-attempts.txt"
export STUB_XCODEBUILD_ARGS="$TMP_DIR/args.txt"
# swiftpm-manifest-cache.sh runs resolves under a fixed environment.
export CMUX_CI_SWIFTPM_KEEP_ENV="STUB_RESOLVE_ATTEMPTS STUB_XCODEBUILD_ARGS STUB_SKIP_UPDATES_FAILS STUB_RESOLVE_FAILS_UNTIL STUB_RESOLVE_ARTIFACTS_FROM STUB_XCODE_VERSION"

run_script() {
  (cd "$TMP_DIR/work" && PATH="$TMP_DIR/bin:$PATH" "$SCRIPT" "$@")
}
}

run_group_yaml() {
  NIGHTLY_FILE="$BASE_TMP/nightly-expanded.yml"
  CACHE_FILE="$BASE_TMP/nightly-cache-expanded.yml"
  python3 "$ROOT_DIR/tests/nightly_workflow_text.py" > "$NIGHTLY_FILE" &
  _p1=$!
  python3 "$ROOT_DIR/tests/nightly_workflow_text.py" nightly-compilation-cache.yml > "$CACHE_FILE" &
  _p2=$!
  wait "$_p1"
  wait "$_p2"
# Prints one job's body.
job_body() {
  awk -v job="$2" '
    $0 ~ "^  "job":" { in_job=1; next }
    in_job && /^  [^[:space:]#][^:]*:[[:space:]]*(#.*)?$/ { in_job=0 }
    in_job { print }
  ' "$1"
}

ADMISSION="$(job_body "$CI_FILE" "macos-compile-admission")"
SEEDER="$(job_body "$CACHE_FILE" "refresh-test-compilation-cache")"
SEED_CALLER="$(job_body "$NIGHTLY_FILE" "refresh-compilation-caches")"

if [ -z "$ADMISSION" ] || [ -z "$SEEDER" ] || [ -z "$SEED_CALLER" ]; then
  echo "FAIL: expected ci-macos.yml macos-compile-admission, nightly-compilation-cache.yml refresh-test-compilation-cache"
  echo "      and nightly.yml refresh-compilation-caches (its caller)"
  exit 1
fi

# A cache entry is keyed on the whole compiler invocation. If either job builds
# the product by hand, the two drift and the seed stops hitting without any
# job failing.
for pair in "admission:$ADMISSION" "seeder:$SEEDER"; do
  name="${pair%%:*}"
  body="${pair#*:}"
  if ! grep -Fq 'scripts/ci/compile-app-host-test-product.sh canonical-build' <<<"$body" \
    || ! grep -Fq 'scripts/ci/compile-app-host-test-product.sh canonical-fingerprint' <<<"$body"; then
    echo "FAIL: the $name job must build and fingerprint through scripts/ci/compile-app-host-test-product.sh"
    exit 1
  fi
  if grep -Eq 'xcodebuild .*build-for-testing|^[[:space:]]+build-for-testing' <<<"$body"; then
    echo "FAIL: the $name job must not hand-roll the app-host test build; change scripts/ci/compile-app-host-test-product.sh"
    exit 1
  fi
done
echo "PASS: admission and the seeder build the app-host test product through one script"

# Pools may differ: the executable canonical recipe test checks absolute paths.

# The build paths are part of every cache entry, so both jobs must derive the
# same per-runner root before cleanup and export it for later steps.
for line in \
  'root="$(scripts/ci/canonical-build-root.sh --print-root)"' \
  'CMUX_COMPILE_ADMISSION_DERIVED_DATA=$root/derived-data-compile-admission' \
  'CMUX_COMPILE_ADMISSION_CAS=$root/compile-admission-cas'; do
  if ! grep -Fq "$line" <<<"$ADMISSION" || ! grep -Fq "$line" <<<"$SEEDER"; then
    echo "FAIL: admission and the seeder must both set $line"
    exit 1
  fi
done
echo "PASS: admission and the seeder build from the same paths"

# Pull-request compile admission does not restore the test compilation cache.
# Swift keys every compile job on its whole module, so the one-module `cmux`
# app target (and cmuxUITests) missed on every file: 581 of 581 and 566 of 566
# in two sampled admission logs on 2026-09-24, although the key, path and
# Xcode matched the seed exactly. Only modules unchanged since the six-hourly
# seed hit, and those are what the adopted DerivedData seed already leaves
# up to date. The restore cost 13-43 s and a 932 MB download on every run.
# Admission still computes the fingerprint: the DerivedData seed is keyed on it.
if grep -Fq 'xcode-compilation-test-' <<<"$ADMISSION" \
  || grep -Eq '^      - name: Restore test compilation cache' <<<"$ADMISSION"; then
  echo "FAIL: macos-compile-admission must not restore the test compilation cache;"
  echo "      the app target misses on every file and the DerivedData seed covers the rest"
  exit 1
fi
if ! grep -Fq 'steps.compilation-cache-key.outputs.fingerprint' <<<"$ADMISSION"; then
  echo "FAIL: macos-compile-admission must still key the DerivedData seed on the canonical fingerprint"
  exit 1
fi
echo "PASS: pull requests skip the test compilation cache and keep the fingerprint for the seed"

# Nothing reads the Debug compilation cache, so the seeder no longer restores,
# bounds or saves it. Each run uploaded a multi-GB CAS
# that no job restored. Its local CAS stays: the build still takes a path.
if grep -Fq 'xcode-compilation-test-' "$NIGHTLY_FILE" "$CACHE_FILE" \
  || grep -Eq '^      - name: (Restore|Bound|Save) test compilation cache' <<<"$SEEDER"; then
  echo "FAIL: refresh-test-compilation-cache must not restore, bound or save the test compilation cache;"
  echo "      no job reads it. The DerivedData seed is what admission adopts."
  exit 1
fi
echo "PASS: the seeder writes only the DerivedData seed, not the unread test compilation cache"

if ! grep -Eq "if: github\.event_name == 'schedule'" <<<"$SEED_CALLER" || ! grep -Fq 'uses: ./.github/workflows/nightly-compilation-cache.yml' <<<"$SEED_CALLER"; then
  echo "FAIL: refresh-test-compilation-cache must stay on the cache-warming schedule so it does not take a macOS slot per merge"
  exit 1
fi
echo "PASS: the seeder runs on the cache-warming schedule"
if ! awk '
  /^      - name: / { step = $0 }
  step ~ /name: Cache Swift packages$/ && /^        id: swift-package-cache$/ { id = 1 }
  step ~ /name: Resolve Swift packages$/ && /CMUX_CI_SWIFTPM_CACHE_EXACT_HIT: \$\{\{ steps\.swift-package-cache\.outputs\.cache-hit \}\}/ { wired = 1 }
  step ~ /name: Resolve Swift packages$/ && /CMUX_CI_MOVE_SOURCE_PACKAGES: "1"/ { moved = 1 }
  END { exit !(id && wired && moved) }
' <<<"$ADMISSION"; then
  echo "FAIL: macos-compile-admission must pass the package cache's exact-hit output to resolve and move, not copy, the cache"
  exit 1
fi
echo "PASS: an exact package-cache hit resolves without remote fetches, with a normal-resolve fallback"
for name_and_body in "macos-compile-admission:$ADMISSION" "refresh-test-compilation-cache:$SEEDER"; do
  if ! grep -Fq 'scripts/ci/compile-app-host-test-product.sh canonical-resolve' <<<"${name_and_body#*:}"; then
    echo "FAIL: the ${name_and_body%%:*} job must resolve packages through scripts/ci/compile-app-host-test-product.sh"
    exit 1
  fi
done
}

run_group_build() {
  setup_stub_dir g_build
first="$(run_script fingerprint /tmp/derived-a)"
again="$(run_script fingerprint /tmp/derived-a)"
other_path="$(run_script fingerprint /tmp/derived-b)"
other_xcode="$(STUB_XCODE_VERSION=26.5 run_script fingerprint /tmp/derived-a)"
if [ "$first" != "$again" ] || [ "$first" = "$other_path" ] || [ "$first" = "$other_xcode" ] || [ -z "$first" ]; then
  echo "FAIL: the fingerprint must be stable and must change with the build path and the toolchain"
  exit 1
fi
echo "PASS: the fingerprint follows the build path and the toolchain"

run_script build "$TMP_DIR/derived" "$TMP_DIR/packages" "$TMP_DIR/cas" "$TMP_DIR/build.log" >/dev/null
canonical_root="$("$ROOT_DIR/scripts/ci/canonical-build-root.sh" --print-root)"
printf -v prefix_map_flags \
  'OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -file-prefix-map -Xfrontend %s=/private/tmp/cmux-test-source -Xfrontend -debug-prefix-map -Xfrontend %s=/private/tmp/cmux-test-source $(CMUX_CI_SWIFT_FLAGS_$(TARGET_NAME))' \
  "$canonical_root" "$canonical_root"
for expected in \
  cmux \
  build \
  -showBuildTimingSummary \
  'COMPILATION_CACHE_ENABLE_CACHING=$(CMUX_CI_COMPILATION_CACHE_$(TARGET_NAME):default=YES)' \
  "COMPILATION_CACHE_CAS_PATH=$TMP_DIR/cas" \
  "$TMP_DIR/derived" \
  "$TMP_DIR/packages"; do
  if ! grep -Fxq -- "$expected" "$STUB_XCODEBUILD_ARGS"; then
    echo "FAIL: the build must pass $expected to xcodebuild"
    exit 1
  fi
done
if [ "$(grep -c '^---$' "$STUB_XCODEBUILD_ARGS")" -ne 1 ] || [ ! -d "$TMP_DIR/cas" ]; then
  echo "FAIL: the build must run the app scheme once against an existing CAS directory"
  exit 1
fi
# The app scheme has no test targets, so it compiles with a plain build.
if [ "$(grep -Fxc -- build "$STUB_XCODEBUILD_ARGS")" -ne 1 ] \
  || [ "$(grep -Fxc -- build-for-testing "$STUB_XCODEBUILD_ARGS")" -ne 0 ]; then
  echo "FAIL: the app scheme must compile with build, never build-for-testing"
  exit 1
fi
for removed in cmux-unit cmux-numeric-locale cmux-cli-tests; do
  if grep -Fxq -- "$removed" "$STUB_XCODEBUILD_ARGS"; then
    echo "FAIL: the build must not name the deleted $removed scheme"
    exit 1
  fi
done
echo "PASS: the build compiles the app scheme, with the compilation cache on"
for version in 26.3 26.6 26.6.1 27.0; do
  : > "$STUB_XCODEBUILD_ARGS"
  STUB_XCODE_VERSION="$version" run_script build "$TMP_DIR/derived" "$TMP_DIR/packages" "$TMP_DIR/cas" "$TMP_DIR/build.log" >/dev/null
  if ! grep -Fxq -- CMUX_CI_COMPILATION_CACHE_cmux=NO "$STUB_XCODEBUILD_ARGS"; then
    echo "FAIL: on Xcode $version the app target must build without the compilation cache"
    exit 1
  fi
done
echo "PASS: the app target builds without the compilation cache on every Xcode"
if ! grep -Fxq 'build output for cmux' "$TMP_DIR/derived/cmux-build.log"; then
  echo "FAIL: the warning-budget log must retain the app build output"
  exit 1
fi
echo "PASS: app warnings are captured in the warning-budget log"
}

run_group_retries() {
  setup_stub_dir g_retries
# A restored package cache can make resolution succeed without the binary
# artifacts, and the build cannot resolve again.
: > "$STUB_RESOLVE_ATTEMPTS"
mkdir -p "$TMP_DIR/stale-packages/checkouts"
if ! STUB_RESOLVE_ARTIFACTS_FROM=2 run_script resolve "$TMP_DIR/derived" "$TMP_DIR/stale-packages" >/dev/null 2>&1 \
  || [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ne 2 ] \
  || [ -d "$TMP_DIR/stale-packages/checkouts" ]; then
  echo "FAIL: resolve must clear the package cache and retry when the binary artifacts are missing"
  exit 1
fi
: > "$STUB_RESOLVE_ATTEMPTS"
if ! STUB_RESOLVE_FAILS_UNTIL=1 STUB_RESOLVE_ARTIFACTS_FROM=2 run_script resolve "$TMP_DIR/derived" "$TMP_DIR/failed-packages" >/dev/null 2>&1 \
  || [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ne 2 ] \
  || [ -d "$TMP_DIR/failed-packages/checkouts/partial-clone" ]; then
  echo "FAIL: resolve must clear the partial clone a failed attempt leaves and retry"
  exit 1
fi
: > "$STUB_RESOLVE_ATTEMPTS"
if STUB_RESOLVE_ARTIFACTS_FROM=9 run_script resolve "$TMP_DIR/derived" "$TMP_DIR/never-packages" >/dev/null 2>&1 \
  || [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ne 3 ]; then
  echo "FAIL: resolve must fail after three attempts without the binary artifacts"
  exit 1
fi
echo "PASS: resolve retries until the binary artifacts exist, in both jobs"

if run_script bogus >/dev/null 2>&1 || run_script build only-one-arg >/dev/null 2>&1; then
  echo "FAIL: the script must reject unknown commands and short argument lists"
  exit 1
fi
echo "PASS: the script rejects bad usage"
}

run_group_exact_kept() {
  setup_stub_dir g_exact_kept
# An exact `spm-` hit was saved after a successful resolve of this same
# Package.resolved, so its repositories already hold every pinned revision.
# Resolving it must not fetch every package remote again. Anything short of an
# exact hit, or an offline resolve that fails, keeps the normal resolve.
: > "$STUB_RESOLVE_ATTEMPTS"
: > "$STUB_XCODEBUILD_ARGS"
mkdir -p "$TMP_DIR/exact-packages/checkouts/kept"
if ! CMUX_CI_SWIFTPM_CACHE_EXACT_HIT=true run_script resolve "$TMP_DIR/derived" "$TMP_DIR/exact-packages" >/dev/null 2>&1 \
  || [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ne 1 ] \
  || ! grep -Fxq -- -skipPackageUpdates "$STUB_XCODEBUILD_ARGS"; then
  echo "FAIL: an exact package-cache hit must resolve once without fetching package remotes"
  exit 1
fi
: > "$STUB_RESOLVE_ATTEMPTS"
: > "$STUB_XCODEBUILD_ARGS"
if ! CMUX_CI_SWIFTPM_CACHE_EXACT_HIT=true STUB_SKIP_UPDATES_FAILS=1 run_script resolve "$TMP_DIR/derived" "$TMP_DIR/exact-packages" >/dev/null 2>&1 \
  || [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ne 2 ] \
  || [ "$(grep -cFx -- -skipPackageUpdates "$STUB_XCODEBUILD_ARGS")" -ne 1 ] \
  || [ ! -d "$TMP_DIR/exact-packages/checkouts/kept" ]; then
  echo "FAIL: a failed offline resolve must fall back to a normal resolve of the same restored cache"
  exit 1
fi
for hit in "" false; do
  : > "$STUB_RESOLVE_ATTEMPTS"
  : > "$STUB_XCODEBUILD_ARGS"
  if ! CMUX_CI_SWIFTPM_CACHE_EXACT_HIT="$hit" run_script resolve "$TMP_DIR/derived" "$TMP_DIR/prefix-packages" >/dev/null 2>&1 \
    || grep -Fxq -- -skipPackageUpdates "$STUB_XCODEBUILD_ARGS"; then
    echo "FAIL: a prefix restore or a miss must fetch package remotes as before (hit='$hit')"
    exit 1
  fi
done
# An owned Mac's kept packages are no `spm-` hit. A resolve stamps them with
# the Package.resolved it resolved, and a matching stamp resolves offline the
# way an exact hit does. A changed Package.resolved, or a failed offline
# resolve, keeps the normal resolve.
RESOLVED_DIR="$TMP_DIR/work/cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$RESOLVED_DIR"
echo '{"pins":["a"]}' > "$RESOLVED_DIR/Package.resolved"
rm -rf "$TMP_DIR/kept-packages"
: > "$STUB_RESOLVE_ATTEMPTS"
: > "$STUB_XCODEBUILD_ARGS"
if ! run_script resolve "$TMP_DIR/derived" "$TMP_DIR/kept-packages" >/dev/null 2>&1 \
  || grep -Fxq -- -skipPackageUpdates "$STUB_XCODEBUILD_ARGS" \
  || [ ! -s "$TMP_DIR/kept-packages/.cmux-resolved-sha256" ]; then
  echo "FAIL: an unstamped package directory must resolve normally and be stamped"
  exit 1
fi
: > "$STUB_RESOLVE_ATTEMPTS"
: > "$STUB_XCODEBUILD_ARGS"
if ! run_script resolve "$TMP_DIR/derived" "$TMP_DIR/kept-packages" >/dev/null 2>&1 \
  || [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ne 1 ] \
  || ! grep -Fxq -- -skipPackageUpdates "$STUB_XCODEBUILD_ARGS" \
  || [ ! -s "$TMP_DIR/kept-packages/.cmux-resolved-sha256" ]; then
  echo "FAIL: packages stamped for this Package.resolved must resolve once without fetching package remotes"
  exit 1
fi
: > "$STUB_RESOLVE_ATTEMPTS"
: > "$STUB_XCODEBUILD_ARGS"
if ! STUB_SKIP_UPDATES_FAILS=1 run_script resolve "$TMP_DIR/derived" "$TMP_DIR/kept-packages" >/dev/null 2>&1 \
  || [ "$(wc -l < "$STUB_RESOLVE_ATTEMPTS")" -ne 2 ] \
  || [ ! -s "$TMP_DIR/kept-packages/.cmux-resolved-sha256" ]; then
  echo "FAIL: a failed offline resolve of stamped packages must fall back to a normal resolve"
  exit 1
fi
echo '{"pins":["b"]}' > "$RESOLVED_DIR/Package.resolved"
: > "$STUB_RESOLVE_ATTEMPTS"
: > "$STUB_XCODEBUILD_ARGS"
if ! run_script resolve "$TMP_DIR/derived" "$TMP_DIR/kept-packages" >/dev/null 2>&1 \
  || grep -Fxq -- -skipPackageUpdates "$STUB_XCODEBUILD_ARGS"; then
  echo "FAIL: packages stamped for another Package.resolved must fetch package remotes"
  exit 1
fi
: > "$STUB_RESOLVE_ATTEMPTS"
: > "$STUB_XCODEBUILD_ARGS"
if STUB_RESOLVE_FAILS_UNTIL=9 run_script resolve "$TMP_DIR/derived" "$TMP_DIR/kept-packages" >/dev/null 2>&1 \
  || [ -e "$TMP_DIR/kept-packages/.cmux-resolved-sha256" ]; then
  echo "FAIL: a failed resolve must leave no stamp behind"
  exit 1
fi
rm -rf "$TMP_DIR/work/cmux.xcodeproj"
echo "PASS: kept packages stamped for this Package.resolved resolve offline, with a normal-resolve fallback"
}

specs=""
for grp in run_group_yaml run_group_build run_group_retries run_group_exact_kept; do
  log_path="$BASE_TMP/${grp}.log"
  ("$grp") >"$log_path" 2>&1 &
  specs="${specs}${grp}:$!:${log_path} "
done

failed=0
for spec in $specs; do
  grp="${spec%%:*}"
  rest="${spec#*:}"
  pid="${rest%%:*}"
  log_path="${rest#*:}"
  rc=0
  wait "$pid" || rc=$?
  cat "$log_path"
  if [ "$rc" -ne 0 ]; then
    echo "FAIL: parallel group $grp exited $rc" >&2
    failed=1
  fi
done
[ "$failed" -eq 0 ]
