#!/usr/bin/env bash
# patch-reboot.sh: take a cmux-vmd host's kernel patch without losing a machine.
#
#   patch-reboot.sh [--apt] [--force] [--dry-run] [--undrain] [--url URL] [--token-file PATH] [--deadline-ms N]
#
# 1. --apt first installs pending package upgrades (apt-get full-upgrade, noninteractive).
# 2. A reboot is due when /var/run/reboot-required exists or the newest installed kernel
#    (/boot/vmlinuz-*) is not the running one (uname -r). Neither, and no --force: exit 0, nothing touched.
# 3. POST /v1/host/drain: the daemon refuses new creates, forks and resumes (placement sees
#    `draining` in its capacity and skips the host), then writes every machine in memory to disk.
# 4. Reboot only when the drain left nothing in memory and nothing failed. Otherwise it undrains
#    and exits 1, so a machine that would not write out is never lost to the reboot.
# 5. The drain marker (<root>/draining) outlives the reboot, so the host takes nothing new until
#    an operator checks it and runs `patch-reboot.sh --undrain`. Each machine resumes from disk
#    on its next guest call.
#
# --dry-run: say what it would do (the drain check included), drain nothing, reboot nothing.
# Exit: 0 rebooting or nothing due, 1 drain incomplete (undrained, no reboot), 2 usage or daemon unreachable.
set -euo pipefail

URL="http://127.0.0.1:7070"
TOKEN_FILE="/etc/cmux-vmd/token"
DEADLINE_MS=300000
APT=0 FORCE=0 DRY=0 UNDRAIN=0

die() { echo "patch-reboot: $*" >&2; exit "${2:-2}"; }
say() { echo "patch-reboot: $*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --apt) APT=1 ;;
    --force) FORCE=1 ;;
    --dry-run) DRY=1 ;;
    --undrain) UNDRAIN=1 ;;
    --url) URL="$2"; shift ;;
    --token-file) TOKEN_FILE="$2"; shift ;;
    --deadline-ms) DEADLINE_MS="$2"; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done

api() { # METHOD PATH [BODY]
  curl -fsS --max-time $(( DEADLINE_MS / 1000 + 60 )) -X "$1" -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/json' ${3:+--data "$3"} "$URL$2"
}

# The newest kernel installed under BOOT (default /boot), by version order; empty if none.
newest_kernel() {
  local boot="${1:-/boot}"
  find "$boot" -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null | sed 's/^vmlinuz-//' | sort -V | tail -n1
}

# Why a reboot is due, one line, or nothing.
reboot_reason() {
  local flag="${REBOOT_REQUIRED_FILE:-/var/run/reboot-required}" running newest
  if [ -e "$flag" ]; then
    echo "$flag present $(tr '\n' ' ' < "${flag}.pkgs" 2>/dev/null || true)"
    return
  fi
  running="${RUNNING_KERNEL:-$(uname -r)}"
  newest="$(newest_kernel "${BOOT_DIR:-/boot}")"
  if [ -n "$newest" ] && [ "$newest" != "$running" ]; then
    echo "kernel $newest installed, $running running"
  fi
}

# Tests source the functions alone (tests/test_cmux_vmd_patch_reboot.py).
# shellcheck disable=SC2317
if [ "${PATCH_REBOOT_LIB:-0}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

[ -r "$TOKEN_FILE" ] || die "token file $TOKEN_FILE unreadable"
TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"

if [ "$UNDRAIN" = 1 ]; then
  api POST /v1/host/undrain >/dev/null || die "undrain failed at $URL"
  say "undrained; taking machines again"
  exit 0
fi

if [ "$APT" = 1 ]; then
  if [ "$DRY" = 1 ]; then say "would run apt-get update && apt-get full-upgrade"
  else
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 update -qq
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold \
      full-upgrade -y -qq
  fi
fi

reason="$(reboot_reason)"
if [ -z "$reason" ] && [ "$FORCE" = 0 ]; then
  say "no reboot due (running $(uname -r)); nothing drained"
  exit 0
fi
say "reboot due: ${reason:-forced}"

cap="$(api GET /v1/host)" || die "cmux-vmd at $URL unreachable"
say "before: $(jq -c '.host.machines' <<<"$cap")"
if [ "$DRY" = 1 ]; then
  say "dry run: would drain $(jq '.host.machines.running + .host.machines.paused_in_memory' <<<"$cap") machine(s) to disk and reboot"
  exit 0
fi

out="$(api POST /v1/host/drain "{\"deadline_ms\":$DEADLINE_MS}")" || {
  api POST /v1/host/undrain >/dev/null || true
  die "drain call failed; undrained, not rebooting" 1
}
say "drain: $(jq -c '.host | {written_to_disk: (.written_to_disk|length), failed, in_memory, on_disk, reserved_mib, drain_ms}' <<<"$out")"
in_memory="$(jq '.host.in_memory' <<<"$out")"
failed="$(jq '.host.failed | length' <<<"$out")"
reserved="$(jq '.host.reserved_mib' <<<"$out")"
if [ "$in_memory" != 0 ] || [ "$failed" != 0 ] || [ "$reserved" != 0 ]; then
  api POST /v1/host/undrain >/dev/null || true
  die "drain incomplete ($in_memory in memory, $failed failed, $reserved MiB reserved); undrained, not rebooting" 1
fi

say "every machine is on disk; rebooting"
sync
systemctl reboot
