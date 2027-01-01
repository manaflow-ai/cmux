#!/usr/bin/env bash
# Pins this NEXT nightly build, in its own checkout only, to the published app FFI release that was built from the
# tip's FFI sources, when the committed pin is behind them.
#
#   scripts/cmux-next/nightly-app-ffi-tip-pin.sh
#   scripts/cmux-next/nightly-app-ffi-tip-pin.sh --rev REV --check-only
#   scripts/cmux-next/nightly-app-ffi-tip-pin.sh --rev REV --check-source-plan
#
# --check-only (with --rev, a commit other than HEAD) writes nothing, waits for nothing and builds nothing: exit 0
# when REV's pin is already its FFI sources' release or that release is published, else 1. request-nightly-next.sh's
# ffi_pin_current asks it, so a commit is promoted once a published release carries its FFI sources (run 47244232364,
# 2026-12-04, was a commit the promotion's older, pin-only check would have refused while its release had been out
# for 13 minutes). The nightly build itself does not stay red when that release is still missing: it compiles
# CCmuxAppFFI from the checkout (below). --check-source-plan proves the selected checkout has the exact FFI
# inputs and the from-source path is enabled. It does not fetch releases, build, repin or report a compile pass;
# the nightly still compiles/links and reruns the FFI op-pin guard before publication.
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
# (default 0: one look, never a wait; it was 1200, and nightly run 48254467498 (2026-12-09) sat 08:01:09Z to
# 08:21:10Z for a cmux-app-ffi-62f83c052746 release that never came, then compiled the FFI in 8 min anyway; every
# later nightly of the same FFI sources would have waited the same 20 min), then rewrites app-ffi-pin.json and Package.swift's checksum line through
# repin-app-ffi.sh. When the wait ends with no release, this is the build (not --check-only), and
# CMUX_NIGHTLY_APP_FFI_FROM_SOURCE is not 0, it compiles CCmuxAppFFI from this checkout (build-app-ffi.sh, the
# release's zip layout), seeds SwiftPM's artifact cache under the canonical pin URL and files the zip in the host's
# checksum-keyed store (app-build-release.sh seeds the build root's -packageCachePath cache from it; run 47487073551
# read only the default cache and fetched the unpublished URL: 404), and rewrites the uncommitted
# pin to that FFI-input commit and the zip's checksum. The zip and its checksum are also kept under
# CMUX_APP_FFI_BUILT_INDEX/<FFI-input commit>-<architectures> (default ~/Library/Caches/cmux-app-ffi-built).
# A later build can reuse those exact inputs and slices (BUILT_FFI_KEPT). New builds also seed the toolchain
# store's existing promotion directory when it is writable. The second --check-modified sees no FFI-input diff, and the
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

rev=HEAD check_only=0 source_plan=0
while (( $# )); do
  case "$1" in
    --rev) rev="${2:?--rev needs a commit}"; shift ;;
    --check-only) check_only=1 ;;
    --check-source-plan) check_only=1; source_plan=1 ;;
    *) echo "usage: $0 [--rev REV] [--check-only | --check-source-plan]" >&2; exit 2 ;;
  esac
  shift
done
[[ "$rev" == HEAD || "$check_only" == 1 ]] || { echo "error: --rev pins nothing; pass --check-only" >&2; exit 2; }

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
if (( source_plan )); then
  [[ "${CMUX_NIGHTLY_APP_FFI_FROM_SOURCE:-1}" != 0 ]] || { echo "app FFI tip pin: from-source build disabled" >&2; exit 1; }
  # The FFI input inventory is derived from this checkout, not arbitrary historical trees.
  [[ "$(git rev-parse --verify "$rev^{commit}")" == "$(git rev-parse HEAD)" ]] || { echo "app FFI tip pin: source plan requires the selected checkout" >&2; exit 1; }
  git cat-file -e "$rev:scripts/cmux-next/build-app-ffi.sh" || { echo "app FFI tip pin: selected commit has no FFI builder" >&2; exit 1; }
  git cat-file -e "$rev:cmux-tui/crates/cmux-app-ffi/Cargo.toml" || { echo "app FFI tip pin: selected commit has no FFI crate" >&2; exit 1; }
fi
asset=CCmuxAppFFI.xcframework.zip
pin_file=Packages/macOS/CmuxNext/app-ffi-pin.json
manifest=Packages/macOS/CmuxNext/Package.swift
release_base="${CMUX_APP_FFI_RELEASE_BASE:-https://github.com/manaflow-ai/cmux/releases/download}"
wait_s="${CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS:-0}"
if [[ -n "${CMUX_APP_FFI_STORE:-}" ]]; then
  built_index="$CMUX_APP_FFI_STORE"
elif [[ -n "${CMUX_APP_FFI_BUILT_INDEX:-}" ]]; then
  built_index="$CMUX_APP_FFI_BUILT_INDEX"
elif [[ -n "${CI_SHARED_CACHE_DIR:-}" ]]; then
  built_index="${CI_SHARED_CACHE_DIR%/}/cmux-app-ffi-built"
elif [[ -n "${CMUX_CI_CACHE_DIR:-}" ]]; then
  built_index="${CMUX_CI_CACHE_DIR%/}/cmux-app-ffi-built"
else
  built_index="${HOME:-/tmp}/Library/Caches/cmux-app-ffi-built"
fi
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
  if [[ "${CMUX_NIGHTLY_APP_FFI_ARCHS:-}" == *x86_64* ]]; then
    # build-app-ffi.sh refuses a Rust target the toolchain lacks; an arm64 builder has no x86_64 std by default.
    # shellcheck source=../lib/rust-targets.sh
    (cd cmux-tui && source "$root/scripts/lib/rust-targets.sh" && ensure_rust_targets x86_64-apple-darwin aarch64-apple-darwin) >&2
  fi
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

# Offer a complete entry to the toolchain store's promotion process. A sibling directory keeps partial entries
# out of its scan. rename publishes the pair together and leaves another build's complete entry intact.
offer_app_ffi_seed() {
  local key="$1" zip_path="$2" checksum="$3" staged
  local seed_root="${CMUX_SEED_SRC_ROOT:-/Users/Shared/cmux}"
  [[ -d "$seed_root" && -w "$seed_root" ]] || return 0
  local seeds="$seed_root/app-ffi-store"
  [[ ! -e "$seeds/$key" ]] || return 0
  mkdir -p "$seeds" 2>/dev/null || return 0
  staged="$(mktemp -d "$seeds/.new.XXXXXX" 2>/dev/null)" || return 0
  if ! { { cp -c "$zip_path" "$staged/$asset" 2>/dev/null || cp "$zip_path" "$staged/$asset"; } && printf '%s\n' "$checksum" >"$staged/checksum" \
    && chmod a+rX "$staged" "$staged/$asset" "$staged/checksum" \
    && python3 -I -c 'import os, sys; os.rename(*sys.argv[1:])' "$staged" "$seeds/$key" 2>/dev/null; }; then
    rm -rf "$staged"
  fi
}

# No published release: pin this checkout to the FFI it just built, under the canonical GitHub pin URL, with
# SwiftPM's cache holding that zip so resolve does not download a release that does not exist yet.
pin_built_from_source() {
  local build_out zip_path checksum url arch archs arch_key candidate candidate_sum
  # The builder accepts comma-separated lists and aarch64 as an arm64 alias. A set has one cache key,
  # regardless of its spelling, ordering or duplicate entries; different sets never share a binary.
  # An RC compiles universal (decide's compile_archs, NIGHTLY_COMPILE_ARCHS "arm64 x86_64" in build-nightly-app's
  # env), so its from-source FFI needs the x86_64 slice too: rc/v2.0.0 run 48504326134 (2026-12-10) linked an
  # arm64-only libcmux_app_ffi.dylib and the x86_64 link failed on every _cmux_* and _acpmux_client_* symbol.
  archs="${CMUX_NIGHTLY_APP_FFI_ARCHS:-${NIGHTLY_COMPILE_ARCHS:-arm64}}"
  archs="${archs//,/ }"
  # Leading parens on each pattern: macOS /bin/bash 3.2 cannot parse a bare `pattern)` inside $( ), so without them
  # every from-source build on a stock Mac shell died here ("syntax error near unexpected token `newline'").
  archs="$(
    for arch in $archs; do
      case "$arch" in
        (arm64|aarch64) printf 'arm64\n' ;;
        (x86_64) printf 'x86_64\n' ;;
        (*) echo "error: unsupported architecture $arch" >&2; exit 2 ;;
      esac
    done | LC_ALL=C sort -u
  )" || return 2
  [[ -n "$archs" ]] || { echo "error: no FFI architectures requested" >&2; return 2; }
  arch_key="$(printf '%s\n' "$archs" | paste -sd - -)"
  build_out="$(mktemp)"
  local kept="$built_index/$last-$arch_key" kept_sum="" cached=""
  for candidate in "${CMUX_TOOLCHAIN_STORE:-/Users/Shared/cmux-toolchain-store}/app-ffi-store/$last-$arch_key" "$kept"; do
    [[ -f "$candidate/checksum" && -f "$candidate/$asset" ]] || continue
    candidate_sum="$(tr -d '[:space:]' < "$candidate/checksum")"
    if [[ "$candidate_sum" =~ ^[0-9a-f]{64}$ && "$(shasum -a 256 "$candidate/$asset" | awk '{print $1}')" == "$candidate_sum" ]]; then
      kept_sum="$candidate_sum"
      cached="$candidate/$asset"
      break
    fi
  done
  if [[ -n "$cached" ]]; then
    # BUILT_FFI_KEPT: both the source inputs and architectures match. Shared entries are read only.
    if [[ "$cached" == "$kept/$asset" ]]; then
      echo "app FFI tip pin: reusing this host's earlier from-source build of cmux-app-ffi-${last:0:12} ($kept_sum)" >&2
    else
      echo "app FFI tip pin: reusing a shared from-source build of cmux-app-ffi-${last:0:12} ($kept_sum)" >&2
    fi
    printf 'zip %s\nchecksum %s\n' "$cached" "$kept_sum" >"$build_out"
  else
    echo "app FFI tip pin: no release of cmux-app-ffi-${last:0:12} was published within ${wait_s} s; building CCmuxAppFFI from this checkout" >&2
    if [[ -n "${CMUX_NIGHTLY_APP_FFI_BUILD:-}" ]]; then
      CMUX_NIGHTLY_APP_FFI_ARCHS="$archs" bash "$CMUX_NIGHTLY_APP_FFI_BUILD" >"$build_out"
    else
      CMUX_NIGHTLY_APP_FFI_ARCHS="$archs" compile_app_ffi_zip >"$build_out"
    fi
  fi
  zip_path="$(awk '$1 == "zip" { print $2 }' "$build_out")"
  checksum="$(awk '$1 == "checksum" { print $2 }' "$build_out")"
  rm -f "$build_out"
  if [[ ! -f "$zip_path" || ! "$checksum" =~ ^[0-9a-f]{64}$ ]]; then
    echo "error: the from-source FFI build did not report a zip and a 64-hex checksum" >&2
    exit 1
  fi
  if [[ "$zip_path" != "$kept/$asset" ]] && mkdir -p "$kept.tmp.$$" 2>/dev/null \
    && cp "$zip_path" "$kept.tmp.$$/$asset" && printf '%s\n' "$checksum" >"$kept.tmp.$$/checksum"; then
    rm -rf "$kept" && mv "$kept.tmp.$$" "$kept" || rm -rf "$kept.tmp.$$"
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
  if [[ -z "$cached" ]]; then
    offer_app_ffi_seed "$last-$arch_key" "$zip_path" "$checksum"
  fi
  bash scripts/cmux-next/repin-app-ffi.sh "$last" "$checksum" "$pin_file" "$manifest"
  echo "app FFI tip pin: no release of cmux-app-ffi-$last was published; this build links CCmuxAppFFI from that commit ($checksum); nothing committed"
}

specs=()
# Capture command status: process substitution can hide an input-discovery failure and leave a partial list.
inputs="$(bash scripts/cmux-next/check-app-ffi-pin.sh --list-inputs)" || { echo "error: cannot discover FFI inputs" >&2; exit 1; }
if (( source_plan )); then
  grep -Fxq cmux-tui/crates/cmux-app-ffi <<<"$inputs" || { echo "error: FFI input inventory omits the root crate" >&2; exit 1; }
fi
while IFS= read -r path; do [[ -z "$path" ]] || specs+=("$path"); done <<<"$inputs"
(( ${#specs[@]} > 0 )) || { echo "error: check-app-ffi-pin.sh --list-inputs named no FFI inputs" >&2; exit 1; }
excluded="$(bash scripts/cmux-next/check-app-ffi-pin.sh --list-excluded)" || { echo "error: cannot discover excluded FFI inputs" >&2; exit 1; }
while IFS= read -r path; do [[ -z "$path" ]] || specs+=(":(exclude,literal)$path"); done <<<"$excluded"

# A shallow checkout's oldest commit looks like it added every file, so a last change found there is deepened past.
# One bounded fetch does it: commits and trees only (--filter=blob:none, the path walk reads no file) back to a date
# (--shallow-since), then one wider retry. The old loop of up to eight --deepen=200 fetches took over 10 minutes per
# round on a fleet Mac (2026-12-06: golden compile runs sat 40 to 50 minutes between the op-pin check and the pin
# wait; one blobless --shallow-since='3 days ago' fetch took 252 s in all and found the commit's parent).
deepen_since() {
  local tip
  # Only an already shallow checkout is deepened: --shallow-since in a full clone would write .git/shallow
  # (tests/test_ci_no_shallow_dev_fetch.py). The loop below checks it too before calling this.
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] || return 1
  tip="$(git rev-parse "$rev")"
  git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=120 fetch --no-recurse-submodules --no-tags --quiet --filter=blob:none --shallow-since="$1" "$remote" "$tip" 2>/dev/null \
    || git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=120 fetch --no-recurse-submodules --no-tags --quiet --shallow-since="$1" "$remote" "$tip" 2>/dev/null
}
last=""
_deepened=0
for since in "" "3 days ago" "21 days ago"; do
  last="$(git log -1 --format=%H "$rev" -- "${specs[@]}")"
  _deepened=0
  [[ -n "$last" ]] || break
  git rev-parse --verify --quiet "$last^" >/dev/null && break
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] || break
  [[ -n "$since" ]] || continue
  deepen_since "$since" || break
  _deepened=1
done
if (( _deepened )); then
  last="$(git log -1 --format=%H "$rev" -- "${specs[@]}")"
fi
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

if (( source_plan )); then
  echo "app FFI tip pin: exact source plan for $rev (FFI inputs at $last); its nightly must build or verify a compatible release and rerun the op-pin check"
  exit 0
fi

# Each FFI push publishes its own tag, from the push's head: usually the change itself (one commit per landing), else a
# later commit of the same push. Try the first ten first-parent commits after the change, then the selected revision
# itself (a later push or recovery build may have published it outside that window).
rev_sha="$(git rev-parse --verify "$rev^{commit}")"
candidates=("$last")
while IFS= read -r c; do candidates+=("$c"); done < <(git rev-list --first-parent --reverse "$last..$rev" | head -n 10)
[[ " ${candidates[*]} " == *" $rev_sha "* ]] || candidates+=("$rev_sha")
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
get() { curl -fsSL --connect-timeout 15 --max-time 60 -o "$1" "$2"; }
deadline=$(( SECONDS + wait_s ))
echo "app FFI tip pin: the committed pin ${pinned:0:12} is behind $rev's FFI sources (last changed at ${last:0:12}); waiting up to ${wait_s} s for its release"
src=""
while [[ -z "$src" ]]; do
  for c in "${candidates[@]}"; do
    # A merge can put a commit with different FFI inputs in this range.
    # Check compatibility before any download and continue past an unusable release.
    if ! git diff --quiet "$c" "$rev_sha" -- "${specs[@]}"; then
      echo "app FFI tip pin: skipping cmux-app-ffi-$c; cannot prove its FFI inputs match $rev_sha" >&2
      continue
    fi
    tag="cmux-app-ffi-$c"
    if ! get "$work/SOURCE_SHA" "$release_base/$tag/SOURCE_SHA" 2>/dev/null \
      || ! get "$work/SHA256SUMS" "$release_base/$tag/SHA256SUMS" 2>/dev/null; then
      continue
    fi
    if [[ "$(tr -d '[:space:]' < "$work/SOURCE_SHA")" != "$c" ]]; then
      echo "::warning title=app FFI release::$tag has a mismatched SOURCE_SHA; skipping it" >&2
      continue
    fi
    checksum="$(awk -v a="$asset" '$2 == a {print $1}' "$work/SHA256SUMS")"
    if [[ ! "$checksum" =~ ^[0-9a-f]{64}$ ]]; then
      echo "::warning title=app FFI release::$tag has no unique valid checksum for $asset; skipping it" >&2
      continue
    fi
    src="$c"
    break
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
if (( check_only )); then
  echo "app FFI tip pin: $tag (the release of $rev's FFI sources) is published; its nightly links it"
  exit 0
fi
bash scripts/cmux-next/repin-app-ffi.sh "$src" "$checksum" "$pin_file" "$manifest"
echo "app FFI tip pin: this build links $tag (HEAD's FFI sources), not the committed ${pinned:0:12}; nothing committed"
