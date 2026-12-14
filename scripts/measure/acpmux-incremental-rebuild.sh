#!/usr/bin/env bash
# acpmux-incremental-rebuild.sh: how long a one-file edit in each acpmux area takes to rebuild, and which crates it
# recompiles. Leo, 2026-12-08: "separating out acpmux into better places ... we need to investigate and go".
#
# It warms one target directory (a debug `cargo build` of the bin and a `cargo test --lib --no-run` of each area's
# crate), then for each area and round: appends a no-op item that changes the file's bytes (an mtime-only touch can
# be skipped by cargo's fingerprints), times the bin rebuild and the area crate's lib-test rebuild, records the
# crates cargo compiled, takes the edit back and settles both builds (untimed) before the next area.
#
#   scripts/measure/acpmux-incremental-rebuild.sh [rounds=2] [bin_pkg=acpmux] [bin=acpmux] [only=1] [area=PATH[:TEST_PKG] ...]
#
# Areas default to the module roots below. PATH is repo-relative; TEST_PKG defaults to the package that owns PATH
# (the nearest Cargo.toml), so after a module moves to its own crate, pass its new path and the row names the crate.
# only=1 times the named areas alone, not the acpmux defaults: the same harness for another crate's cut
# (cmux-tui-core's, with bin_pkg=cmux-tui bin=cmux-tui).
# On the fleet, one pinned host for before and after:
#   cmux-ci run --class light --measurement --os linux --target-worker HOST --pin-strict --timeout 5400 \
#     --script scripts/measure/acpmux-incremental-rebuild.sh --ref SHA [--arg rounds=3] [--arg hub=PATH ...]
# Prints ACPMUX-REBUILD-MACHINE, one ACPMUX-REBUILD-ROW {json} per timed build, a markdown table and
# ACPMUX-REBUILD {json} with each area's median seconds.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
command -v cargo >/dev/null || { [ -x ./scripts/install-rust-ci.sh ] && ./scripts/install-rust-ci.sh; }
export PATH="$HOME/.cargo/bin:$PATH"
manifest=cmux-tui/Cargo.toml
src=cmux-tui/crates/acpmux/src
rounds=2; bin_pkg=acpmux; bin=acpmux
areas=(base hub server daemon cli)
# Per-area settings as plain variables (path__AREA, test_pkg__AREA): macOS's bash 3.2 has no associative arrays.
setv() { printf -v "$1__$2" '%s' "$3"; }
getv() { local name="$1__$2"; printf '%s' "${!name:-}"; }
setv path base "$src/config.rs"; setv path hub "$src/hub/mod.rs"; setv path server "$src/server/mod.rs"
setv path daemon "$src/daemon.rs"; setv path cli "$src/cli/mod.rs"
# Select explicit areas before parsing the area arguments, independent of argument order.
for arg in "$@"; do
  case "$arg" in
    only=1) areas=() ;;
    only=0) ;;
    only=*) echo "acpmux-incremental-rebuild: only must be 0 or 1" >&2; exit 2 ;;
  esac
done
for arg in "$@"; do
  key="${arg%%=*}"; val="${arg#*=}"
  case "$key" in
    rounds) rounds="$val" ;; bin_pkg) bin_pkg="$val" ;; bin) bin="$val" ;;
    only) ;;

    *)
      [[ "$arg" == *=* ]] || { echo "acpmux-incremental-rebuild: bad argument $arg" >&2; exit 2; }
      [[ " ${areas[*]:-} " == *" $key "* ]] || areas+=("$key")
      setv path "$key" "${val%%:*}"; [[ "$val" == *:* ]] && setv test_pkg "$key" "${val#*:}" ;;
  esac
done
[ -n "${areas[*]:-}" ] || { echo "acpmux-incremental-rebuild: only=1 requires at least one named area" >&2; exit 2; }

owner_pkg() { # the package whose Cargo.toml is nearest above $1
  local d; d="$(dirname "$1")"
  while [ "$d" != . ] && [ "$d" != / ] && [ ! -f "$d/Cargo.toml" ]; do d="$(dirname "$d")"; done
  sed -n '/^\[package\]/,/^\[/{s/^name *= *"\(.*\)"/\1/p;}' "$d/Cargo.toml" | head -n 1
}
# A default file an RFD 0280 cut moved (config.rs into acpmux-base, hub/mod.rs into acpmux-hub) is found at the same
# path under the acpmux-* crate that holds it now, so every cut reports before and after from one unchanged command
# and each row names the crate it rebuilt.
moved() { # the one cmux-tui/crates/acpmux*/src/REL for a default $src/REL that is gone, else $1
  local rel="${1#"$src"/}" match="" candidate
  if [ -f "$1" ] || [ "$rel" = "$1" ]; then printf '%s\n' "$1"; return; fi
  for candidate in cmux-tui/crates/acpmux*/src/"$rel"; do
    [ -f "$candidate" ] || continue
    if [ -n "$match" ]; then
      printf 'acpmux-incremental-rebuild: ambiguous moved file %s (%s, %s); specify its path\n' "$1" "$match" "$candidate" >&2
      return 2
    fi
    match="$candidate"
  done
  printf '%s\n' "${match:-$1}"
}
for a in ${areas[@]+"${areas[@]}"}; do
  f="$(moved "$(getv path "$a")")"; setv path "$a" "$f"
  [ -f "$f" ] || { echo "acpmux-incremental-rebuild: $a: no file $f" >&2; exit 2; }
  [ -n "$(getv test_pkg "$a")" ] || setv test_pkg "$a" "$(owner_pkg "$f")"
  git --literal-pathspecs ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || {
    echo "acpmux-incremental-rebuild: $f is not tracked" >&2; exit 2;
  }
  git --literal-pathspecs diff --quiet -- "$f" && git --literal-pathspecs diff --cached --quiet -- "$f" || {
    echo "acpmux-incremental-rebuild: $f has local changes" >&2; exit 2;
  }
done
all_test_pkgs() { local a; for a in ${areas[@]+"${areas[@]}"}; do getv test_pkg "$a"; echo; done | sort -u; }

out="$(mktemp -d "${TMPDIR:-/tmp}/acpmux-rebuild.XXXXXX")"
edited=""
restore() { [ -n "$edited" ] && git --literal-pathspecs checkout -- "$edited" 2>/dev/null; edited=""; }
trap 'restore; rm -rf -- "$out"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

now() { python3 -c 'import time; print(f"{time.monotonic():.3f}")'; }
bin_build() { cargo build --manifest-path "$manifest" -p "$bin_pkg" --bin "$bin" "$@"; }
test_build() { cargo test --manifest-path "$manifest" -p "$1" --lib --no-run "${@:2}"; }
# timed KIND AREA ROUND CMD...: one build, its seconds and the crates it compiled as a ROW line
timed() {
  local kind=$1 area=$2 round=$3; shift 3
  local log="$out/$area-$round-$kind.log" t0 t1 rc=0
  t0=$(now); "$@" >"$log" 2>&1 || rc=$?; t1=$(now)
  [ "$rc" = 0 ] || { tail -n 30 "$log" >&2; echo "acpmux-incremental-rebuild: $kind build failed ($area)" >&2; exit 1; }
  python3 -I - "$kind" "$area" "$round" "$t0" "$t1" "$log" "$(getv path "$area")" "$(getv test_pkg "$area")" <<'PY'
import json, re, sys
kind, area, rnd, t0, t1, log, path, pkg = sys.argv[1:]
crates = sorted(set(re.findall(r"^\s+Compiling (\S+) ", open(log, errors="replace").read(), re.M)))
print("ACPMUX-REBUILD-ROW " + json.dumps({"area": area, "kind": kind, "round": int(rnd), "file": path,
      "test_pkg": pkg, "seconds": round(float(t1) - float(t0), 2), "compiled": crates}), flush=True)
PY
}

rows="$out/rows"; : >"$rows"
echo "ACPMUX-REBUILD-MACHINE host=$(hostname) $(uname -sm) cpus=$(getconf _NPROCESSORS_ONLN) sha=$(git rev-parse HEAD) rustc=\"$(rustc --version)\" load=\"$(uptime | sed 's/.*load averages*: //')\" RUSTC_WRAPPER=${RUSTC_WRAPPER:-none}"
echo "warm: $bin_pkg --bin $bin and the lib tests of: $(all_test_pkgs | tr '\n' ' ')"
t0=$(now)
bin_build >"$out/warm.log" 2>&1 || { tail -n 40 "$out/warm.log" >&2; exit 1; }
for p in $(all_test_pkgs); do
  test_build "$p" >>"$out/warm.log" 2>&1 || { tail -n 40 "$out/warm.log" >&2; exit 1; }
done
echo "warm: $(python3 -c "print(round($(now) - $t0, 1))") s"

for a in ${areas[@]+"${areas[@]}"}; do
  f="$(getv path "$a")"
  for r in $(seq 1 "$rounds"); do
    edited="$f"
    # A new item each round (a different array length), so every round changes the file's bytes and its hash.
    printf '\nconst _: [u8; %d] = [0; %d];\n' "$r" "$r" >>"$f"
    timed bin "$a" "$r" bin_build | tee -a "$rows"
    timed lib_test "$a" "$r" test_build "$(getv test_pkg "$a")" | tee -a "$rows"
    restore
    bin_build >/dev/null 2>&1; test_build "$(getv test_pkg "$a")" >/dev/null 2>&1
  done
done

python3 -I - "$rows" "$(hostname)" "$(git rev-parse HEAD)" <<'PY'
import json, statistics, sys
rows = [json.loads(l.split(" ", 1)[1]) for l in open(sys.argv[1]) if l.startswith("ACPMUX-REBUILD-ROW ")]
areas = list(dict.fromkeys(r["area"] for r in rows))
summary = {}
print("\n| area | file | test crate | bin rebuild s (median) | lib-test rebuild s (median) | crates compiled (bin) |")
print("|---|---|---|---|---|---|")
for a in areas:
    rs = [r for r in rows if r["area"] == a]
    med = lambda k: round(statistics.median(r["seconds"] for r in rs if r["kind"] == k), 1)
    compiled = sorted({c for r in rs if r["kind"] == "bin" for c in r["compiled"]})
    summary[a] = {"file": rs[0]["file"], "test_pkg": rs[0]["test_pkg"], "bin_s": med("bin"),
                  "lib_test_s": med("lib_test"), "compiled_bin": compiled,
                  "compiled_lib_test": sorted({c for r in rs if r["kind"] == "lib_test" for c in r["compiled"]})}
    print(f"| {a} | `{rs[0]['file']}` | {rs[0]['test_pkg']} | {summary[a]['bin_s']} | {summary[a]['lib_test_s']} | {', '.join(compiled)} |")
print("\nACPMUX-REBUILD " + json.dumps({"host": sys.argv[2], "sha": sys.argv[3], "areas": summary}), flush=True)
PY
