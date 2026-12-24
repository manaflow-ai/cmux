#!/usr/bin/env bash
# install-cef-credits.sh <cef dist dir> <framework Resources dir> <chromium version>
# Writes Chromium's CREDITS.html (license notices for Chromium and its
# third-party components) into the embedded CEF framework's Resources as
# CREDITS.html.gz (`gzip -9 -n`: 5.6 MB of HTML that nothing in the app reads at
# runtime ships as about 0.6 MB, every byte of it still in the app; gunzip or any
# archive tool reads it). The artifact's own CREDITS.html (framework Resources
# or dist root) is used when it has one. Otherwise the INTERIM stock CEF credits
# for the pinned Chromium version (chromium-credits/README.md) are used, with a
# header comment that says so. A plain CREDITS.html left in Resources (the copied
# artifact's) is removed. Exits 1 when neither exists.
set -euo pipefail
[[ $# -eq 3 ]] || { echo "usage: $0 <cef dist dir> <framework Resources dir> <chromium version>" >&2; exit 2; }
dist="$1" resources="$2" chromium="$3"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fw="Chromium Embedded Framework.framework"
out="$resources/CREDITS.html.gz"
plain="$resources/CREDITS.html"
cache_dir="${CMUX_CEF_CREDITS_CACHE_DIR:-}"
if [[ -z "$cache_dir" && -n "${HOME:-}" ]]; then
  if [[ "$(uname -s)" == Darwin ]]; then
    cache_dir="$HOME/Library/Caches/cmux-next/cef-credits"
  else
    cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/cmux-next/cef-credits"
  fi
fi

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

tmp=""
trap '[[ -z "$tmp" ]] || rm -f "$tmp"' EXIT

deliver_gz() {
  local src_gz="$1"
  rm -f "$plain"
  if [[ -f "$out" && ! -L "$out" ]] && cmp -s "$src_gz" "$out"; then
    return 0
  fi
  tmp="$out.tmp.$$"
  cp "$src_gz" "$tmp"
  mv -f "$tmp" "$out"
  tmp=""
}

try_cached_gz() {
  local cached_gz="$1"
  [[ -n "$cached_gz" && -f "$cached_gz" && ! -L "$cached_gz" ]] || return 1
  if [[ -s "$cached_gz" ]] && gzip -t "$cached_gz" 2>/dev/null; then
    deliver_gz "$cached_gz"
    return 0
  fi
  rm -f "$cached_gz" 2>/dev/null || true
  return 1
}

for candidate in "$dist/$fw/Resources/CREDITS.html" "$dist/CREDITS.html"; do
  if [[ -f "$candidate" ]]; then
    key="cand-$(sha256_of "$candidate")"
    cached="${cache_dir:+$cache_dir/$key.gz}"
    if try_cached_gz "$cached"; then
      exit 0
    fi
    tmp="$out.tmp.$$"
    gzip -9 -n -c "$candidate" > "$tmp"
    if [[ -n "$cache_dir" ]] && mkdir -p "$cache_dir" 2>/dev/null; then
      cp "$tmp" "$cached.tmp.$$" 2>/dev/null && mv -f "$cached.tmp.$$" "$cached" 2>/dev/null || rm -f "$cached.tmp.$$"
    fi
    rm -f "$plain"
    if [[ -f "$out" && ! -L "$out" ]] && cmp -s "$tmp" "$out"; then
      rm -f "$tmp"
    else
      mv -f "$tmp" "$out"
    fi
    tmp=""
    exit 0
  fi
done
stock="$here/chromium-credits/$chromium.html.gz"
if [[ ! "$chromium" =~ ^[0-9]+(\.[0-9]+){3}$ || ! -f "$stock" ]]; then
  echo "error: the CEF artifact has no CREDITS.html and no stock credits exist for Chromium $chromium ($stock); see scripts/cmux-next/chromium-credits/README.md" >&2
  exit 1
fi
key="stock-${chromium}-$(sha256_of "$stock")"
cached="${cache_dir:+$cache_dir/$key.gz}"
if try_cached_gz "$cached"; then
  exit 0
fi
tmp="$out.tmp.$$"
{
  printf '<!-- INTERIM: stock CEF CREDITS.html for Chromium %s (cef_binary 154.0.28 minimal distribution), shipped until the manaflow-ai/cef fork artifact carries its own generated file. Source: scripts/cmux-next/chromium-credits/README.md -->\n' "$chromium"
  gunzip -c "$stock"
} | gzip -9 -n > "$tmp"
if [[ -n "$cache_dir" ]] && mkdir -p "$cache_dir" 2>/dev/null; then
  cp "$tmp" "$cached.tmp.$$" 2>/dev/null && mv -f "$cached.tmp.$$" "$cached" 2>/dev/null || rm -f "$cached.tmp.$$"
fi
rm -f "$plain"
if [[ -f "$out" && ! -L "$out" ]] && cmp -s "$tmp" "$out"; then
  rm -f "$tmp"
else
  mv -f "$tmp" "$out"
fi
tmp=""
