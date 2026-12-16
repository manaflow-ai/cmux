#!/usr/bin/env bash
# Fetch the private-names checker for the release notes (release-notes.py --private-names).
# The list lives in cmuxterm-hq, never in this public repo: read it with the routing App's
# token the way private-names.yml does, and hand its path to every later step as
# CMUX_RELEASE_PRIVATE_NAMES (release-notes.py reads it; an older tree's script ignores it).
# Any failure leaves the variable unset: the notes then print a warning and are not filtered,
# and the release itself is never held on this read.
set -uo pipefail
# macOS runners have no `timeout`: scripts/ci/timeout.sh is the portable one.
tmo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/timeout.sh"
token="${PRIVATE_NAMES_TOKEN:-}"
checker="${RUNNER_TEMP:-/tmp}/release_private_names.py"
if [ -z "$token" ]; then
  echo "::warning::no token for the private-names checker; the release notes are not filtered for private names"
  exit 0
fi
# One read per publication. The bare clone took 26 s on run 49522379699.
# Keep Git for runners without gh and for API failures, including quota limits.
fetch_checker() {
  local hqdir gauth
  if command -v gh >/dev/null && GH_TOKEN="$token" bash "$tmo" 8 gh api --hostname github.com \
      -H 'Accept: application/vnd.github.raw+json' \
      "repos/${GITHUB_REPOSITORY_OWNER:-manaflow-ai}/cmuxterm-hq/contents/tools/agent-guards/private_names.py?ref=main" \
      > "$checker" && [ -s "$checker" ]; then
    return 0
  fi
  hqdir="$(mktemp -d "${RUNNER_TEMP:-/tmp}/hq-names.XXXXXX")" || return 1
  gauth="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$token" | base64 | tr -d '\n')"
  echo "::add-mask::$gauth"
  # A fresh one-commit clone of a private repo, never this job's checkout, so depth 1 is all it needs.
  GIT_TERMINAL_PROMPT=0 bash "$tmo" 60 git -c "http.https://github.com/.extraheader=$gauth" \
        clone --quiet --bare --depth=1 --filter=blob:none --no-tags --single-branch --branch main \
        "https://github.com/${GITHUB_REPOSITORY_OWNER:-manaflow-ai}/cmuxterm-hq.git" "$hqdir/hq.git" \
      && GIT_TERMINAL_PROMPT=0 bash "$tmo" 60 git -C "$hqdir/hq.git" -c "http.https://github.com/.extraheader=$gauth" \
        cat-file blob HEAD:tools/agent-guards/private_names.py > "$checker" \
      && [ -s "$checker" ]
}
if fetch_checker; then
  echo "CMUX_RELEASE_PRIVATE_NAMES=$checker" >> "${GITHUB_ENV:-/dev/null}"
  echo "private-names checker fetched; the release notes are filtered"
else
  echo "::warning::the private-names checker fetch failed; the release notes are not filtered for private names"
fi
exit 0
