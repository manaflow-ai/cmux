#!/usr/bin/env bash
# Pack the repo files the kit tests read (scripts/ci/ios-sim-repo-fixtures.txt) into OUT/ios-sim-repo-fixtures.tar.gz.
# Usage: ios_sim_repo_fixtures.sh OUT_DIR  (run anywhere in a checkout holding those paths)
# A Linux pool phone runs the tests with no checkout; without these 29 kit tests failed on every simsdk run
# (cmuxterm-hq 46210095237: seal vectors, the connection contract, the schemas, the icon sources, ...).
# Advisory: a missing path is a warning, and the pack still holds the rest.
set -euo pipefail
out="${1:?usage: ios_sim_repo_fixtures.sh OUT_DIR}"
root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
manifest="$root/scripts/ci/ios-sim-repo-fixtures.txt"
mkdir -p "$out"
paths=()
while IFS= read -r line; do
  [[ -z "$line" || "$line" == \#* ]] && continue
  if [[ -n "$(git -C "$root" ls-files -- "$line" | head -1)" ]]; then paths+=("$line"); else echo "::warning title=repo fixtures::$line is not tracked" >&2; fi
done < "$manifest"
list="$(mktemp)"
# Tracked files on disk (a sparse checkout leaves the rest out; the pack holds what is here).
(cd "$root" && git ls-files -z -- "${paths[@]}" | while IFS= read -r -d '' f; do [[ -f "$f" ]] && printf '%s\0' "$f"; done) > "$list"
tar -C "$root" --null -T "$list" -czf "$out/ios-sim-repo-fixtures.tar.gz"
rm -f "$list"
echo "repo fixtures: ${#paths[@]} paths, $(du -h "$out/ios-sim-repo-fixtures.tar.gz" | cut -f1)"
