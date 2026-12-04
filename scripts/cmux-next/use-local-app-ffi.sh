#!/usr/bin/env bash
# Points the CmuxNext package's CCmuxAppFFI binary target at a local xcframework, in this checkout only.
#
#   scripts/cmux-next/use-local-app-ffi.sh PATH/TO/CCmuxAppFFI.xcframework
#
# For a build that needs an FFI the pinned release does not have, such as the on-demand Intel build
# (.github/workflows/cmux-next-intel-build.yml), whose arm64 + x86_64 xcframework is built in the same
# job and never published. It copies the xcframework into Packages/macOS/CmuxNext/ and replaces the
# target's `url:`/`checksum:` pair with `path:`. Never commit the result: app-ffi-pin.json stays the one
# pin every regular build links (scripts/ci/app_ffi_pin.py checks the committed loader block).
set -euo pipefail

src="${1:?usage: use-local-app-ffi.sh PATH/TO/CCmuxAppFFI.xcframework}"
[[ -d "$src" ]] || { echo "error: $src is not a directory" >&2; exit 2; }
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
pkg="$root/Packages/macOS/CmuxNext"
dest="$pkg/CCmuxAppFFI.xcframework"
rm -rf "$dest"
ditto "$src" "$dest"

python3 -I - "$pkg/Package.swift" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
old = "    url: appFFIPin.url,\n    checksum: appFFIPin.checksum\n)"
new = '    path: "CCmuxAppFFI.xcframework"\n)'
if text.count(old) != 1:
    sys.exit(f"error: {path}: the CCmuxAppFFI url/checksum pair is not where this script expects it")
open(path, "w", encoding="utf-8").write(text.replace(old, new))
PY
echo "CCmuxAppFFI now reads $dest (this checkout only; do not commit)"
