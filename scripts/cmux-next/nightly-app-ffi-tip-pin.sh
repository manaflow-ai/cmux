#!/usr/bin/env bash
# Pins this NEXT nightly build, in its own checkout only, to the published app FFI release that was built from the
# tip's FFI sources, when the committed pin is behind them.
#
#   scripts/cmux-next/nightly-app-ffi-tip-pin.sh
#   scripts/cmux-next/nightly-app-ffi-tip-pin.sh --rev REV --check-only
#
# --check-only (with --rev, a commit other than HEAD) writes nothing, waits for nothing and builds nothing: exit 0
# when REV's pin is already its FFI sources' release or that release is published, else 1. request-nightly-next.sh's
# ffi_pin_current asks it, so a commit is promoted once a published release carries its FFI sources (run 47244232364,
# 2026-12-04, was a commit the promotion's older, pin-only check would have refused while its release had been out
# for 13 minutes). The nightly build itself does not stay red when that release is still missing: it compiles
# CCmuxAppFFI from the checkout (below). Promotion does not start that compile.
#
# Why: app-build-release.sh refuses a nightly whose pinned CCmuxAppFFI is behind a merged FFI op the app calls
# (check_app_ffi_ops.py --check-modified, cmux#72903: Nightly linked an old fallback_op after #72273 merged). The
# committed pin follows one release behind the tip by design (pin-app-ffi-on-base.sh: FFI commits land faster than a
# release builds), so that check failed every NEXT nightly from its merge (2026-12-03 02:32Z: runs 47028487595,
# 47031237654, 47040084912, "stale-in-pin") and none published. Linking the published release closes the gap when
# the release exists. When it does not (sidebar_change_failure after pin 719056abd755, runs 47401502892 and
# 47399255208), waiting and then failing leaves the push nightly red. This build then compiles the checkout's FFI
# and links that binary, which is what the check asks for (no stale FFI ships).
#
# How: the newest commit on HEAD's history that changed the FFI inputs (check-app-ffi-pin.sh --list-inputs, without
# --list-excluded) has the tip's FFI sources by construction; its release is cmux-app-ffi-<that sha>. Waits for that
# release (SOURCE_SHA and SHA256SUMS, anonymous downloads, no API quota) up to CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS
# (default 1200: a release takes 20 to 30 minutes from its push, and the nightly reaches this step 10 or more
# minutes after the landing), then rewrites app-ffi-pin.json and Package.swift's checksum line through
# repin-app-ffi.sh. When the wait ends with no release, this is the build (not --check-only), and
# CMUX_NIGHTLY_APP_FFI_FROM_SOURCE is not 0, it compiles CCmuxAppFFI from this checkout (build-app-ffi.sh, the
# release's zip layout), seeds SwiftPM's artifact cache under the canonical pin URL and files the zip in the host's
# checksum-keyed store (app-build-release.sh seeds the build root's -packageCachePath cache from it; run 47487073551
# read only the default cache and fetched the unpublished URL: 404), and rewrites the uncommitted
# pin to that FFI-input commit and the zip's checksum. The second --check-modified sees no FFI-input diff, and the
# binary SwiftPM links is the one just built. Nothing is committed. Exits 0 with the tree pinned, already pinned,
# or pinned to that from-source build. Exits 1 when no release appears and the from-source path is off or this is
# --check-only.
#
# Environment: CMUX_APP_FFI_RELEASE_BASE (default https://github.com/manaflow-ai/cmux/releases/download, tests use
# file://), CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS, CMUX_NIGHTLY_APP_FFI_POLL_SECONDS (default 30),
# CMUX_APP_FFI_PIN_REMOTE (the fetch remote when the checkout has no origin),
# CMUX_NIGHTLY_APP_FFI_FROM_SOURCE (default 1; 0 keeps the failure when no release is published),
# CMUX_NIGHTLY_APP_FFI_BUILD (tests: a command that prints "zip PATH" and "checksum HEX" instead of compiling),
# CMUX_SWIFTPM_ARTIFACT_CACHE (tests: the artifacts directory to seed; unset uses SwiftPM's own),
# CMUX_SWIFTPM_ARTIFACT_STORE (tests: the checksum-keyed store; unset uses the host's).
set -euo pipefail

rev=HEAD check_only=0
while (( $# )); do
  case "$1" in
    --rev) rev="${2:?--rev needs a commit}"; shift ;;
    --check-only) check_only=1 ;;
    *) echo "usage: $0 [--rev REV] [--check-only]" >&2; exit 2 ;;
  esac
  shift
done
[[ "$rev" == HEAD || "$check_only" == 1 ]] || { echo "error: --rev pins nothing; pass --check-only" >&2; exit 2; }

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
asset=CCmuxAppFFI.xcframework.zip
pin_file=Packages/macOS/CmuxNext/app-ffi-pin.json
manifest=Packages/macOS/CmuxNext/Package.swift
release_base="${CMUX_APP_FFI_RELEASE_BASE:-https://github.com/manaflow-ai/cmux/releases/download}"
wait_s="${CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS:-1200}"
(( check_only )) && wait_s=0
poll_s="${CMUX_NIGHTLY_APP_FFI_POLL_SECONDS:-30}"
remote=origin
git remote get-url origin >/dev/null 2>&1 || remote="${CMUX_APP_FFI_PIN_REMOTE:-https://github.com/manaflow-ai/cmux.git}"

# Compile CCmuxAppFFI from this checkout and report the zip the way a published release would. Stdout is exactly
# "zip PATH" and "checksum HEX"; the build's own log stays on stderr. The zip path is one field (no spaces).
compile_app_ffi_zip() {
  local out zip_path sum
  export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$HOME/.cargo/bin:$PATH"
  if ! command -v cargo >/dev/null 2>&1 || ! command -v rustup >/dev/null 2>&1; then
    echo "app FFI tip pin: installing the CI Rust toolchain to build CCmuxAppFFI from source" >&2
    bash scripts/install-rust-ci.sh >&2
    export PATH="$HOME/.cargo/bin:$PATH"
  fi
  command -v cargo >/dev/null 2>&1 || { echo "error: cargo is not available to build CCmuxAppFFI from source" >&2; exit 1; }
  out="${CMUX_NIGHTLY_APP_FFI_OUT:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nightly-app-ffi-$$}"
  rm -rf "$out"
  mkdir -p "$out"
  CMUX_APP_FFI_OUT="$out" \
    CMUX_APP_FFI_ARCHS="${CMUX_NIGHTLY_APP_FFI_ARCHS:-arm64}" \
    CMUX_APP_FFI_PERSIST_TARGET="${CMUX_APP_FFI_PERSIST_TARGET:-1}" \
    bash scripts/cmux-next/build-app-ffi.sh >&2
  bash scripts/cmux-next/stamp-app-ffi-mtimes.sh "$out/CCmuxAppFFI.xcframework" "$last" >&2
  zip_path="$out/$asset"
  (cd "$out" && ditto -c -k --keepParent CCmuxAppFFI.xcframework "$(basename "$zip_path")")
  sum="$(shasum -a 256 "$zip_path" | awk '{print $1}')"
  printf 'zip %s\nchecksum %s\n' "$zip_path" "$sum"
}

# No published release: pin this checkout to the FFI it just built, under the canonical GitHub pin URL, with
# SwiftPM's cache holding that zip so resolve does not download a release that does not exist yet.
pin_built_from_source() {
  local build_out zip_path checksum url store_dir store_zip store_sum built_zip built_sum tmp_store
  build_out="$(mktemp)"
  # The built zip is a function of the FFI inputs ($last is the newest commit that changed them) and the slice
  # list, so it is filed under that key and every later run on this host reads it back instead of compiling:
  # a golden compile of a commit that did not touch the FFI spent 9 min in cargo (run 48223549545) for a zip
  # this host had built before. CMUX_APP_FFI_STORE names the store (default: the shared toolchain volume when
  # writable, else the user cache).
  store_dir="${CMUX_APP_FFI_STORE:-}"
  if [[ -z "$store_dir" ]]; then
    if [[ -d /Users/Shared/cmux && -w /Users/Shared/cmux ]]; then store_dir=/Users/Shared/cmux/app-ffi-store
    else store_dir="$HOME/Library/Caches/cmux-app-ffi-store"; fi
  fi
  store_dir="$store_dir/$last-${CMUX_NIGHTLY_APP_FFI_ARCHS:-arm64}"
  store_zip="$store_dir/$asset"
  store_sum="$store_dir/checksum"
  # The fleet-shared entry comes first: the read-only toolchain store every Mac has (converge in build-fleet/toolchain-manifest files
  # <volume>/app-ffi-store/<key>/). A job never writes it; the per-host store above is the fallback.
  vol_dir="${CMUX_TOOLCHAIN_STORE:-/Users/Shared/cmux-toolchain-store}/app-ffi-store/$last-${CMUX_NIGHTLY_APP_FFI_ARCHS:-arm64}"
  if [[ -f "$vol_dir/$asset" && -f "$vol_dir/checksum" \
    && "$(tr -d '[:space:]' <"$vol_dir/checksum")" == "$(shasum -a 256 "$vol_dir/$asset" | awk '{print $1}')" ]]; then
    store_zip="$vol_dir/$asset"; store_sum="$vol_dir/checksum"
  fi
  if [[ -z "${CMUX_NIGHTLY_APP_FFI_BUILD:-}" && -f "$store_zip" && -f "$store_sum" \
    && "$(tr -d '[:space:]' <"$store_sum")" == "$(shasum -a 256 "$store_zip" | awk '{print $1}')" ]]; then
    echo "app FFI tip pin: no release of cmux-app-ffi-${last:0:12} yet; reusing the keyed build $(dirname "$store_zip")" >&2
    printf 'zip %s\nchecksum %s\n' "$store_zip" "$(tr -d '[:space:]' <"$store_sum")" >"$build_out"
  else
    echo "app FFI tip pin: no release of cmux-app-ffi-${last:0:12} was published within ${wait_s} s; building CCmuxAppFFI from this checkout" >&2
    if [[ -n "${CMUX_NIGHTLY_APP_FFI_BUILD:-}" ]]; then
      bash "$CMUX_NIGHTLY_APP_FFI_BUILD" >"$build_out"
    else
      compile_app_ffi_zip >"$build_out"
      # File the build under its key (atomic: a concurrent run sees the whole entry or none).
      built_zip="$(awk '$1 == "zip" { print $2 }' "$build_out")"
      built_sum="$(awk '$1 == "checksum" { print $2 }' "$build_out")"
      if [[ -f "$built_zip" && "$built_sum" =~ ^[0-9a-f]{64}$ ]] && mkdir -p "$(dirname "$store_dir")" 2>/dev/null; then
        tmp_store="$(mktemp -d "$(dirname "$store_dir")/.new.XXXXXX" 2>/dev/null)" || tmp_store=""
        if [[ -n "$tmp_store" ]] && cp "$built_zip" "$tmp_store/$asset" && printf '%s\n' "$built_sum" >"$tmp_store/checksum" \
          && chmod -R a+rX "$tmp_store" && { rm -rf "$store_dir"; mv "$tmp_store" "$store_dir"; }; then
          echo "app FFI tip pin: filed the build under $store_dir" >&2
        else
          [[ -z "$tmp_store" ]] || rm -rf "$tmp_store"
        fi
      fi
    fi
  fi
  zip_path="$(awk '$1 == "zip" { print $2 }' "$build_out")"
  checksum="$(awk '$1 == "checksum" { print $2 }' "$build_out")"
  rm -f "$build_out"
  if [[ ! -f "$zip_path" || ! "$checksum" =~ ^[0-9a-f]{64}$ ]]; then
    echo "error: the from-source FFI build did not report a zip and a 64-hex checksum" >&2
    exit 1
  fi
  url="$(python3 -I - "$last" "$checksum" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("app_ffi_pin", "scripts/ci/app_ffi_pin.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print(json.loads(mod.render(sys.argv[1], sys.argv[2]))["url"])
PY
)"
  if [[ -n "${CMUX_SWIFTPM_ARTIFACT_CACHE:-}" ]]; then
    python3 -I scripts/ci/swiftpm_prefetch_binary_artifacts.py --install-built "$url" "$zip_path" "$checksum" \
      --cache "$CMUX_SWIFTPM_ARTIFACT_CACHE" >&2
  else
    python3 -I scripts/ci/swiftpm_prefetch_binary_artifacts.py --install-built "$url" "$zip_path" "$checksum" >&2
  fi
  bash scripts/cmux-next/repin-app-ffi.sh "$last" "$checksum" "$pin_file" "$manifest"
  echo "app FFI tip pin: no release of cmux-app-ffi-$last was published; this build compiles CCmuxAppFFI from that commit and links it ($checksum); nothing committed"
}

specs=()
while IFS= read -r path; do specs+=("$path"); done < <(bash scripts/cmux-next/check-app-ffi-pin.sh --list-inputs)
while IFS= read -r path; do specs+=(":(exclude,literal)$path"); done < <(bash scripts/cmux-next/check-app-ffi-pin.sh --list-excluded)
(( ${#specs[@]} > 0 )) || { echo "error: check-app-ffi-pin.sh --list-inputs named no FFI inputs" >&2; exit 1; }

# A shallow checkout's oldest commit looks like it added every file, so a last change found there is deepened past.
last=""
for _ in 1 2 3 4 5 6 7 8; do
  last="$(git log -1 --format=%H "$rev" -- "${specs[@]}")"
  [[ -n "$last" ]] || break
  git rev-parse --verify --quiet "$last^" >/dev/null && break
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] || break
  # Deepen only this commit's history. With no refspec the fetch takes the remote's default refspec, every
  # branch (over 50,000), each to depth 200: in the golden compile that took 40-64 min before the Swift compile,
  # and the 75-min job timeout cut three runs on 2026-12-06. One commit's history deepens in seconds.
  git fetch --no-recurse-submodules --no-tags --quiet --deepen=200 "$remote" "$(git rev-parse "$rev")" 2>/dev/null || break
done
[[ "$last" =~ ^[0-9a-f]{40}$ ]] || { echo "error: no commit on HEAD's history changed the FFI inputs" >&2; exit 1; }
git diff --quiet "$last" "$rev" -- "${specs[@]}" \
  || { echo "error: the FFI sources at $rev are not those of ${last:0:12}" >&2; exit 1; }

if [[ "$rev" == HEAD ]]; then
  pinned="$(python3 -I scripts/ci/app_ffi_pin.py read-pin-file "$pin_file" "$manifest" | awk '{print $1}')"
else
  pinned="$(git show "$rev:$pin_file" | python3 -I -c 'import importlib.util,sys; s=importlib.util.spec_from_file_location("p", sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.read(sys.stdin.read())[0])' scripts/ci/app_ffi_pin.py)"
fi
if [[ "$pinned" == "$last" ]]; then
  echo "app FFI tip pin: the tree already pins cmux-app-ffi-$last, the release of HEAD's FFI sources"
  exit 0
fi

# Each FFI push publishes its own tag, from the push's head: usually the change itself (one commit per landing), else a
# later commit of the same push, whose FFI sources are the same. Those first-parent commits are tried too, oldest first.
candidates=("$last")
while IFS= read -r c; do candidates+=("$c"); done < <(git rev-list --first-parent --reverse "$last..$rev" | head -n 10)
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
get() { curl -fsSL --connect-timeout 15 --max-time 60 -o "$1" "$2"; }
deadline=$(( SECONDS + wait_s ))
echo "app FFI tip pin: the committed pin ${pinned:0:12} is behind $rev's FFI sources (last changed at ${last:0:12}); waiting up to ${wait_s} s for its release"
src=""
while [[ -z "$src" ]]; do
  for c in "${candidates[@]}"; do
    if get "$work/SOURCE_SHA" "$release_base/cmux-app-ffi-$c/SOURCE_SHA" 2>/dev/null \
      && get "$work/SHA256SUMS" "$release_base/cmux-app-ffi-$c/SHA256SUMS" 2>/dev/null; then
      src="$c"
      break
    fi
  done
  [[ -n "$src" ]] && break
  if (( SECONDS >= deadline )); then
    if (( check_only )) || [[ "${CMUX_NIGHTLY_APP_FFI_FROM_SOURCE:-1}" == 0 ]]; then
      echo "error: no release of HEAD's FFI sources (cmux-app-ffi-${last:0:12} or a later commit of its push) was published within ${wait_s} s" >&2
      exit 1
    fi
    pin_built_from_source
    exit 0
  fi
  sleep "$poll_s"
done
tag="cmux-app-ffi-$src"
[[ "$(tr -d '[:space:]' < "$work/SOURCE_SHA")" == "$src" ]] \
  || { echo "error: $tag's SOURCE_SHA $(cat "$work/SOURCE_SHA") is not $src" >&2; exit 1; }
git diff --quiet "$src" "$rev" -- "${specs[@]}" \
  || { echo "error: the FFI sources at $rev are not those of ${src:0:12}" >&2; exit 1; }
checksum="$(awk -v a="$asset" '$2 == a {print $1}' "$work/SHA256SUMS")"
[[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || { echo "error: $tag's SHA256SUMS names no checksum for $asset" >&2; exit 1; }
if (( check_only )); then
  echo "app FFI tip pin: $tag (the release of $rev's FFI sources) is published; its nightly links it"
  exit 0
fi
bash scripts/cmux-next/repin-app-ffi.sh "$src" "$checksum" "$pin_file" "$manifest"
echo "app FFI tip pin: this build links $tag (HEAD's FFI sources), not the committed ${pinned:0:12}; nothing committed"
