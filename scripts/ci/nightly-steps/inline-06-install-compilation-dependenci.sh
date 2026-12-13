#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-app).
set -e
./scripts/install-rust-ci.sh
# ghostty-next's Zig for an in-tree acpmux build (app-build-in-tree-acpmux.sh), as refresh-compilation-cache,
# from the install kept on this Mac (install-zig-ci.sh ZIG_KEEP_DIR).
export ZIG_KEEP_DIR="$HOME/Library/Caches/cmux-ci/zig"
GHOSTTY_ZIG_SOURCE=ghostty-next ZIG_FORCE_LOCAL_INSTALL=1 ZIG_PUBLISH_ENV=CMUX_VT_ZIG ./scripts/install-zig-ci.sh
./scripts/download-prebuilt-ghosttykit.sh

