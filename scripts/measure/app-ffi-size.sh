#!/usr/bin/env bash
# Measure the arm64 app FFI dylib that ships in Contents/Frameworks, per LTO
# mode, built the same way on the same Mac:
#
#   cmux-ci run --class isolated --os macos --script scripts/measure/app-ffi-size.sh \
#     --ref <sha> --artifact artifacts/app-ffi-size.json [--arg=off --arg=fat --arg=fat@z]
#
# A mode is LTO[@OPT]: `fat@z` builds with fat LTO and the release opt-level
# set to z (CARGO_PROFILE_RELEASE_OPT_LEVEL; per-package overrides in the
# FFI's Cargo.toml still win, so the hot crates stay at what it pins).
#
# For each mode (default: off fat), measure the stripped dylib emitted by
# build-app-ffi.sh. The archive size is retained for comparison with old runs.
# Prints one result per mode and writes artifacts/app-ffi-size.json.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$(mktemp -d "${TMPDIR:-/tmp}/app-ffi-size.XXXXXX")"
trap 'rm -rf "$out"' EXIT
mkdir -p "$root/artifacts"
modes=("$@")
((${#modes[@]})) || modes=(off fat)
# shellcheck source=scripts/lib/rust-targets.sh
source "$root/scripts/lib/rust-targets.sh"
(cd "$root/cmux-tui/crates/cmux-app-ffi" && ensure_rust_targets aarch64-apple-darwin >/dev/null)
json="{"
for mode in "${modes[@]}"; do
  start=$SECONDS
  lto="${mode%%@*}"
  opt_env=()
  [[ "$mode" == *@* ]] && opt_env=(CARGO_PROFILE_RELEASE_OPT_LEVEL="${mode#*@}")
  env ${opt_env[@]+"${opt_env[@]}"} CMUX_APP_FFI_LTO="$lto" CMUX_APP_FFI_ARCHS=arm64 CMUX_APP_FFI_OUT="$out/$mode" \
    bash "$root/scripts/cmux-next/build-app-ffi.sh" >&2
  seconds=$((SECONDS - start))
  lib="$out/$mode/macos/libcmux_app_ffi.dylib"
  text="$(size -m "$lib" | awk '/Section __text:/ {print $3; exit}')"
  [[ "$text" =~ ^[0-9]+$ ]] || { echo "error: cannot read __text size from $lib" >&2; exit 1; }
  file="$(stat -f %z "$lib")"
  archive="$(stat -f %z "$out/$mode/macos/libcmux_app_ffi.a")"
  exports="$(nm -gUj "$lib" | wc -l | tr -d ' ')"
  printf 'app-ffi-size %s text=%s file=%s archive=%s exports=%s build_seconds=%s\n' \
    "$mode" "$text" "$file" "$archive" "$exports" "$seconds"
  [[ "$json" == "{" ]] || json+=","
  json+="\"$mode\":{\"text\":$text,\"file\":$file,\"archive\":$archive,\"exports\":$exports,\"build_seconds\":$seconds}"
done
printf '%s}\n' "$json" | tee "$root/artifacts/app-ffi-size.json"
