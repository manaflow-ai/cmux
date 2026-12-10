#!/usr/bin/env bash
# A phone that kept its Workspaces list against one that reads it again, over a shaped link, from
# the daemon's real socket: time until the list is the Mac's, and the bytes of the daemon's
# replies, for a relaunch with nothing changed, 5 and 500 workspaces renamed, a cursor the daemon
# cannot answer (a daemon restart) with the rows unchanged and with every row different, and a
# phone away for AWAY seconds (default 600).
#
# Run from the repo root on Linux or macOS. Builds cmux-tui-core's test binary (the daemon's real
# Mux and socket server) and link_list_bench, serves one daemon per size in SIZES (default
# "300 1488 3550"), and prints one `KEPT size profile scenario {json}` line per run. `base` is the
# read before this change (snapshot pages on the list's own channel, several at once); every
# other scenario is `--policy kept`. The runs of one daemon go one after another (a scenario's
# renames are another's changes otherwise); the daemons run side by side.
#
# Profiles (PROFILES picks some):
#   good      TURN over UDP, 60 ms, 8 Mbit/s
#   relay     TURN over TLS, 300 ms, 1.5 Mbit/s, a chat offering 150 KB/s
#   bad       TURN over TLS, 1.5 s round trips, 0.13 Mbit/s (16 KB/s: a 64 KiB page in about 4 s,
#             as measured on a phone on 2026-12-09), a chat offering 150 KB/s
#   bad-rtt   as bad with 3.8 s round trips
#   measured  as bad with no chat: the list has the 16 KB/s to itself (4 s a page)
set -uo pipefail
root="$(pwd)"
sizes="${SIZES:-300 1488 3550}"
profiles="${PROFILES:-good relay measured bad bad-rtt}"
limit="${LIMIT:-900}"
away="${AWAY:-600}"
# A row of a real Mac is about 960 bytes slim (68 to a 64 KiB page); the rig's workspaces have no tabs.
row_bytes="${ROW_BYTES:-700}"
work="$(mktemp -d)"
trap 'for size in $sizes; do touch "$work/$size.sock.stop"; done; sleep 1; rm -rf "$work"' EXIT

echo "KEPT-BENCH building $(date -u +%T)"
(cd cmux-tui && cargo test -p cmux-tui-core --lib --no-run 2>&1 | tail -3) || exit 1
(cd cmux-next-ios/rust && cargo build --release -p cmux-mobile-link --features testing --example link_list_bench 2>&1 | tail -3) || exit 1
echo "KEPT-BENCH built $(date -u +%T)"
bench="${CARGO_TARGET_DIR_IOS:-$root/cmux-next-ios/rust/target}/release/examples/link_list_bench"
[ -x "$bench" ] || bench="$(find "$root/cmux-next-ios/rust/target" "${CARGO_TARGET_DIR:-/nonexistent}" -name link_list_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }

serve() { # rows
  (cd cmux-tui && CMUX_LIST_BENCH_SOCKET="$work/$1.sock" CMUX_LIST_MATRIX_WORKSPACES="$1" CMUX_LIST_BENCH_ROW_BYTES="$row_bytes" \
    cargo test -p cmux-tui-core --lib list_bench_serves_a_mac_on_a_socket -- --ignored --nocapture >"$work/$1.log" 2>&1 &)
  for _ in $(seq 1 1800); do [ -S "$work/$1.sock" ] && grep -q LIST-BENCH "$work/$1.log" && return 0; sleep 1; done
  echo "daemon $1 did not start"; tail -20 "$work/$1.log"; return 1
}

link() { # profile -> flags
  case "$1" in
    good)    echo "--row turn --relay-rtt 60 --mbit 8" ;;
    relay)   echo "--row turn-tls --relay-rtt 300 --mbit 1.5 --chat-kbs 150" ;;
    bad)     echo "--row turn-tls --relay-rtt 1500 --mbit 0.13 --chat-kbs 150" ;;
    measured) echo "--row turn-tls --relay-rtt 1500 --mbit 0.13" ;;
    bad-rtt) echo "--row turn-tls --relay-rtt 3800 --mbit 0.13 --chat-kbs 150 --stall-s 30" ;;
  esac
}

run() { # size profile scenario policy flags...
  local size="$1" profile="$2" scenario="$3" policy="$4"; shift 4
  # shellcheck disable=SC2046
  out="$("$bench" --daemon-sock "$work/$size.sock" --policy "$policy" --limit "$limit" --name-bytes "$row_bytes" $(link "$profile") "$@" \
    2>"$work/$size-$profile-$scenario.err" | tail -1)"
  echo "KEPT $size $profile $scenario ${out:-FAILED $(tail -2 "$work/$size-$profile-$scenario.err" | tr '\n' ' ')}"
}

one() { # size: every profile and scenario of one daemon, one after another
  local size="$1"
  serve "$size" || return 1
  for profile in $profiles; do
    run "$size" "$profile" base after
    run "$size" "$profile" nothing kept
    run "$size" "$profile" changes5 kept --changes 5
    run "$size" "$profile" changes500 kept --changes 500
    run "$size" "$profile" restart-same kept --stale 1
    run "$size" "$profile" restart-5 kept --stale 1 --changes 5
    run "$size" "$profile" restart-all kept --stale 1 --changes "$size"
  done
  # Away for $away seconds with 20 changes, on the slow link.
  run "$size" bad "away${away}s" kept --changes 20 --away-s "$away"
  # Last: closes shorten the list.
  run "$size" bad closes500 kept --closes 500
}

for size in $sizes; do one "$size" & done
wait
echo "KEPT-BENCH-DONE"
