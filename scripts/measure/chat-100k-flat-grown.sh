#!/usr/bin/env bash
# The grown chat-100k-flat case at a chosen scale: rows per chat and chat count. Prints the grow trace,
# DOM counters, heap retainers and the PERF_ROW lines (crash_turn, crash_pss_mb, renderer_mb_ratio).
# usage: chat-100k-flat-grown.sh [rows=100000] [chats=20]
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root/webviews"
rows=100000; chats=20
for arg in "$@"; do case "$arg" in rows=*) rows="${arg#rows=}" ;; chats=*) chats="${arg#chats=}" ;; esac; done
CASES=grown-many HEAP_RETAINERS=1 IDLE_S=5 STREAM_S=5 GROW_WAIT_S=1500 bun bench/chat-100k-flat.bench.ts "$rows" "$chats" 2>&1 | cut -c1-600
