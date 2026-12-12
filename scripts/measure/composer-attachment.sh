#!/usr/bin/env bash
# Browser drop/paste-to-ready and dispatch in the production composer, using a loopback host.
# Includes screenshot bytes without a native path; excludes native clipboard acquisition and Cmd-V.
#   cmux-ci run --os linux --class exclusive --script scripts/measure/composer-attachment.sh --ref <sha>
#   cmux-ci test --setup webviews -- bash scripts/measure/composer-attachment.sh
# Compare another revision with scripts/measure/composer-attachment.sh /absolute/path/to/its/webviews.
# For duress, repeat both sizes while long-300 chat-sim runs on the same allocated Linux CPU:
#   cmux-ci test --setup webviews --requires-linux --timeout 2400 -- bash scripts/measure/composer-attachment.sh --duress
# --duress is an argument so fleet submission does not need to forward a caller's environment.
set -euo pipefail
cd "$(dirname "$0")/../../webviews"
[[ -d node_modules/vite ]] || bun install --frozen-lockfile
exec bun bench/composer-attachment.bench.ts "$@"
