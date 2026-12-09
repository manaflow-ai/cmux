#!/usr/bin/env bash
# CPU of a long live chat's resends and compaction outlines, as they read its log before and
# after the per-chat ledger (cmux-tui/crates/acpmux/src/hub/inbox_ledger.rs) and the outline's
# tail seal (cmux-tui/crates/acpmux/src/hub/compaction_outline.rs). Leo, 2026-11-23: "likewise,
# i want ultra good compression and being able to rapidly partially decompact or wahteer the
# heck".
#
#   ledger_duress   ACPMUX_LEDGER_RECORDS records on disk (40,000), one in ten an inbox
#                   message; every 500 records the 8 newest messages are resent. Before: each
#                   resend reads the chat's whole log of inbox kinds. After: the ledger's tail.
#   outline_duress  a log grown ACPMUX_OUTLINE_STEP_MB (2) between compactions to
#                   ACPMUX_OUTLINE_MB (64), in 8 MiB segments. Before: each outline packs
#                   through the summary from the log's first line. After: a trusted pack is
#                   extended past its last sealed segment.
# Thread CPU, printed as `ledger_duress: ...` and `outline_duress: ...`. On a fleet runner:
#   cmux-ci test --repo manaflow-ai/cmux --ref SHA -- 'set -o pipefail; scripts/measure/acpmux-log-tail-duress.sh'
set -euo pipefail
cd "$(dirname "$0")/../../cmux-tui"
ACPMUX_TEST_SHARD=hub cargo test -p acpmux --lib -- ledger_duress outline_duress \
  --ignored --nocapture --test-threads=1 2>&1 | grep -E '_duress:|^test result'
