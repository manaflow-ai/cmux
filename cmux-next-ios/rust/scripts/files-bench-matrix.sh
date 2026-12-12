#!/usr/bin/env bash
# Files, folders and uploads over four shaped links, today (`before`) and with ranged reads, a
# kept copy and resumable uploads (`after`): link_files_bench, one `CELL profile name policy {json}`
# line per run. Run from cmux-next-ios/rust. PROFILES, CELLS (regexes), JOBS (runs at once,
# default 4), BIG_MB (the large upload, default 100).
set -uo pipefail
cargo build --release -p cmux-mobile-link --features testing --example link_files_bench 2>&1 | tail -3 || exit 1
bench="${CARGO_TARGET_DIR:-target}/release/examples/link_files_bench"
[ -x "$bench" ] || bench="$(find . "${CARGO_TARGET_DIR:-/nonexistent}" -name link_files_bench -path '*release/examples*' -type f 2>/dev/null | head -1)"
[ -x "$bench" ] || { echo "no bench binary"; exit 1; }
jobs="${JOBS:-4}"
big=$(( ${BIG_MB:-100} * 1000000 ))
running=0

profile() { # name -> flags
  case "$1" in
    wifi)         echo "--row turn --relay-rtt 20 --mbit 40" ;;
    cellular)     echo "--row turn --relay-rtt 60 --mbit 8" ;;
    relay)        echo "--row turn-tls --relay-rtt 300 --mbit 1.5" ;;
    # Measured on the street (2026-12-10): 65 ms over the relay, about 1.25 Mbit, a chat streaming 140 KB/s.
    measured-bad) echo "--row turn --relay-rtt 65 --mbit 1.25 --chat-kbs 140" ;;
  esac
}

cell() { # name policies -- flags
  local name="$1" policies="$2"; shift 3
  [[ "$name" =~ ^(${CELLS:-.*})$ ]] || return 0
  for prof in wifi cellular relay measured-bad; do
    [[ "$prof" =~ ^(${PROFILES:-.*})$ ]] || continue
    for policy in $policies; do
      # (bash 3.2 has no `wait -n`: runs go in batches of $jobs.)
      if [ "$running" -ge "$jobs" ]; then wait; running=0; fi
      running=$((running + 1))
      # shellcheck disable=SC2046
      ( out="$("$bench" $(profile "$prof") --policy "$policy" "$@" 2>/dev/null | tail -1)"
        echo "CELL $prof $name $policy ${out:-FAILED}" ) &
    done
  done
}

cell dir-50          "before"       -- --case dir --entries 50 --limit 120
cell dir-5000        "before"       -- --case dir --entries 5000 --limit 300
cell dir-20000       "before"       -- --case dir --entries 20000 --limit 600
cell text-2kb        "before after" -- --case download --bytes 2000 --limit 120
cell text-200kb      "before after" -- --case download --bytes 200000 --limit 300
cell text-5mb        "before after" -- --case download --bytes 5000000 --limit 900
cell image-3mb       "before after" -- --case download --bytes 3000000 --limit 900
cell pdf-8mb         "before after" -- --case download --bytes 8000000 --limit 900
cell video-50mb      "before after" -- --case seek --bytes 50000000 --first-kb 1024 --limit 1500
cell reopen-5mb      "before after" -- --case reopen --bytes 5000000 --limit 1500
cell text-5mb-drop10 "before after" -- --case download --bytes 5000000 --drop-s 10 --limit 600
cell upload-5mb      "before after" -- --case upload --bytes 5000000 --limit 900
cell upload-5mb-drop10 "before after" -- --case upload --bytes 5000000 --drop-s 10 --limit 600
cell upload-big      "before after" -- --case upload --bytes "$big" --limit 1800
cell upload-big-drop30 "before after" -- --case upload --bytes "$big" --drop-s 30 --limit 1800
wait
echo "FILES-BENCH-DONE"
