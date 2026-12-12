#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job check-nightly-app-store-shelf).
set -e
# Skip apt when the runner image already has these (tests/test_ci_apt_skips_baked_packages.py).
if dpkg -s clang libclang-dev pkg-config >/dev/null 2>&1; then echo "clang libclang-dev pkg-config: already installed"; else bash scripts/ci/apt-retry.sh -y clang libclang-dev pkg-config; fi
