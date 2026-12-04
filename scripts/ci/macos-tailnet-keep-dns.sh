#!/usr/bin/env bash
# Gives a macOS runner back its own DNS after tailscale/github-action joined it to the tailnet.
#
# Why: tailscale/github-action v4 (configureDNSOnMacOS in its dist/index.js) runs
# `networksetup -setdnsservers Ethernet 100.100.100.100` on macOS whenever the tailnet has MagicDNS on, whatever
# `args: --accept-dns=false` says. With --accept-dns=false tailscaled gives 100.100.100.100 no upstream, so the
# runner then resolves no public name: ios-e2e.yml run 46603788832 (2026-12-01) failed the libtailscale fetch on
# "Could not resolve host: github.com", and runs 46986922167 and 47142737742 (2026-12-02/03) could not read
# files.cmux.com (pin-cmux-tui.sh verify-key exit 3), sat in reload.sh's same-tree wait and were cancelled, so
# feat-cmux-next's iOS E2E had no verdict. Peers are reached by `tailscale ip`, never by MagicDNS, so nothing on
# the job needs 100.100.100.100. The action's own post step resets the same setting at the end of the job.
#
# Resets every network service whose DNS servers are exactly the tailnet resolver (DHCP's servers come back), then
# checks that each name in CMUX_TAILNET_DNS_CHECK_HOSTS (default github.com files.cmux.com) resolves.
# Exit 0: resolving; 1: a name still does not resolve; 0 with a notice on a non-macOS runner.
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
  echo "macos-tailnet-keep-dns: not macOS; nothing to do"
  exit 0
fi

reset=()
while IFS= read -r service; do
  [[ -n "$service" && "$service" != An\ asterisk* ]] || continue
  service="${service#\*}"
  servers="$(networksetup -getdnsservers "$service" 2>/dev/null | tr '\n' ' ' || true)"
  if [[ "$servers" == "100.100.100.100 " ]]; then
    # sudo -n: an owned Mac's runner user has no passwordless sudo; never prompt, warn and let the check below judge.
    if sudo -n networksetup -setdnsservers "$service" empty; then
      sudo -n networksetup -setsearchdomains "$service" empty || true
      reset+=("$service")
    else
      echo "::warning title=runner DNS::no root without a password here to reset $service's tailnet resolver; checking names as they are"
    fi
  fi
done < <(networksetup -listallnetworkservices 2>/dev/null)

if (( ${#reset[@]} )); then
  echo "macos-tailnet-keep-dns: reset the tailnet resolver on: ${reset[*]}"
  sudo -n dscacheutil -flushcache || true
  sudo -n killall -HUP mDNSResponder 2>/dev/null || true
else
  echo "macos-tailnet-keep-dns: no network service uses 100.100.100.100"
fi

failed=()
for host in ${CMUX_TAILNET_DNS_CHECK_HOSTS:-github.com files.cmux.com}; do
  ok=0
  for _ in $(seq 1 15); do
    if python3 -I -c 'import socket,sys; socket.getaddrinfo(sys.argv[1], 443)' "$host" 2>/dev/null; then ok=1; break; fi
    sleep 2
  done
  (( ok )) || failed+=("$host")
done
if (( ${#failed[@]} )); then
  echo "::error title=runner DNS::after the tailnet join this runner resolves none of: ${failed[*]} (scutil --dns below)"
  scutil --dns | sed -n 1,40p || true
  exit 1
fi
echo "macos-tailnet-keep-dns: resolving ${CMUX_TAILNET_DNS_CHECK_HOSTS:-github.com files.cmux.com}"
