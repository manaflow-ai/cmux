#!/usr/bin/env bash
# Where reload.sh logs a tag's build and live web startup: a folder of this account's own.
# Every account used to share /tmp/cmux-reload-<tag>.log, so a log another account left there ended the next reload at its first
# truncate, before it built ("/tmp/cmux-reload-split-spring.log: Permission denied": scale fixture jobs 061d6188,
# 410a986e and 798f649e, on three Macs).
#
# The folder is <user temp>/cmux-reload-logs-<uid>. The user temp folder is macOS's per-user one (getconf
# DARWIN_USER_TEMP_DIR, mode 700), not $TMPDIR: an ssh session has no TMPDIR, so a reader there would name another
# path than a reload started in a GUI terminal (reload.sh's xcodebuild_lock_dir has the same rule). Without getconf
# (Linux) it is /tmp.
#
# Readers (the measure scripts, cleanup-dev-builds.sh, the pair e2e, the fleet recipes) ask this file: run it with
# the tag to print the log's path, or source it and call cmux_reload_log_path. Only reload.sh calls
# cmux_reload_log_open. When the folder is not this account's own, reload.sh logs to a fresh file instead and says so
# on stderr and in its `==> log:` line; a reader that recomputes the path (a follower started before reload.sh) then
# sees nothing, so one that has reload.sh's output reads `==> log:`.

# shellcheck source=scripts/lib/mobile-attach.sh
source "$(dirname "${BASH_SOURCE[0]}")/mobile-attach.sh"

cmux_reload_log_base() {
  local base
  base="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  [[ -n "$base" && -d "$base" ]] || base=/tmp
  printf '%s\n' "${base%/}"
}

cmux_reload_log_dir() {
  printf '%s\n' "$(cmux_reload_log_base)/cmux-reload-logs-$(id -u)"
}

# The log of TAG, slugged the way reload.sh names the tag. A stream name adds a separate suffix.
cmux_reload_log_path() {
  local stream="${2:-}"
  printf '%s/%s%s.log\n' "$(cmux_reload_log_dir)" "$(cmux_attach__slug_raw "$1")" \
    "${stream:+.$(cmux_attach__slug_raw "$stream")}"
}

# Make the folder (mode 700), empty TAG's log in it and print the log's path. A folder that is not this account's
# own (a link, or a name another account made first in a shared /tmp) is never written through: the log goes to a
# fresh temporary file instead, and stderr says so.
cmux_reload_log_open() {
  local base dir log name fallback
  base="$(cmux_reload_log_base)"
  dir="$(cmux_reload_log_dir)"
  log="$(cmux_reload_log_path "$@")"
  mkdir -m 700 "$dir" 2>/dev/null || true
  if [[ -d "$dir" && ! -L "$dir" && -O "$dir" ]] && chmod 700 "$dir" 2>/dev/null && { : > "$log"; } 2>/dev/null; then
    printf '%s\n' "$log"
    return 0
  fi
  name="${log##*/}"
  fallback="$(mktemp "$base/cmux-reload-${name%.log}.XXXXXX")" || return 1
  echo "==> $log is not writable by this account; logging to $fallback" >&2
  printf '%s\n' "$fallback"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  [[ $# -eq 1 ]] || { echo "usage: $0 TAG" >&2; exit 2; }
  cmux_reload_log_path "$1"
fi
