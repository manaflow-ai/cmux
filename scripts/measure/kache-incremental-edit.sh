#!/usr/bin/env bash
# kache-incremental-edit.sh: a one-file edit in a cmux-tui workspace crate, rebuilt through the host's kache
# daemon with CARGO_INCREMENTAL=1 and with CARGO_INCREMENTAL=0, so the cost of compiling workspace crates without
# incremental state under kache is a number. Leo, 2026-12-09: "we need to like, fundmaentally just do this, with or
# without prism rn" (cmuxterm-hq lane/kache-incremental-off: every kache build sets CARGO_INCREMENTAL=0).
#
# kache 2.1.1 strips -C incremental from the units it caches; with CARGO_INCREMENTAL=1 its adaptive mode compiles a
# workspace crate it sees being edited incrementally and stores none of it. This script warms one target per mode,
# then per round appends a no-op item to FILE (bytes change, so cargo's fingerprint does), times `cargo build -p
# PKG`, and takes the edit back. Modes alternate per round, so host load drifts hit both.
#
#   scripts/measure/kache-incremental-edit.sh [rounds=4] [pkg=acpmux] [file=cmux-tui/crates/acpmux-core/src/lib.rs]
#
# On the fleet (a host whose kache daemon runs: a Linux pool VM, an owned box, a fleet Mac with mac-kache-install.sh):
#   cmux-ci run --class light --measurement --os linux --timeout 5400 \
#     --script scripts/measure/kache-incremental-edit.sh --ref SHA [--arg rounds=4]
# Prints KACHE-INCREMENTAL-ROW {json} per timed build and KACHE-INCREMENTAL {json} with each mode's median seconds.
# Exits 78 when the host has no running kache daemon (nothing to compare).
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
command -v cargo >/dev/null || { [ -x ./scripts/install-rust-ci.sh ] && ./scripts/install-rust-ci.sh; }
export PATH="$HOME/.cargo/bin:$PATH"
rounds=4; pkg=acpmux; file=cmux-tui/crates/acpmux-core/src/lib.rs
for arg in "$@"; do
  case "$arg" in
    rounds=*) rounds="${arg#*=}" ;; pkg=*) pkg="${arg#*=}" ;; file=*) file="${arg#*=}" ;;
    *) echo "kache-incremental-edit: bad argument $arg" >&2; exit 2 ;;
  esac
done
[[ "$rounds" =~ ^[1-9][0-9]*$ ]] || { echo "kache-incremental-edit: rounds must be a positive integer" >&2; exit 2; }
[ -f "$file" ] || { echo "kache-incremental-edit: no file $file" >&2; exit 2; }
git diff --quiet -- "$file" || { echo "kache-incremental-edit: $file has local changes" >&2; exit 2; }

kache="${KACHE_BIN:-/opt/kache/kache}"
[[ "$kache" == /* ]] || kache="$root/$kache"
sock=/run/kache/daemon.sock; [ "$(uname -s)" = Darwin ] && sock=/var/run/kache/daemon.sock
[ -x "$kache" ] && [ -S "$sock" ] || { echo "kache-incremental-edit: no running kache daemon ($kache, $sock)" >&2; exit 78; }
"$kache" --version

out="$(mktemp -d "${TMPDIR:-/tmp}/kache-inc.XXXXXX")"
restore() { git checkout -- "${file:-}" 2>/dev/null || true; }
trap 'rm -rf -- "$out"; restore' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
now() { python3 -c 'import time; print(time.time())'; }
cores="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
echo "KACHE-INCREMENTAL-MACHINE $(uname -sm) cores=$cores host=$(hostname -s) commit=$(git rev-parse --short HEAD)"

build() { # MODE: one `cargo build -p PKG` through kache into the mode's target; prints seconds
  local mode="$1" s e
  s="$(now)"
  (cd "$root/cmux-tui" && \
    RUSTC_WRAPPER="$kache" CARGO_INCREMENTAL="$mode" CARGO_TARGET_DIR="$out/target-inc$mode" CARGO_TERM_COLOR=never \
      cargo build -p "$pkg") >"$out/build.log" 2>&1 \
    || { tail -n 30 "$out/build.log" >&2; echo "kache-incremental-edit: build failed (CARGO_INCREMENTAL=$mode)" >&2; exit 1; }
  e="$(now)"
  python3 -c "print(round($e - $s, 2))"
}
compiled() { grep -c '^ *Compiling ' "$out/build.log" || true; }

for mode in 1 0; do
  echo "KACHE-INCREMENTAL-ROW {\"mode\":$mode,\"kind\":\"warm\",\"seconds\":$(build "$mode"),\"compiled\":$(compiled)}"
done
for ((r = 1; r <= rounds; r++)); do
  if ((r % 2)); then order="1 0"; else order="0 1"; fi
  for mode in $order; do
    printf '\n#[doc(hidden)]\npub fn kache_incremental_probe_%s_%s() -> u64 { %s }\n' "$mode" "$r" "$RANDOM" >>"$file"
    secs="$(build "$mode")"
    echo "KACHE-INCREMENTAL-ROW {\"mode\":$mode,\"kind\":\"edit\",\"round\":$r,\"seconds\":$secs,\"compiled\":$(compiled)}"
    echo "$mode $secs" >>"$out/rows"
    restore
    build "$mode" >/dev/null  # settle the take-back, untimed
  done
done
python3 - "$out/rows" "$pkg" "$file" <<'PY'
import json, statistics, sys
rows = [l.split() for l in open(sys.argv[1])]
med = {m: statistics.median(float(s) for k, s in rows if k == m) for m in ("1", "0")}
print("| CARGO_INCREMENTAL | median edit rebuild (s) |\n|---|---|")
for m in ("1", "0"):
    print(f"| {m} | {med[m]:.2f} |")
print("KACHE-INCREMENTAL " + json.dumps({"pkg": sys.argv[2], "file": sys.argv[3], "rounds": len(rows) // 2,
                                         "median_incremental_s": med["1"], "median_off_s": med["0"]}))
PY
