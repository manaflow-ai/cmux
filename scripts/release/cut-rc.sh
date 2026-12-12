#!/usr/bin/env bash
# Cut a release candidate: rc/VERSION at one new commit of its own on top of SOURCE (default origin/feat-cmux-next).
#
#   scripts/release/cut-rc.sh VERSION [SOURCE]      e.g. scripts/release/cut-rc.sh v2.0.1
#
# The RC head is never a feat-cmux-next tip. That tip's own cmux-tui artifacts push run writes the commit's write-once
# cmux-tui/<sha>/manifest.json arm64-only, so an RC at the same commit can never publish its universal (arm64 + x86_64)
# manifest and its Nightly macOS build fails waiting for it (rc/v2.0.0 at e1a1da148af2, 2026-12-10). One empty commit
# "rc: cut VERSION" gives the RC its own sha. cmux-tui-artifacts.yml's tree preflight refuses an rc/** head that equals
# the feat-cmux-next tip. This script only pushes the branch: it tags, uploads and publishes nothing.
set -euo pipefail
version="${1:?usage: cut-rc.sh VERSION [SOURCE]}"
source_ref="${2:-origin/feat-cmux-next}"
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || { echo "error: VERSION looks like v2.0.1, not $version" >&2; exit 2; }
git fetch --no-recurse-submodules --quiet origin feat-cmux-next
base="$(git rev-parse --verify "$source_ref^{commit}")"
tree="$(git rev-parse "$base^{tree}")"
commit="$(git commit-tree "$tree" -p "$base" -m "rc: cut $version" -m "Its own commit, never a feat-cmux-next tip (scripts/release/cut-rc.sh).")"
echo "rc/$version: $commit (rc: cut $version) on $base"
git push origin "$commit:refs/heads/rc/$version"
