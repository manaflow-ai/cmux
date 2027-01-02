#!/usr/bin/env bash
# feat-cmux-next checks that had no fleet mode, as a cmux-ci step, so a merge train or an agent
# can run them on a pushed commit (the perf/chrome-parity train-parity table, 2026-10-29):
#   cmux-ci run --class light --script scripts/ci/feat-parity-check.sh --ref SHA --key KEY \
#     --arg MODE [--arg ROOT]
# Each mode runs the workflow's own commands, from the checkout root:
#   rust-workspace ROOT  rust-workspaces.yml's job for ROOT, a `run = true` root of
#                        .github/rust-workspaces.toml: its own toolchain pin (a root with no
#                        rust-toolchain.toml gets cmux-tui's, as setup-cmux-tui-rust makes it the
#                        job's default) and clippy, the
#                        ghostty-next checkout when the root uses ghostty-vt-sys, then
#                        `rust-workspaces.py run ROOT` (clippy --all-targets -D warnings and
#                        cargo test). `rust-workspaces.py plan --base BASE` names the roots a
#                        change reaches. Needs python 3.11 or later (tomllib).
#   sdk-rust             cmux-tui-sdks.yml `packages` (rust): fmt --check, tests, doc tests and
#                        clippy -D warnings of cmux-sdk and cmux-sidebar, cmux-sdk without default
#                        features, rustdoc -D warnings, and the two `cargo package` checks.
#   sdk-msrv             cmux-tui-sdks.yml `rust-msrv`: the public Rust SDK crates and examples
#                        on Rust 1.88 (installed with rustup into the step's RUSTUP_HOME).
#   cef-shim-cpp         cmux-next-shim-cpp.yml: every scripts/cmux-next/test-*-cpp.sh, then the
#                        Chromium Host's C++ tests where the commit has them
#                        (scripts/cmux-next/tests/chromium-host-dispatch.test.sh and
#                        remote-shim-abi.test.sh, on perf/chrome-parity).
#   swift-portable PKG   swift-linux-packages.yml for one package its matrix lists:
#                        `swift build --build-tests`, then `swift test --skip-build --parallel`
#                        when it has Tests, with CMUX_SWIFTPM_TARGET_LINUX=1. Linux only (the
#                        job runs in swift:6.2-noble, with libsqlite3-dev): elsewhere it exits 78.
#   web                  ci-web.yml's web/ checks: bun install --frozen-lockfile, the managed
#                        relay catalog check, typecheck, lint:complexity and the unit tests
#                        (all four shards in one run), with the bun ci-web.yml pins.
#   clippy-changed BASE  cmux-tui-spec.yml `clippy (changed cmux-tui packages)`, required on
#                        feat-cmux-next: changed-package clippy, Cloud host identity tests and the
#                        panic ratchet against BASE (a 40-hex commit).
#   head-check BASE      cmux-next-head-compile.yml's Linux leg (scripts/ci/head_compile.py): every
#                        tracked Cargo.lock matches its manifests (cargo-locks.py check --strict,
#                        BASE for which workspaces a timeout may fail), then `cargo check
#                        --workspace --all-targets --locked --keep-going` of cmux-tui (its tests). It
#                        shares clippy-changed's warm target. Exit 1 for a compile or lock red, 3
#                        when the tools could not be set up (no verdict).
#   react-doctor BASE    cmux-next-react-doctor.yml `React Doctor (changed React projects)`, required
#                        on feat-cmux-next: the gate on the projects BASE..HEAD touches.
#   static-checks BASE   cmux-next-fast-gates.yml `static checks (changed inputs)`: whole-tree static
#                        guards whose inputs BASE..HEAD touches (fast_gate_static_checks.py).
#   compile-rust BASE    cmux-next-fast-gates.yml `compile (changed cmux-tui crates)`: changed-crate
#                        clippy with --lints-on-changed-lines against BASE.
#   land-gates BASE      the step table's land_gate steps BASE..HEAD routes (ci_steps.controller_land_gates:
#                        linux, no tool download, no remote wait), run by `ci/run run --job linux --only`
#                        on HEAD merged into BASE, as pr-pipeline.yml's linux job runs them on a landing
#                        head. Nothing routed: green at once. A merge conflict with BASE is red (GitHub
#                        would refuse the merge too); a setup fault is exit 3 (no verdict).
#   notices              cmux-next-guards.yml rust-notices-tree's "Generate the Rust notices from
#                        this tree (as the nightly does)": generate-third-party-notices.sh
#                        --tui-source tree --write-cargo-trees with CMUX_NOTICES_ALLOW_CARGO=1 (cargo
#                        writes the exact cargo trees). cmux-tui's pinned cargo runs every
#                        `cargo tree --locked` (a Linux fleet runner's rustup has no default
#                        toolchain for a tree with no pin). Its crate cache and trees are in the
#                        step's .build. The caller decides whether the change reaches a notice input
#                        (the job's "Changed notice inputs" step).
# Every step of a mode runs, even after a red one; the summary lists each, and the step exits
# with the first red step's code. Nothing is committed or pushed. Cargo runs only as a fleet
# step: outside one (CMUX_CI_STEP_KEY) the script refuses.
set -euo pipefail
usage() {
  echo "usage: feat-parity-check.sh rust-workspace ROOT | swift-portable PKG | clippy-changed BASE | head-check BASE | react-doctor BASE | static-checks BASE | compile-rust BASE | land-gates BASE | sdk-rust | sdk-msrv | cef-shim-cpp | web | notices" >&2
  exit 2
}
if [[ -z "${CMUX_CI_STEP_KEY:-}" ]]; then
  cat >&2 <<'MSG'
feat-parity-check.sh runs cargo, compilers and tests and runs only as a fleet step:
  cmux-ci run --class light --script scripts/ci/feat-parity-check.sh --ref SHA --key KEY --arg MODE
MSG
  exit 2
fi
mode="${1:-}"
workspace="${2:-}"
case "$mode" in
  rust-workspace | swift-portable | clippy-changed | head-check | react-doctor | static-checks | compile-rust | land-gates)
    [[ $# -eq 2 && "$workspace" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ && "/$workspace/" != *"/../"* && "/$workspace/" != *"/./"* ]] || usage
    ;;
  sdk-rust | sdk-msrv | cef-shim-cpp | web | notices) [[ $# -eq 1 ]] || usage ;;
  *) usage ;;
esac
case "$mode" in
  clippy-changed | head-check | react-doctor | static-checks | compile-rust | land-gates) [[ "$workspace" =~ ^[0-9a-f]{40}$ ]] || usage ;;
  *) ;;
esac
umask 022
root="$(pwd -P)"
msrv=1.88.0

first_rc=0
last_rc=0
step_rows=()
step() { # NAME CMD...: runs CMD, records pass or fail and seconds
  local name="$1" t0 rc=0
  shift
  echo "=== step $name: $*"
  t0=$SECONDS
  "$@" || rc=$?
  last_rc=$rc
  if [[ "$rc" -eq 0 ]]; then
    step_rows+=("$name"$'\t'"pass"$'\t'"$((SECONDS - t0))")
  else
    step_rows+=("$name"$'\t'"FAIL (exit $rc)"$'\t'"$((SECONDS - t0))")
    [[ "$first_rc" -ne 0 ]] || first_rc=$rc
  fi
  return 0
}
finish() {
  local row a b c
  echo
  echo "=== feat-parity-check summary (mode $mode${workspace:+, root $workspace})"
  printf '%-36s %-16s %s\n' step result seconds
  for row in ${step_rows[@]+"${step_rows[@]}"}; do
    IFS=$'\t' read -r a b c < <(printf '%s\n' "$row")
    printf '%-36s %-16s %s\n' "$a" "$b" "$c"
  done
  if [[ "$first_rc" -ne 0 ]]; then
    echo "feat-parity-check: RED (first red step exit $first_rc)"
  else
    echo "feat-parity-check: green"
  fi
  exit "$first_rc"
}
# The pinned toolchain's own cargo first on PATH (as cmux-tui-rust-check.sh does), from DIR.
# Pass component names (default: clippy rustfmt) or "none" when neither clippy nor rustfmt is needed.
use_pinned_cargo() { # DIR [COMPONENT...|none]
  local dir="$1" cargo_bin installed="" comp
  shift
  local need=()
  if [[ "$#" -eq 0 ]]; then
    need=(clippy rustfmt)
  elif [[ "$#" -ne 1 || "$1" != "none" ]]; then
    need=("$@")
  fi
  if [[ "${#need[@]}" -gt 0 ]]; then
    installed="$(cd "$dir" && rustup component list --installed 2>/dev/null || true)"
    local missing=()
    for comp in "${need[@]}"; do
      if ! printf '%s\n' "$installed" | grep -q -E "^${comp}(-|$)"; then
        missing+=("$comp")
      fi
    done
    if [[ "${#missing[@]}" -gt 0 ]]; then
      (cd "$dir" && rustup component add "${missing[@]}") || { echo "error: rustup component add ${missing[*]} failed in $dir" >&2; return 3; }
    fi
  fi
  cargo_bin="$(cd "$dir" && rustup which cargo)" || { echo "error: rustup which cargo failed in $dir" >&2; return 3; }
  PATH="$(dirname "$cargo_bin"):$PATH"
  export PATH
  echo "cargo: $cargo_bin"
}
# Memory-capped Linux slots (cmux-linux 14-24 GiB on 96-thread hosts, blacksmith-8vcpu 32 GiB):
# clippy-driver on acpmux --all-targets peaks past 9.2 GiB by itself (cmux-tui-spec.yml CLIPPY_GIB_PER_JOB=10).
# Uses cargo-mem-jobs.sh (not cargo-mem-env.sh) so RUSTC_WRAPPER stays identical to clippy-base-seed.yml.
cap_clippy_jobs() {
  local s="$root/scripts/ci/cargo-mem-jobs.sh" jobs
  [[ -z "${CARGO_BUILD_JOBS:-}" && -f "$s" ]] || return 0
  jobs="$(bash "$s" --gib-per-job "${CLIPPY_GIB_PER_JOB:-10}" 2>/dev/null || true)"
  [[ -z "$jobs" ]] || { export CARGO_BUILD_JOBS="$jobs"; echo "CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS"; }
}
# Match cmux-tui-clippy-seed.yml and cmux-next-fast-gates.yml: Cargo fingerprints registry crates
# by their absolute $CARGO_HOME path, so clippy-base-seed.sh restore skips the seed whenever
# CARGO_HOME differs from the seed's cargo-home. Prepare the seed's CARGO_HOME before restoring.
prepare_clippy_seed_cargo_home() {
  local have="${CARGO_HOME:-$HOME/.cargo}" want name tmp mode
  if ! want="$(bash "$root/scripts/ci/clippy-base-seed.sh" cargo-home-prepare)" || [[ -z "$want" ]]; then
    echo "clippy seed cargo-home: keeping $have (seed will be skipped)"
    return 0
  fi
  # Never symlink into a per-user $have (e.g. 0700 /home/runner/.cargo) and never copy with raw 0600 perms:
  # another UID on the same host (cmux-step vs runner) would hit Permission denied (os error 13) in cargo.
  for name in config.toml config credentials.toml; do
    if [[ -f "$have/$name" && -r "$have/$name" && ! -e "$want/$name" && ! -L "$want/$name" ]]; then
      mode=0664
      [[ "$name" == credentials.toml ]] && mode=0640
      tmp="$(mktemp "$want/.${name}.XXXXXX" 2>/dev/null)" || tmp=""
      if [[ -n "$tmp" ]]; then
        if cat "$have/$name" > "$tmp" 2>/dev/null && chmod "$mode" "$tmp" 2>/dev/null; then
          ln "$tmp" "$want/$name" 2>/dev/null || [[ -r "$want/$name" ]] || mv -f "$tmp" "$want/$name" 2>/dev/null || true
        fi
        rm -f "$tmp" 2>/dev/null || true
      fi
    fi
  done
  for name in config.toml config credentials.toml; do
    if [[ ( -e "$want/$name" || -L "$want/$name" ) && ! -r "$want/$name" ]]; then
      echo "clippy seed cargo-home: $want/$name is not readable; keeping $have (seed will be skipped)"
      return 0
    fi
  done
  export CARGO_HOME="$want"
  echo "CARGO_HOME=$want (was $have)"
}
# Puts the cargo rustup selects in ROOT first on PATH, for the rest of the step.
use_root_cargo() { # ROOT
  local cargo_bin
  cargo_bin="$(cd "$root/$1" && rustup which cargo)" || { echo "error: rustup which cargo failed in $1" >&2; return 3; }
  PATH="$(dirname "$cargo_bin"):$PATH"
  export PATH
  echo "cargo: $cargo_bin"
}
# As cmux-tui-rust-check.sh: a synced copy without the gitlink uses the files present;
# otherwise the commit's gitlink, with init-submodule.sh's retries.
ghostty_next() {
  if [[ -z "$(git -C "$root" submodule status ghostty-next 2>/dev/null || true)" && -f "$root/ghostty-next/build.zig" ]]; then
    echo "ghostty-next: no gitlink in this tree (a synced copy); using the files present"
    return 0
  fi
  (cd "$root" && bash scripts/ci/init-submodule.sh ghostty-next)
}
# The root's toolchain: nothing when a rust-toolchain(.toml) applies from ROOT up, else
# cmux-tui's channel (setup-cmux-tui-rust makes it the job's default).
root_toolchain() { # ROOT
  local dir="$root/$1"
  while :; do
    if [[ -f "$dir/rust-toolchain.toml" || -f "$dir/rust-toolchain" ]]; then
      return 0
    fi
    [[ "$dir" != "$root" ]] || break
    dir="$(dirname "$dir")"
  done
  python3 -I -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["toolchain"]["channel"])' "$root/cmux-tui/rust-toolchain.toml"
}

# Cargo's job count from the slot's memory, and the giant rustc (acpmux, cmux_tui, cmux_tui_core) one at a time
# (scripts/ci/cargo-mem-env.sh; a caller's CARGO_BUILD_JOBS wins; nothing changes where every core fits). Every
# mode that builds Rust (rust-workspace, sdk-rust, sdk-msrv, clippy-changed, head-check) sets it before its first cargo.
# Before, cargo ran one job per CPU on whatever Linux runner the step landed on: cmux#74280's clippy-changed step
# ran in an 8-CPU container slot under a 24 GiB memory cap, compiled acpmux, cmux-tui and their test targets side by
# side, and the kernel SIGKILLed clippy-driver on `acpmux (lib test)` (2026-12-04): a red with no code reason.
cargo_mem_cap() {
  [[ -f "$root/scripts/ci/cargo-mem-env.sh" ]] || return 0
  # shellcheck source=scripts/ci/cargo-mem-env.sh
  source "$root/scripts/ci/cargo-mem-env.sh"
}
# Surgically remove poisoned kache preserved build-script cache entries inside TARGET_DIR.
# When a warm Cargo slot (or a restored seed/delta) keeps a kache-wrapped build-script binary whose
# preserved real binary beside it is missing or invalid, kache exits 101 with:
#   kache: the preserved build script beside <TARGET>/<profile>/build/<crate>-<hash>/build-script-* is missing or invalid; run 'cargo clean'
# Deleting only each referenced <profile>/build/<crate>-<hash> directory and its matching
# <profile>/.fingerprint/<crate>-<hex> entries forces Cargo to recompile and re-run only those build
# scripts while keeping the rest of the warm target intact. Strictly confined to TARGET_DIR.
# Returns 0 iff at least one entry inside TARGET_DIR was removed.
heal_kache_preserved_build_scripts() { # LOG TARGET_DIR
  local log="$1" target_dir="${2:-${CARGO_TARGET_DIR:-}}"
  [[ -n "$target_dir" && -d "$target_dir" && -f "$log" ]] || return 1
  grep -Fq "kache: the preserved build script beside " "$log" || return 1
  python3 -I - "$log" "$target_dir" <<'PY'
import re
import shutil
import sys
from pathlib import Path

log_path, target_arg = Path(sys.argv[1]), Path(sys.argv[2])
try:
    target_root = target_arg.resolve(strict=True)
except OSError:
    sys.exit(1)
if not target_root.is_dir():
    sys.exit(1)

text = log_path.read_text(encoding="utf-8", errors="replace")
pattern = re.compile(r"kache:\s+the preserved build script beside\s+(.+?)\s+is missing or invalid")
script_re = re.compile(r"^build-script-[A-Za-z0-9_.-]+$")
entry_re = re.compile(r"^(?P<crate>[A-Za-z0-9_.-]+)-(?P<hash>[0-9a-f]{8,})$")

seen_paths: set[str] = set()
removed: list[str] = []

for match in pattern.finditer(text):
    raw = match.group(1).strip().strip("\"'`")
    if not raw or raw in seen_paths:
        continue
    seen_paths.add(raw)

    script_path = Path(raw)
    if not script_path.is_absolute() or not script_re.fullmatch(script_path.name):
        continue

    build_dir = script_path.parent
    build_entry = build_dir.name
    entry_match = entry_re.fullmatch(build_entry)
    if not entry_match:
        continue
    crate_name = entry_match.group("crate")

    build_parent = build_dir.parent
    profile_raw = build_parent.parent
    if build_dir.is_symlink() or build_parent.is_symlink() or profile_raw.is_symlink():
        continue
    try:
        build_parent_real = build_parent.resolve(strict=True)
        rel_parent = build_parent_real.relative_to(target_root)
    except (OSError, ValueError):
        continue
    # Cargo layout: <profile>/build or <triple>/<profile>/build inside TARGET_DIR.
    if len(rel_parent.parts) not in (2, 3) or rel_parent.parts[-1] != "build":
        continue

    profile_dir = build_parent_real.parent
    try:
        rel_profile = profile_dir.relative_to(target_root)
    except ValueError:
        continue
    if not rel_profile.parts:
        continue

    # Ensure no path component between target_root and build_parent is a symlink escaping target_root.
    cur = target_root
    escaped = False
    for part in rel_parent.parts:
        cur = cur / part
        if cur.is_symlink():
            escaped = True
            break
    if escaped:
        continue

    candidate_build = build_parent_real / build_entry
    if candidate_build.is_symlink():
        continue
    if candidate_build.is_dir():
        shutil.rmtree(candidate_build)
        removed.append(candidate_build.relative_to(target_root).as_posix())
    elif candidate_build.exists():
        candidate_build.unlink(missing_ok=True)
        removed.append(candidate_build.relative_to(target_root).as_posix())

    fp_root = profile_dir / ".fingerprint"
    if fp_root.is_dir() and not fp_root.is_symlink():
        fp_re = re.compile(rf"^{re.escape(crate_name)}-[0-9a-f]{{8,}}$")
        for fp_entry in sorted(fp_root.iterdir(), key=lambda p: p.name):
            if fp_entry.name != build_entry and not fp_re.fullmatch(fp_entry.name):
                continue
            rel_fp = fp_entry.relative_to(target_root).as_posix()
            if fp_entry.is_symlink() or not fp_entry.is_dir():
                fp_entry.unlink(missing_ok=True)
            else:
                shutil.rmtree(fp_entry)
            removed.append(rel_fp)

if not removed:
    sys.exit(1)

print(
    f"kache self-heal: removed poisoned build-script cache entries in {target_root}: {', '.join(removed)}",
    file=sys.stderr,
)
sys.exit(0)
PY
}

# Run a Cargo command; on a poisoned kache preserved build script inside CARGO_TARGET_DIR,
# surgically heal the affected crate build-script + fingerprint entries and retry once.
cargo_kache_heal_run() {
  local log rc=0
  log="$(mktemp "${TMPDIR:-/tmp}/feat-parity-cargo.XXXXXX")"
  "$@" 2>&1 | tee "$log" || rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]] && heal_kache_preserved_build_scripts "$log" "${CARGO_TARGET_DIR:-}"; then
    echo "::notice title=kache build-script self-heal::removed poisoned kache build-script cache entries under $CARGO_TARGET_DIR; retrying once"
    rc=0
    "$@" || rc=$?
  fi
  rm -f -- "$log"
  return "$rc"
}

# clippy_changed_run ARGS...: cmux-tui-clippy-changed.py ARGS.
# Keeps .cmux-clippy-workspace-seed / .cmux-clippy-workspace-scope alive across a -jN -> -j1 retry
# (CMUX_CLIPPY_SEED_MARKER_KEEP=1), then removes it on exit or signal. Matches kills only via exit 137 or the
# anchored ::error title=cmux-tui ...::the compiler was killed line so ordinary lint text cannot masquerade as a
# kill. At -j1, cmux-tui-clippy-changed.py shards a lone SIGKILLed acpmux (lib test) by ACPMUX_TEST_SHARD.
# Killed even at -j1 is no verdict (exit 3): a setup fault the controller retries instead of caching as red.
# Keep the workspace-hack seed marker present whenever cmux-workspace-hack exists in the workspace
# and either the target dir already holds a build (a reused warm slot, where clippy-base-seed.sh
# skips restoring) or kache is active (RUSTC_WRAPPER=*kache*). Without .cmux-clippy-workspace-seed,
# cmux-tui-clippy-changed.py drops `-p cmux-workspace-hack` and disables split_targets: Cargo
# resolves a narrower per-PR dependency feature set, invalidating reused warm-slot deps, missing
# fill-kache.py's `--workspace` remote clippy keys (0 hits / 233 misses in 31068b0e, 737s), and
# checking `--all-targets` on every untouched dependent crate. When cmux-workspace-hack exists,
# seeded_scope never expands to `--workspace` — it only appends `-p cmux-workspace-hack`.
ensure_clippy_workspace_hack_marker() {
  [[ -n "${CARGO_TARGET_DIR:-}" && -f "$root/cmux-tui/crates/cmux-workspace-hack/Cargo.toml" ]] || return 0
  if [[ -f "$CARGO_TARGET_DIR/.cmux-clippy-workspace-seed" ]]; then
    return 0
  fi
  if [[ "${RUSTC_WRAPPER:-}" == *kache* ]] || [[ -d "$CARGO_TARGET_DIR" && -n "$(ls -A "$CARGO_TARGET_DIR" 2>/dev/null)" ]]; then
    mkdir -p "$CARGO_TARGET_DIR"
    printf 'workspace-hack\n' > "$CARGO_TARGET_DIR/.cmux-clippy-workspace-seed"
  fi
}
_clippy_run_log=""
_clippy_run_marker=""
clippy_changed_run() {
  local rc=0 is_ratchet=0 kill_prefix="::error title=cmux-tui clippy::the compiler was killed" arg
  for arg in "$@"; do
    if [[ "$arg" == --panic-ratchet ]]; then
      is_ratchet=1
      kill_prefix="::error title=cmux-tui panic ratchet::the compiler was killed"
      break
    fi
  done
  _clippy_run_marker=""
  if [[ -n "${CARGO_TARGET_DIR:-}" ]]; then
    if [[ "$is_ratchet" -eq 1 ]]; then
      _clippy_run_marker="$CARGO_TARGET_DIR/.cmux-clippy-workspace-scope"
    else
      _clippy_run_marker="$CARGO_TARGET_DIR/.cmux-clippy-workspace-seed"
    fi
  fi
  _clippy_run_log="$(mktemp)"
  trap 'unset CMUX_CLIPPY_SEED_MARKER_KEEP; [[ -z "${_clippy_run_marker:-}" ]] || rm -f -- "$_clippy_run_marker"; rm -f -- "${_clippy_run_log:-}"' EXIT
  trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
  export CMUX_CLIPPY_SEED_MARKER_KEEP=1
  python3 "$tools/cmux-tui-clippy-changed.py" "$@" 2>&1 | tee "$_clippy_run_log" || rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]] && heal_kache_preserved_build_scripts "$_clippy_run_log" "${CARGO_TARGET_DIR:-}"; then
    echo "::notice title=cmux-tui clippy::removed poisoned kache build-script cache entries under $CARGO_TARGET_DIR; retrying once"
    if [[ "$is_ratchet" -eq 0 && -n "${CMUX_CLIPPY_BASE_RED_FILE:-}" ]]; then rm -f -- "$CMUX_CLIPPY_BASE_RED_FILE"; fi
    rc=0
    python3 "$tools/cmux-tui-clippy-changed.py" "$@" 2>&1 | tee "$_clippy_run_log" || rc=${PIPESTATUS[0]}
  fi
  if [[ "$rc" -ne 0 && "${CARGO_BUILD_JOBS:-0}" != 1 ]] && { [[ "$rc" -eq 137 ]] || grep -Fq "$kill_prefix" "$_clippy_run_log"; }; then
    echo "::notice title=cmux-tui clippy::a clippy-driver was killed at -j${CARGO_BUILD_JOBS:-cores} (memory); running the rest at -j1"
    if [[ "$is_ratchet" -eq 0 && -n "${CMUX_CLIPPY_BASE_RED_FILE:-}" ]]; then rm -f -- "$CMUX_CLIPPY_BASE_RED_FILE"; fi
    clippy_stay_serial=1
    rc=0
    CARGO_BUILD_JOBS=1 python3 "$tools/cmux-tui-clippy-changed.py" "$@" 2>&1 | tee "$_clippy_run_log" || rc=${PIPESTATUS[0]}
  fi
  if grep -Fq "retrying its lib tests by ACPMUX_TEST_SHARD" "$_clippy_run_log"; then
    clippy_stay_serial=1
  fi
  if [[ "$rc" -ne 0 ]] && { [[ "$rc" -eq 137 ]] || grep -Fq "$kill_prefix" "$_clippy_run_log"; }; then
    echo "::error title=cmux-tui clippy::the compiler was killed at -j1 too: this runner has too little memory for the build; no verdict (exit 3), the step is retried"
    rc=3
  fi
  if [[ "$is_ratchet" -eq 0 && "${CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT:-0}" == 1 && "$rc" -ne 3 && -n "${tools:-}" ]]; then
    grep -F "cmux-tui-clippy-changed: changed-lines-verdict: " "$_clippy_run_log" | tail -n 1 > "$tools/changed-lines-verdict" || true
  fi
  unset CMUX_CLIPPY_SEED_MARKER_KEEP
  [[ -z "$_clippy_run_marker" ]] || rm -f -- "$_clippy_run_marker"
  rm -f -- "$_clippy_run_log"
  _clippy_run_marker=""
  _clippy_run_log=""
  trap - EXIT TERM INT HUP
  return "$rc"
}

if [[ "$mode" == rust-workspace ]]; then
  python3 -c 'import sys, tomllib' 2>/dev/null || { echo "error: rust-workspace needs python 3.11 or later (tomllib) as python3" >&2; exit 3; }
  # Every `run = true` root, with what its job needs (no --base plans every one).
  plan="$(python3 .github/scripts/rust-workspaces.py plan)" || { echo "error: rust-workspaces.py plan failed" >&2; exit 3; }
  needs="$(python3 -I -c '
import json, sys
jobs = {j["root"]: j for j in json.loads(sys.argv[1])}
j = jobs.get(sys.argv[2])
if j is None:
    raise SystemExit(1)
print(("1" if j.get("ghostty") else "0") + "\t" + (j.get("apt") or ""))
' "$plan" "$workspace")" || { echo "error: $workspace is not a run = true root of .github/rust-workspaces.toml" >&2; exit 2; }
  IFS=$'\t' read -r uses_ghostty apt < <(printf '%s\n' "$needs")
  rw_prism_state="$(mktemp -t rust-workspace-prism-state.XXXXXX)"
  if [[ -f "$root/scripts/ci/cargo_test_verdict.py" ]] \
      && python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-check \
        --repo "$root" --mode rust-workspace --extra "$workspace" \
        --state "$rw_prism_state"; then
    step_rows+=("clippy and tests ($workspace)"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$rw_prism_state"
    finish
  fi
  # Its own target dir per root, inside the checkout: a warm slot keeps .build between steps.
  CARGO_TARGET_DIR="$root/.build/rust-workspace-target/${workspace//\//__}"
  export CARGO_TARGET_DIR
  if [[ -n "$apt" ]]; then
    if [[ "$(uname -s)" == Linux ]] && command -v apt-get >/dev/null && sudo -n true 2>/dev/null; then
      # shellcheck disable=SC2086 # the entry's apt list is space-separated package names
      step "apt $apt" sh -c 'sudo -n apt-get update && sudo -n apt-get install -y "$@"' _ $apt
    else
      step "apt $apt" sh -c 'echo "error: this host cannot install the apt packages $1" >&2; exit 3' _ "$apt"
    fi
  fi
  if [[ "$uses_ghostty" == 1 ]]; then
    export GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC=""
    step "ghostty-next" ghostty_next
  fi
  fallback="$(root_toolchain "$workspace")" || { echo "error: cannot read cmux-tui/rust-toolchain.toml" >&2; exit 3; }
  if [[ -n "$fallback" ]]; then
    echo "toolchain: $workspace has no rust-toolchain.toml; using cmux-tui's $fallback"
    export RUSTUP_TOOLCHAIN="$fallback"
    step "toolchain" bash -c 'rustup toolchain install "$2" --profile minimal --component clippy --component rustfmt && cd "$1" && cargo --version' _ "$workspace" "$fallback"
  else
    step "toolchain" bash -c 'cd "$1" && rustup toolchain install && rustup component add clippy && cargo --version' _ "$workspace"
  fi
  # The toolchain's own cargo first on PATH (its bin dir holds cargo-clippy and cargo-fmt): the
  # cargo on a fleet step's PATH is not always the rustup proxy, and then `cargo clippy` finds no
  # cargo-clippy (2026-10-29, step dbb2c454 on cmux8s). rustup picks the root's pin, or
  # RUSTUP_TOOLCHAIN for an unpinned root, from the root's folder.
  step "toolchain cargo" use_root_cargo "$workspace"
  cargo_mem_cap
  step "clippy and tests" cargo_kache_heal_run python3 .github/scripts/rust-workspaces.py run "$workspace"
  if [[ "$first_rc" -eq 0 && -s "$rw_prism_state" && -f "$root/scripts/ci/cargo_test_verdict.py" ]]; then
    python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-record --repo "$root" --state "$rw_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$rw_prism_state"
  finish
fi

if [[ "$mode" == sdk-rust ]]; then
  sdk_prism_state="$(mktemp -t sdk-rust-prism-state.XXXXXX)"
  if [[ -f "$root/scripts/ci/cargo_test_verdict.py" ]] \
      && python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-check \
        --repo "$root" --mode sdk-rust --state "$sdk_prism_state"; then
    step_rows+=("sdk-rust"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$sdk_prism_state"
    finish
  fi
  export CARGO_TARGET_DIR="$root/.build/cmux-tui-rust-target"
  step "pinned cargo" use_pinned_cargo "$root/cmux-tui"
  cargo_mem_cap
  cd "$root/cmux-tui"
  step "fmt" cargo fmt -p cmux-sdk -p cmux-sidebar -- --check
  step "test" cargo test -p cmux-sdk -p cmux-sidebar --all-targets --locked
  step "doc tests" cargo test -p cmux-sdk -p cmux-sidebar --doc --locked
  step "clippy" cargo clippy -p cmux-sdk -p cmux-sidebar --all-targets --locked -- -D warnings
  # Embedders such as Chromium build without sha2 (socket-path-hash).
  step "test no-default-features" cargo test -p cmux-sdk --all-targets --locked --no-default-features
  step "clippy no-default-features" cargo clippy -p cmux-sdk --all-targets --locked --no-default-features -- -D warnings
  step "rustdoc" env RUSTDOCFLAGS="-D warnings" cargo doc -p cmux-sdk -p cmux-sidebar --locked --no-deps
  step "package cmux-sdk" cargo package -p cmux-sdk --locked
  step "package cmux-sidebar (list)" cargo package -p cmux-sidebar --locked --list
  if [[ "$first_rc" -eq 0 && -s "$sdk_prism_state" && -f "$root/scripts/ci/cargo_test_verdict.py" ]]; then
    python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-record --repo "$root" --state "$sdk_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$sdk_prism_state"
  finish
fi

if [[ "$mode" == sdk-msrv ]]; then
  msrv_prism_state="$(mktemp -t sdk-msrv-prism-state.XXXXXX)"
  if [[ -f "$root/scripts/ci/cargo_test_verdict.py" ]] \
      && python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-check \
        --repo "$root" --mode sdk-msrv --state "$msrv_prism_state"; then
    step_rows+=("sdk-msrv"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$msrv_prism_state"
    finish
  fi
  export CARGO_TARGET_DIR="$root/.build/sdk-msrv-target"
  step "rust $msrv" rustup toolchain install "$msrv" --profile minimal --component clippy --component rustfmt
  cargo_mem_cap
  b="$root/cmux-tui/bindings"
  step "fmt rust" rustup run "$msrv" cargo fmt --manifest-path "$b/rust/Cargo.toml" -- --check
  step "test rust" rustup run "$msrv" cargo test --manifest-path "$b/rust/Cargo.toml" --locked
  step "test rust-sidebar" rustup run "$msrv" cargo test --manifest-path "$b/rust-sidebar/Cargo.toml" --locked
  step "test rust-agent-screen-detection" rustup run "$msrv" cargo test --manifest-path "$b/examples/rust-agent-screen-detection/Cargo.toml" --locked
  step "clippy rust-agent-dashboard" rustup run "$msrv" cargo clippy --manifest-path "$b/examples/rust-agent-dashboard/Cargo.toml" --locked --all-targets -- -D warnings
  step "clippy rust-sidebar-monitor" rustup run "$msrv" cargo clippy --manifest-path "$b/examples/rust-sidebar-monitor/Cargo.toml" --locked --all-targets -- -D warnings
  if [[ "$first_rc" -eq 0 && -s "$msrv_prism_state" && -f "$root/scripts/ci/cargo_test_verdict.py" ]]; then
    python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-record --repo "$root" --state "$msrv_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$msrv_prism_state"
  finish
fi

if [[ "$mode" == cef-shim-cpp ]]; then
  shopt -s nullglob
  tests=("$root"/scripts/cmux-next/test-*-cpp.sh)
  shopt -u nullglob
  [[ "${#tests[@]}" -gt 0 ]] || { echo "error: no scripts/cmux-next/test-*-cpp.sh at this commit" >&2; exit 2; }
  cef_prism_state="$(mktemp -t cef-shim-cpp-prism-state.XXXXXX)"
  if [[ -f "$root/scripts/ci/cargo_test_verdict.py" ]] \
      && python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-check \
        --repo "$root" --mode cef-shim-cpp --state "$cef_prism_state"; then
    step_rows+=("cef-shim-cpp"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$cef_prism_state"
    finish
  fi
  for t in "${tests[@]}"; do
    step "$(basename "$t" .sh)" "$t"
  done
  # The Chromium Host's dispatcher and remote shim ABI (C++ and the generated wire cases, no
  # AppKit), where this commit has them.
  for t in chromium-host-dispatch remote-shim-abi; do
    f="$root/scripts/cmux-next/tests/$t.test.sh"
    if [[ -f "$f" ]]; then
      step "$t.test" bash "$f"
    else
      echo "cef-shim-cpp: no scripts/cmux-next/tests/$t.test.sh at this commit"
    fi
  done
  if [[ "$first_rc" -eq 0 && -s "$cef_prism_state" && -f "$root/scripts/ci/cargo_test_verdict.py" ]]; then
    python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-record --repo "$root" --state "$cef_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$cef_prism_state"
  finish
fi

if [[ "$mode" == notices ]]; then
  notices_prism_state="$(mktemp -t notices-prism-state.XXXXXX)"
  if [[ -f "$root/scripts/ci/cargo_test_verdict.py" ]] \
      && python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-check \
        --repo "$root" --mode notices --state "$notices_prism_state"; then
    step_rows+=("notices from the tree"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$notices_prism_state"
    finish
  fi
  # The crate cache stays in .build (a warm slot keeps it between steps); the trees are written fresh.
  notices_dir="$root/.build/notices"
  rm -rf "$notices_dir/cargo-trees"
  mkdir -p "$notices_dir"
  step "pinned cargo" use_pinned_cargo "$root/cmux-tui" none
  step "notices from the tree" env CMUX_NOTICES_ALLOW_CARGO=1 CMUX_NOTICES_CACHE="$notices_dir/cache" \
    ./scripts/cmux-next/generate-third-party-notices.sh --tui-source tree \
    --cargo-trees "$notices_dir/cargo-trees" --write-cargo-trees
  if [[ "$first_rc" -eq 0 && -s "$notices_prism_state" && -f "$root/scripts/ci/cargo_test_verdict.py" ]]; then
    python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-record --repo "$root" --state "$notices_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$notices_prism_state"
  finish
fi

if [[ "$mode" == swift-portable ]]; then
  pkg="$workspace"
  # The packages of swift-linux-packages.yml's portable matrix groups (`packages:` lines and `>-` blocks).
  python3 -I - "$root/.github/workflows/swift-linux-packages.yml" "$pkg" <<'PY' || { echo "error: $pkg is not a package of swift-linux-packages.yml's matrix" >&2; exit 2; }
import re, sys
# A repo-relative package path: Packages/... or vendor/..., never absolute or with a .. part.
PATH = r"(?!/)(?!.*(?:^|/)\.\.(?:/|$))[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)+"
listed, block = set(), None
for line in open(sys.argv[1], encoding="utf-8"):
    indent = len(line) - len(line.lstrip())
    if re.match(r"\s*packages:\s*>-\s*$", line):
        block = indent
        continue
    one = re.fullmatch(r"\s*packages:\s*(" + PATH + r")\s*", line)
    if one:
        listed.add(one.group(1))
        continue
    if block is not None:
        if line.strip() and indent > block and re.fullmatch(PATH, line.strip()):
            listed.add(line.strip())
            continue
        block = None
raise SystemExit(0 if sys.argv[2] in listed else 1)
PY
  if [[ "$(uname -s)" != Linux ]]; then
    echo "error: swift-portable checks Linux portability and runs only on Linux, not $(uname -s)" >&2
    exit 78
  fi
  export CMUX_SWIFTPM_TARGET_LINUX=1
  sp_prism_state=""
  sp_prism_hit=0
  sp_prism_filter="swift-portable-linux:CMUX_SWIFTPM_TARGET_LINUX=1"
  if [[ -f "$root/scripts/ci/reuse_package_results.py" ]]; then
    sp_prism_state="$(mktemp -t swift-portable-prism-state.XXXXXX)"
    sp_prism_hits="$(mktemp -t swift-portable-prism-hits.XXXXXX)"
    python3 -I "$root/scripts/ci/reuse_package_results.py" \
      --suite-check --repo "$root" --package "$pkg" \
      --state "$sp_prism_state" --hits-out "$sp_prism_hits" \
      --overlay-scope swift-portable \
      --filter "$sp_prism_filter" >/dev/null 2>&1 || true
    if [[ -s "$sp_prism_hits" ]] && grep -qxF -- "$sp_prism_filter" "$sp_prism_hits"; then
      sp_prism_hit=1
    fi
    rm -f "$sp_prism_hits"
  fi
  if [[ "$sp_prism_hit" -eq 1 ]]; then
    step_rows+=("swift build+test $pkg"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$sp_prism_state"
    finish
  fi
  step "swift build $pkg" swift build --package-path "$pkg" --build-tests
  if [[ "$first_rc" -eq 0 && -d "$pkg/Tests" ]]; then
    step "swift test $pkg" swift test --package-path "$pkg" --skip-build --parallel
  fi
  if [[ "$first_rc" -eq 0 && -n "$sp_prism_state" && -s "$sp_prism_state" && -f "$root/scripts/ci/reuse_package_results.py" ]]; then
    python3 -I "$root/scripts/ci/reuse_package_results.py" \
      --suite-record "$sp_prism_filter" --repo "$root" --state "$sp_prism_state" >/dev/null 2>&1 || true
  fi
  [[ -z "$sp_prism_state" ]] || rm -f "$sp_prism_state"
  finish
fi

# The two checks feat-cmux-next's ruleset requires, as fleet steps on our own Linux pool (Leo,
# 2026-11-19: "200 minutes to queue for what? Nobody normal waits 200
# minutes median." and "Stop making stupid labels"). Each takes BASE, the commit the
# change is compared with (the pull request's base tip; its merge base with HEAD when the
# checkout can reach it), and runs its workflow job's own commands.
# Fetch REF from REMOTE into $root, advertising NEGOTIATION_TIP (when non-empty and present locally)
# so alternates-backed checkouts with no local branch refs send an exact `have` and receive only the
# incremental delta instead of a deep packfile. Retries without --negotiation-tip only if git rejects
# the flag itself.
_git_fetch_negotiated() { # REMOTE REF NEGOTIATION_TIP [EXTRA_FETCH_ARGS...]
  local remote="$1" ref="$2" tip="$3" err
  shift 3
  local -a extra=("$@") tip_args=() ref_args=()
  [[ -z "$ref" ]] || ref_args=("$ref")
  if [[ -n "$tip" ]] && git -C "$root" cat-file -e "$tip^{commit}" 2>/dev/null; then
    tip_args=(--negotiation-tip="$tip")
  fi
  if (( ${#tip_args[@]} > 0 )); then
    if err="$(git -C "$root" fetch --no-recurse-submodules --quiet --no-tags         "${tip_args[@]}" ${extra[@]+"${extra[@]}"} "$remote" ${ref_args[@]+"${ref_args[@]}"} 2>&1)"; then
      return 0
    fi
    if [[ "$err" != *"unknown option"* && "$err" != *"unrecognized"* ]]; then
      return 1
    fi
  fi
  git -C "$root" fetch --no-recurse-submodules --quiet --no-tags     ${extra[@]+"${extra[@]}"} "$remote" ${ref_args[@]+"${ref_args[@]}"}
}
parity_remote() {
  local remote
  remote="$(git -C "$root" remote get-url origin 2>/dev/null || true)"
  if [[ -z "$remote" ]]; then
    remote="${CMUX_CI_STEP_GIT_BASE:-https://github.com}"
    [[ "$remote" == */cmux || "$remote" == */cmux.git ]] || remote="${remote%/}/manaflow-ai/cmux.git"
  fi
  printf '%s\n' "$remote"
}
has_unobstructed_merge_base() { # BASE HEAD: 0 when BASE and HEAD share a merge base with no shallow cut above it
  local bases shallow_file n_bases
  bases="$(git -C "$root" merge-base --all "$1" "$2" 2>/dev/null)" || return 1
  [[ -n "$bases" ]] || return 1
  shallow_file="$(git -C "$root" rev-parse --path-format=absolute --git-path shallow 2>/dev/null || true)"
  [[ -n "$shallow_file" && -s "$shallow_file" ]] || return 0
  # grep -c reads to the end: with -q it leaves at a cut, git dies of SIGPIPE, and pipefail reads that as no cut.
  n_bases="$(printf '%s\n' "$bases" | wc -l | tr -d ' ')"
  if [[ "$n_bases" -eq 1 ]]; then
    [[ "$(git -C "$root" rev-list "$1" "$2" --not "$bases" 2>/dev/null | grep -cFxf "$shallow_file")" == 0 ]]
  else
    [[ "$(git -C "$root" rev-list "$1" "$2" 2>/dev/null | grep -cFxf "$shallow_file")" == 0 ]]
  fi
}
deepen_merge_base() { # REMOTE BASE HEAD: progressively deepen shallow $root until BASE and HEAD meet
  local remote="$1" base="$2" head="$3" flag
  has_unobstructed_merge_base "$base" "$head" && return 0
  [[ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" == true ]] || {
    git -C "$root" merge-base "$base" "$head" >/dev/null 2>&1
    return $?
  }
  for flag in --deepen=200 --deepen=1000 --unshallow; do
    [[ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" == true ]] || break
    # Deepen both sides together first; if the remote lacks one SHA (e.g. a local-only commit or a server
    # refusing arbitrary SHAs), fall back to deepening base (or base branch) and head individually.
    if ! git -C "$root" fetch --no-recurse-submodules --quiet --no-tags "$flag" "$remote" "$base" "$head" 2>/dev/null; then
      git -C "$root" fetch --no-recurse-submodules --quiet --no-tags "$flag" "$remote" "$base" 2>/dev/null ||
        git -C "$root" fetch --no-recurse-submodules --quiet --no-tags "$flag" "$remote" "refs/heads/$requiredChecksBranch" 2>/dev/null || true
      if [[ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" == true ]]; then
        git -C "$root" fetch --no-recurse-submodules --quiet --no-tags "$flag" "$remote" "$head" 2>/dev/null || true
      fi
    fi
    has_unobstructed_merge_base "$base" "$head" && return 0
  done
  git -C "$root" merge-base "$base" "$head" >/dev/null 2>&1
}
required_base() { # BASE: fetch it when the checkout lacks it, then print the merge base (or BASE)
  local base="$1" shallow=false remote head merged
  [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]] && shallow=true
  # A pool worker's checkout is `git init` plus a depth-1 fetch of the head, so it has no origin remote. Use the
  # worker's configured Git base when present, otherwise the public repository. A normal checkout keeps its origin.
  remote="$(parity_remote)"
  head="$(git -C "$root" rev-parse HEAD)"
  have_base() { git -C "$root" cat-file -e "$base^{commit}" 2>/dev/null; }
  # The exact commit first. A remote that refuses a fetch by SHA, or history too shallow to reach the base, gets
  # the base branch's tip and then the whole history (2026-11-20: cmux#46751 and #45681 failed with "base: cannot
  # fetch" and `fatal: bad object`, exit 128, after the single fetch of the SHA). On a shallow repo, step depth up
  # (50 -> 200 -> 1000 -> unshallow); on a non-shallow repo (e.g. owned worker with glaeda mirror alternates), never
  # pass --depth=1000, which forces a 1,000-commit shallow packfile instead of an incremental delta.
  if [[ "$shallow" == true ]]; then
    have_base || _git_fetch_negotiated "$remote" "$base" "$head" --depth=50 || true
    have_base || _git_fetch_negotiated "$remote" "$base" "$head" --depth=200 || true
    have_base || _git_fetch_negotiated "$remote" "refs/heads/$requiredChecksBranch" "$head" --depth=1000 || true
    have_base || git -C "$root" fetch --no-recurse-submodules --quiet --no-tags --unshallow "$remote" || true
  else
    have_base || _git_fetch_negotiated "$remote" "$base" "$head" || true
    have_base || _git_fetch_negotiated "$remote" "refs/heads/$requiredChecksBranch" "$head" || true
  fi
  if ! have_base; then
    # No verdict (exit 3, setup): the pool poster requeues a setup fault on the same head, where exit 1 is the
    # change's red. The callers' `base="$(required_base ...)"` ends the step with this code (set -e).
    echo "base: cannot fetch $base (tried the commit, $requiredChecksBranch and the full history)" >&2
    return 3
  fi
  # The merge base, never BASE itself when HEAD is not on it: a pool checkout holds HEAD at depth 1, so `merge-base`
  # found nothing and BASE (the base tip) stood in. Every file the base changed since the branch was cut then read as
  # the branch's own (2026-11-24: cmux#53262's panic ratchet counted its old cli/hub.rs, 890 indexing_slicing hits,
  # against a base where #51720 had rewritten it; the merge base was 20 commits back). Deepen HEAD until they meet.
  merged="$(git -C "$root" merge-base "$base" HEAD 2>/dev/null)" && { echo "$merged"; return 0; }
  if [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]]; then
    _git_fetch_negotiated "$remote" "$head" "$base" --deepen=50 || true
    merged="$(git -C "$root" merge-base "$base" HEAD 2>/dev/null)" && { echo "$merged"; return 0; }
    deepen_merge_base "$remote" "$base" "$head" || true
    merged="$(git -C "$root" merge-base "$base" HEAD 2>/dev/null)" && { echo "$merged"; return 0; }
  fi
  echo "base: HEAD and $base share no history here; comparing with $base itself" >&2
  echo "$base"
}
requiredChecksBranch=feat-cmux-next
# Go at cmux-tailnet's pin (crates/cmux-tailnet/go-version) first on PATH: its build.rs builds libtailscale with
# it (CI: actions/setup-go). A pool worker without that Go gets the release tarball in .build/tools, checked
# against the sha256 go.dev publishes for it (2026-11-20: cmux#46751 clippy failed with "go was not found").
# Shared persistent tool cache when the fleet worker provides CMUX_CI_CACHE_DIR (matching
# ensure-web-bundles.sh and run-webviews-tests.sh), falling back to checkout-local $root/.build/tools.
parity_tools_dir() {
  local base="${CMUX_CI_CACHE_DIR:-}"
  if [[ -n "$base" ]] && mkdir -p "$base/tools" 2>/dev/null && [[ -w "$base/tools" ]]; then
    printf '%s
' "$base/tools"
  else
    mkdir -p "$root/.build/tools"
    printf '%s
' "$root/.build/tools"
  fi
}
use_pinned_go() { # ROOT
  local want have tools_dir dir stage tmp file sum got goarch
  want="$(tr -d '[:space:]' <"$1/cmux-tui/crates/cmux-tailnet/go-version")" || return 3
  have="$(go version 2>/dev/null | awk '{print $3}')" || true
  if [[ "$have" == "go$want" ]]; then echo "go: $(command -v go) ($have)"; return 0; fi
  case "$(uname -m)" in x86_64) goarch=amd64 ;; aarch64 | arm64) goarch=arm64 ;; *) echo "error: no Go for $(uname -m)" >&2; return 3 ;; esac
  file="go$want.linux-$goarch.tar.gz"
  tools_dir="$(parity_tools_dir)"
  dir="$tools_dir/go-$want"
  if [[ ! -x "$dir/go/bin/go" ]]; then
    tmp="$(mktemp -d)"
    sum="$(curl -fsSL --retry 5 'https://go.dev/dl/?mode=json&include=all' | python3 -c '
import json, sys
for rel in json.load(sys.stdin):
    for f in rel["files"]:
        if f["filename"] == sys.argv[1]:
            print(f["sha256"])
            sys.exit(0)
sys.exit(1)' "$file")" || { rm -rf "$tmp"; echo "error: go.dev lists no $file" >&2; return 3; }
    curl -fsSL --retry 5 -o "$tmp/go.tgz" "https://go.dev/dl/$file" || { rm -rf "$tmp"; echo "error: download of $file failed" >&2; return 3; }
    got="$(sha256sum "$tmp/go.tgz" | cut -d' ' -f1)"
    [[ "$got" == "$sum" ]] || { rm -rf "$tmp"; echo "error: $file sha256 $got is not the published $sum" >&2; return 3; }
    stage="$(mktemp -d "$tools_dir/.go-$want.XXXXXX")" || { rm -rf "$tmp"; return 3; }
    tar -xzf "$tmp/go.tgz" -C "$stage" || { rm -rf "$tmp" "$stage"; return 3; }
    if ! mv "$stage" "$dir" 2>/dev/null; then
      rm -rf "$stage"
      [[ -x "$dir/go/bin/go" ]] || { rm -rf "$tmp"; return 3; }
    fi
    rm -rf "$tmp"
  fi
  export PATH="$dir/go/bin:$PATH" GOROOT="$dir/go"
  echo "go: $(command -v go) ($(go version | awk '{print $3}'))"
}
# Pre-seed no-op check: when the checkout has cmux-tui/Cargo.toml and a cmux-tui-clippy-changed.py
# that supports --size-out, run the ~0.2 s package-selection probe right after pinned cargo so a PR
# that only touched non-member paths under cmux-tui/ skips ghostty-next, zig, pinned go, and the
# 25-169 s clippy-base-seed restore. Any error or non-empty size file fails open to the full path.
clippy_preseed_noop() { # BASE
  local base="$1" size_file="$tools/preseed-size" out rc=0
  [[ -f "$root/cmux-tui/Cargo.toml" ]] || return 1
  grep -Fq -- "--size-out" "$tools/cmux-tui-clippy-changed.py" 2>/dev/null || return 1
  rm -f -- "$size_file"
  out="$(python3 "$tools/cmux-tui-clippy-changed.py" --repo "$root" --base "$base" --size-out "$size_file" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 && ! -s "$size_file" && "$out" == *"no cmux-tui workspace package changed"* ]]; then
    printf "%s\n" "$out"
    return 0
  fi
  return 1
}

# Run independent clippy-changed / compile-rust setup steps in parallel with clippy-base-seed restore,
# then replay each step log, duration and exit status in deterministic order.
# Usage: run_clippy_parallel_setup BASE RUN_SELF_TEST(0|1)
run_clippy_parallel_setup() {
  local base="$1" run_selftest="$2" need_zig=0
  local p_self="" p_gh="" p_go="" p_seed="" p_verdict=""
  local name log rc_file sec_file rc sec go_root
  local -a names=() keys=()
  if ! command -v zig >/dev/null 2>&1; then need_zig=1; fi

  _bg_step() { # KEY CMD...
    local key="$1" t0=$SECONDS rc=0
    shift
    "$@" > "$tools/bg-$key.log" 2>&1 || rc=$?
    printf "%s\n" "$rc" > "$tools/bg-$key.rc"
    printf "%s\n" "$((SECONDS - t0))" > "$tools/bg-$key.sec"
  }

  if [[ "$run_selftest" -eq 1 ]]; then
    names+=("clippy-changed self-test"); keys+=("selftest")
    _bg_step selftest python3 .github/scripts/test_cmux_tui_clippy_changed.py &
    p_self=$!
  fi

  names+=("ghostty-next"); keys+=("ghostty")
  if [[ "$need_zig" -eq 1 ]]; then
    names+=("zig"); keys+=("zig")
    (
      _bg_step ghostty ghostty_next
      _bg_step zig ./scripts/install-zig-ci.sh
    ) &
    p_gh=$!
  else
    _bg_step ghostty ghostty_next &
    p_gh=$!
  fi

  names+=("pinned go"); keys+=("go")
  (
    t0=$SECONDS; rc=0; prev_goroot="${GOROOT:-}"
    use_pinned_go "$root" > "$tools/bg-go.log" 2>&1 || rc=$?
    if [[ "$rc" -eq 0 && -n "${GOROOT:-}" && "$GOROOT" != "$prev_goroot" && -x "${GOROOT}/bin/go" ]]; then
      printf "%s\n" "$GOROOT" > "$tools/bg-go.goroot"
    fi
    printf "%s\n" "$rc" > "$tools/bg-go.rc"
    printf "%s\n" "$((SECONDS - t0))" > "$tools/bg-go.sec"
  ) &
  p_go=$!

  names+=("clippy base seed"); keys+=("seed")
  _bg_step seed bash scripts/ci/clippy-base-seed.sh restore "$CARGO_TARGET_DIR" &
  p_seed=$!

  names+=("clippy base verdict"); keys+=("verdict")
  _bg_step verdict bash scripts/ci/clippy-base-seed.sh verdict "$tools/base-verdict" "$base" &
  p_verdict=$!

  [[ -z "$p_self" ]] || wait "$p_self" || true
  wait "$p_gh" || true
  wait "$p_go" || true
  wait "$p_seed" || true
  wait "$p_verdict" || true

  if [[ -s "$tools/bg-go.goroot" ]]; then
    go_root="$(cat "$tools/bg-go.goroot")"
    export PATH="$go_root/bin:$PATH" GOROOT="$go_root"
  fi

  local i
  for ((i = 0; i < ${#keys[@]}; i++)); do
    name="${names[$i]}"
    log="$tools/bg-${keys[$i]}.log"
    rc_file="$tools/bg-${keys[$i]}.rc"
    sec_file="$tools/bg-${keys[$i]}.sec"
    rc="$(cat "$rc_file" 2>/dev/null || echo 1)"
    sec="$(cat "$sec_file" 2>/dev/null || echo 0)"
    echo "=== step $name: (parallel setup)"
    [[ -f "$log" ]] && cat "$log"
    last_rc=$rc
    if [[ "$rc" -eq 0 ]]; then
      step_rows+=("$name"$'\t'"pass"$'\t'"$sec")
    else
      step_rows+=("$name"$'\t'"FAIL (exit $rc)"$'\t'"$sec")
      [[ "$first_rc" -ne 0 ]] || first_rc=$rc
    fi
  done
}

if [[ "$mode" == clippy-changed ]]; then
  # cmux-tui-spec.yml `clippy (changed cmux-tui packages)`.
  base="$(required_base "$workspace")"
  echo "base: $base"
  # A change that reaches none of this check's inputs passes before any setup. cmux-tui-clippy-changed.py reads only
  # paths under cmux-tui/ and its ratchet inputs (WHOLE_WORKSPACE), so for such a change it lints nothing and its
  # ratchet judges nothing; the host identity tests read only cmux-tui/crates/cmux-host. Before, every such head
  # still initialized ghostty-next, zig, the pinned cargo with clippy and the pinned Go first: on 2026-11-24, 1,816
  # of 5,411 clippy-changed steps touched no input and took 8,066 fleet min (2.5 min median cold, 5.2 on Blacksmith
  # overflow). The check's own scripts are inputs too, so a change to them still runs everything.
  clippy_inputs=(cmux-tui scripts/cmux-next/rust_panic_ratchet.py scripts/cmux-next/rust-panic-baseline.json
    plans/cmux-next/rust-panic-free.md .github/scripts/cmux-tui-clippy-changed.py
    .github/scripts/cmux-tui-fmt-changed.py .github/scripts/test_cmux_tui_clippy_changed.py
    scripts/ci/cargo_test_verdict.py scripts/ci/feat-parity-check.sh)
  if changed_inputs="$(git -C "$root" diff --no-renames --name-only "$base" HEAD -- "${clippy_inputs[@]}")" \
      && [[ -z "$changed_inputs" ]]; then
    echo "No clippy-changed input changed since $base (${clippy_inputs[*]}); nothing to lint."
    step_rows+=("clippy-changed inputs"$'\t'"pass (none changed)"$'\t'"0")
    finish
  fi
  clippy_prism_state="$(mktemp -t clippy-prism-state.XXXXXX)"
  clippy_prism_verdict="$(mktemp -t clippy-prism-verdict.XXXXXX)"
  if [[ -f scripts/ci/cargo_test_verdict.py ]] \
      && python3 -I scripts/ci/cargo_test_verdict.py prism-check \
        --repo "$root" --mode clippy-changed --base "$base" \
        --state "$clippy_prism_state" --verdict-out "$clippy_prism_verdict"; then
    [[ ! -s "$clippy_prism_verdict" ]] || cat "$clippy_prism_verdict"
    step_rows+=("clippy-changed"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$clippy_prism_state" "$clippy_prism_verdict"
    finish
  fi
  export GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC="" CMUX_GHOSTTY_VT_ZIG_CPU=baseline
  # No incremental compile, as cmux-tui-rust-check.sh's channel roll (#56014). sccache 0.17 refuses every
  # incremental unit, so each workspace crate was checked from nothing in both clippy runs: on 2026-11-26 the step
  # logged "680 hits, 2 misses, 916 not cacheable (incremental workspace crates, ...)", and of 38 sampled pool steps
  # 25 began with a just-created slot (2.1 GiB kept: a fresh worker has no warm target to be incremental against),
  # 5.3 min mean in clippy and 3.1 in the ratchet of a 15 min step. Without it a workspace crate this change does not
  # reach comes from the shared cache, as the registry crates already do; the lint flags, targets and verdict are the
  # same. head-check sets it too: the two share this target, and a different setting would recheck it all.
  export CARGO_INCREMENTAL=0
  # Match cmux-tui-clippy-seed.yml and compile-rust so acpmux-build-id / cmux-build-identity stay
  # fresh against the base seed and never invalidate the shared warm target across commits.
  export ACPMUX_BUILD_OVERRIDE=clippy-seed CMUX_TUI_BUILD_COMMIT=clippy-seed CMUX_TUI_BUILD_TIME=0
  tools="$(mktemp -d)"
  cp .github/scripts/cmux-tui-clippy-changed.py .github/scripts/cmux-tui-fmt-changed.py "$tools/"
  step "pinned cargo" use_pinned_cargo "$root/cmux-tui" clippy
  if clippy_preseed_noop "$base"; then
    changed_host="$(git diff --no-renames --name-only "$base" HEAD 2>/dev/null || true)"
    if [[ -n "$changed_host" ]] && ! python3 scripts/ci/cargo_test_verdict.py touches cmux-tui/crates/cmux-host < <(printf "%s\n" "$changed_host"); then
      step "clippy-changed self-test" python3 .github/scripts/test_cmux_tui_clippy_changed.py
      step_rows+=("cargo clippy --all-targets on changed cmux-tui packages"$'\t'"pass (no workspace package)"$'\t'"0")
      step_rows+=("Cloud host identity tests"$'\t'"pass (no workspace package)"$'\t'"0")
      step_rows+=("Rust panic ratchet on changed cmux-tui packages"$'\t'"pass (no workspace package)"$'\t'"0")
      finish
    fi
  fi
  # The target lives in the checkout's .build, which a fleet worker's warm cargo slot keeps between steps at one
  # path (HQ build-fleet step_warm.go; the worker measures the slot, counts it against its disk floor and wipes it
  # over its cap), so the next step rechecks only what changed. Before, it was cmux-tui/target in a fresh checkout:
  # every step checked about 1,067 crates from nothing, three times when the panic ratchet linted the base too.
  # A cold step (no free slot) builds it in its own checkout as before, and the worker removes it with the checkout.
  [[ -n "${CARGO_TARGET_DIR:-}" ]] || export CARGO_TARGET_DIR="$root/.build/cmux-tui-clippy-target"
  echo "cargo target: $CARGO_TARGET_DIR"
  step "clippy seed cargo-home" prepare_clippy_seed_cargo_home
  # Run independent setup steps (self-test, ghostty-next/zig, pinned go, base verdict) concurrently
  # with the cold clippy-base-seed restore so they hide behind it instead of adding serial wall time.
  run_clippy_parallel_setup "$base" 1
  ensure_clippy_workspace_hack_marker
  if [[ -s "$tools/base-verdict/verdict.json" ]]; then export CMUX_CLIPPY_BASE_VERDICT="$tools/base-verdict/verdict.json"; fi
  cap_clippy_jobs
  # The clippy step writes this when every error it found is in a file the change does not touch (a base red).
  export CMUX_CLIPPY_BASE_RED_FILE="$tools/clippy-base-red"
  clippy_stay_serial=0
  export CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT=1
  step "cargo clippy --all-targets on changed cmux-tui packages" clippy_changed_run --repo "$root" --base "$base"
  clippy_rc=$last_rc
  unset CMUX_CLIPPY_REPORT_CHANGED_LINES_VERDICT
  unset CMUX_CLIPPY_BASE_RED_FILE
  if [[ "$clippy_stay_serial" -eq 1 ]]; then
    export CARGO_BUILD_JOBS=1
  fi
  host_identity() {
    local changed log rc=0 host_prism_state="" host_dev_debug host_fast_debug host_rustflags
    local -a host_profile_args=()
    if changed="$(git diff --no-renames --name-only "$base" HEAD)" \
        && ! python3 scripts/ci/cargo_test_verdict.py touches cmux-tui/crates/cmux-host < <(printf '%s\n' "$changed"); then
      echo "No Cloud host test input changed; skipping identity tests."
      return 0
    fi
    host_dev_debug="${CARGO_PROFILE_DEV_DEBUG:-0}"
    host_fast_debug="${CARGO_PROFILE_FAST_TEST_DEBUG:-$host_dev_debug}"
    if [[ -f cmux-tui/Cargo.toml ]] && grep -q '^\[profile\.fast-test\]' cmux-tui/Cargo.toml 2>/dev/null; then
      host_profile_args=(--profile fast-test)
    fi
    if [[ -f scripts/ci/cargo_test_verdict.py ]]; then
      host_prism_state="$(mktemp "${TMPDIR:-/tmp}/host-identity-prism-state.XXXXXX")"
      if env \
          CARGO_PROFILE_DEV_DEBUG="$host_dev_debug" \
          CARGO_PROFILE_FAST_TEST_DEBUG="$host_fast_debug" \
          python3 -I scripts/ci/cargo_test_verdict.py prism-check \
            --repo "$root" --mode host-identity --state "$host_prism_state"; then
        echo "Cloud host identity tests: reused verified pass from prismd L1 AC"
        rm -f "$host_prism_state"
        return 0
      fi
    fi
    host_rustflags="${RUSTFLAGS:-}"
    if [[ "$(uname -s)" == Linux ]] && command -v ld.lld >/dev/null 2>&1 \
        && [[ -z "${CARGO_ENCODED_RUSTFLAGS:-}" && "$host_rustflags" != *-fuse-ld* && "$host_rustflags" != *linker=* ]]; then
      local has_linker_override=0 var=""
      while IFS= read -r var; do
        [[ -n "$var" ]] || continue
        if [[ "$var" == *_LINKER && -n "${!var:-}" ]]; then has_linker_override=1; break; fi
        if [[ "$var" == *_RUSTFLAGS && ( "${!var:-}" == *-fuse-ld* || "${!var:-}" == *linker=* ) ]]; then has_linker_override=1; break; fi
      done < <(compgen -v CARGO_TARGET_ || true)
      if (( has_linker_override == 0 )); then
        host_rustflags="${host_rustflags:+${host_rustflags} }-C link-arg=-fuse-ld=lld"
      fi
    fi
    log="$(mktemp "${TMPDIR:-/tmp}/host-identity-test.XXXXXX")"
    (
      cd cmux-tui
      export CARGO_PROFILE_DEV_DEBUG="$host_dev_debug"
      export CARGO_PROFILE_FAST_TEST_DEBUG="$host_fast_debug"
      if [[ -n "$host_rustflags" ]]; then export RUSTFLAGS="$host_rustflags"; fi
      cargo test ${host_profile_args[@]+"${host_profile_args[@]}"} --locked -p cmux-host --lib identity
    ) 2>&1 | tee "$log" || rc=${PIPESTATUS[0]}
    if [[ "$rc" -ne 0 ]]; then
      rm -f "$log" "$host_prism_state"
      return "$rc"
    fi
    if ! grep -qE 'test result: ok\. [1-9][0-9]* passed' "$log"; then
      echo "error: identity selected no test" >&2
      rm -f "$log" "$host_prism_state"
      return 1
    fi
    rm -f "$log"
    if [[ -n "$host_prism_state" && -s "$host_prism_state" && -f scripts/ci/cargo_test_verdict.py ]]; then
      python3 -I scripts/ci/cargo_test_verdict.py prism-record --repo "$root" --state "$host_prism_state" >/dev/null 2>&1 || true
    fi
    rm -f "$host_prism_state"
  }
  step "Cloud host identity tests" host_identity
  # A red clippy step is a compile or manifest red (lints never fail it), so the check is already red. The ratchet
  # would lint HEAD and then the base again (a red HEAD lints both) for no verdict: 2026-11-24, in 38 sampled red
  # clippy-changed steps the ratchet after a red clippy step took 12,393 of 28,504 s (43%), and 17 of them ended
  # "the clippy run did not finish successfully" anyway (goal ci-runner-min-per-day-250k). It runs once the
  # change compiles. A red whose every error is in a file the change does not touch (the base's) still runs it: the
  # ratchet still checks production lib and bin targets: a base red in test code must not let a change's
  # own panic sites land unjudged
  # (2026-11-26: 18 counts over the baseline came in that way while a cmux-tui-core lib test failed to compile on the
  # base; #55916, #57780, #54990, #59113 and #44357 merged with this step skipped).
  if [[ "$clippy_rc" -ne 0 && ! -s "$tools/clippy-base-red" ]]; then
    echo "=== step Rust panic ratchet on changed cmux-tui packages: not run (the clippy step is red, exit $clippy_rc: fix its errors first)"
    step_rows+=("Rust panic ratchet on changed cmux-tui packages"$'\t'"skip (clippy red)"$'\t'"0")
  else
    step "Rust panic ratchet on changed cmux-tui packages" clippy_changed_run --repo "$root" --base "$base" --panic-ratchet "$root/.build/panic-clippy.jsonl" --compare-base
  fi
  unset CMUX_CLIPPY_BASE_VERDICT
  if [[ -s "$tools/changed-lines-verdict" ]]; then
    cat "$tools/changed-lines-verdict"
  fi
  if [[ "$first_rc" -eq 0 && -s "$clippy_prism_state" && -f scripts/ci/cargo_test_verdict.py ]]; then
    if [[ -s "$tools/changed-lines-verdict" ]]; then
      python3 -I scripts/ci/cargo_test_verdict.py prism-record --repo "$root" --state "$clippy_prism_state" --verdict-file "$tools/changed-lines-verdict" >/dev/null 2>&1 || true
    else
      python3 -I scripts/ci/cargo_test_verdict.py prism-record --repo "$root" --state "$clippy_prism_state" >/dev/null 2>&1 || true
    fi
  fi
  rm -f "$clippy_prism_state" "$clippy_prism_verdict"
  finish
fi
if [[ "$mode" == head-check ]]; then
  # The head compiles on Linux (2026-11-22: a second Supervisor::signal_due from two merges, and a stale
  # cmux-app-ffi Cargo.lock, each green on its own base). Setup failures are no verdict (3), never a red head.
  base="$(required_base "$workspace")" || exit 3
  echo "base: $base"
  hc_prism_state="$(mktemp -t head-check-prism-state.XXXXXX)"
  if [[ -f scripts/ci/cargo_test_verdict.py ]] \
      && python3 -I scripts/ci/cargo_test_verdict.py prism-check \
        --repo "$root" --mode head-check --base "$base" \
        --state "$hc_prism_state"; then
    step_rows+=("every Cargo.lock matches its manifests"$'\t'"pass (prismd)"$'\t'"0")
    step_rows+=("cargo check --workspace --all-targets --locked (cmux-tui)"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$hc_prism_state"
    finish
  fi
  # Not incremental, as clippy-changed (whose warm target this shares): sccache serves the unchanged crates.
  export GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC="" CMUX_GHOSTTY_VT_ZIG_CPU=baseline CARGO_INCREMENTAL=0
  export ACPMUX_BUILD_OVERRIDE=clippy-seed CMUX_TUI_BUILD_COMMIT=clippy-seed CMUX_TUI_BUILD_TIME=0
  hc_tmp="$(mktemp -d)"
  (
    ghostty_next || exit 3
    if ! command -v zig >/dev/null 2>&1; then ./scripts/install-zig-ci.sh || exit 3; fi
  ) > "$hc_tmp/ghostty.log" 2>&1 &
  hc_gh_pid=$!
  (
    use_pinned_cargo "$root/cmux-tui" none || exit 3
    cargo_dir="$(dirname "$(cd "$root/cmux-tui" && rustup which cargo)")" || exit 3
    printf "%s\n" "$cargo_dir" > "$hc_tmp/cargo.dir"
  ) > "$hc_tmp/cargo.log" 2>&1 &
  hc_cargo_pid=$!
  (
    prev_goroot="${GOROOT:-}"
    use_pinned_go "$root" || exit 3
    if [[ -n "${GOROOT:-}" && "$GOROOT" != "$prev_goroot" && -x "${GOROOT}/bin/go" ]]; then
      printf "%s\n" "$GOROOT" > "$hc_tmp/go.goroot"
    fi
  ) > "$hc_tmp/go.log" 2>&1 &
  hc_go_pid=$!
  hc_rc=0
  wait "$hc_gh_pid" || hc_rc=3
  wait "$hc_cargo_pid" || hc_rc=3
  wait "$hc_go_pid" || hc_rc=3
  cat "$hc_tmp/ghostty.log" "$hc_tmp/cargo.log" "$hc_tmp/go.log" 2>/dev/null || true
  if [[ "$hc_rc" -ne 0 ]]; then rm -rf "$hc_tmp"; exit 3; fi
  if [[ -s "$hc_tmp/cargo.dir" ]]; then
    export PATH="$(cat "$hc_tmp/cargo.dir"):$PATH"
  fi
  if [[ -s "$hc_tmp/go.goroot" ]]; then
    hc_goroot="$(cat "$hc_tmp/go.goroot")"
    export PATH="$hc_goroot/bin:$PATH" GOROOT="$hc_goroot"
  fi
  rm -rf "$hc_tmp"
  prepare_clippy_seed_cargo_home
  cargo_mem_cap
  # clippy-changed's warm target: the dependencies are the same check metadata, so a warm slot rechecks only what
  # changed (HQ build-fleet step_warm.go keeps the checkout's .build between steps).
  [[ -n "${CARGO_TARGET_DIR:-}" ]] || export CARGO_TARGET_DIR="$root/.build/cmux-tui-clippy-target"
  echo "cargo target: $CARGO_TARGET_DIR"
  # Both checks are read-only and head-check always runs both even on failure: overlap Cargo.lock
  # validation (~8-18s) behind the foreground `cargo check --workspace` so it adds zero serial wall
  # time while keeping deterministic step logs, summary row order, and first_rc precedence.
  hc_locks_dir="$(mktemp -d)"
  (
    hc_locks_t0=$SECONDS
    hc_locks_rc=0
    python3 scripts/cmux-next/cargo-locks.py check --strict --base "$base" > "$hc_locks_dir/locks.log" 2>&1 || hc_locks_rc=$?
    printf '%s\n' "$hc_locks_rc" > "$hc_locks_dir/locks.rc"
    printf '%s\n' "$((SECONDS - hc_locks_t0))" > "$hc_locks_dir/locks.sec"
  ) &
  hc_locks_pid=$!
  # cmux-tui.yml's Linux clippy set (cmux-holder-v3 is a frozen fixture); --keep-going: one round finds every red crate.
  hc_check_t0=$SECONDS
  hc_check_rc=0
  echo "=== step cargo check --workspace --all-targets --locked (cmux-tui): bash -c 'cd cmux-tui && cargo check --workspace --exclude cmux-holder-v3 --all-targets --locked --keep-going --message-format=short'"
  cargo_kache_heal_run bash -c 'cd cmux-tui && cargo check --workspace --exclude cmux-holder-v3 --all-targets --locked --keep-going --message-format=short' || hc_check_rc=$?
  hc_check_sec=$((SECONDS - hc_check_t0))
  wait "$hc_locks_pid" || true
  hc_locks_rc="$(cat "$hc_locks_dir/locks.rc" 2>/dev/null || echo 1)"
  hc_locks_sec="$(cat "$hc_locks_dir/locks.sec" 2>/dev/null || echo 0)"
  echo "=== step every Cargo.lock matches its manifests: python3 scripts/cmux-next/cargo-locks.py check --strict --base $base (overlapped)"
  [[ -f "$hc_locks_dir/locks.log" ]] && cat "$hc_locks_dir/locks.log"
  rm -rf "$hc_locks_dir"
  if [[ "$hc_locks_rc" -eq 0 ]]; then
    step_rows+=("every Cargo.lock matches its manifests"$'\t'"pass"$'\t'"$hc_locks_sec")
  else
    step_rows+=("every Cargo.lock matches its manifests"$'\t'"FAIL (exit $hc_locks_rc)"$'\t'"$hc_locks_sec")
    [[ "$first_rc" -ne 0 ]] || first_rc=$hc_locks_rc
  fi
  if [[ "$hc_check_rc" -eq 0 ]]; then
    step_rows+=("cargo check --workspace --all-targets --locked (cmux-tui)"$'\t'"pass"$'\t'"$hc_check_sec")
  else
    step_rows+=("cargo check --workspace --all-targets --locked (cmux-tui)"$'\t'"FAIL (exit $hc_check_rc)"$'\t'"$hc_check_sec")
    [[ "$first_rc" -ne 0 ]] || first_rc=$hc_check_rc
  fi
  if [[ "$first_rc" -ne 0 ]]; then
    first_rc=1  # a compile or lock red, whatever code cargo gave
  elif [[ -s "$hc_prism_state" && -f scripts/ci/cargo_test_verdict.py ]]; then
    python3 -I scripts/ci/cargo_test_verdict.py prism-record --repo "$root" --state "$hc_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$hc_prism_state"
  finish
fi
if [[ "$mode" == static-checks ]]; then
  # cmux-next-fast-gates.yml `static checks (changed inputs)` placed directly on the controller.
  base="$(required_base "$workspace")" || exit 3
  echo "base: $base"
  step "static checks (changed inputs)" python3 -I scripts/ci/fast_gate_static_checks.py --repo "$root" --base "$base" --head HEAD
  finish
fi
if [[ "$mode" == land-gates ]]; then
  # The controller's land gates check (HQ build-fleet required_checks.go). cmux#73232 and #75070 changed
  # cmux-next.yml without tests/test_cmux_next_checks_workflow.py and merged from the cheap tier: no ready-to-land
  # label, so pr-pipeline.yml's linux job, the only place next-checks-structure (land_gate) ran, never started, and 17
  # reds sat on feat-cmux-next until #75260. This runs the routed land_gate steps at every landing head instead.
  tip="$workspace"
  lg_dir="$(mktemp -d)"
  tree="$lg_dir/merge"
  lg_ls_remote_pid=""
  lg_ls_remote_remote=""
  lg_fast_remove_tree() {
    local target="$1"
    if [[ -d "$target" ]]; then
      if command -v python3 >/dev/null 2>&1; then
        python3 -I - "$target" <<'PY' >/dev/null 2>&1 || rm -rf "$target" >/dev/null 2>&1 || true
import concurrent.futures, os, shutil, sys
from pathlib import Path
root = Path(sys.argv[1])
def _rm(p: Path) -> None:
    if p.is_dir() and not p.is_symlink():
        shutil.rmtree(p, ignore_errors=True)
    else:
        try:
            p.unlink()
        except OSError:
            pass
if root.exists():
    items = []
    top_dirs = []
    for entry in root.iterdir():
        if entry.is_dir() and not entry.is_symlink():
            try:
                children = list(entry.iterdir())
            except OSError:
                children = []
            if len(children) >= 4:
                items.extend(children)
                top_dirs.append(entry)
            else:
                items.append(entry)
        else:
            items.append(entry)
    if len(items) >= 8:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4, len(items))) as pool:
            list(pool.map(_rm, items))
    else:
        for it in items:
            _rm(it)
    for d in top_dirs:
        shutil.rmtree(d, ignore_errors=True)
    shutil.rmtree(root, ignore_errors=True)
PY
      else
        rm -rf "$target" >/dev/null 2>&1 || true
      fi
    fi
    git -C "$root" -c gc.auto=0 -c maintenance.auto=false worktree prune >/dev/null 2>&1 || true
  }
  lg_cleanup() {
    if [[ -n "${lg_ls_remote_pid:-}" ]]; then
      kill "$lg_ls_remote_pid" >/dev/null 2>&1 || true
      wait "$lg_ls_remote_pid" >/dev/null 2>&1 || true
      lg_ls_remote_pid=""
    fi
    lg_fast_remove_tree "$tree"
    rm -rf "$lg_dir"
  }
  trap lg_cleanup EXIT
  # Start the base-branch tip ls-remote in the background so its network RTT overlaps required_base.
  lg_ls_remote_remote="$(git -C "$root" remote get-url origin 2>/dev/null || true)"
  if [[ -z "$lg_ls_remote_remote" ]]; then
    lg_ls_remote_remote="${CMUX_CI_STEP_GIT_BASE:-https://github.com}"
    [[ "$lg_ls_remote_remote" == */cmux || "$lg_ls_remote_remote" == */cmux.git ]] || lg_ls_remote_remote="${lg_ls_remote_remote%/}/manaflow-ai/cmux.git"
  fi
  (
    rc=0
    git -C "$root" ls-remote "$lg_ls_remote_remote" "refs/heads/$requiredChecksBranch" > "$lg_dir/ls-remote.out" 2>"$lg_dir/ls-remote.err" || rc=$?
    printf '%s
' "$rc" > "$lg_dir/ls-remote.rc"
  ) &
  lg_ls_remote_pid=$!
  base="$(required_base "$workspace")" || exit 3
  echo "base: $base (merge base of $tip)"
  head="$(git -C "$root" rev-parse HEAD)"
  git -C "$root" diff --no-renames --name-only "$base" HEAD > "$lg_dir/changed" || exit 3
  echo "changed files: $(wc -l < "$lg_dir/changed" | tr -d ' ')"
  # The merge the land makes: BASE's tip with HEAD merged in. Its step table routes (a head cut before a step was
  # added is still judged by it), and new_red_only.sh's HEAD^1 there is the base it compares with.
  # When the launcher provides ci-stable (RFD 0284), each fresh worktree lays its scripts and tests directly from
  # that checkout. Older launchers only overlaid scripts/ci on the initial checkout, so snapshot those files.
  stable_root="${CMUX_CI_STABLE_ROOT:-}"
  overlay_dir=""
  overlay_count=0
  if [[ -n "$stable_root" ]]; then
    if [[ "$stable_root" != /* ]]; then
      echo "land gates: CMUX_CI_STABLE_ROOT must be an absolute path" >&2
      exit 3
    fi
  else
    overlay_dir="$lg_dir/overlay"
    git -C "$root" ls-files -z -m -o --exclude-standard -- scripts/ci > "$lg_dir/overlay-paths" || exit 3
    while IFS= read -r -d '' f; do
      [[ -f "$root/$f" ]] || continue
      path="${f#scripts/ci/}"
      mkdir -p "$(dirname "$overlay_dir/$path")" && cp -p "$root/$f" "$overlay_dir/$path" || exit 3
      overlay_count=$((overlay_count + 1))
    done < "$lg_dir/overlay-paths"
    if (( overlay_count == 0 )); then
      overlay_dir=""
    fi
  fi
  lg_merge() { # TIP: $tree is TIP with HEAD merged in, and $steps its routed land_gate steps; 1 on a conflict
    # Ensure shallow clones have an unobstructed merge base before `git merge`: e.g. lg_newer_tip's --depth=25 fetch
    # can re-truncate .git/shallow above HEAD's fork point, causing git merge to fail with "refusing to merge
    # unrelated histories" and falsely blame a clean PR as a conflict.
    if [[ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" == true ]] \
        && ! has_unobstructed_merge_base "$1" "$head"; then
      deepen_merge_base "$(parity_remote)" "$1" "$head" || true
      if ! git -C "$root" merge-base "$1" "$head" >/dev/null 2>&1 \
          && [[ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" == true ]]; then
        echo "land-gates: could not deepen shallow clone to find merge-base of $head and $1" >&2
        exit 3
      fi
    fi
    lg_fast_remove_tree "$tree"
    # Fast in-memory 3-way merge via `git merge-tree --write-tree` (git >= 2.38): detects conflicts in ~10ms
    # without checking out 94k files, and checks out the merged commit once instead of checkout(TIP) + merge(HEAD).
    local mt_out="" mt_rc=0 merged_tree="" merge_commit=""
    mt_out="$(git -C "$root" merge-tree --write-tree --no-messages "$1" "$head" 2>/dev/null)" || mt_rc=$?
    if [[ "$mt_rc" -eq 1 ]]; then
      return 1
    fi
    merged_tree="$(printf '%s
' "$mt_out" | head -n 1)"
    if [[ "$mt_rc" -eq 0 && "$merged_tree" =~ ^[0-9a-f]{40}$ ]]; then
      if git -C "$root" merge-base --is-ancestor "$head" "$1" 2>/dev/null; then
        merge_commit="$1"
      else
        merge_commit="$(git -C "$root" -c gc.auto=0 -c maintenance.auto=false -c user.name=cmux-ci -c user.email=cmux-ci@users.noreply.github.com commit-tree "$merged_tree" -p "$1" -p "$head" -m "Merge $head into $1" 2>/dev/null || true)"
      fi
    fi
    if [[ "$merge_commit" =~ ^[0-9a-f]{40}$ ]]; then
      git -C "$root" -c checkout.workers=0 -c core.fsync=none -c gc.auto=0 -c maintenance.auto=false worktree add --quiet --detach "$tree" "$merge_commit" || exit 3
    else
      git -C "$root" -c checkout.workers=0 -c core.fsync=none -c gc.auto=0 -c maintenance.auto=false worktree add --quiet --detach "$tree" "$1" || exit 3
      git -C "$tree" -c checkout.workers=0 -c core.fsync=none -c gc.auto=0 -c maintenance.auto=false -c user.name=cmux-ci -c user.email=cmux-ci@users.noreply.github.com merge --quiet --no-ff --no-edit "$head" ||
        return 1
    fi
    if [[ -n "$stable_root" ]]; then
      # Before the overlay replaces them: a changed tests/ or scripts/ci file ci-stable owns with other bytes (and no
      # staged copy of those bytes) would run as ci-stable's, never as the pull request's. Fail early, naming the step.
      lg_rc=0
      # --base: TIP, the gate's own base (never the pull request's); a staged copy rebased onto it by a clean
      # 3-way merge that equals the tree's file is kept too, so a base edit after staging needs no restage.
      if grep -Fq -- "--check-changed-file" "$stable_root/scripts/ci/staged_tests.py" 2>/dev/null; then
        python3 -IB "$stable_root/scripts/ci/staged_tests.py" overlay --root "$stable_root" --tree "$tree" --base "$1" \
          --check-changed-file "$lg_dir/changed" || lg_rc=$?
        [[ "$lg_rc" -ne 1 ]] || exit 1
        [[ "$lg_rc" -eq 0 ]] || exit 3
      else
        python3 -IB "$stable_root/scripts/ci/staged_tests.py" check --root "$stable_root" --tree "$tree" --base "$1" \
          --changed-file "$lg_dir/changed" || lg_rc=$?
        [[ "$lg_rc" -ne 1 ]] || exit 1
        python3 -IB "$stable_root/scripts/ci/staged_tests.py" overlay --root "$stable_root" --tree "$tree" \
          --base "$1" || exit 3
      fi
    elif [[ -n "$overlay_dir" ]]; then
      mkdir -p "$tree/scripts/ci" && cp -pR "$overlay_dir/." "$tree/scripts/ci/" || exit 3
      echo "land-gate checkout: $overlay_count scripts/ci file(s) of this checkout's ci-stable overlay laid over it"
    fi
    git -C "$tree" show --no-notes --no-show-signature --no-patch \
      --format='land-gate checkout: commit=%H tree=%T parents=%P' HEAD ||
      echo "land-gate checkout: unavailable" >&2
    if grep -Fq -- "--only-land-gates" "$tree/scripts/ci/ci_steps.py" 2>/dev/null; then
      lg_single_load=1
      steps="routed"
      : > "$lg_dir/routed-steps"
    else
      lg_single_load=0
      steps="$(cd "$tree" && python3 -c 'import sys; sys.path.insert(0, "scripts/ci"); import ci_steps as c; print(" ".join(c.controller_land_gates(c.load(c.TABLE), open(sys.argv[1]).read().split())))' "$lg_dir/changed")" || exit 3
      echo "routed land_gate steps: ${steps:-none}"
    fi
  }
  lg_single_load=0
  judged_at_tip=0
  # The base branch's tip now, when the recorded TIP is behind it on that branch; empty otherwise.
  lg_newer_tip() {
    local remote refs now is_shallow d
    remote="$(git -C "$root" remote get-url origin 2>/dev/null || true)"
    if [[ -z "$remote" ]]; then
      remote="${CMUX_CI_STEP_GIT_BASE:-https://github.com}"
      [[ "$remote" == */cmux || "$remote" == */cmux.git ]] || remote="${remote%/}/manaflow-ai/cmux.git"
    fi
    # Check the remote tip SHA via ls-remote first (~0.3s) so an unchanged tip or a commit already
    # available through local mirror alternates fetches 0 bytes. When a fetch is needed, never pass
    # --depth=1000 on a non-shallow alternates-backed checkout (which forced a 1,000-commit shallow
    # packfile taking 10-13 min on owned workers); advertise $tip via --negotiation-tip so only the
    # delta transfers, and use a progressive depth ladder (25 -> 200 -> 1000) on shallow checkouts.
    # A remote that does not answer is said, not read as an unmoved tip (cmux's origin-net.test.sh lints for it).
    local ls_rc=0
    if [[ -n "${lg_ls_remote_pid:-}" && "$remote" == "${lg_ls_remote_remote:-}" ]]; then
      wait "$lg_ls_remote_pid" >/dev/null 2>&1 || true
      lg_ls_remote_pid=""
      ls_rc="$(cat "$lg_dir/ls-remote.rc" 2>/dev/null || echo 1)"
      refs="$(cat "$lg_dir/ls-remote.out" 2>/dev/null || true)"
      if [[ "$ls_rc" -ne 0 && -s "$lg_dir/ls-remote.err" ]]; then
        cat "$lg_dir/ls-remote.err" >&2
      fi
      rm -f "$lg_dir/ls-remote.out" "$lg_dir/ls-remote.err" "$lg_dir/ls-remote.rc"
    else
      refs="$(git -C "$root" ls-remote "$remote" "refs/heads/$requiredChecksBranch")" || ls_rc=$?
    fi
    if [[ "$ls_rc" -ne 0 ]]; then
      echo "land gates: the remote did not answer for $requiredChecksBranch; judged at the recorded base ${tip:0:12}" >&2
      return 0
    fi
    now="$(awk 'NR==1 && $1 ~ /^[0-9a-f]{40}$/ { print $1 }' < <(printf '%s\n' "$refs"))"
    if [[ -z "$now" || "$now" == "$tip" ]]; then
      return 0
    fi
    if ! git -C "$root" cat-file -e "$now^{commit}" 2>/dev/null; then
      is_shallow="$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null || echo false)"
      if [[ "$is_shallow" == true ]]; then
        # When $tip is already local, negotiate a plain delta fetch WITHOUT --depth first:
        # --negotiation-tip="$tip" transfers only $tip..$now without overwriting .git/shallow
        # (passing --depth=25 truncated .git/shallow above HEAD's fork point, breaking merge-base
        # and forcing deepen_merge_base into --deepen=200 -> --deepen=1000 -> --unshallow).
        if git -C "$root" cat-file -e "$tip^{commit}" 2>/dev/null; then
          if ! _git_fetch_negotiated "$remote" "$now" "$tip"; then
            if _git_fetch_negotiated "$remote" "refs/heads/$requiredChecksBranch" "$tip"; then
              now="$(git -C "$root" rev-parse FETCH_HEAD 2>/dev/null || echo "$now")"
            fi
          fi
        fi
        if ! { git -C "$root" cat-file -e "$now^{commit}" 2>/dev/null &&
            git -C "$root" merge-base --is-ancestor "$tip" "$now" 2>/dev/null; }; then
          for d in 25 200 1000; do
            if ! _git_fetch_negotiated "$remote" "$now" "$tip" "--depth=$d"; then
              if _git_fetch_negotiated "$remote" "refs/heads/$requiredChecksBranch" "$tip" "--depth=$d"; then
                now="$(git -C "$root" rev-parse FETCH_HEAD 2>/dev/null || echo "$now")"
              fi
            fi
            if git -C "$root" cat-file -e "$now^{commit}" 2>/dev/null &&
                git -C "$root" merge-base --is-ancestor "$tip" "$now" 2>/dev/null; then
              break
            fi
          done
        fi
      else
        if ! _git_fetch_negotiated "$remote" "$now" "$tip"; then
          if _git_fetch_negotiated "$remote" "refs/heads/$requiredChecksBranch" "$tip"; then
            now="$(git -C "$root" rev-parse FETCH_HEAD 2>/dev/null || echo "$now")"
          else
            return 0
          fi
        fi
      fi
    fi
    [[ "$now" != "$tip" ]] && git -C "$root" cat-file -e "$now^{commit}" 2>/dev/null &&
      git -C "$root" merge-base --is-ancestor "$tip" "$now" 2>/dev/null && echo "$now"
    return 0
  }
  # Judge ONCE, at the tip the land merges into. The recorded base can be behind that tip by the minutes a queued step
  # waited, and a pass at the stale base that reads red used to be run again in full at the tip below: on the pool
  # overflow (Blacksmith 8 vcpu) cmux#81291's two passes ran 24 + 19 min past the controller's 38m18s bound (3x the
  # class p90 of 766 s) and the run was stopped as a "max run time" fault, 3 attempts running. A tip that does not
  # merge keeps the recorded base's pass. Detector: tests/test_feat_parity_land_gates_base_tip.py.
  if now="$(lg_newer_tip)" && [[ -n "$now" ]] && lg_merge "$now"; then
    echo "land gates: $requiredChecksBranch moved to ${now:0:12} since the recorded base ${tip:0:12}; judged once, at the tip"
    tip="$now"
    judged_at_tip=1
  elif ! lg_merge "$tip"; then
    echo "error: $head does not merge cleanly into $tip; update the branch" >&2
    step_rows+=("merge into ${tip:0:12}"$'\t'"FAIL (conflict)"$'\t'"0")
    first_rc=1
    finish
  fi
  if [[ -z "$steps" ]]; then
    step_rows+=("land gates"$'\t'"pass (none routed)"$'\t'"0")
    finish
  fi
  lg_run() {
    local rc=0
    if [[ "$lg_single_load" -eq 1 ]]; then
      (cd "$tree" && CMUX_LAND_GATE_CI_OVERLAY="$overlay_dir" CMUX_LAND_GATE_WORKTREE="$(pwd -P)" \
        python3 scripts/ci/ci_steps.py run --job linux --paths-file "$lg_dir/changed" \
        --only-land-gates --land-gates-names-out "$lg_dir/routed-steps" --fail-fast) || rc=$?
    else
      (cd "$tree" && CMUX_LAND_GATE_CI_OVERLAY="$overlay_dir" CMUX_LAND_GATE_WORKTREE="$(pwd -P)" \
        python3 scripts/ci/ci_steps.py run --job linux --paths-file "$lg_dir/changed" --only "$steps" --fail-fast) || rc=$?
    fi
    # ci/run exits 1 for a blocking step's red; any other code is the runner's own fault, not a verdict.
    [[ "$rc" -eq 0 || "$rc" -eq 1 ]] || rc=3
    return "$rc"
  }
  lg_relabel_last_row() { # PREFIX: replace "PREFIX (routed)" with the routed step list when single-load ran
    [[ "$lg_single_load" -eq 1 ]] || return 0
    local prefix="$1" actual="" last_idx=$((${#step_rows[@]} - 1)) row rest
    (( last_idx >= 0 )) || return 0
    actual="$(tr -s '[:space:]' ' ' < "$lg_dir/routed-steps" 2>/dev/null | sed 's/^ //; s/ $//' || true)"
    row="${step_rows[$last_idx]}"
    rest="${row#*$'\t'}"
    if [[ -z "$actual" && "$last_rc" -eq 0 ]]; then
      step_rows[$last_idx]="${prefix}"$'\t'"pass (none routed)"$'\t'"${rest#*$'\t'}"
    elif [[ -n "$actual" ]]; then
      step_rows[$last_idx]="${prefix} (${actual})"$'\t'"${rest}"
    fi
  }
  step "land gates ($steps)" lg_run
  lg_relabel_last_row "land gates"
  # A red merged into the recorded base is judged again at the base's tip when the branch moved on since: the land
  # merges into the tip, and a fix that landed there in between is the land's too. cmux#78774 at 31106a1c
  # (2026-12-09 23:12Z) was merged into its recorded base 355fb131, where tests/test_ci_workflows_registered.py still
  # listed five workflows #76734 deleted; #78666 fixed the list on feat-cmux-next at 22:25Z, and the PR read red for
  # it. Only a red at the tip is the PR's. Detector: tests/test_feat_parity_land_gates_base_tip.py.
  if [[ "$last_rc" -eq 1 && "$judged_at_tip" -ne 1 ]] && now="$(lg_newer_tip)" && [[ -n "$now" ]]; then
    echo "land gates: red merged into the recorded base ${tip:0:12}; $requiredChecksBranch moved to ${now:0:12} since, and the land merges into that: judged there"
    if lg_merge "$now"; then
      unset 'step_rows[${#step_rows[@]}-1]'
      step_rows+=("land gates at ${tip:0:12}"$'\t'"red (re-read at tip)"$'\t'"0")
      first_rc=0
      tip="$now"
      if [[ -z "$steps" ]]; then
        step_rows+=("land gates at ${now:0:12}"$'\t'"pass (none routed)"$'\t'"0")
      else
        step "land gates at ${now:0:12} ($steps)" lg_run
        lg_relabel_last_row "land gates at ${now:0:12}"
      fi
    else
      echo "land gates: $head does not merge cleanly into ${now:0:12}; the red at ${tip:0:12} stands" >&2
    fi
  fi
  finish
fi
if [[ "$mode" == compile-rust ]]; then
  # cmux-next-fast-gates.yml `compile (changed cmux-tui crates)` placed directly on the controller.
  base="$(required_base "$workspace")" || exit 3
  echo "base: $base"
  compile_rust_inputs=(cmux-tui workers/cmux-vm ghostty-next .cargo/config.toml
    .github/scripts/cmux-tui-clippy-changed.py .github/scripts/cmux-tui-fmt-changed.py
    .github/scripts/test_cmux_tui_clippy_changed.py scripts/ci/feat-parity-check.sh)
  if changed_inputs="$(git -C "$root" diff --no-renames --name-only "$base" HEAD -- "${compile_rust_inputs[@]}")"       && [[ -z "$changed_inputs" ]]; then
    echo "No compile-rust input changed since $base; nothing to compile."
    step_rows+=("compile-rust inputs"$'\t'"pass (none changed)"$'\t'"0")
    finish
  fi
  compile_prism_state="$(mktemp -t compile-rust-prism-state.XXXXXX)"
  if [[ -f scripts/ci/cargo_test_verdict.py ]] \
      && python3 -I scripts/ci/cargo_test_verdict.py prism-check \
        --repo "$root" --mode compile-rust --base "$base" \
        --state "$compile_prism_state"; then
    step_rows+=("compile (changed cmux-tui crates)"$'\t'"pass (prismd)"$'\t'"0")
    rm -f "$compile_prism_state"
    finish
  fi
  export GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC="" CMUX_GHOSTTY_VT_ZIG_CPU=baseline CARGO_INCREMENTAL=0
  export ACPMUX_BUILD_OVERRIDE=clippy-seed CMUX_TUI_BUILD_COMMIT=clippy-seed CMUX_TUI_BUILD_TIME=0
  tools="$(mktemp -d)"
  cp .github/scripts/cmux-tui-clippy-changed.py .github/scripts/cmux-tui-fmt-changed.py "$tools/"
  step "pinned cargo" use_pinned_cargo "$root/cmux-tui" none
  if clippy_preseed_noop "$base"; then
    step_rows+=("compile (changed cmux-tui crates)"$'\t'"pass (no workspace package)"$'\t'"0")
    finish
  fi
  [[ -n "${CARGO_TARGET_DIR:-}" ]] || export CARGO_TARGET_DIR="$root/.build/cmux-tui-clippy-target"
  echo "cargo target: $CARGO_TARGET_DIR"
  step "clippy seed cargo-home" prepare_clippy_seed_cargo_home
  run_clippy_parallel_setup "$base" 0
  ensure_clippy_workspace_hack_marker
  if [[ -s "$tools/base-verdict/verdict.json" ]]; then export CMUX_CLIPPY_BASE_VERDICT="$tools/base-verdict/verdict.json"; fi
  cap_clippy_jobs
  clippy_stay_serial=0
  step "compile (changed cmux-tui crates)" clippy_changed_run --repo "$root" --base "$base" --lints-on-changed-lines
  unset CMUX_CLIPPY_BASE_VERDICT
  if [[ "$first_rc" -eq 0 && -s "$compile_prism_state" && -f scripts/ci/cargo_test_verdict.py ]]; then
    python3 -I scripts/ci/cargo_test_verdict.py prism-record --repo "$root" --state "$compile_prism_state" >/dev/null 2>&1 || true
  fi
  rm -f "$compile_prism_state"
  finish
fi
if [[ "$mode" == react-doctor ]]; then
  # cmux-next-react-doctor.yml `React Doctor (changed React projects)`, its pull request leg.
  base="$(required_base "$workspace")"
  echo "base: $base"
  export REACT_DOCTOR_NO_TELEMETRY=1 PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
  step "gate tests" python3 tests/test_react_doctor_gate.py
  projects="$(git diff --name-only "$base" HEAD | python3 -c 'import sys; sys.path.insert(0, "scripts/ci"); import react_doctor_gate as g; print(" ".join(g.select_projects(sys.stdin.read().split())))')"
  echo "projects: ${projects:-none}"
  if [[ -n "$projects" ]]; then
    rd_bun=1.4.4 rd_node=24.22.1
    rd_tools() { # the workflow's Setup Bun and Setup Node pins, cached under CMUX_CI_CACHE_DIR/tools (else .build/tools)
      local tools_dir="" node_os="" arch="" bdir="" ndir="" need_bun=0 need_node=0 p_bun="" p_node="" rc_bun=0 rc_node=0
      if [[ "$(bun --version 2>/dev/null || true)" != "$rd_bun" ]]; then
        need_bun=1
      fi
      if [[ "$(node --version 2>/dev/null || true)" != "v$rd_node" ]]; then
        need_node=1
      fi
      if [[ "$need_bun" -eq 1 || "$need_node" -eq 1 ]]; then
        tools_dir="$(parity_tools_dir)"
        bdir="$tools_dir/bun-$rd_bun"
      fi
      if [[ "$need_node" -eq 1 ]]; then
        node_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
        case "$(uname -m)" in x86_64) arch=x64 ;; aarch64 | arm64) arch=arm64 ;; *) echo "error: no node for $(uname -m)" >&2; return 3 ;; esac
        ndir="$tools_dir/node-v$rd_node-$node_os-$arch"
      fi
      if [[ "$need_bun" -eq 1 && ! -x "$bdir/bin/bun" ]]; then
        (
          stage="$(mktemp -d "$tools_dir/.bun-$rd_bun.XXXXXX")" || exit 3
          if ! curl -fsSL https://bun.sh/install | BUN_INSTALL="$stage" bash -s "bun-v$rd_bun" >/dev/null; then
            rm -rf "$stage"
            exit 3
          fi
          if ! mv "$stage" "$bdir" 2>/dev/null; then
            rm -rf "$stage"
            [[ -x "$bdir/bin/bun" ]] || exit 3
          fi
        ) &
        p_bun=$!
      fi
      if [[ "$need_node" -eq 1 && ! -x "$ndir/bin/node" ]]; then
        (
          stage="$(mktemp -d "$tools_dir/.node-v$rd_node.XXXXXX")" || exit 3
          if [[ "$node_os" == linux ]]; then
            curl -fsSL "https://nodejs.org/dist/v$rd_node/node-v$rd_node-$node_os-$arch.tar.xz" | tar -xJ -C "$stage" --strip-components=1 || { rm -rf "$stage"; exit 3; }
          else
            curl -fsSL "https://nodejs.org/dist/v$rd_node/node-v$rd_node-$node_os-$arch.tar.gz" | tar -xz -C "$stage" --strip-components=1 || { rm -rf "$stage"; exit 3; }
          fi
          if ! mv "$stage" "$ndir" 2>/dev/null; then
            rm -rf "$stage"
            [[ -x "$ndir/bin/node" ]] || exit 3
          fi
        ) &
        p_node=$!
      fi
      [[ -z "$p_bun" ]] || wait "$p_bun" || rc_bun=$?
      [[ -z "$p_node" ]] || wait "$p_node" || rc_node=$?
      [[ "$rc_bun" -eq 0 && "$rc_node" -eq 0 ]] || return 3
      [[ "$need_bun" -eq 0 ]] || PATH="$bdir/bin:$PATH"
      [[ "$need_node" -eq 0 ]] || PATH="$ndir/bin:$PATH"
      export PATH
      echo "bun $(bun --version), node $(node --version)"
    }
    step "bun $rd_bun and node $rd_node" rd_tools
    step "React Doctor gate" python3 scripts/ci/react_doctor_gate.py --changed-from "$base" --out-dir "$root/.build/react-doctor"
  fi
  finish
fi

# web: the bun webviews/package.json pins (the web job's bun, ci-web.yml `Setup Bun`), read
# by the one shared reader beside this script's folder; installed into the step's own
# .build when the host has another. No pin the reader accepts stops the step.
web_prism_state="$(mktemp -t web-parity-prism-state.XXXXXX)"
if [[ -f "$root/scripts/ci/cargo_test_verdict.py" ]] \
    && python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-check \
      --repo "$root" --mode web --state "$web_prism_state"; then
  step_rows+=("web"$'\t'"pass (prismd)"$'\t'"0")
  rm -f "$web_prism_state"
  finish
fi
web_bun_pin="$(python3 -I "$(dirname "${BASH_SOURCE[0]}")/../webviews_bun_version.py" "$root/webviews/package.json")" || exit 3
ensure_web_bun() {
  local tools_dir dir stage
  tools_dir="$(parity_tools_dir)"
  dir="$tools_dir/bun-$web_bun_pin"
  if [[ "$(bun --version 2>/dev/null || true)" != "$web_bun_pin" ]]; then
    if [[ ! -x "$dir/bin/bun" ]]; then
      echo "installing bun $web_bun_pin into $dir"
      stage="$(mktemp -d "$tools_dir/.bun-$web_bun_pin.XXXXXX")" || return 3
      if ! curl -fsSL https://bun.sh/install | BUN_INSTALL="$stage" bash -s "bun-v$web_bun_pin" >/dev/null; then
        rm -rf "$stage"
        return 3
      fi
      if ! mv "$stage" "$dir" 2>/dev/null; then
        rm -rf "$stage"
        [[ -x "$dir/bin/bun" ]] || return 3
      fi
    fi
    PATH="$dir/bin:$PATH"
    export PATH
  fi
  [[ "$(bun --version)" == "$web_bun_pin" ]] || { echo "error: bun is $(bun --version), not $web_bun_pin" >&2; return 3; }
  echo "bun: $(command -v bun) ($(bun --version))"
}
step "bun $web_bun_pin" ensure_web_bun
cd "$root/web"
step "bun install" bun install --frozen-lockfile
step "relay catalog" bun tools/generate-managed-iroh-relay-catalog.ts --check
# ci-web.yml retries the native TypeScript compiler once when it aborts; real type errors stay red.
web_typecheck() {
  local log rc=0
  log="$(mktemp)"
  bun run typecheck 2>&1 | tee "$log" || rc=${PIPESTATUS[0]}
  if [[ "$rc" -ne 0 ]] && grep -Fq 'Aborted (core dumped)' "$log"; then
    echo "native tsgo aborted during web typecheck; retrying once"
    rc=0
    bun run typecheck || rc=$?
  fi
  rm -f "$log"
  return "$rc"
}
step "typecheck" web_typecheck
step "lint:complexity" bun run lint:complexity
step "unit tests" ./scripts/run-tests.sh
if [[ "$first_rc" -eq 0 && -s "$web_prism_state" && -f "$root/scripts/ci/cargo_test_verdict.py" ]]; then
  python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-record --repo "$root" --state "$web_prism_state" >/dev/null 2>&1 || true
fi
rm -f "$web_prism_state"
finish

