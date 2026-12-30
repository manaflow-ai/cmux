#!/usr/bin/env bash
# Fail-open local dev artifact hydration & prism-artifact ac-run entrypoint.
# Sources scripts/lib/prism-local-env.sh (Rule #0 Yield-If-Set for PRISM_DAEMON_SOCKET
# and PRISM_ARTIFACT_BIN) and dispatches to scripts/dev/prism-hydrate-artifacts.py.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

if [[ -f "$REPO_ROOT/scripts/lib/prism-local-env.sh" ]]; then
  # shellcheck source=scripts/lib/prism-local-env.sh
  source "$REPO_ROOT/scripts/lib/prism-local-env.sh"
  cmux_prism_export_daemon_socket
fi

exec python3 -I "$SCRIPT_DIR/prism-hydrate-artifacts.py" "$@"
