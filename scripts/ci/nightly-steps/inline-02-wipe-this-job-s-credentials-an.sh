#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job promote-nightly-next).
set -eo pipefail
# Last, whatever failed: the next job on this mini finds none of this job's tokens or files. Tokens
# live in env and in the runner temp dir (gh_app_token.sh's wrapper state); files in the workspace.
case "${RUNNER_NAME:-}" in *-glaeda|*-glaeda-*) ;; *) [ "${RUNNER_OS:-}" = macOS ] && [ -d /Users/Shared/cmux-build-fleet ] || exit 0 ;; esac
# The runner's own _-prefixed dirs (the event file, step file commands) stay until it ends the job.
tmp="${RUNNER_TEMP:-}"
if [ -n "$tmp" ] && [ -d "$tmp" ] && [ "$tmp" != / ] && [ "$tmp" != "$HOME" ]; then
  find "$tmp" -mindepth 1 -maxdepth 1 ! -name '_*' -exec rm -rf {} +
fi
ws="${GITHUB_WORKSPACE:-}"
if [ -n "$ws" ] && [ -d "$ws" ] && [ "$ws" != / ] && [ "$ws" != "$HOME" ]; then
  find "$ws" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
fi

