#!/usr/bin/env bash
# Shared immutable Nightly DMG cache helper for macOS measure scripts.
#
# Caches versioned cmux-nightly-next-macos-arm64-<digits>.dmg downloads under
# $CI_SHARED_CACHE_DIR/nightly-dmg-cache (bounded to the 2 newest DMGs, written atomically)
# and materializes DEST via hard-link / APFS clone / copy so each caller can freely remove
# DEST without disturbing the shared cache.
#
# Usage:
#   source scripts/measure/nightly-dmg-cache.sh
#   measure_download_nightly_dmg URL DEST USER_AGENT [LOG_PREFIX]

measure_download_nightly_dmg() {
  local url="$1" dest="$2" user_agent="${3:-cmux-measure/1}" log_prefix="${4:-}"
  if [[ -n "${CI_SHARED_CACHE_DIR:-}" && "$url" =~ ^https://.*/(cmux-nightly-next-macos-arm64-[0-9]+\.dmg)$ ]]; then
    local dmg_cache="$CI_SHARED_CACHE_DIR/nightly-dmg-cache" dmg_name="${BASH_REMATCH[1]}"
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
          ls -1t "$dmg_cache"/cmux-nightly-next-macos-arm64-*.dmg 2>/dev/null | tail -n +3 | while IFS= read -r old_dmg; do
            rm -f "$old_dmg"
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
