# shellcheck shell=bash
# A Cargo target dir kept between CI runs (a media tour's per-runner
# optchat-chief target, a host's warm client target) can lose files while
# Cargo's fingerprints stay: a disk sweep or a cancelled build removes
# build/<crate>-<hash>/out/bindgen.rs, the fingerprint still says fresh, and
# every later build on that runner fails the same way until someone wipes it
# (cmux-next media runs 47190818178, 47196140354 and 47202906790, one
# runner, 2026-12-03:
#   error: couldn't read `.../optchat-chief-target/<runner>/aarch64-apple-darwin/
#   release/build/libsqlite3-sys-.../out/bindgen.rs`: No such file or directory).
#
# cargo_build_healing TARGET_DIR CLEAN_DIR -- COMMAND...
# runs COMMAND (its stdout and stderr still stream). When it fails because a
# file under TARGET_DIR is missing, or a crate's compiled artifact is
# (E0463), it removes CLEAN_DIR, which must be TARGET_DIR or inside it, and
# runs COMMAND once more, cold. Any other failure returns as it was: a real
# compile error costs no second build. Returns COMMAND's last status.
cargo_build_healing() {
  local target_dir="${1:?cargo_build_healing: TARGET_DIR}" clean_dir="${2:?cargo_build_healing: CLEAN_DIR}"
  shift 2
  [[ "${1:-}" == -- ]] && shift
  [[ $# -gt 0 ]] || { echo "cargo_build_healing: no command" >&2; return 2; }
  target_dir="${target_dir%/}"
  clean_dir="${clean_dir%/}"
  case "$clean_dir" in
    "$target_dir"|"$target_dir"/*) ;;
    *) echo "cargo_build_healing: $clean_dir is not inside $target_dir" >&2; return 2 ;;
  esac
  local log status
  log="$(mktemp "${TMPDIR:-/tmp}/cargo-heal.XXXXXX")"
  _cargo_heal_run "$log" "$@" && status=0 || status=$?
  if [[ "$status" -ne 0 ]] && _cargo_heal_stale "$log" "$target_dir"; then
    echo "==> $clean_dir lost files Cargo still counts as built; removing it and building once more, cold" >&2
    if [[ -L "$clean_dir" ]]; then rm -f "$clean_dir"; else rm -rf "$clean_dir"; fi
    _cargo_heal_run "$log" "$@" && status=0 || status=$?
  fi
  rm -f "$log"
  return "$status"
}

# Runs "$@" with stderr copied to $1; stdout stays the caller's.
_cargo_heal_run() {
  local log="$1"
  shift
  ( set -o pipefail; { "$@" 2>&1 1>&3 3>&- | tee "$log" >&2; } 3>&1 )
}

_cargo_heal_stale() {
  local log="$1" target_dir="$2"
  grep -F -- "$target_dir" "$log" | grep -q 'No such file or directory' && return 0
  grep -q 'error\[E0463\]' "$log"
}
