#!/usr/bin/env bash
# Restore content-addressed cmux-next web bundles for a source key from the local host cache or
# Cloudflare R2 (https://files.cmux.com/cmux-next-web/<key>/, verified fail-closed by SHA-256 via
# scripts/cmux-next/fetch-web-bundles.sh) before falling back to GitHub Actions artifacts (Azure
# Blob) or rebuilding locally.
#
# Usage: scripts/nightly/restore-published-web-bundles.sh <source-key> <out-dir>
# Writes hit=true or hit=false to $GITHUB_OUTPUT (when set) and always exits 0 on a miss so the
# workflow falls through cleanly.
set -euo pipefail

key="${1:-}"
out="${2:-web-bundles-out}"
set_hit() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "hit=$1" >> "$GITHUB_OUTPUT"
  fi
}

case "$key" in
  *[!0-9a-f]*)
    echo "restore-published-web-bundles: invalid source key ($key)" >&2
    set_hit false
    exit 0
    ;;
esac
if [ "${#key}" -ne 64 ]; then
  echo "restore-published-web-bundles: invalid source key length (${#key})" >&2
  set_hit false
  exit 0
fi

out="${out%/}"
if [ -z "$out" ] || [ "$out" = "/" ] || [ "$out" = "." ] || [ "$out" = ".." ] || [ "$out" = "${HOME:-}" ]; then
  echo "restore-published-web-bundles: refusing unsafe out-dir ($out)" >&2
  set_hit false
  exit 0
fi

has_all_outputs() {
  local dir="$1"
  [ -d "$dir/Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane" ] \
    && [ -d "$dir/Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages" ] \
    && [ -d "$dir/Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity" ] \
    && [ -d "$dir/Resources/markdown-viewer/webviews-app" ] \
    && [ -f "$dir/Native/OptChat/optchat-chief/inspector/index.html" ]
}

started=$SECONDS
if [ -n "${CMUX_WEB_BUNDLE_CACHE_DIR:-}" ]; then
  local_cache_root="$CMUX_WEB_BUNDLE_CACHE_DIR"
elif [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
  local_cache_root="${CI_SHARED_CACHE_DIR%/}/published-web-bundles"
elif [ -n "${CMUX_CI_CACHE_DIR:-}" ]; then
  local_cache_root="${CMUX_CI_CACHE_DIR%/}/published-web-bundles"
else
  local_cache_root="$HOME/.cache/cmux-web-bundles"
fi
local_entry="$local_cache_root/$key"

if [ -d "$local_entry" ] && has_all_outputs "$local_entry"; then
  rm -rf "$out"
  mkdir -p "$(dirname "$out")"
  cp -cR "$local_entry" "$out" 2>/dev/null || { rm -rf "$out"; cp -R "$local_entry" "$out"; }
  if has_all_outputs "$out"; then
    touch "$local_entry" 2>/dev/null || true
    echo "restore-published-web-bundles: hit local host cache ($local_entry) in $((SECONDS - started)) s"
    set_hit true
    exit 0
  fi
  rm -rf "$out"
fi

script_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fetch_script="$PWD/scripts/cmux-next/fetch-web-bundles.sh"
[ -f "$fetch_script" ] || fetch_script="$script_root/scripts/cmux-next/fetch-web-bundles.sh"
if [ ! -f "$fetch_script" ]; then
  echo "restore-published-web-bundles: fetch-web-bundles.sh not found; skipping R2 CDN fetch" >&2
  set_hit false
  exit 0
fi

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-web-r2.XXXXXX")"
trap 'rm -rf "$work"' EXIT
stage="$work/bundle"

status=0
bash "$fetch_script" --key "$key" --out "$stage" >/dev/null || status=$?
if [ "$status" -ne 0 ] || ! has_all_outputs "$stage"; then
  echo "restore-published-web-bundles: no usable published bundle at ${CMUX_WEB_BUNDLES_BASE:-https://files.cmux.com/cmux-next-web}/$key (status $status)"
  rm -rf "$out"
  set_hit false
  exit 0
fi

rm -rf "$out"
mkdir -p "$(dirname "$out")"
mv "$stage" "$out"

# Best-effort seed of the per-host cache so subsequent runs on the same Mac hit disk in <1 s.
if mkdir -p "$local_cache_root" 2>/dev/null && [ ! -d "$local_entry" ]; then
  cache_stage="$(mktemp -d "$local_cache_root/.stage-$key.XXXXXX" 2>/dev/null || true)"
  if [ -n "$cache_stage" ]; then
    if { cp -cR "$out/." "$cache_stage/" 2>/dev/null || cp -R "$out/." "$cache_stage/" 2>/dev/null; } && has_all_outputs "$cache_stage"; then
      mv "$cache_stage" "$local_entry" 2>/dev/null || rm -rf "$cache_stage"
      # Keep the host cache bounded by pruning the oldest non-staging entries beyond CMUX_WEB_BUNDLE_CACHE_KEEP.
      keep="${CMUX_WEB_BUNDLE_CACHE_KEEP:-8}"
      if [[ "$keep" =~ ^[1-9][0-9]*$ ]]; then
        kept=0
        while IFS= read -r old_entry; do
          [ -n "$old_entry" ] || continue
          case "$old_entry" in .*) continue ;; esac
          kept=$((kept + 1))
          if [ "$kept" -gt "$keep" ] && [ "$old_entry" != "$key" ]; then
            rm -rf "$local_cache_root/$old_entry" 2>/dev/null || true
          fi
        done < <(ls -1t "$local_cache_root" 2>/dev/null || true)
      fi
    else
      rm -rf "$cache_stage"
    fi
  fi
fi

echo "restore-published-web-bundles: restored verified bundle for ${key:0:12} from ${CMUX_WEB_BUNDLES_BASE:-https://files.cmux.com/cmux-next-web} in $((SECONDS - started)) s"
set_hit true
