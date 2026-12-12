#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job supersede-queued-nightly-next).
set -e
s=scripts/ci/nightly_next_supersede_queued.py
if [ -f "$s" ]; then python3 "$s"; else echo "$s arrives with the cmux-infra pin; nothing cancelled"; fi

