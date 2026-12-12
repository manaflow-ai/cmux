#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-ghostty-cli-helper).
set -e
set -euo pipefail
# Keep the pinned archives across jobs on this Mac. The installer checks their hashes on every hit.
export ZIG_TARBALL_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/cmux/zig-tarballs"
# The verified, patched Zig install itself, at its version-pinned path: a warm Mac reuses it with no
# download or extraction (install-zig-ci.sh ZIG_KEEP_DIR; 2.6 min cold in run 45562645699).
export ZIG_KEEP_DIR="$HOME/Library/Caches/cmux-ci/zig"
./scripts/install-zig-ci.sh
GHOSTTY_ZIG_SOURCE=ghostty-next ZIG_FORCE_LOCAL_INSTALL=1 ZIG_PUBLISH_ENV=CMUX_VT_ZIG ./scripts/install-zig-ci.sh

