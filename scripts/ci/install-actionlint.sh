#!/usr/bin/env bash
# Download and verify the actionlint binary used by a guarded workflow.
set -euo pipefail

: "${ACTIONLINT_VERSION:?ACTIONLINT_VERSION must be set}"
: "${ACTIONLINT_SHA256:?ACTIONLINT_SHA256 must be set}"
: "${ACTIONLINT_ASSET_ID:?ACTIONLINT_ASSET_ID must be set}"
: "${RUNNER_TEMP:?RUNNER_TEMP must be set}"

if [[ ! "$ACTIONLINT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-manaflow\.[0-9]+)?$ ]]; then
  echo "invalid actionlint version: $ACTIONLINT_VERSION" >&2
  exit 2
fi
if [[ ! "$ACTIONLINT_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "invalid actionlint SHA-256: $ACTIONLINT_SHA256" >&2
  exit 2
fi
if [[ ! "$ACTIONLINT_ASSET_ID" =~ ^[0-9]+$ ]]; then
  echo "invalid actionlint release asset ID: $ACTIONLINT_ASSET_ID" >&2
  exit 2
fi

archive="$RUNNER_TEMP/actionlint.tar.gz"
binary="$RUNNER_TEMP/actionlint"
asset_name="actionlint_${ACTIONLINT_VERSION}_linux_amd64.tar.gz"
# The manaflow-ai fork publishes the pinned build (rhysd/actionlint has no
# release with the shellcheck stdin deadlock fix yet).
release_url="https://github.com/manaflow-ai/actionlint/releases/download/v${ACTIONLINT_VERSION}/${asset_name}"
# The asset ID names one upload of the release asset (a re-upload gets a new ID). This
# endpoint is a separate GitHub API path from the browser download redirect;
# the SHA-256 below still authenticates the bytes before they are extracted.
api_url="https://api.github.com/repos/manaflow-ai/actionlint/releases/assets/${ACTIONLINT_ASSET_ID}"

download() {
  local url="$1"
  shift

  local -a curl_args=(
    --proto '=https'
    --tlsv1.2
    --fail
    --silent
    --show-error
    --location
    --connect-timeout 10
    --max-time 60
    --retry 5
    --retry-delay 2
    --retry-max-time 30
    --retry-all-errors
    --output "$archive"
  )
  curl_args+=("$@")
  curl "${curl_args[@]}" "$url"
}

# The machine's GitHub release and archive cache (cmux-git-cache, RFD 0155), when it listens:
# it answers with GitHub's own bytes or a redirect to GitHub, and any failure here retries GitHub
# directly. CMUX_TRANSPORT_REWRITE=0 turns it off.
cmux_cached_url() {
  case "$1" in https://github.com/*/releases/download/* | https://codeload.github.com/*) ;; *) return 1 ;; esac
  [ "${CMUX_TRANSPORT_REWRITE:-1}" != 0 ] && [ -r /run/cmux/git-cache/base ] || return 1
  local proxy
  proxy="$(cat /run/cmux/git-cache/base)" || return 1
  case "$proxy" in http://127.0.0.1:[0-9]*) ;; *) return 1 ;; esac
  printf '%s/%s\n' "$proxy" "${1#https://}"
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
actionlint_prism="$script_dir/actionlint_prism_cache.py"
prism_allowed=1
if [[ "${CMUX_TRANSPORT_REWRITE:-1}" == 0 && -z "${CMUX_ACTIONLINT_PRISM_STORE:-}" ]]; then
  prism_allowed=0
fi
from_prism=0
rm -f "$binary"
if [[ "$prism_allowed" == 1 && -f "$actionlint_prism" ]] && command -v python3 >/dev/null 2>&1 && python3 -I "$actionlint_prism" restore --version "$ACTIONLINT_VERSION" --sha256 "$ACTIONLINT_SHA256" --dest "$archive" >/dev/null 2>&1 && [[ -f "$archive" ]]; then
  from_prism=1
  echo "actionlint from prism-cas" >&2
else
  rm -f "$archive"
  if cached_url="$(cmux_cached_url "$release_url")" &&
    download "$cached_url" --proto '=http,https' --retry 0; then
    echo "actionlint through the machine cache" >&2
  elif rm -f "$archive" && ! download "$release_url"; then
    echo "actionlint release download failed; trying immutable asset API endpoint" >&2
    rm -f "$archive"
    if ! download "$api_url" --header 'Accept: application/octet-stream'; then
      echo "actionlint download failed from both pinned GitHub endpoints" >&2
      exit 1
    fi
  fi
fi

sha256sum_help="$(sha256sum --help 2>&1 || true)"
if [[ "$sha256sum_help" == *"--check"* ]]; then
  printf '%s  %s\n' "$ACTIONLINT_SHA256" "$archive" | sha256sum --check --strict
elif command -v shasum >/dev/null 2>&1; then
  actual_sha256="$(shasum -a 256 "$archive" | awk '{print $1}')"
  if [[ "$actual_sha256" != "$ACTIONLINT_SHA256" ]]; then
    echo "actionlint archive checksum mismatch" >&2
    echo "Expected: $ACTIONLINT_SHA256" >&2
    echo "Actual:   $actual_sha256" >&2
    exit 1
  fi
else
  echo "no SHA-256 verification tool is available" >&2
  exit 1
fi

if [[ "$prism_allowed" == 1 && "$from_prism" == 0 && -f "$actionlint_prism" ]] && command -v python3 >/dev/null 2>&1; then
  python3 -I "$actionlint_prism" store --version "$ACTIONLINT_VERSION" --sha256 "$ACTIONLINT_SHA256" --src "$archive" >/dev/null 2>&1 || true
fi
tar -xzf "$archive" -C "$RUNNER_TEMP" actionlint
test -x "$binary"
printf '%s\n' "$binary"
