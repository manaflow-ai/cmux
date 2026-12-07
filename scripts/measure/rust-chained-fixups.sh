#!/usr/bin/env bash
# Checks that a Rust Mach-O executable (default: bin/cmux of the given app, or the path given) links with
# chained fixups (.cargo/config.toml, goal memory-per-chat), and with --run prints the dirty __DATA_CONST and
# phys_footprint of an idle `acpmux __agent-host`-sized process: `cmux --version` held open is not
# representative, so --run reads the first live __agent-host of that binary instead.
# Usage: scripts/measure/rust-chained-fixups.sh [BINARY] [--run]
set -euo pipefail
bin="${1:-/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux}"
if otool -l "$bin" | grep -q LC_DYLD_CHAINED_FIXUPS; then
  echo "ok: $bin links with chained fixups"
else
  echo "FAIL: $bin has classic dyld opcodes (LC_DYLD_INFO_ONLY): every launch dirties its __DATA_CONST" >&2
  exit 1
fi
if [[ "${2:-}" == "--run" ]]; then
  pid="$(pgrep -f -- "$(dirname "$bin")/acpmux __agent-host" | head -1 || true)"
  [[ -n "$pid" ]] || { echo "no live __agent-host of $bin"; exit 0; }
  footprint -p "$pid" | grep -E '__DATA_CONST|phys_footprint:'
fi
