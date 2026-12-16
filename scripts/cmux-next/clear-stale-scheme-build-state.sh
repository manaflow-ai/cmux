#!/usr/bin/env bash
# Remove Xcode state that can retain absolute references to stale explicit PCMs.
# Keep only SourcePackages (downloaded sources); every build output can name a PCM.
set -euo pipefail

derived_data="${1:?usage: clear-stale-scheme-build-state.sh DERIVED_DATA}"
refuse() { echo "refusing ${1:-unexpected} DerivedData path: $derived_data" >&2; exit 2; }
[[ "$derived_data" == /* ]] || refuse "a relative"
case "/$derived_data/" in */../*|*/./*) refuse "a . or .. segment in a" ;; esac
# This gates an rm -rf: judge the path where it resolves, so a link under an accepted root (or
# named like one) cannot aim the clear elsewhere. A missing path resolves through its parent.
resolve() {
  if [[ -d "$1" ]]; then (cd -P -- "$1" && pwd -P)
  elif [[ -d "$(dirname -- "$1")" ]]; then
    local parent; parent="$(cd -P -- "$(dirname -- "$1")" && pwd -P)"
    printf '%s/%s\n' "${parent%/}" "$(basename -- "$1")"
  else printf '%s\n' "$1"
  fi
}
derived_data="$(resolve "$derived_data")"
# Runners outside the glaeda pools build in $RUNNER_TEMP: release-derived-data-path.sh
# gives $RUNNER_TEMP/cmux-next-<lane>, and the scheme compile job uses
# $RUNNER_TEMP/cmux-scheme-compile. Hosted macOS keeps RUNNER_TEMP under
# /Users/runner/_work/_temp, not /tmp; refusing it failed every Release compile there.
# RUNNER_TEMP counts only as an absolute directory that resolves at least three levels down
# (runners use /Users/runner/_work/_temp): /, /var (/private/var) or a home directory would
# accept a whole tree.
runner_temp=""
if [[ "${RUNNER_TEMP:-}" == /* && -d "$RUNNER_TEMP" ]]; then
  runner_temp="$(resolve "$RUNNER_TEMP")"
  [[ "$runner_temp" == /?*/?*/?* ]] || runner_temp=""
fi
# The fleet compile cache's canonical Release root (release-compile-fleet-cas.sh exports it):
# only its DerivedData, and only for a root that resolves at least three levels down.
cas_root=""
if [[ "${CMUX_NEXT_RELEASE_CAS_ROOT:-}" == /* && -d "$CMUX_NEXT_RELEASE_CAS_ROOT" ]]; then
  cas_root="$(resolve "$CMUX_NEXT_RELEASE_CAS_ROOT")"
  [[ "$cas_root" == /?*/?*/?* ]] || cas_root=""
fi
# A measurement step builds the app in its checkout's .build/DerivedData/cmux-measure (reload.sh,
# measurement_derived_data_path), a folder kept between steps: only that one folder, and only of the
# checkout this helper itself is in, both judged where they resolve.
own_checkout="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# A warm DEV slot (scripts/cmux-next/loop.py slot_paths) checks out in ~/Projects/cmux-warm/slot-S and keeps its
# DerivedData in ~/Library/Caches/cmux-warm/slot-S/dd-live (live code) and dd-debug between builds: those two
# folders of this checkout's own slot, both judged where they resolve (a host may link them to another volume).
warm_slot_dd=""
own_slot="$(basename -- "$own_checkout")"
if [[ "$own_slot" == slot-?* && "${HOME:-}" == /?* \
      && "$own_checkout" == "$(resolve "$HOME/Projects/cmux-warm/$own_slot")" ]]; then
  warm_slot_dd="$(resolve "$HOME/Library/Caches/cmux-warm/$own_slot")"
fi
if [[ -n "$runner_temp" && ( "$derived_data" == "$runner_temp"/cmux-next-* || "$derived_data" == "$runner_temp"/cmux-scheme-compile ) ]]; then
  :
elif [[ -n "$cas_root" && "$derived_data" == "$cas_root/DerivedData" ]]; then
  :
elif [[ "$derived_data" == "$own_checkout/.build/DerivedData/cmux-measure" ]]; then
  :
elif [[ -n "$warm_slot_dd" && ( "$derived_data" == "$warm_slot_dd/dd-live" || "$derived_data" == "$warm_slot_dd/dd-debug" ) ]]; then
  # Refused, a warm slot's live build failed on a stale module and the slot sat unusable until a person cleared it
  # (two warm slots, 2026-12-16: "cmux_layout_reducer_ffi.h has been modified since the module file ... was
  # built", exit 65).
  :
elif [[ "$derived_data" == "$own_checkout"/.build/ios-sim-dd/?* && "$derived_data" != "$own_checkout"/.build/ios-sim-dd/*/* ]]; then
  # cmux-next-ios-sim.sh keeps its DerivedData folders (dd, dd-ui, ...) in .build/ios-sim-dd between
  # steps: one of those folders, of this checkout, for its stale-module retry.
  :
elif [[ "$(basename -- "$own_checkout")" == test-src && "$derived_data" == "${own_checkout%/*}"/test-dd/?* \
        && "$derived_data" != "${own_checkout%/*}"/test-dd/*/* ]]; then
  # An ios-live slot (scripts/ios-live/host.sh _test-run) checks its test tree out in SLOT/test-src and
  # keeps the step's DerivedData folders in SLOT/test-dd (CMUX_DERIVED_DATA_SLOT): one of those folders,
  # of this checkout's own slot. Refused, every stale module failed the slot's run at its retry
  # (cmux11s-mac-mini slot 1, 2026-12-04: "refusing unexpected DerivedData path", exit 65).
  :
elif [[ "$(basename -- "$own_checkout")" == src && "$derived_data" == "${own_checkout%/*}"/mac-dd ]]; then
  # An ios-live pair (scripts/ios-live/host.sh pair-up) checks its tree out in PAIR/src and builds its tagged
  # Mac app in PAIR/mac-dd: that one folder, of this checkout's own pair, for the retry after a stale module.
  # Refused, a stale GhosttyNextKit PCM failed the pair's Mac build twice (cmux10s-mac-mini pair 1, 2026-12-05:
  # "ghostty.h has been modified since the module file ... was built", "the Mac app did not build twice").
  :
else
  case "$derived_data" in
    /tmp/?*|/private/tmp/?*|*/Library/Caches/cmux-next-ci/?*) ;;
    *) refuse ;;
  esac
fi

# Everything derived goes except the package checkouts: a retry that kept
# Build/Products failed again on the same missing PCM. SourcePackages only
# holds downloaded sources, which name no build output.
shopt -s dotglob nullglob
for entry in "$derived_data"/*; do
  # The binary-module guard's header digest (scripts/ci/swiftpm-binary-module-guard.sh)
  # stays valid: this removes stale modules, not a change of headers.
  case "$(basename "$entry")" in SourcePackages|.cmux-binary-module-inputs) continue ;; esac
  rm -rf -- "$entry"
done
