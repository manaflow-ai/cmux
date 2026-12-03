#!/usr/bin/env bash
# App platform gate: runtime, generator, the @cmux/app-test harness, sample apps and example extensions (bun; no Cargo, no app build).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
host="$root/cmux-tui/crates/cmux-app-host"
bun "$host/js/build.ts" --check
bun "$host/tools/gen-cmux-global.ts" --check
bun "$root/samples/apps/build.ts" --check
bun "$root/examples/extensions/build.ts" --check
# The examples' GitHub links install from the extension-examples branch (publish-extension-examples.yml):
# lay that tree out from the scripts build.ts just packed, and check every example's runtime.main is in it.
published="$(mktemp -d)"
trap 'rm -rf "$published"' EXIT
bun "$root/examples/extensions/publish.ts" "$published"
(cd "$host/js" && bun test)
(cd "$host/app-test" && bun test)
(cd "$root/samples/apps" && bun test)
"$root/scripts/cmux-next/sync-app-runtime.sh" --check
# Zero first-party privilege (docs/app-store-platonic-ideal.md 5): every first-party app runs its
# own tests as a fork with only the public SDK; known gaps are listed in fork-check-gaps.json.
bun "$root/first-party-apps/fork-check.ts"
echo "app platform checks passed"
