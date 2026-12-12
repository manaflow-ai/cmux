#!/usr/bin/env bash
# macOS VM legs: "Verify the image's toolchains". A VM job builds and tests with exactly this repo's pins and never installs a
# toolchain at run time. A VM image carries its pinned toolchains and a verifier (installed with the image); this runs it first,
# against this checkout's pins, and fails the leg when the machine or the image differs. A host that is not an image-backed VM
# (no verifier installed) is only noted: bare-metal workers report drift elsewhere and never fail here.
set -euo pipefail
V=/usr/local/cmux-tools/toolchain-manifest/manifest.py
PINS="${1:-.publish-tooling}"
if [[ ! -f "$V" ]]; then
  echo "::notice::no toolchain verifier on this machine; not an image-backed VM, nothing to verify"
  exit 0
fi
export PATH="/usr/local/cmux-tools/bin:$PATH"
exec python3 "$V" verify --mode vm --cmux-dir "$PINS"
