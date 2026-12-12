#!/usr/bin/env bash
# Join the tailnet as this job's own ephemeral node, without touching the
# host's Tailscale.
#
# A second tailscaled in userspace-networking mode, with its own socket and
# in-memory state: the host's tailscaled (an owned runner host is a tailnet
# node) keeps its identity, routes and tunnel, and this node vanishes from the
# tailnet when the job's daemon stops (ephemeral key, no state on disk). In
# userspace mode the node's tailnet address is not a local interface: inbound
# tailnet TCP to it is forwarded to the same port on 127.0.0.1, so the backend
# listens on loopback, and Tailscale SSH is served by the daemon itself.
# docs/ci/ios-e2e.md#runners-that-already-run-tailscale.
#
# Auth is the job's GitHub OIDC token exchanged by Tailscale workload identity
# (the same trust tailscale/github-action used): no auth key or OAuth secret.
# The token goes to tailscale through a 0600 file, never argv.
#
# Usage: tailnet-join-isolated.sh up     start the daemon, join, export
#                                        CMUX_E2E_TAILSCALE_SOCKET to the job
#        tailnet-join-isolated.sh down   log out and stop the daemon; safe to
#                                        run after any partial `up`, and twice
#
# Env: TS_OIDC_CLIENT_ID, TS_OIDC_AUDIENCE, TS_TAGS (default tag:e2e-backend),
#      TS_HOSTNAME, TS_EXTRA_ARGS (e.g. --ssh), CMUX_E2E_TAILNET_STATE_DIR
#      (default $RUNNER_TEMP/e2e-tailnet).
set -euo pipefail

# Installed only where the runner has no tailscale (a GitHub-hosted fallback);
# the owned hosts ship it.
TS_VERSION=1.104.7
TS_SHA256=e56693ff74a64f2591b7e819c280635a100aae1ddfb0ef058fcd052b7cd8d16c

DIR="${CMUX_E2E_TAILNET_STATE_DIR:-${RUNNER_TEMP:-/tmp}/e2e-tailnet}"
SOCK="$DIR/tailscaled.sock"
PIDFILE="$DIR/tailscaled.pid"

die() {
  echo "::error::[infra-preflight] tailnet join: $*" >&2
  exit 1
}

bins() {
  if command -v tailscale >/dev/null 2>&1 && command -v tailscaled >/dev/null 2>&1; then
    TS="$(command -v tailscale)"
    TSD="$(command -v tailscaled)"
    return
  fi
  local archive="$DIR/tailscale.tgz"
  curl -fsSL --retry 3 -o "$archive" "https://pkgs.tailscale.com/stable/tailscale_${TS_VERSION}_amd64.tgz"
  echo "${TS_SHA256}  $archive" | sha256sum -c - >/dev/null || die "tailscale ${TS_VERSION} archive digest mismatch"
  tar -xzf "$archive" -C "$DIR"
  TS="$DIR/tailscale_${TS_VERSION}_amd64/tailscale"
  TSD="$DIR/tailscale_${TS_VERSION}_amd64/tailscaled"
}

oidc_token() {
  local out="$1"
  [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]] \
    || die "no GitHub OIDC request URL (the job needs permissions: id-token: write)"
  local response
  response="$(curl -fsS --retry 3 -H "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${TS_OIDC_AUDIENCE}")" || die "GitHub OIDC token request failed"
  (umask 077 && printf '%s' "$response" | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["value"])' >"$out") \
    || die "GitHub OIDC response had no token"
}

up() {
  [[ -n "${TS_OIDC_CLIENT_ID:-}" && -n "${TS_OIDC_AUDIENCE:-}" && -n "${TS_HOSTNAME:-}" ]] \
    || die "TS_OIDC_CLIENT_ID, TS_OIDC_AUDIENCE and TS_HOSTNAME are required"
  mkdir -p "$DIR"
  chmod 700 "$DIR"
  bins

  # Root for Tailscale SSH (it switches to the login user); userspace mode
  # needs no TUN device, so the host's interfaces and routes stay untouched.
  sudo -n "$TSD" --tun=userspace-networking --socket="$SOCK" --statedir="$DIR/state" \
    --state=mem: --port=0 >"$DIR/tailscaled.log" 2>&1 &
  echo $! >"$PIDFILE"
  local i
  for i in $(seq 1 60); do
    [[ -S "$SOCK" ]] && break
    sleep 1
  done
  [[ -S "$SOCK" ]] || { tail -20 "$DIR/tailscaled.log" >&2 || true; die "isolated tailscaled did not start"; }

  local token="$DIR/id-token"
  oidc_token "$token"
  local extra=()
  # shellcheck disable=SC2206 # TS_EXTRA_ARGS is a flag list
  [[ -n "${TS_EXTRA_ARGS:-}" ]] && extra=(${TS_EXTRA_ARGS})
  local rc=0
  sudo -n "$TS" --socket="$SOCK" up \
    --client-id="${TS_OIDC_CLIENT_ID}?preauthorized=true&ephemeral=true" \
    --id-token="file:$token" \
    --advertise-tags="${TS_TAGS:-tag:e2e-backend}" \
    --hostname="$TS_HOSTNAME" \
    --timeout=120s \
    "${extra[@]}" || rc=$?
  rm -f "$token"
  if [[ $rc -ne 0 ]]; then
    tail -20 "$DIR/tailscaled.log" >&2 || true
    die "tailscale up failed ($rc)"
  fi

  local ip
  ip="$(sudo -n "$TS" --socket="$SOCK" ip -4)"
  echo "joined as $TS_HOSTNAME ($ip) on an isolated userspace tailscaled; the host's Tailscale is untouched"
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
      echo "CMUX_E2E_TAILSCALE_SOCKET=$SOCK"
      echo "CMUX_E2E_TAILSCALE_BIN=$TS"
    } >>"$GITHUB_ENV"
  fi
}

down() {
  [[ -d "$DIR" ]] || return 0
  local ts
  ts="$(command -v tailscale || echo "$DIR/tailscale_${TS_VERSION}_amd64/tailscale")"
  if [[ -S "$SOCK" && -x "$ts" ]]; then
    sudo -n "$ts" --socket="$SOCK" logout >/dev/null 2>&1 || true
  fi
  # Only this job's daemon: the match is its own socket path, which no other
  # tailscaled on the host uses.
  sudo -n pkill -TERM -f -- "--socket=$SOCK" >/dev/null 2>&1 || true
  if [[ -f "$PIDFILE" ]]; then
    local pid
    pid="$(cat "$PIDFILE")"
    for _ in $(seq 1 10); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
  fi
  sudo -n rm -rf "$DIR"
  echo "isolated tailnet node logged out and its daemon stopped"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  *) die "usage: $0 up|down" ;;
esac
