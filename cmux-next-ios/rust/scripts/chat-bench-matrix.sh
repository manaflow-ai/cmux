#!/usr/bin/env bash
# The open chat beside other traffic, on the measured-bad link (TURN over TLS, 300 ms relay
# round trip, 1.5 Mbit/s), before and after the chat and body lanes: `link_chat_bench` once per
# cell and policy. Prints one "RESULT {json}" line per run.
#
#   scripts/chat-bench-matrix.sh [chat|up|media|video|sched] [RUNS] [CELLS]
#
# CELLS: a regular expression; only the cells whose name matches run.
#
# chat:  the open chat's words (first word, lateness, gaps) alone, beside 8 busy chats, beside
#        them and a 5 MB image, a 50 MB video, both, or a 600 KB list load.
# media: a 5 MB image alone on an otherwise idle link (its time by policy).
# video: a 50 MB video alone on an otherwise idle link.
# sched: the tunnel's ranks between streams: a 600 KB list load alone, beside a 50 MB video, and
#        the same with the ranks off (cells ending _noranks); the open chat beside both.
set -euo pipefail
cd "$(dirname "$0")/.."
group="${1:-chat}"
runs="${2:-3}"
only="${3:-}"
cargo build --release -p cmux-mobile-link --features testing --example link_chat_bench >&2
bench=(cargo run -q --release -p cmux-mobile-link --features testing --example link_chat_bench --)
link=(--row turn-tls --relay-rtt 300 --mbit 1.5)
policies=(before after after-main)
# POLICIES="after after-main": only those builds (a job that must stay short).
if [[ -n "${POLICIES:-}" ]]; then read -r -a policies <<<"$POLICIES"; fi
ranks=on
trap 'echo "EXIT $? group=$group"' EXIT
run() {
  local cell="$1"; shift
  if [[ -n "$only" && ! "$cell" =~ $only ]]; then return; fi
  for policy in "${policies[@]}"; do
    if [[ "$group" == video && "$policy" == after-main ]]; then continue; fi
    for ((i = 1; i <= runs; i++)); do
      local out
      # A run that hangs costs one run, not the job.
      out="$(CMUX_LINK_STREAM_RANKS="$ranks" timeout -k 5 240 "${bench[@]}" "${link[@]}" --policy "$policy" "$@" 2>/dev/null || true)"
      echo "RESULT {\"cell\":\"$cell\",\"run\":$i,${out#\{}"
    done
  done
}
case "$group" in
  chat)
    run alone --bg 0 --limit 50
    run bg8 --bg 8 --limit 50
    run bg8_image5 --bg 8 --image-mb 5 --limit 90
    run bg8_image5_same --bg 8 --image-mb 5 --media-in same --limit 90
    run bg8_video50 --bg 8 --video-mb 50 --limit 50
    run bg8_image5_video50 --bg 8 --image-mb 5 --video-mb 50 --limit 90
    run bg8_list600 --bg 8 --list-kb 600 --limit 50
    ;;
  up)
    # Upstream: the prompt and a stop 3 s later, how long each takes to reach the Mac, alone and
    # while the phone uploads a 20 MB file (an attachment).
    run up_alone --bg 0 --stop-after-ms 3000 --limit 45
    run up_upload20 --bg 0 --upload-mb 20 --stop-after-ms 3000 --limit 45
    run up_upload20_bg8 --bg 8 --upload-mb 20 --stop-after-ms 3000 --limit 45
    ;;
  media)
    run image5_alone --words 0 --image-mb 5 --media-at-ms 500 --limit 200
    ;;
  video)
    run video50_alone --words 0 --video-mb 50 --media-at-ms 500 --limit 600
    ;;
  sched)
    policies=(after)
    runs_only="${RANKS:-on off}"
    run list600_alone --words 0 --list-kb 600 --media-at-ms 500 --limit 60
    for ranks in $runs_only; do
      suffix=""
      if [[ "$ranks" == off ]]; then suffix="_noranks"; fi
      run "list600_video50$suffix" --words 0 --list-kb 600 --list-delay-ms 8000 --video-mb 50 --media-at-ms 500 --limit 60
      run "chat_bg8_video50$suffix" --bg 8 --video-mb 50 --limit 50
    done
    ;;
  *)
    echo "unknown group $group" >&2
    exit 2
    ;;
esac
