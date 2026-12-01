#!/usr/bin/env bash
# Takes cmux-platform's openapi.json at REF (default: main), keeps the groups
# tags.txt names and the schemas they reach, and writes openapi.json and
# PLATFORM_REF (with scripts/select_spec.py). build.rs generates the client
# from openapi.json.
#
#   cmux-tui/crates/cmux-cloud-client/scripts/update-spec.sh [REF]
set -euo pipefail
crate="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ref="${1:-main}"
sha="$(gh api "repos/manaflow-ai/cmux-platform/commits/$ref" --jq .sha)"
full="$(mktemp)"
trap 'rm -f "$full"' EXIT
gh api "repos/manaflow-ai/cmux-platform/contents/openapi.json?ref=$sha" \
  -H 'Accept: application/vnd.github.raw' >"$full"
printf '%s\n' "$sha" >"$crate/PLATFORM_REF"
# Keep the tags.txt groups and the schemas they reach (the selection the
# removed cmux-vm-codegen did).
python3 "$crate/scripts/select_spec.py" "$full" "$crate/tags.txt" "$crate/openapi.json"
# build.rs generates the client from openapi.json: check that it still compiles.
# The cmux-tui workspace builds remotely (rbx or the Testbox), not on a laptop.
echo "Selected $(grep -c '"operationId"' "$crate/openapi.json") operations at $sha."
echo "Next: cargo check --locked -p cmux-cloud-client (from cmux-tui/, on rbx or the Testbox)."
