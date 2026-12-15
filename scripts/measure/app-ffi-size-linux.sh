#!/usr/bin/env bash
# Linux proxy for scripts/measure/app-ffi-size.sh: builds the app FFI staticlib
# for the host target once per release opt-level (default: 3 z), links each
# alone with --gc-sections into a shared object that exports only the C ABIs,
# and prints `app-ffi-size-linux OPT text=N file=N build_seconds=N`. The
# per-package opt-level pins in cmux-app-ffi/Cargo.toml still apply.
# --crates (first argument) also ranks the linked, unstripped .so by crate
# and lists duplicate versions in the normal Cargo dependency graph.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$(mktemp -d "${TMPDIR:-/tmp}/app-ffi-size-linux.XXXXXX")"
trap 'rm -rf "$out"' EXIT
crates=0
if [[ "${1:-}" == --crates ]]; then crates=1; shift; fi
opts=("$@")
((${#opts[@]})) || opts=(3 z)
# Use the same header-derived export list as the actual macOS release link.
# Linux may omit platform-only ABIs; report those explicitly and compare
# only the same set of linked exports between optimization levels.
export LC_ALL=C
bash "$root/scripts/cmux-next/build-app-ffi.sh" --list-exports | sed 's/^_//' | sort -u > "$out/declared"
[[ -s "$out/declared" ]] || { echo "error: empty app FFI export contract" >&2; exit 1; }
cd "$root/cmux-tui/crates/cmux-app-ffi"
for opt in "${opts[@]}"; do
  start=$SECONDS
  CARGO_PROFILE_RELEASE_OPT_LEVEL="$opt" CARGO_TARGET_DIR="$out/target-$opt" \
    cargo build --lib --locked --release >&2
  lib="$out/target-$opt/release/libcmux_app_ffi.a"
  nm -g --defined-only --format=posix "$lib" | awk '$2 == "T" || $2 == "W" {print $1}' | sort -u > "$out/$opt.defined"
  comm -12 "$out/declared" "$out/$opt.defined" > "$out/$opt.exports"
  comm -23 "$out/declared" "$out/$opt.defined" > "$out/$opt.missing"
  [[ -s "$out/$opt.exports" ]] || { echo "error: no declared FFI exports defined on Linux" >&2; exit 1; }
  if [[ -s "$out/$opt.missing" ]]; then
    printf 'warning: declared FFI exports absent from Linux build (%s):\n' "$opt" >&2
    cat "$out/$opt.missing" >&2
  fi
  if [[ -f "$out/reference.exports" ]]; then
    diff -u "$out/reference.exports" "$out/$opt.exports" >&2 || { echo "error: FFI export set changed between modes" >&2; exit 1; }
  else
    cp "$out/$opt.exports" "$out/reference.exports"
  fi
  { echo "{ global:"; sed 's/$/;/' "$out/$opt.exports"; echo "local: *; };"; } > "$out/$opt.map"
  cc -shared -Wl,--gc-sections -Wl,--version-script="$out/$opt.map" \
    -Wl,--whole-archive "$lib" -Wl,--no-whole-archive -lpthread -ldl -lm -o "$out/$opt.so"
  nm -D --defined-only --format=posix "$out/$opt.so" | awk '{print $1}' | sort -u > "$out/$opt.linked"
  diff -u "$out/$opt.exports" "$out/$opt.linked" >&2 || { echo "error: linked FFI export set differs from contract" >&2; exit 1; }
  if ((crates)); then
    nm -S --defined-only "$out/$opt.so" | python3 "$root/scripts/measure/ffi_crates.py" | sed "s/^/$opt /"
  fi
  strip "$out/$opt.so"
  text="$(size -A "$out/$opt.so" | awk '$1 == ".text" {print $2}')"
  file="$(stat -c %s "$out/$opt.so")"
  printf 'app-ffi-size-linux %s text=%s file=%s exports=%s build_seconds=%s\n' \
    "$opt" "$text" "$file" "$(wc -l < "$out/$opt.exports")" "$((SECONDS - start))"
done
if ((crates)); then
  echo "ffi-duplicate-crates (cargo tree -d, normal edges):"
  cargo tree --locked -p cmux-app-ffi -e normal -d --depth 0 | awk '/^[a-z]/' | sort -u
fi
