#!/usr/bin/env bash
# What `cargo test -p acpmux --no-run` spends its time on: dependencies, the acpmux lib, the lib's own
# test unit, and the hundreds of integration-test executables (one per tests/*.rs, each compiled and
# linked against acpmux and every dependency). Cold, no-op and after a one-line edit, from cargo's own
# --timings unit data (no wrapper, own target directory). Also the executable count and the target size.
#
# Run: cmux-ci test --setup rust --timeout 7200 --ref SHA -- bash scripts/measure/acpmux-test-build-cost.sh
# Extra cargo --config for an arm: ACPMUX_TBC_CONFIG='profile.dev.debug=0' (repeatable with ';').
set -uo pipefail
root="$(git rev-parse --show-toplevel)"
cd "$root/cmux-tui"
out="${FAST_CHECKS_OUT:-${TMPDIR:-/tmp}/acpmux-tbc}"
mkdir -p "$out"
export CARGO_TARGET_DIR="${ACPMUX_TBC_TARGET:-${TMPDIR:-/tmp}/acpmux-tbc-target}"
export RUSTC_WRAPPER="" CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER="" CARGO_INCREMENTAL=1
cfg=()
IFS=';' read -ra arms <<<"${ACPMUX_TBC_CONFIG:-}"
for c in "${arms[@]}"; do [[ -n "$c" ]] && cfg+=(--config "$c"); done
# ACPMUX_TBC_MERGE=1: the arm where every auto-discovered tests/*.rs is a module of one test
# executable (autotests = false; the [[test]] targets the manifest names stay their own).
if [[ "${ACPMUX_TBC_MERGE:-}" == 1 ]]; then
  python3 - crates/acpmux <<'PY'
import pathlib, re, sys
crate = pathlib.Path(sys.argv[1])
toml = (crate / "Cargo.toml").read_text()
named = set(re.findall(r'^\[\[test\]\]\s*\nname\s*=\s*"([^"]+)"', toml, re.M))
paths = set(re.findall(r'^path\s*=\s*"tests/([^"/]+)\.rs"', toml, re.M))
mods = sorted(p.stem for p in (crate / "tests").glob("*.rs") if p.stem not in named | paths)
root = ['#![recursion_limit = "256"]', "#![allow(unused_attributes, dead_code)]"]
root += [f'#[path = "{m}.rs"]\nmod {m};' for m in mods]
(crate / "tests" / "merged_all.rs").write_text("\n".join(root) + "\n")
toml = re.sub(r'^(\[package\]\n)', r'\1autotests = false\n', toml, count=1, flags=re.M)
toml += '\n[[test]]\nname = "merged_all"\npath = "tests/merged_all.rs"\n'
(crate / "Cargo.toml").write_text(toml)
print(f"TBC merge: {len(mods)} files into tests/merged_all.rs; {len(named)} named targets kept")
PY
fi
echo "TBC host $(uname -sm) cpus $(getconf _NPROCESSORS_ONLN) free $(df -h "${TMPDIR:-/tmp}" | awk 'NR==2{print $4}')"
rustc -vV | sed -n '1p;5p' | sed 's/^/TBC /'
for l in mold wild ld.lld clang; do command -v "$l" >/dev/null && echo "TBC has $l"; done
now() { python3 -c 'import time;print(time.time())'; }
run() {
  local label=$1; shift
  local s; s=$(now)
  cargo "$@" "${cfg[@]}" >"$out/$label.log" 2>&1
  local rc=$?
  python3 -c "print('TBC $label rc=$rc %.1f s' % ($(now)-$s))"
  [[ -f "$CARGO_TARGET_DIR/cargo-timings/cargo-timing.html" ]] && mv "$CARGO_TARGET_DIR/cargo-timings/cargo-timing.html" "$out/$label.html"
  rm -rf "$CARGO_TARGET_DIR/cargo-timings"
  return 0
}
run deps build --locked -p acpmux --lib --timings
run cold test --locked -p acpmux --no-run --timings
run noop test --locked -p acpmux --no-run
edit=crates/acpmux/src/harness_icon_set.rs
cp "$edit" "$out/edit.bak"
printf '\n// acpmux-test-build-cost edit %s\n' "$(date +%s)" >>"$edit"
run edit test --locked -p acpmux --no-run --timings
cp "$out/edit.bak" "$edit"
echo "TBC executables $(find "$CARGO_TARGET_DIR/debug/deps" -maxdepth 1 -type f -perm -u+x ! -name '*.*' | wc -l | tr -d ' ') executables in deps/"
echo "TBC target $(du -sh "$CARGO_TARGET_DIR" | cut -f1)"
python3 - "$out" <<'PY'
import json, re, sys
for name in ("deps", "cold", "edit"):
    try:
        h = open(f"{sys.argv[1]}/{name}.html").read()
    except OSError:
        continue
    m = re.search(r"const UNIT_DATA = (\[.*?\]);", h, re.S)
    if not m:
        continue
    u = json.loads(m.group(1))
    def s(p): return sum(x["duration"] for x in u if p(x)), sum(1 for x in u if p(x))
    tgt = lambda x: x.get("target", "")
    rows = {
        "all": s(lambda x: True),
        "acpmux integration tests": s(lambda x: x["name"] == "acpmux" and '(test "' in tgt(x)),
        "acpmux lib test": s(lambda x: x["name"] == "acpmux" and "(lib test)" in tgt(x)),
        "acpmux lib": s(lambda x: x["name"] == "acpmux" and tgt(x).strip() in ("", "lib")),
        "build scripts": s(lambda x: "build script" in tgt(x)),
        "proc macros": s(lambda x: "proc-macro" in tgt(x) or x.get("mode") == "proc-macro"),
    }
    for k, (d, n) in rows.items():
        print(f"TBC {name} {k}: {n} units, {d:.0f} unit-s")
    codegen = [x for x in u if x.get("rmeta_time") is not None]
    print(f"TBC {name} after-metadata (codegen+link) share of acpmux test units: "
          f"{sum(x['duration']-x['rmeta_time'] for x in u if x['name']=='acpmux' and x.get('rmeta_time') is not None):.0f} unit-s")
    for x in sorted(u, key=lambda x: -x["duration"])[:8]:
        print(f"TBC {name} top {x['name']} {tgt(x).strip()} {x['duration']:.1f}s")
PY
