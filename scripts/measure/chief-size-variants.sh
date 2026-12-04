#!/usr/bin/env bash
# bin/optchat-chief's size, as shipped and under each size lever, one commit, one Mac (CMUX-570,
# "decreasing bundle size"):
#
#   cmux-ci run --class exclusive --os macos --measurement --label measure \
#     --script scripts/measure/chief-size-variants.sh --ref SHA
#
# The NIGHTLY bundles bin/optchat-chief at 13.7 MB (arm64 only, `strip -S -x` in
# strip-release-bundle.sh). This builds it the way build-optchat-chief.sh does (release, arm64,
# the inspector page compiled in) once per arm and prints, per arm:
#   SIZE arm stripped_sx=N stripped_full=N text=N const=N cstring=N eh_frame=N unwind_info=N build_seconds=N
# arms:
#   shipped   Cargo.toml's release profile (opt-level "s", fat LTO, unwind)
#   z         opt-level "z"
#   abort     panic = "abort"
# and the largest pieces of the shipped arm: the inspector page (INSPECTOR bytes) and the top 25
# crates by __text bytes (CRATE name bytes), from the unstripped binary's symbols.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"
crate="$root/Native/OptChat/optchat-chief"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/chief-size.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
target=aarch64-apple-darwin
toolchain="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$root/cmux-tui/rust-toolchain.toml")"
# shellcheck source=scripts/lib/rust-targets.sh
source "$root/scripts/lib/rust-targets.sh"
ensure_rust_toolchain "$toolchain" --profile minimal >/dev/null
ensure_rust_targets --toolchain "$toolchain" "$target" >/dev/null
if [ ! -f "$crate/inspector/index.html" ]; then
  bash "$root/scripts/cmux-next/build-optchat-inspector-web.sh" >&2
fi
echo "INSPECTOR bytes=$(stat -f %z "$crate/inspector/index.html")"
sect() { size -m "$1" | awk -v s="Section $2:" 'index($0,s){print $3; exit}'; }
for arm in shipped z abort; do
  envs=()
  case "$arm" in
    z) envs=(CARGO_PROFILE_RELEASE_OPT_LEVEL=z) ;;
    abort) envs=(CARGO_PROFILE_RELEASE_PANIC=abort) ;;
  esac
  start=$SECONDS
  (cd "$crate" && env ${envs[@]+"${envs[@]}"} OPTCHAT_BUILD_COMMIT=measure OPTCHAT_REQUIRE_INSPECTOR_PAGE=1 \
    CARGO_TARGET_DIR="$scratch/t-$arm" cargo "+$toolchain" build -q --locked --release --bin optchat-chief --target "$target" >&2)
  secs=$((SECONDS-start))
  raw="$scratch/t-$arm/$target/release/optchat-chief"
  cp "$raw" "$scratch/$arm-sx"; strip -S -x "$scratch/$arm-sx"
  cp "$raw" "$scratch/$arm-full"; strip "$scratch/$arm-full"
  echo "SIZE $arm raw=$(stat -f %z "$raw") stripped_sx=$(stat -f %z "$scratch/$arm-sx") stripped_full=$(stat -f %z "$scratch/$arm-full") text=$(sect "$raw" __text) const=$(sect "$raw" __const) cstring=$(sect "$raw" __cstring) eh_frame=$(sect "$raw" __eh_frame || echo 0) unwind_info=$(sect "$raw" __unwind_info || echo 0) build_seconds=$secs"
  if [ "$arm" = shipped ]; then
    # Attribute __text by crate: each symbol's size is the gap to the next address (nm -n), named by
    # the first path segment of its demangled name.
    nm -n -C "$raw" 2>/dev/null | awk '$2 ~ /^[tT]$/ {print}' | python3 -I -c '
import re, sys, collections
rows = []
for line in sys.stdin:
    parts = line.rstrip("\n").split(" ", 2)
    if len(parts) == 3:
        rows.append((int(parts[0], 16), parts[2]))
by = collections.Counter()
for (a, name), (b, _) in zip(rows, rows[1:]):
    n = name.lstrip("_<")
    m = re.match(r"([A-Za-z0-9_]+)", n)
    by[m.group(1) if m else "?"] += b - a
for name, size in by.most_common(25):
    print(f"CRATE {name} {size}")
'
  fi
done
