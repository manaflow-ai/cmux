#!/usr/bin/env bash
# Pins this NEXT nightly build, in its own checkout only, to the published app FFI release that was built from the
# tip's FFI sources, when the committed pin is behind them.
#
#   scripts/cmux-next/nightly-app-ffi-tip-pin.sh
#   scripts/cmux-next/nightly-app-ffi-tip-pin.sh --rev REV --check-only
#
# --check-only (with --rev, a commit other than HEAD) writes nothing and waits for nothing: exit 0 when REV's pin is
# already its FFI sources' release or that release is published, else 1. request-nightly-next.sh's ffi_pin_current asks
# it, so a commit is promoted exactly when this script will pin its nightly (run 47244232364, 2026-12-04, was a
# commit the promotion's older, pin-only check would have refused while its release had been out for 13 minutes).
#
# Why: app-build-release.sh refuses a nightly whose pinned CCmuxAppFFI is behind a merged FFI op the app calls
# (check_app_ffi_ops.py --check-modified, cmux#72903: Nightly linked an old fallback_op after #72273 merged). The
# committed pin follows one release behind the tip by design (pin-app-ffi-on-base.sh: FFI commits land faster than a
# release builds), so that check failed every NEXT nightly from its merge (2026-12-03 02:32Z: runs 47028487595,
# 47031237654, 47040084912, "stale-in-pin") and none published. app-ffi-release.yml already builds a
# release for every FFI source push, so the release whose sources are the tip's exists or is minutes away: this
# build links that one instead of failing, which is what the check asks for (no stale FFI ships).
#
# How: the newest commit on HEAD's history that changed the FFI inputs (check-app-ffi-pin.sh --list-inputs, without
# --list-excluded) has the tip's FFI sources by construction; its release is cmux-app-ffi-<that sha>. Waits for that
# release (SOURCE_SHA and SHA256SUMS, anonymous downloads, no API quota) up to CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS
# (default 1200: a release takes 20 to 30 minutes from its push, and the nightly reaches this step 10 or more
# minutes after the landing), then rewrites app-ffi-pin.json and Package.swift's
# checksum line through repin-app-ffi.sh. Nothing is committed. Exits 0 with the tree pinned or already pinned, 1
# when no such release appears in time (the caller's check then fails as before).
#
# Environment: CMUX_APP_FFI_RELEASE_BASE (default https://github.com/manaflow-ai/cmux/releases/download, tests use
# file://), CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS, CMUX_NIGHTLY_APP_FFI_POLL_SECONDS (default 30),
# CMUX_APP_FFI_PIN_REMOTE (the fetch remote when the checkout has no origin).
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
  git fetch --no-recurse-submodules --quiet --deepen=200 "$remote" 2>/dev/null || break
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
    echo "error: no release of HEAD's FFI sources (cmux-app-ffi-${last:0:12} or a later commit of its push) was published within ${wait_s} s" >&2
    exit 1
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
