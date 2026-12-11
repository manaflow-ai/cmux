#!/usr/bin/env bash
# Decide whether the runner-pool check should wait for declaration reconciliation.
# A history lookup or diff failure is an error: silently deferring would skip the
# live pool validation on every push.
set -euo pipefail

: "${SHA:?SHA is required}"
: "${RUNNER_POOLS:?RUNNER_POOLS is required}"

if [[ -z "${BEFORE:-}" ]]; then
  BEFORE="$(git rev-parse "${SHA}^" 2>/dev/null)" || {
    echo "::error title=Runner pools::unable to find the scheduled run's previous commit" >&2
    exit 1
  }
fi

if ! git cat-file -e "$BEFORE^{commit}" 2>/dev/null; then
  # Bound the fetch only in a checkout that is already shallow, so a full clone stays full.
  depth=()
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=1)
  git fetch --quiet --no-tags ${depth[@]+"${depth[@]}"} origin "$BEFORE" 2>/dev/null || {
    echo "::error title=Runner pools::unable to fetch the push's previous commit ($BEFORE)" >&2
    exit 1
  }
fi

if ! git cat-file -e "$BEFORE^{commit}" 2>/dev/null; then
  echo "::error title=Runner pools::push's previous commit is unavailable ($BEFORE)" >&2
  exit 1
fi

script_dir="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
args=(--before "$BEFORE" --sha "$SHA" --runner-pools "$RUNNER_POOLS")
if [[ -n "${DECLARATION_NOW:-}" ]]; then
  args+=(--now "$DECLARATION_NOW")
fi
if [[ -n "${DECLARATION_GRACE_SECONDS:-}" ]]; then
  args+=(--grace-seconds "$DECLARATION_GRACE_SECONDS")
fi
pending_output="$(python3 "$script_dir/check_runner_pool_declaration.py" "${args[@]}")"
pending="${pending_output%%$'\n'*}"
printf '%s\n' "$pending" >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
if [[ "$pending" == pending=true ]]; then
  printf '%s\n' "${pending_output#*$'\n'}"
fi
