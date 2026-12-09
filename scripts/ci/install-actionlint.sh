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

rm -f "$archive" "$binary"
# The release asset mirror first (scripts/ci/release_asset_mirror.py): it waits
# out a busy upstream instead of failing, trying the asset API endpoint in every
# round (--also), within 120 s so the guard jobs that call this keep their time
# for the steps after it. CMUX_RELEASE_MIRROR=off, a missing
# python3, or a failure leaves the endpoints below as they were.
mirror_script="$(dirname "$0")/release_asset_mirror.py"
if [[ "${CMUX_RELEASE_MIRROR:-}" != off && -f "$mirror_script" ]] && command -v python3 >/dev/null 2>&1 &&
  python3 -I "$mirror_script" fetch "$release_url" --sha256 "$ACTIONLINT_SHA256" --out "$archive" \
    --also "$api_url" --deadline "${ACTIONLINT_FETCH_DEADLINE:-120}"; then
  :
elif rm -f "$archive" && cached_url="$(cmux_cached_url "$release_url")" &&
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

tar -xzf "$archive" -C "$RUNNER_TEMP" actionlint
test -x "$binary"
printf '%s\n' "$binary"
