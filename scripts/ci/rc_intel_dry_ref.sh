#!/bin/bash
# Move the RC dry-run branch without treating a successful create followed by a
# GitHub 5xx response as a failed move. The Git refs API can commit a write
# before returning a server error, so every failed create is followed by a read
# and, when the ref exists, an idempotent update.

set -euo pipefail

repo="${1:?repository is required}"
branch="${2:?branch is required}"
sha="${3:?commit SHA is required}"

[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || {
  echo "::error title=RC dry run ref move failed::not a commit SHA: $sha" >&2
  exit 1
}

ref_endpoint="repos/$repo/git/ref/heads/$branch"
refs_endpoint="repos/$repo/git/refs"
ref_name="refs/heads/$branch"
attempt=1
max_attempts="${RC_DRY_REF_MOVE_ATTEMPTS:-3}"

while [ "$attempt" -le "$max_attempts" ]; do
  if gh api "$ref_endpoint" >/dev/null 2>&1; then
    if gh api -X PATCH "$ref_endpoint" -f sha="$sha" -F force=true >/dev/null; then
      exit 0
    fi
  elif gh api "$refs_endpoint" -f ref="$ref_name" -f sha="$sha" >/dev/null; then
    exit 0
  elif gh api "$ref_endpoint" >/dev/null 2>&1; then
    # The create may have committed before its response failed, or another
    # dispatch may have created the ref between our read and create.
    if gh api -X PATCH "$ref_endpoint" -f sha="$sha" -F force=true >/dev/null; then
      exit 0
    fi
  fi
  attempt=$((attempt + 1))
done

echo "::error title=RC dry run ref move failed::$ref_name could not be moved to $sha after $max_attempts attempts" >&2
exit 1
