#!/usr/bin/env bash
# What 25 live sessions cost the machine (scripts/cmux-next/session-cost-duress.py): 25 streaming chats, 20 helper
# sub-sessions and 30 bg tasks on the acpmux test agent (no API keys), then over 120 s the process census by name,
# spawns per minute, and CPU % of the renderer, cmux-tui and the acpmux daemon with their children. Prints one
# `SCD {...}` line; artifacts/split-spring/session-cost.tgz holds the samples and the app log.
#
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/session-cost-duress.sh \
#     --ref <sha> --artifact artifacts/split-spring/session-cost.tgz [--arg=--sessions=25] [--arg=--window=120]
#
# It builds the DEV app the way split-spring.sh does (that script's build, cache and console session) and runs the
# session-cost suite. A measure script runs only once it is on main or feat-cmux-next; at a PR head run
# scripts/measure/split-spring.sh --arg=--suite=session-cost, which is the same run.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
exec scripts/measure/split-spring.sh --suite=session-cost "$@"
