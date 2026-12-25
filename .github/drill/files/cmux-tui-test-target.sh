#!/usr/bin/env bash
set -euo pipefail

command="${1:-}"
if [[ "$command" != restore && "$command" != save && "$command" != floor ]] || (($# != 1)); then
  echo "usage: $0 restore|save|floor" >&2
  exit 2
fi

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
target="$repo/cmux-tui/target"
manifest="$target/.cmux-testbox-source-mtimes.tsv"
min_free_gib="${CMUX_TUI_TEST_TARGET_MIN_FREE_GIB:-30}"
max_gib="${CMUX_TUI_TEST_TARGET_MAX_GIB:-28}"
build_floor_gib="${CMUX_TUI_TEST_TARGET_BUILD_FLOOR_GIB:-25}"
hard_floor_gib="${CMUX_TUI_TEST_TARGET_HARD_FLOOR_GIB:-12}"
export CI_CACHE_R2_PUBLIC_URL="${CI_CACHE_R2_PUBLIC_URL:-https://ci-cache-next.cmux.com}"
say() { echo "cmux-tui test target: $*"; }
metric() {
  local kind="$1" name="$2" detail="$3"
  echo "cmux-tui-test-target-metric: $name=1 $detail"
  if [[ "$kind" == warn ]]; then
    echo "::warning title=cmux-tui test target $name::$detail"
  fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "- cmux-tui test target \`$name\`: $detail" >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
}
source "$repo/scripts/ci/lib/cmux-next-gate-cargo.sh"
has_build() { [[ -d "$target/$cmux_next_gate_profile" || -d "$target/debug" ]]; }
has_workspace_build() {
  compgen -G "$target/$cmux_next_gate_profile/.fingerprint/acpmux-*" >/dev/null || compgen -G "$target/debug/.fingerprint/acpmux-*" >/dev/null
}
realpath_m() { python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }

if [[ "${GITHUB_ACTIONS:-}" != true || "${GITHUB_REPOSITORY:-}" != manaflow-ai/cmux ]]; then
  say "not a manaflow-ai/cmux Actions run; nothing to $command"
  exit 0
fi
if [[ -n "${CARGO_TARGET_DIR:-}" && "$(realpath_m "$CARGO_TARGET_DIR")" != "$target" ]]; then
  say "CARGO_TARGET_DIR is $CARGO_TARGET_DIR, not cmux-tui/target; nothing to $command"
  exit 0
fi

if [[ "${CARGO_BUILD_TARGET_DIR+x}" == x && "${CARGO_BUILD_TARGET_DIR-}" != "$target" ]]; then
  say "CARGO_BUILD_TARGET_DIR does not name cmux-tui/target; nothing to $command"
  exit 0
fi
if [[ "${CARGO_BUILD_BUILD_DIR+x}" == x && "${CARGO_BUILD_BUILD_DIR-}" != "$target" ]]; then
  say "CARGO_BUILD_BUILD_DIR does not name cmux-tui/target; nothing to $command"
  exit 0
fi

environment="$( {
  cat "$repo/cmux-tui/rust-toolchain.toml"
  uname -m
  grep -E '^(ID|VERSION_ID)=' /etc/os-release 2>/dev/null || true
  cc --version 2>/dev/null | head -n 1 || true
  clang --version 2>/dev/null | head -n 1 || true
  git -C "$repo" rev-parse HEAD:ghostty-next 2>/dev/null || echo no-ghostty-next
  sha256sum < "$repo/scripts/ci/zig-tarballs.sha256" 2>/dev/null || true
  echo "$repo"
} | sha256sum | cut -c1-16)"
prefix="cmux-next-daemon-tests-cargo-v1-$environment-"
window="$(date -u +%Y%m%d)h$(date -u +%H)"
key="$prefix$window"

free_gib() { df -Pk "$1" | awk 'NR == 2 { printf "%d", $4 / 1048576 }'; }

pick_r2_tmp() {
  if [[ -n "${TMPDIR:-}" ]]; then
    printf '%s\n' "$TMPDIR"
    return 0
  fi
  local def="/tmp"
  if [[ -n "${RUNNER_TEMP:-}" && -d "$RUNNER_TEMP" && -w "$RUNNER_TEMP" ]]; then
    if [[ ! -d "$def" ]]; then
      printf '%s\n' "$RUNNER_TEMP"
      return 0
    fi
    local def_free rt_free
    def_free="$(free_gib "$def" 2>/dev/null || true)"
    rt_free="$(free_gib "$RUNNER_TEMP" 2>/dev/null || true)"
    if [[ -n "$rt_free" && "$rt_free" =~ ^-?[0-9]+$ ]] && { [[ ! "$def_free" =~ ^-?[0-9]+$ ]] || ((rt_free > def_free)); }; then
      printf '%s\n' "$RUNNER_TEMP"
      return 0
    fi
  fi
  printf '%s\n' "$def"
}

floor() {
  local here="$repo/cmux-tui" tmp="${TMPDIR:-/tmp}" free tmp_free
  free="$(free_gib "$here")"
  tmp_free="$(free_gib "$tmp")"
  if ((free >= build_floor_gib && tmp_free >= build_floor_gib)); then
    say "floor ok: ${free} GiB free here, ${tmp_free} GiB in $tmp (floor $build_floor_gib)"
    return 0
  fi
  say "under the $build_floor_gib GiB build floor: ${free} GiB free here, ${tmp_free} GiB in $tmp"
  if [[ -d "$target" ]]; then
    say "the leftover target is $(du -sxh "$target" 2>/dev/null | cut -f1); dropping its incremental state"
    find "$target" -mindepth 1 -maxdepth 3 -type d -name incremental -prune -exec rm -rf -- {} +
    free="$(free_gib "$here")"
    if ((free < build_floor_gib)); then
      say "still ${free} GiB free; removing the leftover target (cold build)"
      rm -rf -- "$target"
    fi
  fi
  free="$(free_gib "$here")"
  tmp_free="$(free_gib "$tmp")"
  df -Ph "$here" "$tmp" || true
  if ((free < hard_floor_gib || tmp_free < hard_floor_gib)); then
    local runner="${RUNNER_NAME:-an unnamed runner}"
    local refused="runner $runner refused: ${free} GiB free here, ${tmp_free} GiB in $tmp, under the $hard_floor_gib GiB floor after removing this workspace's cargo target; the build would die on No space left on device (a failed push run is retried by cmux-tui-artifacts-retry.yml, a failed dispatch by the channel heal)"
    echo "::error title=runner disk under the floor on $runner::$refused" >&2
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then echo "**Runner disk under the floor:** $refused" >>"$GITHUB_STEP_SUMMARY" || true; fi
    return 1
  fi
  say "now ${free} GiB free here, ${tmp_free} GiB in $tmp"
}

restore() {
  local aside=""
  if has_build; then
    if has_workspace_build; then
      say "cmux-tui/target already holds a workspace build; kept, nothing restored"
      return 0
    fi
    aside="$target.third-party.$$"
    mv -- "$target" "$aside"
    say "cmux-tui/target holds third-party output only (a rust-cache restore); set aside, trying the full target"
  fi
  local outcome=miss
  restore_r2 && outcome=hit
  if [[ -n "$aside" ]]; then
    if [[ "$outcome" == hit ]]; then
      rm -rf -- "$aside"
    else
      rm -rf -- "$target"
      mv -- "$aside" "$target"
      say "kept the third-party output instead"
    fi
  fi
}

restore_r2() {
  mkdir -p "$target"
  local tmp free tmp_free
  tmp="$(pick_r2_tmp)"
  free="$(free_gib "$target")"
  tmp_free="$(free_gib "$tmp")"
  if ((free < min_free_gib || tmp_free < min_free_gib)); then
    say "miss (${free} GiB free here, ${tmp_free} GiB in $tmp; under $min_free_gib); cold build"
    return 1
  fi
  local started=$SECONDS status=0
  TMPDIR="$tmp" bash "$repo/scripts/ci/timeout.sh" 420 bash "$repo/scripts/ci/r2-cache.sh" restore "$target" "$key" "$prefix" || status=$?
  if ((status != 0)); then
    say "restore ended with status $status after $((SECONDS - started)) s; removing what it unpacked, cold build"
    rm -rf -- "$target"
    return 1
  fi
  if ! has_build; then
    say "miss ($prefix*): cold build"
    return 1
  fi
  if [[ -f "$manifest" && ! -L "$manifest" ]]; then
    python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" restore "$repo" "$manifest"
    say "hit in $((SECONDS - started)) s ($(du -sxh "$target" | cut -f1)); unchanged sources keep the build's mtimes"
  else
    say "hit in $((SECONDS - started)) s, third-party crates only (no source manifest); workspace crates rebuild"
    metric warn restore_no_source_manifest "restore hit without the source manifest: the saved target was partial, so the workspace crates rebuild cold (a save over the size cap, scripts/ci/cmux-tui-test-target.sh)"
  fi
  rm -f -- "$manifest"
  return 0
}

pruned_target_fits() {
  find "$target" -mindepth 1 -maxdepth 3 -type d -name incremental -prune -exec rm -rf -- {} + || return 2
  rm -f -- "$manifest" || return 2
  local size_kib size_gib
  size_kib="$(du -sxk "$target" | awk 'NR == 1 { print $1 }')" || return 2
  [[ "$size_kib" =~ ^(0|[1-9][0-9]*)$ ]] || return 2
  size_gib="$((size_kib / 1048576))"
  if ((size_kib > max_gib * 1048576)); then
    say "the target is $size_gib GiB ($size_kib KiB), over $max_gib: nothing saved (the last whole save stays the newest)"
    metric warn save_refused_over_cap "the target is $size_gib GiB ($size_kib KiB), over the $max_gib GiB cap: nothing saved, so restores keep the last whole save (shrink this job's target or raise CMUX_TUI_TEST_TARGET_MAX_GIB)"
    return 1
  fi
  return 0
}

save() {
  if [[ "${GITHUB_EVENT_NAME:-}" != push || "${GITHUB_REF:-}" != refs/heads/feat-cmux-next ]]; then
    say "only a feat-cmux-next push saves; nothing saved"
    return 0
  fi
  if ! has_build; then
    say "no build in cmux-tui/target; nothing saved"
    return 0
  fi
  local platform="${CI_CACHE_R2_NAMESPACE:-${RUNNER_OS:-$(uname -s)}-${RUNNER_ARCH:-$(uname -m)}}"
  if curl -sfI --max-time 20 "${CI_CACHE_R2_PUBLIC_URL%/}/v1/$platform/objects/$key.tar.zst" >/dev/null 2>&1; then
    say "the bucket already has $key; nothing saved"
    return 0
  fi
  pruned_target_fits || { local cap_status=$?; if ((cap_status == 1)); then return 0; fi; return "$cap_status"; }
  (cd "$repo/cmux-tui" && CARGO_INCREMENTAL=0 bash "$repo/scripts/ci/timeout.sh" --kill-after=10 540 \
    cargo build --locked -p acpmux --bin acpmux) \
    || say "cargo build -p acpmux ended with status $?; saving the test build as it is"
  pruned_target_fits || { local cap_status=$?; if ((cap_status == 1)); then return 0; fi; return "$cap_status"; }
  python3 -I "$repo/scripts/blacksmith-testbox-source-mtimes.py" record "$repo" "$manifest"
  local tmp
  tmp="$(pick_r2_tmp)"
  say "saving $(du -sxh "$target" | cut -f1) as $key"
  TMPDIR="$tmp" bash "$repo/scripts/ci/timeout.sh" 900 bash "$repo/scripts/ci/r2-cache.sh" save "$target" "$key" || say "save ended with status $?; nothing more to do"
}

"$command"
