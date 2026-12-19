#!/usr/bin/env bash
# bin/cmux with classic dyld opcodes vs chained fixups (goal memory-per-chat), one commit, one Mac:
#
#   cmux-ci run --class exclusive --os macos --script scripts/measure/rust-chained-fixups-ab.sh --ref SHA
#
# Builds `cmux-tui --bin cmux-tui` (the shipped bin/cmux) release twice from one tree: `base` with the
# compact-unwind flag only, `head` with it plus -C link-arg=-Wl,-fixup_chains (.cargo/config.toml). Strips
# each as the release does, then starts `acpmux __agent-host` from each (argv[0] acpmux, as the daemon
# starts every chat's host) with stdin held open, so it idles waiting for its spawn spec, after dyld and
# static init, and prints:
#   FIXUPS side chained=0|1 size=N
#   MEM side data_const_dirty_kb=N footprint_kb=N n=5     medians of 5 fresh processes
#   RUN side version_ok=1                                 `cmux --version` exits 0
set -euo pipefail
root="$(git rev-parse --show-toplevel)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/chained-fixups.XXXXXX")"
pids=()
cleanup() { ((${#pids[@]})) && kill ${pids[@]+"${pids[@]}"} 2>/dev/null; rm -rf "$scratch"; }
trap cleanup EXIT
export CMUX_GHOSTTY_SRC="${CMUX_GHOSTTY_SRC:-$root/ghostty-next}"
(cd "$root" && { [ -f ghostty-next/build.zig ] || git submodule update --init --depth 1 ghostty-next; })
if ! command -v zig >/dev/null && [ -z "${ZIG:-}${CMUX_ZIG:-}" ]; then
  zig_env="$(mktemp)"
  (cd "$root" && GHOSTTY_ZIG_SOURCE=ghostty-next GITHUB_ENV="$zig_env" GITHUB_PATH=/dev/null ./scripts/install-zig-ci.sh >&2)
  zig_line="$(grep '^CMUX_ZIG=' "$zig_env" | tail -n 1 || true)"; rm -f "$zig_env"
  [ -z "$zig_line" ] || export "${zig_line?}"
fi
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS
median() { sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}'; }
kb() { awk '{v=$1; u=$2; if (u=="MB") v*=1024; else if (u=="B") v/=1024; else if (u=="GB") v*=1048576; printf "%d\n", v}'; }
for side in base head; do
  flags=(-C llvm-args=--emit-compact-unwind-non-canonical)
  [[ $side == head ]] && flags+=(-C link-arg=-Wl,-fixup_chains)
  enc="$(IFS=$'\x1f'; echo "${flags[*]}")"
  (cd "$root/cmux-tui" && CARGO_ENCODED_RUSTFLAGS="$enc" CARGO_TARGET_DIR="$scratch/t-$side" cargo build -q --locked --release -p cmux-tui --bin cmux-tui >&2)
  mkdir -p "$scratch/$side"; cp "$scratch/t-$side/release/cmux-tui" "$scratch/$side/cmux"; strip "$scratch/$side/cmux"
  ln -sf cmux "$scratch/$side/acpmux"
  chained=0; otool -l "$scratch/$side/cmux" | grep -q LC_DYLD_CHAINED_FIXUPS && chained=1
  echo "FIXUPS $side chained=$chained size=$(stat -f %z "$scratch/$side/cmux")"
  "$scratch/$side/cmux" --version >/dev/null && echo "RUN $side version_ok=1"
  dc=(); fp=()
  for i in 1 2 3 4 5; do
    mkfifo "$scratch/in-$side-$i"
    "$scratch/$side/acpmux" __agent-host < "$scratch/in-$side-$i" >/dev/null 2>&1 & p=$!; pids+=($p)
    exec 9>"$scratch/in-$side-$i"   # hold stdin open on fd 9 (bash 3.2: no {fd}): the host waits for its spec
    sleep 2  # sleep-ok: let dyld and static init finish in the idle host (no event for it)
    out="$(footprint -p "$p")"
    dc+=("$(awk '$NF=="__DATA_CONST"{print $1, $2; exit}' <<<"$out" | kb)")
    fp+=("$(awk '/phys_footprint:/{print $2, $3; exit}' <<<"$out" | kb)")
    exec 9>&-; kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true
  done
  echo "MEM $side data_const_dirty_kb=$(printf '%s\n' "${dc[@]}" | median) footprint_kb=$(printf '%s\n' "${fp[@]}" | median) n=5"
done
