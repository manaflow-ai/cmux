#!/usr/bin/env bash
# acpmux-release-cgu.sh: what acpmux's release `codegen-units = 1` costs in build time, against 4 and 16, and what
# each setting gives in binary size. Leo, 2026-12-08: "separating out acpmux into better places ... we need to
# investigate and go"; RFD 0280 measured acpmux's lib at about 97 s of front end and 340 s of codegen at one unit.
#
#   scripts/measure/acpmux-release-cgu.sh [units=1,4,16] [rounds=1]
#
# It warms the release dependencies once, then for each setting (passed with `--config`, the tree is unchanged):
# changes the bytes of one acpmux file (an appended no-op item), times `cargo build --release -p acpmux --bin
# acpmux` (acpmux, then the thin-LTO link of the bin), and records the bin's size, stripped and not.
# Prints one ACPMUX-CGU-ROW {json} per build, a markdown table and ACPMUX-CGU {json}.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
command -v cargo >/dev/null || { [ -x ./scripts/install-rust-ci.sh ] && ./scripts/install-rust-ci.sh; }
export PATH="$HOME/.cargo/bin:$PATH"
manifest=cmux-tui/Cargo.toml
file=cmux-tui/crates/acpmux/src/config.rs
units="1,4,16"; rounds=1
for arg in "$@"; do
  case "$arg" in
    units=*) units="${arg#units=}" ;; rounds=*) rounds="${arg#rounds=}" ;;
    *) echo "acpmux-release-cgu: bad argument $arg" >&2; exit 2 ;;
  esac
done
git diff --quiet -- "$file" || { echo "acpmux-release-cgu: $file has local changes" >&2; exit 2; }
out="$(mktemp -d "${TMPDIR:-/tmp}/acpmux-cgu.XXXXXX")"
trap 'git checkout -- "$file" 2>/dev/null; rm -rf -- "$out"' EXIT
now() { python3 -c 'import time; print(f"{time.monotonic():.3f}")'; }
build() { cargo build --manifest-path "$manifest" --release -p acpmux --bin acpmux --config "profile.release.package.acpmux.codegen-units=$1"; }
target_dir="$(cargo metadata --manifest-path "$manifest" --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
bin="$target_dir/release/acpmux"

echo "ACPMUX-CGU-MACHINE host=$(hostname) $(uname -sm) cpus=$(getconf _NPROCESSORS_ONLN) sha=$(git rev-parse HEAD) rustc=\"$(rustc --version)\" load=\"$(uptime | sed 's/.*load averages*: //')\""
t0=$(now)
build 1 >"$out/warm.log" 2>&1 || { tail -n 40 "$out/warm.log" >&2; exit 1; }
echo "warm (release, units=1): $(python3 -c "print(round($(now) - $t0, 1))") s"

rows="$out/rows"; : >"$rows"
n=0
for r in $(seq 1 "$rounds"); do
  for u in ${units//,/ }; do
    n=$((n + 1))
    git checkout -- "$file"
    printf '\nconst _: [u8; %d] = [0; %d];\n' "$n" "$n" >>"$file"
    log="$out/$u-$r.log"
    t0=$(now); build "$u" >"$log" 2>&1 || { tail -n 40 "$log" >&2; exit 1; }; t1=$(now)
    size=$(wc -c <"$bin" | tr -d ' ')
    cp "$bin" "$out/stripped" && strip "$out/stripped" 2>/dev/null || true
    stripped=$(wc -c <"$out/stripped" | tr -d ' ')
    python3 -I -c 'import json,sys; u,r,t0,t1,s,ss=sys.argv[1:]; print("ACPMUX-CGU-ROW "+json.dumps({"units":int(u),"round":int(r),"seconds":round(float(t1)-float(t0),1),"bin_bytes":int(s),"stripped_bytes":int(ss)}),flush=True)' \
      "$u" "$r" "$t0" "$t1" "$size" "$stripped" | tee -a "$rows"
  done
done

python3 -I - "$rows" "$(hostname)" "$(git rev-parse HEAD)" <<'PY'
import json, statistics, sys
rows = [json.loads(l.split(" ", 1)[1]) for l in open(sys.argv[1]) if l.startswith("ACPMUX-CGU-ROW ")]
summary = {}
print("\n| acpmux codegen-units | rebuild s (median) | bin bytes | stripped bytes |")
print("|---|---|---|---|")
for u in sorted({r["units"] for r in rows}):
    rs = [r for r in rows if r["units"] == u]
    summary[u] = {"seconds": statistics.median(r["seconds"] for r in rs), "bin_bytes": rs[-1]["bin_bytes"],
                  "stripped_bytes": rs[-1]["stripped_bytes"]}
    print(f"| {u} | {summary[u]['seconds']} | {summary[u]['bin_bytes']:,} | {summary[u]['stripped_bytes']:,} |")
print("\nACPMUX-CGU " + json.dumps({"host": sys.argv[2], "sha": sys.argv[3], "units": summary}), flush=True)
PY
