#!/usr/bin/env python3
"""Keep release helper bundling architecture-specific across the release matrix."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/app-bundle-chief-and-mobile-host.sh"
text = SCRIPT.read_text()

assert 'case "$NIGHTLY_COMPILE_ARCHS" in' in text
assert 'arm64|x86_64) archs="$NIGHTLY_COMPILE_ARCHS" ;;' in text
assert '"arm64 x86_64"|"x86_64 arm64") archs="arm64 x86_64" ;;' in text
assert 'if [[ "$NIGHTLY_COMPILE_ARCHS" == "arm64" ]]; then archs="arm64"; else archs="arm64 x86_64"; fi' not in text
