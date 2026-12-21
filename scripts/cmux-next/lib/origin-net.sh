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

# net_retry WHAT COMMAND...: runs COMMAND until it succeeds, ORIGIN_NET_TRIES times; its output is
# the last attempt's. Fails naming WHAT and the network when no attempt succeeds.
# A git transfer with no byte for 120 s ends and is tried again, unless the caller set its own
# GIT_HTTP_LOW_SPEED_*: nightly run 44232805509 lost 9.5 min to a cmux-cua transfer that stalled
# and then died with `RPC failed; curl 56`.
# When git reaches github.com through a proxy (a fleet Mac's loopback tunnel) and that proxy itself
# takes no connection (refused, or nothing listens), the second and fourth tries go without it:
# nightly run 47442234064 (2026-12-04) lost the notices step to four tries through a runner's
# 127.0.0.1 proxy that had stopped answering while github.com answered direct from the same Mac.
# A proxy that takes the connection is the route even when github.com fails through it: the
# egress control (and a blocked-egress drill) sits behind that proxy, so going around it hid a
# missing mirror or cache from the blocked-egress drill (2026-12-16 01:23:59, a direct ls-remote of
# github.com). CMUX_GITHUB_EGRESS_PROBE=0 (the drill's, and scripts/ci/github-egress-direct.sh's
# opt-out) never goes direct. A direct try that fails too is followed by a proxied one.
net_retry() {
  local what="$1" tries="${ORIGIN_NET_TRIES:-4}" pause="${ORIGIN_NET_SLEEP_S:-3}" attempt status=0 proxy="" direct=0
  shift
  for ((attempt = 1; attempt <= tries; attempt++)); do
    if ((direct)); then
      if net_without_proxy GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}" \
        GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-120}" -- "$@"; then return 0; else status=$?; fi
    elif GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-120}" \
      "$@"; then return 0; else status=$?; fi
    if ((attempt < tries)); then
      ((attempt == 1)) && proxy="$(net_github_proxy)"
      if [[ -n $proxy ]] && ((attempt % 2 == 1)) && net_proxy_unreachable "$proxy"; then direct=1; else direct=0; fi
      if ((direct)); then
        echo "warn: $what failed (exit $status, try $attempt of $tries); trying again without the proxy $proxy" >&2
      else
        echo "warn: $what failed (exit $status, try $attempt of $tries); trying again" >&2
      fi
      sleep "$((pause * attempt * attempt))"
    fi
  done
  echo "error: $what failed $tries times (last exit $status): the remote did not answer, which is the network or the host, not a missing ref" >&2
  return "$status"
}

# net_github_proxy: the proxy git uses for github.com (git config, else the environment), or nothing.
net_github_proxy() {
  local p
  p="$(git config --get-urlmatch http.proxy https://github.com/ 2>/dev/null || true)"
  [[ -n $p ]] || p="${HTTPS_PROXY:-${https_proxy:-${ALL_PROXY:-${all_proxy:-}}}}"
  printf '%s' "$p"
}

# net_proxy_unreachable PROXY: succeeds only when PROXY itself takes no connection: curl exits 7
# (could not connect to it) or 5 (could not resolve it) on a CONNECT to github.com through it.
# Anything else (the proxy answered, refused the CONNECT, or github.com failed or timed out behind
# it), CMUX_GITHUB_EGRESS_PROBE=0, or no curl: fails, so the caller keeps the proxy.
net_proxy_unreachable() {
  local proxy="$1" s="${ORIGIN_NET_PROXY_PROBE_S:-5}" rc=0
  [[ ${CMUX_GITHUB_EGRESS_PROBE:-1} != 0 ]] || return 1
  command -v curl > /dev/null 2>&1 || return 1
  env -u NO_PROXY -u no_proxy curl -sS -o /dev/null --head --connect-timeout "$s" -m "$((s * 2))" \
    -x "$proxy" https://github.com/ < /dev/null > /dev/null 2>&1 || rc=$?
  ((rc == 7 || rc == 5))
}

# net_without_proxy [VAR=VALUE...] -- COMMAND...: runs COMMAND with git's proxy off for every URL
# (an empty http.proxy makes git tell curl "no proxy", which also overrides HTTPS_PROXY), keeping
# any GIT_CONFIG_* the caller set.
net_without_proxy() {
  local assigns=()
  while (($#)) && [[ $1 != -- ]]; do assigns+=("$1"); shift; done
  shift
  (
    n="${GIT_CONFIG_COUNT:-0}"
    export "GIT_CONFIG_KEY_$n=http.proxy" "GIT_CONFIG_VALUE_$n="
    export "GIT_CONFIG_KEY_$((n + 1))=http.https://github.com/.proxy" "GIT_CONFIG_VALUE_$((n + 1))="
    export GIT_CONFIG_COUNT="$((n + 2))"
    ((${#assigns[@]})) && export "${assigns[@]}"
    "$@"
  )
}

# remote_refs DIR REMOTE REF...: `git ls-remote REMOTE REF...` from DIR, retried. Prints the refs
# that exist (nothing when none do) and succeeds only when the remote answered.
remote_refs() {
  local dir="$1" remote="$2"
  shift 2
  net_retry "git ls-remote $remote $*" git -C "$dir" ls-remote "$remote" "$@"
}

# origin_tag DIR REF REV STAMPS: is tag REF on origin (pointing at REV, when REV is not empty)?
# 0: yes. 1: the remote answered and it is not (the caller names the missing tag). 2: the remote
# did not answer (remote_refs already said so).
# The tags the notices read (cmux-tui-src-*, cmux-rbh-src-*, cmux-notices-src-*) hold a pin's
# source and are never moved or deleted, so one yes is kept in STAMPS/REF and later runs on that
# host read no network for it. Before, every nightly asked origin again: nightly run 47442234064
# (2026-12-04, ultra1) lost the whole build when ls-remote met "Proxy CONNECT aborted" and
# "Connection reset by peer" four times, for a tag the same Mac had read the run before.
origin_tag() {
  local dir="$1" ref="$2" rev="$3" stamps="$4" stamp lines
  stamp="$stamps/$ref"
  if [[ -f "$stamp" && "$(cat "$stamp")" == "${rev:-present}" ]]; then
    return 0
  fi
  lines="$(remote_refs "$dir" origin "refs/tags/$ref^{}" "refs/tags/$ref")" || return 2
  if [[ -n "$rev" ]]; then
    grep -q "^$rev" < <(printf '%s\n' "$lines") || return 1
  else
    [[ -n "$lines" ]] || return 1
  fi
  mkdir -p "$stamps" && printf '%s\n' "${rev:-present}" > "$stamp.$$" && mv "$stamp.$$" "$stamp"
}
