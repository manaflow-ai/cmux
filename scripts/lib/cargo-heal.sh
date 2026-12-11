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
# runs COMMAND once more, cold. When it fails because a crate or the registry
# could not be downloaded (a curl error under cargo's own download error), it
# waits and runs COMMAND again, up to once per entry of CARGO_HEAL_NET_WAITS
# (seconds, default "30 60 120 120": 5.5 min at most). A CI machine's
# proxy for crates.io can drop for minutes at a time and be moved to another
# one meanwhile; the next run reads the new one. CARGO_NET_RETRY alone
# retries on the dropped proxy and gives up in about 2 min (nightly-next run
# 48282852235, 2026-12-09: "failed to download from
# https://static.crates.io/crates/bytemuck/1.25.2/download ... [52] Empty reply
# from server").
# Any other failure returns as it was: a real compile error costs no second
# build. Returns COMMAND's last status.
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
  local wait
  for wait in ${CARGO_HEAL_NET_WAITS-30 60 120 120}; do
    if [[ "$status" -eq 0 ]] || ! _cargo_heal_network "$log"; then break; fi
    echo "==> cargo could not download a crate (the proxy dropped?); running it again in ${wait} s" >&2
    sleep "$wait"
    _cargo_heal_run "$log" "$@" && status=0 || status=$?
  done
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

# A download failure: cargo's own download or registry error with a curl error
# code under it ([7] connect, [28] timeout, [35] TLS, [52] empty reply,
# [55]/[56] send/receive). A compile error never matches.
_cargo_heal_network() {
  local log="$1"
  grep -Eq '^(error|warning): (failed to download|failed to get .* as a dependency|failed to update registry|failed to load source for dependency|failed to fetch|failed to query replaced source registry|download of )' "$log" \
    && grep -Eq '\[(5|6|7|28|35|52|55|56)\] ' "$log"
}
