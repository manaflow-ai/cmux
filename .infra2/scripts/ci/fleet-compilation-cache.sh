#!/usr/bin/env bash
# Print one allowlisted Xcode setting per line. Shared by app-host admission
# and nightly Release builds; an absent or unhealthy managed CAS stays local.
set -euo pipefail

fleet_cache_setting=(
    # Keep cache keys stable when a PR runner's checkout and DerivedData live
    # under a different absolute root than the fleet CAS writer.
    SWIFT_ENABLE_PREFIX_MAPPING=YES
    CLANG_ENABLE_PREFIX_MAPPING=YES
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
    CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
    # Xcode 26.6 emits one bounded remark per cache query. The build metrics
    # receipt turns those remarks into cacheable-task and hit counters.
    COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES
    # Cached Swift jobs compile one file each. Xcode 27.2's build service
    # aborts (SIGABRT, bad_optional_access in
    # swift::FileSpecificDiagnosticConsumer::subconsumerForLocation under
    # replayCachedDiagnostics) when it replays the diagnostics of a cached
    # batch job, and the build fails with "The Xcode build system has
    # crashed": 13 crash reports on one fleet Mac from 2026-11-30 to 2026-12-08,
    # from CI jobs and the fleet writer's fill. Reproduced on that Mac: a
    # 60-file package with project prefix mapping and a generated source
    # batched with files that warn crashed on its second build every time;
    # with batch mode off it hit 62 of 62 jobs and did not crash. Per file,
    # an edited file also misses alone instead of with its whole batch.
    # Targets with the cache off keep batch mode. The writer's admission
    # fill (cmuxterm-hq build-fleet/catch-up/fill-admission.sh) sets the
    # same macros, so its keys match the readers'.
    'SWIFT_ENABLE_BATCH_MODE=$(CMUX_CI_SWIFT_BATCH_WHEN_CACHE_$(COMPILATION_CACHE_ENABLE_CACHING))'
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES
)
# The project mapping above covers each package's own directory, its
# intermediates and the products, nothing else. Everything else a compile job
# reads keeps its absolute path in the cache key, so a build at another
# checkout or DerivedData path (another runner slot, a moved worker) missed:
# - The checkout root: a package built as a dependency reads the checkout
#   outside its own directory (the root package's .swiftpm/xcode working
#   directory, sibling path packages, package checkouts under the repo). With
#   Xcode 27.2, CmuxHomeCore from a moved checkout replayed 158 jobs and
#   recompiled 27; with the root mapped it replayed 88 of 88 (6.7 s against a
#   32.0 s fill).
# - The DerivedData root: the explicit module builds and the module cache live
#   in it outside any project's intermediates. With only the checkout mapped, a
#   moved CmuxNextFavicons build (about 600 compile jobs) still recompiled 99
#   jobs and took 255 s against a 176 s fill; with the DerivedData root mapped
#   too it replayed 573 of 573 in 54 s. A caller whose DerivedData is outside
#   the checkout passes it as CMUX_FLEET_CAS_DERIVED_DATA; an in-checkout one is
#   covered by the root.
# Mapped through the supported *_OTHER_PREFIX_MAPPINGS settings; the more
# specific maps (/^src, /^derived, /^built) still win inside these roots. A
# path with whitespace is skipped: Xcode splits these list settings on spaces.
fleet_cache_repo_root="${CMUX_FLEET_CAS_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
fleet_cache_prefix_maps=()
fleet_cache_map_root() { # PATH TARGET: map PATH (absolute, no whitespace, no trailing slash) to TARGET
  local path="${1%/}"
  case "$path" in
    *[[:space:]]*) ;;
    /?*) fleet_cache_prefix_maps+=("$path=$2") ;;
  esac
}
# Measured on Xcode 27.2 only. Xcode 26.6 does not map these roots back where a build step reads its
# sources: the app's App Intents metadata step (appintentsmetadataprocessor) looked for
# "/^repo/cmux-next-ios/App/AgentChatIntents.swift" and failed the build ("Unable to find matching
# source file", simulator step e853f624, 2026-12-16). An Xcode before 27 keeps its source paths; 27
# and later map them, and so does an Xcode whose version can't be read (as before).
fleet_cache_xcode_major() { # the major version of DEVELOPER_DIR's Xcode (else xcode-select's), or nothing
  local dev="${DEVELOPER_DIR:-}"
  [ -n "$dev" ] || dev="$(xcode-select -p 2>/dev/null || true)"
  [ -n "$dev" ] && [ -f "$dev/../version.plist" ] || return 0
  sed -n '/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\([0-9][0-9]*\).*/\1/p;}' "$dev/../version.plist" | head -n 1
}
fleet_cache_xcode="$(fleet_cache_xcode_major)"
if [ -z "$fleet_cache_xcode" ] || [ "$fleet_cache_xcode" -ge 27 ]; then
  fleet_cache_map_root "$fleet_cache_repo_root" /^repo
  fleet_cache_map_root "${CMUX_FLEET_CAS_DERIVED_DATA:-}" /^dd
fi
if [ "${#fleet_cache_prefix_maps[@]}" -gt 0 ]; then
  fleet_cache_setting+=(
    "SWIFT_OTHER_PREFIX_MAPPINGS=${fleet_cache_prefix_maps[*]}"
    "CLANG_OTHER_PREFIX_MAPPINGS=${fleet_cache_prefix_maps[*]}"
  )
fi
# Keep mapping and diagnostics when caching is disabled, as admission did.
# CMUX_CI_FLEET_CACHE_OFF=1 is a build's one retry after it failed on the fleet
# cache (lib/fleet-cache-fallback.sh): the same settings on the local cache.
if [ "${CMUX_CI_DISABLE_COMPILATION_CACHE:-}" != 1 ] && [ "${CMUX_CI_FLEET_CACHE_OFF:-}" != 1 ]; then
  fleet_cas_root="${CMUX_FLEET_CAS_ROOT:-/Users/Shared/cmux-build-fleet/xcode}"
  fleet_cas_settings="${CMUX_FLEET_CAS_SETTINGS:-$fleet_cas_root/bin/fleet-cas-settings.sh}"
  fleet_cas_socket="${CMUX_FLEET_CAS_SOCKET:-$fleet_cas_root/fleet-cas.sock}"
  if [ -x "$fleet_cas_settings" ] && [ -S "$fleet_cas_socket" ]; then
    fleet_settings=''
    fleet_settings="$("$fleet_cas_settings" "$fleet_cas_socket" 2>/dev/null | head -n 8)" || fleet_settings=''
    fleet_plugin_ok=0
    fleet_remote_ok=0
    while IFS= read -r setting; do
      case "$setting" in
        COMPILATION_CACHE_ENABLE_PLUGIN=YES) fleet_plugin_ok=1 ;;
        COMPILATION_CACHE_REMOTE_SERVICE_PATH=/*) fleet_remote_ok=1 ;;
        COMPILATION_CACHE_CAS_PATH=/*) ;;
      esac
    done < <(printf '%s\n' "$fleet_settings")
    if [ "$fleet_plugin_ok" -eq 1 ] && [ "$fleet_remote_ok" -eq 1 ]; then
      fleet_cache_setting+=("COMPILATION_CACHE_CAS_PATH=$fleet_cas_root/cas")
      while IFS= read -r setting; do
        case "$setting" in
          COMPILATION_CACHE_ENABLE_PLUGIN=YES|COMPILATION_CACHE_REMOTE_SERVICE_PATH=/*)
            fleet_cache_setting+=("$setting")
            ;;
        esac
      done < <(printf '%s\n' "$fleet_settings")
    fi
  fi
fi
printf '%s\n' "${fleet_cache_setting[@]}"
