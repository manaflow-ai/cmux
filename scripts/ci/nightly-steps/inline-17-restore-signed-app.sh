#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job verify-signed-nightly).
set -e
set -euo pipefail
(cd signed-app-handoff && shasum -a 256 -c cmux-signed-app.tar.gz.sha256)
mkdir -p signed
if command -v pigz >/dev/null 2>&1; then
  pigz -dc signed-app-handoff/cmux-signed-app.tar.gz | tar -C signed -xf -
else
  tar -C signed -xzf signed-app-handoff/cmux-signed-app.tar.gz
fi
test -d "$CHANNEL_APP_PATH"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$CHANNEL_APP_PATH"

