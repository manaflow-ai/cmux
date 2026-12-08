#!/usr/bin/env bash
# Regenerate the checked-in cmux-next action contract exports.
#
# ActionSurfaceParityTests owns the generated JSON export and the generated
# block in plans/cmux-next/actions.md. ActionCatalogTests and the inventory
# checks are source-backed parity tests and run in the same command when CI
# validates the result.
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
package_root="${1:-$repo_root/Packages/macOS/CmuxNext}"
cd "$package_root"

test_args=()
if [[ -n "${CMUX_ACTION_EXPORTS_REGEN_PRODUCT:-}" ]]; then
  test_args=(--build-system swiftbuild --test-product "$CMUX_ACTION_EXPORTS_REGEN_PRODUCT")
fi
CMUX_UPDATE_ACTION_SURFACES=1 \
  swift test ${test_args[@]+"${test_args[@]}"} --skip-build --filter ActionSurfaceParityTests
