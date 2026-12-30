#!/usr/bin/env bash
# Shared immutable Nightly DMG cache and resilient detach helper for macOS measure scripts.
#
# Caches versioned *-macos-arm64-<digits>.dmg downloads under
# $CI_SHARED_CACHE_DIR/nightly-dmg-cache (or /Users/Shared/cmux-build-fleet/cache/nightly-dmg-cache
# when CI_SHARED_CACHE_DIR is unset on a fleet Mac; bounded to the 2 newest DMGs, written atomically)
# and materializes DEST via hard-link / APFS clone / copy so each caller can freely remove
# DEST without disturbing the shared cache.
#
# Usage:
#   source scripts/measure/nightly-dmg-cache.sh
#   measure_download_nightly_dmg URL DEST USER_AGENT [LOG_PREFIX]
#   measure_detach_dmg MOUNTPOINT

measure_download_nightly_dmg() {
  local url="$1" dest="$2" user_agent="${3:-cmux-measure/1}" log_prefix="${4:-}"
  local dmg_cache=""
  if [[ -n "${CMUX_NIGHTLY_DMG_CACHE_DIR:-}" ]]; then
    dmg_cache="$CMUX_NIGHTLY_DMG_CACHE_DIR"
  else
    local cache_root="${CI_SHARED_CACHE_DIR:-${CMUX_CI_CACHE_DIR:-}}"
    if [[ -z "$cache_root" ]]; then
      local fleet_cache="${CMUX_MEASURE_FLEET_CACHE_DIR:-/Users/Shared/cmux-build-fleet/cache}"
      if [[ -d "$fleet_cache" && -w "$fleet_cache" ]]; then
        cache_root="$fleet_cache"
      fi
    fi
    [[ -n "$cache_root" ]] && dmg_cache="${cache_root%/}/nightly-dmg-cache"
  fi
  if [[ -n "$dmg_cache" && "$url" =~ ^https://.*/([A-Za-z0-9._-]+-macos-arm64-[0-9]+\.dmg)$ ]]; then
    local dmg_name="${BASH_REMATCH[1]}"
    if mkdir -p "$dmg_cache" 2>/dev/null && [[ -w "$dmg_cache" ]]; then
      local cached_dmg="$dmg_cache/$dmg_name"
      if [[ -s "$cached_dmg" ]]; then
        touch "$cached_dmg" 2>/dev/null || true
        [[ -z "$log_prefix" ]] || echo "$log_prefix dmg cache hit $cached_dmg"
      else
        local tmp_dmg="$dmg_cache/.${dmg_name}.tmp.$$"
        if curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A "$user_agent" -o "$tmp_dmg" "$url" && [[ -s "$tmp_dmg" ]]; then
          mv -f "$tmp_dmg" "$cached_dmg"
          # Keep only the 2 newest cached DMGs (~300-450 MB each) so tight runners stay bounded.
          # shellcheck disable=SC2012
          ls -1t "$dmg_cache"/*.dmg 2>/dev/null | tail -n +3 | while IFS= read -r old_dmg; do
            [[ -n "$old_dmg" ]] && rm -f "$old_dmg"
          done
        else
          rm -f "$tmp_dmg"
          return 1
        fi
      fi
      ln -f "$cached_dmg" "$dest" 2>/dev/null || cp -c "$cached_dmg" "$dest" 2>/dev/null || cp "$cached_dmg" "$dest"
      return $?
    fi
  fi
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A "$user_agent" -o "$dest" "$url"
}

# Detach a mounted DMG with bounded backoff and a final -force fallback so transient
# macOS Spotlight/MDS or fseventsd Resource busy (exit 16) errors right after ditto do not fail the step.
measure_detach_dmg() {
  local target="${1:-}"
  [[ -n "$target" ]] || return 0
  local delays="${CMUX_MEASURE_DETACH_DELAYS:-0.5 1 2 4}"
  local delay
  for delay in $delays; do
    if hdiutil detach "$target" >/dev/null 2>&1; then
      return 0
    fi
    sleep "$delay"
  done
  hdiutil detach -force "$target" >/dev/null 2>&1
}
