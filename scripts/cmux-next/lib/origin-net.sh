# shellcheck shell=bash
# Sourced. Network reads of a git remote that tell "the remote did not answer" from "the remote
# answered, and it has no such ref".
#
# A nightly input runner lost github.com for about 20 s (run 43113697713, 2026-11-11): its
# `git ls-remote ... || true` read the failure as an empty answer, so the notices step reported
# the remote browser host's source tag as missing (it was on origin) and the nightly published
# nothing. scripts/cmux-next/tests/origin-net.test.sh checks these helpers and lints every script
# for a remote read that swallows its own failure.
#
# ORIGIN_NET_TRIES (default 4) attempts, ORIGIN_NET_SLEEP_S (default 3) times the attempt number
# squared between them: 3, 12, 27 s, so a minute-long outage still answers.
#
# A dead loopback proxy is not an outage of github.com: when a try fails through the runner's
# github.com proxy with a proxy-shaped error, the next try goes direct at once (no pause, not
# counted), and so does every later read in the job. Nightly run 47442234064 (2026-12-04) retried
# a notices ls-remote and the remote browser host fetch 4 times each through a runner proxy that
# stalled ("Proxy CONNECT aborted", "Operation too slow", then "Failed to connect to github.com:443
# over proxy 127.0.0.1 after 0 ms"), while github.com answered the same host directly in 0.2 s, and
# the nightly published nothing. The route helpers are scripts/ci/github-egress-direct.sh's; the
# job-wide mark is $RUNNER_TEMP/cmux-github-egress-direct (no RUNNER_TEMP: this shell only).

_origin_net_egress="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../ci" 2>/dev/null && pwd)/github-egress-direct.sh"
if [ -f "$_origin_net_egress" ]; then
  # shellcheck source=scripts/ci/github-egress-direct.sh
  source "$_origin_net_egress"
fi
unset _origin_net_egress

origin_net__mark() { [ -z "${RUNNER_TEMP:-}" ] || printf '%s/cmux-github-egress-direct' "$RUNNER_TEMP"; }

# origin_net__direct_if_marked: an earlier read in this job found the proxy dead; go direct now.
origin_net__direct_if_marked() {
  local mark
  mark="$(origin_net__mark)"
  [ -n "$mark" ] && [ -e "$mark" ] || return 0
  command -v github_egress_go_direct >/dev/null 2>&1 || return 0
  github_egress_go_direct "failed an earlier read in this job ($(head -c 200 "$mark"))" >&2
}

# origin_net__route_around LOG: LOG is a failed try's stderr. Go direct and mark the job when the
# proxy was the route and failed; succeed only then (the caller tries again at once).
origin_net__route_around() {
  local mark
  command -v github_egress_retry_direct >/dev/null 2>&1 || return 1
  github_egress_retry_direct "$1" >&2 || return 1
  mark="$(origin_net__mark)"
  [ -z "$mark" ] || grep -m1 -E 'proxy|Proxy|CONNECT|Operation too slow|Recv failure|Connection reset' "$1" 2>/dev/null \
    | cut -c1-200 > "$mark" || true
  return 0
}

# net_retry WHAT COMMAND...: runs COMMAND until it succeeds, ORIGIN_NET_TRIES times; its output is
# the last attempt's. Fails naming WHAT and the network when no attempt succeeds.
# A git transfer with no byte for 120 s ends and is tried again, unless the caller set its own
# GIT_HTTP_LOW_SPEED_*: nightly run 44232805509 lost 9.5 min to a cmux-cua transfer that stalled
# and then died with `RPC failed; curl 56`.
net_retry() {
  local what="$1" tries="${ORIGIN_NET_TRIES:-4}" pause="${ORIGIN_NET_SLEEP_S:-3}" attempt status=0 errlog
  shift
  origin_net__direct_if_marked
  errlog="$(mktemp "${TMPDIR:-/tmp}/origin-net.XXXXXX")"
  for ((attempt = 1; attempt <= tries; attempt++)); do
    if GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-120}" \
      "$@" 2> "$errlog"; then cat "$errlog" >&2; rm -f "$errlog"; return 0; else status=$?; fi
    cat "$errlog" >&2
    if origin_net__route_around "$errlog"; then
      echo "warn: $what failed through the github.com proxy (exit $status, try $attempt of $tries); trying again direct" >&2
      ((attempt--))
      continue
    fi
    if ((attempt < tries)); then
      echo "warn: $what failed (exit $status, try $attempt of $tries); trying again" >&2
      sleep "$((pause * attempt * attempt))"
    fi
  done
  rm -f "$errlog"
  echo "error: $what failed $tries times (last exit $status): the remote did not answer, which is the network or the host, not a missing ref" >&2
  return "$status"
}

# remote_refs DIR REMOTE REF...: `git ls-remote REMOTE REF...` from DIR, retried. Prints the refs
# that exist (nothing when none do) and succeeds only when the remote answered.
remote_refs() {
  local dir="$1" remote="$2"
  shift 2
  net_retry "git ls-remote $remote $*" git -C "$dir" ls-remote "$remote" "$@"
}
