#!/usr/bin/env bash
# Guard for scripts that run code from an app bundle (smoke launches, the
# bundled CLI, the diff sidecar handshake).
#
# Source this file, then call `cmux_signing_runtime_guard` before the first
# bundle binary runs. It:
#   1. fails when a CI signing keychain made by scripts/ci/signing-keychain.sh
#      still exists in this job, because bundle code must never run while the
#      signing identity is usable; and
#   2. removes signing and publishing credentials from this script's
#      environment, so the bundle code it starts does not inherit them.
#
# Outside CI (no RUNNER_TEMP and no CMUX_SIGNING_KEYCHAIN_STATE_DIR) step 1
# finds no state and passes, so local runs keep working.

cmux_signing_keychain_state_dir() {
  if [ -n "${CMUX_SIGNING_KEYCHAIN_STATE_DIR:-}" ]; then
    printf '%s\n' "$CMUX_SIGNING_KEYCHAIN_STATE_DIR"
  elif [ -n "${RUNNER_TEMP:-}" ]; then
    printf '%s\n' "$RUNNER_TEMP/cmux-signing-keychain"
  fi
}

# The signing keychain's name for this job: its runner, run and attempt, so it
# is this job's alone. Two signing jobs packed on one Mac (the host runner's
# SIGNING_PACK) never share, create over or delete each other's keychain, and a
# later job on the same runner never takes an earlier job's name either. Run
# 48218940652 (2026-12-09, a signer runner): sign-live-code-variant's
# signing-runner-claim.sh deleted nightly-next-one's build.keychain as a
# leftover 8 s before its codesign. CMUX_SIGNING_KEYCHAIN overrides; outside a
# runner it stays build.keychain.
cmux_signing_keychain_name() {
  local id
  if [ -n "${CMUX_SIGNING_KEYCHAIN:-}" ]; then
    printf '%s\n' "$CMUX_SIGNING_KEYCHAIN"
  elif [ -n "${RUNNER_NAME:-}" ]; then
    id="$RUNNER_NAME"
    [ -n "${GITHUB_RUN_ID:-}" ] && id="$id-$GITHUB_RUN_ID-${GITHUB_RUN_ATTEMPT:-1}"
    printf 'cmux-signing-%s.keychain\n' "$(printf '%s' "$id" | LC_ALL=C tr -c 'A-Za-z0-9_-' '-')"
  else
    printf 'build.keychain\n'
  fi
}

# KEYCHAIN_LEASE: each keychain create makes holds a lease naming its job's
# holder process (the Runner.Worker the job runs under, CMUX_SIGNING_HOLDER_PID
# in tests) and that process's start time. Cleanup deletes a signing keychain
# only when its lease's holder is gone, never on a name or an age alone while
# its job may still run.
cmux_signing_lease_dir() {
  printf '%s\n' "${CMUX_SIGNING_LEASE_DIR:-$HOME/Library/Caches/cmux-signing-leases}"
}

# This job's holder pid: the nearest Runner.Worker ancestor, or nothing outside a runner.
cmux_signing_holder_pid() {
  local pid="$$" comm hops=0
  if [ -n "${CMUX_SIGNING_HOLDER_PID:-}" ]; then
    printf '%s\n' "$CMUX_SIGNING_HOLDER_PID"
    return 0
  fi
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] && [ "$hops" -lt 64 ]; do
    comm="$(ps -o comm= -p "$pid" 2>/dev/null)" || return 0
    case "$comm" in *Runner.Worker*) printf '%s\n' "$pid"; return 0 ;; esac
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
    hops=$((hops + 1))
  done
  return 0
}

cmux_signing_process_start() {
  ps -o lstart= -p "$1" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Write NAME's lease for this job's holder. No holder (outside a runner): no lease, and cleanup falls back to the age bound.
cmux_signing_lease_write() {
  local name="$1" dir pid start
  pid="$(cmux_signing_holder_pid)"
  [ -n "$pid" ] || return 0
  start="$(cmux_signing_process_start "$pid")"
  dir="$(cmux_signing_lease_dir)"
  mkdir -p "$dir" 2>/dev/null || return 0
  printf '%s\n%s\n' "$pid" "$start" > "$dir/$name.lease.tmp" && mv -f "$dir/$name.lease.tmp" "$dir/$name.lease"
}

cmux_signing_lease_drop() {
  rm -f "$(cmux_signing_lease_dir)/$1.lease"
}

# Exit 0 while NAME's lease names a holder that still runs (same pid, same start time).
cmux_signing_lease_live() {
  local file pid start now
  file="$(cmux_signing_lease_dir)/$1.lease"
  [ -s "$file" ] || return 1
  pid="$(sed -n 1p "$file")"
  start="$(sed -n 2p "$file")"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  now="$(cmux_signing_process_start "$pid")"
  [ -n "$now" ] && [ "$now" = "$start" ]
}

# Signing keychain names every runner shared before cmux_signing_keychain_name.
# A job on an older tree may still hold one, so cleanup removes such a file only
# once it is older than any signing job runs (CMUX_LEGACY_KEYCHAIN_MAX_AGE_MIN,
# default 360).
CMUX_LEGACY_SIGNING_KEYCHAINS=(build.keychain cmux-next-dev-daily.keychain)

# Exit 0 when the keychain file NAME in DIR exists and is older than the legacy bound.
cmux_signing_keychain_is_old() {
  local dir="$1" name="$2" age="${CMUX_LEGACY_KEYCHAIN_MAX_AGE_MIN:-360}" file
  for file in "$dir/$name-db" "$dir/$name"; do
    [ -e "$file" ] || continue
    [ -n "$(find "$file" -maxdepth 0 -mmin +"$age" 2>/dev/null)" ] && return 0
  done
  return 1
}

# Remove the signing keychains an ended job left in DIR (SECURITY deletes them).
# A keychain with a lease goes only once its holder is gone; one with no lease
# (an older tree, a legacy shared name) only once it is older than any signing
# job runs. A keychain another live job holds is never touched.
cmux_signing_keychain_sweep() {
  local dir="$1" security="$2" file name
  for file in "$dir"/cmux-signing-*.keychain-db "$dir"/cmux-signing-*.keychain; do
    [ -e "$file" ] || continue
    name="$(basename "$file")"
    name="${name%-db}"
    _cmux_signing_sweep_one "$dir" "$security" "$name"
  done
  for name in "${CMUX_LEGACY_SIGNING_KEYCHAINS[@]}"; do
    [ -e "$dir/$name-db" ] || [ -e "$dir/$name" ] || continue
    _cmux_signing_sweep_one "$dir" "$security" "$name"
  done
}

_cmux_signing_sweep_one() {
  local dir="$1" security="$2" name="$3" lease
  lease="$(cmux_signing_lease_dir)/$name.lease"
  if cmux_signing_lease_live "$name"; then
    echo "Signing runner: kept $name: the job that made it still runs (pid $(sed -n 1p "$lease"))."
    return 0
  fi
  if [ ! -s "$lease" ] && ! cmux_signing_keychain_is_old "$dir" "$name"; then
    echo "Signing runner: kept $name: it is recent, so another job on this Mac may hold it."
    return 0
  fi
  "$security" delete-keychain "$name" >/dev/null 2>&1 || true
  rm -f "$dir/$name-db" "$dir/$name"
  cmux_signing_lease_drop "$name"
  echo "Signing runner: removed the signing keychain $name an ended job left on this Mac."
}

# Prints the names of the signing keychains this job still holds.
cmux_signing_keychains_present() {
  local state_dir entry
  state_dir="$(cmux_signing_keychain_state_dir)"
  [ -n "$state_dir" ] && [ -d "$state_dir" ] || return 0
  for entry in "$state_dir"/*.password; do
    [ -e "$entry" ] || continue
    basename "$entry" .password
  done
}

cmux_signing_runtime_guard() {
  local present name
  present="$(cmux_signing_keychains_present)"
  if [ -n "$present" ]; then
    echo "error: a CI signing keychain is still present ($(printf '%s' "$present" | tr '\n' ' ')). Run scripts/ci/signing-keychain.sh delete before this step runs bundle code." >&2
    return 1
  fi
  while IFS= read -r name; do
    case "$name" in
      APPLE_CERTIFICATE_*|ASC_API_*|IOS_DISTRIBUTION_*|IOS_*PROVISIONING_PROFILE*|APPLE_*PROVISIONING_PROFILE*) unset "$name" ;;
      SPARKLE_PRIVATE_KEY|NIGHTLY_SPARKLE_PRIVATE_KEY|SHARED_SPARKLE_PRIVATE_KEY|SPARKLE_NEXT_PRIVATE_KEY) unset "$name" ;;
      CMUX_RELEASE_APP_*|CONTENT_SIGNING_*|CF_R2_*|AWS_SECRET_ACCESS_KEY|AWS_ACCESS_KEY_ID|SENTRY_AUTH_TOKEN) unset "$name" ;;
      GH_TOKEN|GITHUB_TOKEN|ACTIONS_RUNTIME_TOKEN|ACTIONS_ID_TOKEN_REQUEST_*) unset "$name" ;;
    esac
  done < <(compgen -e)
}
