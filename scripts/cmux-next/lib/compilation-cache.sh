# shellcheck shell=bash
# Sourced by check-cmux-scheme-compile.sh. The DEV Release compile's warm
# state is Xcode's content-addressed compilation cache, never kept build
# products.
#
# A kept DerivedData builds incrementally from objects an earlier build left,
# and an incremental Xcode build can keep stale autolink and force-load data
# in objects it did not recompile after an import set changed; nightly
# stopped shipping from one for that reason (manaflow-ai/cmux#21761). With
# CMUX_NEXT_COMPILATION_CACHE=1 and a kept DerivedData path, each build starts
# from an empty tree that keeps only:
#   CompilationCache.noindex  Xcode's CAS. A compile job is replayed only when
#                             its key (the job's full inputs, the toolchain
#                             and its explicit module dependencies) matches,
#                             so nothing stale can come back.
#   SourcePackages            SwiftPM checkouts pinned by Package.resolved.
# The CAS lives on the runner that wrote it (no remote store, no other
# writer), at the same real path every build, since the path is part of the
# keys.
#
# Self-healing: a CAS that will not open or reads corrupt is removed and the
# build runs once more without it; a CAS over the bound is pruned, then
# dropped. Neither fails the build by itself.

# The compilation cache's own limit and the size past which the directory is
# dropped after pruning. A single Release build writes ~3.3 GB to the CAS, and
# Xcode starts a new primary generation past half the limit (1.5 GiB under
# 3 GiB), rotating every build. 10 GiB keeps ~3 builds when the CAS volume has
# >= 60 GiB free (matching scripts/ci/nightly-steps/app-build-release.sh).
CMUX_NEXT_CAS_LIMIT_DEFAULT_BYTES=3221225472
CMUX_NEXT_CAS_LIMIT_LARGE_BYTES=10737418240
CMUX_NEXT_CAS_LARGE_MIN_FREE_KIB=$((60 * 1024 * 1024))
CMUX_NEXT_CAS_LIMIT_BYTES="${CMUX_NEXT_CAS_LIMIT_BYTES:-}"
CMUX_NEXT_CAS_MAX_KIB="${CMUX_NEXT_CAS_MAX_KIB:-}"

# Disk-aware CAS limit bytes for the volume holding PATH (default /Users/Shared).
# Honors an explicit numeric CMUX_NEXT_CAS_LIMIT_BYTES override.
cmux_next_cas_limit_bytes() {
  if [[ "${CMUX_NEXT_CAS_LIMIT_BYTES:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$CMUX_NEXT_CAS_LIMIT_BYTES"
    return 0
  fi
  local dir="${1:-/Users/Shared}" free_kib=""
  while [[ ! -d "$dir" && "$dir" == /?* ]]; do dir="${dir%/*}"; done
  free_kib="$(df -Pk "${dir:-/}" 2>/dev/null | awk 'NR==2 {print $4}')" || free_kib=""
  if [[ "$free_kib" =~ ^[0-9]+$ ]] && (( free_kib >= CMUX_NEXT_CAS_LARGE_MIN_FREE_KIB )); then
    printf '%s\n' "$CMUX_NEXT_CAS_LIMIT_LARGE_BYTES"
  else
    printf '%s\n' "$CMUX_NEXT_CAS_LIMIT_DEFAULT_BYTES"
  fi
}

# Matching drop-after-prune ceiling in KiB (20 GiB for the 10 GiB limit, 6 GiB
# for the 3 GiB limit). Honors an explicit numeric CMUX_NEXT_CAS_MAX_KIB override.
cmux_next_cas_max_kib() {
  if [[ "${CMUX_NEXT_CAS_MAX_KIB:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$CMUX_NEXT_CAS_MAX_KIB"
    return 0
  fi
  local limit
  limit="$(cmux_next_cas_limit_bytes "${1:-}")"
  if (( limit >= CMUX_NEXT_CAS_LIMIT_LARGE_BYTES )); then
    printf '%s\n' $((20 * 1024 * 1024))
  else
    printf '%s\n' $((6 * 1024 * 1024))
  fi
}

# Empty a kept DerivedData except the CAS and the package checkouts. Fails
# closed: returns 1 when anything else is still there afterwards (the caller
# must not build on it).
# Usage: cmux_next_cas_fresh_tree <derived data>
cmux_next_cas_fresh_tree() {
  local dd=$1 entry name left=0
  [[ -d "$dd" ]] || return 0
  for entry in "$dd"/* "$dd"/.[!.]*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    name=${entry##*/}
    case "$name" in
      CompilationCache.noindex|SourcePackages) ;;
      *) rm -rf -- "$entry" 2>/dev/null || true ;;
    esac
  done
  for entry in "$dd"/* "$dd"/.[!.]*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    case "${entry##*/}" in
      CompilationCache.noindex|SourcePackages) ;;
      *) echo "error: could not remove $entry before the build" >&2; left=1 ;;
    esac
  done
  return "$left"
}

# The xcodebuild settings that turn the cache on, unified with
# scripts/ci/fleet-compilation-cache.sh (prefix mapping, diagnostic remarks,
# and Xcode 27.2 batch-mode crash guard).
# Usage: cmux_next_cas_settings [derived-data] [repo-root]
cmux_next_cas_settings() {
  local dd="${1:-}" repo="${2:-}" limit
  limit="$(cmux_next_cas_limit_bytes "$dd")"
  printf '%s\n' \
    COMPILATION_CACHE_ENABLE_CACHING=YES \
    "COMPILATION_CACHE_LIMIT_SIZE=$limit" \
    SWIFT_ENABLE_PREFIX_MAPPING=YES \
    CLANG_ENABLE_PREFIX_MAPPING=YES \
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES \
    CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
    COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES \
    'SWIFT_ENABLE_BATCH_MODE=$(CMUX_CI_SWIFT_BATCH_WHEN_CACHE_$(COMPILATION_CACHE_ENABLE_CACHING))' \
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO \
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES
  # Match scripts/ci/fleet-compilation-cache.sh: emit *_OTHER_PREFIX_MAPPINGS
  # only on Xcode >= 27 (or when version.plist cannot be read), since Xcode 26.6
  # fails appintentsmetadataprocessor when source roots are remapped.
  local xcode_major="" dev_dir="${DEVELOPER_DIR:-}"
  [[ -n "$dev_dir" ]] || dev_dir="$(xcode-select -p 2>/dev/null || true)"
  if [[ -n "$dev_dir" && -f "$dev_dir/../version.plist" ]]; then
    xcode_major="$(sed -n '/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\([0-9][0-9]*\).*/\1/p;}' "$dev_dir/../version.plist" | head -n 1)"
  fi
  local maps=() p
  if [[ -z "$xcode_major" ]] || (( xcode_major >= 27 )); then
    if [[ -n "$repo" ]]; then
      p="${repo%/}"
      case "$p" in *[[:space:]]*) ;; /?*) maps+=("$p=/^repo") ;; esac
    fi
    if [[ -n "$dd" ]]; then
      p="${dd%/}"
      case "$p" in *[[:space:]]*) ;; /?*) maps+=("$p=/^dd") ;; esac
    fi
  fi
  if (( ${#maps[@]} > 0 )); then
    printf '%s\n' \
      "SWIFT_OTHER_PREFIX_MAPPINGS=${maps[*]}" \
      "CLANG_OTHER_PREFIX_MAPPINGS=${maps[*]}"
  fi
}

# Probe the host's managed fleet-cas daemon and print its plugin settings
# (COMPILATION_CACHE_CAS_PATH, COMPILATION_CACHE_ENABLE_PLUGIN,
# COMPILATION_CACHE_REMOTE_SERVICE_PATH) when live and not opted out.
# Prints nothing when unavailable or disabled so callers keep local CAS.
cmux_next_fleet_cas_plugin_settings() {
  [[ "${CMUX_CI_DISABLE_COMPILATION_CACHE:-}" != 1 && "${CMUX_CI_FLEET_CACHE_OFF:-}" != 1 ]] || return 0
  local fleet_root="${FLEET_CAS_ROOT:-${CMUX_FLEET_CAS_ROOT:-/Users/Shared/cmux-build-fleet/xcode}}"
  local settings_helper="${CMUX_FLEET_CAS_SETTINGS:-$fleet_root/bin/fleet-cas-settings.sh}"
  local socket="${CMUX_FLEET_CAS_SOCKET:-$fleet_root/fleet-cas.sock}"
  [[ -x "$settings_helper" && -S "$socket" ]] || return 0
  local helper_output="" setting plugin_ok=0 remote_ok=0
  local plugin_lines=()
  helper_output="$("$settings_helper" "$socket" 2>/dev/null | head -n 8)" || helper_output=""
  while IFS= read -r setting; do
    case "$setting" in
      COMPILATION_CACHE_ENABLE_PLUGIN=YES) plugin_ok=1; plugin_lines+=("$setting") ;;
      COMPILATION_CACHE_REMOTE_SERVICE_PATH=/*) remote_ok=1; plugin_lines+=("$setting") ;;
    esac
  done < <(printf '%s\n' "$helper_output")
  if (( plugin_ok && remote_ok )); then
    printf '%s\n' "COMPILATION_CACHE_CAS_PATH=$fleet_root/cas" "${plugin_lines[@]}"
  fi
}

# Whether a failed build's log shows the cache itself failing (not the code).
# Usage: cmux_next_cas_failed <log>
cmux_next_cas_failed() {
  [[ -f "$1" ]] || return 1
  # Swift's and clang's caching diagnostics name the CAS ("CAS error
  # encountered during", "cannot create CAS filesystem", "failed to load
  # input ... from CAS") or the cache ("failed to replay cached diagnostics",
  # "cannot create cache key for compilation"). Any compiler error that says
  # either counts: a code error that happens to say "cache" costs one more
  # build without the cache, never a wrong verdict. Only compiler diagnostic
  # lines ("error: ..." or "<file>:<l>:<c>: error: ..."), never the
  # diagnostic wrapper's process and host dumps.
  # run-xcodebuild-with-diagnostics.sh ends xcodebuild's own output with
  # "xcodebuild exit status:"; what follows (host, process and argv dumps) is
  # never read.
  local diag='^([^[:space:]]+: )?(fatal )?error: ' errors
  errors="$(awk '/^xcodebuild exit status:/ { exit } { print }' "$1" | grep -E "$diag" || true)"
  grep -Eq '\bCAS\b' < <(printf '%s\n' "$errors") && return 0
  grep -Eqi 'cach(e|ed|ing)|OnDiskCAS' < <(printf '%s\n' "$errors")
}

# Whether a failed build contains one of the compiler's runtime CAS failure
# diagnostics. This deliberately excludes arbitrary source errors that happen
# to mention "CAS" or "cache" (for example, an unresolved identifier); callers
# that retry with a different cache backend must use this stricter predicate.
# Usage: cmux_next_runtime_cas_failed <log>
cmux_next_runtime_cas_failed() {
  [[ -f "$1" ]] || return 1
  # An explicit module precompile reports its CAS failure on its own line after the error
  # ("error: There was an error precompiling module ..." then "CAS operation failed: corrupt object '<hash>'";
  # run 42527779911), so that line counts as a diagnostic too.
  # A compiler that crashes reading the CAS ("error: fatal error encountered during compilation", then a stack
  # through llvm::cas::CASBackedFileSystem::openFileForRead; run 42535989825) names the cache only in its stack
  # frames, so a frame inside llvm::cas counts as a diagnostic too. A crash elsewhere has no such frame.
  local diag='^(([^[:space:]]+: )?(fatal )?error: |CAS operation failed: |[0-9]+ +swift-frontend +0x[0-9a-f]+ llvm::cas::)' errors
  errors="$(awk '/^xcodebuild exit status:/ { exit } { print }' "$1" | grep -E "$diag" || true)"
  # A cached module whose CAS object reads back corrupt ("module file X.pcm not found: unloadable casid ...:
  # corrupt object '<hash>'", then "clang importer creation failed"; run 42100189059) is the cache failing too,
  # as is one whose object the CAS no longer holds ("module file X.pcm not found: missing module cache key ...:
  # module file is not available in the CAS"; run 42524304475).
  grep -Eqi "CAS error(:| encountered during)|cannot (create|open) (the )?CAS|failed to (load .* from CAS|open .*CAS|replay cached diagnostics)|cannot create cache key for compilation|((compilation|remote) cache).*(error|failed|unavailable)|((remote service|cache plugin).*(error|failed|unavailable))|unloadable casid|corrupt object '[0-9a-f]+'|missing module cache key|not available in the CAS|^CAS operation failed: |swift-frontend +0x[0-9a-f]+ llvm::cas::" < <(printf '%s\n' "$errors")
}

# Drop the CAS (after a cache failure, or when it is over the bound). A CAS
# that will not go away is never read again in this run: the retry builds
# with the cache off, and the next run's cache failure drops it again.
# Usage: cmux_next_cas_drop <derived data>
cmux_next_cas_drop() {
  rm -rf -- "$1/CompilationCache.noindex" || echo "warning: could not remove $1/CompilationCache.noindex" >&2
  return 0
}

# Prune dead CAS generations and drop the CAS past the bound. Advisory.
# Usage: cmux_next_cas_bound <repo root> <derived data>
cmux_next_cas_bound() {
  local root=$1 cas="$2/CompilationCache.noindex" kib max_kib
  [[ -d "$cas" ]] || return 0
  max_kib="$(cmux_next_cas_max_kib "$2")"
  python3 "$root/scripts/ci/prune-xcode-compilation-cache.py" "$cas" \
    || echo "warning: pruning the compilation cache failed; measuring it unpruned" >&2
  kib="$(du -sk "$cas" 2>/dev/null | cut -f1 || true)"
  echo "check-cmux-scheme-compile: compilation cache ${kib:-?} KiB (bound $max_kib KiB): $cas"
  if [[ "$kib" =~ ^[0-9]+$ ]] && (( kib > max_kib )); then
    echo "::warning::compilation cache over its bound; dropped (the next build fills it again)"
    cmux_next_cas_drop "$2"
  fi
  return 0
}

# Whether xcodebuild's build service (SWBBuildService) crashed in the middle of the
# build. Xcode prints "error: unexpected service error: The Xcode build system has
# crashed. Build again to continue." and ends with status 65, the same status as a
# compile error, even though no source file failed. nightly-next run 46020152626
# (8b6d15df0, ultra1, 2026-11-27) died this way with no compile error in the tree.
# The next build gets a new build service, so a caller that already allows one
# retry should spend it here too.
# One awk, no pipe: the callers run under pipefail, and `awk | grep -q` stopped at
# grep's first match, so awk died writing the rest of a 100k-line log ("awk: write
# error on /dev/stdout") and the pipeline read as no crash. nightly-next runs
# 46051203184 and 46060011808 crashed this way and never retried.
# Usage: cmux_next_build_service_crashed <log>
cmux_next_build_service_crashed() {
  [[ -f "$1" ]] || return 1
  awk '/^xcodebuild exit status:/ { exit }
       /The Xcode build system has crashed|unexpected service error: .*(crashed|Build again)/ { found = 1; exit }
       END { exit !found }' "$1"
}
