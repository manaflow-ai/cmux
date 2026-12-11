#!/usr/bin/env bash
# compile-app-host-test-product.sh fingerprint <derived-data>
# compile-app-host-test-product.sh resolve <derived-data> <source-packages>
# compile-app-host-test-product.sh build <derived-data> <source-packages> <cas-path> [log]
#
# Compiles the app-host test product with Xcode's compilation cache on for
# every target except cmuxTests, and except the app before Xcode 26.6 (see
# build()). cmuxTests also emits no Swift module. Owned minis add the deployed
# fleet-cas node's remote settings; other runners use the local CAS path and
# the scheduled seed writer. A cache entry is keyed on the whole compiler
# invocation and on absolute paths, so both jobs must build through this
# script or they stop sharing hits without anything failing.
#
# `fingerprint` keys the cache. A cache entry bakes in the absolute source and
# derived-data paths, so which paths the build used decides whether a seed can
# hit at all. Runner pools disagree about those paths -- Blacksmith checks out
# under /Users/runner/_work, WarpBuild under /Users/runner/work -- so a seed
# built on one pool could never hit on another.
#
# scripts/ci/canonical-build-root.sh removes that disagreement by building from
# a stable per-runner location every job on that runner can reproduce. A
# self-hosted runner derives its root from RUNNER_NAME, so another runner on
# the same Mac cannot remove its source tree or DerivedData. The root is part
# of the fingerprint when it is not the historical default, so a build never
# adopts a cache whose absolute paths belong to another runner.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "usage: $0 fingerprint <derived-data>" >&2
  echo "       $0 resolve <derived-data> <source-packages>" >&2
  echo "       $0 build <derived-data> <source-packages> <cas-path> [log]" >&2
  echo "prefix fingerprint/resolve/build with canonical- for the shared CI paths" >&2
  exit 64
}

# Same limit as the Release seed in nightly.yml.
cache_limit_bytes=3221225472

# Keep root selection in sync with scripts/ci/canonical-build-root.sh.
CANONICAL_BUILD_ROOT="$("$SCRIPT_DIR/canonical-build-root.sh" --print-root)"

# How Swift Build's llbuild decides a file changed. The default,
# device-agnostic, compares modification times, which cannot survive a move to
# another runner: Blacksmith images install Xcode at different times, so every
# SDK header and prebuilt module a task discovered has another mtime there, and
# Xcode rewrites the generated package module maps with identical bytes on the
# first build after a DerivedData seed is adopted. Run 36022099083 adopted a
# seed of its own base commit and still reran 94 SwiftDriver and 64
# SwiftEmitModule tasks, every third-party package included, for 1,616 Xcode
# files whose only difference was the mtime. checksum-only compares contents,
# so an input that did not change is not rebuilt wherever it came from. Swift
# Build reads the setting from the environment of the xcodebuild that launches
# it, so it reaches only these builds. A build database written in one mode
# reruns every task in the other, so the mode is part of the fingerprint.
XCBUILD_FILE_SYSTEM_MODE=checksum-only
# Keep compiler metadata independent of the producer's canonical root. Test
# fixtures that need source files use cmuxTestSourceURL(), which resolves
# #fileID against the matching runtime alias because Swift's #filePath literal
# does not honor -file-prefix-map.
FILE_PATH_ROOT=/private/tmp/cmux-test-source

# The ghostty pin the checkout builds against (its gitlink, so no submodule
# checkout is needed). Xcode keeps its processed copy of the prebuilt
# GhosttyKit.xcframework in DerivedData, so a seed or kept build from another
# pin compiles against that pin's headers: after #19443's bump every main pull
# request that adopted an older nightly seed failed with "cannot find
# ghostty_surface_set_link_filter". Read before `canonical-*` enters the
# canonical root, which holds no checkout at fingerprint time.
GHOSTTY_PIN="$(git rev-parse HEAD:ghostty 2>/dev/null || echo none)"

fingerprint() {
  local derived_data="$1"
  # Canonical only when both paths are fixed: the source at the canonical
  # checkout and the derived data directly beneath the canonical root. Its
  # basename still separates purposes, since two purposes are two paths and
  # their entries cannot hit each other.
  if [ "$PWD" = "$CANONICAL_BUILD_ROOT/src" ] \
    && [ "${derived_data%/*}" = "$CANONICAL_BUILD_ROOT" ] \
    && [ "${derived_data##*/}" != "" ]; then
    {
      echo "canonical-v2"
      xcodebuild -version
      printf 'derived-data=%s\n' "${derived_data##*/}"
      printf 'file-system=%s\n' "$XCBUILD_FILE_SYSTEM_MODE"
      printf 'ghostty=%s\n' "$GHOSTTY_PIN"
      # The default root adds nothing, so every existing seed and cache key
      # stays the same. Another root (an owned Mac's second compile slot)
      # compiles different absolute paths into every entry, so it gets keys
      # of its own and never adopts a seed or cache made at the default.
      if [ "$CANONICAL_BUILD_ROOT" != /private/tmp/cmux-ci ]; then
        printf 'root=%s\n' "$CANONICAL_BUILD_ROOT"
      fi
    } | shasum -a 256 | cut -c1-32
    return
  fi
  {
    xcodebuild -version
    printf 'workspace=%s\n' "$PWD"
    printf 'derived-data=%s\n' "$derived_data"
    printf 'file-system=%s\n' "$XCBUILD_FILE_SYSTEM_MODE"
    printf 'ghostty=%s\n' "$GHOSTTY_PIN"
  } | shasum -a 256 | cut -c1-32
}

# The resolve and every build run xcodebuild through
# `swiftpm-manifest-cache.sh run`, with FileSystemMode as the one extra
# variable, so all of them share one environment. SwiftPM keys each evaluated
# Package.swift on that whole environment: the first scheme build then reuses
# the manifests the resolve (or the restored seed cache) evaluated instead of
# evaluating all 91 again, which took 18 to 44 s per admission.
#
# `build` disables package resolution, so a resolve that reports success
# without the Sparkle and Sentry binary artifacts would fail it. A restored
# source-packages cache can do that, and a failed resolve can leave a partial
# clone behind, so every retry starts from an empty package directory.
#
# CMUX_CI_SWIFTPM_CACHE_EXACT_HIT=true says the caller restored the exact
# `spm-` key for this Package.resolved. That cache was saved after a resolve of
# the same pins, so its repositories already hold every pinned revision; try
# once without fetching each package remote. Pins are exact revisions, so
# skipping the fetch cannot change what is checked out. If it fails for any
# reason, fall through to the normal resolve of the same cache.
#
# An owned Mac hands the resolve the packages its last job resolved
# (owned_build_state.py), which is no `spm-` hit at all, so every owned
# admission fetched all 11 package remotes: 10 to 55 s of the resolve,
# depending on GitHub (hq#661). A successful resolve therefore stamps the
# packages with the Package.resolved (and cache layout) it resolved. When the
# stamp matches this checkout, the packages are exactly what an exact `spm-`
# hit holds and take the same offline resolve and fallback.
RESOLVED_STAMP=.cmux-resolved-sha256

resolved_stamp() {
  local resolved=cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
  [ -f "$resolved" ] || return 0
  cat "$resolved" "$SCRIPT_DIR/swiftpm-cache-layout" | shasum -a 256 | cut -d' ' -f1
}

resolve() {
  local derived_data="$1" source_packages="$2" attempt stamp offline=""
  stamp="$(resolved_stamp)"
  if [ "${CMUX_CI_SWIFTPM_CACHE_EXACT_HIT:-}" = true ]; then
    offline=1
  elif [ -n "$stamp" ] && [ "$(cat "$source_packages/$RESOLVED_STAMP" 2>/dev/null)" = "$stamp" ]; then
    echo "Kept Swift packages were resolved from this Package.resolved; resolving without package updates"
    offline=1
  fi
  # Stamped again only by a resolve that succeeds below.
  rm -f "$source_packages/$RESOLVED_STAMP"
  if [ -n "$offline" ]; then
    mkdir -p "$source_packages" "$derived_data"
    if FileSystemMode="$XCBUILD_FILE_SYSTEM_MODE" "$SCRIPT_DIR/swiftpm-manifest-cache.sh" run \
      xcodebuild -project cmux.xcodeproj -scheme cmux-unit -configuration Debug \
      -derivedDataPath "$derived_data" \
      -clonedSourcePackagesDirPath "$source_packages" \
      -packageCachePath "$source_packages/.package-cache" \
      -skipPackageUpdates \
      -resolvePackageDependencies \
      && [ -d "$source_packages/artifacts/sparkle/Sparkle/Sparkle.xcframework" ] \
      && [ -d "$source_packages/artifacts/sentry-cocoa/Sentry/Sentry.xcframework" ]; then
      [ -z "$stamp" ] || printf '%s\n' "$stamp" > "$source_packages/$RESOLVED_STAMP"
      return 0
    fi
    echo "Offline resolve of the restored or kept packages failed; resolving normally" >&2
  fi
  for attempt in 1 2 3; do
    mkdir -p "$source_packages" "$derived_data"
    if FileSystemMode="$XCBUILD_FILE_SYSTEM_MODE" "$SCRIPT_DIR/swiftpm-manifest-cache.sh" run \
      xcodebuild -project cmux.xcodeproj -scheme cmux-unit -configuration Debug \
      -derivedDataPath "$derived_data" \
      -clonedSourcePackagesDirPath "$source_packages" \
      -packageCachePath "$source_packages/.package-cache" \
      -resolvePackageDependencies; then
      if [ -d "$source_packages/artifacts/sparkle/Sparkle/Sparkle.xcframework" ] \
        && [ -d "$source_packages/artifacts/sentry-cocoa/Sentry/Sentry.xcframework" ]; then
        [ -z "$stamp" ] || printf '%s\n' "$stamp" > "$source_packages/$RESOLVED_STAMP"
        return 0
      fi
      echo "Resolve succeeded but binary artifacts are missing" >&2
    fi
    # Preserve resolver evidence for transient WarpBuild failures. Diagnostics
    # are advisory and never replace the bounded retry below.
    "$SCRIPT_DIR/capture-network-diagnostics.sh" || true
    [ "$attempt" -lt 3 ] || break
    echo "Package resolution failed on attempt $attempt; clearing packages and retrying" >&2
    rm -rf "$source_packages"
  done
  echo "Failed to resolve Swift packages after 3 attempts" >&2
  return 1
}

# True when the selected Xcode (DEVELOPER_DIR, else xcode-select) is older than
# <major>.<minor>. An unreadable version counts as not older.
xcode_older_than() {
  local want_major="$1" want_minor="$2" version major minor
  version="$(xcodebuild -version 2>/dev/null | sed -n 's/^Xcode \([0-9][0-9.]*\).*/\1/p' | head -n 1)"
  major="${version%%.*}"
  minor="${version#"$major"}"
  minor="${minor#.}"
  minor="${minor%%.*}"
  case "$major" in ''|*[!0-9]*) return 1 ;; esac
  case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
  [ "$major" -lt "$want_major" ] || { [ "$major" -eq "$want_major" ] && [ "$minor" -lt "$want_minor" ]; }
}

build() {
  local derived_data="$1" source_packages="$2" cas_path="$3" log="${4:-/dev/null}"
  local -a module_cache_setting=()
  mkdir -p "$cas_path" "$derived_data"
  if [ -n "${CMUX_CI_MODULE_CACHE_PATH:-}" ]; then
    mkdir -p "$CMUX_CI_MODULE_CACHE_PATH"
    module_cache_setting=("CLANG_MODULE_CACHE_PATH=$CMUX_CI_MODULE_CACHE_PATH")
  fi

  # The scheme list and the product identity come from one place, so a build
  # cannot quietly cover fewer schemes than its key claims. $CMUX_PRODUCT_PROFILE
  # selects it; see PRODUCT_PROFILES in product_input_identity.py, which also
  # documents the ordering.
  local -a schemes=()
  read -r -a schemes <<<"$(python3 "$SCRIPT_DIR/product_input_identity.py" schemes)"
  [ "${#schemes[@]}" -gt 0 ] || { echo "empty product profile scheme list" >&2; exit 1; }
  # cmuxTests builds without the compilation cache. Under the cache its driver
  # regenerates cmuxTests-*-ChainedBridgingHeader.h (the app's bridging header,
  # reached through @testable import) on every build, and that newer header
  # invalidates all ~1,100 inputs: a one-test-file edit recompiled every file
  # (1,355 CPU s). Without the cache the driver's incremental build works: the
  # same edit compiled one task and cmuxTests took 31 s instead of 139 s
  # (#14249, run 36081880621, 12vcpu). Command-line settings are evaluated per
  # target, so every other target keeps the cache and its arguments.
  #
  # cmuxTests also emits no Swift module. Nothing imports cmuxTests.swiftmodule,
  # but its separate emit-module job type-checks every declaration in ~1,000
  # files and expands every @Test macro: 26 s of a 31 s one-test-file rebuild,
  # serial. Xcode's integrated driver always emits the module separately; the
  # standalone driver with -no-emit-module-separately emits none. The project
  # sets an empty SWIFT_OBJC_INTERFACE_HEADER_NAME for cmuxTests in every
  # build, because the generated header was the one output that needed the
  # module job and nothing includes it. The same edit took cmuxTests 4.1 s and a
  # full cmuxTests rebuild 105 s instead of 137 s, with the same 11,758
  # enumerated tests (#14352, run 36089490735, 12vcpu).
  # shellcheck disable=SC2016 # Xcode expands $(TARGET_NAME), not the shell
  local -a cache_setting=(
    'COMPILATION_CACHE_ENABLE_CACHING=$(CMUX_CI_COMPILATION_CACHE_$(TARGET_NAME):default=YES)'
    CMUX_CI_COMPILATION_CACHE_cmuxTests=NO
    # Keep cache keys stable when a PR runner's checkout and DerivedData live
    # under a different absolute root than the fleet CAS writer.
    SWIFT_ENABLE_PREFIX_MAPPING=YES
    CLANG_ENABLE_PREFIX_MAPPING=YES
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
    CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
    # Cached Swift jobs compile one file each. Xcode 27.2's build service
    # aborts (bad_optional_access in FileSpecificDiagnosticConsumer) when it
    # replays the diagnostics of a cached batch job that mixes a generated
    # source with files that warn under project prefix mapping, so every
    # cache hit on such a batch fails the build. Per-file jobs replay cleanly
    # and give each file its own key on every host. Targets without the cache
    # keep batch mode. The fleet writer's fill sets the same macros.
    'SWIFT_ENABLE_BATCH_MODE=$(CMUX_CI_SWIFT_BATCH_WHEN_CACHE_$(COMPILATION_CACHE_ENABLE_CACHING))'
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES
    # Xcode 26.6 emits one bounded remark per cache query. The build metrics
    # receipt turns those remarks into cacheable-task and hit counters.
    COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES
    'SWIFT_USE_INTEGRATED_DRIVER=$(CMUX_CI_INTEGRATED_DRIVER_$(TARGET_NAME):default=YES)'
    CMUX_CI_INTEGRATED_DRIVER_cmuxTests=NO
    'OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -file-prefix-map -Xfrontend '"$CANONICAL_BUILD_ROOT=$FILE_PATH_ROOT"' -Xfrontend -debug-prefix-map -Xfrontend '"$CANONICAL_BUILD_ROOT=$FILE_PATH_ROOT"' $(CMUX_CI_SWIFT_FLAGS_$(TARGET_NAME))'
    CMUX_CI_SWIFT_FLAGS_cmuxTests=-no-emit-module-separately
    # A clean build has no module for Xcode's Copy tasks to install (#14371).
    'SWIFT_INSTALL_MODULE=$(CMUX_CI_INSTALL_MODULE_$(TARGET_NAME):default=YES)'
    CMUX_CI_INSTALL_MODULE_cmuxTests=NO
  )
  # Xcode's explicit-module dependency graph can survive a clean DerivedData
  # rebuild when a reused CAS entry is incomplete. Admission recovery sets
  # this only after seeing that diagnostic, so normal builds keep the faster
  # explicit-module path while the recovery build avoids the broken graph.
  if [ "${CMUX_CI_DISABLE_EXPLICIT_MODULES:-}" = 1 ]; then
    cache_setting+=(SWIFT_ENABLE_EXPLICIT_MODULES=NO)
  fi
  # The app target has the same defect: under the cache the driver rewrites
  # cmux_DEV-*-ChainedBridgingHeader.h and the bridging PCH (identical bytes,
  # newer mtime) on every build, so a body-only edit to one file recompiled
  # all ~5,200 files, 448-495 s on the macOS 15 pool (Xcode 26.3). With the
  # cache off for `cmux` the same edit compiled 2 tasks in 41 s (#14351, run
  # 36086596738). Xcode 26.6 kept the cache for the app after one incremental
  # run (36081880621), but admission on 26.6 recompiles every app file from a
  # restored DerivedData whatever the distance to the seed: 1 hit of 2,735
  # cacheable tasks with 56 changed inputs (run 38232844046), 1 of 2,713 (run
  # 38318336606) and 76 of 2,856 (run 38201033789), 2,711-2,844 SwiftCompile
  # tasks each. So the app builds without the cache on every Xcode.
  # Keep the historical safe default off until a production canary measures
  # the current toolchain and restored seed. The repository variable is opt-in
  # so the canary can collect real hit, miss and wall-time receipts.
  if [ "${CMUX_CI_ENABLE_APP_COMPILATION_CACHE:-0}" != 1 ]; then
    cache_setting+=(CMUX_CI_COMPILATION_CACHE_cmux=NO)
  else
    echo "app compilation cache canary enabled" >&2
  fi
  if [ "${CMUX_CI_DISABLE_COMPILATION_CACHE:-}" = 1 ]; then
    cache_setting+=(COMPILATION_CACHE_ENABLE_CACHING=NO)
  fi
  # Owned minis carry the fleet-cas node installed by glaeda. Its settings
  # select the node's fixed CAS and Unix socket; Blacksmith and unprovisioned
  # runners simply keep the local CAS path above. The helper is probed once
  # per build and is advisory, so a down node never refuses a CI job.
  local -a fleet_cache_setting=()
  local fleet_cas_root="${CMUX_FLEET_CAS_ROOT:-/Users/Shared/cmux-build-fleet/xcode}"
  local fleet_cas_settings="${CMUX_FLEET_CAS_SETTINGS:-$fleet_cas_root/bin/fleet-cas-settings.sh}"
  local fleet_cas_socket="${CMUX_FLEET_CAS_SOCKET:-$fleet_cas_root/fleet-cas.sock}"
  if [ -x "$fleet_cas_settings" ] && [ -S "$fleet_cas_socket" ]; then
    local fleet_settings=''
    fleet_settings="$("$fleet_cas_settings" "$fleet_cas_socket" 2>/dev/null | head -n 8)" || fleet_settings=''
    local fleet_plugin_ok=0
    local fleet_remote_ok=0
    while IFS= read -r setting; do
      case "$setting" in
        COMPILATION_CACHE_ENABLE_PLUGIN=YES) fleet_plugin_ok=1 ;;
        COMPILATION_CACHE_REMOTE_SERVICE_PATH=/*) fleet_remote_ok=1 ;;
        COMPILATION_CACHE_CAS_PATH=/*) ;;
      esac
    done <<< "$fleet_settings"
    if [ "$fleet_plugin_ok" -eq 1 ] && [ "$fleet_remote_ok" -eq 1 ]; then
      fleet_cache_setting+=("COMPILATION_CACHE_CAS_PATH=$fleet_cas_root/cas")
      while IFS= read -r setting; do
        case "$setting" in
          COMPILATION_CACHE_ENABLE_PLUGIN=YES|COMPILATION_CACHE_REMOTE_SERVICE_PATH=/*)
            fleet_cache_setting+=("$setting")
            ;;
        esac
      done <<< "$fleet_settings"
    fi
  fi
  if [ "${CMUX_CI_DISABLE_COMPILATION_CACHE:-}" = 1 ]; then
    fleet_cache_setting=()
  fi
  # xcodebuild runs under the resolve's fixed environment (see resolve()), but
  # the app's script phases still need the caller's: PATH for cargo, rustup,
  # go and zig (Nucleo FFI, the diff sidecar, wireguard-go, bundled
  # resources), HOME for ~/.cargo, CI and CMUX_SKIP_ZIG_BUILD for what they
  # build. Command-line build settings reach every script phase's environment
  # without entering SwiftPM's key. Swift Build builds a script's PATH from its
  # own process PATH and ignores a PATH build setting, so PATH travels as
  # CMUX_CALLER_PATH and scripts/build-phase-caller-path.sh puts it back.
  local -a caller_settings=("CMUX_CALLER_PATH=$PATH")
  local name
  while IFS= read -r name; do
    # xcodebuild prints command-line settings, and they land in the build log
    # a DerivedData seed carries, so nothing that looks like a secret goes.
    case "$name" in
      CMUX_CALLER_PATH|*TOKEN*|*SECRET*|*PASSWORD*|*_KEY) ;;
      CI|HOME|TMPDIR|ZIG_REQUIRED|RUSTC|RUSTC_WRAPPER|RUSTFLAGS|CMUX_*|CARGO_*|RUSTUP_*|GO[A-Z]*|CGO_*)
        caller_settings+=("$name=${!name}")
        ;;
    esac
  done < <(compgen -e)
  # shellcheck disable=SC2016 # Xcode expands $(inherited), not the shell
  for scheme in "${schemes[@]}"; do
    FileSystemMode="$XCBUILD_FILE_SYSTEM_MODE" "$SCRIPT_DIR/swiftpm-manifest-cache.sh" run \
      xcodebuild -project cmux.xcodeproj -scheme "$scheme" -configuration Debug \
      -derivedDataPath "$derived_data" \
      -clonedSourcePackagesDirPath "$source_packages" \
      -disableAutomaticPackageResolution \
      -destination "platform=macOS" \
      "${caller_settings[@]}" \
      'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) CMUX_CI_APP_HOST_ISOLATION_REQUIRED' \
      'LD_RUNPATH_SEARCH_PATHS=$(inherited) @executable_path/../Frameworks /private/tmp/cmux-app-host-package-frameworks' \
      "${cache_setting[@]}" \
      "COMPILATION_CACHE_CAS_PATH=$cas_path" \
      "COMPILATION_CACHE_LIMIT_SIZE=$cache_limit_bytes" \
      ${fleet_cache_setting[@]+"${fleet_cache_setting[@]}"} \
      ${module_cache_setting[@]+"${module_cache_setting[@]}"} \
      -showBuildTimingSummary \
      build-for-testing 2>&1 | tee "$derived_data/$scheme-build.log" | tee -a "$log"
  done
}

# The workflow opts both cache writer and reader into this contract together.
# Resolve refreshes the real source tree after dependency downloads. Fingerprint
# needs only the stable cwd; never recopy after resolve, which would erase SPM.
case "${1:-}" in
  canonical-fingerprint|canonical-resolve|canonical-build)
    operation="${1#canonical-}"
    shift
    case "$operation:$#" in
      fingerprint:1|resolve:2|build:3|build:4) ;;
      *) usage ;;
    esac
    [ "${1%/*}" = "$CANONICAL_BUILD_ROOT" ] || { echo "noncanonical DerivedData" >&2; exit 1; }
    if [ "$operation" = resolve ]; then
      "$SCRIPT_DIR/canonical-build-root.sh" "$PWD"
    fi
    # A previous test-only consumer may have left a runtime source alias.
    # Never key, resolve, or compile through its pool-specific realpath: the
    # compiler records the path it opens, so a build behind the alias writes
    # pool-specific cache entries under the pool-independent canonical key.
    # `resolve` re-copies the tree through canonical-build-root.sh above, which
    # strips the alias itself; `fingerprint` and `build` have only this.
    if [ -L "$CANONICAL_BUILD_ROOT/src" ]; then
      rm "$CANONICAL_BUILD_ROOT/src"
    fi
    mkdir -p "$CANONICAL_BUILD_ROOT/src"
    cd "$CANONICAL_BUILD_ROOT/src"
    case "$operation" in
      fingerprint) fingerprint "$1" ;;
      resolve) resolve "$1" "$PWD/.ci-source-packages" ;;
      build) build "$1" "$PWD/.ci-source-packages" "$3" "${4:-/dev/null}" ;;
    esac
    exit
    ;;
esac

case "${1:-}" in
  fingerprint)
    [ "$#" -eq 2 ] || usage
    fingerprint "$2"
    ;;
  resolve)
    [ "$#" -eq 3 ] || usage
    resolve "$2" "$3"
    ;;
  build)
    [ "$#" -ge 4 ] && [ "$#" -le 5 ] || usage
    shift
    build "$@"
    ;;
  *)
    usage
    ;;
esac
