#!/usr/bin/env bash
# Publishes the language packs scripts/cmux-next/language-packs.py split wrote (CMUX-570,
# languages download on first use). Run in the publish job BEFORE the appcast that points at
# the app goes up: the app's pin (Contents/Resources/language-packs.json) must never name an
# object that is not published.
#
# Usage: publish-language-packs.sh <out-dir>
#
# For each pack in <out-dir>/language-packs.json, uploads <out-dir>/<lang>.tar.zst write-once
# (an identical object is accepted, different bytes fail) to language-packs/<sha256>/<lang>.tar.zst,
# immutable, then downloads it again from the pin's public URL and checks its sha256 and size.
# Content addressed: an unchanged language re-uses the object an earlier nightly published.
# files-next.cmux.com serves the bucket's root, as for cef-runtime/ (publish-cef-runtime.sh).
#
# The tool packs scripts/cmux-next/tool-packs.py split wrote (bin/cmux-mobile-host, downloaded on
# first use) are in <out-dir>/tools when the app has them: <out-dir>/tools/tool-packs.json names
# each <out-dir>/tools/<name>.tar.zst, published the same way to tool-packs/<sha256>/<name>.tar.zst.
#
# Env: R2_ENDPOINT, NIGHTLY_NEXT_R2_BUCKET (or CMUX_LANGUAGE_PACKS_BUCKET), and
# AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY for scripts/ci/upload-r2-object.py.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -I "$SCRIPT_DIR/publish_language_packs.py" "$@"
