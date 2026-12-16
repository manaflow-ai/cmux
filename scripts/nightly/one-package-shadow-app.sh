#!/usr/bin/env bash
# nightly-next-one "Package unsigned app for signer shadow": runs from .publish-tooling, in the build tree.
set -eo pipefail
mkdir -p prepared-app-handoff
compressor=(gzip -1)
if command -v pigz >/dev/null 2>&1; then compressor=(pigz -p 8 -1); fi
tar -C "$(dirname "$CHANNEL_APP_PATH")" -cf - "$(basename "$CHANNEL_APP_PATH")" |
  "${compressor[@]}" > prepared-app-handoff/cmux-prepared-app.tar.gz
