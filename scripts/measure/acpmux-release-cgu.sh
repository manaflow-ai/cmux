#!/usr/bin/env bash
# Same-host acpmux release profile comparison, with one fresh target directory per arm.
#   scripts/measure/acpmux-release-cgu.sh [units=1,4,16] [rounds=1] [lto=thin] [incremental=0]
# Run on an exclusive fleet worker. Fetches dependencies before timing; compiler cache disabled.
# Cold means empty target dir (not empty dependency or OS caches). Each arm records cold, no-change
# and edited builds. Repeat with reversed units order to check host-load/order effects.
# ACPMUX-CGU-ROW retains the edited-build schema; ACPMUX-CGU-PHASE records all phases.
set -euo pipefail
export LC_ALL=C
root="$(git rev-parse --show-toplevel)"
cd "$root/cmux-tui"  # honor the workspace's pinned Rust toolchain
file="$root/cmux-tui/crates/acpmux/src/config.rs"
units="1,4,16"; rounds=1; lto=thin; incremental=0
for arg in "$@"; do
  case "$arg" in
    units=*) units="${arg#units=}" ;; rounds=*) rounds="${arg#rounds=}" ;;
    lto=*) lto="${arg#lto=}" ;; incremental=*) incremental="${arg#incremental=}" ;;
    *) echo "acpmux-release-cgu: bad argument $arg" >&2; exit 2 ;;
  esac
done
[[ "$units" =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ && "$rounds" =~ ^[1-9][0-9]*$ ]] || exit 2
[[ "$lto" =~ ^(off|thin|fat)$ && "$incremental" =~ ^[01]$ ]] || exit 2
[ "$(printf '%s\n' ${units//,/ } | sort -u | wc -l | tr -d ' ')" = "$(printf '%s\n' ${units//,/ } | wc -l | tr -d ' ')" ] || { echo 'duplicate codegen units' >&2; exit 2; }
git diff --quiet && git diff --cached --quiet || { echo 'benchmark requires clean tracked sources and index' >&2; exit 2; }
command -v cargo >/dev/null || { [ -x "$root/scripts/install-rust-ci.sh" ] && "$root/scripts/install-rust-ci.sh"; }
export PATH="$HOME/.cargo/bin:$PATH"
# Make profile and cache behavior explicit; never use or delete the caller's target directory.
export RUSTC_WRAPPER= RUSTC_WORKSPACE_WRAPPER= CARGO_INCREMENTAL="$incremental" CARGO_PROFILE_RELEASE_LTO="$lto"
out="$(mktemp -d "${TMPDIR:-/tmp}/acpmux-cgu.XXXXXX")"
edited=0
cleanup() {
  if [ "$edited" = 1 ]; then cp -p "$out/source.rs" "$file"; fi
  rm -rf -- "$out"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -p "$file" "$out/source.rs"
cargo fetch --locked
rows="$out/rows"; : >"$rows"
echo "ACPMUX-CGU-MACHINE host=$(hostname) $(uname -sm) cpus=$(getconf _NPROCESSORS_ONLN) sha=$(git rev-parse HEAD) rustc=\"$(rustc --version)\" lto=$lto incremental=$incremental wrapper=off load=\"$(uptime)\""

measure() {
  local u=$1 r=$2 phase=$3 target=$4 log="$out/build.jsonl" err="$out/build.err" times="$out/time"
  local TIMEFORMAT='%R %U %S'
  if ! { time CARGO_TARGET_DIR="$target" cargo build --locked --offline --release -p acpmux --bin acpmux \
      --config "profile.release.package.acpmux.codegen-units=$u" --message-format=json >"$log" 2>"$err"; } 2>"$times"; then
    tail -n 40 "$err" >&2; exit 1
  fi
  python3 -I - "$u" "$r" "$phase" "$lto" "$incremental" "$log" "$times" "$out" <<'PY'
import json, pathlib, shutil, subprocess, sys
u, r, phase, lto, incremental, log, times, out = sys.argv[1:]
with open(log) as f:
    artifacts = [obj for line in f if (obj := json.loads(line)).get("reason") == "compiler-artifact"]
compiled = sum(not a["fresh"] for a in artifacts)
if phase != "no-change" and not compiled:
    raise SystemExit(f"{phase}: no compilation observed")
bins = [a["executable"] for a in artifacts if a.get("executable") and a["target"]["name"] == "acpmux" and "bin" in a["target"]["kind"]]
if len(bins) != 1:
    raise SystemExit("expected exactly one acpmux executable in cargo receipt")
binary = pathlib.Path(bins[0])
wall, user, system = map(float, pathlib.Path(times).read_text().split())
stripped = pathlib.Path(out) / "stripped"
shutil.copyfile(binary, stripped)
try:
    ok = subprocess.run(["strip", str(stripped)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
except FileNotFoundError:
    ok = False
row = {"units": int(u), "round": int(r), "phase": phase, "lto": lto, "incremental": int(incremental),
       "seconds": wall, "user_s": user, "sys_s": system, "compiled_units": compiled,
       "bin_bytes": binary.stat().st_size, "stripped_bytes": stripped.stat().st_size if ok else None}
print("ACPMUX-CGU-PHASE " + json.dumps(row), flush=True)
if phase == "edit":
    print("ACPMUX-CGU-ROW " + json.dumps(row), flush=True)
PY
}

for u in ${units//,/ }; do
  target="$out/target-$u"
  measure "$u" 0 cold "$target" | tee -a "$rows"
  measure "$u" 0 no-change "$target" | tee -a "$rows"
  for r in $(seq 1 "$rounds"); do
    edited=1
    cp -p "$out/source.rs" "$file"
    printf '\nconst _: [u8; %d] = [0; %d];\n' "$r" "$r" >>"$file"
    measure "$u" "$r" edit "$target" | tee -a "$rows"
  done
  cp -p "$out/source.rs" "$file"; edited=0
  rm -rf -- "$target"
done

python3 -I - "$rows" "$(hostname)" "$(git rev-parse HEAD)" <<'PY'
import json, statistics, sys
rows = [json.loads(l.split(" ", 1)[1]) for l in open(sys.argv[1]) if l.startswith("ACPMUX-CGU-PHASE ")]
summary = {}
print("\n| units | cold s | no-change s | edited median s | bin bytes | stripped bytes |")
print("|---|---|---|---|---|---|")
for u in sorted({r["units"] for r in rows}):
    rs = [r for r in rows if r["units"] == u]
    edits = [r for r in rs if r["phase"] == "edit"]
    cold, no_change = (next(r["seconds"] for r in rs if r["phase"] == phase) for phase in ("cold", "no-change"))
    s = {"seconds": statistics.median(r["seconds"] for r in edits), "cold_s": cold, "no_change_s": no_change,
         "bin_bytes": edits[-1]["bin_bytes"], "stripped_bytes": edits[-1]["stripped_bytes"]}
    summary[u] = s
    print(f"| {u} | {cold} | {no_change} | {s['seconds']} | {s['bin_bytes']} | {s['stripped_bytes']} |")
print("\nACPMUX-CGU " + json.dumps({"host": sys.argv[2], "sha": sys.argv[3], "lto": rows[0]["lto"],
      "incremental": rows[0]["incremental"], "units": summary}), flush=True)
PY
